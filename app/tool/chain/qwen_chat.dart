import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/pipeline/usage.dart';
import 'package:live_translator_2/providers/alibaba/alibaba.dart';

/// Translator: a fast Qwen chat model on the OpenAI-compatible endpoint, streamed, with thinking
/// off (it is on by default for this model). The system prompt holds the rules (translation
/// only, figures as digits), the glossary terms of the sentence and the last 6 turns as context.
class QwenChat extends WarmHttp implements Translator {
  QwenChat(super.endpoint, super.http, {this.price = fast});

  /// The docs' recommended low-cost fast model (December 2026).
  static const ModelPrice fast = ModelPrice('qwen3.8-flash', perMillionInputTokens: 0.8, perMillionOutputTokens: 2.7);

  final ModelPrice price;

  static String prompt(TranslationRequest r) {
    final from = r.from == Lang.zh ? 'Mandarin Chinese' : 'English';
    final to = r.to == Lang.zh ? 'Simplified Chinese (Mandarin)' : 'English';
    final b = StringBuffer()
      ..writeln('You interpret a live conversation between an English speaker and a Mandarin speaker.')
      ..writeln('Translate the user message from $from into $to.')
      ..writeln('Reply with the translation only: no notes, quotes, pinyin or explanations.')
      ..writeln('Write every figure as digits: amounts, prices, quantities, dates, times and phone numbers.');
    final terms = termsFor(r);
    if (terms.isNotEmpty) {
      b.writeln('Translate these terms exactly so: ${terms.map((t) => '"${t.$1}" -> "${t.$2}"').join('; ')}.');
    }
    final context = r.context.length > 6 ? r.context.sublist(r.context.length - 6) : r.context;
    if (context.isNotEmpty) {
      b.writeln('The conversation so far, for context only (do not translate it again):');
      for (final t in context) {
        b.writeln('${t.lang == Lang.zh ? 'Mandarin speaker' : 'English speaker'}: ${t.heard} => ${t.translated}');
      }
    }
    return b.toString().trim();
  }

  Map<String, Object?> body(TranslationRequest r) => {
        'model': price.model,
        'messages': [
          {'role': 'system', 'content': prompt(r)},
          {'role': 'user', 'content': r.text},
        ],
        'stream': true,
        'stream_options': {'include_usage': true},
        'enable_thinking': false,
        'max_tokens': 400,
      };

  @override
  Stream<TranslationUpdate> translate(TranslationRequest request) => streamChat(http, endpoint, body(request));
}
