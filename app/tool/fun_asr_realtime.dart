import 'package:live_translator_2/pipeline/clock.dart';
import 'package:live_translator_2/pipeline/usage.dart';
import 'dashscope_task.dart';

/// Live recognizer: fun-asr-realtime on the DashScope duplex task protocol. Sentences end by
/// silence (semantic punctuation off), so `max_sentence_silence` applies. No language hint is
/// sent: the model reads only the first, and a call has two languages.
class FunAsrRealtime extends TaskRecognizer {
  FunAsrRealtime(super.endpoint, {required super.rehearer, super.silenceMs = 400, super.open, super.taskId});

  static const ModelPrice price = ModelPrice('fun-asr-realtime', perAudioSecond: 0.00033);

  @override
  String get model => price.model;

  /// Without the heartbeat the server ends the task after 60 s of silent audio.
  @override
  Map<String, Object?> get parameters => {
        'format': 'pcm',
        'sample_rate': micSampleRate,
        'semantic_punctuation_enabled': false,
        'max_sentence_silence': silenceMs,
        'heartbeat': true,
      };
}
