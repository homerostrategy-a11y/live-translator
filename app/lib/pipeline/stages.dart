/// What the session works through: the microphone, the three stages a sentence goes through
/// (recognizer, translator, voice) with their event types, and the journal, plus the deadline
/// rules all stages share. Provider adapters (phase 1) implement the stages; provider ids and
/// protocol never leave the adapter.
library;

import 'dart:async';
import 'dart:typed_data';

import 'clock.dart';
import 'language.dart';

/// One block of microphone audio (16 kHz mono PCM16) with the session index of its first sample.
class MicFrame {
  MicFrame(this.pcm16, this.firstSample);

  final Uint8List pcm16;
  final int firstSample;

  int get sampleCount => pcm16.length ~/ 2;
  int get endSample => firstSample + sampleCount;
}

/// The microphone: raw 16 kHz mono PCM16 chunks in capture order.
abstract class MicSource {
  Future<Stream<Uint8List>> start();
  Future<void> stop();
}

/// A microphone with native resources that outlive an individual capture.
abstract interface class DisposableMic implements MicSource {
  Future<void> dispose();
}

/// What one stage request used, as the provider reported it or as the app counted it.
class Usage {
  const Usage({this.audioMs = 0, this.inputTokens = 0, this.outputTokens = 0, this.characters = 0});

  static const Usage none = Usage();

  /// Audio sent to a recognizer.
  final int audioMs;
  final int inputTokens;
  final int outputTokens;

  /// Text sent to a voice.
  final int characters;

  bool get isEmpty => audioMs == 0 && inputTokens == 0 && outputTokens == 0 && characters == 0;

  Usage operator +(Usage o) => Usage(
        audioMs: audioMs + o.audioMs,
        inputTokens: inputTokens + o.inputTokens,
        outputTokens: outputTokens + o.outputTokens,
        characters: characters + o.characters,
      );
}

/// Recognizes saved audio again with the language pinned (a sentence outside the pair).
abstract class Rehearer {
  Future<String> rehear(Uint8List pcm16, {required Lang pinned});
}

abstract interface class CancellableRehearer implements Rehearer {
  @override
  Future<String> rehear(Uint8List pcm16, {required Lang pinned, Future<void>? cancelled});
}

/// One streaming recognizer for both languages.
abstract class Recognizer implements Rehearer {
  /// Opens a connection for audio from about session sample [firstSample]; each frame sent says
  /// where it really lies. All sample positions in its events are session sample indices.
  Future<RecognizerConnection> connect({required int firstSample});
}

/// A stage that keeps its connection open between sentences (speedup 4): the session warms it at
/// Start, so the first sentence finds it open, and closes it at Stop.
abstract class WarmStage {
  Future<void> warmUp();
  Future<void> close();
}

/// Opens the warm stages among [stages] at Start, without waiting. A failure goes to [onError],
/// and that stage opens on first use (whatever its future carries: an HTTP warm-up's is the answer's status).
void warmUp(Iterable<Object> stages, void Function(Object error) onError) {
  for (final stage in stages.toSet()) {
    if (stage is WarmStage) unawaited(stage.warmUp().then<void>((_) {}, onError: onError));
  }
}

abstract class RecognizerConnection {
  Stream<RecognizerEvent> get events;

  /// Audio in capture order, without gaps.
  void send(MicFrame frame);

  /// Ends the sentence being spoken now (the 15 s cap, and Stop).
  void commit();

  Future<void> close();
}

/// Independent source directions can finish disjoint stretches of microphone audio out of chronological order.
abstract interface class InterleavedRecognizerConnection implements RecognizerConnection {}

/// Exclusive end of microphone audio delivered to the wire, excluding paced frames still waiting.
abstract interface class SentCursorConnection implements RecognizerConnection {
  int? get lastSentSample;
}

/// A clip recognizer may still have speech to finish at Stop without having emitted any partial text.
abstract interface class DrainingRecognizerConnection implements RecognizerConnection {
  /// Ends input and completes once all outstanding finals have reached the listener.
  /// At the Stop deadline, [close] cancels unfinished clips and completes after delivering ready finals.
  Future<void> commitAndDrain();
}

sealed class RecognizerEvent {
  const RecognizerEvent();
}

