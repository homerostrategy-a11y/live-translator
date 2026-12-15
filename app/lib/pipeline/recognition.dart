import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'audio_ring.dart';
import 'clock.dart';
import 'language.dart';
import 'stages.dart';
import 'translation.dart' show TimedRecognizer;

/// A paired connection can confirm a later reply while its earlier speaker is still being transcribed.
/// Keep recent accepted sample spans so either order works and replay can skip the audio already accepted.
class _ConfirmedSpans {
  final _spans = <({int start, int end, Lang? lang, Object? key})>[];
  int floor = 0;

  bool accept(FinalSentence f, int replayFrom) {
    final decision = (f is LiveFinal ? f.decision : null) ?? decideLanguage(f.text, label: f.label);
    bool contains(Lang? lang) => _spans.any((s) => s.start == f.startSample && s.end == f.endSample && s.lang == lang);
    if (contains(decision.lang)) return false;
    if (f.endSample <= math.max(floor, replayFrom) &&
        (decision.lang == null || !contains(decision.lang!.other))) {
      return false;
    }
    _spans.add((start: f.startSample, end: f.endSample, lang: decision.lang,
        key: f is LiveFinal ? f.hearingKey : null));
    _spans.sort((a, b) => a.start.compareTo(b.start));
    if (_spans.length > 64) floor = math.max(floor, _spans.removeAt(0).end);
    return true;
  }

  bool extend(TranscriptRevision revision, int end) {
    final i = _spans.indexWhere((s) => s.start == revision.startSample && s.end == revision.endSample &&
        s.lang == revision.lang && identical(s.key, revision.hearingKey));
    if (i < 0) return false;
    final s = _spans[i];
    _spans[i] = (start: s.start, end: end, lang: s.lang, key: s.key);
    return true;
  }

  Iterable<(int, int)> gaps(int start, int end) sync* {
    var at = math.max(start, floor);
    for (final s in _spans) {
      if (at >= end || s.start >= end) break;
      if (s.end <= at) continue;
      if (s.start > at) yield (at, s.start);
      at = math.max(at, s.end);
    }
    if (at < end) yield (at, end);
  }

  Iterable<MicFrame> unconfirmed(MicFrame frame) sync* {
    final first = frame.firstSample;
    for (final (a, b) in gaps(first, frame.endSample)) {
      if (a == first && b == frame.endSample) {
        yield frame;
      } else {
        yield MicFrame(Uint8List.sublistView(frame.pcm16, (a - first) * 2, (b - first) * 2), a);
      }
    }
  }
}

/// The one recognizer stream of a call. A connection is replaced only when it closes or fails to
/// open. Live services replay a bounded tail measured at the successful open, skipping confirmed
/// audio. A sentence still open after [Deadlines.commitAfter] is committed by hand.
class RecognizerLink {
  RecognizerLink(
    this._recognizer,
    this._ring,
    this._samples,
    this._deadlines, {
    this.onUsage,
    this.onConnectError,
    this.onIgnored,
    this.onRevision,
    required this.onPartial,
    required this.onFinal,
    required this.onClosed,
    required this.onOpen,
    required this.onRefused,
    required this.trace,
  });

  final Recognizer _recognizer;
  final AudioRing _ring;
  final SampleClock _samples;
  final Deadlines _deadlines;
  final void Function(Usage usage)? onUsage;
  final void Function(PartialText partial) onPartial;
  final void Function(RecognizerIgnored event)? onIgnored;
  final void Function(TranscriptRevision revision)? onRevision;

  /// A final for audio not covered before; its end sample is now confirmed.
  final void Function(FinalSentence sentence) onFinal;

  /// [onClosed]: the connection closed, its live partial is gone and a new one is on its way. [onOpen]: it is open.
  final void Function(String reason) onClosed;
  final void Function() onOpen;
  final void Function()? onConnectError;

  /// The account or its key was refused ([Refusal]): final, so no new connection is tried.
  final void Function(Refusal refusal) onRefused;
  final void Function(String event, Map<String, Object?> fields) trace;

  bool _running = false;
  bool _connecting = false;
  bool _everOpened = false;
  bool _hadConnectError = false;
  String? lastConnectError;
  bool get tlsError => RegExp(r'HandshakeException|TlsException|certificate', caseSensitive: false)
      .hasMatch(lastConnectError ?? '');
  int _sameFailures = 0, _suppressed = 0;
  Timer? _summary;
  int _confirmed = 0;
  static const _minVoicedSamples = micSampleRate * 160 ~/ 1000;
  int _voicedRun = 0, _lastVoicedSample = 0;
  _ConfirmedSpans? _spans;
  int _gen = 0; // connection generation: events of an older connection are ignored
  int _tries = 0, _earlyCloses = 0;

