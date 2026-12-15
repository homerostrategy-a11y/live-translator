part of 'gemini_live.dart';

const _replySettleTime = Duration(milliseconds: 250);

class _SettledInput {
  _SettledInput(this.turn, this.boundary, this.end);
  final _Turn turn;
  final int boundary;
  int end;
  int? completedAtSample;
  bool hasUnfinishedSuffix = false;
  bool get outputDone => completedAtSample != null;
}

extension _InputBoundaries on GeminiLiveSocket {
  static final _sentenceEnd = RegExp(r'''[.!?。！？…]["'”’」』）)]*\s*$''');
  static final _abbrev = RegExp(r'\b(?:Dr|Mr|Mrs|Ms)\.\s*$');
  static bool _endsSentence(String text) => _sentenceEnd.hasMatch(text) && !_abbrev.hasMatch(text);
  static final _continuation = RegExp(r'^(?:\s+[a-z]|\s*[,，;；])');
  static final _punctuation = RegExp(r'^\s*[,，;；.!?。！？…]');
  static final _trailingWord = RegExp(r'^\s+\S');
  static final _spokenWord = RegExp(r"^\s+(?:[a-z0-9]|[A-Z][A-Za-z0-9'-]*(?:\s+[A-Z][A-Za-z0-9'-]*){0,2}[.!…]$)");
  static final _clause = RegExp(r'^[a-z]+(?:\s+[a-z]+)+[.!?…]$');

  void _clearSettled() {
    _suffixIdle?.cancel();
    _suffixIdle = null;
    _settledInput = null;
  }

  void _transcribe(Map<String, Object?> input) {
    final fragment = asText(input['text']).replaceAll(GeminiLiveSocket._tag, '');
    final finished = input['finished'] == true;
    final label = input['languageCode'];
    if (_reviseSettled(fragment, label is String ? label : null, finished: finished)) return;
    if (_lateInput == null && _startsNewInput(fragment, finished: finished)) {
      _finishInput(settled: true, split: true);
    }
    if (_targetHearing != null) _finishTurn();
    final turn = _lateInput ?? _inTurn;
    if (label is String) turn.label = label;
    if (fragment.isNotEmpty) {
      _clearSettled();
      _unanswered = null;
      turn.heard = _Turn.append(turn.heard, fragment, finished);
      if (_lateInput == null) { _setLateVoiceWindow(null); _locate(turn, finished: finished); }
      if ((turn.language ?? Lang.zh) == sourceLang) {
        _events.add(PartialText(turn.heard.trim(), startSample: turn.start!, label: turn.label));
      }
    }
    if (_lateInput != null) {
      if (finished) { _finishLate(); } else { _waitForInput(hasWords: turn.heard.trim().isNotEmpty); }
    } else if (turn.heard.trim().isNotEmpty) {
      if (finished) {
        _finishInput();
      } else if (fragment.isNotEmpty && (!turn.hasOutput || _inputIdle == null)) {
        _armInputTimer(turn.hasOutput ? _replySettleTime : GeminiLiveSocket._idleTime);
      }
    }
  }

  void _armInputTimer(Duration delay) {
    _inputIdle?.cancel();
    _inputIdle = Timer(delay, () => _finishInput(settled: true));
  }

  // Only the first text or whole voiced sample of this hearing shortens its input deadline.
  void _replyStarting(_Turn turn) {
    turn.deadline?.cancel();
    if (!identical(turn, _inTurn) || turn.hasOutput) return;
    if (_settledInput?.outputDone == true) {
      _clearSettled();
      turn.startsTurn = true;
    }
    turn.outputAtSample = _frameEnd;
    if (turn.heard.trim().isNotEmpty) _armInputTimer(_replySettleTime);
  }

  void _replyEnded(_Turn turn, {required bool idle}) {
    final settled = _settledInput;
    if (idle) {
      _clearSettled();
    } else if (settled != null && identical(settled.turn, turn)) {
      // Measure new speech from turnComplete even when the reply started much earlier.
      settled.completedAtSample = _frameEnd;
      _renewSuffixTimer();
    }
  }

  void _renewSuffixTimer() {
    _suffixIdle?.cancel();
    _suffixIdle = Timer(GeminiLiveSocket._lateInputGrace, _clearSettled);
  }