/// Live text of the sentence being spoken; each one replaces the one before.
class PartialText extends RecognizerEvent {
  const PartialText(this.text, {required this.startSample, this.label, this.socketLang});

  final String text;
  final int startSample;
  final String? label;
  final Lang? socketLang;
}

/// Mic activity on a clip recognizer, before there are any transcribed words.
class SpeechIndicator extends PartialText {
  const SpeechIndicator({required super.startSample, bool listening = true}) : super(listening ? 'Listening…' : '');
}

class TranscriptionFailure extends FinalSentence {
  const TranscriptionFailure(String reason, {required super.startSample, required super.endSample})
      : super('', failure: reason);
}

/// A candidate or superseded partial that no longer owns an open hearing.
class RecognizerIgnored extends RecognizerEvent {
  const RecognizerIgnored({required this.startSample, required this.endSample, required this.reason, this.lang});
  final int startSample, endSample;
  final String reason;
  final Lang? lang;
}

/// Authoritative input text for a previously published hearing. Its original reply stays bound.
class TranscriptRevision extends RecognizerEvent {
  const TranscriptRevision(this.text, {required this.startSample, required this.endSample, required this.lang,
      this.label, this.hearingKey, this.extendedEndSample});
  final String text;
  final int startSample, endSample;
  /// A longer recorded clip for the same hearing. [endSample] identifies its previously published end.
  final int? extendedEndSample;
  final Lang lang;
  final String? label;
  final Object? hearingKey;
}

/// A finished sentence with the recognizer's language label and where it was spoken.
class FinalSentence extends RecognizerEvent {
  const FinalSentence(this.text,
      {required this.startSample, required this.endSample, this.label, this.usage, this.failure, this.socketLang});

  final String text;
  final int startSample;
  final int endSample;
  final String? label;

  /// Identifies the socket's open partial even when arbitration chooses a different transcript language.
  final Lang? socketLang;

  bool coversPartial(int start, Lang? socket, {bool includeEarlier = false}) =>
      (socketLang == null || socketLang == socket) &&
      (start == startSample || (start < endSample && (includeEarlier || start >= startSample)));

  /// Tokens the provider reported for this sentence, when it bills by token. Audio time is
  /// counted by the session.
  final Usage? usage;

  /// The recognizer could not transcribe this stretch: its audio is covered, the sentence is lost
  /// and the reason goes to the journal.
  final String? failure;
}

/// The text and PCM produced for one specific input utterance.
abstract interface class BoundTurn {
  Stream<TranslationUpdate> get text;
  Stream<Uint8List> get audio;
}

class LiveFinal extends FinalSentence {
  LiveFinal(FinalSentence f, this.consents, this.allowedBeforeHandover, {this.turn, this.resolveRehear, this.decision,
      this.inputSettled = false, this.hearingKey, this.startsTurn = false})
      : super(f.text, startSample: f.startSample, endSample: f.endSample,
            label: f.label, usage: f.usage, failure: f.failure, socketLang: f.socketLang);
  final Set<Lang> consents;
  final bool? allowedBeforeHandover;
  final BoundTurn? turn;
  final BoundTurn? Function(Lang lang)? resolveRehear;
  final LanguageDecision? decision;
  final bool inputSettled;
  final Object? hearingKey;
  /// A separate utterance was identified even though the normal card join gap has not elapsed.
  final bool startsTurn;
}

class RealtimeUsage extends RecognizerEvent {
  const RealtimeUsage(this.usage);
  final Usage usage;
}

/// Token totals arrive on the wire even when a response is filtered or never claimed for playback.
abstract interface class ReportsRealtimeUsage {}

abstract interface class RetiringConnections {
  /// Freeze handovers at Stop. Only an outstanding handover or pending hearing needs a shared deadline.
  Future<void>? drainRetiring();
  void stopDraining();
}

/// The connection closed or failed; the session opens a new one unless the provider refused the account.
class ConnectionClosed extends RecognizerEvent {
  const ConnectionClosed(this.reason, {this.refusal, this.skipReplay = false});

  final String reason;
  final Refusal? refusal;
  final bool skipReplay;
}

class RecognizerWarning extends RecognizerEvent {
  const RecognizerWarning(this.message);
  final String message;
}

