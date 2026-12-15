import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/demo/demo.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/session.dart';
import 'package:live_translator_2/pipeline/turns.dart';

import 'fakes/harness.dart';

void main() {
  test('the offline demo plays its whole script through the real session, silently', () {
    fakeAsync((async) {
      final clock = FakeClock(async);
      final journal = MemoryJournal();
      final session = Session(
        clock: clock,
        mic: DemoMic(),
        recognizer: DemoRecognizer(demoScript),
        translator: DemoTranslator(demoScript),
        voice: DemoVoice(),
        sink: SilentSink(clock),
        journal: journal,
        mode: 'offline_demo',
      );
      unawaited(session.start());
      async.elapse(const Duration(seconds: 70));
      var stopped = false;
      unawaited(session.stop().then((_) => stopped = true));
      async.elapse(const Duration(seconds: 5));
      expect(stopped, isTrue);

      final sentences = [for (final t in session.book.turns) ...t.sentences];
      expect(sentences.map((s) => s.heard), demoScript.map((l) => l.text));
      expect(sentences.map((s) => s.lang), demoScript.map((l) => l.lang));
      expect(sentences.map((s) => s.translation), demoScript.map((l) => l.translation));
      expect(sentences.every((s) => s.state == SentenceState.played), isTrue);
      // Short replies get their own card; same-side sentences close together share one.
      expect(session.book.turns.map((t) => t.lang), [
        Lang.en, Lang.zh, Lang.en, Lang.zh, Lang.en, Lang.zh, Lang.en, //
      ]);
      // The order, the price and the two Fridays have figures; each was checked once its translation was final.
      expect(sentences.where((s) => s.hasFigures).map((s) => s.id), ['s3', 's5', 's6', 's10']);
      expect(sentences.where((s) => s.figures != null).map((s) => '${s.id} ${s.figures!.differ}'),
          ['s3 false', 's5 false', 's6 false', 's10 false']);
      expect(journal.rows.last['type'], 'session_end');
      expect(async.pendingTimers, isEmpty);
    });
  });
}
