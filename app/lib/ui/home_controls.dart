import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../config/settings.dart';
import 'controller.dart';
import 'ear_controls.dart';
import 'theme.dart';

String clockText(int ms) {
  final seconds = ms ~/ 1000;
  return '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
}

String stoppedStatus(AppController c) {
  final s = c.session!;
  return 'Stopped · ${s.book.totalSentences} sentences · ${s.reconnects} reconnects · '
      '${c.unsavedLines == 0 ? 'saved in History' : 'not saved'}';
}

String _engineTitle(AppController c) => c.engineInfo.title;
String _engineDetail(AppController c) => c.engineInfo.detail;

/// Only the clock label ticks during a quiet stretch of conversation.
class _LiveStats extends StatefulWidget {
  const _LiveStats(this.controller, {this.compact = false});
  final AppController controller;
  final bool compact;

  @override
  State<_LiveStats> createState() => _LiveStatsState();
}

class _LiveStatsState extends State<_LiveStats> {
  late final Timer _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final s = c.session!;
    final n = s.book.totalSentences;
    final counts = '${clockText(s.elapsedMs)} · $n ${n == 1 ? 'sentence' : 'sentences'}';
    final label = Text(widget.compact ? counts : '$counts · ${s.reconnects} reconnects\n'
        '${c.unsavedLines == 0 ? 'Journal saved' : '${c.unsavedLines} unsaved lines'}',
        maxLines: widget.compact ? 2 : null, overflow: widget.compact ? TextOverflow.ellipsis : null,
        style: TextStyle(fontSize: widget.compact ? 11 : 12, color: AppTheme.of(context).textSecondary,
            fontFeatures: AppTheme.tabularNums));
    if (!widget.compact || s.reconnects == 0) return label;
    final warn = AppTheme.of(context).accentWarn;
    return Wrap(spacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
      label, Container(key: const ValueKey('strip-reconnect-badge'),
          padding: const EdgeInsets.symmetric(horizontal: 4),
          decoration: BoxDecoration(color: warn.withValues(alpha: 0.16), borderRadius: BorderRadius.circular(6)),
          child: Text('↻ ${s.reconnects}', semanticsLabel: '${s.reconnects} reconnects',
              style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: warn))),
    ]);
  }
}

class _StartStopButton extends StatelessWidget {
  const _StartStopButton({required this.controller, required this.onToggle, required this.compact});
  final AppController controller;
  final VoidCallback onToggle;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final skin = AppTheme.of(context);
    final (label, icon, bg, fg) = switch ((c.stopping, c.running)) {
      (true, _) => ('Stopping...', Icons.stop, skin.finishingButtonBg, skin.finishingButtonFg),
      (_, true) => (c.demoSelected ? 'Stop Offline Demo' : 'Stop Live Translation', Icons.stop_circle,
          skin.stopButtonBg, skin.stopButtonFg),
      _ => (c.demoSelected ? 'Start Offline Demo' : 'Start Live Translation',
          Icons.mic, skin.startButtonBg, skin.startButtonFg),
    };
    return ConstrainedBox(
      constraints: BoxConstraints(minHeight: compact ? 44 : 46),
      child: FilledButton.icon(
        key: const ValueKey('start-stop'),
        style: FilledButton.styleFrom(
          backgroundColor: bg, foregroundColor: fg, elevation: 0,
          disabledBackgroundColor: c.stopping ? bg : null, disabledForegroundColor: c.stopping ? fg : null,
          padding: EdgeInsets.symmetric(horizontal: 12, vertical: compact ? 8 : 11),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(skin.cardRadius - 2)),
        ),
        onPressed: c.running || !c.busy ? () {
          unawaited(HapticFeedback.mediumImpact());
          onToggle();
        } : null,
        icon: Icon(icon),
        label: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
      ),
    );
  }
}

class DirectionFilterSelector extends StatelessWidget {
  const DirectionFilterSelector({super.key, required this.controller, this.compact = false});
  final AppController controller;
  final bool compact;

  @override
  Widget build(BuildContext context) => SegmentedButton<DirectionFilter>(
    showSelectedIcon: false,
    style: segmentStyle,
    segments: [
      for (final f in DirectionFilter.values)
        ButtonSegment(value: f, tooltip: f.statusLabel, label: Text(f.label, style: const TextStyle(fontSize: 12),
            maxLines: 1, overflow: TextOverflow.ellipsis)),
    ],
    selected: {controller.directionFilter},
    onSelectionChanged: (s) {
      unawaited(HapticFeedback.selectionClick());
      controller.setDirectionFilter(s.first);
    },
  );
}

Widget _sidebarCard(List<Widget> children) => Card(margin: EdgeInsets.zero, child: Padding(
    padding: const EdgeInsets.all(12),
    child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children)));

class _DirectionControlCard extends StatelessWidget {
  const _DirectionControlCard(this.controller);
  final AppController controller;