/// A direction switch ended a bound response. Previously synthesized audio can still play.
class InputDirectionChanged implements Exception {
  const InputDirectionChanged();
  @override
  String toString() => 'Input direction changed';
}

/// The provider refused the account or its key (each adapter knows which of its vendor's codes say so): no retry
/// and no new connection can pass it. Its text is the vendor's code and message.
class Refusal implements Exception {
  const Refusal(this.text);

  final String text;

  Refusal redacted() {
    final safe = redactSecrets(text);
    return safe == text ? this : Refusal(safe);
  }

  @override
  String toString() => text;
}

/// One earlier card given to the translator as context.
class ContextTurn {
  const ContextTurn(this.lang, this.heard, this.translated);

  final Lang lang;
  final String heard;
  final String translated;
}

class TranslationRequest {
  const TranslationRequest({
    required this.text,
    required this.from,
    required this.context,
    required this.glossary,
    this.sourceLangName,
    this.startSample,
    this.reheard = false,
  });

  final String text;
  final Lang from;
  final String? sourceLangName;

  /// The last turns before this sentence, oldest first (at most 6).
  final List<ContextTurn> context;

  /// English term to Chinese term, as in `glossary.json`.
  final Map<String, String> glossary;

  /// The original mic position distinguishes repeated phrases and identifies a corrected hearing of the same audio.
  final int? startSample;
  final bool reheard;

  Lang get to => from.other;
}

/// One step of a streamed translation: the whole text so far. A step may carry what the request used (usually the
/// last), or say that the answer is [whole] (the provider's stop) before the stream ends.
class TranslationUpdate {
  const TranslationUpdate(this.text, {this.usage, this.whole = false});

  final String text;
  final Usage? usage;
  final bool whole;
}

abstract class Translator {
  /// The translation of one sentence as it streams: each update holds the whole text so far, and
  /// the stream ends after the last one. Figures are to be written as digits.
  Stream<TranslationUpdate> translate(TranslationRequest request);
}

/// The adapter already tries one fallback model. A second pipeline attempt would repeat both requests.
abstract interface class ModelFallbackStage {}

typedef TraceEvent = void Function(String event, Map<String, Object?> fields);
abstract interface class ReportingStage {
  set onTrace(TraceEvent trace);
}

/// Sample rate of voice audio (mono PCM16).
const int voiceSampleRate = 24000;

abstract class Voice {
  /// Streams the spoken [text] in [lang] as mono PCM16 at [voiceSampleRate], in chunks of whole
  /// samples (an even number of bytes). A clause the service leaves silent for 10 s ends with an
  /// error (each adapter's stall rule): the pipeline bounds only a sentence's first audio. An empty
  /// chunk is not audio: the voice is busy ahead of the clause; in a try's first 4 s the wait for audio starts
  /// again. [lineOpening] holds the wait until those 4 s are over: the clause waits on a line that is opening.
  /// [clauseSent]: the clause was just sent; its try has 2 s from now for audio, whenever the send comes.
  Stream<Uint8List> speak(String text, Lang lang);
}

class SilentVoice implements Voice {
  const SilentVoice();
  @override
  Stream<Uint8List> speak(String text, Lang lang) => const Stream.empty();
}

extension VoiceMode on Voice {
  bool get isSilent => this is SilentVoice;
}

/// A realtime response already contains this input sentence's audio. Subscribe once for the entire turn.
abstract interface class BoundTurnVoice implements Voice {
  Stream<Uint8List> speakTurn(String heard, Lang sourceLang);
}

/// The empty chunk a voice gives a clause that waits on a line that is opening and taking its settings: the clause
/// that opens it, those queued behind it and those that join the queue while it opens.
final Uint8List lineOpening = Uint8List(0);

/// The empty chunk a voice gives a clause when it sends it, while the clause's stream is open.
final Uint8List clauseSent = Uint8List(0);

/// The append-only record of one call. The session writes an event before the screen shows it as
/// final; History and the Markdown export are derived from it (`lib/store`).
abstract class Journal {
  String get callId;
  void append(Map<String, Object?> event);

  /// Saves mono PCM16 as `<callId>_audio/<name>.wav`; returns the path to put in the journal.
  String? saveWav(String name, Uint8List pcm16, int sampleRate);

  /// Starts the call's recording: all its microphone audio in one WAV next to the journal, so a
  /// sample index is a place in it. Returns its path for the journal, or null when it cannot be
  /// written.
  String? startRecording(int sampleRate);

