import 'dart:io';
import 'dart:isolate';

import 'files.dart';
import 'journal.dart';

typedef _Audio = ({File file, int bytes, DateTime modified, String id});

/// Only audio owned by the recorder is eligible. Never follow links or recursively delete an audio directory.
List<_Audio> _recordings(Directory root, [Map<Directory, String>? folders]) {
  final files = <_Audio>[];
  void add(File file, String id) {
    try {
      final stat = file.statSync();
      if (stat.type != FileSystemEntityType.file) return;
      files.add((file: file, bytes: stat.size, modified: stat.modified, id: id));
    } on FileSystemException { /* A single busy clip must not hide the rest of the recordings. */ }
  }
  void addClips(Directory dir, String id) {
    try {
      for (final entry in dir.listSync(followLinks: false)) {
        if (entry is File && entry.path.endsWith('.wav')) add(entry, id);
        if (entry is Directory) addClips(entry, id);
      }
      folders?[dir] = id; // Children first, so their empty parent can also be removed.
    } on FileSystemException { /* Other sessions can still be pruned. */ }
  }
  try {
    if (!root.existsSync()) return files;
    for (final entry in root.listSync(followLinks: false)) {
      final name = entry.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (!name.startsWith('session_')) continue;
      if (entry is File && name.endsWith('.wav')) add(entry, name.substring(0, name.length - 4));
      if (entry is Directory && name.endsWith('_audio')) addClips(entry, name.substring(0, name.length - 6));
    }
  } on FileSystemException { /* The storage may be temporarily unavailable. */ }
  return files;
}

int recordingBytes(Directory dir) => _recordings(dir).fold(0, (n, f) => n + f.bytes);
Future<int> recordingBytesAsync(Directory dir) {
  final path = dir.path;
  return Isolate.run(() => recordingBytes(Directory(path)));
}
Future<void> pruneRecordingsAsync(Directory dir, {DateTime? now, int maxBytes = 1500 * 1024 * 1024,
    bool keepNewest = false, Duration maxAge = const Duration(days: 14), String? activeSessionId}) {
  final path = dir.path;
  return Isolate.run(() => pruneRecordings(Directory(path), now: now, maxBytes: maxBytes,
      keepNewest: keepNewest, maxAge: maxAge, activeSessionId: activeSessionId));
}

/// Prune by recording age first, then by total bytes, oldest first. A locked file can be retried at the next Stop.
void pruneRecordings(Directory sessionsDir, {DateTime? now, int maxBytes = 1500 * 1024 * 1024, bool keepNewest = false,
    Duration maxAge = const Duration(days: 14), FileOps? ops, String? activeSessionId}) {
  final folders = <Directory, String>{}, files = _recordings(sessionsDir, folders);
  final cutoff = (now ?? DateTime.now()).subtract(maxAge), disk = ops ?? FileOps();
  bool active(String id) => id == activeSessionId || FileJournal.isActive(sessionsDir, id);
  files.sort((a, b) => a.modified.isAtSameMomentAs(b.modified)
      ? a.file.path.compareTo(b.file.path) : a.modified.compareTo(b.modified));
  var bytes = files.fold<int>(0, (n, f) => n + f.bytes);
  final newestId = keepNewest && maxBytes > 0
      ? files.reversed.where((f) => !f.modified.isBefore(cutoff) && !active(f.id)).firstOrNull?.id : null;
  for (final f in files) {
    if (!f.modified.isBefore(cutoff) && bytes <= maxBytes) break;
    if (active(f.id) || (f.id == newestId && !f.modified.isBefore(cutoff))) continue;
    try {
      disk.delete(f.file);
      bytes -= f.bytes;
    } on FileSystemException { continue; }
  }
  for (final MapEntry(key: folder, value: id) in folders.entries) {
    if (active(id)) continue;
    try {
      if (folder.listSync(followLinks: false).isEmpty) folder.deleteSync();
    } on FileSystemException { continue; }
  }
}
