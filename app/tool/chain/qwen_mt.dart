import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/pipeline/usage.dart';
import 'package:live_translator_2/providers/alibaba/alibaba.dart';

/// Translator: qwen-mt-lite or qwen-mt-flash on the OpenAI-compatible endpoint, streamed. These
/// models take exactly one user message: no system prompt and no context. The glossary terms of
/// the sentence go as `translation_options.terms` (top level of the body).
class QwenMt extends WarmHttp implements Translator {
  QwenMt(super.endpoint, super.http, {this.price = lite});

  static const ModelPrice lite = ModelPrice('qwen-mt-lite', perMillionInputTokens: 0.6, perMillionOutputTokens: 1.6);
  static const ModelPrice flash = ModelPrice('qwen-mt-flash', perMillionInputTokens: 0.7, perMillionOutputTokens: 1.95);

  /// The model, [lite] or [flash], and its price.
  final ModelPrice price;

  Map<String, Object?> body(TranslationRequest r) {
    final terms = termsFor(r);
    return {
      'model': price.model,
      'messages': [
        {'role': 'user', 'content': r.text},
      ],
      'stream': true,
      'stream_options': {'include_usage': true},
      'translation_options': {
        'source_lang': languageType(r.from),
        'target_lang': languageType(r.to),
        if (terms.isNotEmpty) 'terms': [for (final (s, t) in terms) {'source': s, 'target': t}],
      },
    };
  }

  @override
  Stream<TranslationUpdate> translate(TranslationRequest request) => streamChat(http, endpoint, body(request));
}
