import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'pcm_frames.dart';
export 'pcm_frames.dart';
part 'native_capture.dart';

class PlaybackDeviceInfo {
  final String id;
  final String name;
  final bool isDefault;
  final bool? isHeadset;

  const PlaybackDeviceInfo({
    required this.id,
    required this.name,
    required this.isDefault,
    this.isHeadset,
  });
}

class NativeLaneStats {
  final int queuedMs;
  final bool isPlaying;
  final int gaps;
  final int overflows;

  const NativeLaneStats({
    this.queuedMs = 0,
    this.isPlaying = false,
    this.gaps = 0,
    this.overflows = 0,
  });
}

/// Injectable backend seam so Dart routing/drain tests can run without real audio hardware (Codex P1/D2).
abstract class AudioStreamBackend {
  List<PlaybackDeviceInfo> listPlaybackDevices();
  int openOutput({
    String? deviceId,
    int sampleRate = 24000,
    int bufferMs = 30000,
    int prerollMs = 320,
    int stereoMode = 0,
  });
  void setStereoMode(int handle, int stereoMode);
  int pushLane(int handle, int lane, Float32List monoSamples);
  void endTurn(int handle, int lane);
  void clearLane(int handle, int lane, {int fadeMs = 15});
  NativeLaneStats laneStats(int handle, int lane);
  bool isOutputHealthy(int handle);
  void closeOutput(int handle);
}

abstract interface class OutputRouteBackend {
  int outputRerouteCount(int handle);
}

extension AudioStreamRoutes on AudioStreamBackend {
  int outputRerouteCount(int handle) => switch (this) {
    final OutputRouteBackend backend => backend.outputRerouteCount(handle),
    _ => 0,
  };
}

abstract interface class CaptureStreamBackend {
  Future<int> openCapture({int sampleRate = 16000, int bufferMs = 1000});
  Uint8List readCapture(int handle);
  int captureDroppedFrames(int handle);
  bool isCaptureHealthy(int handle);
  void closeCapture(int handle);
}

typedef _Int0Func = Int64 Function();
typedef _Int0 = int Function();

typedef _Int1Func = Int64 Function(Int64);
typedef _Int1 = int Function(int);

typedef _DevInfoFunc = Int64 Function(
  Int64,
  Pointer<Utf8>,
  Int64,
  Pointer<Utf8>,
  Int64,
  Pointer<Int64>,
);
typedef _DevInfo = int Function(
  int,
  Pointer<Utf8>,
  int,
  Pointer<Utf8>,
  int,
  Pointer<Int64>,
);

typedef _OpenOutFunc = Int64 Function(Pointer<Utf8>, Int64, Int64, Int64, Int64);
typedef _OpenOut = int Function(Pointer<Utf8>, int, int, int, int);

typedef _Int2Func = Int64 Function(Int64, Int64);
typedef _Int2 = int Function(int, int);

typedef _Int3Func = Int64 Function(Int64, Int64, Int64);
typedef _Int3 = int Function(int, int, int);

typedef _PushLaneFunc = Int64 Function(Int64, Int64, Pointer<Float>, Int64);
typedef _PushLane = int Function(int, int, Pointer<Float>, int);

typedef _LaneStatsFunc = Int64 Function(
  Int64,
  Int64,
  Pointer<Int64>,
  Pointer<Int64>,
  Pointer<Int64>,
  Pointer<Int64>,
);
typedef _LaneStats = int Function(
  int,
  int,
  Pointer<Int64>,
  Pointer<Int64>,
  Pointer<Int64>,
  Pointer<Int64>,
);

typedef _Void1Func = Void Function(Int64);
typedef _Void1 = void Function(int);

// Each lane has its own reusable reading. It contains Dart values, so closing a handle cannot leave dangling views.
class _LaneReading implements NativeLaneStats {
  @override
  int queuedMs = 0;
  @override
  bool isPlaying = false;
  @override
  int gaps = 0;
  @override
  int overflows = 0;
}

class _OutputScratch {
  final stats = calloc<Int64>(4);
  late final playing = stats + 1, gaps = stats + 2, full = stats + 3;
  final readings = [_LaneReading(), _LaneReading()];
  Pointer<Float> samples = nullptr;
  Float32List buffer = Float32List(0);

