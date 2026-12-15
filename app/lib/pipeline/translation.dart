import 'dart:async';
import 'dart:typed_data';

import '../config/settings.dart';
import 'audio_decision.dart';
import 'audio_ring.dart';
import 'clock.dart';
import 'fallback.dart';
import 'language.dart';
import 'playback.dart';
import 'session.dart';
import 'stages.dart';
import 'turns.dart';
import 'usage.dart';

part 'rehearing.dart';

/// The speedups of README section 6 that live in the pipeline. The other two belong to the
/// adapters: the 400 ms end of sentence and the warm connections.
class Speedups {
  const Speedups({this.earlyTranslation = true, this.stableMs = 300, this.maxEarlyPerSentence = 3,
      this.voiceFromFirstClause = true});

  /// The plain chain: the final text is translated, and the voice gets the whole translation.
  static const Speedups off = Speedups(earlyTranslation: false, voiceFromFirstClause: false);

  /// Speedup 2: translate the live text once it has not changed for [stableMs]. The result is
  /// used only if the final text is the same.
  final bool earlyTranslation;
  final int stableMs;

  /// Early translations for one sentence at most; each one is a request.
  final int maxEarlyPerSentence;

  /// Speedup 3: the voice starts on the first complete clause of the streamed translation.
  final bool voiceFromFirstClause;

  Map<String, Object?> toJson() => {'early_translation': earlyTranslation,
      if (earlyTranslation) 'stable_ms': stableMs, 'voice_from_first_clause': voiceFromFirstClause};
}

/// A recognizer whose provider supplies timing for the whole stage set.
abstract interface class TimedRecognizer implements Recognizer {
  Speedups get speedups;
  Deadlines get deadlines;
}

const String _fullWidthStops = '，。！？；：';
const String _latinStops = ',.!?;:';
final RegExp _unit = RegExp(r'[㐀-䶿一-鿿]|[A-Za-z0-9À-ÿ]+');

/// Where the complete clauses of a growing translation end after offset [from]: at a full-width
/// mark (，。！？；：), or at a Latin one followed by a space, so "3.5" and "1,000" are never cut.
/// A piece of fewer than [minUnits] words or Han characters joins the next one.
List<int> clauseEnds(String text, int from, {int minUnits = 4}) {
  final ends = <int>[];
  var start = from;
  for (var i = from; i < text.length; i++) {
    final c = text[i];
    final stop = _fullWidthStops.contains(c) || (_latinStops.contains(c) && i + 1 < text.length && text[i + 1] == ' ');
    if (!stop || _unit.allMatches(text.substring(start, i + 1)).length < minUnits) continue;
    ends.add(i + 1);
    start = i + 1;
  }
  return ends;
}

/// The clauses of one translation in order, for its voice. Each voice try reads them from the
/// first; reading ends when the translation does.
class ClauseFeed {
  final List<String> _clauses = [];
  final Completer<void> _first = Completer<void>();
  Completer<void>? _wake;
  bool _closed = false;

  bool get isEmpty => _clauses.isEmpty;
  int get chars => _clauses.fold(0, (n, c) => n + c.length);

  /// Completes at the first clause, or when the feed ends without one.
  Future<void> get first => _first.future;

  void add(String clause) {
    if (_closed || clause.isEmpty) return;
    _clauses.add(clause);
    _signal();
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _signal();
  }

  void _signal() {
    if (!_first.isCompleted) _first.complete();
    final wake = _wake;
    _wake = null;
    wake?.complete();
  }

  Stream<String> read() async* {
    var i = 0;
    while (true) {
      while (i < _clauses.length) {
        yield _clauses[i++];
      }
      if (_closed) return;
      await (_wake ??= Completer<void>()).future;
    }
  }
}

/// One sentence's translation as it streams (speedups 2 and 3). As in [RetryingStage], the answer has a deadline,
/// there is one retry from the same request, and the first answer of either try wins. The complete clauses of the
/// answer go to [feed] as they arrive. The first try that gives a clause is kept and the other is cancelled; if the
/// kept try breaks, or is not done by the second deadline, the run ends as `broken` with the text that came (`ok` once
/// it said its answer is whole), and so does a [cancel] once the card shows clauses. An answer after the run gave up
/// goes to [onLate] if it comes within 4 more deadlines; after that the tries are let go and [onLate] gets ''
/// ([cancel] lets them go at once). The clauses also go to [onClauses], for the card, of one try at a time: the first
/// that gives one, and the other only if that one fails.
class TranslationRun {
  TranslationRun(this._open, this.deadline, this._clock, {this.cutClauses = true, this.boundResponse = false,
      this.onMeter, this.onLate})
      : _t0 = _clock.nowMs {
    _attempt();
  }

