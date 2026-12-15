import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../pipeline/stages.dart';
import 'export.dart';
import 'files.dart';
import 'history.dart';

/// A call's journal on disk: `session_<stamp>.jsonl` (one JSON event per line, append-only), the call's recording
/// `session_<stamp>.wav` (16 kHz, written as it comes), and `session_<stamp>_audio/` with each sentence's voice. A
/// live write gets one attempt, with pending rows retried on the next append or by timer at the same byte offset.
class FileJournal implements Journal {
  FileJournal(this.dir, this.callId, {FileOps? ops}) : _ops = ops ?? FileOps();

  /// A new call named after [now], never reusing an existing name.
  factory FileJournal.create(Directory dir, DateTime now, {FileOps? ops}) {
    String two(int v) => v.toString().padLeft(2, '0');
    final stamp = '${now.year}-${two(now.month)}-${two(now.day)}_${two(now.hour)}${two(now.minute)}'
        '${two(now.second)}_${now.millisecond.toString().padLeft(3, '0')}';
    var id = 'session_$stamp';
    for (var n = 2; isActive(dir, id) || File(joinPath(dir.path, '$id.jsonl')).existsSync(); n++) {
      id = 'session_${stamp}_$n';
    }
    return FileJournal(dir, id, ops: ops);
  }

  final Directory dir;
  @override
  final String callId;
  final FileOps _ops;
  final List<String> _pending = [];
  int? _offset;
  static final _active = <String>{};
  static bool isActive(Directory dir, String id) => _active.contains(joinPath(dir.absolute.path, id));
  String get _activePath => joinPath(dir.absolute.path, callId);
  bool _finished = false;
  Timer? _retryTimer;
  bool _checkpointPending = false, _needsDiskFlush = false;
  WavWriter? _recording;
  bool get recordingFailed => _recording == null;

  /// Lines given up; the last write error of the journal (none once a line is written) and of its audio (it stays:
  /// a recording's error replaces any other, a voice file's is kept only while there is none yet).
  int droppedLines = 0;
  String? lastError, audioError;

  /// Lines that are not on disk yet. While there are any at the end, the call is not saved: [finish] leaves the
  /// journal open, and finishing it again tries once more.
  int get pendingLines => _pending.length;

  File get file => File(joinPath(dir.path, '$callId.jsonl'));
  File get recordingFile => File(joinPath(dir.path, '$callId.wav'));
  Directory get audioDir => Directory(joinPath(dir.path, '${callId}_audio'));

  @override
  void append(Map<String, Object?> event) {
    if (_finished) return;
    final type = event['type'];
    if (type == 'session_end') _finishClips();
    if (type == 'session_start') _active.add(_activePath);
    _pending.add(jsonEncode(event));
    final checkpoint = type == 'session_start' || type == 'session_end' ||
        type == 'sentence_update' && (event['state'] != null || event['translated_text'] != null);
    _flush(live: true, syncDisk: checkpoint);
  }

  void _flush({required bool live, bool syncDisk = true}) {
    final flush = syncDisk || _checkpointPending;
    if (_pending.isEmpty && !(flush && _needsDiskFlush)) return;
    try {
      do {
        final count = _pending.length.clamp(0, 1000);
        _ops.retry(() {
          if (!dir.existsSync()) dir.createSync(recursive: true);
          final offset = _offset ??= file.existsSync() ? file.lengthSync() : 0;
          final bytes = count == 0 ? const <int>[] : utf8.encode('${_pending.take(count).join('\n')}\n');
          _ops.appendBytes(file, offset, bytes, flush: flush);
          _offset = offset + bytes.length;
        }, once: live);
        _needsDiskFlush = !flush;
        _pending.removeRange(0, count);
      } while (_pending.isNotEmpty);
      _checkpointPending = false;
      _retryTimer?.cancel();
      _retryTimer = null;
      lastError = null;
    } catch (e) {
      _checkpointPending = flush;
      if (live) {
        _retryTimer ??= Timer(const Duration(milliseconds: 250), () {
          _retryTimer = null;
          if (!_finished) _flush(live: true);
        });
      }
      lastError = redactSecrets('Journal write failed: $e');
      if (_pending.length > 1000) {
        var hasPrefix = true;
        try {
          hasPrefix = file.existsSync() && file.lengthSync() > (_offset ?? 0);
        } on FileSystemException { /* keep existing prefix when length cannot be checked */ }
        _pending.removeAt(hasPrefix ? _pending.length - 1 : 0); // Never change a partially written prefix.
        droppedLines++;
      }
    }
  }

  final _clips = <String, ({Uint8List bytes, int left, Timer timer})>{};

  @override
  String? saveWav(String name, Uint8List pcm16, int sampleRate) {
    if (_finished || pcm16.isEmpty) return null;
    _clips.remove(name)?.timer.cancel();
    return _writeClip(name, wavBytes(pcm16, sampleRate), 2);
  }

  String? _writeClip(String name, Uint8List bytes, int left) {
    try {
      final wav = File(joinPath(audioDir.path, '$name.wav'));
      _ops.writeAtomic(wav, bytes, once: true);
    } catch (e) {
      if (e is FileSystemException && left > 0 && _clips.length < 16) {
        _clips[name] = (bytes: bytes, left: left - 1,
            timer: Timer(const Duration(milliseconds: 250), () => _retryClip(name)));
      } else {
        audioError ??= redactSecrets('Audio write failed: $e');
      }
      return null;
    }
    return '${callId}_audio/$name.wav';
  }