  bool _continues(_SettledInput settled, Lang? lang, String fragment, {required bool fresh, required bool finished}) {
    final turn = settled.turn;
    if (_endsSentence(turn.heard)) return lang != Lang.zh && _continuation.hasMatch(fragment);
    // Speech recorded before the reply can include a mid-sentence pause in either language.
    if (!fresh && !settled.outputDone) return true;
    final freshAfterDone = settled.outputDone && _speechAfter(settled.completedAtSample!);
    if (lang != Lang.zh) {
      if (_punctuation.hasMatch(fragment)) return true;
      if (!(freshAfterDone ? _spokenWord : _trailingWord).hasMatch(fragment)) return false;
      // A bare capitalized word can continue speech recorded during the reply, within the pause limit.
      if (freshAfterDone || _spokenWord.hasMatch(fragment)) return true;
    } else if (settled.outputDone && (fragment.trim() == turn.heard.trim() || (!finished && freshAfterDone))) {
      return false;
    }
    return !fresh || _microphone._canResumePastOutput(turn, sourceLang, _frameEnd);
  }

  bool _reviseSettled(String fragment, String? label, {required bool finished}) {
    final settled = _settledInput;
    if (settled == null || _lateInput != null || _inTurn.hasOutput) return false;
    final turn = settled.turn, prior = turn.heard, lang = turn.language;
    // Both an early reply and a capture ending can publish before the last input fragment arrives.
    final acceptsSuffix = (turn.outputAtSample != null || _drained != null) &&
        (_outTurns.contains(turn) || settled.outputDone);
    final confirms = finished && (fragment.trim().isEmpty || _Turn.cumulative(prior, fragment));
    final fresh = _speechAfter(settled.boundary);
    if (!acceptsSuffix && (!confirms || fresh)) return false;
    if (!confirms && !_continues(settled, lang, fragment, fresh: fresh, finished: finished)) {
      _inTurn.startsTurn = _speechAfter(turn.end!);
      return false;
    }
    final suffix = decideLanguage(fragment, label: label, fallback: lang);
    if (suffix.verdict != Verdict.empty && (suffix.lang != lang || (lang == null && !confirms))) return false;
    turn.heard = _Turn.append(prior, fragment, finished);
    final addedWords = _Turn.fold(turn.heard).length > _Turn.fold(prior).length;
    if (acceptsSuffix && (addedWords || (finished && settled.hasUnfinishedSuffix))) {
      _microphone._extend(turn, sourceLang, _frameEnd, finished: finished, allowPastOutput: true);
    }
    _microphone._finish(turn, sourceLang);
    final end = math.max(settled.end, math.min(_frameEnd, turn.end!)), text = turn.heard.trim();
    if (lang == sourceLang && (text != prior.trim() || end != settled.end)) {
      _events.add(TranscriptRevision(text, startSample: turn.start!, endSample: settled.end,
          extendedEndSample: end > settled.end ? end : null, lang: sourceLang, label: turn.label,
          hearingKey: turn.hearingKey));
    }
    _inTurn.startsTurn = _speechAfter(end);
    if (finished) {
      _clearSettled();
      if (acceptsSuffix && _sentenceEnd.hasMatch(text)) _inTurn.previousRevisionEnd = end;
    } else {
      settled.end = end;
      if (addedWords) settled.hasUnfinishedSuffix = true;
      if (settled.outputDone) _renewSuffixTimer();
    }
    return true;
  }

  bool _speechAfter(int boundary) => math.min(_frameEnd, _microphone._lastVoicedEnd) > boundary;

  bool _standalone(_Turn turn, String fragment, bool finished) {
    if (!turn.hasOutput || !_endsSentence(turn.heard)) return false;
    final first = fragment.trimLeft().runes.firstOrNull;
    if (first == null) return false;
    return isHan(first) || (first >= 0x41 && first <= 0x5a) || (finished && _clause.hasMatch(fragment));
  }

  bool _startsNewInput(String fragment, {required bool finished}) {
    final turn = _inTurn, prior = turn.language;
    if (prior == null || fragment.isEmpty) return false;
    final next = decideLanguage(fragment);
    if (next.reason != 'script') return false;
    if (next.lang == prior) {
      final boundary = turn.outputAtSample;
      if (boundary == null || !_speechAfter(boundary)) return false;
      if (finished && _Turn.cumulative(turn.heard, fragment)) return false;
      return _standalone(turn, fragment, finished);
    }
    return _sentenceEnd.hasMatch(turn.heard) || turn.speech?.quietAt != null || _microphone._afterPause(turn);
  }