  /// Session sample at which the current connection opened.
  int _openedAt = 0;

  /// Where the next connection's audio starts: 0 for the first, then set when one closes.
  int _replayFrom = 0;
  int _replayFloor = 0;
  int lastMissedGapMs = 0;
  bool _wasPending = false;

  /// A new voice permission applies only to speech captured from this sample, including after later network retries.
  void discardBufferedAudio() {
    _replayFloor = _samples.samples; // A retiring turn can still report its final before this boundary.
    _voicedRun = _lastVoicedSample = 0;
    _wasPending = false;
    _open.removeWhere((p) => p.start < _replayFloor);
    _settleOpen();
    _tries = _earlyCloses = 0;
    // A deliberate change does not wait for an earlier connection's network backoff.
    if (_running && _retry?.isActive == true) {
      _retry!.cancel();
      _retry = Timer(Duration.zero, _connect);
    }
  }

  /// Where the sentences in progress began: live text was heard and no final covers them yet,
  /// oldest first. More than one when a connection hears a replay faster than it finishes it.
  final _open = <({int start, Lang? lang})>[];
  int? _committedFor;
  RecognizerConnection? _conn;
  StreamSubscription<RecognizerEvent>? _sub;
  Timer? _retry;
  Completer<void>? _finalWaiter;

  /// A partial stays pending until resolved. Before words, Stop waits only for sustained, recent speech.
  bool get _needsFinal => _open.isNotEmpty || (_lastVoicedSample - _confirmed >= _minVoicedSamples &&
      _samples.samples - _lastVoicedSample <= _samples.msToSamples(1500));

  void _confirm(int end) {
    if (end <= _confirmed) return;
    _confirmed = end;
    _voicedRun = 0;
  }

  void _settleOpen() {
    if (!_open.any((p) => p.start == _committedFor)) _committedFor = null;
    if (!_needsFinal) {
      _finalWaiter?.complete();
      _finalWaiter = null;
    }
  }

  /// Connections that closed during the call.
  int reconnects = 0;

  /// Samples sent to the recognizer, replays included; the silence a commit adds is not among them.
  int sentSamples = 0;

  /// Furthest end sample of an accepted final.
  int get confirmed => _confirmed;
  bool get connected => _conn != null;
  bool get everOpened => _everOpened;
  bool get hadConnectError => _hadConnectError;
  bool settledDuringStop = false;

  void start() {
    _running = true;
    _connect();
  }

  /// Audio as it is captured (the session has put it in the ring).
  void send(MicFrame frame) {
    final skip = math.max(0, _confirmed - frame.firstSample);
    if (hasVoicedAudio(frame, skipSamples: skip, threshold: 0.025)) {
      _voicedRun += frame.sampleCount - skip;
      if (_voicedRun >= _minVoicedSamples) _lastVoicedSample = frame.endSample;
    } else {
      _voicedRun = 0; // Keep the last qualified tail, but a click after silence cannot extend it.
    }
    final conn = _conn;
    if (conn == null) return;
    if (_spans != null) _open.removeWhere((p) => p.start < _ring.start);
    conn.send(frame);
    sentSamples += frame.sampleCount;
    final p = _open.lastOrNull?.start;
    final cap = _samples.msToSamples(_deadlines.commitAfter.inMilliseconds);
    if (p != null && _committedFor != p && _samples.samples - p >= cap) {
      _committedFor = p;
      conn.commit();
      trace('commit', {'reason': 'cap', 'start_sample': p});
    }
  }

  /// Commits pending speech and gives recognition up to [Deadlines.stopGrace]. A clip recognizer also
  /// delivers finals already waiting in speech order before the listener detaches.
  Future<void> stop({Future<void>? draining, bool keepForTranslation = false}) async {
    _running = false;
    _retry?.cancel();
    _flushFailures();
    final conn = _conn;
    if (conn is DrainingRecognizerConnection) {
      await conn.commitAndDrain().timeout(_deadlines.stopGrace, onTimeout: conn.close).catchError((Object _) {});
    } else {
      final waits = [?draining];
      if (conn != null && _needsFinal) {
        waits.add((_finalWaiter = Completer<void>()).future);
        conn.commit();
      }
      if (waits.isNotEmpty) await atMost(Future.wait(waits), _deadlines.stopGrace);
    }
    _gen++;
    if (keepForTranslation) {
      _sub?.onData((e) { if (e is TranscriptRevision) onRevision?.call(e); });
    } else {
      unawaited(_sub?.cancel());
    }
    _sub = null;
    _conn = null;
    _open.clear();
    _finalWaiter?.complete();
    _finalWaiter = null;
    if (draining == null && !keepForTranslation) conn?.close().ignore();
  }

