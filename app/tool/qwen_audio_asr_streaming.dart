import 'package:live_translator_2/pipeline/clock.dart';
import 'package:live_translator_2/pipeline/usage.dart';
import 'dashscope_task.dart';

/// Live recognizer: qwen-audio-3.1-asr-flash-streaming on the DashScope duplex task protocol,
/// both languages on one stream. It bills by token. The docs show only the workspace host for
/// it (see `AlibabaEndpoint.workspaceHost`) and no language label on its sentences.
class QwenAudioAsrStreaming extends TaskRecognizer {
  QwenAudioAsrStreaming(super.endpoint,
      {required super.rehearer, super.silenceMs = 400, this.languageHints = const ['zh', 'en'],
       this.vadModel, super.open, super.taskId});

  static const ModelPrice price =
      ModelPrice('qwen-audio-3.1-asr-flash-streaming', perMillionInputTokens: 6, perMillionOutputTokens: 4.5);

  /// The languages to expect (at most four).
  final List<String> languageHints;

  /// `near_meeting_16k` or `far_field_meeting_16k`; null keeps the server's (far field).
  final String? vadModel;

  @override
  String get model => price.model;

  @override
  bool get billsTokens => true;

  /// The heartbeat keeps the task open through long silences.
  @override
  Map<String, Object?> get parameters => {
        'format': 'pcm',
        'sample_rate': micSampleRate,
        'max_sentence_silence': silenceMs,
        'heartbeat': true,
        if (languageHints.isNotEmpty) 'language_hints': languageHints.take(4).toList(),
        'vad_model': ?vadModel,
      };
}