  void _finishInput({bool settled = false, bool split = false}) {
    final turn = _inTurn;
    if (turn.heard.trim().isEmpty) return;
    _inputIdle?.cancel();
    _inputIdle = null;
    final first = _outTurns.isEmpty;
    final boundary = turn.outputAtSample;
    final fresh = boundary != null && _speechAfter(boundary);
    if (split || (settled && fresh && _sentenceEnd.hasMatch(turn.heard))) {
      _microphone._splitAtPause(turn, fallback: fresh ? boundary : null);
    }
    _publish(turn, settled: settled);
    _inTurn = _Turn(bridge.open())..startsTurn = fresh && turn.end! <= boundary;
    if (turn.language != sourceLang.other || turn.hasOutput) {
      _outTurns.add(turn);
      if (!turn.hasOutput) _watchReply(turn);
      if (_outTurns.length > 16) return lost(ProviderError('Too many Gemini replies awaiting output.'));
    } else if (first && _microphone._peerHeardSource(turn, sourceLang)) {
      _targetHearing = turn..outputAtSample = _frameEnd;
    } else {
      turn.deadline?.cancel();
      turn.channel.close();
    }
    if (first && identical(_output, turn) && (!turn.hasOutput || _idle?.isActive != true)) _activity();
  }
}

class _VoicedStretch {
  _VoicedStretch(this.start, this.voicedStart, this.end);
  final int start, voicedStart;
  int end;
  int? quietAt;
  // Each direction owns its stretches independently. A null entry records a skipped stretch.
  final claimedBy = <Lang, Object?>{};
  final finishedBy = <Lang, ({String words, Lang? language})>{};
  final replyWords = <Lang, String>{};
}

/// Google supplies no input offsets. Both sockets hear the same mic and claim from one capture-ordered list.
class GeminiMicTimeline {
  GeminiMicTimeline(int firstSample) : _frameStart = firstSample, _frameEnd = firstSample, _preRollFloor = firstSample;
  final _closed = <_VoicedStretch>[];
  _VoicedStretch? _open;
  int _lastVoicedEnd = 0;
  int _pauseEnd = 0, _resumedAt = 0;
  int _frameStart, _frameEnd, _preRollFloor;
  static const _preRoll = 2560, _quietGap = 6400; // 160 ms and 400 ms at 16 kHz.
  static const _maxPause = 12800, _secondPause = 9600; // 800 ms and 600 ms, measured between voiced samples.

  bool _hasUnfinishedSpeech(Lang source, int from, int end) => from < end &&
      [..._closed, ?_open].any((s) => s.end > from && s.start < end && !s.finishedBy.containsKey(source));

  void _observe(MicFrame frame) {
    if (frame.endSample <= _frameEnd) return; // The paired socket forwards this same frame too.
    if (frame.firstSample > _frameEnd) {
      _closeOpen();
      _preRollFloor = frame.firstSample; // Reconnect replay can skip already confirmed samples.
    }
    _frameStart = math.max(_frameEnd, frame.firstSample);
    _frameEnd = frame.endSample;
    if (hasVoicedAudio(frame, skipSamples: _frameStart - frame.firstSample)) {
      if (_lastVoicedEnd > 0 && _frameStart - _lastVoicedEnd >= _preRoll) {
        _pauseEnd = _lastVoicedEnd;
        _resumedAt = _frameStart;
      }
      _open ??= _VoicedStretch(math.max(_preRollFloor, _frameStart - _preRoll), _frameStart, _frameEnd);
      _open!.end = _frameEnd;
      _lastVoicedEnd = _frameEnd;
      _preRollFloor = _frameEnd;
    } else if (_open case final span? when _frameEnd - span.end >= _quietGap) {
      span.quietAt = _frameEnd;
      _closeOpen();
    }
  }

  void _closeOpen() {
    final span = _open;
    if (span == null) return;
    _closed.add(span);
    if (_closed.length > 16) _closed.removeAt(0);
    _open = null;
  }

  bool _afterPause(_Turn turn) => turn.lastFrameEnd != null && _pauseEnd > 0 && _resumedAt >= turn.lastFrameEnd!;

  void _splitAtPause(_Turn turn, {int? fallback}) {
    final span = turn.speech;
    if (span == null || !identical(span, _open)) return;
    final paused = _afterPause(turn);
    final stop = paused ? _pauseEnd : fallback;
    if (stop == null || stop <= span.start || stop >= span.end) return;
    final resume = paused ? _resumedAt : stop;
    final end = span.end;
    span.end = stop;
    _closeOpen();
    _open = _VoicedStretch(math.max(stop, resume - _preRoll), resume, end);
  }

