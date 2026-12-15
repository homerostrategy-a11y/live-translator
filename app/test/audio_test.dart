import 'dart:async';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/audio/mic.dart';
import 'package:live_translator_2/audio/mixer.dart';
import 'package:live_translator_2/config/settings.dart';
import 'package:live_translator_2/pipeline/audio_ring.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:local_audio_stream/local_audio_stream.dart';
import 'package:record/record.dart';

import 'fakes/harness.dart';

/// The `record` plugin's platform without a device: one take at a time, with its states and ends.
class FakeRecordPlatform extends RecordPlatform {
  late StreamController<RecordState> states;
  late StreamController<RecordStop> stops;
  final List<RecordConfig> configs = [];
  StreamController<Uint8List>? take;
  bool permission = true;
  int stopCalls = 0;
  int disposeCalls = 0;

  @override
  Future<void> create(String recorderId) async {
    // record subscribes once per native channel. Let fakeAsync drive the cancellation futures it awaits.
    states = StreamController<RecordState>(onCancel: () => Future<void>.value());
    stops = StreamController<RecordStop>(onCancel: () => Future<void>.value());
  }

  @override
  Future<bool> hasPermission(String recorderId, {bool request = true}) async => permission;

  /// Ends the take, as the platform does.
  @override
  Future<String?> stop(String recorderId) async {
    stopCalls++;
    unawaited(take?.close());
    return null;
  }

  @override
  Future<void> dispose(String recorderId) async => disposeCalls++;

  @override
  Future<Stream<Uint8List>> startStream(String recorderId, RecordConfig config) async {
    configs.add(config);
    return (take = StreamController<Uint8List>()).stream;
  }

  @override
  Future<bool> isRecording(String recorderId) async => take?.isClosed == false;

  @override
  Future<bool> isPaused(String recorderId) async => false;

  @override
  Stream<RecordState> onStateChanged(String recorderId) => states.stream;