  /// The next microphone audio, in capture order, for the recording.
  void recordAudio(Uint8List pcm16);

  /// The call has ended: close the recording, write the export and the History entry.
  void finish();
}

/// Deadlines and caps of the stages. One retry per stage; there is no watchdog.
class Deadlines {
  const Deadlines({
    this.translate = const Duration(milliseconds: 2500),
    this.firstAudio = const Duration(milliseconds: 2000),
    this.rehear = const Duration(milliseconds: 3000),
    this.commitAfter = const Duration(seconds: 15),
    this.stopGrace = const Duration(milliseconds: 1500),
    this.reconnectPauses = const [
      Duration.zero,
      Duration(milliseconds: 500),
      Duration(seconds: 1),
      Duration(seconds: 2),
      Duration(seconds: 5),
    ],
  });

  final Duration translate;

  /// From the voice request to its first audio.
  final Duration firstAudio;
  final Duration rehear;

  /// A sentence still open after this long is committed by hand.
  final Duration commitAfter;

  /// How long Stop waits for the last sentence and for translations in flight.
  final Duration stopGrace;

  /// The last pause repeats until a prolonged outage slows the normal 5 s retries.
  final List<Duration> reconnectPauses;
}

final RegExp _queryKey = RegExp(r'([?&]key=)[^&\s\x27"#]+', caseSensitive: false);
final RegExp _bearer = RegExp(r'(Authorization[\x27"]?\s*[:=]\s*[\x27"]?Bearer\s+)[^\s\x27",}]+', caseSensitive: false);
final RegExp _skKey = RegExp(r'\bsk-(?:or-v1-)?[0-9A-Za-z_-]{8,}\b');

/// Active profiles and provider stages register their error redactions and remove their entries on close.
final List<String> secretTexts = [];

/// Removes keys from error text before it is written anywhere (ported from Live Translator 1).
String redactSecrets(String raw, {Iterable<String> keys = const []}) {
  var out = raw;
  Iterable<(String, bool)> variants(Iterable<String> secrets, bool exactCase) sync* {
    for (final secret in secrets) {
      final key = secret.trim();
      if (key.isEmpty) continue;
      yield (key, exactCase);
      final encoded = Uri.encodeQueryComponent(key);
      if (encoded != key) yield (encoded, exactCase);
    }
  }
  final patterns = [...variants(keys, true), ...variants(secretTexts, false)]
      ..sort((a, b) => b.$1.length.compareTo(a.$1.length));
  for (final (key, exactCase) in patterns) {
    out = out.replaceAll(RegExp(RegExp.escape(key), caseSensitive: exactCase), '[REDACTED]');
  }
  out = out.replaceAllMapped(_queryKey, (m) => '${m.group(1)}[REDACTED]');
  out = out.replaceAllMapped(_bearer, (m) => '${m.group(1)}[REDACTED]');
  return out.replaceAll(_skKey, '[REDACTED]');
}

class StageResult<T> {
  const StageResult(this.value, this.attempts, this.outcome, {this.error});

  final T? value;
  final int attempts;

  /// `ok`, `timeout`, `error` or `cancelled`.
  final String outcome;
  final Object? error;
}

/// Runs one stage with a deadline. On a miss or an error it runs once more from the same input;
/// the first answer of either try within the deadlines wins. A [Refusal] ends it at once, as its error.
class RetryingStage<T> {
  RetryingStage(this._op, this.deadline, {this.maxAttempts = 2}) {
    _attempt();
  }

  final Future<T> Function() _op;
  final Duration deadline;
  final int maxAttempts;
  final Completer<StageResult<T>> _done = Completer<StageResult<T>>();
  Timer? _timer;
  int _started = 0;
  int _failed = 0;

  Future<StageResult<T>> get result => _done.future;

  void cancel() => _finish(StageResult<T>(null, _started, 'cancelled'));

  void _finish(StageResult<T> r) {
    _timer?.cancel();
    if (!_done.isCompleted) _done.complete(r);
  }

