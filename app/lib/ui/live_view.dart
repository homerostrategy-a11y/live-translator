import 'package:flutter/material.dart';

import '../config/settings.dart';
import '../pipeline/language.dart';
import '../pipeline/session.dart';
import '../pipeline/turns.dart';
import 'theme.dart';
import 'turn_presentation.dart';

export 'turn_presentation.dart' show Tag;

/// Two speakers, each with the heard text and its translation, fed by the same journaled turns.
class SpeakersView extends StatelessWidget {
  const SpeakersView({super.key, required this.session, this.fontScale = 1, this.onShowPartner,
      this.directionFilter = DirectionFilter.both});
  final Session? session;
  final double fontScale;
  final ValueChanged<String>? onShowPartner;
  final DirectionFilter directionFilter;

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, box) {
    final skin = AppTheme.of(context);
    final book = session?.book;
    final wide = box.maxWidth >= 640 || (box.maxWidth >= 460 && box.maxWidth > box.maxHeight);
    final systemScale = MediaQuery.textScalerOf(context).scale(1);
    final compact = box.maxHeight < (wide ? 340 : 580) || systemScale >= 1.35;
    final enTurns = book?.turns.where((t) => t.lang == Lang.en).toList() ?? const <Turn>[];
    final zhTurns = book?.turns.where((t) => t.lang == Lang.zh).toList() ?? const <Turn>[];
    final live = book?.partial;
    final enPartial = live?.lang == Lang.en ? live?.text : null;
    final zhPartial = live?.lang == Lang.zh ? live?.text : null;
    const youOnly = 'Paused (You only)', themOnly = 'Paused (Them only)';
    Widget side(Lang lang, List<Turn> turns, String? partial, String? pausedReason) => SpeakerPanel(
      key: ValueKey('speaker-${lang.speaker}'), lang: lang, turns: turns, partial: partial, pausedReason: pausedReason,
      partialJoinsLast: book?.partialJoinsLast() ?? false, running: session?.running ?? false, session: session,
      onShowPartner: lang == Lang.en && turns.isNotEmpty && onShowPartner != null
          ? () => onShowPartner!(turns.last.id) : null, compact: compact, fontScale: fontScale,
    );
    final enPanel = side(Lang.en, enTurns, enPartial, directionFilter == DirectionFilter.them ? themOnly : null);
    final zhPanel = side(Lang.zh, zhTurns, zhPartial, directionFilter == DirectionFilter.you ? youOnly : null);
    final collapseTwo = directionFilter == DirectionFilter.you && zhTurns.isEmpty && zhPartial == null;
    final collapseOne = directionFilter == DirectionFilter.them && enTurns.isEmpty && enPartial == null;
    if (collapseTwo || collapseOne) {
      final bar = collapseTwo
          ? _CollapsedSpeakerBar(key: const ValueKey('speaker-2'), lang: Lang.zh, reason: youOnly, session: session)
          : _CollapsedSpeakerBar(key: const ValueKey('speaker-1'), lang: Lang.en, reason: themOnly, session: session);
      final divider = Divider(height: 1, thickness: 1, color: skin.borderStrong);
      final active = collapseTwo ? enPanel : zhPanel;
      // Keep the recording notice in the viewport even when the other side needs a scrolling transcript.
      final notice = ConstrainedBox(constraints: BoxConstraints(maxHeight: box.maxHeight * .55),
          child: SingleChildScrollView(primary: false, child: bar));
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (collapseOne) ...[notice, divider],
        Expanded(child: active),
        if (collapseTwo) ...[divider, notice],
      ]);
    }
    final panels = Flex(direction: wide ? Axis.horizontal : Axis.vertical,
        crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Expanded(child: enPanel),
      if (wide) VerticalDivider(width: 2, thickness: 2, color: skin.borderStrong)
      else Divider(height: 2, thickness: 2, color: skin.borderStrong),
      Expanded(child: zhPanel),
    ]);
    // When a banner or large system type leaves very little height, keep both speakers reachable by scrolling.
    final minimum = (wide ? 150.0 : 300.0) * systemScale.clamp(1.0, 2.2);
    return box.maxHeight < minimum
        ? SingleChildScrollView(child: SizedBox(height: minimum, child: panels))
        : panels;
  });
}

class _CollapsedSpeakerBar extends StatelessWidget {
  const _CollapsedSpeakerBar({super.key, required this.lang, required this.reason, required this.session});
  final Lang lang;
  final String reason;
  final Session? session;

  @override
  Widget build(BuildContext context) {
    final skin = AppTheme.of(context);
    final accent = lang == Lang.en ? skin.accentYou : skin.accentThem;
    return Container(color: accent.withValues(alpha: skin.isLight ? 0.08 : 0.10),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: _speakerHeading(skin, lang, accent.withValues(alpha: 0.8), fontSize: 12,
            pausedReason: reason, session: session));
  }
}

