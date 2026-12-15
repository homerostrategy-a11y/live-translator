import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/audio/mixer.dart';
import 'package:live_translator_2/config/settings.dart';
import 'package:live_translator_2/pipeline/figures.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/session.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/pipeline/translation.dart';
import 'package:live_translator_2/pipeline/turns.dart';
import 'package:live_translator_2/pipeline/usage.dart';

import 'fake_audio.dart';
import 'fake_clock.dart';
import 'fake_recognizer.dart';
import 'fake_translator.dart';
import 'fake_voice.dart';
import 'memory_journal.dart';

export 'fake_audio.dart';
export 'fake_clock.dart';
export 'fake_recognizer.dart';
export 'fake_translator.dart';
export 'fake_voice.dart';
export 'memory_journal.dart';

/// What a voice bills for [text], as the service billed it (P1b-3: 13 Han characters and "？" were 27): 2 for each Han
/// character, 1 for anything else. The tests' own count, not the meter's.
int billedChars(String text) => text.runes.length + RegExp('[㐀-䶿一-鿿]').allMatches(text).length;

/// A session wired to the fakes on fake time: the real pipeline, the real mixer wrapper over a
/// fake native backend, and no sound. The speedups are off unless a test turns them on, so the
/// P0 tests keep the plain chain.
class Harness {
  Harness(
    this.async,
    List<Utterance> script, {
    Deadlines deadlines = const Deadlines(),
    bool checkAudio = false,
    Map<String, String> glossary = const {},
    bool saveSourceAudio = true,
    int maxLiveTurns = 120,
    Journal? journal,
    Speedups speedups = Speedups.off,
    StagePrices prices = const StagePrices(),
    int eosMs = 500,
    int partialEveryMs = 300,
    Translator? translator,
    Voice? voice,
    FigureChecker? figureCheck = checkFigures,
    void Function()? onCaptureEnding,
  })  : clock = FakeClock(async),
        recognizer = FakeRecognizer(script, checkAudio: checkAudio, eosMs: eosMs, partialEveryMs: partialEveryMs),
        journal = journal ?? MemoryJournal() {
    audio = FakeAudio(clock);
    sink = MixerSink(backend: audio, followDefault: true)..open(split: EarSplit.zhLeft);
    session = Session(
      clock: clock,
      mic: mic,
      recognizer: recognizer,
      translator: translator ?? this.translator,
      voice: voice ?? this.voice,
      sink: sink,
      journal: this.journal,
      glossary: glossary,
      deadlines: deadlines,
      speedups: speedups,
      prices: prices,
      saveSourceAudio: saveSourceAudio,
      maxLiveTurns: maxLiveTurns,
      mode: 'test',
      build: 'test',
      figureCheck: figureCheck,
      onCaptureEnding: onCaptureEnding,
    );
  }

  final FakeAsync async;
  final FakeClock clock;
  final FakeMic mic = FakeMic();
  final FakeRecognizer recognizer;
  final FakeTranslator translator = FakeTranslator();
  final FakeVoice voice = FakeVoice();
  late final FakeAudio audio;
  late final MixerSink sink;
  final Journal journal;
  late final Session session;

  MemoryJournal get memory => journal as MemoryJournal;

  void start() {
    unawaited(session.start());
    async.flushMicrotasks();
  }

  void run(double seconds) => async.elapse(Duration(milliseconds: (seconds * 1000).round()));

  /// Presses Stop and waits until it has finished.
  void stop() {
    var done = false;
    Object? error;
    StackTrace? trace;
    unawaited(session.stop().then((_) => done = true, onError: (Object e, StackTrace st) {
      error = e;
      trace = st;
      done = true;
    }));
    for (var i = 0; i < 100 && !done; i++) {
      async.elapse(const Duration(milliseconds: 100));
    }
    if (error != null) fail('Stop failed: $error $trace');
    expect(done, isTrue, reason: 'Stop did not finish (status ${session.status})');
  }

  /// Lets the fakes' leftover timers run out; afterwards nothing may be pending.
  void drain() {
    async.elapse(const Duration(seconds: 15));
    expect(async.pendingTimers, isEmpty);
  }

  List<Sentence> get sentences => [for (final t in session.book.turns) ...t.sentences];

  Sentence sentence(String heard) => sentences.firstWhere((s) => s.heard == heard);

  /// The journal's sentences with all their updates applied.
  List<Map<String, Object?>> get records => memory.record.sentences;

  Map<String, Object?> record(String heard) => records.firstWhere((r) => r['heard_text'] == heard);

  /// Voice requests per voice language.
  List<String> voicesIn(Lang lang) => [for (final r in voice.requests) if (r.lang == lang) r.text];
}
