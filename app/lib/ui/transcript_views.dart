import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../config/settings.dart';
import '../pipeline/language.dart';
import '../pipeline/session.dart';
import '../pipeline/turns.dart';
import 'theme.dart';
import 'turn_presentation.dart';

class BubblesView extends StatelessWidget {
  const BubblesView({super.key = const ValueKey('bubbles-view'), required this.session, this.fontScale = 1,
      this.directionFilter = DirectionFilter.both, this.onShowPartner});

  final Session? session;
  final double fontScale;
  final DirectionFilter directionFilter;
  final ValueChanged<Turn?>? onShowPartner;

  @override
  Widget build(BuildContext context) {
    final book = session?.book;
    final turns = book?.turns ?? const <Turn>[];
    final partial = book?.partial;
    final skin = AppTheme.of(context);
    final joined = book?.partialJoinsLast() ?? false;
    final count = turns.length + (partial != null && !joined ? 1 : 0);
    final list = count == 0 ? Center(child: SingleChildScrollView(child: Text(
        session?.running == true ? 'Listening (EN ↔ 中文)' : 'Ready to Translate (EN ↔ 中文)',
        textAlign: TextAlign.center, style: TextStyle(color: skin.textSecondary)))) :
        LayoutBuilder(builder: (context, box) => ListView.builder(
      reverse: true, primary: false, padding: const EdgeInsets.fromLTRB(12, 10, 12, 10), itemCount: count,
      itemBuilder: (context, index) {
        final i = count - 1 - index;
        if (i == turns.length) return _bubble(skin, box.maxWidth, partial!.lang, null, partial.text);
        final turn = turns[i];
        return _bubble(skin, box.maxWidth, turn.lang, turn, joined && index == 0 ? partial?.text : null);
      },
    ));
    if (directionFilter == DirectionFilter.both) return list;
    return LayoutBuilder(builder: (_, box) => Column(children: [
      ConstrainedBox(constraints: BoxConstraints(maxHeight: box.maxHeight * .5), child: SingleChildScrollView(
        primary: false, padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        child: pausedNotice('Paused (${directionFilter.label} only)', session, skin.textSecondary),
      )),
      Expanded(child: list),
    ]));
  }

  Widget _bubble(AppSkinPalette skin, double width, Lang lang, Turn? turn, String? partial) {
    final isYou = lang == Lang.en;
    final accent = isYou ? skin.accentYou : skin.accentThem;
    final mismatch = turn?.figuresDiffer ?? false;
    final radius = Radius.circular(skin.cardRadius + 2);
    const tail = Radius.circular(4);
    return Align(key: ValueKey(turn == null ? 'bubble-partial' : 'bubble-${turn.id}'),
      alignment: isYou ? Alignment.centerRight : Alignment.centerLeft,
      child: ConstrainedBox(constraints: BoxConstraints(maxWidth: width * 0.90), child: Container(
        margin: const EdgeInsets.only(bottom: 6),
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 9),
        decoration: BoxDecoration(
          color: isYou ? skin.accentYou.withValues(alpha: skin.isLight ? 0.09 : 0.14) : skin.paneTranslationBg,
          boxShadow: skin.cardShadows,
          borderRadius: BorderRadius.only(topLeft: radius, topRight: radius,
              bottomLeft: isYou ? radius : tail, bottomRight: isYou ? tail : radius),
          border: Border.all(color: mismatch ? skin.accentDanger : accent.withValues(alpha: isYou ? 0.38 : 0.42),
              width: mismatch ? 1.5 : 1),
        ),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Wrap(spacing: 6, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
            Text(isYou ? 'You · 中文' : 'Them · English',
                style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: accent)),
            if (turn != null && turn.speakerLabel != null) TurnSpeaker(turn, session),
            if (turn != null) ...turn.tags,
          ]),
          const SizedBox(height: 6),
          TurnText(turn: turn, partial: partial, joined: turn != null, fontScale: fontScale,
              translationSize: 18, weight: FontWeight.w600),
          if (turn != null) Tooltip(message: 'Show Partner full-screen', child: TextButton.icon(
            key: ValueKey('show-partner-${turn.id}'),
            onPressed: onShowPartner == null ? null : () => onShowPartner!(turn),
            icon: Icon(Icons.fullscreen, size: 15, color: accent),
            label: Text('Show', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: accent)),
            style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 4),
                minimumSize: const Size.square(44), tapTargetSize: MaterialTapTargetSize.padded),
          )),
        ]),
      )),
    );
  }
}

class SplitView extends StatelessWidget {
  const SplitView({super.key = const ValueKey('split-view'), required this.session, this.fontScale = 1,
      this.directionFilter = DirectionFilter.both, this.onShowPartner});

