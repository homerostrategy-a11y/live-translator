import '../../config/keys.dart';
import '../../pipeline/stages.dart';
import '../../pipeline/translation.dart';
import '../../pipeline/usage.dart';
import '../transport.dart';
import 'openrouter_http.dart';
import 'openrouter_models.dart';
import 'openrouter_stt.dart';
import 'openrouter_translate.dart';

class OpenRouterSet {
  OpenRouterSet(Keys keys, {String sttModel = OpenRouterTextModels.defaultSttModel,
      String translatorModel = OpenRouterTextModels.defaultTranslatorModel, WireHttp? http})
      : _http = OpenRouterHttp(keys, http ?? IoHttp()) {
    recognizer = OpenRouterStt(_http, sttModel, deadlines);
    translator = OpenRouterTranslator(_http, translatorModel, deadlines.translate);
  }

  final OpenRouterHttp _http;
  late final OpenRouterStt recognizer;
  late final OpenRouterTranslator translator;
  final voice = const SilentVoice();
  Speedups get speedups => recognizer.speedups;
  final deadlines = const Deadlines(translate: Duration(seconds: 8), firstAudio: Duration(seconds: 2),
      rehear: Duration(seconds: 10), stopGrace: Duration(seconds: 5));

  StagePrices get prices => StagePrices(recognizer: ModelPrice(recognizer.model), rehear: ModelPrice(recognizer.model),
      translator: ModelPrice(translator.model));
  Map<String, Object?> get setup => {'engine': 'openrouter_text', 'stt_model': recognizer.model,
      'translator_model': translator.model, 'text_only': true};
  void close() {
    recognizer.close();
    _http.close();
  }
}
