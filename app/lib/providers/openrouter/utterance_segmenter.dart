import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';

/// One finished stretch of speech cut out of the microphone stream.
class Utterance {
  /// 16 kHz mono 16-bit PCM: a short lead-in, the speech, and a short tail of the pause.
  final Uint8List pcm16k;

  /// Half-open bounds of precisely these samples in the session recording, including lead-in and kept tail.
  final int startSample, endSample;

  /// How much of it was loud enough to count as speech.
  final int voicedMs;

  /// The pause that was already heard after the last speech when this was cut.
  final int trailingSilenceMs;

  /// True when it was cut because it reached the longest allowed length, not at a pause.
  final bool cutAtMaxLength;

  const Utterance({
    required this.pcm16k,
    required this.startSample,
    required this.endSample,
    required this.voicedMs,
    required this.trailingSilenceMs,
    required this.cutAtMaxLength,
  });

  int get durationMs => pcm16k.length ~/ 32;
}

/// Cuts a 16 kHz microphone stream into sentences at pauses, for recognizers that take a whole
/// clip (the OpenRouter transcription engine). Pure Dart, no timers: time is counted in audio.
///
/// A sentence starts when [startVoicedFrames] of the last five 20 ms frames are loud enough, and
/// ends after [endSilenceMs] of quiet. The loudness bar follows the room: it is the higher of
/// [minRms] and [noiseFactor] times the room level, capped at [maxThreshold].
///
/// The room level is a low percentile of the last [noiseWindowMs] of room sound: the frames
/// that are quiet between sentences, and the frames of a clip that has already run for
/// [learnInSpeechAfterMs]. It falls as soon as a short stretch is quieter and rises only when
/// the whole window stays louder. A sentence of normal length never lifts the bar above itself,
/// however steady its voice; a fan or a street that starts in the middle of a call (or before
/// Start) is learned during the one long clip it causes. Before v37 the level was only taken
/// from quiet frames: noise that was already above [minRms] counted as speech for good and every
/// clip ran to the 25 s cut.
class UtteranceSegmenter {
  UtteranceSegmenter({
    int firstSample = 0,
    this.endSilenceMs = 700,
    this.minVoicedMs = 140,
    this.maxUtteranceMs = 25000,
    this.preRollMs = 300,
    this.keepTailMs = 200,
    this.minRms = 0.008,
    this.noiseFactor = 2.5,
    this.maxThreshold = 0.05,
    this.noiseWindowMs = 3000,
    this.noisePercentile = 0.1,
    this.learnInSpeechAfterMs = 8000,
    this.onSpeechStart,
    this.onSpeechDiscarded,
    required this.onUtterance,
  }) : _frameEnd = firstSample;

  final int endSilenceMs;
  final int minVoicedMs;
  final int maxUtteranceMs;
  final int preRollMs;
  final int keepTailMs;
  final double minRms;
  final double noiseFactor;
  final double maxThreshold;

  /// How much recent audio the room level is taken from.
  final int noiseWindowMs;

  /// Which share of that audio, counted from the quietest frame, the room level is (0.1: the
  /// quietest 10 %, so a louder sound has to fill 90 % of the window before it lifts the level).
  final double noisePercentile;

  /// How long a clip runs before its own frames count as room sound. Steady noise that is loud
  /// enough to count as voice opens a clip that only ends once the level has learned it.
  final int learnInSpeechAfterMs;
  final void Function()? onSpeechStart;
  final void Function(int startSample)? onSpeechDiscarded;
  final void Function(Utterance utterance) onUtterance;

  static const int frameMs = 20;
  static const int frameBytes = 640; // 20 ms at 16 kHz mono s16le
  static const int startVoicedFrames = 3;

  final BytesBuilder _carry = BytesBuilder(copy: false);
  final List<Uint8List> _preRoll = <Uint8List>[];
  final List<double> _recentVoiced = [];
  final BytesBuilder _current = BytesBuilder(copy: false);
  int _frameEnd;

  bool _inSpeech = false;
  int _voicedMs = 0;
  int _runMs = 0, _longestMs = 0;
  double _peak = 0;
  int _silenceRunMs = 0;
  int _currentMs = 0;
  double _noiseFloor = 0.0;

  /// Loudness of the frames in the window, oldest first, and the same values sorted.
  final ListQueue<double> _recentLevels = ListQueue<double>();
  final List<double> _sortedLevels = <double>[];

  bool get inSpeech => _inSpeech;
  int get startSample => _frameEnd - _current.length ~/ 2;

  /// The room level heard now (0 before the first frame).
  double get noiseFloor => _noiseFloor;

  /// The loudness a frame has to reach now to count as speech.
  double get threshold => math.max(minRms, math.min(_noiseFloor * noiseFactor, maxThreshold));

  void add(Uint8List pcm16k, {int? firstSample}) {
    if (pcm16k.isEmpty) return;
    if (firstSample != null && firstSample != _frameEnd + _carry.length ~/ 2) {
      // A replay can start later than connect() anticipated. Never splice across a gap in the recording.
      flush();
      reset(firstSample: firstSample);
    }
    _carry.add(pcm16k);
    if (_carry.length < frameBytes) return;
    final all = _carry.takeBytes();
    var offset = 0;
    while (all.length - offset >= frameBytes) {
      _frameEnd += frameBytes ~/ 2;
      _addFrame(Uint8List.sublistView(all, offset, offset + frameBytes));
      offset += frameBytes;
    }
    if (offset < all.length) _carry.add(Uint8List.sublistView(all, offset));
  }

