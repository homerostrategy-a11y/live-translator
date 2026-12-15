import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/audio/mic.dart';
import 'package:live_translator_2/audio/mixer.dart';
import 'package:live_translator_2/config/paths.dart';
import 'package:live_translator_2/config/settings.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/session.dart';
import 'package:live_translator_2/pipeline/speaker_guard.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/pipeline/usage.dart';
import 'package:live_translator_2/ui/app.dart';
import 'package:live_translator_2/ui/controller.dart';
import 'package:live_translator_2/ui/theme.dart';
import 'package:local_audio_stream/local_audio_stream.dart';
import 'package:record/record.dart';

import 'app_smoke_test.dart' show wait;
import 'audio_test.dart' show FakeRecordPlatform;
import 'call_state_widget_test.dart' show TesterClock;
import 'fakes/harness.dart';
import 'part1_ui_skins_test.dart' show controllerFor, keyed, press;

const headset = AudioRoutingMode.headsetFullDuplex;
const speaker = AudioRoutingMode.speakerEchoGuard;
const warning = 'Listening muted while speaker plays (Echo Guard active)';

class _Mic implements MicSource {
  final packets = StreamController<Uint8List>(sync: true);
  @override
  Future<Stream<Uint8List>> start() async => packets.stream;
  @override
  Future<void> stop() async { unawaited(packets.close()); }
}

class _Listener extends FakeRecognizer {
  _Listener() : super([]);
  final frames = <MicFrame>[];
  @override
  Future<FakeConnection> connect({required int firstSample}) async {
    final conn = _Connection(this, firstSample);
    connections.add(conn);
    return conn;
  }
}

class _Connection extends FakeConnection {
  _Connection(this.listener, int first) : super(listener, first);
  final _Listener listener;
  @override
  void send(MicFrame frame) {
    listener.frames.add(frame);
    super.send(frame);
  }
}

class _Recording extends MemoryJournal {
  final pcm = BytesBuilder();
  @override
  void recordAudio(Uint8List pcm16) {
    pcm.add(pcm16);
    super.recordAudio(pcm16);
  }
}

class _OpeningRecorder extends FakeRecordPlatform {
  final opened = Completer<void>();
  @override
  Future<Stream<Uint8List>> startStream(String recorderId, RecordConfig config) async {
    final stream = await super.startStream(recorderId, config);
    if (configs.length == 1) await opened.future;
    return stream;
  }
}

// Like the native mixer, a short first chunk can sit in pre-roll until more audio or endTurn arrives.
class _PrerollAudio extends FakeAudio {
  _PrerollAudio(super.clock);
  bool holding = true;
  int heldMs = 80;
  @override
  NativeLaneStats laneStats(int handle, int lane) => holding && lane == 0 && pushes > 0
      ? NativeLaneStats(queuedMs: heldMs, isPlaying: false) : super.laneStats(handle, lane);
}

class _Call {
  _Call(this.time, AudioRoutingMode mode, {FakeAudio? output, MicSource? input}) {
    final clock = FakeClock(time);
    audio = output ?? FakeAudio(clock);
    sink = MixerSink(backend: audio)..open(split: EarSplit.enLeft);
    session = Session(clock: clock, mic: input ?? mic, recognizer: listener, translator: FakeTranslator(),
        voice: FakeVoice(), sink: sink, journal: journal, audioMode: mode,
        smoothnessMode: PlaybackSmoothnessMode.instantStream);
    session.onChange = () {
      final paused = session.isMicPausedBySpeaker;
      if (paused != (changes.lastOrNull?.$2 ?? false)) changes.add((clock.nowMs, paused));
    };
    unawaited(session.start());
    time.flushMicrotasks();
  }

  final FakeAsync time;
  final mic = _Mic();
  final listener = _Listener();
  final journal = _Recording();
  final changes = <(int, bool)>[];
  late final FakeAudio audio;
  late final MixerSink sink;
  late final Session session;
  final captured = <int>[];

  void elapse(int ms) => time.elapse(Duration(milliseconds: ms));

