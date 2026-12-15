import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/pipeline/usage.dart';
import 'package:live_translator_2/providers/transport.dart';
import 'package:live_translator_2/providers/alibaba/alibaba.dart';
import 'package:live_translator_2/providers/alibaba/qwen_asr_flash.dart';
import 'qwen_asr_realtime.dart';
import 'qwen_chat.dart';
import 'qwen_mt.dart';
import 'qwen_tts_realtime.dart';

/// The Alibaba stages of one call, chosen by model id. They share the endpoint and one HTTP
/// client, kept open for the call (speedup 4); each comes with its price for the journal's cost
/// fields. The recognizers re-hear with qwen3-asr-flash.
class AlibabaSet {
  AlibabaSet._(this.recognizer, this.translator, this.voice, this.prices, this.setup, this._http, this._id);

  factory AlibabaSet(
    AlibabaEndpoint endpoint, {
    String recognizer = 'qwen3-asr-flash-realtime',
    String translator = 'qwen-mt-lite',
    String voice = 'qwen3-tts-flash-realtime',
    int endOfSentenceMs = 400,
    WireHttp? http,
    SocketOpener? open,
  }) {
    final client = http ?? IoHttp();
    final rehearer = QwenAsrFlash(endpoint, client);
    if (!recognizers.contains(recognizer)) {
      throw ArgumentError.value(recognizer, 'recognizer', 'one of ${recognizers.join(', ')}');
    }
    final rec = QwenAsrRealtime(endpoint, rehearer: rehearer, silenceMs: endOfSentenceMs, open: open);
    final (Translator tr, ModelPrice trPrice) = switch (translator) {
      'qwen-mt-lite' => (QwenMt(endpoint, client), QwenMt.lite),
      'qwen-mt-flash' => (QwenMt(endpoint, client, price: QwenMt.flash), QwenMt.flash),
      'qwen3.8-flash' => (QwenChat(endpoint, client), QwenChat.fast),
      _ => throw ArgumentError.value(translator, 'translator', 'one of ${translators.join(', ')}'),
    };
    if (!voices.contains(voice)) throw ArgumentError.value(voice, 'voice', 'one of ${voices.join(', ')}');
    secretTexts.add(endpoint.workspaceId); // a set that was made: the workspace host's name begins with its id
    return AlibabaSet._(
      rec,
      tr,
      QwenTtsRealtime(endpoint, open: open),
      StagePrices(recognizer: QwenAsrRealtime.price, rehear: QwenAsrFlash.price, translator: trPrice,
          voice: QwenTtsRealtime.price),
      {...rec.setup, 'endpoint_host': endpoint.redact(endpoint.hostName)},
      client,
      endpoint.workspaceId,
    );
  }

  /// One recognizer and one voice since P1b-5 (8 Dec 2026): the chain that passed the speed gate. The task
  /// recognizers are tool code (`tool/dashscope_task.dart`); the HTTP voice left the tree. The translator that lost
  /// the speed gate is the second (rule 7).
  static const List<String> recognizers = ['qwen3-asr-flash-realtime'];
  static const List<String> translators = ['qwen-mt-lite', 'qwen3.8-flash', 'qwen-mt-flash'];
  static const List<String> voices = ['qwen3-tts-flash-realtime'];

  final Recognizer recognizer;
  final Translator translator;
  final Voice voice;
  final StagePrices prices;

  /// For the journal's `session_start`: the adapters' settings.
  final Map<String, Object?> setup;
  final WireHttp _http;
  final String _id;

  /// After the call: the client's connections close and the id leaves [secretTexts]. The session closed the warm voice.
  void close() { secretTexts.remove(_id); _http.close(); }
}
