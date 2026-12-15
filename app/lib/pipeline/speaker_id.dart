import 'dart:math' as math;
import 'dart:typed_data';

class SpeakerCue {
  const SpeakerCue({required this.embedding, required this.voicedMs, this.overlapProb = 0, this.snrDb = 0});
  final List<double> embedding;
  final int voicedMs;
  final double overlapProb, snrDb;
  bool get overlap => overlapProb >= .65;
}

abstract interface class SpeakerEmbedder {
  Future<SpeakerCue?> extract(Uint8List pcm16k);
}

class SpeakerAssignment {
  const SpeakerAssignment({required this.speakerId, required this.label, this.overlap = false, this.confidence = 0});
  final String speakerId, label;
  final bool overlap;
  final double confidence;
}

double _dot(List<double> a, List<double> b) {
  var sum = 0.0;
  for (var i = 0; i < a.length; i++) {
    sum += a[i] * b[i];
  }
  return sum;
}

List<double>? unitVector(List<double> v) {
  final norm = math.sqrt(_dot(v, v));
  if (!norm.isFinite || norm == 0) return null;
  return [for (final x in v) x / norm];
}

/// One conversation only. IDs follow acoustic similarity across all transcript languages.
/// The only persistent outputs are the display ID, its editable name and the overlap flag.
class SpeakerTracker {
  SpeakerTracker({int maxSpeakers = 8, this.mergeThreshold = .78}) : maxSpeakers = maxSpeakers.clamp(1, 8);

  final int maxSpeakers;
  final double mergeThreshold;
  final _centroids = <String, List<double>>{};
  final Map<String, String> customLabels = {};
  int get speakerCount => _centroids.length;

  String labelFor(String speakerId) {
    final n = int.tryParse(speakerId.split('_').last);
    if (n == null || n < 1 || n > 8) return speakerId;
    return customLabels[speakerId] ?? 'Speaker ${String.fromCharCode(64 + n)}';
  }

  void rename(String speakerId, String label) {
    final name = label.trim();
    if (name.isEmpty || !RegExp(r'^spk_[1-8]$').hasMatch(speakerId)) return;
    customLabels[speakerId] = String.fromCharCodes(name.runes.take(32)).trimRight();
  }

  /// Null leaves the speaker unknown. The session can still flag overlap from the cue.
  /// Existing callers may supply timestamps, but proximity never identifies a speaker.
  SpeakerAssignment? assign(SpeakerCue cue, {int? startMs, int? endMs}) {
    if (cue.voicedMs < 400) return null;
    final v = unitVector(cue.embedding);
    if (v == null) return null;
    if (_centroids.isNotEmpty && _centroids.values.first.length != v.length) return null;
    String? bestId;
    var best = -2.0;
    for (final e in _centroids.entries) {
      final sim = _dot(e.value, v);
      if (sim > best) {
        bestId = e.key;
        best = sim;
      }
    }
    if (bestId != null && best >= mergeThreshold) {
      if (cue.overlapProb < .60) {
        final old = _centroids[bestId]!;
        _centroids[bestId] = unitVector([for (var i = 0; i < v.length; i++) .82 * old[i] + .18 * v[i]]) ?? old;
      }
      return SpeakerAssignment(speakerId: bestId, label: labelFor(bestId), overlap: cue.overlap,
          confidence: best.clamp(0.0, 1.0));
    }
    if (cue.overlap || _centroids.length >= maxSpeakers) return null;
    final enough = bestId == null ? cue.voicedMs >= 600 :
        cue.voicedMs >= 1200 || cue.voicedMs >= 800 && best < .65;
    if (!enough) return null;
    final id = 'spk_${_centroids.length + 1}';
    _centroids[id] = v;
    return SpeakerAssignment(speakerId: id, label: labelFor(id), confidence: 1);
  }
}
