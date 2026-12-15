/// One model that the "OpenRouter transcription" engine can use.
class OpenRouterTextModel {
  final String id;
  final String label;

  /// What was seen when this model was tried from this app's key (3 Dec 2026), in plain words.
  final String note;

  /// OpenRouter refuses the model while the account's privacy setting demands zero data
  /// retention. The setting is the account owner's; the app only says so.
  final bool needsZdrOff;

  const OpenRouterTextModel({
    required this.id,
    required this.label,
    required this.note,
    this.needsZdrOff = false,
  });
}

/// The models offered for the text-only engine: a recognizer that writes down a finished
/// sentence, then a text model that translates it. Two models, no voice.
///
/// Measured on 3 Dec 2026 with `benchmark/openrouter_stt_probe.py` and
/// `benchmark/openrouter_translate_probe.py` (synthetic clips, this PC, through a VPN).
class OpenRouterTextModels {
  static const String defaultSttModel = 'mistralai/voxtral-small-transcribe-3-0';
  static const String defaultTranslatorModel = 'anthropic/claude-haiku-5.5';

  static const List<OpenRouterTextModel> stt = [
    OpenRouterTextModel(
      id: defaultSttModel,
      label: 'Mistral Voxtral Small Transcribe 3.0',
      note: 'Default. English and Mandarin clips correct, 1.5 to 2.4 s.',
    ),
    OpenRouterTextModel(
      id: 'microsoft/mai-transcribe-2.5',
      label: 'Microsoft MAI-Transcribe 2.5',
      note: 'Correct in 2.5 s, but refused 8 of 12 requests as too many in its first days.',
    ),
    OpenRouterTextModel(
      id: 'elevenlabs/scribe-v2',
      label: 'ElevenLabs Scribe v2',
      note: '1.8 s. One Mandarin word wrong in the test clip.',
    ),
    OpenRouterTextModel(
      id: 'qwen/qwen3-asr-1.7b',
      label: 'Qwen3 ASR 1.7B',
      note: '1.7 s and correct, with one answer that took 37 s.',
    ),
    OpenRouterTextModel(
      id: 'fish-audio/transcribe-2-pro:free',
      label: 'Fish Audio Transcribe 2 Pro (free)',
      note: 'Not measured: refused under the privacy setting.',
      needsZdrOff: true,
    ),
    OpenRouterTextModel(
      id: 'openai/gpt-transcribe',
      label: 'OpenAI GPT Transcribe',
      note: 'Not measured: refused under the privacy setting.',
      needsZdrOff: true,
    ),
    OpenRouterTextModel(
      id: 'google/gemini-3.5-transcribe',
      label: 'Google Gemini 3.5 Transcribe',
      note: 'Not measured: refused under the privacy setting.',
      needsZdrOff: true,
    ),
    OpenRouterTextModel(
      id: 'x-ai/grok-stt-2.0',
      label: 'xAI Grok STT 2.0',
      note: 'Not measured: refused under the privacy setting.',
      needsZdrOff: true,
    ),
  ];

  static const List<OpenRouterTextModel> translators = [
    OpenRouterTextModel(
      id: defaultTranslatorModel,
      label: 'Claude Haiku 5.5',
      note: 'Default. First word in 1.1 to 1.3 s.',
    ),
    OpenRouterTextModel(
      id: 'xiaomi/mimo-v2.6-flash',
      label: 'Xiaomi MiMo v2.6 Flash',
      note: 'First word in 1.1 to 1.8 s.',
    ),
    OpenRouterTextModel(
      id: 'deepseek/deepseek-v4.1-flash-1017',
      label: 'DeepSeek v4.1 Flash',
      note: 'First word in 1.8 to 2.7 s. Cheapest.',
    ),
  ];

  /// The saved id when the list still holds it, otherwise the default: a model that was taken
  /// off the list is never sent.
  static String sttOrDefault(String? saved) => _known(stt, saved) ?? defaultSttModel;

  static String translatorOrDefault(String? saved) => _known(translators, saved) ?? defaultTranslatorModel;

  static OpenRouterTextModel sttInfo(String id) => stt.firstWhere((m) => m.id == id, orElse: () => stt.first);

  static OpenRouterTextModel translatorInfo(String id) =>
      translators.firstWhere((m) => m.id == id, orElse: () => translators.first);

  /// The model tried once when the chosen one fails for a sentence.
  static String sttFallbackFor(String chosen) => chosen == defaultSttModel ? 'elevenlabs/scribe-v2' : defaultSttModel;

  static String translatorFallbackFor(String chosen) =>
      chosen == defaultTranslatorModel ? 'xiaomi/mimo-v2.6-flash' : defaultTranslatorModel;

  static String? _known(List<OpenRouterTextModel> list, String? saved) {
    final id = (saved ?? '').trim();
    for (final m in list) {
      if (m.id == id) return id;
    }
    return null;
  }
}
