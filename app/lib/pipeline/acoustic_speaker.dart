import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'speaker_id.dart';

/// A local, session-only acoustic estimate. No model file or enrollment is required.
class AcousticSpeakerEmbedder implements SpeakerEmbedder {
  const AcousticSpeakerEmbedder({this.useIsolate = true});
  final bool useIsolate;

  @override
  Future<SpeakerCue?> extract(Uint8List pcm16k) => useIsolate
      ? Isolate.run(() => extractAcousticCue(pcm16k))
      : Future.value(extractAcousticCue(pcm16k));
}

const _frame = 400, _hop = 160, _fft = 512;
const _hz = 16000 / _fft;
final _window = List.generate(_frame, (i) => .54 - .46 * math.cos(2 * math.pi * i / (_frame - 1)));
final _cos = List.generate(256, (i) => math.cos(2 * math.pi * i / _fft));
final _sin = List.generate(256, (i) => -math.sin(2 * math.pi * i / _fft));
final _deemph = List.generate(17, (k) => 1 / (1 + .97 * .97 - 2 * .97 * math.cos(2 * math.pi * k / _fft)));
final _reverse = List.generate(_frame, (i) {
  var j = 0;
  for (var b = 0; b < 9; b++) {
    j = (j << 1) | ((i >> b) & 1);
  }
  return j;
});
final _mel = List.generate(257, (i) => 17 * math.log(1 + i * _hz / 700) / math.log(1 + 8000 / 700));
final _dct = List.generate(12, (k) =>
    List.generate(16, (j) => math.cos(math.pi * (k + 1) * (j + .5) / 16) * math.sqrt(2 / 16)));

class _Stats {
  int n = 0;
  double mean = 0, _m2 = 0;
  void add(double x) {
    final delta = x - mean;
    mean += delta / ++n;
    _m2 += delta * (x - mean);
  }

  double get variance => n == 0 ? 0 : math.max(0.0, _m2 / n);
  double get std => math.sqrt(variance);
}

/// Scratch space is reused for every frame in a clip.
class _Analysis {
  final real = Float64List(_fft), imag = Float64List(_fft), power = Float64List(257);
  final mel = Float64List(16), correlation = Float64List(214);
  final deemph = Float64List(17), residual = Float64List(_frame), resCorr = Float64List(215);
  final cepstra = List.generate(12, (_) => _Stats());
  final pitch = _Stats(), harmonicity = _Stats(), centroid = _Stats(), energy = _Stats();
  int _prevLag = 0, _prevFrame = -10;
  double mixed = 0, _spectralPower = 0;

  // Real input, radix-2 butterflies, only the nonnegative frequencies are retained.
  void _spectrum(Float64List x, int at) {
    real.fillRange(0, _fft, 0);
    imag.fillRange(0, _fft, 0);
    var last = at == 0 ? x[0] : x[at - 1];
    for (var i = 0; i < _frame; i++) {
      final sample = x[at + i];
      real[_reverse[i]] = (sample - .97 * last) * _window[i];
      last = sample;
    }
    for (var size = 2; size <= _fft; size *= 2) {
      final half = size ~/ 2, step = _fft ~/ size;
      for (var base = 0; base < _fft; base += size) {
        for (var j = 0; j < half; j++) {
          final a = base + j, b = a + half, k = j * step;
          final u = real[b] * _cos[k] - imag[b] * _sin[k];
          final v = imag[b] * _cos[k] + real[b] * _sin[k];
          real[b] = real[a] - u;
          imag[b] = imag[a] - v;
          real[a] += u;
          imag[a] += v;
        }
      }
    }
    for (var i = 0; i < power.length; i++) {
      power[i] = real[i] * real[i] + imag[i] * imag[i] + 1e-12;
    }
  }

  double _features() {
    var mass = 0.0, moment = 0.0, logs = 0.0;
    mel.fillRange(0, 16, 0);
    for (var i = 1; i <= 256; i++) {
      final p = power[i], m = _mel[i], j = m.floor();
      mass += p;
      moment += p * i;
      logs += math.log(p);
      // Two adjacent triangles share each bin, with zero weight at DC and Nyquist.
      if (j > 0 && j <= 16) mel[j - 1] += p * (j + 1 - m);
      if (j < 16) mel[j] += p * (m - j);
    }
    _spectralPower = mass;
    centroid.add(_hz * moment / mass);
    for (var j = 0; j < 16; j++) {
      mel[j] = math.log(math.max(mel[j], mass * 1e-8));
    }
    // Omit C0 (overall level) for invariance to microphone gain.
    for (var k = 0; k < 12; k++) {
      var sum = 0.0;
      for (var j = 0; j < 16; j++) {
        sum += mel[j] * _dct[k][j];
      }
      cepstra[k].add(sum);
    }
    return math.exp(logs / 256) * 256 / mass;
  }

