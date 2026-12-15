import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

String joinPath(String a, String b) => '$a${Platform.pathSeparator}$b';

/// Synchronous writes with lock retries. Live writers request a single attempt to avoid sleeping on the UI isolate.
class FileOps {
  FileOps({void Function(Duration)? pause, this.beforeAttempt}) : _pause = pause ?? sleep;

  static const List<int> retryPausesMs = [0, 80, 250, 600];

  final void Function(Duration) _pause;

  /// Test hook: runs before each attempt (1-based) and may throw to act as a busy file.
  void Function(int attempt)? beforeAttempt;

  T retry<T>(T Function() op, {bool once = false}) {
    late FileSystemException last;
    late StackTrace trace;
    for (var i = 0; i < (once ? 1 : retryPausesMs.length); i++) {
      if (retryPausesMs[i] > 0) _pause(Duration(milliseconds: retryPausesMs[i]));
      try {
        beforeAttempt?.call(i + 1);
        return op();
      } on FileSystemException catch (e, st) {
        last = e;
        trace = st;
      }
    }
    Error.throwWithStackTrace(last, trace);
  }

  WavWriter recording(File file, int rate) => WavWriter(file, rate);

  /// Writes a temporary file next to [target] and renames it over [target].
  void writeAtomic(File target, List<int> bytes, {bool once = false}) {
    if (!target.parent.existsSync()) target.parent.createSync(recursive: true);
    retry(() {
      final tmp = File('${target.path}.${DateTime.now().microsecondsSinceEpoch}.tmp');
      try {
        tmp.writeAsBytesSync(bytes, flush: true);
        tmp.renameSync(target.path);
      } catch (_) {
        try {
          if (tmp.existsSync()) tmp.deleteSync();
        } catch (_) {}
        rethrow;
      }
    }, once: once);
  }

  void writeTextAtomic(File target, String text) => writeAtomic(target, utf8.encode(text));

  /// Resume this batch at its exact byte offset, including when the last write split a UTF-8 character.
  void appendBytes(File file, int offset, List<int> bytes, {bool flush = true}) {
    final out = file.openSync(mode: FileMode.append);
    try {
      final skip = out.lengthSync() - offset;
      if (skip < 0 || skip > bytes.length) throw FileSystemException('Journal changed during write', file.path);
      if (skip < bytes.length) out.writeFromSync(bytes, skip);
      if (flush) out.flushSync();
    } finally {
      out.closeSync();
    }
  }

  void delete(FileSystemEntity entity) => retry(() {
        if (entity.existsSync()) entity.deleteSync(recursive: entity is Directory);
      });
}

/// The 44-byte header of a mono PCM16 WAV with [dataBytes] of samples. Without them the sizes
/// are 0xFFFFFFFF: not final, so readers take the file's length.
Uint8List wavHeader(int? dataBytes, int sampleRate) {
  final h = ByteData(44);
  void tag(int at, String s) {
    for (var i = 0; i < 4; i++) {
      h.setUint8(at + i, s.codeUnitAt(i));
    }
  }

  tag(0, 'RIFF');
  h.setUint32(4, dataBytes == null ? 0xFFFFFFFF : 36 + dataBytes, Endian.little);
  tag(8, 'WAVE');
  tag(12, 'fmt ');
  h.setUint32(16, 16, Endian.little);
  h.setUint16(20, 1, Endian.little);
  h.setUint16(22, 1, Endian.little);
  h.setUint32(24, sampleRate, Endian.little);
  h.setUint32(28, sampleRate * 2, Endian.little);
  h.setUint16(32, 2, Endian.little);
  h.setUint16(34, 16, Endian.little);
  tag(36, 'data');
  h.setUint32(40, dataBytes ?? 0xFFFFFFFF, Endian.little);
  return h.buffer.asUint8List();
}

/// A RIFF WAV holding mono PCM16.
Uint8List wavBytes(Uint8List pcm16, int sampleRate) {
  final length = pcm16.length & ~1;
  return Uint8List(44 + length)
    ..setRange(0, 44, wavHeader(length, sampleRate))
    ..setRange(44, 44 + length, pcm16);
}