  void _attempt() {
    _started++;
    _timer?.cancel();
    _timer = Timer(deadline, () {
      if (_done.isCompleted) return;
      if (_started < maxAttempts) {
        _attempt();
      } else {
        _finish(StageResult<T>(null, _started, 'timeout'));
      }
    });
    unawaited(Future.sync(_op).then((value) {
      if (!_done.isCompleted) _finish(StageResult<T>(value, _started, 'ok'));
    }, onError: (Object e) {
      _failed++;
      if (_done.isCompleted) return;
      if (_started < maxAttempts && e is! Refusal) {
        _attempt();
      } else if (_failed >= _started || e is Refusal) {
        _finish(StageResult<T>(null, _started, 'error', error: e));
      }
    }));
  }
}

/// The voice stage: a streamed answer with a deadline for its first audio. With no audio by then,
/// or an error before any audio (not a [Refusal]), it asks once more. Audio that has started is never asked for
/// again: a stream that breaks after its first chunk ends there as `broken`.
class VoiceStage {
  VoiceStage(this._open, this.deadline, this._clock, {required this.onChunk, required this.waitLimit,
      this.onAttempt, this.maxAttempts = 2}) {
    _attempt();
  }

  final Stream<Uint8List> Function() _open;
  final Duration deadline;
  final Clock _clock;
  final void Function(Uint8List chunk) onChunk;

  /// How far into a try an empty chunk still moves the wait for the first audio, by its kind (fix round 2 of P1b-5):
  /// [clauseSent] gives the try [deadline] from the send at any age of the try; the busy signal (any other empty
  /// chunk) gives it [deadline] again only within this limit; [lineOpening] holds the wait to this limit. After it,
  /// only a send moves the wait; otherwise it runs out.
  final Duration waitLimit;
  final int maxAttempts;

  /// Each try: `ok` at its first audio, or `timeout` / `error`, with its milliseconds.
  final void Function(int attempt, String outcome, int ms, Object? error)? onAttempt;
  final Completer<String> _done = Completer<String>();
  StreamSubscription<Uint8List>? _sub;
  Timer? _timer;
  int _attempts = 0;
  bool _got = false;

  /// `ok`, `broken`, `timeout` or `error` (no audio from either try), or `cancelled`.
  Future<String> get result => _done.future;

  void cancel() => _end('cancelled');

  void _end(String outcome) {
    _timer?.cancel();
    _sub?.cancel().ignore();
    _sub = null;
    if (!_done.isCompleted) _done.complete(outcome);
  }

  void _attempt() {
    final attempt = ++_attempts;
    final t0 = _clock.nowMs;
    void failed(String outcome, Object? error) {
      if (_done.isCompleted || attempt != _attempts) return;
      _timer?.cancel();
      _sub?.cancel().ignore();
      _sub = null;
      onAttempt?.call(attempt, outcome, _clock.nowMs - t0, error);
      if (attempt < maxAttempts && error is! Refusal) {
        _attempt();
      } else {
        _end(outcome);
      }
    }

    Timer arm(Duration wait) => Timer(wait, () => failed('timeout', null));
    _timer = arm(deadline);
    try {
      _sub = _open().listen((chunk) {
        if (chunk.isEmpty) { // not audio: the clause waits for its line, or was just sent ([Voice.speak])
          final waited = Duration(milliseconds: _clock.nowMs - t0);
          if (!_got && (waited < waitLimit || identical(chunk, clauseSent))) {
            _timer?.cancel();
            _timer = arm(identical(chunk, lineOpening) ? waitLimit - waited : deadline);
          }
          return;
        }
        if (!_got) {
          _got = true;
          _timer?.cancel();
          onAttempt?.call(attempt, 'ok', _clock.nowMs - t0, null);
        }
        onChunk(chunk);
      }, onError: (Object e) => _got ? _end('broken') : failed('error', e),
          onDone: () => _got ? _end('ok') : failed('error', 'no audio'), cancelOnError: true);
    } catch (e) {
      failed('error', e);
    }
  }
}

/// A timeout or an ignored error yields null. Device checks can report both to the user.
Future<T?> atMost<T>(Future<T> future, Duration limit,
    {bool propagateErrors = false, void Function()? onTimeout}) async {
  try {
    return await future.then<T?>((value) => value).timeout(limit, onTimeout: () {
      onTimeout?.call();
      return null;
    });
  } catch (_) {
    if (propagateErrors) rethrow;
    return null;
  }
}
