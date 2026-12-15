/// Time in the pipeline. The app owns time: a monotonic clock for latencies and the microphone's
/// sample count for where speech is. Timers are plain `dart:async` timers, so tests drive both
/// with `fake_async`.
abstract class Clock {
  /// Monotonic milliseconds; never jumps when the wall clock is changed.
  int get nowMs;

  /// Wall time, used only for journal timestamps and file names.
  DateTime get wallNow;
}

class SystemClock implements Clock {
  final Stopwatch _watch = Stopwatch()..start();

  @override
  int get nowMs => _watch.elapsedMilliseconds;

  @override
  DateTime get wallNow => DateTime.now();
}

/// Microphone sample rate of the whole pipeline (16 kHz mono PCM16).
const int micSampleRate = 16000;

/// The sample clock: every microphone frame gets the index of its first sample, and any sample
/// index can be turned into clock milliseconds, counted back from the newest frame of the stretch
/// of capture it lies in. A frame that comes [gapMs] or more late begins a new stretch: the
/// microphone was away (a phone call), and the samples before it keep the times they had. The
/// recording has no samples for the gap, so an index stays a place in the recording.
class SampleClock {
  SampleClock(this._clock);

  final Clock _clock;
  static const int gapMs = 500;
  int _next = 0;
  int _anchorMs = 0;

  /// The stretches before the newest, the last 64 of them: the sample each ended before, and when
  /// its last frame came.
  final List<(int, int)> _before = [];

  /// How late the newest frame came, when that made it the first after a gap; otherwise 0.
  int gapBefore = 0;

  /// Index of the next sample the microphone will deliver (= samples received so far).
  int get samples => _next;

  /// Registers a frame of [count] samples that just arrived; returns its first sample index.
  int advance(int count) {
    final first = _next;
    final now = _clock.nowMs;
    final late = first == 0 ? 0 : now - _anchorMs - samplesToMs(count);
    gapBefore = late >= gapMs ? late : 0;
    if (gapBefore > 0) _before.add((first, _anchorMs));
    if (_before.length > 64) _before.removeAt(0);
    _next += count;
    _anchorMs = now;
    return first;
  }

  /// Clock milliseconds at which [sample] was captured. With [end] it is where speech ends (its
  /// last sample is the one before), so at a gap it belongs to the audio before the gap.
  int msOfSample(int sample, {bool end = false}) {
    var (anchor, ms) = (_next, _anchorMs);
    for (final (s, at) in _before.reversed) {
      if (end ? s < sample : s <= sample) break;
      (anchor, ms) = (s, at);
    }
    return ms - samplesToMs(anchor - sample);
  }

  int samplesToMs(int samples) => samples * 1000 ~/ micSampleRate;

  int msToSamples(int ms) => ms * micSampleRate ~/ 1000;
}
