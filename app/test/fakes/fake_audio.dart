import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:live_translator_2/pipeline/clock.dart';
import 'package:live_translator_2/pipeline/devices.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:local_audio_stream/local_audio_stream.dart';

/// The microphone's test signal: sample i always has the same value, so replayed audio can be
/// checked against what was captured.
int micPattern(int i) => (i * 7) % 2000 - 1000;

/// Samples of [frame] that differ from [micPattern].
int badSamples(MicFrame frame, {int gain = 1}) {
  final d = ByteData.sublistView(frame.pcm16);
  var bad = 0;
  for (var i = 0; i < frame.sampleCount; i++) {
    if (d.getInt16(i * 2, Endian.little) != gain * micPattern(frame.firstSample + i)) bad++;
  }
  return bad;
}

/// A microphone that delivers [frameMs] frames of [micPattern] on fake time. The system can take
/// it [away] (a phone call), and its capture can [end] or [fail] by itself.
class FakeMic implements ReportingMic {
  FakeMic({this.frameMs = 100, this.gain = 1});

  final int frameMs;
  /// The default pattern has RMS 0.0176. Double it to simulate speech above the Stop threshold.
  final int gain;
  StreamController<Uint8List>? _out;
  final StreamController<String> _reports = StreamController<String>.broadcast();
  Timer? _timer;
  int _next = 0;
  int starts = 0;
  int stops = 0;
  bool failStart = false;

  /// The next n starts fail, each with [startError].
  int failStarts = 0;
  String startError = 'microphone busy (fake)';

  /// How long a start and a stop take.
  Duration startDelay = Duration.zero, stopDelay = Duration.zero;

  /// While true no samples come, and none are made up for that time afterwards.
  bool away = false;
  bool silenced = false;

  /// Samples delivered so far.
  int get delivered => _next;

  /// What the capture says about itself, as the real microphone does.
  @override
  Stream<String> get reports => _reports.stream;

  void report(String what) => _reports.add(what);

  @override
  Future<Stream<Uint8List>> start() async {
    starts++;
    if (startDelay > Duration.zero) await Future<void>.delayed(startDelay);
    if (failStart || failStarts-- > 0) throw StateError(startError);
    final out = _out = StreamController<Uint8List>();
    _timer = Timer.periodic(Duration(milliseconds: frameMs), (_) {
      if (!away) out.add(_frame());
    });
    return out.stream;
  }

  /// The capture ends by itself: its stream closes.
  void end() {
    _timer?.cancel();
    unawaited(_out?.close()); // not awaited: see stop
  }

  /// The capture reports [error] on its stream, if it still has one.
  void fail(Object error) {
    if (_out?.isClosed == false) _out!.addError(error);
  }

  Uint8List _frame() {
    final n = frameMs * micSampleRate ~/ 1000;
    final d = ByteData(n * 2);
    for (var i = 0; i < n; i++) {
      d.setInt16(i * 2, silenced ? 0 : gain * micPattern(_next + i), Endian.little);
    }
    _next += n;
    return d.buffer.asUint8List();
  }

  @override
  Future<void> stop() async {
    stops++;
    if (stopDelay > Duration.zero) await Future<void>.delayed(stopDelay);
    _timer?.cancel();
    unawaited(_out?.close()); // not awaited: a cancelled controller's close future lives outside fake time
  }
}

/// The native mixer without a sound card: each lane plays what it was given in real (fake)
/// time, and every call is counted.
class FakeAudio implements AudioStreamBackend, OutputRouteBackend {
  FakeAudio(this.clock);

  final Clock clock;
  List<PlaybackDeviceInfo> devices = const [
    PlaybackDeviceInfo(id: 'dev-speakers', name: 'Speakers', isDefault: true),
    PlaybackDeviceInfo(id: 'dev-headset', name: 'Headset', isDefault: false),
  ];
  String? openedDevice;

  /// The sample rate the output was last opened with.
  int? openedRate;
  int? stereoMode;
  int opens = 0;
  int closes = 0;
  int pushes = 0;
  int statsReads = 0;
  int reroutes = 0;
  @override
  int outputRerouteCount(int handle) => reroutes;
  bool refusePushes = false;

  /// What [openOutput] returns: a handle, or a negative code for an output that cannot open.
  int openResult = 3;
  final List<int> endsAt = [0, 0];

  /// The device behind the output has stopped (earbuds that dropped): nothing plays any more, and
  /// what each lane held or is given stays queued, until the output is opened again.
  bool get stopped => _held != null;
  List<int>? _held;
  final List<int> pushedMs = [0, 0];
  final List<int> clears = [0, 0];
  final List<int> endTurns = [0, 0];

  int _ms(int samples) => samples * 1000 ~/ voiceSampleRate;

  @override
  List<PlaybackDeviceInfo> listPlaybackDevices() => devices;

  void stop() => _held = [queuedMs(0), queuedMs(1)];

  @override
  int openOutput(
      {String? deviceId, int sampleRate = 24000, int bufferMs = 30000, int prerollMs = 320, int stereoMode = 0}) {
    opens++;
    if (openResult < 0) return openResult;
    openedDevice = deviceId;
    openedRate = sampleRate;
    this.stereoMode = stereoMode;
    _held = null;
    endsAt.fillRange(0, 2, clock.nowMs);
    return openResult;
  }

  @override
  void setStereoMode(int handle, int stereoMode) => this.stereoMode = stereoMode;

  @override
  int pushLane(int handle, int lane, Float32List monoSamples) {
    if (refusePushes) return -1;
    pushes++;
    final ms = _ms(monoSamples.length);
    _held?[lane] += ms;
    endsAt[lane] = math.max(endsAt[lane], clock.nowMs) + ms;
    pushedMs[lane] += ms;
    return 0;
  }

  @override
  void endTurn(int handle, int lane) => endTurns[lane]++;

  @override
  void clearLane(int handle, int lane, {int fadeMs = 15}) {
    clears[lane]++;
    _held?[lane] = 0;
    endsAt[lane] = clock.nowMs;
  }

  int queuedMs(int lane) => _held?[lane] ?? math.max(0, endsAt[lane] - clock.nowMs);

  @override
  NativeLaneStats laneStats(int handle, int lane) {
    statsReads++;
    final q = queuedMs(lane);
    return NativeLaneStats(queuedMs: q, isPlaying: q > 0);
  }

  @override
  bool isOutputHealthy(int handle) => !stopped;

  @override
  void closeOutput(int handle) => closes++;
}