  void _flushFailures() {
    _summary?.cancel();
    _summary = null;
    if (_suppressed == 0) return;
    trace('connection', {'state': 'failed_repeated', 'count': _suppressed, 'reason': lastConnectError});
    _suppressed = 0;
  }

  void _dialFailed(Object error) {
    final reason = redactSecrets('$error');
    if (reason != lastConnectError || error is Refusal) {
      _flushFailures();
      _sameFailures = 0;
    }
    lastConnectError = reason;
    if (++_sameFailures <= 3) {
      trace('connection', {'state': error is Refusal ? 'refused' : 'failed', 'reason': reason});
    } else {
      _suppressed++;
      _summary ??= Timer(const Duration(seconds: 60), _flushFailures);
    }
  }

  int _liveStart(int from) {
    final now = _samples.samples;
    final capMs = !_everOpened ? 1500 : (_wasPending ? _deadlines.commitAfter.inMilliseconds : 5000);
    final start = math.max(from, _replayFloor);
    final effective = math.max(math.max(start, _ring.start), now - _samples.msToSamples(capMs));
    final unconfirmed = math.max(start, _confirmed);
    if (effective > unconfirmed) {
      lastMissedGapMs = _samples.samplesToMs(effective - unconfirmed);
      trace('gap', {'from_sample': unconfirmed, 'to_sample': effective, 'missed_ms': lastMissedGapMs,
          'reason': !_everOpened ? 'handshake_cap' : 'outage_cap'});
    }
    // An immediate second loss must not resurrect trimmed audio, even if the next cap is longer.
    _replayFloor = math.max(_replayFloor, effective);
    _voicedRun = math.min(_voicedRun, now - effective);
    if (_lastVoicedSample <= effective) _lastVoicedSample = 0;
    _open.removeWhere((p) => p.start < effective);
    _settleOpen();
    return effective;
  }

  void _connect() {
    if (!_running || _connecting) return;
    _connecting = true;
    final gen = ++_gen;
    final from = _replayFrom;
    unawaited(_recognizer.connect(firstSample: math.max(from, _ring.start)).then((conn) {
      _connecting = false;
      if (gen != _gen || !_running) {
        conn.close().ignore();
        return;
      }
      _conn = conn;
      _flushFailures();
      _tries = 0;
      lastConnectError = null;
      _sameFailures = 0;
      final timed = _recognizer is TimedRecognizer;
      final start = timed ? _liveStart(from) : math.max(from, _replayFloor);
      _replayFrom = start;
      _everOpened = true;
      if (conn is InterleavedRecognizerConnection) _spans ??= _ConfirmedSpans();
      _openedAt = _samples.samples;
      _sub = conn.events.listen((e) => _onEvent(gen, e),
          onError: (Object e) => _onClosed(gen, redactSecrets('$e')), onDone: () => _onClosed(gen, 'closed'));
      // The ring may have moved on while the connection opened: each frame says where it lies.
      final spans = _spans;
      final frames = timed ? _ring.liveFramesFrom(start) : _ring.framesFrom(start);
      final replay = spans != null && from < _confirmed ? frames.expand(spans.unconfirmed).toList() : frames;
      for (final f in replay) {
        conn.send(f);
      }
      final replayed = replay.fold<int>(0, (n, f) => n + f.sampleCount);
      sentSamples += replayed;
      final first = replay.isEmpty ? _samples.samples : replay.first.firstSample;
      trace('connection', {'state': 'open', 'first_sample': first, 'replay_ms': _samples.samplesToMs(replayed)});
      onOpen();
    }, onError: (Object e) {
      _connecting = false;
      if (gen != _gen || !_running) return;
      _hadConnectError = true;
      _earlyCloses = 0;
      _dialFailed(e);
      if (e is Refusal) {
        onRefused(e);
      } else {
        _scheduleReconnect();
        onConnectError?.call();
      }
    }));
  }

