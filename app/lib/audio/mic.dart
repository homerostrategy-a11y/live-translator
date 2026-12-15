import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:local_audio_stream/local_audio_stream.dart';
import 'package:record/record.dart';

import '../pipeline/devices.dart';
import '../pipeline/stages.dart';
export 'package:local_audio_stream/local_audio_stream.dart' show MicFrames;

MicSource defaultMic({bool? windows, Future<void> Function()? beforeCapture, bool speakerMode = false}) =>
    (windows ?? Platform.isWindows) ? NativeCaptureMic() : RecordMic(beforeCapture: beforeCapture,
        windows: false, speakerMode: speakerMode);

class NativeCaptureMic extends NativeCaptureStream implements ReportingMic, DisposableMic {
  NativeCaptureMic({super.backend});
}

/// 16 kHz capture through record. Android uses normal mode for A2DP and communication mode for the speaker.
class RecordMic implements ReportingMic, RoutableMic, DisposableMic, PermissionMic {
  RecordMic({bool? windows, this.beforeCapture, this.speakerMode = false})
      : _gain = (windows ?? Platform.isWindows) ? 3.0 : 1.0;

  /// Starts the foreground service after permission, before the first capture.
  final Future<void> Function()? beforeCapture;
  @override
  bool speakerMode;
  final double _gain;
  int _take = 0;
  bool _opening = false;
  final AudioRecorder _recorder = AudioRecorder();
  final StreamController<String> _reports = StreamController<String>.broadcast();
  bool _listening = false;
  static const _limit = Duration(seconds: 2);
  @override
  Stream<String> get reports => _reports.stream;
  void _report(String value) { if (!_reports.isClosed) _reports.add(value); }

  void _listen() {
    if (_listening) return;
    _listening = true;
    _recorder.onStateChanged().listen((s) => _report(s.name), onError: (Object e) => _report('error: $e'));
    _recorder.onStopped().listen((s) {
      if (s.reason != RecordStopReason.stop) _report('ended: ${s.reason.name} ${s.error ?? ''}'.trim());
    });
  }

  @override
  Future<void> requestPermission() async {
    if (!await _recorder.hasPermission()) throw StateError('The microphone permission was not given.');
  }

  @override
  Future<Stream<Uint8List>> start() async {
    final take = _take;
    await requestPermission();
    _checkTake(take);
    return startPermitted();
  }

  void _checkTake(int take) {
    if (take != _take) throw StateError('The microphone open was cancelled.');
  }

  @override
  Future<Stream<Uint8List>> startPermitted() async {
    if (_opening) throw StateError('The microphone is still opening.');
    _opening = true;
    final take = ++_take;
    return _open(take, speakerMode).whenComplete(() => _opening = false).timeout(const Duration(seconds: 3),
        onTimeout: () {
          if (take == _take) _take++;
          throw TimeoutException('Opening the microphone exceeded 3000 ms.');
        });
  }

  Future<Stream<Uint8List>> _open(int take, bool useSpeaker) async {
    if (!_listening) await beforeCapture?.call();
    _checkTake(take);
    _listen();
    final inputs = Platform.isAndroid ? await _recorder.listInputDevices() : const <InputDevice>[];
    _checkTake(take);
    final raw = await _recorder.startStream(RecordConfig(
      encoder: AudioEncoder.pcm16bits,
      sampleRate: 16000,
      numChannels: 1,
      device: inputs.where((d) => d.type == InputDeviceType.builtIn).firstOrNull,
      echoCancel: useSpeaker,
      noiseSuppress: true,
      autoGain: true,
      androidConfig: AndroidRecordConfig(
        manageBluetooth: false,
        speakerphone: useSpeaker,
        audioSource: useSpeaker ? AndroidAudioSource.voiceCommunication : AndroidAudioSource.mic,
        audioManagerMode: useSpeaker ? AudioManagerMode.modeInCommunication : AudioManagerMode.modeNormal,
      ),
      audioInterruption: AudioInterruptionMode.none,
      audioRouteChange: AudioRouteChangeMode.follow,
    ));
    if (_take != take) {
      await atMost(_recorder.stop(), _limit);
      _checkTake(take);
    }
    return MicFrames(gain: _gain).bind(raw);
  }

  @override
  Future<void> stop() async {
    _take++;
    try {
      final recording = await atMost(_recorder.isRecording(), _limit);
      if (recording != false || await atMost(_recorder.isPaused(), _limit) != false) {
        await atMost(_recorder.stop(), _limit);
      }
    } catch (_) {}
  }

  @override
  Future<void> dispose() async {
    try {
      await stop();
      await atMost(_recorder.dispose(), _limit);
    } catch (_) {} finally {
      unawaited(_reports.close());
    }
  }
}
