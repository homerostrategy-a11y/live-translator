part of 'session.dart';

/// Process up to four pending clips in order. Give the last check a bounded chance to finish at Stop.
class _SpeakerJobs {
  final _pending = <Sentence>[];
  Future<void> _tail = Future.value();

  Future<void> finishOrAbandon(Session call) async {
    if (_pending.isEmpty) return;
    if (call.clock is SystemClock) {
      await atMost(_tail, const Duration(milliseconds: 150));
    } else {
      await Future<void>.microtask(() {});
    }
    if (_pending.isNotEmpty) abandon(call);
  }

  void abandon(Session call) {
    final pending = _pending.toList();
    _pending.clear();
    for (final s in pending) {
      _unknown(call, s);
    }
  }

  void _unknown(Session call, Sentence s, [SpeakerCue? cue]) {
    if (call.stopped) return;
    final hadOverlap = s.overlapFlag;
    final split = call.book.markSpeakerUnknown(s, overlap: cue?.overlap ?? false);
    final newOverlap = !hadOverlap && s.overlapFlag;
    if (newOverlap) call.journal.append({'type': 'sentence_update', 'id': s.id, 'overlap': true});
    if (split || newOverlap) call.changed();
  }

  void enqueue(Session call, Sentence s, SpeakerEmbedder embedder) {
    if (call.stopped) return;
    if (_pending.length >= 4) return _unknown(call, s);
    final pcm = call.ring.slice(s.startSample, s.endSample);
    if (pcm.isEmpty) return _unknown(call, s);
    _pending.add(s);
    _tail = _tail.then((_) async {
      SpeakerCue? cue;
      try {
        if (!_pending.contains(s) || call.stopped) return;
        cue = await embedder.extract(pcm);
        if (!_pending.remove(s) || call.stopped) return;
        final match = cue == null ? null : call.speakers.assign(cue);
        if (match == null) return _unknown(call, s, cue);
        final hadOverlap = s.overlapFlag;
        if (!call.book.assignSpeaker(s, match.speakerId, match.label, overlap: match.overlap)) return;
        call.journal.append({'type': 'sentence_update', 'id': s.id,
            'speaker_id': match.speakerId, 'speaker_label': match.label,
            if (!hadOverlap && s.overlapFlag) 'overlap': true});
        call.changed();
      } catch (_) {
        if (call.stopped) return;
        _unknown(call, s, cue);
        call.trace('speaker_detection', {'id': s.id, 'state': 'unavailable'});
      } finally {
        _pending.remove(s);
      }
    });
  }
}

extension SessionSpeakerId on Session {
  void identifySpeaker(Sentence s) {
    final embedder = speakerEmbedder;
    if (embedder != null && !stopped) _speakerJobs.enqueue(this, s, embedder);
  }

  void isolateUnknownSpeaker(Sentence s) {
    if (speakerEmbedder != null && !stopped) _speakerJobs._unknown(this, s);
  }
}

extension _SessionRecognition on Session {
  void _renameSpeaker(String id, String label) {
    if (stopped || label.trim().isEmpty) return;
    speakers.rename(id, label);
    final name = speakers.customLabels[id];
    if (name == null) return;
    book.renameSpeaker(id, name);
    journal.append({'type': 'speaker_rename', 'speaker_id': id, 'speaker_label': name});
    changed();
  }

  void _onIgnored(RecognizerIgnored event) {
    final p = book.partial;
    if (p == null || p.startSample != event.startSample || p.socketLang != event.lang) return;
    book.partial = null;
    _early?.reset(event.reason);
    changed();
  }