  @override
  Widget build(BuildContext context) => _sidebarCard([
    Text(controller.directionFilter == DirectionFilter.both
        ? 'Both Simultaneous (Single Mic · Auto Language Split)' : 'Speaker Channel (F8 toggles You / Them)',
        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppTheme.of(context).textPrimary)),
    const SizedBox(height: 8),
    DirectionFilterSelector(key: const ValueKey('sidebar-direction-segmented'), controller: controller),
  ]);
}

class _ViewModeCard extends StatefulWidget {
  const _ViewModeCard(this.controller);
  final AppController controller;

  @override
  State<_ViewModeCard> createState() => _ViewModeCardState();
}

class _ViewModeCardState extends State<_ViewModeCard> {
  String? _error;

  @override
  Widget build(BuildContext context) {
    final skin = AppTheme.of(context);
    final c = widget.controller;
    return _sidebarCard([
      Text('Screen Layout', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: skin.textPrimary)),
      const SizedBox(height: 8),
      SegmentedButton<TranscriptViewMode>(
        key: const ValueKey('sidebar-view-mode-segmented'), showSelectedIcon: false,
        style: segmentStyle,
        segments: [
          for (final mode in TranscriptViewMode.values)
            ButtonSegment(value: mode, label: Text(mode.shortLabel, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 11))),
        ],
        selected: {c.settings.transcriptViewModeFor(wide: true)},
        // Choosing the already highlighted desktop default must also persist an explicit preference.
        emptySelectionAllowed: c.settings.transcriptViewMode == null,
        onSelectionChanged: (selection) {
          unawaited(HapticFeedback.selectionClick());
          final error = c.setTranscriptViewMode(selection.firstOrNull ?? TranscriptViewMode.speakers);
          if (_error != error) setState(() => _error = error);
        },
      ),
      if (_error case final message?) Text(message, style: TextStyle(color: skin.errorText)),
    ]);
  }
}

class ControlSidebar extends StatelessWidget {
  const ControlSidebar({super.key, required this.controller, required this.onToggle, required this.onSettings,
      required this.onAppearance});
  final AppController controller;
  final VoidCallback onToggle, onSettings, onAppearance;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final skin = AppTheme.of(context);
    final heading = TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: skin.textPrimary);
    final small = TextStyle(fontSize: 11, color: skin.textSecondary, fontFeatures: AppTheme.tabularNums);
    final controls = Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      _StartStopButton(controller: c, onToggle: onToggle, compact: false),
      const SizedBox(height: 10),
      _DirectionControlCard(c),
      const SizedBox(height: 10),
      _ViewModeCard(c),
      const SizedBox(height: 10),
      _AppearanceSidebarCard(controller: c, onTap: onAppearance),
      const SizedBox(height: 10),
      _sidebarCard([
        Text('Audio & Earbuds', style: heading),
        const SizedBox(height: 8),
        AudioModeSelector(controller: c, chip: true),
        const SizedBox(height: 8),
        SmoothnessSelector(key: const ValueKey('sidebar-smoothness-segmented'), controller: c),
        const SizedBox(height: 8),
        EarSplitSelector(controller: c),
      ]),
      const SizedBox(height: 10),
      _sidebarCard([
        Text(c.running || c.stopping ? 'Running now' : 'Next Start runs', style: heading),
        const SizedBox(height: 6),
        Text(_engineTitle(c), style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: skin.textPrimary)),
        Text(_engineDetail(c), style: TextStyle(fontSize: 11, color: skin.textSecondary)),
        if (c.running || c.stopping) ...[const SizedBox(height: 6), _LiveStats(c)],
        if (c.session?.stopped == true) ...[const SizedBox(height: 6), Text(stoppedStatus(c))],
      ]),
      const SizedBox(height: 8),
      OutlinedButton.icon(onPressed: c.canOpenSettings ? onSettings : null, icon: const Icon(Icons.tune, size: 17),
          label: Text('Settings, Models & Glossary (${c.glossary.length})')),
      if (c.isWindows) ...[
        const SizedBox(height: 6),
        Text('Shortcuts: Ctrl+Shift+S start · F8 You/Them · Ctrl+Shift+K skins',
            textAlign: TextAlign.center, style: small),
      ],
      const SizedBox(height: 4),
      Text('Build $appVersion', textAlign: TextAlign.center, style: small),
    ]);
    return ColoredBox(color: skin.surface, child: SingleChildScrollView(
        padding: const EdgeInsets.all(14), child: controls));
  }
}