  // An intentionally nonzero packet whose bytes and sample indices must survive the recording path.
  void frame(List<int> bytes, {required bool gated}) {
    final first = captured.length ~/ 2;
    captured.addAll(bytes);
    mic.packets.add(Uint8List.fromList(bytes));
    final f = listener.frames.last;
    expect((f.firstSample, f.endSample), (first, captured.length ~/ 2));
    expect(f.pcm16, gated ? List<int>.filled(bytes.length, 0) : bytes);
    expect(session.ring.slice(first, f.endSample), f.pcm16, reason: 'reconnects must replay the guarded signal');
    expect(session.sampleClock.samples, captured.length ~/ 2);
    expect(journal.pcm.toBytes(), captured);
  }

  void play(String id, Lang ear, int ms, {bool end = true}) {
    session.playback.open(id, ear);
    session.playback.add(id, voicePcm(ms));
    if (end) session.playback.end(id);
  }

  void stop() {
    unawaited(session.stop());
    elapse(0);
    expect(session.isMicPausedBySpeaker, isFalse);
    if (!session.stopped) elapse(1500); // Nonzero marker samples can require a final before Stop returns.
    expect(session.stopped, isTrue);
    expect(time.pendingTimers, isEmpty, reason: 'Stop itself must cancel the release tail');
  }
}

