import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../config/settings.dart';
import 'controller.dart';
import 'theme.dart';

class AudioModeSelector extends StatefulWidget {
  const AudioModeSelector({super.key, required this.controller, this.chip = false});
  final AppController controller;
  final bool chip;

  @override
  State<AudioModeSelector> createState() => _AudioModeSelectorState();
}

class _AudioModeSelectorState extends State<AudioModeSelector> {
  String? _error;

  void _select(AudioRoutingMode mode) {
    unawaited(HapticFeedback.selectionClick());
    final error = widget.controller.setAudioMode(mode);
    if (error != _error) setState(() => _error = error);
  }

  @override
  Widget build(BuildContext context) {
    final mode = widget.controller.audioMode;
    final headset = mode == AudioRoutingMode.headsetFullDuplex;
    final skin = AppTheme.of(context), color = headset ? skin.accentYou : skin.accentWarn;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
      if (widget.chip)
        Align(alignment: Alignment.centerLeft, child: ActionChip(key: const ValueKey('sidebar-audio-mode-chip'),
            materialTapTargetSize: MaterialTapTargetSize.padded, backgroundColor: color.withValues(alpha: 0.14),
            side: BorderSide(color: color), label: Text(mode.chipLabel,
                style: TextStyle(fontSize: 12, color: color, fontWeight: FontWeight.w600)),
            onPressed: () => _select(headset ? AudioRoutingMode.speakerEchoGuard : AudioRoutingMode.headsetFullDuplex)))
      else
        SegmentedButton<AudioRoutingMode>(key: const ValueKey('quick-audio-mode-segmented'),
          direction: MediaQuery.textScalerOf(context).scale(1) > 1.35 ? Axis.vertical : Axis.horizontal,
          showSelectedIcon: false, style: segmentStyle, selected: {mode},
          segments: [for (final m in AudioRoutingMode.values)
            ButtonSegment(value: m, label: Text(m.chipLabel, style: const TextStyle(fontSize: 12)))],
          onSelectionChanged: (selection) => _select(selection.first),
        ),
      if (_error case final message?) Text(message, style: TextStyle(color: skin.errorText)),
    ]);
  }
}

class EarSplitSelector extends StatefulWidget {
  const EarSplitSelector({super.key, required this.controller});
  final AppController controller;

  @override
  State<EarSplitSelector> createState() => _EarSplitSelectorState();
}

class _EarSplitSelectorState extends State<EarSplitSelector> {
  String? _error;

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final speaker = c.audioMode == AudioRoutingMode.speakerEchoGuard;
    return LayoutBuilder(builder: (context, box) {
      final stacked = box.maxWidth < 460 && MediaQuery.textScalerOf(context).scale(1) > 1.35;
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
        Opacity(opacity: speaker ? 0.5 : 1, child: SegmentedButton<EarSplit>(
          direction: stacked ? Axis.vertical : Axis.horizontal,
          showSelectedIcon: false,
          style: segmentStyle,
          segments: [
            for (final ear in [EarSplit.both, EarSplit.zhLeft, EarSplit.enLeft])
              ButtonSegment(value: ear, tooltip: ear.label,
                  label: Text(ear.shortLabel, maxLines: 1, overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 11))),
          ],
          selected: {c.settings.earSplit},
          onSelectionChanged: speaker ? null : (v) {
            unawaited(HapticFeedback.selectionClick());
            final problem = c.saveSettings(c.settings.copyWith(earSplit: v.first));
            if (problem != _error) setState(() => _error = problem);
          },
        )),
        if (speaker) const Text('In Speaker mode both voices play centered on the speaker.',
            key: ValueKey('ear-split-speaker-note'), style: TextStyle(fontSize: 12)),
        if (_error case final message?) Text(message, style: TextStyle(color: AppTheme.of(context).errorText)),
      ]);
    });
  }
}

class SmoothnessSelector extends StatefulWidget {
  const SmoothnessSelector({super.key, required this.controller});
  final AppController controller;

  @override
  State<SmoothnessSelector> createState() => _SmoothnessSelectorState();
}

class _SmoothnessSelectorState extends State<SmoothnessSelector> {
  String? _error;

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final skin = AppTheme.of(context);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
      SegmentedButton<PlaybackSmoothnessMode>(
        showSelectedIcon: false, style: segmentStyle,
        segments: [
          for (final mode in PlaybackSmoothnessMode.values)
            ButtonSegment(value: mode, label: Text(mode.buttonLabel, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 11))),
        ],
        selected: {c.settings.smoothnessMode},
        onSelectionChanged: (s) {
          unawaited(HapticFeedback.selectionClick());
          final problem = c.setSmoothnessMode(s.first);
          if (problem != _error) setState(() => _error = problem);
        },
      ),
      const SizedBox(height: 6),
      Text(c.settings.smoothnessMode.description, style: TextStyle(fontSize: 11, color: skin.textSecondary)),
      if (_error case final message?) Text(message, style: TextStyle(color: skin.errorText)),
    ]);
  }
}

Future<void> showQuickEarSheet(BuildContext context, AppController controller,
    {required VoidCallback onAllAudio}) async {
  final more = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    builder: (ctx) => ListenableBuilder(listenable: controller, builder: (ctx, _) {
      final skin = AppTheme.of(ctx);
      return SafeArea(top: false, child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 18),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            Expanded(child: Text('Earbud Left / Right Split',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: skin.textPrimary,
                    fontFamily: skin.headingFontFamily, fontFamilyFallback: skin.headingFontFallback))),
            TextButton(onPressed: controller.canOpenSettings ? () => Navigator.pop(ctx, true) : null,
                child: const Text('All Audio')),
          ]),
          const SizedBox(height: 8),
          AudioModeSelector(controller: controller),
          const SizedBox(height: 8),
          EarSplitSelector(key: const ValueKey('quick-ear-segmented'), controller: controller),
          const SizedBox(height: 14),
          Text('Audio Delivery Smoothness',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: skin.textPrimary)),
          const SizedBox(height: 6),
          SmoothnessSelector(key: const ValueKey('quick-smoothness-segmented'), controller: controller),
        ]),
      ));
    }),
  );
  if (more == true && context.mounted && controller.canOpenSettings) onAllAudio();
}
