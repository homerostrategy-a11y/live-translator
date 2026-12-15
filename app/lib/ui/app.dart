import 'dart:async';
import 'dart:ui' as ui show AppExitResponse;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../config/settings.dart';
import 'appearance_sheet.dart';
import 'controller.dart';
import 'ear_controls.dart';
import 'history_view.dart';
import 'home_controls.dart';
import 'live_view.dart';
import 'partner_view.dart';
import 'settings_view.dart';
import 'theme.dart';
import 'transcript_views.dart';

export 'home_controls.dart' show clockText;

class LiveTranslatorApp extends StatefulWidget {
  const LiveTranslatorApp({super.key, required this.controller});

  final AppController controller;

  @override
  State<LiveTranslatorApp> createState() => _LiveTranslatorAppState();
}

class _LiveTranslatorAppState extends State<LiveTranslatorApp> {
  AppController get controller => widget.controller;
  late final AppLifecycleListener _lifecycle;
  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onExitRequested: () async {
      await controller.stopForExit();
      return ui.AppExitResponse.exit;
    });
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: controller.skinNotifier,
        builder: (context, home) => MaterialApp(
          title: 'Live Translator 2',
          debugShowCheckedModeBanner: false,
          theme: AppTheme.themeFor(controller.settings.appSkin),
          home: home,
        ),
        child: HomePage(controller: controller),
      );
}

