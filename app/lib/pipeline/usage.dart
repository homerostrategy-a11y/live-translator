import 'dart:math' as math;

import 'clock.dart';
import 'language.dart';
import 'stages.dart';

/// A model's list price in CNY for the Beijing region, as its adapter took it from the vendor
/// docs. Prices exclude promotions and free quotas.
class ModelPrice {
  const ModelPrice(this.model, {this.perAudioSecond = 0, this.perMillionInputTokens = 0,
      this.perMillionOutputTokens = 0, this.perTenThousandChars = 0});

  final String model;
  final double perAudioSecond;
  final double perMillionInputTokens;
  final double perMillionOutputTokens;
  final double perTenThousandChars;

  bool get hasPrice => perAudioSecond != 0 || perMillionInputTokens != 0 ||
      perMillionOutputTokens != 0 || perTenThousandChars != 0;

  double cost(Usage u) => u.audioMs / 1000 * perAudioSecond + u.inputTokens / 1e6 * perMillionInputTokens +
      u.outputTokens / 1e6 * perMillionOutputTokens + u.characters / 1e4 * perTenThousandChars;
}

/// The model and price of each stage of a call; empty with stand-ins.
class StagePrices {
  const StagePrices({this.recognizer, this.rehear, this.translator, this.voice,
      this.fallbackTranslator, this.fallbackVoice});

  final ModelPrice? recognizer;
  final ModelPrice? rehear;
  final ModelPrice? translator;
  final ModelPrice? voice;
  final ModelPrice? fallbackTranslator, fallbackVoice;

  Iterable<ModelPrice> get _prices =>
      [recognizer, rehear, translator, voice, fallbackTranslator, fallbackVoice].nonNulls;
  bool get isEmpty => _prices.isEmpty;
  bool get hasPrice => _prices.any((p) => p.hasPrice);

  /// For the journal's `session_start`: the model of each stage.
  Map<String, String> get models => {
        if (recognizer != null) 'recognizer': recognizer!.model,
        if (rehear != null) 'rehear': rehear!.model,
        if (translator != null) 'translator': translator!.model,
        if (voice != null) 'voice': voice!.model,
        if (fallbackTranslator != null) 'fallback_translator': fallbackTranslator!.model,
        if (fallbackVoice != null) 'fallback_voice': fallbackVoice!.model,
      };
}

/// What one sentence, or a whole call, used per stage. The recognizer's audio time and the voice's
/// characters are counted by the app; tokens are what the provider reported.
class StageUsage {
  Usage asr = Usage.none;
  Usage rehear = Usage.none;
  Usage translate = Usage.none;
  Usage voice = Usage.none;
  int translateRequests = 0;
  int voiceRequests = 0;
  Usage fallbackTranslate = Usage.none;
  Usage fallbackVoice = Usage.none;
  int fallbackTranslateRequests = 0;
  int fallbackVoiceRequests = 0;

  double costCny(StagePrices p) => (p.recognizer?.cost(asr) ?? 0) + (p.rehear?.cost(rehear) ?? 0) +
      (p.translator?.cost(translate) ?? 0) + (p.voice?.cost(voice) ?? 0) +
      (p.fallbackTranslator?.cost(fallbackTranslate) ?? 0) + (p.fallbackVoice?.cost(fallbackVoice) ?? 0);

  /// The journal's `usage` object.
  Map<String, Object?> toJson() => {
        'asr_audio_ms': asr.audioMs,
        if (asr.inputTokens > 0) 'asr_input_tokens': asr.inputTokens,
        if (asr.outputTokens > 0) 'asr_output_tokens': asr.outputTokens,
        if (rehear.audioMs > 0) 'rehear_audio_ms': rehear.audioMs,
        'mt_requests': translateRequests,
        'mt_input_tokens': translate.inputTokens,
        'mt_output_tokens': translate.outputTokens,
        'tts_requests': voiceRequests,
        'tts_chars': voice.characters,
        if (fallbackTranslateRequests > 0) 'fallback_mt_requests': fallbackTranslateRequests,
        if (fallbackTranslate.inputTokens > 0) 'fallback_mt_input_tokens': fallbackTranslate.inputTokens,
        if (fallbackTranslate.outputTokens > 0) 'fallback_mt_output_tokens': fallbackTranslate.outputTokens,
        if (fallbackVoiceRequests > 0) 'fallback_tts_requests': fallbackVoiceRequests,
        if (fallbackVoice.characters > 0) 'fallback_tts_chars': fallbackVoice.characters,
      };
}