  void _separate(int boundary) {
    if (_frameEnd != boundary) return;
    if (_open?.claimedBy.isEmpty == true) _closeOpen();
    _preRollFloor = boundary;
  }

  Iterable<_VoicedStretch> _available(int from, int end, Lang source) => [..._closed, ?_open]
      .where((s) => !s.claimedBy.containsKey(source) && s.end > from && s.voicedStart < end);

  _VoicedStretch? _claim(int from, int end, Lang source, _Turn turn) {
    final available = _available(from, end, source);
    final prefix = _Turn.fold(turn.heard), language = turn.language;
    // A socket may skip an utterance entirely. When newer speech exists, use the peer's hearing to distinguish
    // a delayed report of the same words from the first report of a later utterance.
    final span = available.where((s) {
      final peer = s.finishedBy[source.other];
      return peer == null || peer.language == null || language == null || peer.language == language ||
          peer.words.startsWith(prefix) || prefix.startsWith(peer.words);
    }).firstOrNull ?? available.where((s) => s.end == _lastVoicedEnd && prefix.isNotEmpty &&
        s.replyWords[source.other] == prefix).firstOrNull;
    if (span == null) return null;
    for (final s in available) {
      s.claimedBy[source] = identical(s, span) ? turn.hearingKey : null;
      if (identical(s, span)) break;
    }
    return span;
  }

  // Publishing can close a stretch in the middle of a word. Only a gap in voiced samples counts as a pause.
  bool _contiguous(_VoicedStretch? tail, _VoicedStretch span) =>
      tail != null && span.voicedStart - tail.end < _quietGap;

  // Check the entire unclaimed tail before taking a pause. Two separate resumptions are ambiguous.
  bool _canResumePastOutput(_Turn turn, Lang source, int end) {
    final boundary = turn.outputAtSample;
    var tail = turn.speech;
    var crossed = turn.crossedPause;
    for (final span in _available(tail?.end ?? turn.start!, end, source)) {
      if (!_contiguous(tail, span)) {
        final maxGap = boundary != null && span.voicedStart >= boundary ? _secondPause : _maxPause;
        if (tail == null || crossed || span.voicedStart - tail.end > maxGap) return false;
        crossed = true;
      }
      tail = span;
    }
    return true;
  }

  void _extend(_Turn turn, Lang source, int end, {required bool finished, bool allowPastOutput = false}) {
    final from = turn.speech?.end ?? turn.start!, previous = turn.lastFrameEnd!;
    final boundary = turn.outputAtSample;
    for (final span in _available(from, end, source)) {
      final tail = turn.speech;
      if (!_contiguous(tail, span)) {
        if (!finished && span.voicedStart < previous && previous < span.end) break;
        if (boundary != null && span.voicedStart >= boundary) {
          if (!allowPastOutput || (!finished && identical(span, _open))) break;
          if (!_canResumePastOutput(turn, source, end)) break;
        } else if (tail != null) {
          final gap = span.voicedStart - tail.end;
          if (gap > _maxPause || (turn.crossedPause && gap >= _secondPause)) break;
        }
        if (tail != null) turn.crossedPause = true;
      }
      span.claimedBy[source] = turn.hearingKey;
      turn.speech = span;
    }
  }

  // A crossed hearing can still supply the other socket's reply at the same capture boundary.
  bool _peerHeardSource(_Turn turn, Lang source) => turn.end == _lastVoicedEnd &&
      [turn.speech, ..._closed].nonNulls.any((s) =>
          s.end == turn.end && s.finishedBy[source.other]?.language == source);

  Iterable<_VoicedStretch> _owned(_Turn turn, Lang source) => <_VoicedStretch>{..._closed, ?_open, ?turn.speech}
      .where((s) => identical(s.claimedBy[source], turn.hearingKey));

  void _finish(_Turn turn, Lang source) {
    if (turn.speech == null) return;
    final hearing = (words: _Turn.fold(turn.heard), language: turn.language);
    for (final span in _owned(turn, source)) {
      span.finishedBy[source] = hearing;
      if (identical(span, _open)) _closeOpen();
      if (span.finishedBy.length == Lang.values.length) _closed.remove(span);
    }
  }

  void _recordReply(_Turn turn, Lang source) {
    final words = _Turn.fold(turn.translated);
    for (final span in _owned(turn, source)) { span.replyWords[source] = words; }
  }
}