  void copy(Float32List source) {
    if (source.length > buffer.length) {
      final capacity = source.length > buffer.length * 2 ? source.length : buffer.length * 2;
      final next = calloc<Float>(capacity);
      if (samples != nullptr) calloc.free(samples);
      samples = next;
      buffer = samples.asTypedList(capacity);
    }
    buffer.setRange(0, source.length, source);
  }

  void free() {
    if (samples != nullptr) calloc.free(samples);
    calloc.free(stats);
  }
}

class LocalAudioStreamBindings implements AudioStreamBackend, OutputRouteBackend, CaptureStreamBackend {
  LocalAudioStreamBindings._() {
    final lib = _openLibrary();
    _playbackCount = lib.lookupFunction<_Int0Func, _Int0>('las_playback_device_count');
    _playbackKind = lib.lookupFunction<Int32 Function(Int32), int Function(int)>('las_playback_device_kind');
    _playbackInfo = lib.lookupFunction<_DevInfoFunc, _DevInfo>('las_playback_device_info');
    _openOutput = lib.lookupFunction<_OpenOutFunc, _OpenOut>('las_open_output');
    _setStereoMode = lib.lookupFunction<_Int2Func, _Int2>('las_set_stereo_mode');
    _pushLane = lib.lookupFunction<_PushLaneFunc, _PushLane>('las_push_lane');
    _endTurn = lib.lookupFunction<_Int2Func, _Int2>('las_end_turn');
    _clearLane = lib.lookupFunction<_Int3Func, _Int3>('las_clear_lane');
    _laneStats = lib.lookupFunction<_LaneStatsFunc, _LaneStats>('las_lane_stats');
    _outputHealthy = lib.lookupFunction<_Int1Func, _Int1>('las_output_is_healthy');
    _reroutes = lib.lookupFunction<_Int1Func, _Int1>('las_output_reroute_count');
    _closeOutput = lib.lookupFunction<_Void1Func, _Void1>('las_close_output');
    _openCapture = lib.lookupFunction<_Int2Func, _Int2>('las_open_capture');
    _captureHealthy = lib.lookupFunction<_Int1Func, _Int1>('las_capture_is_healthy');
    _dropped = lib.lookupFunction<Int64 Function(Int32), int Function(int)>('las_capture_dropped_frames');
    _readCapture = lib.lookupFunction<Int64 Function(Int64, Pointer<Int16>, Int64),
        int Function(int, Pointer<Int16>, int)>('las_read_capture');
    _closeCapture = lib.lookupFunction<_Void1Func, _Void1>('las_close_capture');
  }

  static LocalAudioStreamBindings? _instance;
  static LocalAudioStreamBindings get instance => _instance ??= LocalAudioStreamBindings._();

  static DynamicLibrary _openLibrary() {
    if (Platform.isWindows) return DynamicLibrary.open('local_audio_stream.dll');
    if (Platform.isAndroid || Platform.isLinux) return DynamicLibrary.open('liblocal_audio_stream.so');
    return DynamicLibrary.executable();
  }

  late final _Int0 _playbackCount;
  late final _Int1 _playbackKind, _dropped;
  final _outputs = <int, _OutputScratch>{};
  late final _DevInfo _playbackInfo;
  late final _OpenOut _openOutput;
  late final _Int2 _setStereoMode;
  late final _PushLane _pushLane;
  late final _Int2 _endTurn;
  late final _Int3 _clearLane;
  late final _LaneStats _laneStats;
  late final _Int1 _outputHealthy;
  late final _Int1 _reroutes, _captureHealthy;
  late final _Int2 _openCapture;
  late final int Function(int, Pointer<Int16>, int) _readCapture;
  late final _Void1 _closeCapture;
  final _captureBuffers = <int, Pointer<Int16>>{};
  static const _readSize = 16000;
  late final _Void1 _closeOutput;

