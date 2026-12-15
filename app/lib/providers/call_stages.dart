import '../config/keys.dart';
import '../config/settings.dart';
import '../pipeline/stages.dart';
import '../pipeline/translation.dart';
import '../pipeline/usage.dart';
import 'alibaba/alibaba.dart';
import 'alibaba/qwen_live_set.dart';
import 'google/gemini_live_set.dart';
import 'openrouter/openrouter_set.dart';
import 'transport.dart';

/// The stages of one live call, and what closes their connections after it.
typedef CallStages = ({
  Recognizer recognizer,
  Translator translator,
  Voice voice,
  StagePrices prices,
  Map<String, Object?> setup,
  void Function() close,
});

extension CallStageTiming on CallStages {
  Speedups? get speedups => switch (recognizer) { TimedRecognizer r => r.speedups, _ => null };
  Deadlines? get deadlines => switch (recognizer) { TimedRecognizer r => r.deadlines, _ => null };
}

/// Builds only the selected provider and keeps its credentials on that provider's transport.
CallStages liveStages(Keys keys, AppSettings s,
    {Map<String, String> glossary = const {}, WireHttp? http, SocketOpener? open}) {
  if (s.engine == EngineChoice.openrouterText) {
    final set = OpenRouterSet(keys, sttModel: s.openrouterSttModel, translatorModel: s.openrouterTranslatorModel,
        http: http);
    return (recognizer: set.recognizer, translator: set.translator, voice: set.voice,
        prices: set.prices, setup: set.setup, close: set.close);
  }
  if (s.engine == EngineChoice.gemini4Live) {
    final set = GeminiLiveSet(keys, voicePolicy: VoicePolicy.fromProfile(keys, s), open: open);
    return (recognizer: set, translator: set.translator, voice: set.voice,
        prices: set.prices, setup: set.setup, close: set.close);
  }
  if (s.engine == EngineChoice.offlineDemo) throw StateError('Offline Demo has no live stages.');
  final endpoint = AlibabaEndpoint(keys.apiKey, workspaceId: keys.workspaceId, region: keys.region,
      workspaceHost: true, profileSecrets: keys.secretValues);
  final set = QwenLiveSet(endpoint, voicePolicy: VoicePolicy.fromProfile(keys, s),
      glossary: glossary, open: open, http: http);
  return (recognizer: set, translator: set.translator, voice: set.voice,
      prices: set.prices, setup: set.setup, close: set.close);
}