  final Stream<TranslationUpdate> Function() _open;
  final Duration deadline;
  final Clock _clock;
  final bool cutClauses;
  final bool boundResponse;
  final int _t0;
  final ClauseFeed feed = ClauseFeed();

  /// Each try started (`requests` 1) and each usage the provider reported (`requests` 0).
  void Function(int requests, Usage usage)? onMeter;
  void Function(String text)? onLate;

  /// [clauses] has changed while the run streams: more of them, or none when their try failed.
  void Function(String clauses)? onClauses;

  final Completer<StageResult<String>> _done = Completer<StageResult<String>>();
  final List<StreamSubscription<TranslationUpdate>?> _subs = [null, null];
  final List<String> _texts = ['', ''];

  /// Per try: where its last complete clause ends.
  final List<int> _cuts = [0, 0];
  Timer? _timer;
  int _started = 0;
  int _failed = 0;
  int? _kept, _showing, _whole;
  bool _late = false;
  String? _outcome;

  Future<StageResult<String>> get result => _done.future;

  /// The complete clauses so far of the try the card shows.
  String get clauses => switch (_showing) { final k? => _texts[k].substring(0, _cuts[k]).trim(), null => '' };

  /// `ok`, `broken`, `timeout`, `error` or `cancelled` once the run has ended; null before.
  String? get outcome => _outcome;

  void cancel() => _showing != null && !_done.isCompleted
      ? _broken(_showing!, 'stopped')
      : _end(StageResult<String>(null, _started, 'cancelled'));

  void _attempt() {
    final k = _started++;
    onMeter?.call(1, Usage.none);
    _timer?.cancel();
    _timer = Timer(deadline, _onDeadline);
    try {
      _subs[k] = _open().listen((u) => _onUpdate(k, u),
          onError: (Object e) => _onError(k, e), onDone: () => _onDone(k), cancelOnError: true);
    } catch (e) {
      _onError(k, e);
    }
  }

  void _onUpdate(int k, TranslationUpdate u) {
    final usage = u.usage;
    if (usage != null && !usage.isEmpty) onMeter?.call(0, usage);
    if (_whole != k) _texts[k] = u.text;
    if (_done.isCompleted || (_kept != null && _kept != k) || _whole == k) return;
    if (u.whole && u.text.trim().isNotEmpty) {
      _complete(k);
      return feed.close(); // the voice has the last clause now, not at the stream's end
    }
    if (!cutClauses) {
      _cuts[k] = u.text.length;
      if (u.text.trim().isNotEmpty && (_showing ??= k) == k) {
        if (boundResponse && _kept == null) _keep(k);
        onClauses?.call(u.text.trim());
      }
      return;
    }
    final ends = clauseEnds(u.text, _cuts[k]);
    if (ends.isEmpty) return;
    if (_kept == null) _keep(k);
    var from = _cuts[k];
    for (final e in ends) {
      feed.add(u.text.substring(from, e).trim());
      from = e;
    }
    _cuts[k] = ends.last;
    if ((_showing ??= k) == k) onClauses?.call(clauses);
  }

  void _keep(int k) {
    _kept = k;
    _cancelTries(except: k);
    _timer?.cancel();
    // This adapter bounds the rest of its own response, including any spoken audio after its first text.
    if (boundResponse) return;
    final left = deadline * 2 - Duration(milliseconds: _clock.nowMs - _t0);
    _timer = Timer(left.isNegative ? Duration.zero : left, () => _broken(k, 'too slow'));
  }

  void _onDone(int k) {
    _subs[k] = null;
    final text = _texts[k].trim();
    if (_done.isCompleted) {
      if (_late && text.isNotEmpty) _letGo(text);
      return;
    }
    if (_kept != null && _kept != k) return;
    if (text.isEmpty) return _onError(k, StateError('empty answer'));
    _complete(k);
    _end(StageResult<String>(text, _started, 'ok'));
  }

  /// Try [k]'s answer is whole (its stop chunk, or its end): the rest goes to the voice and the card, and nothing after
  /// it can break the answer. The result still waits for the stream's end, so usage after the stop is counted.
  void _complete(int k) {
    if (_whole == k) return;
    if (_kept != k) _keep(k);
    _whole = k;
    if (!cutClauses) _cuts[k] = 0; // the voice gets the translation whole
    final rest = _texts[k].substring(_cuts[k]).trim(); // no letter or digit of any script (a quote): no clause
    if (feed.isEmpty || rest.contains(RegExp(r'[\p{L}\p{N}]', unicode: true))) feed.add(rest);
    _cuts[k] = _texts[k].length;
    _showing = k;
    onClauses?.call(clauses);
  }

