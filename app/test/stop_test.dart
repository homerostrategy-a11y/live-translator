import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/session.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/pipeline/translation.dart';
import 'package:live_translator_2/pipeline/turns.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/store/history.dart';
import 'package:live_translator_2/store/journal.dart';

import 'fakes/harness.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('lt2_stop_'));
  tearDown(() => dir.deleteSync(recursive: true));

  group('Stop', () {
    test('with work in flight: every sentence ends final, the journal is complete, the export written', () {
      fakeAsync((async) {
        final journal = FileJournal.create(dir, DateTime(2026, 12, 5, 10, 30), ops: FileOps(pause: (_) {}));
        final h = Harness(async, [
          Utterance('Still being translated at Stop.', at: 1.0, seconds: 1.5),
          Utterance('正在播放的时候停止。', at: 3.0, seconds: 1.5),
          Utterance('Being spoken when Stop is pressed', at: 5.2, seconds: 2.0),
        ], journal: journal);
        h.translator.slow['Still being translated at Stop.'] = const Duration(seconds: 10);
        h.voice.fixedMs['[EN] 正在播放的时候停止。'] = 4000;
        h.start();
        h.run(6.0);
        expect(h.sentence('正在播放的时候停止。').state, SentenceState.speaking);
        expect(h.session.book.partial?.text, startsWith('Being'));
        h.stop();

        expect(h.session.status, SessionStatus.stopped);
        expect(h.mic.stops, 1);
        expect(h.recognizer.current.closed, isTrue);
        expect(h.recognizer.current.commits, 1, reason: 'the sentence being spoken is committed');
        final states = {for (final s in h.sentences) s.heard: [s.state, s.reason]};
        expect(states, {
          'Still being translated at Stop.': [SentenceState.notTranslated, 'stopped'],
          '正在播放的时候停止。': [SentenceState.textOnly, 'stopped'],
          'Being spoken when Stop is pressed': [SentenceState.textOnly, 'stopped'],
        });
        expect(h.sentence('Being spoken when Stop is pressed').translation, isNotNull);
        expect(h.voice.requestsFor('【中】Being spoken when Stop is pressed'), 0);

        // The journal: everything before session_end, nothing after it.
        final lines = journal.file.readAsLinesSync();
        final last = jsonDecode(lines.last) as Map<String, Object?>;
        expect(last['type'], 'session_end');
        expect([last['sentences'], last['turns'], last['reconnects']], [3, 3, 0]);
        final call = CallRecord.read(journal.file);
        expect(call.sentences.map((s) => s['state']), ['not_translated', 'text_only', 'text_only']);
        expect(call.end, isNotNull);

        // The export and the History entry are written from the journal.
        final md = File(joinPath(dir.path, '${journal.callId}.md')).readAsStringSync();
        expect(md, contains('Still being translated at Stop.'));
        expect(md, contains('| t2 |'));
        expect(md, contains('text only (stopped)'));
        final calls = HistoryIndex(dir).list();
        expect(calls.single.id, journal.callId);
        expect([calls.single.sentences, calls.single.endedAt], [3, isNotNull]);
        // The call's recording: every microphone sample up to Stop, its header final, and each
        // sentence's clip cut out of it by its sample positions.
        expect(call.start['recording'], '${journal.callId}.wav');
        final recording = journal.recordingFile;
        final whole = readWav(recording.readAsBytesSync())!;
        expect(whole.pcm16.length, h.mic.delivered * 2);
        expect(ByteData.sublistView(recording.readAsBytesSync()).getUint32(40, Endian.little), h.mic.delivered * 2);
        for (final s in call.sentences) {
          final (from, to) = (s['start_sample'] as int, s['end_sample'] as int);
          final clip = readWavSlice(recording, from, to)!;
          expect(clip.pcm16.length, (to - from) * 2);
          expect(badSamples(MicFrame(clip.pcm16, from)), 0);
        }

        h.async.elapse(const Duration(seconds: 15));
        expect(journal.file.readAsLinesSync(), lines, reason: 'nothing is written after Stop');
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('Stop cancels playing and queued voices before mixer close and microphone stop', () {
      fakeAsync((async) {
        const first = 'Still speaking.', second = 'Waiting to speak.';
        late final Harness h;
        int? voicesAtClose, micStopsAtClose;
        h = Harness(async, [
          Utterance(first, at: 1.0, seconds: 0.5),
          Utterance(second, at: 2.0, seconds: 0.5),
        ], onCaptureEnding: () {
          voicesAtClose = h.session.voicing.length;
          micStopsAtClose = h.mic.stops;
          h.sink.close();
        });
        h.voice.fixedMs['【中】$first'] = 3000;
        h.mic.stopDelay = const Duration(milliseconds: 800);
        h.start();
        h.run(3.75);
        final speaking = h.sentence(first), waiting = h.sentence(second);
        expect(h.session.voicing.length, greaterThan(0));
        expect(h.sink.queuedMs(Lang.zh), greaterThan(0));
        expect((speaking.state, waiting.state), (SentenceState.speaking, SentenceState.speaking));
        expect(speaking.firstAudioMs, isNotNull);
        expect(waiting.firstAudioMs, isNull, reason: 'the second voice is queued on the same ear');
        h.stop();
        h.drain();

        expect((voicesAtClose, micStopsAtClose), (0, 0));
        expect(h.audio.clears.first, greaterThan(0), reason: 'the sounding lane was cleared while the mixer was open');
        expect(h.audio.closes, 1);
        for (final s in [speaking, waiting]) {
          expect((s.state, s.reason), (SentenceState.textOnly, 'stopped'));
          final row = h.record(s.heard);
          expect((row['state'], row['reason']), ('text_only', 'stopped'));
        }
        expect(h.sink.refusedPushes, 0);
        final end = h.memory.rows.last;
        expect((end['type'], end['refused_pushes']), ('session_end', 0));
      });
    });

    test('a translation that ends while Stop waits, its voice asked for: the journal and the screen end the same', () {
      fakeAsync((async) {
        const heard = 'The samples are ready and can leave tomorrow.';
        final h = Harness(async, [Utterance(heard, at: 1.0, seconds: 1.5)],
            speedups: const Speedups(earlyTranslation: false));
        // The first clause comes 400 ms after the final text and the voice is asked for it; the rest comes
        // 150 ms later, and the voice's first audio 300 ms after the ask.
        h.translator.pieces[heard] = ['【中】样品已经准备好了，', '明天可以发货。'];
        h.mic.stopDelay = const Duration(milliseconds: 500);
        h.start();
        h.run(3.45);
        expect(h.sentence(heard).state, SentenceState.translating);
        expect(h.voice.requests, hasLength(1), reason: 'the voice is asked for the first clause');
        h.stop();

        final s = h.sentence(heard), row = h.record(heard);
        const text = '【中】样品已经准备好了，明天可以发货。';
        expect((s.translation, s.state, s.reason), (text, SentenceState.textOnly, 'stopped'));
        expect((row['translated_text'], row['state'], row['reason']), (text, 'text_only', 'stopped'));
        expect(h.voice.requests.map((r) => r.text), ['【中】样品已经准备好了，']);
        expect(h.memory.traces('voice_request'), isEmpty, reason: 'its voice ended with the sentence');
        h.drain();
      });
    });

    // Item 9 of the pipeline review: final at 2.5 s, Stop at 2.7 s, the re-hearing answers at 3.5 s (or 2.8 s).
    for (final rehearMs in [1000, 300]) {
      test('a re-hearing that ends while Stop waits ($rehearMs ms) asks the translator for nothing', () {
        fakeAsync((async) {
          final h = Harness(async, [Utterance('สวัสดีครับ', at: 1.0, seconds: 1.0, label: 'th')]);
          h.recognizer
            ..rehearAnswer = '你好。'
            ..rehearDelay = Duration(milliseconds: rehearMs);
          h.start();
          h.run(2.7);
          expect(h.sentences.single.state, SentenceState.rehearing);
          h.stop();
          expect(h.translator.requests, isEmpty);
          final r = h.records.single;
          expect((r['state'], r['reason'], r['heard_text'], r['reheard']),
              ('not_translated', 'stopped', '你好。', true));
          h.drain();
        });
      });
    }

    test('a final that needs re-hearing during microphone shutdown reserves no playback slot', () {
      fakeAsync((async) {
        final h = Harness(async, [Utterance('สวัสดีครับ', at: 1.0, seconds: 1.0, label: 'th')]);
        h.recognizer
          ..rehearAnswer = '你好。'
          ..rehearDelay = const Duration(milliseconds: 300);
        h.mic.stopDelay = const Duration(milliseconds: 800);
        h.start();
        h.run(2.4);
        unawaited(h.session.stop());
        h.run(0.2); // The final arrives at 2.5 s while capture is stopping.
        expect(h.sentences.single.state, SentenceState.rehearing);
        expect(h.session.playback.length(Lang.en), 0);
        h.drain();
        expect(h.records.single['reason'], 'stopped');
        expect(h.voice.requests, isEmpty);
      });
    });

    // Item 33 of the pipeline review: rule 5, the journal before the screen, at every change the screen is told.
    test('every final state and translation the screen is told of is in the journal already', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('This one plays.', at: 1.0, seconds: 1.0),
          Utterance('This one fails.', at: 2.5, seconds: 1.0),
          Utterance('这个没有声音。', at: 4.0, seconds: 1.0),
          Utterance('This one comes late.', at: 5.5, seconds: 1.0),
          Utterance('Still being translated at Stop.', at: 9.0, seconds: 1.0),
        ], speedups: const Speedups(earlyTranslation: false));
        h.translator
          ..failing.add('This one fails.')
          ..slow['Still being translated at Stop.'] = const Duration(seconds: 10)
          ..slow['This one comes late.'] = const Duration(seconds: 6);
        h.voice.failing.add('[EN] 这个没有声音。');
        final seen = <String>[];
        h.session.onChange = () {
          for (final s in h.sentences) {
            final rows = h.memory.rows.where((r) => r['id'] == s.id);
            if (s.state.isFinal && !rows.any((r) => r['state'] == s.state.code)) seen.add('${s.id} ${s.state.code}');
            final text = s.translation;
            if (text != null && !rows.any((r) => r['translated_text'] == text)) seen.add('${s.id} text');
          }
        };
        h.start();
        h.run(13.2);
        h.stop();
        expect(h.sentences.map((s) => (s.state.code, s.reason)), [
          ('played', null),
          ('not_translated', 'translator_error'),
          ('text_only', 'voice_error'),
          ('text_only', 'late_translation'),
          ('not_translated', 'stopped'),
        ]);
        expect(seen, isEmpty, reason: 'shown before it was in the journal');
        h.drain();
      });
    });

    test('before the first connection opened: the call still ends cleanly', () {
      fakeAsync((async) {
        final h = Harness(async, [Utterance('Too early.', at: 0.5, seconds: 1.0)]);
        h.recognizer.connectDelay = const Duration(seconds: 3);
        h.start();
        h.run(1.0);
        h.stop();

        expect(h.memory.rows.last['type'], 'session_end');
        expect(h.memory.finished, isTrue);
        expect(h.sentences, isEmpty);
        h.run(3);
        expect(h.recognizer.current.closed, isTrue, reason: 'the late connection is closed at once');
        h.drain();
      });
    });

    test('when the microphone cannot start: the call ends with the reason in the journal', () {
      fakeAsync((async) {
        final h = Harness(async, const []);
        h.mic.failStart = true;
        Object? error;
        unawaited(h.session.start().catchError((Object e) {
          error = e;
        }));
        h.run(3);

        expect(error, isA<StateError>());
        expect(h.session.status, SessionStatus.stopped);
        final mic = h.memory.traces('mic').single;
        expect([mic['state'], mic['error']], ['failed', contains('microphone busy')]);
        expect(h.memory.rows.last['type'], 'session_end');
        h.drain();
      });
    });
  });
}