  ({double h, int lag, int pitchLag}) _pitch(Float64List x, int at) {
    var best = 38;
    // One-sample lag resolution, evaluating every other pair to bound the cost.
    for (var lag = 38; lag <= 213; lag++) {
      var dot = 0.0, a = 0.0, b = 0.0;
      for (var i = at + lag; i < at + _frame; i += 2) {
        final u = x[i], v = x[i - lag];
        dot += u * v;
        a += u * u;
        b += v * v;
      }
      correlation[lag] = dot / math.sqrt(a * b + 1e-20);
      if (correlation[lag] > correlation[best]) best = lag;
    }
    // Cancellation needs the best integer alignment, even when a shorter lag gives a better pitch estimate.
    final alignedLag = best;
    final h = correlation[alignedLag].clamp(0.0, 1.0);
    // Prefer the first strong peak over an integer multiple with slightly better alignment.
    for (var i = 39; i < best; i++) {
      if (correlation[i] > .92 * h && correlation[i] > correlation[i - 1] && correlation[i] >= correlation[i + 1]) {
        best = i;
        break;
      }
    }
    return (h: h, lag: alignedLag, pitchLag: best);
  }

  double _peakHz(Float64List bins, int k) {
    final p = bins[k];
    if (p <= bins[k - 1] || p < bins[k + 1]) return 0;
    final a = math.log(bins[k - 1] / p), b = math.log(bins[k + 1] / p);
    final f = _hz * (k + .5 * (a - b) / (a + b));
    return f >= 70 && f <= 440 ? f : 0;
  }

  // Undo pre-emphasis only for pitch peaks so a weak fundamental is not lost below its harmonics.
  bool _distinctPeaks(double h, int pitchLag) {
    var peak = 0.0, bandPower = 0.0;
    for (var k = 1; k <= 15; k++) {
      bandPower += power[k];
      deemph[k] = power[k] * _deemph[k];
      if (k >= 2 && k <= 14) peak = math.max(peak, deemph[k]);
    }
    // When only high harmonics are present, window leakage can look like two peaks in an empty pitch band.
    if (bandPower < .001 * _spectralPower) return false;
    var first = 0.0, second = 0.0;
    var firstBin = 0;
    for (var k = 2; k <= 14; k++) {
      if (deemph[k] < .20 * peak) continue;
      final f = _peakHz(deemph, k);
      if (f == 0) continue;
      if (first == 0) {
        first = f;
        firstBin = k;
      } else {
        second = f;
        break;
      }
    }
    if (first == 0) return false;
    // De-emphasis can merge peaks two bins apart. Below the residual gate, require both raw peaks
    // and the same de-emphasized power threshold before accepting the missing neighbor.
    final k = firstBin + 2;
    if (h < .55 && second == 0 && k <= 14 && deemph[k] >= .20 * peak && _peakHz(power, firstBin) > 0) {
      second = _peakHz(power, k);
    }
    if (second == 0) return false;
    final ratio = second / first;
    if ((ratio - ratio.round()).abs() <= .14) return false;
    // Two upper harmonics can survive even when the fundamental of a single voice is absent.
    final f0 = 16000 / pitchLag, firstHarm = first / f0, secondHarm = second / f0;
    final missingFundamental = h >= .90 && f0 >= 95 && firstHarm.round() >= 2 &&
        (firstHarm - firstHarm.round()).abs() <= .08 && (secondHarm - secondHarm.round()).abs() <= .08;
    return !missingFundamental;
  }