  void _onError(int k, Object e) {
    _subs[k] = null;
    if (_done.isCompleted) return;
    if (_kept == k) {
      _broken(k, e);
      return;
    }
    if (_kept != null) return;
    if (_showing == k) {
      // Its clauses leave the card; those of the other try take their place, now or as they come.
      _showing = _cuts[1 - k] > 0 ? 1 - k : null;
      onClauses?.call(clauses);
    }
    _failed++;
    if (!boundResponse && _started < 2 && e is! Refusal) {
      _attempt();
    } else if (_failed >= _started || e is Refusal) { // a refusal ends the run at once: no try can pass it
      _end(StageResult<String>(null, _started, 'error', error: e));
    }
  }

  void _onDeadline() {
    if (_done.isCompleted || _kept != null) return;
    if (!boundResponse && _started < 2) {
      _attempt();
    } else {
      _late = true;
      _end(StageResult<String>(null, _started, 'timeout'), keepTries: true);
      _timer = Timer(deadline * 4, () => _letGo(''));
    }
  }

  void _letGo(String late) {
    _late = false;
    cancel();
    onLate?.call(late);
  }

  void _broken(int k, Object? error) {
    if (_done.isCompleted) return;
    final text = _texts[k].trim(), whole = _whole == k; // nothing after its stop breaks a whole answer
    _end(StageResult<String>(text.isEmpty ? null : text, _started, whole ? 'ok' : 'broken',
        error: whole ? null : error));
  }

  /// The result is completed before the feed closes, so the session records the translation
  /// before the voice can end.
  void _end(StageResult<String> r, {bool keepTries = false}) {
    _timer?.cancel();
    _timer = null;
    if (!keepTries) _cancelTries();
    if (!_done.isCompleted) {
      _outcome = r.outcome;
      _done.complete(r);
    }
    feed.close();
  }

  void _cancelTries({int? except}) {
    for (var i = 0; i < _subs.length; i++) {
      if (i == except) continue;
      _subs[i]?.cancel().ignore();
      _subs[i] = null;
    }
  }
}

/// Speedup 2: a translation started on live text that has held still for [Speedups.stableMs].
/// The sentence's final takes it only if the text and language are the same and it has not
/// failed; otherwise it is dropped before anything shows.
class EarlyTranslations {
  EarlyTranslations(this.speedups, {required this.start, required this.trace});

  final Speedups speedups;
  final TranslationRun Function(LivePartial live) start;
  final void Function(String event, Map<String, Object?> fields) trace;

  Timer? _timer;
  LivePartial? _live;
  LivePartial? _runFor;
  TranslationRun? _run;
  int _count = 0;

  /// The live text of the sentence being spoken; null when it is gone.
  void onPartial(LivePartial? live) {
    final last = _live;
    if (live != null && last != null && live.text == last.text && live.lang == last.lang) return;
    _live = live;
    _timer?.cancel();
    _timer = null;
    final runFor = _runFor;
    if (_run != null && (live == null || live.text != runFor!.text || live.lang != runFor.lang)) {
      _drop('text_changed');
    }
    if (live == null || live.offPair || live.text.trim().isEmpty || _count >= speedups.maxEarlyPerSentence) return;
    _timer = Timer(Duration(milliseconds: speedups.stableMs), () {
      _timer = null;
      _count++;
      _runFor = live;
      _run = start(live);
    });
  }

  /// The sentence's final: the early translation if it is of exactly [text] in [lang].
  TranslationRun? take(String text, Lang lang) {
    _timer?.cancel();
    _timer = null;
    _live = null;
    _count = 0;
    final run = _run;
    final runFor = _runFor;
    if (run == null || runFor == null) return null;
    final same = runFor.text.trim() == text && runFor.lang == lang;
    if (same && (run.outcome == null || run.outcome == 'ok')) {
      _run = null;
      return run;
    }
    _drop(same ? 'early_failed' : 'final_differs');
    return null;
  }

  /// The live text is gone without a final (a reconnect, Stop).
  void reset(String reason) {
    _timer?.cancel();
    _timer = null;
    _live = null;
    _count = 0;
    _drop(reason);
  }