  @override
  List<PlaybackDeviceInfo> listPlaybackDevices() {
    final count = _playbackCount();
    if (count <= 0) return const [];
    final idBuf = calloc<Uint8>(1024).cast<Utf8>();
    final nameBuf = calloc<Uint8>(512).cast<Utf8>();
    final isDef = calloc<Int64>(1);
    final out = <PlaybackDeviceInfo>[];
    try {
      for (var i = 0; i < count; i++) {
        if (_playbackInfo(i, idBuf, 1024, nameBuf, 512, isDef) == 0) {
          out.add(PlaybackDeviceInfo(
            id: idBuf.toDartString(),
            name: nameBuf.toDartString(),
            isDefault: isDef.value != 0,
            isHeadset: switch (_playbackKind(i)) { 2 => true, 1 => false, _ => null },
          ));
        }
      }
    } finally {
      calloc.free(idBuf);
      calloc.free(nameBuf);
      calloc.free(isDef);
    }
    return out;
  }

  @override
  int openOutput({
    String? deviceId,
    int sampleRate = 24000,
    int bufferMs = 30000,
    int prerollMs = 320,
    int stereoMode = 0,
  }) {
    final ptr = (deviceId != null && deviceId.isNotEmpty) ? deviceId.toNativeUtf8() : nullptr;
    try {
      final handle = _openOutput(ptr, sampleRate, bufferMs, prerollMs, stereoMode);
      if (handle >= 0) {
        try {
          _outputs[handle] = _OutputScratch();
        } catch (_) {
          _closeOutput(handle);
          rethrow;
        }
      }
      return handle;
    } finally {
      if (ptr != nullptr) calloc.free(ptr);
    }
  }

  @override
  void setStereoMode(int handle, int stereoMode) {
    _setStereoMode(handle, stereoMode);
  }

  @override
  int pushLane(int handle, int lane, Float32List monoSamples) {
    if (monoSamples.isEmpty) return 0;
    final scratch = _outputs[handle];
    if (scratch == null) return -1;
    scratch.copy(monoSamples);
    return _pushLane(handle, lane, scratch.samples, monoSamples.length);
  }

  @override
  void endTurn(int handle, int lane) {
    _endTurn(handle, lane);
  }

  @override
  void clearLane(int handle, int lane, {int fadeMs = 15}) {
    _clearLane(handle, lane, fadeMs);
  }

  @override
  NativeLaneStats laneStats(int handle, int lane) {
    final s = _outputs[handle];
    if (s == null || lane < 0 || lane >= s.readings.length ||
        _laneStats(handle, lane, s.stats, s.playing, s.gaps, s.full) != 0) {
      return const NativeLaneStats();
    }
    return s.readings[lane]
      ..queuedMs = s.stats.value
      ..isPlaying = s.playing.value != 0
      ..gaps = s.gaps.value
      ..overflows = s.full.value;
  }

  @override
  bool isOutputHealthy(int handle) => _outputHealthy(handle) == 1;

  @override
  int outputRerouteCount(int handle) => _reroutes(handle);

  @override
  Future<int> openCapture({int sampleRate = 16000, int bufferMs = 1000}) async {
    final handle = await _openInWorker(sampleRate, bufferMs);
    if (handle >= 0) _captureBuffers[handle] = calloc<Int16>(_readSize);
    return handle;
  }

  static Future<int> _openInWorker(int rate, int ms) =>
      Isolate.run(() => LocalAudioStreamBindings.instance._openCapture(rate, ms));

  @override
  Uint8List readCapture(int handle) {
    final ptr = _captureBuffers[handle];
    if (ptr == null) throw StateError('The microphone is closed.');
    final n = _readCapture(handle, ptr, _readSize);
    if (n < 0) throw StateError('The microphone stopped.');
    return Uint8List.fromList(ptr.cast<Uint8>().asTypedList(n * 2));
  }

  @override
  bool isCaptureHealthy(int handle) => _captureHealthy(handle) == 1;

  @override
  int captureDroppedFrames(int handle) => _dropped(handle);

  @override
  void closeCapture(int handle) {
    _closeCapture(handle);
    final buffer = _captureBuffers.remove(handle);
    if (buffer != null) calloc.free(buffer);
  }

  @override
  void closeOutput(int handle) {
    try {
      _closeOutput(handle);
    } finally {
      _outputs.remove(handle)?.free();
    }
  }
}