  void _onRevision(TranscriptRevision revision) {
    final s = book.turns.expand((t) => t.sentences).where((s) => s.startSample == revision.startSample &&
        s.endSample == revision.endSample && s.lang == revision.lang &&
        (revision.hearingKey == null || identical(s.hearingKey, revision.hearingKey))).firstOrNull;
    final end = revision.extendedEndSample;
    if (s == null || stopped || s.reheard || (s.heard == revision.text && end == null)) return;
    if (decideLanguage(revision.text, label: revision.label, fallback: s.lang).verdict != Verdict.decided) return;
    if (end != null) {
      final turn = book.turns.firstWhere((t) => t.id == s.turnId);
      if (turn.endSample < end) turn.endSample = end;
      final endMs = sampleClock.msOfSample(end, end: true) - _startMs, shift = endMs - s.speechEndMs;
      s.endSample = end;
      s.speechEndMs = endMs;
      if (s.firstTextMs case final ms?) s.firstTextMs = ms - shift;
      if (s.firstAudioMs case final ms?) s.firstAudioMs = ms - shift;
      meter.heard(end, null);
      meter.take(s.usage);
    }
    s.heard = revision.text;
    final translation = s.translation;
    if (s.supportsFigures && translation != null) s.figures = checkFigures(s.heard, translation);
    journal.append({'type': 'sentence_update', 'id': s.id, 'heard_text': s.heard, 'heard_revised': true,
        if (end != null) ...{'end_sample': end, 'speech_end_mono_ms': s.speechEndMs,
          'heard_final_ms': elapsedMs - s.speechEndMs, 'first_text_ms': ?s.firstTextMs,
          'first_audio_mixer_ms': ?s.firstAudioMs, if (s.state.isFinal) ...meter.sentenceFields(s.usage)},
        if (s.figures != null) 'figures': s.figures!.toJson()});
    changed();
  }

  void _onPartial(PartialText p) {
    if (status == SessionStatus.stopped) return;
    if (p is SpeechIndicator) {
      if (p.text.isNotEmpty || book.partial?.startSample == p.startSample) {
        final lang = _directionFilter.pinnedLang ?? book.lastLang ?? Lang.en;
        book.partial = p.text.isEmpty ? null : LivePartial(p.text, lang, p.startSample);
        changed();
      }
      return;
    }
    book.setPartial(p.text, label: p.label, startSample: p.startSample, fallback: _directionFilter.pinnedLang,
        socketLang: p.socketLang);
    if (book.partial != null) _activity();
    if (!_clearFilteredPartial()) _early?.onPartial(book.partial);
    changed();
  }

  bool _clearFilteredPartial() {
    final partial = book.partial;
    if (partial == null || _directionFilter.allows(partial.lang)) return false;
    book.partial = null;
    _early?.reset('direction_filter');
    return true;
  }

  void _onFinal(FinalSentence f) {
    if (status == SessionStatus.stopped) return;
    final text = f.text.trim(), failed = f is TranscriptionFailure;
    final partial = book.partial;
    if (partial != null && f.coversPartial(partial.startSample, partial.socketLang)) book.partial = null;
    meter.heard(f.endSample, f.usage);
    final live = f is LiveFinal ? f : null;
    final decision = live?.decision ?? decideLanguage(text, label: f.label,
        fallback: _directionFilter.pinnedLang ?? book.lastLang);
    if (!failed && (decision.verdict == Verdict.empty || f.failure != null)) {
      _early?.reset('no_speech');
      if (text.isNotEmpty || f.failure != null) {
        trace('ignored', {
          'reason': f.failure == null ? 'no_speech' : 'recognizer_failed',
          if (text.isNotEmpty) 'heard_text': text,
          if (f.failure case final error?) 'error': redactSecrets(error),
          'start_sample': f.startSample,
          'end_sample': f.endSample,
        });
      }
      changed();
      return;
    }
    if (!failed) _activity();
    if (!failed && _directionFilter == DirectionFilter.both && decision.verdict == Verdict.decided &&
        (live == null || recognizer is FallbackRenderer)) {
      final parts = splitBilingualTurn(text, glossary: translating.glossary);
      final split = parts.length < 2 ? null :
          splitBilingualAudio(parts, f.startSample, f.endSample, ring.slice(f.startSample, f.endSample));
      if (split != null && split.cuts.length > 2) {
        final cuts = split.cuts;
        _early?.reset('split_bilingual');
        var takeMeter = true;
        for (final (i, part) in parts.indexed) {
          final clause = FinalSentence(part.text, label: part.lang.code, startSample: cuts[i], endSample: cuts[i + 1]);
          final d = LanguageDecision(Verdict.decided, lang: part.lang, reason: 'split_bilingual');
          // A blended reply cannot be used for either direction. The first surviving clause owns the ASR bill.
          final placed = _placeFinal(clause, d, split: true, startsTurn: i > 0 || live?.startsTurn == true,
              takeMeter: takeMeter, identify: split.acoustic);
          if (placed != null) takeMeter = false;
        }
        return;
      }
    }
    _placeFinal(f, decision, live: live, startsTurn: live?.startsTurn ?? false);
  }