class _AppearanceSidebarCard extends StatelessWidget {
  const _AppearanceSidebarCard({required this.controller, required this.onTap});
  final AppController controller;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final skin = AppTheme.of(context);
    final settings = controller.settings;
    return Card(key: const ValueKey('sidebar-appearance-card'), margin: EdgeInsets.zero, child: InkWell(
      onTap: onTap, borderRadius: BorderRadius.circular(skin.cardRadius),
      child: Padding(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10), child: Row(children: [
        Container(width: 28, height: 28, decoration: BoxDecoration(
          gradient: LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight,
              colors: [skin.accentYou, skin.accentThem]), borderRadius: BorderRadius.circular(8)),
          child: Icon(Icons.palette_outlined, size: 16, color: skin.isLight ? Colors.white : skin.bg)),
        const SizedBox(width: 10),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('Skin · ${settings.appSkin.title}', style: TextStyle(fontSize: 12, color: skin.textPrimary,
              fontWeight: FontWeight.w700), overflow: TextOverflow.ellipsis),
          Text('${settings.appSkin.modeBadge} · Text ${settings.transcriptFontScale.label}',
              style: TextStyle(fontSize: 11, color: skin.textSecondary), overflow: TextOverflow.ellipsis),
        ])),
        Icon(Icons.chevron_right, size: 18, color: skin.textSecondary),
      ])),
    ));
  }
}

class CompactTopStrip extends StatelessWidget {
  const CompactTopStrip({super.key, required this.controller, required this.onModels, required this.onAudio});
  final AppController controller;
  final VoidCallback onModels, onAudio;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final skin = AppTheme.of(context);
    final radius = BorderRadius.circular(skin.pillRadius);
    final speaker = c.audioMode == AudioRoutingMode.speakerEchoGuard;
    final audioColor = speaker ? skin.accentWarn : skin.accentThem;
    final engine = c.running || c.stopping ? c.activeEngine ?? EngineChoice.offlineDemo : c.settings.engine;
    final short = MediaQuery.sizeOf(context).height < 640 || MediaQuery.textScalerOf(context).scale(1) >= 1.4;
    Widget dot(Color color) => Container(width: 6, height: 6,
        decoration: BoxDecoration(shape: BoxShape.circle, color: color));
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 10, vertical: short ? 4 : 5),
      decoration: BoxDecoration(color: skin.surface, border: Border(bottom: BorderSide(color: skin.border))),
      child: LayoutBuilder(builder: (context, box) => Row(children: [
        Expanded(child: Material(color: skin.surfaceAlt, shape: RoundedRectangleBorder(
            borderRadius: radius, side: BorderSide(color: skin.border)), child: InkWell(
          key: const ValueKey('strip-engine-pill'), onTap: c.canOpenSettings ? onModels : null, borderRadius: radius,
          child: Container(constraints: const BoxConstraints(minHeight: 44),
              padding: EdgeInsets.symmetric(horizontal: 8, vertical: short ? 3 : 4), child: Row(children: [
            if (MediaQuery.textScalerOf(context).scale(1) < 1.4) ...[
              dot(skin.accentYou), const SizedBox(width: 3), dot(skin.accentThem), const SizedBox(width: 6),
            ],
            Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min,
                children: [
              Text(engine == EngineChoice.offlineDemo ? engine.title : engine.shortLabel,
                  key: const ValueKey('strip-engine-title'), maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: skin.textPrimary)),
              if (c.running || c.stopping) _LiveStats(c, compact: true),
            ])),
            if (c.canOpenSettings) Icon(Icons.chevron_right, size: 14, color: skin.textSecondary),
          ])),
        ))),
        const SizedBox(width: 6),
        ConstrainedBox(constraints: BoxConstraints(maxWidth: box.maxWidth * 0.42), child: Material(
          color: audioColor.withValues(alpha: 0.14),
          shape: RoundedRectangleBorder(borderRadius: radius, side: BorderSide(color: audioColor)),
          child: InkWell(key: const ValueKey('ear-split-pill'), onTap: onAudio, borderRadius: radius,
              child: Container(constraints: const BoxConstraints(minHeight: 44, minWidth: 44),
                  alignment: Alignment.center, padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  child: Text(speaker ? c.audioMode.shortLabel : c.settings.earSplit.shortLabel,
                      maxLines: 1, overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: audioColor)))),
        )),
      ])),
    );
  }
}

class MobileBottomDock extends StatelessWidget {
  const MobileBottomDock({super.key, required this.controller, required this.onToggle});
  final AppController controller;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final skin = AppTheme.of(context);
    final compact = MediaQuery.sizeOf(context).height < 640 || MediaQuery.textScalerOf(context).scale(1) >= 1.4;
    return ColoredBox(color: skin.surface, child: SafeArea(top: false, child: Container(
      decoration: BoxDecoration(border: Border(top: BorderSide(color: skin.border))),
      padding: EdgeInsets.fromLTRB(10, compact ? 5 : 7, 10, compact ? 6 : 9),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        DirectionFilterSelector(key: const ValueKey('direction-filter-segmented'), controller: controller,
            compact: compact),
        SizedBox(height: compact ? 5 : 7),
        _StartStopButton(controller: controller, onToggle: onToggle, compact: compact),
      ]),
    )));
  }
}