void main() {
  test('audio modes keep the v1 labels and stable IDs and restore old headset preferences', () {
    expect(AudioRoutingMode.values, [headset, speaker]);
    expect(const AppSettings().audioMode, headset);
    expect(AppSettings.fromJson({'ear_split': 'enLeft'}).audioMode, headset);
    for (final invalid in [null, 1, 'future mode']) {
      expect(AppSettings.fromJson({'audio_mode': invalid}).audioMode, headset);
    }
    for (final (mode, id, alias, label, chip, short) in [
      (headset, 'headset_full_duplex', 'headset', 'Headset (Full-Duplex)', 'Headset Mode', 'Headset'),
      (speaker, 'speaker_echo_guard', 'speaker', 'Speaker (Auto Echo-Guard)', 'Speaker · Echo Guard', 'Speaker'),
    ]) {
      expect((mode.id, mode.label, mode.chipLabel, mode.shortLabel), (id, label, chip, short));
      for (final raw in [id, alias]) {
        expect(AppSettings.fromJson({'audio_mode': raw}).audioMode, mode);
      }
      final saved = const AppSettings().copyWith(audioMode: mode).copyWith(earSplit: EarSplit.enLeft);
      expect(saved.toJson()['audio_mode'], id);
      expect(AppSettings.fromJson(saved.toJson()).earSplit, EarSplit.enLeft);
    }
  });

  test('a second burst extends a single release timer and changing mode or disposing cancels it', () {
    fakeAsync((time) {
      final clock = FakeClock(time);
      final sink = MixerSink(backend: FakeAudio(clock))..open();
      final changes = <bool>[];
      late final SpeakerGuard guard;
      guard = SpeakerGuard(clock, sink, speaker, () => changes.add(guard.paused));
      sink.push(Lang.en, voicePcm(100));
      guard.outputChanged(Lang.en);
      time.elapse(const Duration(milliseconds: 500)); // 50 ms left of the first tail
      sink.push(Lang.zh, voicePcm(200));
      guard.outputChanged(Lang.zh);
      expect(time.nonPeriodicTimerCount, 1);
      time.elapse(const Duration(milliseconds: 100));
      expect(changes, [true], reason: 'no release between the two voices');
      guard.setMode(headset);
      expect(time.pendingTimers, isEmpty);
      guard.setMode(speaker);
      expect(changes, [true, false, true], reason: 'the second voice is still sounding');
      guard.dispose();
      guard.outputChanged(Lang.en);
      expect(time.pendingTimers, isEmpty);
      expect(guard.paused, isFalse);
    });
  });

  test('both ears and the last 450 ms gate only the recognizer, even with a voice stream left open', () {
    fakeAsync((time) {
      final c = _Call(time, speaker);
      expect(c.journal.rows.first['audio_mode'], 'speaker_echo_guard');
      expect(c.audio.stereoMode, 0);
      c.frame([1, 2, 3, 4], gated: false);
      c.play('zh', Lang.zh, 300, end: false);
      c.frame([5, 6], gated: true);
      c.elapse(200);
      c.play('en', Lang.en, 500);
      c.elapse(100);
      c.session.playback.end('zh');
      c.elapse(300);
      c.frame([7, 8, 9, 10], gated: true);
      c.elapse(869);
      c.frame([11, 12], gated: true);
      expect(c.changes, [(0, true)]);
      c.elapse(1);
      expect(c.changes, [(0, true), (1470, false)]);
      c.frame([13, 14], gated: false);
      expect(c.listener.connections, hasLength(1));
      c.stop();
    });
  });

  test('live routing changes keep both the connection and the saved split and cancel the tail on Stop', () {
    fakeAsync((time) {
      final c = _Call(time, headset);
      expect(c.journal.rows.first['audio_mode'], 'headset_full_duplex');
      c.play('voice', Lang.en, 800);
      c.frame([1, 2], gated: false);
      c.elapse(100);
      c.session.setAudioMode(speaker);
      c.frame([3, 4], gated: true);
      expect(c.audio.stereoMode, 0);
      c.sink.setSplit(EarSplit.zhLeft);
      expect(c.audio.stereoMode, 0, reason: 'changing the headset preference cannot pan the speaker');
      c.session.setAudioMode(headset);
      expect(c.audio.stereoMode, 1);
      c.frame([5, 6], gated: false);
      c.session.setAudioMode(speaker);
      c.elapse(750);
      expect(c.session.isMicPausedBySpeaker, isTrue);
      c.session.setAudioMode(headset);
      c.frame([7, 8], gated: false);
      c.session.setAudioMode(speaker);
      expect(c.session.isMicPausedBySpeaker, isFalse, reason: 'no voice is sounding now');
      c.play('last', Lang.zh, 100);
      c.elapse(110);
      c.frame([9, 10], gated: true);
      expect(c.journal.traces('audio_mode').map((e) => e['mode']),
          ['speaker_echo_guard', 'headset_full_duplex', 'speaker_echo_guard', 'headset_full_duplex',
           'speaker_echo_guard']);
      c.stop();
    });
  });

  test('ending a 160 ms speaker reply pauses the mic before the first output callback', () {
    fakeAsync((time) {
      final audio = _PrerollAudio(FakeClock(time))..heldMs = 160;
      final c = _Call(time, speaker, output: audio);
      c.play('好。', Lang.zh, 160, end: false);
      expect(c.session.isMicPausedBySpeaker, isFalse);
      c.frame([1, 2], gated: false);

      c.session.playback.end('好。');
      expect(audio.endTurns[0], 1);
      expect(audio.laneStats(audio.openResult, 0).isPlaying, isFalse);
      expect(c.session.isMicPausedBySpeaker, isTrue);
      c.frame([3, 4], gated: true);

      audio.holding = false;
      c.elapse(160 + 450);
      expect(c.session.isMicPausedBySpeaker, isFalse);
      c.frame([5, 6], gated: false);
      c.stop();
    });
  });

  test('speaker readiness is consumed once and clear discards pending pushes and releases', () {
    fakeAsync((time) {
      final audio = _PrerollAudio(FakeClock(time))..heldMs = 240;
      final sink = MixerSink(backend: audio)..open()..setSpeakerMode(true);
      const lane = Lang.zh;
      sink.push(lane, voicePcm(240));
      sink.endSentence(lane);
      expect(sink.soundingMs(lane), 240);
      expect(sink.soundingMs(lane), 0, reason: 'one observation consumes both readiness flags');

      sink.push(lane, voicePcm(240));
      sink.endSentence(lane);
      sink.clear(lane);
      expect(sink.soundingMs(lane), 0, reason: 'native stats still report the old queue after clear');
      sink.close();
    });
  });

  test('buffered, refused and lost audio cannot hold the microphone closed', () {
    fakeAsync((time) {
      final audio = _PrerollAudio(FakeClock(time));
      final c = _Call(time, speaker, output: audio);
      c.play('held', Lang.zh, 80, end: false);
      c.elapse(1200);
      expect(c.changes, isEmpty, reason: 'native pre-roll is still waiting');
      audio.heldMs = 300;
      c.session.playback.add('held', voicePcm(220)); // pre-roll is ready, but this output never starts
      expect(c.session.isMicPausedBySpeaker, isTrue, reason: 'cover the first native output callback');
      c.elapse(1000);
      expect(c.session.isMicPausedBySpeaker, isFalse, reason: 'a stalled native queue cannot renew the tail');
      audio.holding = false;
      c.session.playback.cancel('held');
      audio.refusePushes = true;
      c.play('full', Lang.zh, 500);
      expect(c.session.isMicPausedBySpeaker, isFalse);
      audio.refusePushes = false;
      c.play('long', Lang.en, 3000);
      c.elapse(320); // the opposite lane observes the speaker-switch gap before this cut
      c.session.playback.cancel('long');
      c.elapse(449);
      expect(c.session.isMicPausedBySpeaker, isTrue);
      c.elapse(1);
      expect(c.session.isMicPausedBySpeaker, isFalse, reason: 'uses the cut time, not the original 3 s');
      c.play('lost', Lang.en, 3000);
      audio.stop();
      c.elapse(100); // playback observes the missing output at its next tick
      c.elapse(450);
      expect(c.session.isMicPausedBySpeaker, isFalse);
      c.stop();
    });
  });

  test('a running capture applies Android speakerphone and AEC and restores the headset profile', () {
    fakeAsync((time) {
      final original = RecordPlatform.instance;
      final platform = FakeRecordPlatform();
      RecordPlatform.instance = platform;
      try {
        final mic = RecordMic(speakerMode: true);
        final c = _Call(time, speaker, input: mic);
        void check(bool enabled) {
          final config = platform.configs.last, android = config.androidConfig;
          expect([config.echoCancel, config.noiseSuppress, config.autoGain], [enabled, true, true]);
          expect([android.manageBluetooth, android.speakerphone, android.audioSource, android.audioManagerMode],
              [false, enabled, enabled ? AndroidAudioSource.voiceCommunication : AndroidAudioSource.mic,
               enabled ? AudioManagerMode.modeInCommunication : AudioManagerMode.modeNormal]);
        }
        check(true);
        c.session.setAudioMode(headset);
        time.flushMicrotasks();
        check(false);
        c.session.setAudioMode(speaker);
        time.flushMicrotasks();
        check(true);
        expect(platform.configs, hasLength(3));
        expect(c.listener.connections, hasLength(1));
        c.stop();
        unawaited(mic.dispose());
        time.flushMicrotasks();
      } finally {
        RecordPlatform.instance = original;
      }
    });
  });

  test('a route switch while the recorder is opening starts just one listener on the latest profile', () {
    fakeAsync((time) {
      final original = RecordPlatform.instance, platform = _OpeningRecorder();
      RecordPlatform.instance = platform;
      try {
        final mic = RecordMic(windows: false);
        final c = _Call(time, headset, input: mic);
        expect(platform.configs.single.echoCancel, isFalse);
        c.session.setAudioMode(speaker);
        c.session.setAudioMode(headset);
        c.session.setAudioMode(speaker);
        platform.opened.complete();
        time.flushMicrotasks();
        expect(platform.configs.map((config) => config.echoCancel), [false, true]);
        platform.take!.add(Uint8List(MicFrames.frameBytes));
        time.flushMicrotasks();
        expect(c.listener.connections, hasLength(1));
        expect(c.listener.frames.single.sampleCount, 1280);
        c.stop();
        unawaited(mic.dispose());
        time.flushMicrotasks();
      } finally {
        RecordPlatform.instance = original;
      }
    });
  });

  test('switching back during startup cannot leave the headset capturing with the speaker profile', () {
    fakeAsync((time) {
      final original = RecordPlatform.instance, platform = _OpeningRecorder();
      RecordPlatform.instance = platform;
      try {
        final serviceReady = Completer<void>();
        final mic = RecordMic(beforeCapture: () => serviceReady.future);
        final c = _Call(time, headset, input: mic);
        c.session.setAudioMode(speaker);
        serviceReady.complete();
        time.flushMicrotasks(); // the recorder has its config, but the platform open is still pending
        c.session.setAudioMode(headset);
        platform.opened.complete();
        time.flushMicrotasks();
        expect(platform.configs.last.echoCancel, isFalse);
        expect(platform.configs.last.androidConfig.audioManagerMode, AudioManagerMode.modeNormal);
        c.stop();
        unawaited(mic.dispose());
        time.flushMicrotasks();
      } finally {
        RecordPlatform.instance = original;
      }
    });
  });

  testWidgets('the silent device check reports the speaker mix and preserves the headset preference', (tester) async {
    final c = controllerFor(tester);
    addTearDown(c.dispose);
    c.saveSettings(c.settings.copyWith(audioMode: speaker, earSplit: EarSplit.enLeft));
    final check = c.checkDevices();
    await wait(tester, 5.4);
    expect((await check)!['output'], containsPair('ear_split', 'both'));
    expect(c.settingsStore.load().earSplit, EarSplit.enLeft);
  });

  for (final (width, height, scale) in [(360.0, 640.0, 1.0), (320.0, 568.0, 2.0), (1280.0, 800.0, 1.0)]) {
    testWidgets('speaker controls, persistence and live warning at ${width}x$height, text $scale', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, height);
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final dir = Directory.systemTemp.createTempSync('lt2_speaker_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final clock = TesterClock(tester), audio = FakeAudio(clock);
      final c = AppController(paths: AppPaths.inFolder(dir, Directory('${dir.path}/fake-audio')), clock: clock,
          windows: width > 820, backend: audio, mic: (_) => FakeMic(),
          stages: (_, _) => (recognizer: FakeRecognizer([]), translator: FakeTranslator(), voice: FakeVoice(),
              prices: const StagePrices(), setup: const {}, close: () {}));
      c.saveSettings(c.settings.copyWith(earSplit: EarSplit.enLeft, saveSourceAudio: false));
      await tester.pumpWidget(LiveTranslatorApp(controller: c));
      final mobile = width < 820, pill = keyed('ear-split-pill'), chip = keyed('sidebar-audio-mode-chip');
      final skin = AppTheme.of(tester.element(find.byType(Scaffold)));
      Finder inside(Finder parent, String label) => find.descendant(of: parent, matching: find.text(label));
      Future<void> toggle(String label) async {
        if (!mobile) return press(tester, chip);
        await press(tester, pill);
        await press(tester, inside(keyed('quick-audio-mode-segmented'), label));
        await tester.binding.handlePopRoute();
        await wait(tester, 0.5);
      }
      expect(inside(mobile ? pill : chip, mobile ? 'L:EN · R:ZH' : 'Headset Mode'), findsOneWidget);
      await toggle('Speaker · Echo Guard');
      final activeLabel = inside(mobile ? pill : chip, mobile ? 'Speaker' : 'Speaker · Echo Guard');
      expect(tester.widget<Text>(activeLabel).style?.color, skin.accentWarn);
      expect(c.settingsStore.load().audioMode, speaker);
      final started = c.startLive(); // fake microphone, recognizer, voice and native mixer
      await wait(tester, 0.3);
      await started;
      final session = c.session!;
      try {
        expect((session.audioMode, audio.stereoMode), (speaker, 0));
        session.playback.open('word', Lang.en);
        session.playback.add('word', voicePcm(300));
        session.playback.end('word');
        await tester.pump();
        final banner = keyed('speaker-echo-guard-banner');
        expect(inside(banner, warning), findsOneWidget);
        expect(find.descendant(of: banner, matching: find.byIcon(Icons.volume_up_outlined)), findsOneWidget);
        await wait(tester, 0.7);
        expect(banner, findsOneWidget);
        await wait(tester, 0.1);
        expect(banner, findsNothing);
        await toggle('Headset Mode');
        expect((session.audioMode, audio.stereoMode), (headset, 2));
        expect(inside(mobile ? pill : chip, mobile ? 'L:EN · R:ZH' : 'Headset Mode'), findsOneWidget);
        await press(tester, find.byTooltip('Settings'));
        await press(tester, find.text('Audio'));
        final picker = keyed('settings-audio-mode-dropdown');
        for (final mode in [speaker, headset]) {
          await press(tester, picker);
          await press(tester, find.text(mode.label).last);
          expect(tester.widget<DropdownButton<AudioRoutingMode>>(picker).value, mode);
          expect(session.audioMode, mode);
          expect(c.settingsStore.load().audioMode, mode);
        }
        await press(tester, keyed('close-settings-sheet'));
        expect(c.settingsStore.load().earSplit, EarSplit.enLeft);
        expect(tester.takeException(), isNull);
      } finally {
        final stopped = c.stop();
        await wait(tester, 2);
        await stopped;
        await tester.pumpWidget(const SizedBox());
        c.dispose();
      }
    });
  }
}