  Sentence? _placeFinal(FinalSentence f, LanguageDecision decision, {LiveFinal? live, bool split = false,
      required bool startsTurn, bool takeMeter = true, bool identify = true}) {
    final text = f.text.trim(), failed = f is TranscriptionFailure;
    // Gemini binds the translating socket directly. Qwen must still verify its pinned and automatic hearings.
    final otherLanguage = decision.verdict == Verdict.offPair && live?.turn != null && recognizer is! AutoRehearer;
    if (otherLanguage) {
      decision = LanguageDecision(Verdict.decided, lang: f.socketLang ?? Lang.zh, reason: 'gemini_off_pair');
    }
    final lang = failed ? _directionFilter.pinnedLang ?? book.lastLang ?? Lang.en : decision.lang ?? Lang.zh;
    final previous = live?.allowedBeforeHandover;
    final offPair = decision.verdict == Verdict.offPair;
    final recover = offPair && recognizer is AutoRehearer && isKoreanHint(text, label: f.label);
    if (!(previous ?? (recover || _directionFilter.allows(lang)))) {
      _early?.reset('direction_filter');
      trace('ignored', {'reason': 'direction_filter', 'direction_filter': _directionFilter.name,
          'lang': lang.code, 'heard_text': text, 'start_sample': f.startSample, 'end_sample': f.endSample});
      changed();
      return null;
    }
    final endMs = sampleClock.msOfSample(f.endSample, end: true);
    final ownVoice = failed ? null : echo.echoOf(text, lang, sampleClock.msOfSample(f.startSample), endMs);
    if (ownVoice != null) {
      _early?.reset('echo');
      echoDropped(text, ownVoice, f.startSample, f.endSample);
      changed();
      return null;
    }
    final shortReply = speakerEmbedder != null && f.endSample - f.startSample < 400 * micSampleRate ~/ 1000 &&
        book.turns.lastOrNull?.speakerId != null;
    final s = Sentence(
      id: book.nextSentenceId(),
      lang: lang,
      heard: text,
      hearingKey: live?.hearingKey,
      startsTurn: startsTurn || shortReply,
      voiceConsents: split ? const {} : live?.consents,
      boundTurn: live?.turn, resolveRehear: live?.resolveRehear, standalone: failed,
      label: normalizeLabel(f.label),
      startSample: f.startSample,
      endSample: f.endSample,
      speechEndMs: endMs - _startMs,
    )..state = offPair ? SentenceState.rehearing : SentenceState.translating;
    if (otherLanguage) s.detectedLang = 'off_pair';
    final early = offPair || failed || split || live != null ? null : _early?.take(text, s.lang);
    if (offPair || live != null) _early?.reset(offPair ? 'off_pair' : 'bound_turn');
    if (takeMeter) meter.take(s.usage);
    early?.onMeter = (n, u) => meter.translation(s.usage, n, u);
    if (!identify) s.speakerChecked = true;
    book.place(s);
    _open[s.id] = s;
    journal.append({
      'type': 'sentence',
      'id': s.id, 'turn_id': s.turnId,
      'speaker': s.lang.speaker, 'lang': s.lang.code,
      'label': s.label,
      'decision': failed ? 'stt_failed' : decision.reason,
      'detected_lang': ?s.detectedLang,
      if (failed) 'error': redactSecrets(f.failure!),
      'heard_text': text,
      'start_sample': f.startSample, 'end_sample': f.endSample, 'speech_end_mono_ms': s.speechEndMs,
      'heard_final_ms': elapsedMs - s.speechEndMs,
      'timestamp': clock.wallNow.toIso8601String(),
      if (offPair) 'off_pair': true,
      if (split) 'split_bilingual': true,
      if (early != null) 'early_translation': true,
    });
    if (failed) {
      _early?.reset('stt_failed');
      finish(s, SentenceState.notTranslated, 'stt_failed');
      return s;
    }
    changed();
    if (offPair) {
      unawaited(translating.rehear(s, ring.slice(f.startSample, f.endSample)));
    } else {
      if (identify) identifySpeaker(s);
      unawaited(translating.translate(s, early: early));
    }
    return s;
  }
}
