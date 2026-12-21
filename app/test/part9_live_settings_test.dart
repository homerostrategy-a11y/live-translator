import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/config/paths.dart';
import 'package:live_translator_2/config/settings.dart';
import 'package:live_translator_2/pipeline/clock.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/pipeline/usage.dart';
import 'package:live_translator_2/providers/transport.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/store/journal.dart';
import 'package:live_translator_2/ui/app.dart';
import 'package:live_translator_2/ui/controller.dart';

import 'app_smoke_test.dart' show wait;
import 'call_state_widget_test.dart' show TesterClock;
import 'fakes/fake_wire.dart';
import 'fakes/harness.dart' show FakeAudio, FakeClock, FakeMic, FakeRecognizer, FakeTranslator, Utterance;
import 'part1_ui_skins_test.dart' show keyed, press;
import 'part3_bubbles_split_test.dart' show screen;

const _sentence = 'Please call Yezi tomorrow';
const _terms = {'Yezi': '叶子'};

class _Fixture {
  _Fixture(Clock clock, {List<Utterance> script = const [], int eosMs = 0, SocketOpener? open, FileOps? ops,
      bool record = false})
      : audio = FakeAudio(clock) {
    final dir = Directory.systemTemp.createTempSync('lt2_live_settings_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final paths = AppPaths(sessionsDir: Directory(joinPath(dir.path, 'calls')),
        ownKeys: File(joinPath(dir.path, 'fixture-key.json')), settings: File(joinPath(dir.path, 'prefs.json')),
        glossary: File(joinPath(dir.path, 'terms.json')));
    controller = AppController(paths: paths, clock: clock, ops: ops, backend: audio, windows: true,
        mic: (_) => FakeMic(),
        stages: (keys, settings) => open == null
            ? (recognizer: FakeRecognizer(script, eosMs: eosMs), translator: translator, voice: const SilentVoice(),
                prices: const StagePrices(), setup: const {}, close: () {})
            : liveStages(keys, settings, glossary: controller.glossary, open: open,
                http: FakeHttp((_) => throw StateError('unexpected HTTP'))));
    expect(controller.saveKey('test-credential'), isNull);
    if (record) expect(controller.saveSettings(controller.settings.copyWith(saveSourceAudio: true)), isNull);
    if (open != null) expect(controller.setEngine(EngineChoice.qwenLive), isNull);
  }

  final FakeTranslator translator = FakeTranslator();
  final FakeAudio audio;
  late final AppController controller;

  void run(FakeAsync time, void Function(AppController) check) {
    unawaited(controller.start());
    time.flushMicrotasks();
    try {
      check(controller);
    } finally {
      unawaited(controller.stop());
      time.elapse(const Duration(seconds: 3));
      controller.dispose();
    }
  }
}

FakeSockets _qwenSockets({bool Function()? acknowledge}) => FakeSockets()..onOpen = (socket) {
  socket.serve({'type': 'session.created'});
  socket.onJson = (s, message) {
    if (message['type'] == 'session.update' && (acknowledge?.call() ?? true)) s.serve({'type': 'session.updated'});
    if (message['type'] == 'session.finish') s.serve({'type': 'session.finished'});
  };
};

Map<String, Object?> _translation(Map<String, Object?> update) =>
    (update['session'] as Map<String, Object?>)['translation'] as Map<String, Object?>;

void _expectTerms(FakeSocket socket, Map<String, String> terms, {required int updates}) {
  final sent = socket.sent('session.update');
  expect(sent, hasLength(updates));
  final target = _translation(sent.first)['language'];
  expect(_translation(sent.last), {'language': target, 'corpus': {
    'phrases': target == 'zh' ? terms : {for (final e in terms.entries) e.value: e.key},
  }});
}

