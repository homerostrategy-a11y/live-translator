import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/audio/foreground.dart';
import 'package:live_translator_2/config/keys.dart';
import 'package:live_translator_2/config/paths.dart';
import 'package:live_translator_2/config/settings.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/session.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/pipeline/usage.dart';
import 'package:live_translator_2/providers/alibaba/alibaba.dart';
import '../tool/chain/alibaba_set.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/store/journal.dart';
import 'package:live_translator_2/ui/controller.dart';
import 'package:local_audio_stream/local_audio_stream.dart';

import 'fakes/fake_wire.dart';
import 'fakes/harness.dart';

/// Android's foreground service, counted; it can refuse, and its stop can take a while.
class _Foreground extends ForegroundService {
  int starts = 0, stops = 0;
  bool refuse = false, on = false;
  Duration stopDelay = Duration.zero;
  Completer<void>? stopReply;
  int activeOwner = 0;
  final stopOwners = <int>[];

  /// The next stop fails (a clean-up that throws once).
  bool failStop = false;

  @override
  Future<bool> start({String title = '', String text = '', int owner = 0}) async {
    starts++;
    activeOwner = owner;
    on = !refuse;
    return !refuse;
  }

  @override
  Future<void> stop({int owner = 0}) async {
    stopOwners.add(owner);
    if (stopReply case final reply?) await reply.future;
    if (stopDelay > Duration.zero) await Future<void>.delayed(stopDelay);
    stops++;
    if (activeOwner == owner) on = false;
    if (failStop) {
      failStop = false;
      throw StateError('the service did not stop (fake)');
    }
  }
}

/// The call's microphone: as the real one, the foreground service starts once the permission is
/// given and before capture.
class _CallMic extends FakeMic implements DisposableMic {
  _CallMic(this.beforeCapture);

  final Future<void> Function() beforeCapture;
  Completer<void>? disposeReply;
  int disposals = 0;

  @override
  Future<void> dispose() async {
    disposals++;
    if (disposeReply case final reply?) await reply.future;
  }

  @override
  Future<Stream<Uint8List>> start() async {
    if (!failStart) await beforeCapture();
    return super.start();
  }
}

/// The app's controller on fake time and a temporary folder, with fake stages, microphone,
/// service and audio backend: nothing reaches a provider, a device or a speaker.
class _App {
  _App(FakeAsync async, {bool key = true, String? dropped}) : clock = FakeClock(async) {
    audio = FakeAudio(clock);
    if (dropped != null) (drop..parent.createSync(recursive: true)).writeAsStringSync(dropped);
    controller = AppController(
      paths: AppPaths.inFolder(dir, Directory(joinPath(dir.path, 'sessions')), droppedKeys: drop),
      clock: clock,
      backend: audio,
      ops: FileOps(
          pause: (_) {},
          beforeAttempt: (_) {
            if (full) throw const FileSystemException('disk full (fake)');
          }),
      windows: true,
      stages: (keys, settings) {
        chosen.add(settings);
        return (
          recognizer: recognizer,
          translator: translator,
          voice: voice,
          prices: const StagePrices(),
          setup: const {'endpoint_host': 'fake'},
          close: () => closes++,
        );
      },
      mic: (before) => mic = _CallMic(before)
        ..failStart = micFails
        ..startDelay = micStartDelay,
      foreground: foreground,
    );
    if (key) expect(controller.saveKey('sk-fake-key-for-tests'), isNull);
  }

  final Directory dir = Directory.systemTemp.createTempSync('lt2_controller_');

  /// Where a keys file is dropped over USB on the phone (here a folder of the temporary one).
  late final File drop = File(joinPath(joinPath(dir.path, 'external'), 'keys.local.json'));
  final FakeClock clock;
  late final FakeAudio audio;
  late final AppController controller;
  final _Foreground foreground = _Foreground();
  final FakeRecognizer recognizer = FakeRecognizer([
    Utterance('Good morning.', at: 1.0, seconds: 1.0),
    Utterance('请坐，喝杯茶。', at: 5.0, seconds: 1.2),
  ]);
  final FakeTranslator translator =
      FakeTranslator(answers: {'Good morning.': '早上好。', '请坐，喝杯茶。': 'Please sit down and have some tea.'});
  final FakeVoice voice = FakeVoice();
  final List<AppSettings> chosen = [];
  _CallMic? mic;
  bool micFails = false;
  Duration micStartDelay = Duration.zero;
  int closes = 0;

