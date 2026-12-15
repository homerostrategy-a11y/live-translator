import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../pipeline/language.dart';
import '../pipeline/turns.dart';
import '../store/export.dart';
import '../store/history.dart';
import '../store/journal.dart';
import 'controller.dart';
import 'home_controls.dart' show clockText;
import 'theme.dart';
import 'turn_presentation.dart';

void _say(BuildContext context, String text) =>
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

String _when(String iso) {
  final t = DateTime.tryParse(iso);
  if (t == null) return '';
  String two(int v) => v.toString().padLeft(2, '0');
  return '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
}

class _Search extends StatelessWidget {
  const _Search(this.fieldKey, this.hint, this.onChanged, {this.input});
  final String fieldKey, hint;
  final ValueChanged<String> onChanged;
  final TextEditingController? input;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
    child: TextField(key: ValueKey(fieldKey), controller: input, maxLines: 1,
        autocorrect: false, enableSuggestions: false, textInputAction: TextInputAction.search,
        decoration: InputDecoration(prefixIcon: const Icon(Icons.search, size: 20), hintText: hint, isDense: true,
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(12))),
        onChanged: onChanged),
  );
}

/// Ignore routine transcript updates. Only a change in access needs to rebuild these pages.
abstract class _HistoryState<T extends StatefulWidget> extends State<T> {
  AppController get controller;
  late bool active;
  String query = '';

  @override
  void initState() {
    super.initState();
    active = controller.isCallActive;
    controller.addListener(_watch);
  }

  void _watch() {
    if (active == controller.isCallActive) return;
    setState(() => active = controller.isCallActive);
    accessChanged();
  }

  void accessChanged() {}

  @override
  void dispose() {
    controller.removeListener(_watch);
    super.dispose();
  }

  Widget body(Widget search, Widget list) => SafeArea(top: false, child: LayoutBuilder(builder: (context, box) {
    // Keep the search field and results reachable with a landscape keyboard or enlarged text.
    return Column(children: [
      ConstrainedBox(constraints: BoxConstraints(maxHeight: box.maxHeight * .65),
        child: SingleChildScrollView(primary: false, reverse: true, child: Column(children: [
          if (active) Container(width: double.infinity, color: AppTheme.of(context).surfaceAlt,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
              child: Text('Live call active — History is read-only',
                  style: TextStyle(fontSize: 12, color: AppTheme.of(context).accentWarn))),
          search,
        ]))),
      Expanded(child: list),
    ]);
  }));
}

class HistoryView extends StatefulWidget {
  const HistoryView({super.key, required this.controller});
  final AppController controller;

  @override
  State<HistoryView> createState() => _HistoryViewState();
}

class _HistoryViewState extends _HistoryState<HistoryView> {
  @override
  AppController get controller => widget.controller;
  List<CallSummary>? _calls;
  String? _problem;
  final _text = <String, String>{};
  bool _searching = false;
  int _request = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
  }

  @override
  void accessChanged() => unawaited(_refresh());

  Future<void> _refresh() async {
    final request = ++_request;
    try {
      final calls = await controller.listCallsAsync();
      if (!mounted || request != _request) return;
      final keep = calls.map((c) => c.id).toSet();
      _text.removeWhere((id, _) => !keep.contains(id));
      setState(() {
        _calls = calls;
        _problem = null;
      });
      unawaited(_search());
    } catch (_) {
      if (mounted && request == _request) setState(() => _problem = 'History could not be read.');
    }
  }

  bool get _searchTranscripts => query.length >= 2 || query.runes.any((r) => isHan(r) || isHangul(r));

  Future<void> _search() async {
    if (_searching || _calls == null || !_searchTranscripts) return;
    final missing = _calls!.where((c) => !_text.containsKey(c.id)).toList();
    if (missing.isEmpty) return;
    final request = _request;
    setState(() => _searching = true);
    try {
      final text = await controller.searchTextFor(missing);
      if (mounted && request == _request) _text.addAll(text);
    } catch (_) {
      if (mounted) _say(context, 'Some transcripts could not be searched.');
    } finally {
      if (mounted) {
        setState(() => _searching = false);
        if (request != _request) unawaited(_search());
      }
    }
  }

  Future<void> _openCall(CallSummary call) async {
    FocusScope.of(context).unfocus();
    await Navigator.of(context)
        .push(MaterialPageRoute<void>(builder: (_) => CallView(controller: controller, summary: call)));
    if (mounted) unawaited(_refresh());
  }

  @override
  Widget build(BuildContext context) {
    final skin = AppTheme.of(context);
    final deep = _searchTranscripts;
    final calls = _calls?.where((c) =>
        '${c.title}\n${c.mode}\n${c.startedAt}\n${_when(c.startedAt)}'.toLowerCase().contains(query) ||
        deep && (_text[c.id]?.contains(query) ?? false)).toList();
    return Scaffold(
      backgroundColor: skin.bg,
      appBar: AppBar(title: const Text('History')),
      body: body(_Search('history-search', 'Search calls, text or speaker', (value) {
        setState(() => query = value.trim().toLowerCase());
        unawaited(_search());
      }), _problem != null ? Center(child: Text(_problem!)) :
          calls == null ? const Center(child: CircularProgressIndicator()) :
          calls.isEmpty ? Center(child: Text(_calls!.isEmpty ? 'No calls yet.' :
              deep && _searching ? 'Searching transcripts…' : 'No matching calls.',
              style: TextStyle(color: skin.textSecondary))) :
          ListView.separated(
            padding: const EdgeInsets.all(12), itemCount: calls.length,
            separatorBuilder: (_, _) => const SizedBox(height: 6),
            itemBuilder: (context, i) {
              final c = calls[i];
              final notes = [
                _when(c.startedAt), '${c.sentences} sentences', clockText(c.durationMs),
                if (c.mode == 'offline_demo') 'demo',
                if (c.endedAt == null) 'not stopped',
              ];
              return Card(margin: EdgeInsets.zero, clipBehavior: Clip.antiAlias, child: ListTile(
                leading: Icon(Icons.history, color: skin.accentYou),
                title: Text(c.title.isEmpty ? '(no speech)' : c.title,
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: skin.textPrimary)),
                subtitle: Text(notes.join(' · '), style: TextStyle(color: skin.textSecondary)),
                onTap: () => unawaited(_openCall(c)),
              ));
            },
          )),
    );
  }
}