  /// Ends the sentence that is open now, if any (Stop, mute, a direction switch).
  void flush() {
    if (!_inSpeech) return;
    final tail = _carry.takeBytes();
    final samples = tail.length ~/ 2;
    _frameEnd += samples;
    if (samples > 0) _current.add(Uint8List.sublistView(tail, 0, samples * 2));
    _finish(cutAtMax: false);
  }

  void reset({int? firstSample}) {
    _frameEnd = firstSample ?? _frameEnd + _carry.length ~/ 2;
    _carry.clear();
    _preRoll.clear();
    _recentVoiced.clear();
    _current.clear();
    _inSpeech = false;
    _voicedMs = 0;
    _silenceRunMs = 0;
    _currentMs = 0;
  }

  void _measureVoice(double level) {
    _runMs = level > 0 ? _runMs + frameMs : 0;
    _longestMs = math.max(_longestMs, _runMs);
    _peak = math.max(_peak, level);
  }

  void _addFrame(Uint8List frame) {
    final rms = _rms(frame);
    final voiced = rms >= threshold;
    if (_inSpeech ? _currentMs >= learnInSpeechAfterMs : !voiced) _trackRoomLevel(rms);

    if (!_inSpeech) {
      _preRoll.add(frame);
      final maxPre = preRollMs ~/ frameMs;
      while (_preRoll.length > maxPre) {
        _preRoll.removeAt(0);
      }
      _recentVoiced.add(voiced ? rms : 0);
      if (_recentVoiced.length > 5) _recentVoiced.removeAt(0);
      final active = _recentVoiced.where((v) => v > 0).length;
      if (active >= startVoicedFrames) {
        _inSpeech = true;
        _runMs = _longestMs = 0;
        _peak = 0;
        for (final level in _recentVoiced) { _measureVoice(level); }
        _silenceRunMs = 0;
        _currentMs = 0;
        for (final kept in _preRoll) {
          _current.add(kept);
          _currentMs += frameMs;
        }
        _voicedMs = active * frameMs;
        _preRoll.clear();
        _recentVoiced.clear();
        onSpeechStart?.call();
      }
      return;
    }

    _current.add(frame);
    _currentMs += frameMs;
    _measureVoice(voiced ? rms : 0);
    if (voiced) {
      _voicedMs += frameMs;
      _silenceRunMs = 0;
    } else {
      _silenceRunMs += frameMs;
    }
    if (_silenceRunMs >= endSilenceMs) {
      _finish(cutAtMax: false);
    } else if (_currentMs >= maxUtteranceMs) {
      _finish(cutAtMax: true);
    }
  }

  void _trackRoomLevel(double rms) {
    _recentLevels.addLast(rms);
    _sortedLevels.insert(_lowerBound(_sortedLevels, rms), rms);
    final maxFrames = math.max(1, noiseWindowMs ~/ frameMs);
    while (_recentLevels.length > maxFrames) {
      final old = _recentLevels.removeFirst();
      _sortedLevels.removeAt(_lowerBound(_sortedLevels, old));
    }
    _noiseFloor = _sortedLevels[((_sortedLevels.length - 1) * noisePercentile).floor()];
  }

  static int _lowerBound(List<double> sorted, double value) {
    var lo = 0;
    var hi = sorted.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (sorted[mid] < value) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  void _finish({required bool cutAtMax}) {
    final voicedMs = _voicedMs;
    final silenceMs = _silenceRunMs;
    var bytes = _current.takeBytes();
    final start = _frameEnd - bytes.length ~/ 2;
    _inSpeech = false;
    _voicedMs = 0;
    _silenceRunMs = 0;
    _currentMs = 0;
    final weak = voicedMs < 240 && (_peak < threshold * 1.8 || _longestMs < 60);
    if (voicedMs < minVoicedMs || weak) { onSpeechDiscarded?.call(start); return; }
    final dropTailMs = silenceMs - keepTailMs;
    if (dropTailMs > 0) {
      final dropBytes = (dropTailMs ~/ frameMs) * frameBytes;
      if (dropBytes < bytes.length) bytes = Uint8List.sublistView(bytes, 0, bytes.length - dropBytes);
    }
    onUtterance(Utterance(
      startSample: start,
      endSample: start + bytes.length ~/ 2,
      pcm16k: Uint8List.fromList(bytes),
      voicedMs: voicedMs,
      trailingSilenceMs: silenceMs,
      cutAtMaxLength: cutAtMax,
    ));
  }

  static double _rms(Uint8List frame) {
    final count = frame.length ~/ 2;
    if (count == 0) return 0.0;
    final bd = ByteData.sublistView(frame);
    var sumSq = 0.0;
    for (var i = 0; i < count; i++) {
      final v = bd.getInt16(i * 2, Endian.little) / 32768.0;
      sumSq += v * v;
    }
    return math.sqrt(sumSq / count);
  }
}
