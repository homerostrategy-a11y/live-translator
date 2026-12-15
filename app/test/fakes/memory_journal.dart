import 'dart:convert';
import 'dart:typed_data';

import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/store/journal.dart';

/// A journal in memory. A row after `finish` fails the test, and every row must survive a JSON
/// round trip as the file journal's would.
class MemoryJournal implements Journal {
  final List<Map<String, Object?>> rows = [];

  /// Saved WAVs by name, as byte counts (the audio itself is not kept).
  final Map<String, int> wavBytes = {};

  /// Bytes of the call's recording; null when it was not started.
  int? recorded;
  bool finished = false;

  @override
  String get callId => 'session_test';

  @override
  void append(Map<String, Object?> event) {
    if (finished) throw StateError('journal row after finish: $event');
    rows.add(jsonDecode(jsonEncode(event)) as Map<String, Object?>);
  }

  @override
  String? saveWav(String name, Uint8List pcm16, int sampleRate) {
    if (finished) throw StateError('WAV after finish: $name');
    wavBytes[name] = pcm16.length;
    return '${callId}_audio/$name.wav';
  }

  @override
  String? startRecording(int sampleRate) {
    if (finished || recorded != null) throw StateError('recording started twice or after finish');
    recorded = 0;
    return '$callId.wav';
  }

  @override
  void recordAudio(Uint8List pcm16) {
    if (finished || recorded == null) throw StateError('recorded audio outside the recording');
    recorded = recorded! + pcm16.length;
  }

  @override
  void finish() => finished = true;

  CallRecord get record => CallRecord.fold(callId, rows.map(jsonEncode));

  Iterable<Map<String, Object?>> traces(String event) =>
      rows.where((r) => r['type'] == 'trace' && r['event'] == event);
}