  void _drop(String reason) {
    final run = _run;
    _run = null;
    if (run == null) return;
    run.cancel();
    trace('early_translation', {'state': 'dropped', 'reason': reason});
  }
}

/// Each sentence from its final text to its translation: a sentence outside the pair is heard
/// again with the Mandarin pin first; the translation gets the sentence, its card context and the
/// glossary, or the early run on the same live text is used; the voice starts at the first clause
/// ([speak]); a translation that comes after the stage gave up is shown as text only.
class Translating {
  Translating(this.call, this.translator, this.rehearer, this.book, this.playback, this.meter,
      {required this.speak, required this.clock, required this.deadlines,
       required this.speedups, required Map<String, String> glossary, this.startVoiceEarly = false, this.cancelVoice})
      : glossary = Map.unmodifiable(glossary);

  final Session call;
  final Translator translator;
  final Rehearer rehearer;
  final TurnBook book;
  final PlaybackQueue playback;
  final UsageMeter meter;

  /// Starts the voice of a sentence on the clauses of its translation.
  final void Function(Sentence s, ClauseFeed feed, {bool fallback}) speak;
  final bool startVoiceEarly;
  final void Function(String id)? cancelVoice;
  final Clock clock;
  final Deadlines deadlines;
  final Speedups speedups;
  Map<String, String> glossary;
  final Set<RetryingStage<Object?>> _stages = {};
  final Set<TranslationRun> _runs = {};

  /// Re-hearings and translations in flight.
  int get length => _stages.length + _runs.length;

  /// What Stop waits for: the re-hearings, then the translations.
  List<Future<StageResult<Object?>>> get pending =>
      [..._stages.map((s) => s.result), ..._runs.map((r) => r.result)];

  /// Stop: everything still in flight is cancelled, and the answers still awaited after a timeout are let go.
  void cancelAll() {
    for (final stage in _stages.toList()) {
      stage.cancel();
    }
    for (final run in _runs.toList()) {
      run.cancel();
    }
    _runs.clear();
  }

  TranslationRun _newRun(TranslationRequest request, void Function(int, Usage) onMeter) {
    final fallback = translator is ModelFallbackStage;
    return TranslationRun(() => translator.translate(request), fallback ? deadlines.translate * 2 : deadlines.translate,
        clock, cutClauses: !call.voice.isSilent && !startVoiceEarly && speedups.voiceFromFirstClause,
        boundResponse: startVoiceEarly || fallback, onMeter: onMeter);
  }

  /// Speedup 2: the live text has held still; its translation waits for the final. Its refusal reaches the call.
  TranslationRun early(LivePartial live) {
    final probe = Sentence(
        id: '', lang: live.lang, heard: live.text, startSample: live.startSample,
        endSample: live.startSample, speechEndMs: 0);
    final request =
        TranslationRequest(text: live.text.trim(), from: live.lang, context: book.contextFor(probe),
            glossary: glossary);
    final run = _newRun(request, (n, u) => meter.translation(null, n, u));
    unawaited(run.result.then((r) => call.refused(r.error)));
    return run;
  }