String _stats(CallRecord call) {
  final summary = call.summary;
  final speakers = call.sentences.map((s) => s['speaker_id'] ?? s['speaker_label']).nonNulls.toSet().length;
  final warnings = call.sentences.where((s) => s['figures'] != null && figureMark(s) == 'Figures differ').length;
  final reconnects = (call.end?['reconnects'] as num?)?.toInt() ?? call.reconnects;
  String count(int n, String unit) => '$n $unit${n == 1 ? '' : 's'}';
  return [
    call.end?['duration_ms'] == null ? 'Duration unknown' : clockText(summary.durationMs),
    count(summary.sentences, 'sentence'), count(summary.turns, 'turn'),
    if (speakers > 0) count(speakers, 'speaker'),
    if (warnings > 0) count(warnings, 'figure warning'),
    if (reconnects > 0) count(reconnects, 'reconnect'),
    if (call.end?['cost_cny'] case final cost?) '¥$cost',
  ].join(' · ');
}

class CallView extends StatefulWidget {
  const CallView({super.key, required this.controller, required this.summary});
  final AppController controller;
  final CallSummary summary;

  @override
  State<CallView> createState() => _CallViewState();
}

class _CallViewState extends _HistoryState<CallView> {
  @override
  AppController get controller => widget.controller;
  CallSummary get summary => widget.summary;
  final _filter = TextEditingController();
  CallRecord? _call;
  String? _problem;
  late final _header = _stats(_call!);
  late final _text = _call!.sentences.map(sentenceSearchText).toList();

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final call = active ? await controller.readSavedCall(summary.id) : controller.loadCall(summary.id);
      if (!mounted) return;
      _call = call;
      if (call == null) _problem = 'The journal is gone.';
    } catch (_) {
      _problem = 'The journal could not be read.';
    }
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    if (!controller.isCallActive) controller.stopReplay();
    _filter.dispose();
    super.dispose();
  }

  void _play(BuildContext context, String? Function() play) {
    final problem = play();
    if (problem != null) _say(context, problem);
  }

  Future<void> _delete(BuildContext context) async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete this call?'),
        content: const Text('Its journal, export and saved audio are removed.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Delete')),
        ],
      ),
    );
    if (yes != true || !context.mounted) return;
    try {
      controller.deleteCall(summary.id);
    } catch (e) {
      _say(context, controller.redact('The call could not be deleted: $e'));
      return;
    }
    Navigator.of(context).pop();
  }

  Future<void> _copy(CallRecord call) async {
    try {
      await Clipboard.setData(ClipboardData(text: renderMarkdown(call)));
      if (mounted) _say(context, 'Transcript copied.');
    } catch (_) {
      if (mounted) _say(context, 'Could not copy the transcript.');
    }
  }

  void _export(BuildContext context) {
    try {
      final file = controller.exportCall(summary.id);
      _say(context, file == null ? 'The journal is gone.' : 'Saved ${file.path}');
    } catch (e) {
      _say(context, controller.redact('The export could not be written: $e'));
    }
  }

  @override
  Widget build(BuildContext context) {
    final call = _call, skin = AppTheme.of(context);
    final rows = call == null ? const <Map<String, Object?>>[] : query.isEmpty ? call.sentences :
        [for (final (i, s) in call.sentences.indexed) if (_text[i].contains(query)) s];
    return Scaffold(
      appBar: AppBar(
        title: Text(_when(summary.startedAt), maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(key: const ValueKey('copy-transcript'), tooltip: 'Copy transcript',
              icon: const Icon(Icons.copy_all_outlined), onPressed: call == null ? null : () => unawaited(_copy(call))),
          IconButton(tooltip: 'Export Markdown', icon: const Icon(Icons.description_outlined),
              onPressed: active ? null : () => _export(context)),
          IconButton(tooltip: 'Delete call', icon: const Icon(Icons.delete_outline),
              onPressed: active ? null : () => unawaited(_delete(context))),
        ],
      ),
      body: body(Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (call != null) Padding(padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 3),
            child: Text(_header, key: const ValueKey('call-stats'),
                style: TextStyle(color: skin.textSecondary, fontSize: 12, fontWeight: FontWeight.w600))),
        _Search('call-search', 'Search text or speaker',
            (v) => setState(() => query = v.trim().toLowerCase()), input: _filter),
      ]), call == null ? Center(child: _problem == null ? const CircularProgressIndicator() : Text(_problem!)) :
          rows.isEmpty ? Center(child: Text(query.isEmpty ? 'No sentences in this call.' : 'No matching sentences.')) :
          ListView.builder(
            padding: const EdgeInsets.all(12), itemCount: rows.length,
            itemBuilder: (context, i) => _card(context, call, rows[i]),
          )),
    );
  }

  Widget _card(BuildContext context, CallRecord call, Map<String, Object?> s) {
    final theme = Theme.of(context), skin = AppTheme.of(context);
    final lang = langFromCode(s['lang']?.toString()) ?? Lang.en;
    final figure = figureMark(s);
    final marks = [
      if (s['overlap'] == true) TurnMark.overlap,
      if (s['state'] == SentenceState.textOnly.code) TurnMark.textOnly,
      if (s['reason'] == 'stt_failed') TurnMark.transcriptionFailed,
      if (s['state'] == SentenceState.notTranslated.code) TurnMark.notTranslated,
      if (s['translation_broken'] == true) TurnMark.cut,
      if (figure == TurnMark.figures.label) TurnMark.figures,
      if (figure == TurnMark.pending.label) TurnMark.pending,
      if (s['detected_lang'] == 'ko') TurnMark.korean,
      if (s['reheard'] == true) TurnMark.reheard,
    ];
    final heard = controller.heardReplay(call, s);
    final accent = lang == Lang.en ? skin.accentYou : skin.accentThem;
    final heading = s['speaker_label'] == null ? 'Speaker ${lang.speaker}' : lang.code.toUpperCase();
    return Card(color: skin.paneHeardBg, child: Padding(
      padding: const EdgeInsets.fromLTRB(14, 10, 8, 6),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Wrap(spacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
          if (s['speaker_label'] case final String name)
            SpeakerChip(name, tooltip: 'Filter by speaker', onTap: () {
              _filter.text = '${s['speaker_id'] ?? name}';
              setState(() => query = _filter.text.toLowerCase());
            }),
          Text(heading, style: theme.textTheme.labelMedium?.copyWith(color: accent)),
          for (final mark in marks) mark.tag,
        ]),
        const SizedBox(height: 4),
        Text('${s['heard_text'] ?? ''}', style: theme.textTheme.bodyLarge?.copyWith(color: skin.textSecondary)),
        if (s['translated_text'] != null)
          Text('${s['translated_text']}', style: theme.textTheme.titleMedium?.copyWith(color: skin.textPrimary)),
        Wrap(crossAxisAlignment: WrapCrossAlignment.center, children: [
          if (heard != null)
            TextButton.icon(style: TextButton.styleFrom(foregroundColor: accent),
                onPressed: active ? null : () => _play(context, heard),
                icon: const Icon(Icons.hearing), label: const Text('Heard')),
          if (s['voice_wav'] != null)
            TextButton.icon(style: TextButton.styleFrom(foregroundColor: accent),
                onPressed: active ? null : () => _play(context,
                    () => controller.replay('${s['voice_wav']}', lang.other)),
                icon: const Icon(Icons.record_voice_over_outlined), label: const Text('Voice')),
        ]),
      ]),
    ));
  }
}
