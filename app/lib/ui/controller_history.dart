import 'dart:io';
import 'dart:isolate';

import '../audio/mixer.dart';
import '../config/settings.dart';
import '../pipeline/language.dart';
import '../pipeline/session.dart';
import '../store/export.dart';
import '../store/files.dart';
import '../store/history.dart';
import '../store/journal.dart';
import '../store/retention.dart';

// Isolates do not share FileJournal's set of active writers. Check it here after enumeration
// and fold only the approved names. A call starting during either step can't enter the snapshot.
Future<List<CallSummary>> _listSaved(String path, String? skip) async {
  final ids = await Isolate.run(() => HistoryIndex(Directory(path)).journalIds());
  ids.removeWhere((id) => FileJournal.isActive(Directory(path), id));
  return Isolate.run(() => HistoryIndex(Directory(path)).list(skipCallId: skip, snapshot: ids));
}

String sentenceSearchText(Map<String, Object?> sentence) => [
  for (final field in ['heard_text', 'translated_text', 'speaker_label', 'speaker_id', 'detected_lang', 'lang'])
    if (sentence[field] != null) sentence[field],
].join('\n').toLowerCase();

Map<String, String> _searchText(String path, List<String> ids) {
  final index = HistoryIndex(Directory(path)), text = <String, String>{};
  for (final id in ids) {
    try {
      final call = index.load(id);
      if (call != null) text[id] = call.sentences.map(sentenceSearchText).join('\n');
    } catch (_) { /* A damaged or locked call can still match by title. */ }
  }
  return text;
}

const _historyBlocked = 'Stop the live call before replaying or deleting.';

class HistoryCoordinator {
  HistoryCoordinator({required this.history, required this.ops, required this.background, required this.mixer,
      required this.settings, required this.current, required this.busy, required this.redact,
      required this.onRetried, required this.onDeleted});

  final HistoryIndex history;
  final FileOps ops;
  final bool background;
  final MixerSink mixer;
  final AppSettings Function() settings;
  final Session? Function() current;
  final bool Function() busy;
  final String Function(Object?) redact;
  final void Function(String?) onRetried;
  final void Function() onDeleted;

  String? get activeSessionId {
    final s = current();
    return s != null && (s.running || s.status == SessionStatus.stopping) ? s.journal.callId : null;
  }

  /// Lines of the stopped call's journal that are not on disk, given up ones too: while any, the call is not saved.
  int get unsavedLines =>
      switch (current()?.journal) { final FileJournal j => j.pendingLines + j.droppedLines, _ => 0 };
  String get _notSaved => unsavedLines == 0 ? '' : 'This call is not saved: $unsavedLines lines are not on disk. ';

  /// What the stopped call could not write: its journal, and apart from that its recording or a voice.
  String? problems(FileJournal j) {
    final issues = [j.lastError, j.audioError].nonNulls.join(' ');
    return issues.isEmpty ? null : redact('$_notSaved$issues');
  }

  /// Tries once more to write the stopped call's waiting lines, at Start and when History opens; true when none wait.
  bool saveLast() {
    final j = current()?.journal;
    if (j is! FileJournal || j.pendingLines == 0 || busy()) return true;
    j.finish();
    onRetried(problems(j));
    return j.pendingLines == 0;
  }

  Future<int> readRecordingStorageBytes() => background
      ? recordingBytesAsync(history.dir) : Future.value(recordingBytes(history.dir));

  void deleteCall(String id) {
    if (activeSessionId != null) throw StateError(_historyBlocked);
    final last = current()?.journal.callId == id;
    if (last && busy()) return;
    history.delete(id);
    if (last) onDeleted(); // A failed deletion must keep the waiting journal rows and warning.
  }

  void pruneAudio(DateTime now) {
    final dir = history.dir, id = current()?.journal.callId;
    if (background) {
      pruneRecordingsAsync(dir, now: now, keepNewest: true, activeSessionId: id).ignore();
    } else {
      pruneRecordings(dir, now: now, keepNewest: true, activeSessionId: id, ops: ops);
    }
  }

  List<CallSummary> listCalls() {
    saveLast();
    return history.list(skipCallId: activeSessionId);
  }

  Future<List<CallSummary>> listCallsAsync() async {
    if (!background) return listCalls();
    saveLast();
    return _listSaved(history.dir.path, activeSessionId);
  }

  CallRecord? loadCall(String id) => id == activeSessionId ? null : history.load(id);

  /// Writes the call's Markdown export again from its journal; returns the file.
  File? exportCall(String id) {
    if (activeSessionId != null) throw StateError(_historyBlocked);
    final call = history.load(id);
    return call == null ? null : writeExport(history.dir, call, ops: ops);
  }

  /// Plays a saved WAV of a call on the ear of [lane]; returns why it could not, or null.
  String? replay(String relativeWav, Lang lane) {
    if (activeSessionId != null) return _historyBlocked;
    final file = File(history.audioPath(relativeWav));
    if (!file.existsSync()) return 'The audio file is gone.';
    return _replayWith(() => mixer.playWav(file.readAsBytesSync(), lane));
  }

  /// Plays what was heard for sentence [s] of [call]: its clip of the call's recording, or its own
  /// WAV in calls from before the recording. Null when the call has neither.
  String? Function()? heardReplay(CallRecord call, Map<String, Object?> s) {
    final (recording, from, to) = (call.start['recording'], s['start_sample'], s['end_sample']);
    final lane = langFromCode(s['lang']?.toString()) ?? Lang.en;
    if (from is int) {
      for (final row in call.traces) {
        if (row case {'event': 'recording', 'state': 'stopped', 'samples': final int cutoff} when from >= cutoff) {
          return null;
        }
      }
    }
    if (recording is String && from is int && to is int) {
      return () {
        if (activeSessionId != null) return _historyBlocked;
        final file = File(history.audioPath(recording));
        final clip = file.existsSync() ? readWavSlice(file, from, to) : null;
        if (clip == null) return 'The recording is gone.';
        if (clip.pcm16.isEmpty) return 'Not recorded.';
        return _replayWith(() => mixer.playPcm(clip.pcm16, clip.sampleRate, lane));
      };
    }
    final wav = s['source_wav'];
    return wav is String ? () => replay(wav, lane) : null;
  }

  String? _replayWith(bool Function() play) {
    final s = settings();
    if (!mixer.isOpen && !mixer.open(deviceId: s.outputDeviceId, split: s.earSplit)) {
      return redact(mixer.lastError ?? 'The audio output could not be opened.');
    }
    return play() ? null : 'The audio could not be played.';
  }

  /// Ends a replay and frees the output.
  void stopReplay() {
    if (activeSessionId != null) return;
    mixer.close();
  }

  Future<CallRecord?> readSavedCall(String id) async {
    final dir = history.dir;
    if (id == activeSessionId || FileJournal.isActive(dir, id)) return null;
    if (!background) return loadCall(id);
    final path = dir.path;
    return Isolate.run(() => HistoryIndex(Directory(path)).load(id));
  }

  Future<Map<String, String>> searchTextFor(Iterable<CallSummary> calls) async {
    final dir = history.dir;
    final ids = [for (final c in calls) if (c.id != activeSessionId && !FileJournal.isActive(dir, c.id)) c.id];
    final path = dir.path;
    if (!background) return _searchText(path, ids);
    return Isolate.run(() => _searchText(path, ids));
  }
}
