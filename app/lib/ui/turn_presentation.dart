import 'dart:async';

import 'package:flutter/material.dart';

import '../pipeline/language.dart';
import '../pipeline/session.dart';
import '../pipeline/turns.dart';
import 'theme.dart';

const figuresWarning = '数字可能有误 · Figures differ';

/// Labels for the same sentence states, with bilingual warnings for the partner.
enum TurnMark {
  textOnly('text only'),
  transcriptionFailed('Could not transcribe speech', '未能转录 · Could not transcribe speech'),
  notTranslated('not translated', '未能翻译 · not translated'),
  cut('translation cut', '译文不完整 · translation cut'),
  figures('Figures differ', figuresWarning),
  pending('figures pending'),
  overlap('2+ voices'),
  korean('한국어'),
  reheard('re-heard');

  const TurnMark(this.label, [this.partnerWarning]);
  final String label;
  final String? partnerWarning;
  Tag get tag => Tag(label, warning: partnerWarning != null);
}

extension TurnPresentation on Turn {
  bool get awaitingTranslation => sentences.any((s) => s.translation == null && !s.state.isFinal);
  bool get figuresDiffer => sentences.any((s) => s.figures?.differ ?? false);

  Iterable<TurnMark> get marks => [
    if (hasOverlap) TurnMark.overlap,
    if (sentences.any((s) => s.state == SentenceState.textOnly)) TurnMark.textOnly,
    if (sentences.any((s) => s.reason == 'stt_failed')) TurnMark.transcriptionFailed,
    if (sentences.any((s) => s.state == SentenceState.notTranslated)) TurnMark.notTranslated,
    if (sentences.any((s) => s.translationBroken)) TurnMark.cut,
    if (figuresDiffer) TurnMark.figures,
    if (sentences.any((s) => s.figures == null && s.hasFigures)) TurnMark.pending,
    if (sentences.any((s) => s.detectedLang == 'ko')) TurnMark.korean,
    if (sentences.any((s) => s.reheard)) TurnMark.reheard,
  ];

  List<Tag> get tags => [for (final mark in marks) mark.tag];

  TextSpan heardSpan(String? partial, Color partialColor) => TextSpan(text: heard, children: [
    if (partial != null) TextSpan(text: '${lang == Lang.zh ? '' : ' '}$partial',
        style: TextStyle(fontStyle: FontStyle.italic, color: partialColor)),
  ]);
}

String pausedHint(Session? session) => session?.recordingActive == true
    ? 'Translation paused · audio still recorded' : 'Translation paused · recording off';

/// Keep the reason and the consequences readable without hovering. Offline Demo incurs no service charges.
Widget pausedNotice(String reason, Session? session, Color color) {
  final recording = session?.recordingActive == true && session?.running == true;
  final billed = session?.mode == 'live' && session?.running == true;
  final detail = [recording ? 'Audio still recorded' : 'Local recording off', if (billed) 'billing may continue'];
  final style = TextStyle(fontSize: 11, color: color, fontWeight: FontWeight.w600);
  return Tooltip(message: pausedHint(session), child: Wrap(spacing: 8, children: [
    Text(reason, style: style), Text(detail.join(' · '), style: style),
  ]));
}

class SpeakerChip extends StatelessWidget {
  const SpeakerChip(this.label, {super.key, required this.tooltip, this.onTap});
  final String label, tooltip;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final accent = AppTheme.of(context).accentPrimary;
    final radius = BorderRadius.circular(14);
    return Semantics(label: label, hint: onTap == null ? null : tooltip, button: onTap != null,
      container: true, excludeSemantics: true, onTap: onTap,
      child: Tooltip(message: tooltip, child: Material(color: accent.withValues(alpha: .12), borderRadius: radius,
        child: InkWell(onTap: onTap, borderRadius: radius, child: Container(
          constraints: const BoxConstraints(minHeight: 44, minWidth: 44),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          child: Center(widthFactor: 1, heightFactor: 1,
            child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: accent))),
        )),
      )),
    );
  }
}

class TurnSpeaker extends StatelessWidget {
  const TurnSpeaker(this.turn, this.session, {super.key});
  final Turn turn;
  final Session? session;

  Future<void> _rename(BuildContext context, Session call, String id) async {
    var name = turn.speakerLabel!;
    final result = await showDialog<String>(context: context, builder: (ctx) => AlertDialog(
      scrollable: true, title: const Text('Rename speaker'),
      content: TextFormField(autofocus: true, initialValue: name, maxLength: 32,
          decoration: const InputDecoration(labelText: 'Speaker name'),
          onChanged: (value) => name = value, onFieldSubmitted: (value) => Navigator.pop(ctx, value)),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
        FilledButton(onPressed: () => Navigator.pop(ctx, name), child: const Text('Save')),
      ],
    ));
    if (result != null && call.running) call.renameSpeaker(id, result);
  }

  @override
  Widget build(BuildContext context) {
    final call = session, id = turn.speakerId, label = turn.speakerLabel!;
    if (call == null || !call.running || id == null) return SpeakerChip(label, tooltip: label);
    return SpeakerChip(label, tooltip: 'Rename speaker', onTap: () => unawaited(_rename(context, call, id)));
  }
}

/// A streamed clause is readable immediately, with its pending indicator until the translation is complete.
class TurnText extends StatelessWidget {
  const TurnText({super.key, this.turn, this.partial, this.joined = false, this.showHeard = true,
      required this.fontScale, this.translationSize = 18, this.weight = FontWeight.w700});
  final Turn? turn;
  final String? partial;
  final bool joined, showHeard;
  final double fontScale, translationSize;
  final FontWeight weight;

  @override
  Widget build(BuildContext context) {
    final skin = AppTheme.of(context), t = turn;
    final translation = t?.translation ?? '';
    final heardStyle = TextStyle(fontSize: 13 * fontScale, color: skin.textSecondary);
    return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (translation.isNotEmpty) Text(translation, style: TextStyle(fontSize: translationSize * fontScale,
          fontWeight: weight, color: skin.textPrimary, height: 1.32)),
      if (t?.awaitingTranslation == true) Text('translating...', style: heardStyle),
      if (showHeard && t != null)
        Text.rich(t.heardSpan(joined ? partial : null, skin.textSecondary), style: heardStyle),
      if (showHeard && !joined && partial != null)
        Text(partial!, style: heardStyle.copyWith(fontStyle: FontStyle.italic)),
    ]);
  }
}

class Tag extends StatelessWidget {
  const Tag(this.label, {super.key, this.warning = false});
  final String label;
  final bool warning;

  @override
  Widget build(BuildContext context) {
    final skin = AppTheme.of(context);
    final accent = warning ? skin.accentDanger : skin.textSecondary;
    return Semantics(label: label, container: true, excludeSemantics: true, child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(color: accent.withValues(alpha: 0.12),
          border: Border.all(color: accent.withValues(alpha: 0.45)), borderRadius: BorderRadius.circular(6)),
      child: Text(label, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700,
          color: warning ? skin.errorText : skin.textSecondary)),
    ));
  }
}
