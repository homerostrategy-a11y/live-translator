import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../config/settings.dart';
import 'controller.dart';
import 'theme.dart';

/// Opens the live Visual Skin & Typography Studio sheet. Both the sheet itself and the underlying
/// app screen morph immediately as skins or font scales are tapped.
Future<void> showAppearanceSheet(BuildContext context, AppController controller) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (_) => AppearanceSheet(controller: controller),
  );
}

class AppearanceSheet extends StatefulWidget {
  const AppearanceSheet({super.key, required this.controller});

  final AppController controller;

  @override
  State<AppearanceSheet> createState() => _AppearanceSheetState();
}

class _AppearanceSheetState extends State<AppearanceSheet> {
  AppController get controller => widget.controller;
  String? _error;

  void _saved(String? problem) {
    unawaited(HapticFeedback.selectionClick());
    if (_error != problem) setState(() => _error = problem);
  }

  @override
  Widget build(BuildContext context) {
    final screenHeight = MediaQuery.of(context).size.height;
    final maxSheetHeight = (screenHeight * 0.88).clamp(300.0, 700.0);
    final textScale = MediaQuery.textScalerOf(context).scale(1.0);

    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final skin = AppTheme.paletteFor(controller.settings.appSkin);
        return Material(
          color: skin.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.vertical(top: Radius.circular(skin.cardRadius + 6)),
            side: BorderSide(color: skin.border),
          ),
          clipBehavior: Clip.antiAlias,
          child: SafeArea(
            top: false,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxSheetHeight),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox(height: 8),
                  Container(
                    width: 36,
                    height: 4,
                    decoration: BoxDecoration(
                      color: skin.borderStrong,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 8, 4),
                    child: Row(
                      children: [
                        Icon(Icons.palette_outlined, size: 20, color: skin.accentPrimary),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'Appearance & Skins',
                                style: TextStyle(
                                  fontSize: 17,
                                  fontWeight: FontWeight.w700,
                                  color: skin.textPrimary,
                                  fontFamily: skin.headingFontFamily,
                                  fontFamilyFallback: skin.headingFontFallback,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              Text(
                                'Switch looks live, even mid-call · saved automatically',
                                style: TextStyle(fontSize: 11, color: skin.textSecondary),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          key: const ValueKey('close-appearance-sheet'),
                          tooltip: 'Close',
                          onPressed: () => Navigator.of(context).pop(),
                          icon: Icon(Icons.close, color: skin.textSecondary),
                        ),
                      ],
                    ),
                  ),
                  Divider(height: 1, color: skin.border),
                  if (_error case final message?)
                    Semantics(liveRegion: true, child: ConstrainedBox(
                      constraints: BoxConstraints(maxHeight: maxSheetHeight * 0.18),
                      child: SingleChildScrollView(padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
                          child: Text(message, style: TextStyle(color: skin.errorText))),
                    )),
                  Flexible(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(14, 12, 14, 16),
                      child: LayoutBuilder(
                        builder: (context, box) {
                          final cols = box.maxWidth >= 600
                              ? (textScale >= 1.5 ? 2 : 3)
                              : (box.maxWidth >= 320 && textScale <= 1.35 ? 2 : 1);
                          const spacing = 10.0;
                          final cardWidth = (box.maxWidth - spacing * (cols - 1)) / cols;
                          final useCompactGridForScale = box.maxWidth < 360 || textScale > 1.25;

                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Wrap(
                                spacing: spacing,
                                runSpacing: spacing,
                                children: [
                                  for (final item in AppSkinId.values)
                                    SizedBox(
                                      width: cardWidth,
                                      child: _SkinPreviewCard(
                                        skinId: item,
                                        activeSkin: skin,
                                        selected: controller.settings.appSkin == item,
                                        onTap: () => _saved(controller.setAppSkin(item)),
                                      ),
                                    ),
                                ],
                              ),
                              const SizedBox(height: 16),
                              Row(
                                children: [
                                  Icon(Icons.format_size, size: 15, color: skin.accentPrimary),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      'Live Transcript Text Size',
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w700,
                                        color: skin.textPrimary,
                                      ),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Text(
                                    '${(controller.settings.transcriptFontScale.factor * 100).round()}%',
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: skin.accentPrimary,
                                      fontFeatures: AppTheme.tabularNums,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 8),
                              if (!useCompactGridForScale)
                                SizedBox(
                                  width: double.infinity,
                                  child: SegmentedButton<TranscriptFontScale>(
                                    key: const ValueKey('transcript-font-scale-segmented'),
                                    showSelectedIcon: false,
                                    style: segmentStyle,
                                    segments: [
                                      for (final s in TranscriptFontScale.values)
                                        ButtonSegment<TranscriptFontScale>(
                                          value: s,
                                          label: Text(
                                            s.label,
                                            style: const TextStyle(fontSize: 11),
                                            maxLines: 1,
                                            softWrap: false,
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                        ),
                                    ],
                                    selected: {controller.settings.transcriptFontScale},
                                    onSelectionChanged: (sel) => _saved(controller.setTranscriptFontScale(sel.first)),
                                  ),
                                )
                              else
                                KeyedSubtree(
                                  key: const ValueKey('transcript-font-scale-segmented'),
                                  child: Wrap(
                                    spacing: 8,
                                    runSpacing: 8,
                                    children: [
                                      for (final s in TranscriptFontScale.values)
                                        SizedBox(
                                          width: (box.maxWidth - 8) / 2,
                                          child: _FontScaleOptionButton(
                                            label: s.label,
                                            selected: controller.settings.transcriptFontScale == s,
                                            skin: skin,
                                            onTap: () => _saved(controller.setTranscriptFontScale(s)),
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                            ],
                          );
                        },
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _FontScaleOptionButton extends StatelessWidget {
  const _FontScaleOptionButton({
    required this.label,
    required this.selected,
    required this.skin,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final AppSkinPalette skin;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: selected
          ? skin.accentPrimary.withValues(alpha: skin.isLight ? 0.14 : 0.24)
          : skin.surfaceAlt.withValues(alpha: skin.isLight ? 0.65 : 0.45),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(skin.pillRadius),
        side: BorderSide(
          color: selected ? skin.accentPrimary : skin.border,
          width: selected ? 1.5 : 1.0,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          child: Center(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                color: selected ? (skin.isLight ? skin.accentPrimary : skin.textPrimary) : skin.textSecondary,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SkinPreviewCard extends StatelessWidget {
  const _SkinPreviewCard({
    required this.skinId,
    required this.activeSkin,
    required this.selected,
    required this.onTap,
  });

  final AppSkinId skinId;
  final AppSkinPalette activeSkin;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = AppTheme.paletteFor(skinId);
    final activeTheme = activeSkin;

    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: ValueKey('skin-card-${skinId.id}'),
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          decoration: BoxDecoration(
            color: activeTheme.surfaceAlt.withValues(alpha: activeTheme.isLight ? 0.65 : 0.45),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: selected ? activeTheme.accentPrimary : activeTheme.border,
              width: selected ? 2.0 : 1.0,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              // Miniature live UI preview rendered in the target skin's exact colors;
              // uses natural min-height & flexible layout so 150%–200% system text never overflows.
              Container(
                constraints: const BoxConstraints(minHeight: 50),
                padding: const EdgeInsets.all(7),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [p.bg, p.bgSecondary],
                  ),
                  border: Border(bottom: BorderSide(color: p.border, width: 1)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Container(
                          width: 6,
                          height: 6,
                          decoration: BoxDecoration(shape: BoxShape.circle, color: p.accentThem),
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Container(
                            height: 4,
                            decoration: BoxDecoration(
                              color: p.surfaceAlt,
                              borderRadius: BorderRadius.circular(2),
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Flexible(
                          flex: 2,
                          fit: FlexFit.loose,
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                            decoration: BoxDecoration(
                              color: p.surface,
                              borderRadius: BorderRadius.circular(4),
                              border: Border.all(color: p.border, width: 0.8),
                            ),
                            child: Text(
                              skinId.modeBadge,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 7.5,
                                fontWeight: FontWeight.w800,
                                letterSpacing: 0.3,
                                color: p.textSecondary,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
                            decoration: BoxDecoration(
                              color: p.paneTranslationBg,
                              borderRadius: BorderRadius.circular(4),
                              border: Border.all(color: p.accentYou.withValues(alpha: 0.55), width: 0.9),
                            ),
                            child: Row(
                              children: [
                                Container(
                                  width: 2.5,
                                  height: 12,
                                  decoration: BoxDecoration(
                                    color: p.accentYou,
                                    borderRadius: BorderRadius.circular(1.5),
                                  ),
                                ),
                                const SizedBox(width: 4),
                                Expanded(
                                  child: Text(
                                    'EN → 中文',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 8.5,
                                      fontWeight: FontWeight.w700,
                                      color: p.textPrimary,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(width: 5),
                        Expanded(
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
                            decoration: BoxDecoration(
                              color: p.paneHeardBg,
                              borderRadius: BorderRadius.circular(4),
                              border: Border.all(color: p.accentThem.withValues(alpha: 0.55), width: 0.9),
                            ),
                            child: Row(
                              children: [
                                Container(
                                  width: 2.5,
                                  height: 12,
                                  decoration: BoxDecoration(
                                    color: p.accentThem,
                                    borderRadius: BorderRadius.circular(1.5),
                                  ),
                                ),
                                const SizedBox(width: 4),
                                Expanded(
                                  child: Text(
                                    '中文 → EN',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 8.5,
                                      fontWeight: FontWeight.w700,
                                      color: p.textPrimary,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(9, 7, 8, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            skinId.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: activeTheme.textPrimary,
                              fontFamily: p.headingFontFamily,
                              fontFamilyFallback: p.headingFontFallback,
                            ),
                          ),
                        ),
                        if (selected)
                          Padding(
                            padding: const EdgeInsets.only(left: 4),
                            child: Icon(Icons.check_circle_rounded, size: 15, color: activeTheme.accentPrimary),
                          ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      skinId.subtitle,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: activeTheme.textSecondary),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
