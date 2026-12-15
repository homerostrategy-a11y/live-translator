import 'dart:async';
import 'dart:typed_data';

/// Live Translator 1's soft limit: linear up to 0.85, then bent so it never reaches 0.98.
double softLimit(double x) {
  final ax = x.abs();
  return ax <= 0.85 ? x : (x < 0 ? -1 : 1) * (0.85 + 0.13 * ((ax - 0.85) / (ax - 0.85 + 0.13)));
}

/// Little-endian PCM16 to floats with [gain] and the soft limit (as Live Translator 1's decoder).
Float32List toFloat(Uint8List pcm16, double gain) {
  final d = ByteData.sublistView(pcm16);
  final out = Float32List(pcm16.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = softLimit(d.getInt16(i * 2, Endian.little) / 32768.0 * gain);
  }
  return out;
}

Uint8List resamplePcm16(Uint8List pcm16, int from, int to) {
  final src = ByteData.sublistView(pcm16);
  final n = pcm16.length ~/ 2;
  if (n == 0) return Uint8List(0);
  final outCount = n * to ~/ from;
  final out = ByteData(outCount * 2);
  for (var i = 0; i < outCount; i++) {
    final pos = i * from / to;
    final a = pos.floor();
    final b = a + 1 < n ? a + 1 : a;
    final t = pos - a;
    final v = src.getInt16(a * 2, Endian.little) * (1 - t) + src.getInt16(b * 2, Endian.little) * t;
    out.setInt16(i * 2, v.round(), Endian.little);
  }
  return out.buffer.asUint8List();
}

/// Capture packets cut into 80 ms frames with an 80 Hz high-pass filter and soft-limited [gain].
class MicFrames {
  MicFrames({this.gain = 3.0, this.highPass = true});

  final double gain;
  final bool highPass;
  static const int frameBytes = 2560;
  final BytesBuilder _pending = BytesBuilder(copy: false);
  double _in = 0, _out = 0;

  void reset() {
    _pending.clear();
    _in = _out = 0;
  }

  List<Uint8List> process(Uint8List raw) {
    if (raw.isEmpty) return const [];
    _pending.add(raw);
    if (_pending.length < frameBytes) return const [];
    final all = _pending.takeBytes();
    final out = <Uint8List>[];
    var at = 0;
    for (; at + frameBytes <= all.length; at += frameBytes) {
      out.add(_frame(Uint8List.sublistView(all, at, at + frameBytes)));
    }
    if (at < all.length) _pending.add(Uint8List.sublistView(all, at));
    return out;
  }

  /// A last incomplete PCM16 sample cannot be decoded. Pad after filtering so the padding is digital silence.
  List<Uint8List> flush() {
    final tail = _pending.takeBytes();
    final bytes = tail.length & ~1;
    if (bytes == 0) return const [];
    return [Uint8List(frameBytes)..setAll(0, _frame(Uint8List.sublistView(tail, 0, bytes)))];
  }

  Stream<Uint8List> bind(Stream<Uint8List> raw) => raw.transform(
    StreamTransformer<Uint8List, Uint8List>.fromHandlers(
      handleData: (data, sink) { for (final frame in process(data)) { sink.add(frame); } },
      handleDone: (sink) {
        for (final frame in flush()) { sink.add(frame); }
        sink.close();
      },
    ),
  );

  Uint8List _frame(Uint8List pcm16) {
    if ((gain - 1).abs() < 0.02 && !highPass) return Uint8List.fromList(pcm16);
    final src = ByteData.sublistView(pcm16);
    final out = Uint8List(pcm16.length);
    final dst = ByteData.sublistView(out);
    for (var i = 0; i < pcm16.length ~/ 2; i++) {
      var x = src.getInt16(i * 2, Endian.little) / 32768.0;
      if (highPass) {
        final y = 0.9695 * (_out + x - _in);
        _in = x;
        x = _out = y;
      }
      dst.setInt16(i * 2, (softLimit(x * gain) * 32767).round().clamp(-32767, 32767), Endian.little);
    }
    return out;
  }
}
