import 'dart:typed_data';

class AudioJudgment {
  const AudioJudgment({this.speechProb, this.musicProb, this.overlapProb, this.languageHint});

  final double? speechProb, musicProb, overlapProb;
  final String? languageHint;
}

/// Optional evidence for an uncertain transcript. The conversation works without a classifier.
abstract interface class AudioDecision {
  Future<AudioJudgment?> classify(Uint8List pcm16k, {String? transcriptHint, Future<void>? cancelled});
}

class NoopAudioDecision implements AudioDecision {
  const NoopAudioDecision();

  @override
  Future<AudioJudgment?> classify(Uint8List pcm16k, {String? transcriptHint, Future<void>? cancelled}) async => null;
}