  bool _secondPitch(Float64List lp, int at, int lag, int pitchLag, double h, bool gliding) {
    // Two voices can share a strong alignment lag and cancel together.
    if (_distinctPeaks(h, pitchLag)) return true;
    if (h < .55) return false;

    // Subtract a scaled copy one pitch period back. A single voice cancels along with its harmonics.
    final start = at >= lag ? 0 : lag, n = _frame - start;
    if (n < 200) return false;
    var dot = 0.0, aa = 0.0, bb = 0.0;
    for (var k = start; k < _frame; k++) {
      final u = lp[at + k], v = lp[at + k - lag];
      dot += u * v;
      aa += u * u;
      bb += v * v;
    }
    final alpha = dot / (bb + 1e-20);
    var resE = 0.0;
    for (var k = start; k < _frame; k++) {
      final r = lp[at + k] - alpha * lp[at + k - lag];
      residual[k - start] = r;
      resE += r * r;
    }
    final rr = resE / (aa + 1e-20);
    if (rr < .018) return false;

    // A second voice can remain periodic even near an octave. Check both neighbors to reject slow room hum.
    final maxLag = math.min(213, n - 48);
    for (var l = 37; l <= maxLag + 1; l++) {
      var cross = 0.0, a = 0.0, b = 0.0;
      for (var i = l; i < n; i += 3) {
        final u = residual[i], v = residual[i - l];
        cross += u * v;
        a += u * u;
        b += v * v;
      }
      resCorr[l] = cross / math.sqrt(a * b + 1e-20);
    }
    for (var l = 38; l <= maxLag; l++) {
      if (resCorr[l] >= .62 && resCorr[l] > resCorr[l - 1] && resCorr[l] >= resCorr[l + 1]) {
        // A changing pitch leaves a residual near its own period and twice that period.
        if (gliding && ((l - pitchLag).abs() <= math.max(6, (.08 * pitchLag).floor()) ||
            (l - 2 * pitchLag).abs() <= math.max(10, (.16 * pitchLag).floor()))) {
          continue;
        }
        if ((l - pitchLag).abs() <= 1 && resCorr[l] < .85) continue;
        return true;
      }
    }
    return false;
  }

  void analyze(Float64List x, Float64List lp, int frameIndex, double level, double floor) {
    final at = frameIndex * _hop;
    _spectrum(x, at);
    final flatness = _features(), p = _pitch(x, at);
    final gliding = _prevLag > 0 && frameIndex - _prevFrame <= 2 && (p.pitchLag - _prevLag).abs() >= 2;
    // Broadband transients can contribute to overlap but cannot establish a speaker's pitch.
    if (p.h >= .32 && flatness < .45) {
      pitch.add(math.log((16000 / p.pitchLag).clamp(75.0, 420.0)));
      _prevLag = p.pitchLag;
      _prevFrame = frameIndex;
    }
    energy.add(level);
    harmonicity.add(p.h);
    if (level > 4 * floor) {
      if (_secondPitch(lp, at, p.lag, p.pitchLag, p.h, gliding)) {
        mixed++;
      } else if (p.h < .45 && flatness > .24) {
        mixed += .65;
      }
    }
  }

  SpeakerCue? result(double floor, int durationMs) {
    if (pitch.n == 0 || pitch.n < energy.n * .12) return null;
    final vector = unitVector([
      // Center log-pitch and spectral position. Keep pitch variation below timbre in weight.
      4.5 * (pitch.mean - math.log(170)), .85 * pitch.std,
      .7 * (harmonicity.mean - harmonicity.variance), .33 * math.log(centroid.mean / 1200),
      for (final c in cepstra) .062 * c.mean,
      for (final c in cepstra) .055 * c.std,
    ]);
    if (vector == null) return null;
    return SpeakerCue(embedding: vector, voicedMs: math.min(durationMs, energy.n * 10 + 20),
        snrDb: 10 * math.log(energy.mean / floor) / math.ln10,
        overlapProb: (mixed / energy.n * 1.15).clamp(0.0, 1.0));
  }
}

/// Mono, signed little-endian PCM16 at 16 kHz. No platform state crosses the isolate boundary.
SpeakerCue? extractAcousticCue(Uint8List pcm16k) {
  final data = ByteData.sublistView(pcm16k), count = pcm16k.length ~/ 2;
  if (count < _frame) return null;
  final x = Float64List(count);
  var bias = 0.0;
  for (var i = 0; i < count; i++) {
    x[i] = data.getInt16(i * 2, Endian.little).toDouble();
    bias += x[i];
  }
  bias /= count;
  for (var i = 0; i < count; i++) {
    x[i] -= bias;
  }
  // Suppress high formants before integer-lag cancellation, leaving the embedding input unchanged.
  final lp = Float64List(count);
  var s = x[0];
  for (var i = 0; i < count; i++) {
    s += .22 * (x[i] - s);
    lp[i] = s;
  }
  final levels = <double>[];
  for (var at = 0; at + _frame <= count; at += _hop) {
    var sum = 0.0;
    for (var i = at; i < at + _frame; i++) {
      sum += x[i] * x[i];
    }
    levels.add(sum / _frame);
  }
  final sorted = levels.toList()..sort();
  // Some final spans contain continuous speech without a quiet frame for estimating room noise.
  final floor = math.max(1.0, math.min(sorted[sorted.length ~/ 8], sorted.last / 16));
  final gate = math.max(32.0 * 32, floor * 3.2);
  final analysis = _Analysis();
  for (var i = 0; i < levels.length; i++) {
    if (levels[i] >= gate) analysis.analyze(x, lp, i, levels[i], floor);
  }
  return analysis.result(floor, count ~/ 16);
}
