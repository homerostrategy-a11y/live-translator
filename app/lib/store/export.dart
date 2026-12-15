import 'dart:io';

import '../pipeline/turns.dart';
import 'files.dart';
import 'journal.dart';

String _cell(Object? v) => (v ?? '').toString().replaceAll('|', '/').replaceAll(RegExp(r'\s*\n\s*'), ' ').trim();

String _clock(Object? iso) {
  final t = DateTime.tryParse(iso?.toString() ?? '');
  if (t == null) return '';
  String two(int v) => v.toString().padLeft(2, '0');
  return '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
}

/// The Markdown export of a call, rendered from its journal only.
String renderMarkdown(CallRecord call) {
  final counts = <String, int>{};
  for (final s in call.sentences) {
    final state = s['state']?.toString() ?? 'unfinished';
    counts[state] = (counts[state] ?? 0) + 1;
  }
  final duration = ((call.end?['duration_ms'] as num?)?.toInt() ?? 0) ~/ 1000;
  final cards = call.sentences.map((s) => s['turn_id']).toSet().length;
  final b = StringBuffer()
    ..writeln('# Live Translator 2 call')
    ..writeln()
    ..writeln('- Call: ${call.id}')
    ..writeln('- Started: ${_cell(call.start['started_at'])}')
    ..writeln('- Ended: ${call.end == null ? 'not stopped (the journal ends early)' : _cell(call.end!['ended_at'])}')
    ..writeln('- Mode: ${_cell(call.start['mode'])}, build ${_cell(call.start['build'])}')
    ..writeln('- Duration: ${duration ~/ 60} min ${duration % 60} s')
    ..writeln('- Sentences: ${call.sentences.length} in $cards cards '
        '(${counts.entries.map((e) => '${e.key.replaceAll('_', ' ')} ${e.value}').join(', ')})')
    ..writeln('- Reconnects: ${call.reconnects}')
    ..writeln()
    ..writeln('| Card | Time | Speaker | Heard | Translation | Status | Text ms | Voice ms |')
    ..writeln('|---|---|---|---|---|---|---|---|');
  for (final s in call.sentences) {
    final label = _cell(s['speaker_label']);
    final speaker = label.isNotEmpty ? "$label (${s['lang'] == 'zh' || s['speaker'] == 2 ? 'ZH' : 'EN'})" :
        s['speaker'] == 2 ? 'Speaker 2 (ZH)' : 'Speaker 1 (EN)';
    final state = s['state']?.toString() ?? 'unfinished';
    final notes = [
      state.replaceAll('_', ' '),
      if (s['reason'] != null) '(${_cell(s['reason']).replaceAll('_', ' ')})',
      if (s['translation_broken'] == true && s['reason'] != 'translation_broken') '(translation broken)',
      if (s['reheard'] == true) 're-heard',
      if (s['overlap'] == true) '2+ voices',
      ?figureMark(s),
    ].join(' ');
    b.writeln('| ${_cell(s['turn_id'])} | ${_clock(s['timestamp'])} | $speaker | ${_cell(s['heard_text'])} | '
        '${_cell(s['translated_text'])} | $notes | ${_cell(s['first_text_ms'])} | '
        '${_cell(s['first_audio_mixer_ms'])} |');
  }
  return b.toString();
}

/// Writes `<call id>.md` next to the journal and returns it.
File writeExport(Directory dir, CallRecord call, {FileOps? ops}) {
  final target = File(joinPath(dir.path, '${call.id}.md'));
  (ops ?? FileOps()).writeTextAtomic(target, renderMarkdown(call));
  return target;
}