void main() {
  test('a glossary saved during a conversation reaches the very next translation request', () {
    fakeAsync((time) {
      final f = _Fixture(FakeClock(time), script: [Utterance(_sentence, at: 1, seconds: 0.5)]);
      f.run(time, (c) {
        expect(c.glossary, isEmpty);
        expect(c.saveGlossary(_terms), isNull);
        time.elapse(const Duration(seconds: 2));
        final request = f.translator.requests.singleWhere((r) => r.text == _sentence);
        expect(request.glossary, _terms);
        expect(() => request.glossary.clear(), throwsUnsupportedError);
      });
    });
  });

  test('a glossary save discards an early translation of the exact same final text', () {
    fakeAsync((time) {
      final f = _Fixture(FakeClock(time), script: [Utterance(_sentence, at: 0, seconds: 0.2)], eosMs: 1600);
      f.run(time, (c) {
        time.elapse(const Duration(milliseconds: 1100));
        expect(f.translator.requests.single.text, _sentence);
        expect(f.translator.requests.single.glossary, isEmpty);
        expect(c.saveGlossary(_terms), isNull);
        time.elapse(const Duration(seconds: 1));
        expect(f.translator.requests.map((r) => r.glossary), [{}, _terms]);
        expect(c.loadCall(c.session!.journal.callId), isNull, reason: 'History skips an open journal');
        unawaited(c.stop());
        time.elapse(const Duration(seconds: 3));
        final call = c.loadCall(c.session!.journal.callId)!;
        expect(call.traces.where((r) => r['event'] == 'early_translation' && r['reason'] == 'glossary_changed'),
            hasLength(1));
      });
    });
  });

  test('Qwen adds and clears both directional corpora while audio and an open reply continue', () {
    fakeAsync((time) {
      final sockets = _qwenSockets();
      _Fixture(FakeClock(time), open: sockets.open).run(time, (c) {
        time.elapse(const Duration(milliseconds: 500));
        final pair = sockets.opened.toList();
        final byTarget = {for (final s in pair) _translation(s.sent('session.update').single)['language']: s};
        expect(byTarget.keys, unorderedEquals(['zh', 'en']));
        final en = byTarget['zh']!;
        en.serve({'type': 'conversation.item.input_audio_transcription.completed',
            'item_id': 'turn', 'transcript': _sentence});
        en.serve({'type': 'response.text.delta', 'item_id': 'turn', 'delta': '请'});
        time.flushMicrotasks();
        final before = [for (final s in pair) s.audioBytes];
        expect(c.saveGlossary(_terms), isNull);
        for (final s in pair) { _expectTerms(s, _terms, updates: 2); }
        expect(c.saveGlossary({}), isNull);
        for (final s in pair) { _expectTerms(s, {}, updates: 3); }
        time.elapse(const Duration(milliseconds: 100));
        for (final (i, s) in pair.indexed) {
          expect(s.audioBytes - before[i], 3200);
          expect(s.sent('session.finish'), isEmpty);
        }
        en.serve({'type': 'response.text.done', 'item_id': 'turn', 'text': '请明天给叶子打电话。'});
        en.serve({'type': 'response.done', 'item_id': 'turn', 'response': {'status': 'completed'}});
        time.elapse(Duration.zero);
        expect(c.session!.book.turns.single.sentences.single.translation, '请明天给叶子打电话。');
        expect(sockets.opened, pair);
        expect(c.session!.reconnects, 0);
        for (final s in pair) { s.onJson = null; } // Keep the sockets waiting for their finish acknowledgment.
        unawaited(c.stop());
        time.elapse(const Duration(milliseconds: 100));
        expect(c.session!.stopped, isTrue);
        expect(c.saveGlossary(_terms), isNull);
        for (final s in pair) {
          expect(s.sent('session.finish'), hasLength(1));
          expect(s.sent('session.update'), hasLength(3));
        }
      });
    });
  });

  test('a Qwen socket opening or reconnecting gets the latest saved terms', () {
    fakeAsync((time) {
      final dial = Completer<void>();
      var acknowledge = false;
      final sockets = _qwenSockets(acknowledge: () => acknowledge);
      _Fixture(FakeClock(time), open: (url, headers) async {
        await dial.future;
        return sockets.open(url, headers);
      }).run(time, (c) {
        const initial = {'orange': '橙子'};
        expect(c.saveGlossary(initial), isNull);
        dial.complete();
        time.flushMicrotasks();
        expect(sockets.opened, hasLength(2));
        for (final s in sockets.opened) { _expectTerms(s, initial, updates: 1); }
        expect(c.saveGlossary(_terms), isNull);
        acknowledge = true;
        for (final s in sockets.opened) { s.serve({'type': 'session.updated'}); }
        time.flushMicrotasks();
        for (final s in sockets.opened) { _expectTerms(s, _terms, updates: 2); }
        sockets.opened.first.drop();
        time.elapse(const Duration(seconds: 3));
        expect(sockets.opened, hasLength(4));
        for (final s in sockets.opened.skip(2)) { _expectTerms(s, _terms, updates: 1); }
      });
    });
  });

  test('switching recording off seals the WAV at that sample and hides Heard for the next sentence', () {
    fakeAsync((time) {
      final f = _Fixture(FakeClock(time), record: true, script: [
        Utterance('First sentence.', at: 0, seconds: 1), Utterance('Second sentence.', at: 1, seconds: 1),
      ]);
      f.run(time, (c) {
        expect(c.settings.saveSourceAudio, isTrue);
        time.elapse(const Duration(seconds: 1));
        expect(c.saveSettings(c.settings.copyWith(saveSourceAudio: false)), isNull);
        time.elapse(const Duration(seconds: 1));
        unawaited(c.stop());
        time.elapse(const Duration(seconds: 2));
        final call = c.loadCall(c.session!.journal.callId)!;
        expect(call.sentences.map((s) => (s['heard_text'], s['start_sample'], s['end_sample'])), [
          ('First sentence.', 0, 16000), ('Second sentence.', 16000, 32000),
        ]);
        final wav = File(c.history.audioPath(call.start['recording'] as String)).readAsBytesSync();
        expect(wav.length, 44 + 16000 * 2);
        expect(ByteData.sublistView(wav).getUint32(40, Endian.little), 16000 * 2);
        final stopped = call.traces.where((r) => r['event'] == 'recording' && r['state'] == 'stopped');
        expect(stopped.map((r) => r['samples']), [16000]);
        final heard = c.heardReplay(call, call.sentences.first);
        expect(heard, isNotNull);
        expect(heard!(), isNull);
        expect(f.audio.pushes, greaterThan(0));
        expect(c.heardReplay(call, call.sentences.last), isNull);
      });
    });
  });

  test('recording stops even if saving the preference fails, and a retry keeps the original cutoff', () {
    fakeAsync((time) {
      var full = false;
      final ops = FileOps(pause: (_) {}, beforeAttempt: (_) {
        if (full) throw const FileSystemException('disk full (fake)');
      });
      _Fixture(FakeClock(time), ops: ops, record: true).run(time, (c) {
        time.elapse(const Duration(milliseconds: 500));
        final off = c.settings.copyWith(saveSourceAudio: false);
        full = true;
        expect(c.saveSettings(off), isNotNull);
        full = false;
        time.elapse(const Duration(milliseconds: 500));
        expect(c.saveSettings(off), isNull);
        unawaited(c.stop());
        time.elapse(const Duration(seconds: 1));
        final call = c.loadCall(c.session!.journal.callId)!;
        expect(File(c.history.audioPath(call.start['recording'] as String)).lengthSync(), 44 + 8000 * 2);
        expect(call.traces.where((r) => r['event'] == 'recording').map((r) => r['samples']), [8000]);
      });
    });
  });

  test('History handles empty WAV slices and honors a recording cutoff before using a legacy clip', () {
    fakeAsync((time) {
      final f = _Fixture(FakeClock(time)), c = f.controller;
      c.paths.sessionsDir.createSync(recursive: true);
      File(c.history.audioPath('old.wav')).writeAsBytesSync(wavBytes(Uint8List(4), 16000));
      final call = CallRecord('old', {'recording': 'old.wav'}, null, [], []);
      final heard = c.heardReplay(call, {'start_sample': 2, 'end_sample': 4});
      expect(heard, isNotNull);
      expect(heard!(), 'Not recorded.');
      expect(f.audio.opens, 0);
      final legacy = CallRecord('old', {}, null, [], []);
      final sentence = {'start_sample': 2, 'source_wav': 'old.wav'};
      expect(c.heardReplay(legacy, sentence), isNotNull);
      legacy.traces.add({'event': 'recording', 'state': 'stopped', 'samples': 2});
      expect(c.heardReplay(legacy, sentence), isNull);
      c.dispose();
    });
  });

  testWidgets('Models shows recording OFF immediately and ON applies only at the next Start', (tester) async {
    screen(tester, const Size(360, 780));
    final c = _Fixture(TesterClock(tester), record: true).controller;
    await tester.pumpWidget(LiveTranslatorApp(controller: c));
    await press(tester, keyed('start-stop'));
    try {
      await press(tester, keyed('strip-engine-pill'));
      final toggle = find.text("Record each call's microphone audio");
      final note = keyed('recording-live-note');
      await tester.ensureVisible(toggle);
      expect(note, findsOneWidget);
      expect(tester.widget<Text>(note).data,
          'Recording this conversation now. Switching off stops recording immediately.');
      expect(c.session!.recordingActive, isTrue);
      await press(tester, toggle);
      expect(tester.widget<Text>(note).data, 'Recording is off for this conversation.');
      expect(c.session!.recordingActive, isFalse);
      await press(tester, toggle);
      expect(tester.widget<Text>(note).data,
          'Recording is off for this conversation. Turning it on takes effect on the next Start.');
      expect(c.settings.saveSourceAudio, isTrue);
      expect(c.session!.recordingActive, isFalse);
      await press(tester, keyed('close-settings-sheet'));
      await press(tester, keyed('start-stop'));
      await wait(tester, 1.5);
      await press(tester, keyed('start-stop'));
      expect(c.session!.recordingActive, isTrue);
    } finally {
      final stopped = c.stop();
      await wait(tester, 3);
      await stopped;
      await tester.pumpWidget(const SizedBox());
      c.dispose();
    }
  });
}
