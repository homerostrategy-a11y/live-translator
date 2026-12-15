part of 'translation.dart';

typedef RecoveredSpeech = ({String text, Lang lang, String? detectedLang, String reason});

/// Korean is routed to the partner's English output. Only the source name differs from the Mandarin direction.
RecoveredSpeech? resolveKoreanRecovery(String? zhText, String? autoText, {AudioJudgment? audio, Lang? fallback}) {
  if ((audio?.musicProb ?? 0) >= .85 && (audio?.speechProb ?? 1) <= .20) return null;
  final zh = zhText?.trim() ?? '', auto = autoText?.trim() ?? '';
  final pinned = stripNonSpeech(zh).runes, detected = stripNonSpeech(auto).runes;
  final zhHan = pinned.where(isHan).length, autoHangul = detected.where(isHangul).length;
  final hasHangul = pinned.any(isHangul);
  if (isKoreanHint(auto) && (zh.isEmpty || hasHangul || autoHangul > zhHan ||
      (audio?.languageHint == 'ko' && autoHangul >= 1))) {
    return (text: auto, lang: Lang.zh, detectedLang: 'ko', reason: 'korean_confirmed');
  }
  if (zhHan > 0 && !hasHangul && decideLanguage(zh, fallback: fallback).lang == Lang.zh) {
    return (text: zh, lang: Lang.zh, detectedLang: null, reason: 'mandarin_rescued');
  }
  for (final text in [auto, zh]) {
    if (RegExp('[A-Za-z]').hasMatch(stripNonSpeech(text)) && decideLanguage(text, fallback: fallback).lang == Lang.en) {
      return (text: text, lang: Lang.en, detectedLang: null, reason: 'english_rescued');
    }
  }
  return null;
}

extension Rehearing on Translating {
  /// The normal pinned request keeps its one retry. For Korean the two complementary requests each run once.
  Future<StageResult<String>> _listenAgain(Sentence s, Uint8List pcm,
      {bool parallel = false, bool auto = false}) async {
    final t0 = clock.nowMs, adapter = rehearer;
    final backup = adapter is ModelFallbackStage;
    final token = Completer<void>();
    final stage = RetryingStage<String>(() async {
      meter.rehear(s.usage, pcm.length * 1000 ~/ (micSampleRate * 2));
      if (auto && adapter is AutoRehearer) return (await adapter.rehearAuto(pcm, cancelled: token.future)).trim();
      if (adapter is CancellableRehearer) {
        return (await adapter.rehear(pcm, pinned: Lang.zh, cancelled: token.future)).trim();
      }
      return (await adapter.rehear(pcm, pinned: Lang.zh)).trim();
    }, backup ? deadlines.rehear * 2 : deadlines.rehear, maxAttempts: parallel || backup ? 1 : 2);
    _stages.add(stage);
    final r = await stage.result;
    token.complete(); // Includes any outstanding retry, even if its headers have not arrived.
    _stages.remove(stage);
    _traceRequest(auto ? 'rehear_auto' : 'rehear', s, r, t0);
    return r;
  }

  Future<AudioJudgment?> _judge(Sentence s, Uint8List pcm) async {
    final decision = call.audioDecision;
    if (decision is NoopAudioDecision) return null;
    final token = Completer<void>();
    final stage = RetryingStage<AudioJudgment?>(
        () => decision.classify(pcm, transcriptHint: s.heard, cancelled: token.future),
        const Duration(milliseconds: 600), maxAttempts: 1);
    _stages.add(stage);
    final r = await stage.result;
    token.complete();
    _stages.remove(stage);
    return r.value;
  }

  Future<void> rehear(Sentence s, Uint8List pcm) async {
    void reject(String reason) {
      call.isolateUnknownSpeaker(s);
      call.finish(s, SentenceState.notTranslated, reason);
    }

    final korean = rehearer is AutoRehearer && isKoreanHint(s.heard, label: s.label);
    if ((korean && pcm.length < 400 * micSampleRate * 2 ~/ 1000) || !hasVoicedPcm(pcm)) {
      reject('off_pair');
      return;
    }
    if (call.running && !call.voice.isSilent) {
      final stock = call.recognizer is FallbackRenderer && s.boundTurn == null && s.resolveRehear == null;
      playback.open(s.id, Lang.en, consents: stock ? const {} : s.voiceConsents);
    }
    final pinned = _listenAgain(s, pcm, parallel: korean);
    final RecoveredSpeech? resolved;
    final bool cancelled;
    if (korean) {
      final (zh, auto, audio) = await (pinned, _listenAgain(s, pcm, parallel: true, auto: true), _judge(s, pcm)).wait;
      cancelled = zh.outcome == 'cancelled' || auto.outcome == 'cancelled';
      if (call.speakerEmbedder != null && (audio?.overlapProb ?? 0) >= .65 && !call.stopped && !s.state.isFinal) {
        s.overlapFlag = true;
        call.journal.append({'type': 'sentence_update', 'id': s.id, 'overlap': true});
      }
      resolved = resolveKoreanRecovery(zh.value, auto.value, audio: audio, fallback: s.lang);
    } else {
      final r = await pinned, text = r.value ?? '';
      final d = decideLanguage(text, fallback: s.lang);
      cancelled = r.outcome == 'cancelled';
      resolved = d.lang == null ? null : (text: text, lang: d.lang!, detectedLang: null, reason: d.reason);
    }
    if (s.state.isFinal || call.stopped) return;
    if (resolved == null || cancelled) {
      playback.cancel(s.id);
      reject(cancelled ? 'stopped' : 'off_pair');
      return;
    }
    final heard = resolved.text, lang = resolved.lang;
    if (!call.directionFilter.allows(lang)) {
      playback.cancel(s.id);
      if (lang != s.lang) _recordAlternate(s, heard, lang);
      reject('direction_filter');
      return;
    }
    final at = call.sampleClock;
    final echo = call.echo.echoOf(heard, lang, at.msOfSample(s.startSample), at.msOfSample(s.endSample, end: true));
    if (echo != null) {
      playback.cancel(s.id);
      call..echoDropped(heard, echo, s.startSample, s.endSample)..book.echoed(s);
      reject('echo');
      return;
    }
    if (lang != s.lang) {
      playback.cancel(s.id);
      if (!book.move(s, lang)) {
        _recordAlternate(s, heard, lang);
        reject('off_pair');
        return;
      }
      if (s.voiceEnded?.$2 == 'backlog' || s.voiceEnded?.$2 == 'voice_wait_timeout') s.voiceEnded = null;
    }
    s..heard = heard..detectedLang = resolved.detectedLang..reheard = true;
    s.boundTurn ??= s.resolveRehear?.call(s.lang);
    s.resolveRehear = null;
    call.journal.append({'type': 'sentence_update', 'id': s.id, 'heard_text': heard, 'lang': lang.code,
        'speaker': lang.speaker, 'turn_id': s.turnId, 'decision': resolved.reason,
        'detected_lang': ?s.detectedLang, 'reheard': true});
    call.changed();
    call.identifySpeaker(s);
    if (call.running) await translate(s);
  }

  void _recordAlternate(Sentence s, String heard, Lang lang) {
    call.journal.append({'type': 'sentence_update', 'id': s.id, 'reheard_text': heard, 'reheard_lang': lang.code});
  }
}