  @override
  Stream<RecordStop> onStopped(String recorderId) => stops.stream;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StuckRecorder extends FakeRecordPlatform {
  String? stuck;
  bool attempted = false;

  Future<T> _reply<T>(String operation, Future<T> Function() normal) {
    if (stuck != operation) return normal();
    attempted = true;
    return Completer<T>().future;
  }

  @override
  Future<bool> isRecording(String id) =>
      stuck == 'isPaused' ? Future.value(false) : _reply('isRecording', () => super.isRecording(id));
  @override
  Future<bool> isPaused(String id) => _reply('isPaused', () => super.isPaused(id));
  @override
  Future<String?> stop(String id) => _reply('stop', () => super.stop(id));
  @override
  Future<void> dispose(String id) => _reply('dispose', () => super.dispose(id));
}

class _Capture implements CaptureStreamBackend {
  final opening = Completer<int>(), driverTeardown = Completer<void>();
  final packets = <Uint8List>[];
  final closed = <int>[];
  bool healthy = true;
  @override
  Future<int> openCapture({int sampleRate = 16000, int bufferMs = 1000}) {
    expect((sampleRate, bufferMs), (16000, 1000));
    return opening.future;
  }
  @override
  Uint8List readCapture(int handle) => packets.isEmpty ? Uint8List(0) : packets.removeAt(0);
  @override
  int captureDroppedFrames(int handle) => 0;
  @override
  bool isCaptureHealthy(int handle) => healthy;
  @override
  void closeCapture(int handle) {
    closed.add(handle);
    unawaited(driverTeardown.future); // the detached driver can remain stuck indefinitely
  }
}

Uint8List pcmOf(List<int> samples) {
  final d = ByteData(samples.length * 2);
  for (var i = 0; i < samples.length; i++) {
    d.setInt16(i * 2, samples[i], Endian.little);
  }
  return d.buffer.asUint8List();
}

List<int> samplesOf(Uint8List pcm) {
  final d = ByteData.sublistView(pcm);
  return [for (var i = 0; i < pcm.length ~/ 2; i++) d.getInt16(i * 2, Endian.little)];
}

void main() {
  group('The mixer wrapper', () {
    test('a healthy reroute keeps feeding History on the same handle and detects a Greek combo jack', () {
      fakeAsync((async) {
        final audio = FakeAudio(FakeClock(async));
        final sink = MixerSink(backend: audio, followDefault: true);
        expect(sink.playPcm(voicePcm(4000), voiceSampleRate, Lang.zh), isTrue);
        final generation = sink.output;
        audio.devices = const [PlaybackDeviceInfo(id: 'jack', name: 'Ηχεία / Ακουστικά (Realtek)', isDefault: true)];
        audio.reroutes++;
        expect(sink.fault, isNull);
        expect(sink.fellBackToSpeaker, isTrue);
        async.elapse(const Duration(seconds: 4));
        expect([sink.output, audio.opens, audio.closes, audio.pushedMs[0], audio.endTurns[0]],
            [generation, 1, 0, 4000, 1]);
        sink.close();
      });
    });
    test('opens the chosen device with the ear split, Chinese voice on lane 0 and English on lane 1', () {
      fakeAsync((async) {
        final audio = FakeAudio(FakeClock(async));
        final sink = MixerSink(backend: audio);
        expect(sink.devices().map((d) => d.name), ['Speakers', 'Headset']);
        expect(sink.open(deviceId: 'dev-headset', split: EarSplit.enLeft), isTrue);
        expect([audio.openedDevice, audio.stereoMode], ['dev-headset', 2]);
        expect(audio.openedRate, 24000, reason: 'the voices speak 24 kHz PCM (README section 3)');
        sink.setSplit(EarSplit.both);
        expect(audio.stereoMode, 0);
        sink.open(split: EarSplit.zhLeft);
        expect([audio.openedDevice, audio.stereoMode, audio.closes], [null, 1, 1]);

        expect(sink.push(Lang.zh, voicePcm(200)), isTrue);
        expect(sink.push(Lang.en, voicePcm(100)), isTrue);
        expect(audio.pushedMs, [200, 100]);
        expect([sink.queuedMs(Lang.zh), sink.queuedMs(Lang.en)], [200, 100]);
        sink.endSentence(Lang.en);
        sink.clear(Lang.zh);
        expect([audio.endTurns, audio.clears], [
          [0, 1],
          [1, 0],
        ]);
        audio.refusePushes = true;
        expect(sink.push(Lang.zh, voicePcm(100)), isFalse);
        expect(sink.refusedPushes, 1);
        expect(sink.push(Lang.zh, Uint8List(1)), isFalse);
        sink.close();
        expect(sink.isOpen, isFalse);
        expect(sink.push(Lang.zh, voicePcm(100)), isFalse);
        expect(sink.refusedPushes, 3);
      });
    });

    test('an output whose device stopped says so, and is opened again as it was', () {
      fakeAsync((async) {
        final audio = FakeAudio(FakeClock(async));
        final sink = MixerSink(backend: audio, followDefault: true);
        expect([sink.output, sink.fault], [-1, null], reason: 'never asked for: what it is given is dropped');
        sink.open(deviceId: 'dev-headset', split: EarSplit.enLeft);
        sink.setSplit(EarSplit.both);
        expect([sink.output, sink.fault], [1, null]);

        audio
          ..stop()
          ..openResult = -3;
        expect([sink.output, sink.fault], [0, 'stopped']);
        expect(sink.reopen(), isFalse);
        expect([sink.output, sink.fault, sink.isOpen, audio.closes], [0, 'closed', false, 1]);
        sink.push(Lang.zh, voicePcm(200));
        expect([audio.pushes, sink.queuedMs(Lang.zh)], [0, 0]);
        audio.openResult = 3;
        expect(sink.reopen(), isTrue);
        expect([sink.output, sink.fault, audio.openedDevice, audio.stereoMode], [3, null, 'dev-headset', 0],
            reason: 'the same device, the ears as they were last set, and another output than the first');
        sink.close();
        expect([sink.output, sink.fault], [-1, null]);
      });
    });

    test('an output on the system default follows it to another device, where it is set to', () {
      fakeAsync((async) {
        final audio = FakeAudio(FakeClock(async));
        final following = MixerSink(backend: audio, followDefault: true)..open();
        final chosen = MixerSink(backend: audio, followDefault: true)..open(deviceId: 'dev-speakers');
        final staying = MixerSink(backend: audio, followDefault: false)..open();
        audio.devices = const [
          PlaybackDeviceInfo(id: 'dev-speakers', name: 'Speakers', isDefault: false),
          PlaybackDeviceInfo(id: 'dev-headset', name: 'Headset', isDefault: true),
        ];
        expect([following.fault, chosen.fault, staying.fault], ['moved', null, null]);
        expect(following.reopen(), isTrue);
        expect(following.fault, isNull);
        audio.devices = const [];
        expect(following.fault, isNull, reason: 'a list without a default moves nothing');
      });
    });

    test('refused pushes are counted from one open to the next, a reopening included', () {
      fakeAsync((async) {
        final audio = FakeAudio(FakeClock(async))..refusePushes = true;
        final sink = MixerSink(backend: audio)..open();
        sink.push(Lang.zh, voicePcm(200));
        sink.reopen();
        sink.push(Lang.en, voicePcm(200));
        expect(sink.refusedPushes, 2);
        sink.open();
        expect(sink.refusedPushes, 0);
      });
    });

    test('turns PCM16 into floats with the gain and a soft limit', () {
      final f = toFloat(pcmOf([0, 16384, -16384, 32767]), 1.5);
      expect(f[0], 0);
      expect(f[1], closeTo(0.75, 1e-6));
      expect(f[2], closeTo(-0.75, 1e-6));
      expect(f[3], inExclusiveRange(0.85, 0.98));
    });

    test('resamples 16 kHz source audio to the voice rate', () {
      final out = samplesOf(resamplePcm16(pcmOf([0, 300, 600, 900]), 16000, 24000));
      expect(out, [0, 200, 400, 600, 800, 900]);
    });

    test('replays a saved WAV in pieces on the ear of its language, then ends it', () {
      fakeAsync((async) {
        final audio = FakeAudio(FakeClock(async));
        final sink = MixerSink(backend: audio);
        final wav = wavBytes(Uint8List(16000 * 2 * 3), 16000); // 3 s of 16 kHz source audio
        expect(sink.playWav(wav, Lang.en), isTrue);
        expect(audio.opens, 1);
        expect(audio.pushedMs[1], 2000);
        async.elapse(const Duration(seconds: 2));
        expect(audio.pushedMs[1], 3000);
        expect(audio.endTurns[1], 1);
        expect(async.pendingTimers, isEmpty);
        expect(sink.playWav(Uint8List(10), Lang.en), isFalse);
      });
    });

    test('a replay on the other ear ends the one in progress: one clip at a time', () {
      fakeAsync((async) {
        final audio = FakeAudio(FakeClock(async));
        final sink = MixerSink(backend: audio);
        expect(sink.playPcm(Uint8List(16000 * 2 * 5), 16000, Lang.en), isTrue); // Heard: 5 s on the English ear
        async.elapse(const Duration(milliseconds: 100));
        expect(audio.queuedMs(1), 1900);
        expect(sink.playPcm(Uint8List(16000 * 2 * 1), 16000, Lang.zh), isTrue); // then Voice: 1 s on the Chinese ear
        expect([audio.queuedMs(1), audio.queuedMs(0)], [0, 1000], reason: 'the English clip no longer sounds');
        async.elapse(const Duration(seconds: 2));
        expect(audio.pushedMs[1], 2000, reason: 'nothing more of the English clip was fed');
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('a replay whose output stops ends its feed, and the next replay opens the output again', () {
      fakeAsync((async) {
        final audio = FakeAudio(FakeClock(async));
        final sink = MixerSink(backend: audio);
        final wav = wavBytes(Uint8List(16000 * 2 * 3), 16000); // 3 s of 16 kHz source audio
        expect(sink.playWav(wav, Lang.en), isTrue);
        audio.stop(); // the earbuds drop: the lane no longer drains
        final reads = audio.statsReads;
        async.elapse(const Duration(minutes: 10));
        expect(async.pendingTimers, isEmpty, reason: 'the feed ended with the output');
        expect(audio.statsReads - reads, lessThan(5));
        expect(sink.isOpen, isFalse);
        expect(sink.playWav(wav, Lang.en), isTrue);
        expect([audio.opens, audio.stopped, audio.pushedMs[1]], [2, false, 4000], reason: 'opened again, 2 s fed');
      });
    });

    // Last corrections, Q-C.
    test('a replay after the output stopped opens it again on its own device and ears, not the defaults', () {
      fakeAsync((async) {
        final audio = FakeAudio(FakeClock(async));
        final sink = MixerSink(backend: audio);
        expect(sink.open(deviceId: 'dev-headset', split: EarSplit.enLeft), isTrue);
        audio.stop(); // the headset drops: the output is open but not healthy
        expect(sink.playPcm(Uint8List(16000 * 2), 16000, Lang.en), isTrue);
        expect([audio.opens, audio.openedDevice, audio.stereoMode], [2, 'dev-headset', EarSplit.enLeft.nativeMode]);
        expect(sink.output, 2, reason: 'still the output asked for, opened a second time');
        sink.close();
        expect(sink.playPcm(Uint8List(16000 * 2), 16000, Lang.en), isTrue);
        expect([audio.opens, audio.openedDevice, audio.stereoMode], [3, 'dev-headset', EarSplit.enLeft.nativeMode],
            reason: 'one that was closed was opened before too');
        final fresh = MixerSink(backend: audio);
        expect(fresh.playPcm(Uint8List(16000 * 2), 16000, Lang.en), isTrue);
        expect([audio.opens, audio.openedDevice, audio.stereoMode], [4, null, EarSplit.zhLeft.nativeMode],
            reason: 'one never opened gets the defaults');
        fresh.close();
        sink.close();
        async.elapse(const Duration(seconds: 2));
      });
    });
  });

  group('The microphone', () {
    test('Windows captures PCM16 with 80 Hz filtering and 3x gain, draining the last packet before detach', () {
      fakeAsync((async) {
        expect(defaultMic(windows: true), isA<NativeCaptureMic>());
        final capture = _Capture()..opening.complete(7);
        final mic = NativeCaptureMic(backend: capture);
        final frames = <Uint8List>[];
        var ended = false, stopped = false;
        unawaited(mic.start().then((s) => s.listen(frames.add, onDone: () => ended = true)));
        capture.packets.add(pcmOf(List.filled(1280, 2000)));
        async.elapse(const Duration(milliseconds: 20));
        expect(samplesOf(frames.single).first, 5817);
        expect(samplesOf(frames.single).last, 0);
        capture.packets.add(pcmOf([-2000, 2000]));
        unawaited(mic.stop().then((_) => stopped = true));
        async.flushMicrotasks();
        expect([stopped, ended, capture.closed, frames.length], [true, true, [7], 2]);
        expect(frames.last, hasLength(2560));
        expect(samplesOf(frames.last).first, lessThan(0));
        expect(samplesOf(frames.last).skip(2), everyElement(0));
        expect(async.pendingTimers, isEmpty);
        expect(capture.driverTeardown.isCompleted, isFalse);
      });
    });

    test('capture lost while polling ends the stream, and an open completing after Stop is detached', () {
      fakeAsync((async) {
        final capture = _Capture()..opening.complete(11);
        final mic = NativeCaptureMic(backend: capture);
        var lost = false, ended = false;
        unawaited(mic.start().then((s) =>
            s.listen(null, onError: (Object _) => lost = true, onDone: () => ended = true)));
        capture.healthy = false;
        async.elapse(const Duration(milliseconds: 20));
        expect([lost, ended, capture.closed], [true, true, [11]]);
        final delayed = _Capture(), next = NativeCaptureMic(backend: delayed);
        var cancelled = false;
        unawaited(next.start().then<void>((_) {}, onError: (Object _) => cancelled = true));
        async.flushMicrotasks();
        unawaited(next.stop());
        delayed.opening.complete(12);
        async.flushMicrotasks();
        expect([cancelled, delayed.closed, async.pendingTimers.isEmpty], [true, [12], true]);
      });
    });
    for (final operation in ['isRecording', 'isPaused', 'stop', 'dispose']) {
      test('a stuck native $operation still releases the caller and closes microphone reports', () {
        fakeAsync((async) {
          final platform = _StuckRecorder();
          RecordPlatform.instance = platform;
          final mic = RecordMic(windows: false);
          var done = false, closed = false;
          mic.reports.listen(null, onDone: () => closed = true);
          unawaited(mic.start().then((stream) => stream.listen(null)));
          async.elapse(Duration.zero);
          expect(platform.configs, hasLength(1));
          platform.stuck = operation;
          unawaited(mic.dispose().then((_) => done = true));
          async.elapse(const Duration(milliseconds: 1999));
          expect([platform.attempted, done, closed], [true, false, false]);
          // Dispose is the last native call. Earlier stalls can leave further calls queued on record's semaphore.
          async.elapse(operation == 'dispose' ? const Duration(milliseconds: 1) : const Duration(seconds: 5));
          expect([done, closed], [true, true]);
        });
      });
    }

    test('tells what its capture does by itself, and can be opened again in the call', () async {
      final platform = FakeRecordPlatform();
      RecordPlatform.instance = platform;
      var before = 0;
      final mic = RecordMic(windows: false, beforeCapture: () async => before++);
      final reports = <String>[];
      mic.reports.listen(reports.add);

      final frames = <Uint8List>[];
      var ended = false;
      (await mic.start()).listen(frames.add, onDone: () => ended = true);
      final config = platform.configs.single;
      expect([config.audioInterruption, config.audioRouteChange],
          [AudioInterruptionMode.none, AudioRouteChangeMode.follow]);
      platform.states.add(RecordState.record);
      platform.take!.add(Uint8List(2560 + 100));
      platform.states.add(RecordState.pause); // a phone call takes the microphone
      platform.states.add(RecordState.record); // and gives it back
      platform.take!.add(Uint8List(2560));
      await pumpEventQueue();
      expect(reports, ['record', 'pause', 'record']);
      expect(frames.map((f) => f.length), [2560, 2560], reason: 'whole 80 ms frames, the rest kept');

      // The platform ends the take by itself: the stream ends, and the reason is told.
      platform.states.add(RecordState.stop);
      platform.stops.add(const RecordStop(reason: RecordStopReason.error, error: 'device gone'));
      unawaited(platform.take!.close());
      await pumpEventQueue();
      expect(ended, isTrue);
      expect(reports.sublist(3), ['stop', 'ended: error device gone']);

      final again = await mic.start();
      again.listen(frames.add);
      platform.take!.add(Uint8List(2560));
      platform.stops.add(const RecordStop(reason: RecordStopReason.stop)); // the app's own stop is no report
      await pumpEventQueue();
      expect([frames.length, platform.configs.length, before, reports.length], [4, 2, 1, 5],
          reason: 'a second take; the hook before capture ran once');
    });

    test('captures what the pipeline counts on: 16 kHz mono PCM16, and on Android the plain built-in path', () async {
      final platform = FakeRecordPlatform();
      RecordPlatform.instance = platform;
      final mic = RecordMic(windows: false);
      await mic.start();
      final c = platform.configs.single;
      // README section 3: the sample clock counts 16 kHz mono samples. RecordMic's own text: the
      // platform's noise suppression and gain, no echo cancelling with a headset, and on Android
      // the plain microphone source in normal audio mode with no Bluetooth handling, so that
      // earbuds stay in stereo and the ear split works.
      expect([c.encoder, c.sampleRate, c.numChannels], [AudioEncoder.pcm16bits, 16000, 1]);
      expect([c.echoCancel, c.noiseSuppress, c.autoGain], [false, true, true]);
      final a = c.androidConfig;
      expect([a.manageBluetooth, a.audioSource, a.audioManagerMode],
          [false, AndroidAudioSource.mic, AudioManagerMode.modeNormal]);
    });

    test('stops its take, lets the recorder go, and opens no capture without the permission', () async {
      final platform = FakeRecordPlatform();
      RecordPlatform.instance = platform;
      final mic = RecordMic(windows: false);
      var ended = false;
      var reportsClosed = false;
      mic.reports.listen(null, onDone: () => reportsClosed = true);
      (await mic.start()).listen(null, onDone: () => ended = true);
      await mic.stop();
      await pumpEventQueue();
      expect([platform.stopCalls, ended], [1, true], reason: 'the take was stopped, and its stream ended');
      await mic.dispose();
      await pumpEventQueue();
      expect([platform.stopCalls, platform.disposeCalls, reportsClosed], [1, 1, true],
          reason: 'nothing left to stop; the recorder let go; no more reports');

      platform.permission = false;
      final refused = RecordMic(windows: false);
      final refusal = isA<StateError>().having((e) => e.message, 'message', contains('permission'));
      await expectLater(refused.start(), throwsA(refusal));
      expect(platform.configs, hasLength(1), reason: 'no capture was opened without the permission');
    });
  });

  group('The microphone frames (as Live Translator 1)', () {
    test('flush emits a partial frame exactly once and pads after the last complete sample', () {
      final f = MicFrames(gain: 1, highPass: false);
      f.process(Uint8List.fromList([1, 0, 255, 255, 12]));
      final samples = samplesOf(f.flush().single);
      expect(samples, hasLength(1280));
      expect(samples.take(2), [1, -1]);
      expect(samples.skip(2), everyElement(0));
      expect(f.flush(), isEmpty);
    });
    test('cut packets of any size into whole 80 ms frames, in order, keeping the rest for the next', () {
      final frames = MicFrames(gain: 1.0, highPass: false);
      final input = pcmOf([for (var i = 0; i < 3000; i++) i - 1500]);
      final out = [
        for (final (from, to) in [(0, 999), (999, 2560), (2560, 2561), (2561, 6000)])
          ...frames.process(Uint8List.sublistView(input, from, to)),
      ];
      expect(out.map((f) => f.length), [2560, 2560]);
      expect([for (final f in out) ...samplesOf(f)], samplesOf(input).take(2560));
      expect(frames.process(Uint8List(0)), isEmpty);
      frames.reset();
      expect(frames.process(Uint8List(2000)), isEmpty, reason: 'Start drops the 880 bytes an earlier call left');
    });

    test('a high-pass filter takes out a steady offset, and the gain is soft-limited, never clipped', () {
      final steady = [for (final f in MicFrames(gain: 1.0).process(pcmOf(List.filled(2560, 8000)))) ...samplesOf(f)];
      expect(steady.first, 7756);
      expect(steady.skip(400).every((s) => s == 0), isTrue, reason: 'gone within 25 ms');
      final quiet = MicFrames(highPass: false).process(pcmOf(List.filled(1280, 2000))).single;
      expect(samplesOf(quiet).toSet(), {6000}, reason: 'Windows: three times as loud');
      final loud = samplesOf(MicFrames(highPass: false).process(pcmOf(List.filled(1280, 30000))).single).toSet();
      expect(loud.single, inExclusiveRange(30000, 32767));
    });
  });

  group('The audio ring', () {
    test('keeps the last 60 s by sample index; older audio is gone', () {
      final ring = AudioRing(seconds: 1, sampleRate: 10);
      ring.add(MicFrame(pcmOf(List.generate(8, (i) => i)), 0));
      ring.add(MicFrame(pcmOf(List.generate(8, (i) => 8 + i)), 8));
      expect([ring.start, ring.end, ring.bytes], [6, 16, 20]);
      expect(samplesOf(ring.slice(0, 9)), [6, 7, 8]);
      expect(samplesOf(ring.slice(14, 99)), [14, 15]);
      expect(ring.framesFrom(10, chunk: 4).map((f) => [f.firstSample, f.sampleCount]), [
        [10, 4],
        [14, 2],
      ]);
    });

    test('a gap in the frames reads as silence, and frames at odd byte offsets are read right', () {
      final ring = AudioRing(seconds: 1, sampleRate: 10);
      final backing = Uint8List(7)..setRange(1, 7, pcmOf([5, -6, 7]));
      ring.add(MicFrame(Uint8List.sublistView(backing, 1), 0));
      ring.add(MicFrame(pcmOf([9]), 5));
      expect(samplesOf(ring.slice(0, 6)), [5, -6, 7, 0, 0, 9]);
    });

    test('60 s of microphone audio is 1.9 MB, whatever the call length', () {
      final ring = AudioRing();
      final frame = Uint8List(3200);
      for (var i = 0; i < 700; i++) {
        ring.add(MicFrame(frame, i * 1600));
      }
      expect(ring.bytes, 60 * 16000 * 2);
      expect(ring.end - ring.start, 60 * 16000);
    });
  });
}