/// Where the samples of a mono 16-bit WAV start, the size its header gives them (null when not
/// final: 0 or 0xFFFFFFFF) and its rate; null when [head] is not such a WAV.
({int start, int? size, int rate})? _layout(Uint8List head) {
  if (head.length < 44 || String.fromCharCodes(head.sublist(0, 4)) != 'RIFF') return null;
  final d = ByteData.sublistView(head);
  var rate = 0;
  var at = 12;
  while (at + 8 <= head.length) {
    final id = String.fromCharCodes(head.sublist(at, at + 4));
    final size = d.getUint32(at + 4, Endian.little);
    if (id == 'fmt ') {
      if (at + 24 > head.length || d.getUint16(at + 10, Endian.little) != 1 ||
          d.getUint16(at + 22, Endian.little) != 16) {
        return null;
      }
      rate = d.getUint32(at + 12, Endian.little);
    } else if (id == 'data' && rate > 0) {
      return (start: at + 8, size: size == 0 || size == 0xFFFFFFFF ? null : size, rate: rate);
    }
    at += 8 + size + (size & 1);
  }
  return null;
}

/// The PCM16 samples and rate of a mono 16-bit WAV, or null when it is not one. A size that is
/// not final or runs past the end (a recording cut by a crash) means: to the end, in whole samples.
({Uint8List pcm16, int sampleRate})? readWav(Uint8List bytes) {
  final w = _layout(bytes);
  if (w == null) return null;
  final size = w.size == null || w.start + w.size! > bytes.length ? bytes.length - w.start : w.size!;
  return (pcm16: Uint8List.sublistView(bytes, w.start, w.start + (size & ~1)), sampleRate: w.rate);
}

/// Samples [from] to [to] of a mono 16-bit WAV file, read without loading the whole file (one
/// sentence's clip of a call's recording); null when it is not such a WAV.
({Uint8List pcm16, int sampleRate})? readWavSlice(File file, int from, int to) {
  final raf = file.openSync();
  try {
    final w = _layout(raf.readSync(4096));
    if (w == null) return null;
    final length = raf.lengthSync();
    final dataEnd = w.size == null ? length : math.min(length, w.start + w.size!);
    int byteOf(int sample) => math.min(w.start + 2 * math.max<int>(0, sample), dataEnd);
    final start = byteOf(from);
    final end = math.max(start, byteOf(to));
    raf.setPositionSync(start);
    return (pcm16: raf.readSync((end - start) & ~1), sampleRate: w.rate);
  } finally {
    raf.closeSync();
  }
}

/// A mono PCM16 WAV streamed in batches of about 200 ms at 16 kHz. The
/// header's sizes stay "not final" until [close], so a file cut by a crash still reads to its end.
class WavWriter {
  WavWriter(this.file, this.sampleRate);

  final File file;
  final int sampleRate;
  RandomAccessFile? _raf;

  final _pending = BytesBuilder();
  /// Bytes of audio written or buffered.
  int bytes = 0;

  /// Creates the file; throws when it cannot.
  void open() {
    if (!file.parent.existsSync()) file.parent.createSync(recursive: true);
    final raf = file.openSync(mode: FileMode.write);
    try {
      raf.writeFromSync(wavHeader(null, sampleRate));
      _raf = raf;
      bytes = 0;
    } catch (_) {
      raf.closeSync();
      rethrow;
    }
  }

  /// Appends [pcm16]; throws when the write fails.
  void add(Uint8List pcm16) {
    if (_raf == null || pcm16.isEmpty) return;
    _pending.add(pcm16);
    bytes += pcm16.length;
    if (_pending.length >= 6400) _flush(_raf!);
  }

  void _flush(RandomAccessFile raf) {
    if (_pending.isEmpty) return;
    final batch = _pending.takeBytes();
    try {
      raf.writeFromSync(batch);
    } catch (_) {
      bytes -= batch.length;
      rethrow;
    }
  }

  /// Writes the final sizes and closes the file.
  void close() {
    final raf = _raf;
    _raf = null;
    if (raf == null) return;
    try {
      _flush(raf);
      raf
        ..setPositionSync(0)
        ..writeFromSync(wavHeader(bytes, sampleRate));
    } finally {
      raf.closeSync();
    }
  }
}