  /// While set, every file write fails.
  bool full = false;

  void stop(FakeAsync async) {
    var done = false;
    unawaited(controller.stop().then((_) => done = true));
    async.elapse(const Duration(seconds: 5));
    expect(done, isTrue);
  }

  void cleanUp(FakeAsync async) {
    async.elapse(const Duration(seconds: 15));
    expect(async.pendingTimers, isEmpty);
    dir.deleteSync(recursive: true);
  }
}

void main() {
  group('Bounded native teardown', () {
    for (final hangingMic in [false, true]) {
      test('a new Start gets the service within three seconds (microphone hangs: $hangingMic)', () {
        fakeAsync((async) {
          final t = _App(async), c = t.controller, reply = Completer<void>();
          unawaited(c.start());
          async.flushMicrotasks();
          t.mic!.silenced = true; // Test the native deadline on an idle connection.
          async.elapse(const Duration(milliseconds: 200));
          final old = c.session!, owner = t.foreground.activeOwner;
          if (hangingMic) {
            t.mic!.disposeReply = reply;
          } else {
            t.foreground.stopReply = reply;
          }
          var stopped = false;
          unawaited(c.stop().then((_) => stopped = true));
          async.elapse(Duration.zero);
          expect(old.stopped, isTrue);
          expect(t.mic!.disposals, 1);
          unawaited(c.start());
          async.elapse(const Duration(milliseconds: 2999));
          expect([c.running, stopped], [false, false]);
          async.elapse(const Duration(milliseconds: 1));
          expect([c.running, stopped, t.foreground.on], [true, true, true]);
          expect(t.foreground.activeOwner, greaterThan(owner));
          reply.complete();
          async.flushMicrotasks();
          expect(t.foreground.stopOwners, [owner]);
          expect(t.foreground.on, isTrue);
          t.foreground.stopReply = null;
          t.stop(async);
          t.cleanUp(async);
        });
      });
    }

    test('cleanup waiting for a microphone never sends a stop for a newer foreground owner', () {
      fakeAsync((async) {
        final t = _App(async), c = t.controller, reply = Completer<void>();
        unawaited(c.start());
        async.flushMicrotasks();
        t.mic!.silenced = true;
        async.elapse(const Duration(milliseconds: 200));
        t.mic!.disposeReply = reply;
        unawaited(c.stop());
        async.elapse(Duration.zero);
        expect(t.mic!.disposals, 1);
        unawaited(c.startLive());
        async.flushMicrotasks();
        reply.complete();
        async.flushMicrotasks();
        expect([c.running, t.foreground.on, t.foreground.stopOwners], [true, true, isEmpty]);
        t.stop(async);
        t.cleanUp(async);
      });
    });
  });

  test('a system-default speaker fallback guards the live microphone and preserves the saved headset mode', () {
    fakeAsync((async) {
      final t = _App(async), c = t.controller;
      t.audio.devices = const [PlaybackDeviceInfo(id: 'buds', name: 'Earbuds', isDefault: true)];
      c.saveSettings(c.settings.copyWith(saveSourceAudio: false));
      unawaited(c.start());
      async.elapse(const Duration(milliseconds: 200));
      final s = c.session!;
      t.audio.devices = const [PlaybackDeviceInfo(id: 'speaker', name: 'Built-in Speakers', isDefault: true)];
      t.audio.stop();
      async.elapse(const Duration(milliseconds: 4800));
      expect([s.audioMode, s.autoEchoGuardActive, c.settingsStore.load().audioMode],
          [AudioRoutingMode.speakerEchoGuard, true, AudioRoutingMode.headsetFullDuplex]);
      c.setTranscriptFontScale(TranscriptFontScale.large);
      expect(s.autoEchoGuardActive, isTrue);
      s.playback..open('guard-probe', Lang.zh)..add('guard-probe', Uint8List(24000))..end('guard-probe');
      expect(s.isMicPausedBySpeaker, isTrue);
      expect(c.setAudioMode(AudioRoutingMode.headsetFullDuplex), isNull);
      expect([s.audioMode, s.isMicPausedBySpeaker, s.autoEchoGuardActive],
          [AudioRoutingMode.headsetFullDuplex, false, false]);
      t.stop(async);
      final traces = c.loadCall(s.journal.callId)!.traces.where((row) => row['event'] == 'audio_mode');
      expect(traces.map((row) => (row['mode'], row['reason'])),
          [('speaker_echo_guard', 'output_fallback'), ('headset_full_duplex', null)]);
      t.cleanUp(async);
    });
  });

  group('Start', () {
    test('without a key explains the missing credential and leaves the microphone off', () {
      fakeAsync((async) {
        final t = _App(async, key: false);
        unawaited(t.controller.start());
        async.elapse(const Duration(seconds: 3));
        expect(t.controller.session, isNull);
        expect(t.controller.error, contains('Alibaba Model Studio'));
        expect([t.chosen.length, t.mic, t.foreground.starts, t.audio.opens], [0, null, 0, 0]);
        t.stop(async);
        t.cleanUp(async);
      });
    });

    test('a keys file dropped over USB is taken in before the first Start, which is then a live call', () {
      fakeAsync((async) {
        final t = _App(async, key: false, dropped: jsonEncode({'dashscope_api_key': 'sk-fake-dropped-key'}));
        expect([t.controller.keys.source, t.controller.keys.apiKey], [KeySource.own, 'sk-fake-dropped-key']);
        expect(t.drop.existsSync(), isFalse, reason: 'the dropped copy is deleted at the start');
        unawaited(t.controller.start());
        async.elapse(const Duration(seconds: 3));
        expect([t.controller.session!.mode, t.chosen.length, t.foreground.starts], ['live', 1, 1]);
        t.stop(async);
        t.cleanUp(async);
      });
    });

    test('with a key runs a live call: the service, the microphone, and the output 120 ms later; Stop ends them', () {
      fakeAsync((async) {
        final t = _App(async);
        final c = t.controller;
        c.saveSettings(
            c.settings.copyWith(outputDeviceId: 'dev-headset', earSplit: EarSplit.enLeft, saveSourceAudio: true));
        unawaited(c.start());
        async.elapse(const Duration(milliseconds: 100));
        expect([t.foreground.starts, t.mic!.starts, t.audio.opens], [1, 1, 0]);
        async.elapse(const Duration(milliseconds: 40));
        expect([t.audio.opens, t.audio.openedDevice, t.audio.stereoMode], [1, 'dev-headset', 2]);
        expect(t.chosen.single.engine, EngineChoice.qwenLive);
        async.elapse(const Duration(seconds: 10));
        expect(c.session!.mode, 'live');
        expect(t.voice.requests.map((r) => r.text), ['早上好。', 'Please sit down and have some tea.']);
        expect(t.audio.pushedMs, everyElement(greaterThan(0)), reason: 'each voice played on its ear');
        expect(c.error, isNull);

        t.stop(async);
        expect([t.foreground.stops, t.closes, t.mic!.stops, t.audio.closes], [1, 1, 1, 1]);
        final call = c.loadCall(c.session!.journal.callId)!;
        expect([call.start['mode'], call.start['build'], call.start['platform'], call.start['endpoint_host']],
            ['live', appVersion, Platform.operatingSystem, 'fake']);
        expect(call.sentences.map((s) => (s['heard_text'], s['state'])),
            [('Good morning.', 'played'), ('请坐，喝杯茶。', 'played')]);
        final recording = File(c.history.audioPath(call.start['recording'] as String));
        expect(recording.lengthSync(), 44 + t.mic!.delivered * 2);
        t.cleanUp(async);
      });
    });

    test('an output that cannot open stops the call with the reason; everything of the call ends', () {
      fakeAsync((async) {
        final t = _App(async);
        final c = t.controller;
        t.audio.openResult = -4;
        unawaited(c.start());
        async.elapse(const Duration(seconds: 3));
        expect(c.session!.status, SessionStatus.stopped);
        expect(c.error, 'The audio output could not be opened (code -4). The call was stopped.');
        expect([t.foreground.stops, t.closes, t.mic!.stops], [1, 1, 1]);
        final call = c.loadCall(c.session!.journal.callId)!;
        expect(call.traces.singleWhere((r) => r['event'] == 'output')['state'], 'failed');
        t.cleanUp(async);
      });
    });

    test('a refusal in an established call ends the microphone, the output and the foreground service as Stop does',
        () {
      fakeAsync((async) {
        final t = _App(async);
        final c = t.controller;
        unawaited(c.start());
        async.elapse(const Duration(seconds: 3));
        expect([c.running, t.foreground.on, t.audio.opens, t.audio.closes], [true, true, 1, 0]);
        t.recognizer.current.refuse(const Refusal('Arrearage: Access denied (fake).'));
        async.elapse(const Duration(seconds: 5));
        expect([c.session!.status, c.session!.refusal?.text],
            [SessionStatus.stopped, 'Arrearage: Access denied (fake).']);
        expect([t.mic!.stops, t.audio.closes, t.foreground.stops, t.foreground.on, t.closes, c.busy],
            [1, 1, 1, false, 1, false]);
        t.cleanUp(async);
      });
    });

    test('a saved output device that is not connected stops the call, and the line says which and the way out', () {
      fakeAsync((async) {
        final t = _App(async);
        final c = t.controller;
        c.saveSettings(c.settings.copyWith(outputDeviceId: 'dev-headset'));
        t.audio.openResult = -8; // the native open's answer to an id that is not there (it never takes the default)
        unawaited(c.start());
        async.elapse(const Duration(seconds: 3));
        expect(c.session!.status, SessionStatus.stopped);
        expect(c.error, 'The output device chosen in Settings is not connected: connect it, or choose System default '
            'there. The call was stopped.');
        t.cleanUp(async);
      });
    });

    test('a microphone that does not start: no call, the reason shown, the stages closed', () {
      fakeAsync((async) {
        final t = _App(async);
        final c = t.controller;
        t.micFails = true;
        unawaited(c.start());
        async.elapse(const Duration(seconds: 3));
        expect(c.error, 'The call could not start: Bad state: microphone busy (fake)');
        expect([c.running, t.foreground.starts, t.closes, t.audio.opens], [false, 0, 1, 0]);
        t.cleanUp(async);
      });
    });

    test('Stop while the microphone is slow to start, then Start: the first call failing late leaves the second', () {
      fakeAsync((async) {
        final t = _App(async);
        final c = t.controller;
        t
          ..micFails = true
          ..micStartDelay = const Duration(seconds: 2);
        unawaited(c.start());
        async.elapse(const Duration(milliseconds: 500));
        expect(c.running, isTrue, reason: 'Stop is offered while the microphone starts');
        unawaited(c.stop());
        async.elapse(const Duration(milliseconds: 100));
        expect([c.busy, t.closes, t.foreground.stops], [false, 1, 1]);
        t
          ..micFails = false
          ..micStartDelay = Duration.zero;
        unawaited(c.start());
        async.elapse(const Duration(seconds: 3)); // the first microphone fails at 2 s
        expect([c.running, c.error, t.closes, t.foreground.stops, t.audio.closes], [true, null, 1, 1, 0]);
        t.stop(async);
        t.cleanUp(async);
      });
    });

    test("Start right after Stop waits for the last call's clean-up: its service stop does not end the new call's", () {
      fakeAsync((async) {
        final t = _App(async);
        final c = t.controller;
        t.foreground.stopDelay = const Duration(milliseconds: 500);
        unawaited(c.start());
        async.elapse(const Duration(seconds: 10));
        unawaited(c.stop());
        for (var i = 0; i < 500 && c.busy; i++) {
          async.elapse(const Duration(milliseconds: 10));
        }
        expect([c.busy, t.foreground.stops, t.foreground.on], [false, 0, true], reason: 'Start is offered already');
        unawaited(c.start());
        async.elapse(const Duration(seconds: 3));
        expect([c.running, t.foreground.starts, t.foreground.stops, t.foreground.on], [true, 2, 1, true]);
        t.stop(async);
        t.cleanUp(async);
      });
    });

    // Last corrections, R-B: one test for each of the three faults.
    test('a clean-up that failed once does not block the next Start', () {
      fakeAsync((async) {
        final t = _App(async);
        final c = t.controller;
        t.foreground.failStop = true;
        unawaited(c.start());
        async.elapse(const Duration(seconds: 10));
        Object? stopError;
        unawaited(c.stop().catchError((Object e) => stopError = e));
        async.elapse(const Duration(seconds: 5));
        expect([c.busy, '$stopError'], [false, 'Bad state: the service did not stop (fake)']);
        Object? startError;
        unawaited(c.start().catchError((Object e) => startError = e));
        async.elapse(const Duration(seconds: 3));
        expect([startError, c.running, t.foreground.starts], [null, true, 2]);
        t.stop(async);
        t.cleanUp(async);
      });
    });

    test('while Start waits for the clean-up the app is busy: History and Settings stay shut, a second Start ignored',
        () {
      fakeAsync((async) {
        final t = _App(async);
        final c = t.controller;
        t.foreground.stopDelay = const Duration(milliseconds: 500);
        unawaited(c.start());
        async.elapse(const Duration(seconds: 10));
        unawaited(c.stop());
        for (var i = 0; i < 500 && c.busy; i++) {
          async.elapse(const Duration(milliseconds: 10));
        }
        var busyNotes = 0;
        c.addListener(() => busyNotes += c.busy ? 1 : 0);
        unawaited(c.start());
        unawaited(c.start());
        async.flushMicrotasks();
        expect([c.busy, c.running, busyNotes > 0], [true, false, true], reason: 'the clean-up still runs');
        async.elapse(const Duration(seconds: 3));
        expect([c.running, t.chosen.length, t.foreground.starts], [true, 2, 2], reason: 'one new call, not two');
        t.stop(async);
        t.cleanUp(async);
      });
    });

    test("a microphone that fails while Stop waits: its clean-up is the one the next Start waits for", () {
      fakeAsync((async) {
        final t = _App(async);
        final c = t.controller;
        t
          ..micFails = true
          ..micStartDelay = const Duration(seconds: 1);
        t.foreground.stopDelay = const Duration(seconds: 3);
        unawaited(c.start());
        async.elapse(const Duration(milliseconds: 500));
        t.mic!.stopDelay = const Duration(seconds: 2); // Stop waits for the microphone; it fails at 1 s meanwhile
        var stopped = false;
        unawaited(c.stop().then((_) => stopped = true));
        async.elapse(const Duration(milliseconds: 2100));
        expect([c.busy, t.foreground.stops], [false, 0], reason: "Start is offered; the failure's clean-up still runs");
        t
          ..micFails = false
          ..micStartDelay = Duration.zero;
        unawaited(c.start());
        async.elapse(const Duration(seconds: 5));
        expect([stopped, c.running, t.foreground.stops, t.foreground.on], [true, true, 1, true],
            reason: "Stop waited for that clean-up too; the new call's service is on");
        t.stop(async);
        t.cleanUp(async);
      });
    });

    test('Android refusing the foreground service is shown and the call goes on; Stop before the output opens it never',
        () {
      fakeAsync((async) {
        final t = _App(async);
        final c = t.controller;
        t.foreground.refuse = true;
        unawaited(c.start());
        async.flushMicrotasks();
        expect([c.running, c.error], [true, noBackgroundWarning]);
        t.stop(async);
        expect([t.audio.opens, t.foreground.stops, t.closes], [0, 1, 1]);
        t.cleanUp(async);
      });
    });
  });

  group('A call whose journal could not be written at Stop', () {
    /// A live call of two sentences; every write fails from second 3 on; Stop at second 10.
    _App notSaved(FakeAsync async) {
      final t = _App(async);
      unawaited(t.controller.start());
      async.elapse(const Duration(seconds: 3));
      t.full = true;
      async.elapse(const Duration(seconds: 7));
      t.stop(async);
      final waiting = t.controller.unsavedLines;
      expect(waiting, greaterThan(0));
      expect(t.controller.error, startsWith('This call is not saved: $waiting lines are not on disk.'));
      return t;
    }

    test('is written when History opens, once the disk takes it: saved whole, and the screen is told', () {
      fakeAsync((async) {
        final t = notSaved(async);
        final c = t.controller;
        // History opened with the disk still full: nothing changes, and the line still says so.
        final waiting = c.unsavedLines;
        expect(c.listCalls().single.endedAt, isNull, reason: 'what the disk holds: a call without its end');
        expect([c.unsavedLines, c.error], [waiting, startsWith('This call is not saved: $waiting lines')]);
        async.flushMicrotasks();

        t.full = false;
        var told = 0;
        c.addListener(() => told++);
        final listed = c.listCalls().single;
        expect([c.unsavedLines, c.error], [0, startsWith('Audio write failed: ')],
            reason: 'the journal is whole; the voice file that the full disk refused is still gone, and still said');
        expect([listed.sentences, listed.endedAt], [2, isNotNull]);
        final id = c.session!.journal.callId;
        expect(c.loadCall(id)!.sentences.map((s) => (s['heard_text'], s['state'])),
            [('Good morning.', 'played'), ('请坐，喝杯茶。', 'played')]);
        expect(File(c.history.audioPath('$id.md')).existsSync(), isTrue, reason: 'the export is made then');
        async.flushMicrotasks();
        expect(told, 1, reason: 'the main screen draws "saved in History"');
        t.cleanUp(async);
      });
    });

    test('is written at the next Start, once the disk takes it, before the new call takes its place', () {
      fakeAsync((async) {
        final t = notSaved(async);
        final c = t.controller;
        final id = c.session!.journal.callId;
        t.full = false;
        unawaited(c.start());
        async.elapse(const Duration(seconds: 1));
        expect([c.running, c.session!.journal.callId == id, c.error], [true, false, null]);
        final first = c.loadCall(id)!;
        expect([first.sentences.length, first.end == null], [2, false]);
        expect(c.listCalls().firstWhere((s) => s.id == id).endedAt, isNotNull);
        t.stop(async);
        t.cleanUp(async);
      });
    });

    test('deleted, is gone for good: nothing of it is written again, and the main screen no longer speaks of it', () {
      fakeAsync((async) {
        final t = notSaved(async);
        final c = t.controller;
        final id = c.session!.journal.callId;
        t.full = false;
        c.deleteCall(id);
        List<String> filesOfCall() => [
              for (final e in c.paths.sessionsDir.listSync())
                if (e.uri.pathSegments.where((s) => s.isNotEmpty).last.startsWith(id)) e.path,
            ];
        expect(c.listCalls().map((s) => s.id), isNot(contains(id)), reason: 'History refreshes at once after a delete');
        expect(filesOfCall(), isEmpty);
        expect([c.session, c.unsavedLines, c.error], [null, 0, null], reason: 'neither "not saved" nor "saved"');
        unawaited(c.start());
        async.elapse(const Duration(seconds: 1));
        expect([c.running, c.error, filesOfCall()], [true, null, isEmpty]);
        t.stop(async);
        t.cleanUp(async);
      });
    });

    test('a delete that fails keeps it on the main screen: its waiting lines and the "not saved" line stay', () {
      fakeAsync((async) {
        final t = notSaved(async);
        final c = t.controller;
        final id = c.session!.journal.callId;
        final (waiting, error) = (c.unsavedLines, c.error);
        expect(() => c.deleteCall(id), throwsA(isA<FileSystemException>()),
            reason: 'the disk still refuses every write');
        expect([c.session?.journal.callId, c.unsavedLines, c.error], [id, waiting, error]);
        expect(c.listCalls().map((s) => s.id), contains(id), reason: 'its journal is still there');
        t.full = false;
        c.deleteCall(id);
        expect([c.session, c.unsavedLines, c.error], [null, 0, null], reason: 'a delete that went through lets it go');
        t.cleanUp(async);
      });
    });

    test('is lost at the next Start while the disk still refuses it, and the screen says so', () {
      fakeAsync((async) {
        final t = notSaved(async);
        final c = t.controller;
        final id = c.session!.journal.callId;
        final waiting = c.unsavedLines;
        unawaited(c.start());
        async.elapse(const Duration(seconds: 1));
        expect([c.running, c.session!.journal.callId == id], [true, false]);
        expect(c.error, 'The call before this one was not saved: $waiting lines are lost.');
        t.full = false;
        t.stop(async);
        t.cleanUp(async);
      });
    });
  });

  test('a saved call, deleted, leaves the main screen: it no longer says "saved in History"', () {
    fakeAsync((async) {
      final t = _App(async, key: false);
      final c = t.controller;
      unawaited(c.start(demo: true));
      async.elapse(const Duration(seconds: 3));
      t.stop(async);
      final id = c.session!.journal.callId;
      expect([c.session!.status, c.unsavedLines], [SessionStatus.stopped, 0], reason: 'what makes "saved in History"');
      c.deleteCall(id);
      expect([c.session, c.listCalls()], [null, isEmpty]);
      t.cleanUp(async);
    });
  });

  test('lines given up while the disk refused them leave the call "not saved", also once the disk takes the rest', () {
    fakeAsync((async) {
      final t = _App(async);
      final c = t.controller;
      unawaited(c.start());
      async.elapse(const Duration(seconds: 3));
      final journal = c.session!.journal as FileJournal;
      t.full = true;
      for (var i = 0; i < 1001; i++) {
        journal.append({'type': 'trace', 'event': 'made_up', 'n': i});
      }
      t.full = false;
      async.elapse(const Duration(seconds: 7));
      t.stop(async);
      expect([journal.pendingLines, journal.lastError, journal.droppedLines], [0, null, greaterThan(0)]);
      expect(c.unsavedLines, journal.droppedLines, reason: 'a journal with a hole is not saved');
      t.cleanUp(async);
    });
  });

  // Item 1 of the pipeline review: the sentence row of "Good morning." (final at 2.5 s) is the first the disk
  // refuses, and 1,000 more come before the disk takes lines again.
  test('a sentence row given up while the disk refused it leaves the call "not saved"', () {
    fakeAsync((async) {
      final t = _App(async);
      final c = t.controller;
      unawaited(c.start());
      async.elapse(const Duration(milliseconds: 2450));
      final journal = c.session!.journal as FileJournal;
      t.full = true;
      async.elapse(const Duration(milliseconds: 100));
      expect(journal.pendingLines, greaterThan(0), reason: 'the sentence row waits');
      for (var i = 0; i < 1000; i++) {
        journal.append({'type': 'trace', 'event': 'made_up', 'n': i});
      }
      t.full = false;
      async.elapse(const Duration(seconds: 7));
      t.stop(async);
      final heard = c.loadCall(journal.callId)!.sentences.map((s) => s['heard_text']);
      expect(heard, isNot(contains('Good morning.')), reason: 'its sentence row was given up');
      expect((journal.pendingLines, journal.lastError, c.unsavedLines), (0, null, journal.droppedLines));
      expect(c.unsavedLines, greaterThan(0), reason: 'so the call is not saved');
      t.cleanUp(async);
    });
  });

  test('a recording that could not start is said at Stop; the call itself is saved', () {
    fakeAsync((async) {
      final t = _App(async);
      final c = t.controller;
      expect(c.saveSettings(c.settings.copyWith(saveSourceAudio: true)), isNull);
      // A folder stands where the call's recording would go.
      final id = FileJournal.create(c.paths.sessionsDir, t.clock.wallNow).callId;
      Directory(joinPath(c.paths.sessionsDir.path, '$id.wav')).createSync(recursive: true);
      unawaited(c.start());
      async.elapse(const Duration(seconds: 10));
      expect([c.session!.journal.callId, c.settings.saveSourceAudio], [id, true]);
      t.stop(async);
      expect(c.error, startsWith('The recording could not be started: '));
      expect(c.unsavedLines, 0);
      final call = c.loadCall(id)!;
      expect([call.start['save_source_audio'], call.start.containsKey('recording'), call.sentences.length],
          [true, false, 2]);
      t.cleanUp(async);
    });
  });

  test('a fresh live conversation and the demo keep transcripts without a microphone WAV', () {
    for (final live in [true, false]) {
      fakeAsync((async) {
        final t = _App(async, key: live);
        final c = t.controller;
        if (!live) c.setEngine(EngineChoice.offlineDemo);
        expect(c.settings.saveSourceAudio, isFalse);
        unawaited(c.start());
        async.elapse(const Duration(seconds: 10));
        t.stop(async);
        final id = c.session!.journal.callId;
        final call = c.loadCall(id)!;
        expect([call.start['mode'], call.start['save_source_audio'], call.start.containsKey('recording')],
            [live ? 'live' : 'offline_demo', false, false]);
        expect(call.sentences, isNotEmpty);
        expect(File(c.history.audioPath('$id.wav')).existsSync(), isFalse);
        t.cleanUp(async);
      });
    }
  });

  test('the glossary reaches the call: a saved term is in each translation request of a live call and in the demo', () {
    const terms = {'Good morning': '早安'};
    for (final live in [true, false]) {
      fakeAsync((async) {
        final t = _App(async, key: live);
        final c = t.controller;
        if (!live) c.setEngine(EngineChoice.offlineDemo);
        expect(c.saveGlossary(terms), isNull);
        unawaited(c.start());
        async.elapse(const Duration(seconds: 10));
        expect(c.session!.glossary, terms);
        if (live) {
          expect(t.translator.requests, hasLength(2));
          expect(t.translator.requests.map((r) => r.glossary), everyElement(terms));
        }
        t.stop(async);
        t.cleanUp(async);
      });
    }
  });

  test('on the workspace host the workspace id stays out of session_start and out of error text', () {
    const id = 'ws-made-up-123';
    const endpoint = AlibabaEndpoint('sk-fake-key-for-tests', workspaceId: id, workspaceHost: true);
    expect(endpoint.hostName, '$id.cn-beijing.maas.aliyuncs.com', reason: 'where the adapters connect');
    final http = FakeHttp((_) => throw StateError('no request expected'));
    final set = AlibabaSet(endpoint, http: http, open: FakeSockets().open);
    // What a call spreads into session_start (a replay with --host workspace today, a live call after P1c).
    expect(set.setup['endpoint_host'], '[REDACTED].cn-beijing.maas.aliyuncs.com');
    expect(jsonEncode(set.setup), isNot(contains(id)));
    // What the adapters put into errors and traces.
    final error =
        endpoint.redact('SocketException: failed on wss://$id.cn-beijing.maas.aliyuncs.com/api-ws/v1/realtime');
    expect(error, 'SocketException: failed on wss://[REDACTED].cn-beijing.maas.aliyuncs.com/api-ws/v1/realtime');
    set.close();
  });

  test('the old three model choices migrate to the live Qwen stage set', () {
    final s = AppSettings.fromJson({'recognizer': 'fun-asr-realtime', 'translator': 'qwen3.8-flash',
        'voice': 'qwen3-tts-flash'});
    final http = FakeHttp((_) => throw StateError('no request expected'));
    final sockets = FakeSockets();
    final stages = liveStages(const Keys(apiKey: 'sk-fake-key-for-tests'), s, http: http, open: sockets.open);
    final models = stages.prices.models;
    expect([models['recognizer'], models['translator'], models['voice']],
        List.filled(3, 'qwen3.8-livetranslate-flash-realtime'));
    expect(stages.setup['endpoint_host'], 'dashscope.aliyuncs.com');
    stages.close();
    expect([http.requests.length, sockets.opened.length, http.closes], [0, 0, 1]);
  });
}
