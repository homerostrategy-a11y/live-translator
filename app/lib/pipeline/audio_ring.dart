import 'dart:typed_data';

import 'clock.dart';
import 'stages.dart';

bool hasVoicedAudio(MicFrame frame, {int skipSamples = 0, double threshold = 0.015}) =>
    hasVoicedPcm(frame.pcm16, skipSamples: skipSamples, threshold: threshold);

/// RMS above [threshold] of full scale. Replayed samples already measured by a live socket can be skipped.
bool hasVoicedPcm(Uint8List pcm, {int skipSamples = 0, double threshold = 0.015}) {
  final limit = threshold * 32768;
  final count = pcm.length ~/ 2;
  if (skipSamples >= count) return false;
  final data = ByteData.sublistView(pcm);
  var squares = 0;
  for (var i = skipSamples; i < count; i++) {
    final sample = data.getInt16(i * 2, Endian.little);
    squares += sample * sample;
  }
  return squares > (count - skipSamples) * limit * limit;
}

/// The last [seconds] of microphone audio, addressed by session sample index. It serves both the
/// replay of unconfirmed audio into a new recognizer connection and each sentence's source audio.
/// Its memory is fixed: 60 s of 16 kHz PCM16 is 1.9 MB.
class AudioRing {
  AudioRing({int seconds = 60, int sampleRate = micSampleRate}) : _buf = Int16List(seconds * sampleRate);

  final Int16List _buf;
  int _end = 0;

  int get capacity => _buf.length;

  /// Index of the next sample to arrive.
  int get end => _end;

  /// Oldest sample still held.
  int get start => _end > capacity ? _end - capacity : 0;

  /// Bytes held, which never grow past the capacity.
  int get bytes => _buf.lengthInBytes;

  /// Adds a frame. A frame that does not continue the ring (a gap) is placed at its own index;
  /// the missing samples read as silence.
  void add(MicFrame frame) {
    final data = ByteData.sublistView(frame.pcm16);
    if (frame.firstSample > _end) {
      for (var i = _end; i < frame.firstSample && i < _end + capacity; i++) {
        _buf[i % capacity] = 0;
      }
    }
    for (var i = 0; i < frame.sampleCount; i++) {
      _buf[(frame.firstSample + i) % capacity] = data.getInt16(i * 2, Endian.little);
    }
    if (frame.endSample > _end) _end = frame.endSample;
  }

  /// PCM16 bytes of samples [from, to), clipped to what the ring still holds.
  Uint8List slice(int from, int to) {
    final a = from < start ? start : from;
    final b = to > _end ? _end : to;
    if (b <= a) return Uint8List(0);
    final out = ByteData((b - a) * 2);
    for (var i = a; i < b; i++) {
      out.setInt16((i - a) * 2, _buf[i % capacity], Endian.little);
    }
    return out.buffer.asUint8List();
  }

  /// Replay packets for live services match the phone's 80 ms microphone frames.
  List<MicFrame> liveFramesFrom(int from) => framesFrom(from, chunk: micSampleRate * 80 ~/ 1000);

  /// Audio from [from] to now in frames of [chunk] samples, for replay into a new connection.
  List<MicFrame> framesFrom(int from, {int chunk = 1600}) {
    final frames = <MicFrame>[];
    var at = from < start ? start : from;
    while (at < _end) {
      final to = at + chunk < _end ? at + chunk : _end;
      frames.add(MicFrame(slice(at, to), at));
      at = to;
    }
    return frames;
  }
}