  void _scheduleReconnect({bool afterClose = false}) {
    final pauses = _deadlines.reconnectPauses;
    // A server that repeatedly accepts and closes still backs off. Only failed dials can exceed 5 s.
    final index = afterClose ? _earlyCloses++ : _tries;
    var pause = pauses.isEmpty ? Duration.zero : pauses[math.min(index, pauses.length - 1)];
    if (pause >= const Duration(seconds: 5) && _tries >= 24) {
      pause = Duration(seconds: _tries >= 36 ? 15 : 10);
    }
    _tries++;
    _retry?.cancel();
    _retry = Timer(pause, _connect);
  }

  void _onEvent(int gen, RecognizerEvent e) {
    if (gen != _gen) return;
    if (e is! ConnectionClosed) _earlyCloses = 0;
    switch (e) {
      case RealtimeUsage u:
        onUsage?.call(u.usage);
      case SpeechIndicator p:
        onPartial(p);
      case PartialText p:
        final key = (start: p.startSample, lang: p.socketLang);
        if (!_open.contains(key)) _open..add(key)..sort((a, b) => a.start.compareTo(b.start));
        onPartial(p);
      case RecognizerIgnored e:
        _open.remove((start: e.startSample, lang: e.lang));
        _settleOpen();
        trace('ignored', {'reason': e.reason, 'start_sample': e.startSample, 'end_sample': e.endSample});
        onIgnored?.call(e);
      case TranscriptRevision r:
        final end = r.extendedEndSample;
        if (end != null && _spans?.extend(r, end) == true) _confirm(end);
        _settleOpen();
        onRevision?.call(r);
      case FinalSentence f:
        final spans = _spans;
        _open.removeWhere((p) => f.coversPartial(p.start, p.lang, includeEarlier: spans == null));
        if (spans == null ? f.endSample <= _confirmed : !spans.accept(f, _replayFrom)) {
          _settleOpen();
          if (f.text.trim().isNotEmpty) trace('duplicate_final', {'end_sample': f.endSample});
          return;
        }
        _confirm(f.endSample);
        _settleOpen();
        if (!_running && f is LiveFinal && f.inputSettled) settledDuringStop = true;
        onFinal(f);
      case ConnectionClosed c:
        _onClosed(gen, c.reason, c.refusal, c.skipReplay);
      case RecognizerWarning w:
        trace('connection', {'state': 'warning', 'reason': redactSecrets(w.message)});
    }
  }

  void _onClosed(int gen, String reason, [Refusal? refusal, bool skipReplay = false]) {
    if (gen != _gen) return;
    _gen++;
    final old = _conn;
    final sent = old is SentCursorConnection ? old.lastSentSample : null;
    unawaited(_sub?.cancel());
    _sub = null;
    _conn = null;
    old?.close().ignore();
    // Replay the oldest unfinished sentence or the last 5 s. An interleaved final can leave an earlier gap
    // in the confirmed audio. A connection that drops before hearing out its own replay keeps that start.
    final fiveSeconds = _samples.msToSamples(5000);
    final back = _samples.samples - fiveSeconds;
    final heardOut = _samples.samples - _openedAt >= fiveSeconds && (sent == null || sent >= _samples.samples);
    if (skipReplay) {
      _replayFloor = math.max(_replayFloor, _samples.samples);
      _open.clear();
      _voicedRun = _lastVoicedSample = 0;
      _wasPending = false;
    }
    _wasPending = _open.isNotEmpty || (_wasPending && !heardOut && _confirmed <= _replayFrom);
    final pending = _open.firstOrNull?.start, spans = _spans;
    final gap = spans != null && pending != null && pending < _confirmed &&
        pending >= math.max(spans.floor, _replayFloor);
    final idleFrom = heardOut ? back : math.min(back, _replayFrom);
    _replayFrom = gap ? pending : math.max(_confirmed, pending ?? idleFrom);
    _replayFrom = math.max(_replayFloor, _replayFrom);
    _open.removeWhere((p) => !gap || p.start != pending);
    _committedFor = null;
    _finalWaiter?.complete();
    _finalWaiter = null;
    if (!_running) return;
    if (refusal == null) reconnects++; // a refused connection is not replaced
    final unconfirmed = gap ? spans.gaps(_replayFrom, _samples.samples).fold<int>(0, (n, r) => n + r.$2 - r.$1)
        : _samples.samples - _confirmed;
    final safeReason = redactSecrets(reason);
    trace('connection', {'state': refusal == null ? 'closed' : 'refused', 'reason': safeReason,
        'unconfirmed_ms': _samples.samplesToMs(unconfirmed)});
    onClosed(safeReason);
    if (heardOut || skipReplay) _earlyCloses = 0;
    refusal != null ? onRefused(refusal) : _scheduleReconnect(afterClose: true);
  }
}
