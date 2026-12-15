/// The live stages of a replay (`tool/replay.dart --live`): the app's set for each stage given a model id; the
/// others stay the replay's fakes. The two recognizers that left `lib` in P1b-5 are built here from `tool/`, where the
/// replays use them until P2b has passed (README rule 7).
library;

import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/pipeline/usage.dart';
import 'package:live_translator_2/providers/alibaba/alibaba.dart';
import 'chain/alibaba_set.dart';
import 'package:live_translator_2/providers/alibaba/qwen_asr_flash.dart';
import 'package:live_translator_2/providers/transport.dart';

import 'dashscope_task.dart';
import 'fun_asr_realtime.dart';
import 'qwen_audio_asr_streaming.dart';

/// The recognizers of `tool/`, on the DashScope task protocol.
const List<String> toolRecognizers = ['fun-asr-realtime', 'qwen-audio-3.1-asr-flash-streaming'];

/// What a live replay runs: a stage left null stays the fake; [prices] and [setup] go into `session_start`.
typedef LiveStages = ({
  AlibabaSet set,
  Recognizer? recognizer,
  Translator? translator,
  Voice? voice,
  StagePrices prices,
  Map<String, Object?> setup,
});

/// The stages of options [o] (`--recognizer`, `--translator`, `--voice`; `fake` or absent for none). A model id
/// that is neither of the set nor of [toolRecognizers] throws [ArgumentError].
LiveStages liveStages(AlibabaEndpoint endpoint, Map<String, String> o, int eosMs,
    {WireHttp? http, SocketOpener? open}) {
  bool real(String stage) => (o[stage] ?? 'fake') != 'fake';
  final client = http ?? IoHttp(), task = toolRecognizers.contains(o['recognizer']);
  final set = AlibabaSet(endpoint,
      recognizer: real('recognizer') && !task ? o['recognizer']! : AlibabaSet.recognizers.first,
      translator: real('translator') ? o['translator']! : AlibabaSet.translators.first,
      voice: real('voice') ? o['voice']! : AlibabaSet.voices.first,
      endOfSentenceMs: eosMs, http: client, open: open);
  final rehearer = QwenAsrFlash(endpoint, client); // as the set's own recognizer re-hears
  final TaskRecognizer? tool = !task ? null : o['recognizer'] == 'fun-asr-realtime'
      ? FunAsrRealtime(endpoint, rehearer: rehearer, silenceMs: eosMs, open: open)
      : QwenAudioAsrStreaming(endpoint, rehearer: rehearer, silenceMs: eosMs, open: open);
  return (
    set: set,
    recognizer: tool ?? (real('recognizer') ? set.recognizer : null),
    translator: real('translator') ? set.translator : null,
    voice: real('voice') ? set.voice : null,
    prices: StagePrices(
        recognizer: tool is FunAsrRealtime ? FunAsrRealtime.price : tool is QwenAudioAsrStreaming
            ? QwenAudioAsrStreaming.price : real('recognizer') ? set.prices.recognizer : null,
        rehear: real('recognizer') ? set.prices.rehear : null,
        translator: real('translator') ? set.prices.translator : null,
        voice: real('voice') ? set.prices.voice : null),
    setup: {...set.setup, ...?tool?.setup},
  );
}