/// A cost rounded for the journal (CNY, 6 decimals).
double roundCny(double v) => double.parse(v.toStringAsFixed(6));

/// What a call uses, as it is used: each sentence's own, the call's totals, and what is used
/// before a sentence owns it (early translations, sounds with no speech), which the next sentence
/// takes.
class UsageMeter {
  UsageMeter(this.prices, this._samples, {this.realtimeTotals = false});
  final bool realtimeTotals;

  /// The model and price of each stage; empty with stand-ins.
  final StagePrices prices;
  final SampleClock _samples;

  /// What the whole call used.
  final StageUsage totals = StageUsage();
  StageUsage _carry = StageUsage();

  /// The end of the recognizer audio already accounted.
  int _heardTo = 0;

  /// A final up to [endSample]: the tokens it reported and the recognizer audio since the previous
  /// final, carried until a sentence takes them.
  void heard(int endSample, Usage? tokens) {
    final t = tokens ?? Usage.none;
    totals.asr += t;
    _carry.asr += t + Usage(audioMs: _samples.samplesToMs(math.max(0, endSample - _heardTo)));
    _heardTo = math.max(_heardTo, endSample);
  }

  /// Sentence usage [s] takes what was carried.
  void take(StageUsage s) {
    s
      ..asr += _carry.asr
      ..translate += _carry.translate
      ..translateRequests += _carry.translateRequests;
    _carry = StageUsage();
  }

  /// A translation request ([requests] 1) or the usage it reported, for sentence usage [s], or
  /// carried while no sentence owns it (an early translation).
  void translation(StageUsage? s, int requests, Usage usage) {
    final sentence = s ?? _carry;
    sentence.translateRequests += requests;
    sentence.translate += usage;
    totals.translateRequests += requests;
    if (!realtimeTotals) totals.translate += usage;
  }

  /// Separate requests never appear in the live socket's cumulative token reports.
  void fallbackTranslation(StageUsage s, int requests, Usage usage) {
    for (final u in [s, totals]) {
      u
        ..fallbackTranslateRequests += requests
        ..fallbackTranslate += usage;
    }
  }

  /// Audio heard again, once for each pin or automatic request.
  void rehear(StageUsage s, int audioMs) {
    for (final u in [s, totals]) {
      u.rehear += Usage(audioMs: audioMs);
    }
  }

  // A Han character costs two characters on either voice service.
  Usage _characters(String clause) => Usage(characters: clause.runes.fold(0, (n, r) => n + (isHan(r) ? 2 : 1)));

  void fallbackVoice(StageUsage s, String clause) {
    final usage = _characters(clause);
    for (final u in [s, totals]) {
      u
        ..fallbackVoiceRequests += 1
        ..fallbackVoice += usage;
    }
  }

  void voice(StageUsage s, String clause) {
    final usage = _characters(clause);
    for (final u in [s, totals]) {
      u
        ..voiceRequests += 1
        ..voice += usage;
    }
  }

  /// The journal's usage and cost of one sentence.
  Map<String, Object?> sentenceFields(StageUsage s) =>
      {'usage': s.toJson(), if (prices.hasPrice) 'cost_cny': roundCny(s.costCny(prices))};

  /// The call's usage and cost for `session_end`. Everything else was added as it was used; the recognizer's
  /// audio is the frames and replays it was sent ([sentSamples]), not the silence a commit adds.
  Map<String, Object?> callFields(int sentSamples, int elapsedMs) {
    totals.asr = Usage(
        audioMs: _samples.samplesToMs(sentSamples),
        inputTokens: totals.asr.inputTokens,
        outputTokens: totals.asr.outputTokens);
    final cost = totals.costCny(prices);
    return {
      'usage': totals.toJson(),
      if (prices.hasPrice) 'cost_cny': roundCny(cost),
      if (prices.hasPrice && elapsedMs > 0) 'cost_cny_per_min': roundCny(cost * 60000 / elapsedMs),
    };
  }
}
