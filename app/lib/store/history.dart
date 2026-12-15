import 'dart:convert';
import 'dart:io';

import 'files.dart';
import 'journal.dart';

/// One call in the History list.
class CallSummary {
  const CallSummary({
    required this.id,
    required this.startedAt,
    required this.endedAt,
    required this.mode,
    required this.sentences,
    required this.turns,
    required this.durationMs,
    required this.title,
  });

  factory CallSummary.fromJson(Map<String, Object?> j) => CallSummary(
        id: j['id'].toString(),
        startedAt: j['started_at']?.toString() ?? '',
        endedAt: j['ended_at']?.toString(),
        mode: j['mode']?.toString() ?? '',
        sentences: (j['sentences'] as num?)?.toInt() ?? 0,
        turns: (j['turns'] as num?)?.toInt() ?? 0,
        durationMs: (j['duration_ms'] as num?)?.toInt() ?? 0,
        title: j['title']?.toString() ?? '',
      );

  final String id;
  final String startedAt;

  /// Null for a call that never reached Stop (the app was closed or crashed).
  final String? endedAt;
  final String mode;
  final int sentences;
  final int turns;
  final int durationMs;
  final String title;

  Map<String, Object?> toJson() => {
        'id': id,
        'started_at': startedAt,
        'ended_at': endedAt,
        'mode': mode,
        'sentences': sentences,
        'turns': turns,
        'duration_ms': durationMs,
        'title': title,
      };
}

/// `history.json` next to the journals: a small index derived from them. A journal missing from
/// the index (a call that never reached Stop) is folded in when the list is read.
class HistoryIndex {
  HistoryIndex(this.dir, {FileOps? ops}) : _ops = ops ?? FileOps();

  final Directory dir;
  final FileOps _ops;

  File get file => File(joinPath(dir.path, 'history.json'));

  List<CallSummary> _read({bool deleting = false}) {
    try {
      if (!file.existsSync()) return [];
      final raw = jsonDecode(file.readAsStringSync());
      final calls = raw is Map<String, Object?> ? raw['calls'] : null;
      if (calls is List<Object?>) {
        return [
          for (final c in calls)
            if (c is Map<String, Object?>) CallSummary.fromJson(c),
        ];
      }
    } on FileSystemException {
      if (deleting) rethrow;
    } catch (_) {}
    return [];
  }

  void _write(List<CallSummary> calls) {
    final json = const JsonEncoder.withIndent('  ').convert({
      'version': 1,
      'calls': [for (final c in calls) c.toJson()],
    });
    _ops.writeTextAtomic(file, '$json\n');
  }

  /// Enumerating filenames reads no journal. Check the writer set after this snapshot, before folding.
  List<String> journalIds() {
    final ids = <String>[];
    if (!dir.existsSync()) return ids;
    for (final e in dir.listSync(followLinks: false)) {
      final name = e.uri.pathSegments.last;
      if (e is File && name.startsWith('session_') && name.endsWith('.jsonl')) {
        ids.add(name.substring(0, name.length - 6));
      }
    }
    return ids;
  }

  /// All calls, newest first. Background snapshots must never write back an outdated index.
  List<CallSummary> list({String? skipCallId, List<String>? snapshot}) {
    final known = {for (final c in _read()) c.id: c};
    final onDisk = (snapshot ?? journalIds()).toSet();
    var changed = known.keys.any((id) => !onDisk.contains(id));
    var readOnly = snapshot != null || skipCallId != null;
    final calls = <CallSummary>[];
    for (final id in onDisk) {
      if (id == skipCallId || FileJournal.isActive(dir, id)) {
        readOnly = true;
        continue;
      }
      try {
        calls.add(known[id] ?? CallRecord.read(File(joinPath(dir.path, '$id.jsonl'))).summary);
        changed |= !known.containsKey(id);
      } catch (_) {} // a journal that cannot be read now (locked): not listed, not indexed, read again next time
    }
    calls.sort((a, b) => b.id.compareTo(a.id));
    if (changed && !readOnly) {
      try {
        _write(calls);
      } catch (_) {}
    }
    return calls;
  }

  void upsert(CallSummary summary) {
    final calls = _read()..removeWhere((c) => c.id == summary.id);
    calls
      ..add(summary)
      ..sort((a, b) => b.id.compareTo(a.id));
    _write(calls);
  }

  CallRecord? load(String id) {
    if (FileJournal.isActive(dir, id)) return null;
    final f = File(joinPath(dir.path, '$id.jsonl'));
    return f.existsSync() ? CallRecord.read(f) : null;
  }

  /// Absolute path of a WAV named in the journal (`<id>.wav`, `<id>_audio/<name>.wav`).
  String audioPath(String relative) => joinPath(dir.path, relative.replaceAll('/', Platform.pathSeparator));

  /// Commit the index first. If a later removal fails, the journal remains recoverable by list().
  void delete(String id) {
    if (FileJournal.isActive(dir, id)) throw StateError('The call is still active.');
    _write(_read(deleting: true)..removeWhere((c) => c.id == id));
    _ops.delete(File(joinPath(dir.path, '$id.md')));
    _ops.delete(File(joinPath(dir.path, '$id.wav')));
    _ops.delete(Directory(joinPath(dir.path, '${id}_audio')));
    _ops.delete(File(joinPath(dir.path, '$id.jsonl')));
  }
}