  Future<void> translate(Sentence s, {TranslationRun? early}) async {
    s.state = SentenceState.translating;
    final silent = call.voice.isSilent;
    final turn = s.boundTurn, recognizer = call.recognizer;
    final FallbackRenderer? renderer = turn == null && recognizer is FallbackRenderer
        ? recognizer as FallbackRenderer : null;
    if (!silent && call.running && s.voiceEnded == null) {
      playback.open(s.id, s.lang.other, consents: renderer == null ? s.voiceConsents : const {});
    }
    final t0 = clock.nowMs;
    void count(int n, Usage u) => meter.translation(s.usage, n, u);
    final TranslationRun run;
    if (turn != null) {
      run = TranslationRun(() => turn.text, deadlines.translate, clock, cutClauses: false, boundResponse: true,
          onMeter: count);
    } else {
      final request = TranslationRequest(text: s.heard, from: s.lang, context: book.contextFor(s),
          glossary: glossary, startSample: s.startSample, reheard: s.reheard,
          sourceLangName: s.detectedLang == 'ko' ? 'Korean' : null);
      run = renderer == null ? early ?? _newRun(request, count) : TranslationRun(
          () => renderer.translateFallback(request, sourceLangOverride: request.sourceLangName),
          deadlines.translate, clock, cutClauses: !silent && speedups.voiceFromFirstClause, boundResponse: false,
          onMeter: (n, u) => meter.fallbackTranslation(s.usage, n, u));
    }
    run.onLate = (late) {
      _runs.remove(run);
      if (late.isNotEmpty) _onLate(s, late);
    };
    // From here on the run is this sentence's: an early one showed nothing while it ran on live text.
    run.onClauses = (clauses) => _arrived(s, clauses);
    if (run.clauses.isNotEmpty) _arrived(s, run.clauses);
    _runs.add(run);
    if (turn != null || (renderer == null && startVoiceEarly)) {
      if (call.running && !s.state.isFinal && s.voiceEnded == null) speak(s, run.feed);
    } else if (!silent) {
      unawaited(run.feed.first.then((_) {
        if (!run.feed.isEmpty && call.running && !s.state.isFinal && s.voiceEnded == null) {
          speak(s, run.feed, fallback: renderer != null);
        }
      }));
    }
    final r = await run.result;
    if (r.outcome != 'timeout') _runs.remove(run); // a timed-out run stays until it lets its tries go
    _traceRequest('translate', s, r, t0, early: early != null);
    if (r.value == null) {
      cancelVoice?.call(s.id);
      if (r.error is InputDirectionChanged) {
        playback.end(s.id); // translated audio can arrive before the first word of the output transcript
      } else {
        playback.cancel(s.id);
      }
      _arrived(s, '');
      if (turn != null && recognizer is FallbackRenderer && (s.reheard || s.detectedLang == 'ko') &&
          s.firstAudioMs == null && s.state != SentenceState.speaking && call.running && !s.state.isFinal) {
        // Retire both live streams, including a late text after timeout. A null turn cannot enter this branch again.
        run.cancel();
        _runs.remove(run);
        s.boundTurn = null;
        if (const {'voice_error', 'voice_timeout', 'no_audio'}.contains(s.voiceEnded?.$2)) s.voiceEnded = null;
        return translate(s);
      }
    }
    if (call.stopped) return;
    if (r.value != null && s.translation == null) {
      s
        ..translation = r.value
        ..arriving = null
        ..firstTextMs ??= call.elapsedMs - s.speechEndMs;
      s.translationBroken = r.outcome == 'broken'; // marked cut wherever it shows, whatever its final reason
      call.journal.append({'type': 'sentence_update', 'id': s.id, 'translated_text': s.translation,
          'first_text_ms': s.firstTextMs, 'translate_attempts': r.attempts,
          if (r.outcome == 'broken') 'translation_broken': true});
      call.translated(s);
    }
    if (s.state.isFinal) return;
    if (r.value == null) {
      call.finish(s, SentenceState.notTranslated, r.outcome == 'cancelled' ? 'stopped' : 'translator_${r.outcome}');
      return;
    }
    if (silent) return call.finish(s, SentenceState.textOnly, 'text_only_engine');
    if (s.voiceEnded case (final state, final reason)) return call.finish(s, state, reason); // also during Stop
    if (!call.running) return call.finish(s, SentenceState.textOnly, 'stopped');
    if (s.state == SentenceState.translating) s.state = SentenceState.voicing;
    call.changed();
  }

  /// The complete clauses of the sentence's translation so far go on the card, and the first of
  /// them is its first text. None: the try that gave them failed, and they leave the card.
  void _arrived(Sentence s, String clauses) {
    if (s.translation != null) return;
    s
      ..arriving = clauses.isEmpty ? null : clauses
      ..firstTextMs = clauses.isEmpty ? null : (s.firstTextMs ?? call.elapsedMs - s.speechEndMs);
    call.changed();
  }

  /// A translation that came after the stage gave up: shown as text only, never spoken late.
  void _onLate(Sentence s, String text) {
    if (call.stopped || s.state != SentenceState.notTranslated) return;
    s
      ..translation = text
      ..state = SentenceState.textOnly
      ..reason = 'late_translation'
      ..firstTextMs = call.elapsedMs - s.speechEndMs;
    call.journal.append({'type': 'sentence_update', 'id': s.id, 'translated_text': text, 'first_text_ms': s.firstTextMs,
        'state': s.state.code, 'reason': s.reason, ...meter.sentenceFields(s.usage)});
    call.translated(s);
    call.changed();
  }

  /// The `translate_request` or `rehear_request` row of [s]; `early` only for an early translation.
  void _traceRequest(String name, Sentence s, StageResult<String> r, int t0, {bool early = false}) {
    call.refused(r.error);
    call.trace('${name}_request', {'id': s.id, 'attempts': r.attempts, 'outcome': r.outcome, 'ms': clock.nowMs - t0,
        if (early) 'early': true, if (r.error != null) 'error': redactSecrets('${r.error}')});
  }
}