Widget _speakerHeading(AppSkinPalette skin, Lang lang, Color accent, {required double fontSize,
    String? pausedReason, Session? session, VoidCallback? onShowPartner}) => Column(
  crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
    Row(children: [
      Container(width: 8, height: 8, decoration: BoxDecoration(color: accent, shape: BoxShape.circle)),
      const SizedBox(width: 7),
      Expanded(child: Text('Speaker ${lang.speaker} · ${lang.label}', maxLines: 1, overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: fontSize, color: accent, fontWeight: FontWeight.w700,
              fontFamily: skin.headingFontFamily, fontFamilyFallback: skin.headingFontFallback))),
      if (onShowPartner != null)
        IconButton(tooltip: 'Show Partner full-screen', onPressed: onShowPartner, icon: const Icon(Icons.fullscreen),
            color: accent, iconSize: 18, padding: EdgeInsets.zero, visualDensity: VisualDensity.standard,
            constraints: const BoxConstraints(minWidth: 44, minHeight: 44)),
    ]),
    if (pausedReason != null) pausedNotice(pausedReason, session, skin.textSecondary),
  ],
);

/// A refusal stays visible after Stop. Device warnings describe only the running session.
Widget callStateLine(BuildContext context, Session session) {
  final watch = session.devices;
  final skin = AppTheme.of(context);
  final text = [
    if (session.refusal case final r?) 'Refused by the service: $r',
    if (session.running && watch.micSilent) 'The microphone is giving no sound.',
    if (session.running && watch.outputLost) 'No audio output: translations are text only until it is back.',
    if (session.showRecognizerStatus && session.recognizerConnecting) 'Connecting to speech service…',
    if (session.recognizerDown)
      session.recognizerTlsError
          ? 'Network certificate blocked (check Wi-Fi sign-in or firewall) — retrying…'
          : 'No connection to the speech recognizer: reconnecting.',
    if (session.idleReminder) 'No speech for 30+ min — tap Stop when finished',
  ].join(' ');
  if (!session.running && session.refusal == null || text.isEmpty) return const SizedBox.shrink();
  return Material(
    color: skin.accentWarn.withValues(alpha: 0.12),
    child: Padding(padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: Row(key: const ValueKey('call-state'), children: [
        Expanded(child: Text(text, style: TextStyle(color: skin.textPrimary))),
        if (session.running && watch.micSilent) TextButton(onPressed: watch.resume, child: const Text('Resume')),
      ]),
    ),
  );
}

class SpeakerPanel extends StatelessWidget {
  const SpeakerPanel({super.key, required this.lang, required this.turns, this.partial,
      this.partialJoinsLast = false, this.running = false, this.compact = false, this.fontScale = 1,
      this.onShowPartner, this.pausedReason, this.session});
  final Session? session;
  final Lang lang;
  final List<Turn> turns;
  final String? partial, pausedReason;
  final bool partialJoinsLast, running, compact;
  final double fontScale;
  final VoidCallback? onShowPartner;

  @override
  Widget build(BuildContext context) {
    final skin = AppTheme.of(context);
    final accent = lang == Lang.en ? skin.accentYou : skin.accentThem;
    final joined = partial != null && partialJoinsLast && turns.isNotEmpty;
    final newPartial = partial != null && !joined;
    final count = turns.length + (newPartial ? 1 : 0);
    final hint = running ? 'Listening (EN ↔ 中文)' : 'Ready to Translate (EN ↔ 中文)';
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Container(
        decoration: BoxDecoration(gradient: LinearGradient(colors: [
          accent.withValues(alpha: skin.isLight ? 0.13 : 0.16), accent.withValues(alpha: skin.isLight ? 0.04 : 0.05),
        ]), border: Border(bottom: BorderSide(color: skin.border))),
        padding: EdgeInsets.symmetric(horizontal: compact ? 10 : 12, vertical: compact ? 3 : 6),
        child: _speakerHeading(skin, lang, accent, fontSize: compact ? 12 : 13, pausedReason: pausedReason,
            onShowPartner: turns.isEmpty ? null : onShowPartner, session: session),
      ),
      Expanded(child: ColoredBox(color: skin.paneHeardBg, child: ListView.builder(
        key: ValueKey('speaker-${lang.speaker}-turns'), primary: false, reverse: true,
        padding: EdgeInsets.all(compact ? 6 : 10), itemCount: count == 0 ? 1 : count,
        itemBuilder: (context, index) {
          if (count == 0) return Text(hint, style: TextStyle(fontSize: 13, color: skin.textSecondary));
          final i = count - 1 - index;
          if (i == turns.length) return TurnText(partial: partial, fontScale: fontScale);
          final turn = turns[i];
          return TurnCard(key: ValueKey(turn.id), turn: turn, showHeard: true, session: session,
              partial: joined && index == 0 ? partial : null, fontScale: fontScale);
        },
      ))),
    ]);
  }
}

/// A speaker's translation, heard text and status stay together when the panel scrolls.
class TurnCard extends StatelessWidget {
  const TurnCard({super.key, required this.turn, this.partial, this.showHeard = true,
      this.fontScale = 1, this.session});
  final Session? session;
  final Turn turn;
  final String? partial;
  final bool showHeard;
  final double fontScale;

  @override
  Widget build(BuildContext context) {
    final tags = turn.tags;
    return Card(margin: const EdgeInsets.only(bottom: 6), child: Padding(padding: const EdgeInsets.all(10),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
        if (turn.speakerLabel != null) Align(alignment: Alignment.centerLeft, child: TurnSpeaker(turn, session)),
        TurnText(turn: turn, partial: partial, joined: true, showHeard: showHeard, fontScale: fontScale),
        if (tags.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 4), child: Wrap(
            spacing: 6, runSpacing: 4, children: tags)),
      ]),
    ));
  }
}