  final Session? session;
  final double fontScale;
  final DirectionFilter directionFilter;
  final ValueChanged<Turn?>? onShowPartner;

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, box) {
    final skin = AppTheme.of(context);
    final book = session?.book;
    final partial = book?.partial;
    final joined = book?.partialJoinsLast() ?? false;
    final textScale = MediaQuery.textScalerOf(context).scale(1);
    final compact = box.maxHeight < 480 || textScale >= 1.4;
    final en = book?.turns.reversed.where((t) => t.lang == Lang.en).firstOrNull;
    final zh = book?.turns.reversed.where((t) => t.lang == Lang.zh).firstOrNull;

    Widget half(Lang lang) {
      final turn = lang == Lang.en ? en : zh;
      final warn = turn?.figuresDiffer == true;
      final live = partial?.lang == lang ? partial?.text : null;
      final forPartner = lang == Lang.en;
      final accent = forPartner ? skin.accentThem : skin.accentYou;
      final tags = [for (final mark in turn?.marks ?? const <TurnMark>[])
        if (mark != TurnMark.figures) mark.tag];
      final header = Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Container(width: 8, height: 8, decoration: BoxDecoration(shape: BoxShape.circle, color: accent)),
          const SizedBox(width: 6),
          Expanded(child: Wrap(spacing: 8, runSpacing: 2, crossAxisAlignment: WrapCrossAlignment.center, children: [
            Text(forPartner ? '对方 · 中文翻译' : 'You · English Translation', style: TextStyle(
                fontSize: 12, fontWeight: FontWeight.w700, color: accent, fontFamily: skin.headingFontFamily,
                fontFamilyFallback: skin.headingFontFallback)),
          ])),
          if (turn != null) IconButton(key: ValueKey('show-partner-${turn.id}'), tooltip: 'Show Partner full-screen',
              icon: Icon(Icons.fullscreen, color: accent), iconSize: 17, padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 44, minHeight: 44), visualDensity: VisualDensity.standard,
              onPressed: onShowPartner == null ? null : () => onShowPartner!(turn)),
        ]),
        if (!directionFilter.allows(lang))
          pausedNotice('Paused (${directionFilter.label} only)', session, skin.textSecondary),
        if (warn) Container(width: double.infinity, color: skin.accentDanger.withValues(alpha: 0.16),
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
            child: Text(figuresWarning, style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold,
                color: skin.errorText))),
        if (tags.isNotEmpty || turn?.speakerLabel != null)
          Wrap(spacing: 5, runSpacing: 3, crossAxisAlignment: WrapCrossAlignment.center, children: [
            if (turn != null && turn.speakerLabel != null) TurnSpeaker(turn, session),
            ...tags,
          ]),
      ]);
      final tall = textScale >= 1.35 || tags.length > 1 || !directionFilter.allows(lang) ||
          (turn?.speakerLabel != null && (warn || tags.isNotEmpty));
      return Container(
        key: forPartner ? null : const ValueKey('split-you-half'),
        width: double.infinity,
        decoration: BoxDecoration(color: forPartner ? skin.paneHeardBg : skin.paneTranslationBg,
            border: warn ? Border.all(color: skin.accentDanger, width: 2) : null),
        padding: compact ? const EdgeInsets.symmetric(horizontal: 12, vertical: 8) : const EdgeInsets.all(16),
        child: LayoutBuilder(builder: (_, area) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (tall)
            ConstrainedBox(constraints: BoxConstraints(maxHeight: area.maxHeight * .75),
                child: SingleChildScrollView(primary: false, child: header))
          else
            header,
          SizedBox(height: compact ? 6 : 10),
          Expanded(child: LayoutBuilder(builder: (_, inner) => SingleChildScrollView(
            primary: false, reverse: true,
            // Fill the viewport so a short turn starts directly below the header.
            child: ConstrainedBox(constraints: BoxConstraints(minHeight: inner.maxHeight),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                if (turn == null && live == null)
                  Text(session?.running == true ? 'Listening…' : 'Ready to Translate',
                      style: TextStyle(fontSize: 15, color: skin.textSecondary))
                else
                  TurnText(turn: turn, partial: live, joined: joined, fontScale: fontScale,
                      translationSize: compact ? 20 : 24, weight: FontWeight.w700),
              ]),
            ),
          ))),
        ])),
      );
    }

    final top = Transform.rotate(key: const ValueKey('split-partner-half'), angle: math.pi, child: half(Lang.en));
    final bottom = half(Lang.zh);
    final divider = Container(height: 2, color: skin.borderStrong);
    final heightScale = textScale.clamp(1.0, 2.0);
    if (box.maxHeight < 260.0 * heightScale) {
      final halfHeight = math.max(box.maxHeight * 0.56, 175.0 * heightScale);
      return SingleChildScrollView(primary: false, child: Column(children: [
        SizedBox(height: halfHeight, child: top), divider, SizedBox(height: halfHeight, child: bottom),
      ]));
    }
    return Column(children: [Expanded(child: top), divider, Expanded(child: bottom)]);
  });
}