  void _retryClip(String name) {
    final clip = _clips.remove(name)!;
    clip.timer.cancel();
    final path = _writeClip(name, clip.bytes, clip.left);
    // Voicing records only immediate successes. Advertise deferred clips once the file exists.
    if (path != null && name.endsWith('_voice')) {
      append({'type': 'sentence_update', 'id': name.substring(0, name.length - 6), 'voice_wav': path});
    }
  }

  void _finishClips() {
    while (_clips.isNotEmpty) {
      _retryClip(_clips.keys.first);
    }
  }

  @override
  String? startRecording(int sampleRate) {
    if (_finished || _recording != null) return null;
    final w = _ops.recording(recordingFile, sampleRate);
    try {
      w.open();
    } catch (e) {
      audioError = redactSecrets('The recording could not be started: $e');
      return null;
    }
    _active.add(_activePath);
    _recording = w;
    return '$callId.wav';
  }

  /// A failed write ends the recording where it is; a trace row says where.
  @override
  void recordAudio(Uint8List pcm16) {
    final w = _recording;
    if (w == null) return;
    try {
      w.add(pcm16);
    } catch (e) {
      _recording = null;
      final error = redactSecrets('$e');
      audioError = 'The recording stopped: $error';
      append({'type': 'trace', 'event': 'recording', 'state': 'stopped', 'samples': w.bytes ~/ 2, 'error': error});
      try {
        w.close();
      } catch (_) {}
    }
  }

  /// Writes what is still pending and closes the recording, then the Markdown export and the
  /// History entry. With lines it could not write, the journal is not finished and has neither.
  @override
  void finish() {
    if (_finished) return;
    _finishClips();
    _retryTimer?.cancel();
    _retryTimer = null;
    _flush(live: false, syncDisk: true);
    try {
      _recording?.close();
    } catch (e) {
      audioError = redactSecrets('The recording could not be closed: $e');
    }
    _recording = null;
    _active.remove(_activePath);
    if (_pending.isNotEmpty || _needsDiskFlush) return;
    _finished = true;
    try {
      final call = CallRecord.read(file);
      writeExport(dir, call, ops: _ops);
      HistoryIndex(dir, ops: _ops).upsert(call.summary);
    } catch (e) {
      lastError = redactSecrets('Export failed: $e');
    }
  }
}

/// A call folded from its journal: the start and end rows, each sentence with all its updates
/// applied, and the trace rows.
class CallRecord {
  CallRecord(this.id, this.start, this.end, this.sentences, this.traces);

  factory CallRecord.read(File jsonl) {
    // Read as bytes: a line cut inside a character is not valid UTF-8, and must not hide the whole lines before it.
    final name = jsonl.uri.pathSegments.last, text = utf8.decode(jsonl.readAsBytesSync(), allowMalformed: true);
    return CallRecord.fold(name.substring(0, name.length - '.jsonl'.length), const LineSplitter().convert(text));
  }

  factory CallRecord.fold(String id, Iterable<String> lines) {
    Map<String, Object?> start = {};
    Map<String, Object?>? end;
    final sentences = <String, Map<String, Object?>>{};
    final traces = <Map<String, Object?>>[];
    for (final line in lines) {
      if (line.trim().isEmpty) continue;
      final Object? row;
      try {
        row = jsonDecode(line);
      } catch (_) {
        continue; // a line cut by a crash
      }
      if (row is! Map<String, Object?>) continue;
      switch (row['type']) {
        case 'session_start':
          start = row;
        case 'session_end':
          end = row;
        case 'sentence':
          sentences[row['id'].toString()] = Map.of(row)..remove('type');
        case 'sentence_update':
          sentences[row['id'].toString()]?.addAll(Map.of(row)..remove('type'));
        case 'speaker_rename':
          if (row case {'speaker_id': final String id, 'speaker_label': final String name}) {
            for (final s in sentences.values) {
              if (s['speaker_id'] == id) s['speaker_label'] = name;
            }
          }
        case 'trace':
          traces.add(row);
      }
    }
    final ordered = sentences.values.indexed.toList()..sort((a, b) {
      final x = a.$2['start_sample'], y = b.$2['start_sample'];
      final bySample = x is num ? (y is num ? x.compareTo(y) : -1) : (y is num ? 1 : 0);
      return bySample == 0 ? a.$1.compareTo(b.$1) : bySample;
    });
    return CallRecord(id, start, end, [for (final (_, row) in ordered) row], traces);
  }

  final String id;
  final Map<String, Object?> start;
  final Map<String, Object?>? end;
  final List<Map<String, Object?>> sentences;
  final List<Map<String, Object?>> traces;

  int get reconnects => traces.where((t) => t['event'] == 'connection' && t['state'] == 'closed').length;

  CallSummary get summary {
    final turns = sentences.map((s) => s['turn_id']).toSet().length;
    final title = sentences.isEmpty ? '' : sentences.first['heard_text'].toString();
    return CallSummary(
      id: id,
      startedAt: start['started_at']?.toString() ?? '',
      endedAt: end?['ended_at']?.toString(),
      mode: start['mode']?.toString() ?? '',
      sentences: sentences.length,
      turns: turns,
      durationMs: (end?['duration_ms'] as num?)?.toInt() ?? 0,
      title: title.length > 60 ? '${title.substring(0, 60)}...' : title,
    );
  }
}