class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.controller});
  final AppController controller;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  AppController get c => widget.controller;
  bool _confirming = false;

  void _open(Widget page) => unawaited(Navigator.push(context, MaterialPageRoute<void>(builder: (_) => page)));
  void _partner([String? turnId]) => _open(PartnerView(controller: c, turnId: turnId));
  void _appearance() => unawaited(showAppearanceSheet(context, c));
  void _settings([int tab = 0]) {
    if (c.canOpenSettings) unawaited(showSettingsSheet(context, c, initialTab: tab));
  }

  void _toggle() {
    if (c.running) {
      unawaited(c.stop());
    } else if (!c.busy) {
      unawaited(c.start());
    }
  }

  Future<void> _confirmBack() async {
    if (_confirming) return;
    _confirming = true;
    final session = c.session;
    try {
      final exit = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(c.demoSelected ? 'Offline Demo Active' : 'Live Translation Active'),
          content: Text(c.demoSelected ? 'An offline demo session is running.' :
              'A live translation session is running. Stop translation and save the transcript before leaving?'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Keep Translating')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Stop & Exit')),
          ],
        ),
      );
      if (exit != true || !mounted || c.session != session) return;
      await c.stop();
      if (mounted && c.session == session && c.unsavedLines == 0) await SystemNavigator.pop();
    } finally {
      _confirming = false;
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: c,
        builder: (context, _) {
          final skin = AppTheme.of(context);
          return PopScope<void>(
            canPop: !c.running && !c.stopping,
            onPopInvokedWithResult: (didPop, _) {
              if (!didPop && (c.running || c.stopping)) unawaited(_confirmBack());
            },
            child: CallbackShortcuts(
              bindings: {
                if (c.isWindows) ...{
                  const SingleActivator(LogicalKeyboardKey.keyS, control: true, shift: true, includeRepeats: false):
                      _toggle,
                  const SingleActivator(LogicalKeyboardKey.f8, includeRepeats: false): c.toggleSingleMicDirection,
                  const SingleActivator(LogicalKeyboardKey.keyK, control: true, shift: true, includeRepeats: false):
                      _appearance,
                },
              },
              child: Focus(autofocus: true, child: LayoutBuilder(builder: (context, box) {
                final wide = box.maxWidth >= 820;
                final scale = c.settings.transcriptFontScale.factor;
                final mode = c.settings.transcriptViewModeFor(wide: wide);
                final view = ListenableBuilder(listenable: c.transcriptUpdates, builder: (_, _) => switch (mode) {
                  TranscriptViewMode.speakers => SpeakersView(session: c.session, fontScale: scale,
                      directionFilter: c.directionFilter, onShowPartner: _partner),
                  TranscriptViewMode.bubbles => BubblesView(session: c.session, fontScale: scale,
                      directionFilter: c.directionFilter, onShowPartner: (turn) => _partner(turn?.id)),
                  TranscriptViewMode.faceToFace => SplitView(session: c.session, fontScale: scale,
                      directionFilter: c.directionFilter, onShowPartner: (turn) => _partner(turn?.id)),
                });
                final transcript = LayoutBuilder(builder: (context, pane) => Column(children: [
                  ConstrainedBox(
                    constraints: BoxConstraints(maxHeight: pane.maxHeight * 0.45),
                    child: SingleChildScrollView(child: Column(crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                      if (c.running && (c.session!.autoEchoGuardActive || c.session!.isMicPausedBySpeaker))
                        Container(key: const ValueKey('speaker-echo-guard-banner'),
                            color: skin.accentWarn.withValues(alpha: 0.14),
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                            child: Row(children: [
                              Icon(Icons.volume_up_outlined, size: 15, color: skin.accentWarn),
                              const SizedBox(width: 6),
                              Expanded(child: Text(c.session!.autoEchoGuardActive
                                  ? 'Output changed — Echo Guard enabled (tap Speaker to switch back)'
                                  : 'Listening muted while speaker plays (Echo Guard active)',
                                  style: TextStyle(fontSize: 11.5, color: skin.accentWarn,
                                      fontWeight: FontWeight.w600))),
                            ])),
                      if (c.session case final s?) callStateLine(context, s),
                      if (c.infoNotice case final message?) ColoredBox(
                        color: skin.accentPrimary.withValues(alpha: 0.12),
                        child: Padding(padding: const EdgeInsets.only(left: 12), child: Row(children: [
                          Icon(Icons.info_outline, size: 18, color: skin.accentPrimary),
                          const SizedBox(width: 8),
                          Expanded(child: Text(message, style: TextStyle(color: skin.textPrimary, fontSize: 13))),
                          IconButton(tooltip: 'Dismiss notice', onPressed: c.clearInfoNotice,
                              icon: const Icon(Icons.close, size: 18)),
                        ])),
                      ),
                      if (c.error case final message?) ColoredBox(
                        color: skin.accentDanger.withValues(alpha: 0.14),
                        child: Padding(padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                            child: Row(children: [
                              Expanded(child: Text(message, style: TextStyle(color: skin.errorText))),
                              if (c.missingKeyError) TextButton(onPressed: () => _settings(3),
                                  child: const Text('Open Keys')),
                            ])),
                      ),
                      if (!wide && c.session?.stopped == true) ColoredBox(
                        color: skin.surfaceAlt,
                        child: Padding(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                            child: Text(stoppedStatus(c), style: TextStyle(fontSize: 12, color: skin.textPrimary))),
                      ),
                    ])),
                  ),
                  Expanded(child: view),
                ]));
                return Scaffold(
                  resizeToAvoidBottomInset: false,
                  appBar: _appBar(skin, box, wide, mode),
                  body: SafeArea(top: false, bottom: wide, child: wide
                      ? Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                          SizedBox(width: 360, child: ControlSidebar(controller: c, onToggle: _toggle,
                              onAppearance: _appearance, onSettings: _settings)),
                          VerticalDivider(width: 1, color: skin.border),
                          Expanded(child: transcript),
                        ])
                      : Column(children: [
                          CompactTopStrip(controller: c, onModels: _settings,
                              onAudio: () => unawaited(showQuickEarSheet(context, c, onAllAudio: () => _settings(1)))),
                          Expanded(child: transcript),
                        ])),
                  bottomNavigationBar: wide ? null : MobileBottomDock(controller: c, onToggle: _toggle),
                );
              })),
            ),
          );
        },
      );

  AppBar _appBar(AppSkinPalette skin, BoxConstraints box, bool wide, TranscriptViewMode mode) {
    final narrow = box.maxWidth < 360;
    IconData viewIcon(TranscriptViewMode mode) => switch (mode) {
      TranscriptViewMode.speakers => Icons.grid_view,
      TranscriptViewMode.bubbles => Icons.chat_bubble_outline,
      TranscriptViewMode.faceToFace => Icons.splitscreen,
    };
    final title = wide || (box.maxWidth >= 440 && MediaQuery.textScalerOf(context).scale(1) <= 1.25);
    final (dot, status) = c.error != null || c.session?.refusal != null
        ? (skin.accentDanger, 'Translation error')
        : c.stopping ? (skin.accentWarn, 'Stopping translation')
        : c.running && c.session!.recognizerDown ? (skin.accentWarn, 'Reconnecting to speech service')
        : c.running ? (skin.accentThem, 'Translation running') : (skin.textSecondary, 'Ready to translate');
    final compactAction = wide ? null : IconButton.styleFrom(
        minimumSize: const Size.square(44), fixedSize: const Size.square(44), visualDensity: VisualDensity.standard,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap, padding: EdgeInsets.zero);
    Widget action(IconData icon, String tooltip, VoidCallback? tap, {Key? key}) => IconButton(
      key: key, tooltip: tooltip, onPressed: tap, icon: Icon(icon),
      style: compactAction,
      iconSize: wide ? 22 : (narrow ? 18 : 20),
    );
    return AppBar(
      toolbarHeight: wide ? null : (box.maxHeight < 640 ? 46 : 50),
      backgroundColor: skin.surface,
      bottom: PreferredSize(preferredSize: const Size.fromHeight(1), child: Container(height: 1, color: skin.border)),
      titleSpacing: wide ? null : (narrow ? 4 : 8),
      title: Row(children: [
        Semantics(label: status, container: true, child: Container(
          width: wide ? 10 : 8, height: wide ? 10 : 8, decoration: BoxDecoration(
          color: dot, shape: BoxShape.circle,
          boxShadow: c.running ? [BoxShadow(color: dot.withValues(alpha: 0.45), blurRadius: 7, spreadRadius: 1)] : null,
        ))),
        SizedBox(width: wide ? 8 : 6),
        if (c.session?.recordingActive == true) ...[
          Semantics(label: 'Recording microphone audio', container: true, excludeSemantics: true,
            child: Tooltip(message: 'Recording microphone audio locally', child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
              decoration: BoxDecoration(color: skin.accentDanger.withValues(alpha: .14),
                  borderRadius: BorderRadius.circular(skin.pillRadius)),
              child: SizedBox(width: 25, child: FittedBox(fit: BoxFit.scaleDown, child: Text('REC',
                  style: TextStyle(color: skin.accentDanger, fontSize: 11, fontWeight: FontWeight.w800)))),
            ))),
          const SizedBox(width: 5),
        ],
        if (title) ...[
          Flexible(child: Text('Live Translator 2', maxLines: 1, overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: wide ? 19 : 15, fontWeight: FontWeight.w700, color: skin.textPrimary,
                  fontFamily: skin.headingFontFamily, fontFamilyFallback: skin.headingFontFallback))),
          SizedBox(width: wide ? 8 : 6),
        ],
        Flexible(child: Container(
          padding: EdgeInsets.symmetric(horizontal: wide ? 8 : 6, vertical: wide ? 3 : 2),
          decoration: BoxDecoration(color: skin.accentYou.withValues(alpha: skin.isLight ? 0.12 : 0.16),
              borderRadius: BorderRadius.circular(skin.pillRadius),
              border: Border.all(color: skin.accentYou.withValues(alpha: 0.55))),
          child: Text('EN ↔ 中文', maxLines: 1, overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: skin.accentYou)),
        )),
      ]),
      actions: [
        action(Icons.co_present_outlined, 'Show Partner', _partner),
        action(Icons.history, c.isCallActive ? 'History (read-only during call)' : 'History',
            c.canOpenHistory ? () => _open(HistoryView(controller: c)) : null, key: const ValueKey('open-history-btn')),
        PopupMenuButton<TranscriptViewMode>(
          key: const ValueKey('view-mode-menu-btn'), tooltip: 'Layout View Mode', initialValue: mode,
          icon: Icon(viewIcon(mode)), iconSize: wide ? 22 : (narrow ? 18 : 20),
          padding: wide ? const EdgeInsets.all(8) : EdgeInsets.zero,
          style: compactAction,
          onSelected: (m) {
            unawaited(HapticFeedback.selectionClick());
            final error = c.setTranscriptViewMode(m);
            if (error != null) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(error)));
          },
          itemBuilder: (_) => [
            for (final m in TranscriptViewMode.values) PopupMenuItem(value: m, child: Row(
              mainAxisSize: MainAxisSize.min, children: [
                Icon(viewIcon(m), size: 18), const SizedBox(width: 8), Flexible(child: Text(m.label)),
                if (m == mode) ...[const SizedBox(width: 8), Icon(Icons.check, size: 16, color: skin.accentPrimary)],
              ],
            )),
          ],
        ),
        action(Icons.palette_outlined, 'Appearance & Skins', _appearance, key: const ValueKey('skin-picker-btn')),
        action(Icons.tune, 'Settings', c.canOpenSettings ? _settings : null),
      ],
    );
  }
}
