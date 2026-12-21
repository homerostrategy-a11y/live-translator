import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:local_audio_stream/local_audio_stream.dart';

import '../config/settings.dart';
import '../pipeline/language.dart';
import '../providers/alibaba/qwen_live.dart';
import '../providers/google/gemini_live.dart';
import '../providers/openrouter/openrouter_models.dart';
import 'appearance_sheet.dart';
import 'controller.dart';
import 'ear_controls.dart';
import 'device_check_summary.dart';
import 'keys_tab.dart';
import 'recording_usage.dart';
import 'theme.dart';

Future<void> showSettingsSheet(BuildContext context, AppController controller, {int initialTab = 0}) =>
    Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => SettingsView(controller: controller, initialTab: initialTab)));

class SettingsView extends StatefulWidget {
  const SettingsView({super.key, required this.controller, this.initialTab = 0});
  final AppController controller;
  final int initialTab;

  @override
  State<SettingsView> createState() => _SettingsViewState();
}

class _GlossaryRow {
  _GlossaryRow(String english, String mandarin)
      : en = TextEditingController(text: english), zh = TextEditingController(text: mandarin);
  final TextEditingController en, zh;
  void dispose() { en.dispose(); zh.dispose(); }
}

class _SettingsViewState extends State<SettingsView> {
  AppController get c => widget.controller;
  final _keysForm = GlobalKey<KeysProfileFormState>();
  bool _keysDirty = false, _glossaryDirty = false, _confirmingExit = false;
  late final _rows = [for (final e in c.glossary.entries) _GlossaryRow(e.key, e.value)];
  late List<(String, String)> _savedRows = [for (final e in c.glossary.entries) (e.key, e.value)];
  late final List<PlaybackDeviceInfo> _devices = c.isWindows ? c.outputDevices() : [];
  String? _smoothnessError, _engineError, _audioModeError;
  String? _glossaryMessage, _modelError, _audioError;

  @override
  void dispose() {
    for (final row in _rows) { row.dispose(); }
    super.dispose();
  }

  String? _glossaryError() {
    final seen = <String>{};
    for (final row in _rows) {
      final en = row.en.text.trim(), zh = row.zh.text.trim();
      if (en.isEmpty != zh.isEmpty) return 'Enter both English and Mandarin for each term.';
      if (en.isNotEmpty && !seen.add(en)) return 'Each English term needs a single Mandarin translation.';
    }
    return null;
  }

  bool _saveGlossary() {
    final pairs = {for (final row in _rows)
      if (row.en.text.trim().isNotEmpty && row.zh.text.trim().isNotEmpty) row.en.text.trim(): row.zh.text.trim()};
    final problem = _glossaryError() ?? c.saveGlossary(pairs);
    setState(() {
      _glossaryMessage = problem ?? 'Glossary saved: ${pairs.length} terms.';
      if (problem == null) {
        _savedRows = _rowValues;
        _glossaryDirty = false;
      }
    });
    return problem == null;
  }

  void _modelsChanged(AppSettings s) {
    final problem = c.saveSettings(s);
    setState(() => _modelError = problem);
  }

  bool get _hasUnsavedChanges => _keysDirty || _glossaryDirty;
  List<(String, String)> get _rowValues => [for (final row in _rows) (row.en.text, row.zh.text)];

  Future<void> _confirmExit(BuildContext tabContext) async {
    if (_confirmingExit) return;
    _confirmingExit = true;
    try {
      final save = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
        scrollable: true, title: const Text('Unsaved Changes'),
        content: const Text('Save your edits before leaving Settings?'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Keep Editing')),
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Discard')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Save & Exit')),
        ],
      ));
      if (save == null || !tabContext.mounted) return;
      if (save) {
        final tabs = DefaultTabController.of(tabContext);
        final invalid = _glossaryDirty ? _glossaryError() : null;
        if (invalid != null) {
          setState(() => _glossaryMessage = invalid);
          tabs.animateTo(2);
          return;
        }
        if (_keysDirty && _keysForm.currentState?.saveNow() != true) {
          tabs.animateTo(3);
          return;
        }
        if (_glossaryDirty && !_saveGlossary()) {
          tabs.animateTo(2);
          return;
        }
      }
      Navigator.pop(tabContext);
    } finally {
      _confirmingExit = false;
    }
  }

  @override
  Widget build(BuildContext context) => DefaultTabController(
    length: 4, initialIndex: widget.initialTab,
    child: ListenableBuilder(listenable: c, builder: (context, _) {
      final skin = AppTheme.of(context);
      final scrollTabs = MediaQuery.sizeOf(context).width < 400 && MediaQuery.textScalerOf(context).scale(1) >= 1.35;
      return PopScope<void>(
        canPop: !_hasUnsavedChanges,
        onPopInvokedWithResult: (didPop, _) { if (!didPop && _hasUnsavedChanges) unawaited(_confirmExit(context)); },
        child: Scaffold(
          backgroundColor: skin.surface,
          appBar: AppBar(
            leading: BackButton(key: const ValueKey('close-settings-sheet'),
                onPressed: () => unawaited(Navigator.maybePop(context))),
            title: const Text('Settings'),
            actions: [Padding(padding: const EdgeInsetsDirectional.only(end: 8),
              child: OutlinedButton.icon(key: const ValueKey('settings-skin-btn'),
                  style: OutlinedButton.styleFrom(shape: const StadiumBorder()),
                  onPressed: () => showAppearanceSheet(context, c), icon: const Icon(Icons.palette_outlined, size: 16),
                  label: const Text('Skins')))],
            bottom: TabBar(
              isScrollable: scrollTabs, tabAlignment: scrollTabs ? TabAlignment.start : TabAlignment.fill,
              labelPadding: EdgeInsets.symmetric(horizontal: scrollTabs ? 12 : 4),
              labelColor: skin.accentPrimary, unselectedLabelColor: skin.textSecondary,
              indicatorColor: skin.accentPrimary,
              labelStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
              tabs: const [
                Tab(icon: Icon(Icons.auto_awesome, size: 18), text: 'Models'),
                Tab(icon: Icon(Icons.headphones, size: 18), text: 'Audio'),
                Tab(icon: Icon(Icons.book_outlined, size: 18), text: 'Glossary'),
                Tab(icon: Icon(Icons.key, size: 18), text: 'Keys'),
              ],
            ),
          ),
          body: SafeArea(top: false, child: TabBarView(children: [
            _models(skin, context), _audio(skin), _glossary(skin), _keys(skin),
          ])),
        ),
      );
    }),
  );

  Widget _page(String tab, List<Widget> cards) => SingleChildScrollView(
    key: PageStorageKey(tab),
    padding: const EdgeInsets.fromLTRB(16, 14, 16, 20),
    child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      for (final (i, card) in cards.indexed) ...[if (i > 0) const SizedBox(height: 12), card],
    ]),
  );

  Widget _infoCard(AppSkinPalette skin, String title, List<Widget> children, {Widget? trailing}) => Material(
    color: skin.surfaceAlt, clipBehavior: Clip.antiAlias,
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(skin.cardRadius),
        side: BorderSide(color: skin.border)),
    child: Padding(padding: const EdgeInsets.all(12), child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [Expanded(child: Text(title,
            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: skin.textPrimary))), ?trailing]),
        const SizedBox(height: 8), ...children,
      ],
    )),
  );

  Widget _models(AppSkinPalette skin, BuildContext tabContext) {
    final s = c.settings;
    final active = c.running || c.stopping ? c.activeEngine : null;
    final textOnly = s.engine == EngineChoice.openrouterText;
    final voiceEngine = active == EngineChoice.qwenLive || active == EngineChoice.gemini4Live ? active : s.engine;
    final showQwen = s.engine == EngineChoice.qwenLive || active == EngineChoice.qwenLive;
    final showGemini = s.engine == EngineChoice.gemini4Live || active == EngineChoice.gemini4Live;
    VoicePolicy policyFor(EngineChoice engine) => VoicePolicy.fromProfile(c.keys, s, engine: engine,
        otherSpeakerConsent: active == engine && c.otherSpeakerConsent);
    final qwen = policyFor(EngineChoice.qwenLive), gemini = policyFor(EngineChoice.gemini4Live);
    final enrolled = qwen.selfVoiceId.isNotEmpty, canEnroll = enrolled && qwen.selfRightsConfirmed;
    String heading(EngineChoice engine) =>
        c.running && active != engine ? '${engine.title} · Next Start' : engine.title;
    String geminiVoice(Lang source) => gemini.copiesGeminiVoice(source, c.directionFilter)
        ? 'Voice copying (live)' : 'Stock voice ($geminiStockVoice)';
    void openKeys() => DefaultTabController.of(tabContext).animateTo(3);
    final info = c.engineInfo;
    final when = c.running || c.stopping ? 'Running now' : 'Next Start runs';
    final width = MediaQuery.sizeOf(tabContext).width;
    final menuWidth = width < 400 ? width - 16 : null;
    return _page('Models', [
      _infoCard(skin, 'Translation engine (both directions)', [
        DropdownButton<EngineChoice>(key: const ValueKey('engine-picker'), isExpanded: true, value: s.engine,
          itemHeight: null,
          menuWidth: menuWidth,
          style: Theme.of(tabContext).textTheme.bodyMedium?.copyWith(color: skin.textPrimary, height: 1.2),
          // Using the same wrapped label for the button and the popup keeps its selected row within the screen.
          items: [for (final e in EngineChoice.values) DropdownMenuItem(value: e, child: Text(e.label))],
          onChanged: (e) {
            if (e == null) return;
            final problem = c.setEngine(e);
            setState(() => _engineError = problem);
          },
        ),
        if (_engineError case final msg?) Text(msg, style: TextStyle(color: skin.errorText)),
      ]),
      _infoCard(skin, 'What runs', [
        Text('$when: ${info.title}', key: const ValueKey('what-runs-title')),
        Text(info.detail, key: const ValueKey('what-runs-detail'), style: TextStyle(color: skin.textSecondary)),
      ]),
      if (showQwen) _infoCard(skin, heading(EngineChoice.qwenLive), [
        KeyStatusChip(saved: c.keys.hasKey),
        const Text('Model: $qwenLiveModel'),
        Text('Region: ${c.keys.region}'),
        Text('Your voice to them: ${qwen.forQwen(Lang.en, c.directionFilter).summary}'),
        Text('Their voice to you: ${qwen.forQwen(Lang.zh, c.directionFilter).summary}'),
        const SizedBox(height: 10),
        const Text('Your Voice (EN → 中文)'),
        RadioGroup<bool>(groupValue: qwen.shouldClone(Lang.en),
          onChanged: (v) { if (v != null) _modelsChanged(s.copyWith(useEnrolledQwenVoice: v)); },
          child: Column(children: [
            RadioListTile<bool>(key: const ValueKey('qwen-voice-stock'), value: false,
                contentPadding: EdgeInsets.zero, title: Text('Stock Voice (${c.keys.stockVoice})')),
            RadioListTile<bool>(key: const ValueKey('qwen-voice-enrolled'), value: true, enabled: canEnroll,
                contentPadding: EdgeInsets.zero, title: const Text('My Enrolled Qwen Voice'),
                subtitle: Text([if (enrolled) 'Voice ID: ${qwen.selfVoiceId}',
                  if (!enrolled) 'Set an enrolled Voice ID in Keys.',
                  if (!qwen.selfRightsConfirmed) 'Confirm rights to clone your own voice in Keys.'].join(' '))),
          ]),
        ),
        if (!canEnroll) Align(alignment: Alignment.centerLeft, child: TextButton(
            onPressed: openKeys,
            child: Text(enrolled ? 'Confirm voice rights in Keys' : 'Set enrolled Voice ID in Keys'))),
        if (!c.keys.hasKey) Align(alignment: Alignment.centerLeft, child: OutlinedButton(
            onPressed: openKeys, child: const Text('Add the Alibaba key'))),
        if (voiceEngine == EngineChoice.qwenLive) ..._consentControls(skin, menuWidth, qwen, gemini: false),
      ]),
      if (showGemini) _infoCard(skin, heading(EngineChoice.gemini4Live), [
        KeyStatusChip(saved: c.keys.hasGeminiKey),
        const Text('Model: $geminiLiveModel'),
        Text('Your voice to them: ${geminiVoice(Lang.en)}'),
        Text('Their voice to you: ${geminiVoice(Lang.zh)}'),
        const SizedBox(height: 4),
        Text('Gemini uses Kore until both speakers agree to voice copying on this microphone.',
            style: TextStyle(color: skin.textSecondary)),
        SwitchListTile(key: const ValueKey('clone-self-switch'), contentPadding: EdgeInsets.zero,
            title: const Text('Clone my voice on Gemini 4 EN → ZH'), value: gemini.shouldClone(Lang.en),
            subtitle: Text(gemini.selfRightsConfirmed ? 'Uses your live voice when copying is enabled' :
                'Confirm rights to clone your own voice in Keys.'),
            onChanged: gemini.selfRightsConfirmed ? (v) => _modelsChanged(s.copyWith(copySelfOnGemini: v)) : null),
        if (!c.keys.hasGeminiKey) Align(alignment: Alignment.centerLeft, child: OutlinedButton(
            onPressed: openKeys, child: const Text('Add the Google AI Studio key'))),
        if (voiceEngine == EngineChoice.gemini4Live) ..._consentControls(skin, menuWidth, gemini, gemini: true),
      ]),
      if (textOnly) _openRouterCard(skin, menuWidth, openKeys),
      _infoCard(skin, 'Recordings', [
        RecordingUsage(controller: c),
        SwitchListTile(contentPadding: EdgeInsets.zero, title: const Text("Record each call's microphone audio"),
            subtitle: const Text('Microphone recording is off by default for new installs. Text transcripts stay '
                'in History on this device until you delete them; saved audio (translated voice clips and optional '
                'microphone recordings) is pruned automatically after 14 days or 1.5 GB '
                '(latest call under 14 days kept).\n\n'
                'When enabled, the app saves both voices in one 16 kHz WAV (about 115 MB per hour) in its sessions '
                'folder on this device. Delete in History removes only the files on the device where it is pressed. '
                'Recordings copied off the device (from the phone to the PC, over USB) are separate copies.'),
            value: s.saveSourceAudio, onChanged: (v) => _modelsChanged(s.copyWith(saveSourceAudio: v))),
        if (c.running) Text(switch ((c.session!.recordingActive, s.saveSourceAudio)) {
          (true, _) => 'Recording this conversation now. Switching off stops recording immediately.',
          (false, true) => 'Recording is off for this conversation. Turning it on takes effect on the next Start.',
          (false, false) => 'Recording is off for this conversation.',
        }, key: const ValueKey('recording-live-note'), style: TextStyle(color: skin.textSecondary)),
        if (_modelError != null)
          Text(_modelError!, style: TextStyle(color: skin.errorText)),
      ]),
      _infoCard(skin, 'About', [
        Text('Live Translator 2 $appVersion', style: TextStyle(color: skin.textPrimary)),
        Text('Select Offline Demo to try a silent, scripted conversation.\n'
            'Calls are kept in ${c.paths.sessionsDir.path}'),
      ]),
    ]);
  }

  Widget _openRouterCard(AppSkinPalette skin, double? menuWidth, VoidCallback openKeys) {
    final s = c.settings;
    Widget picker(String key, String label, List<OpenRouterTextModel> models, OpenRouterTextModel chosen,
        AppSettings Function(String id) select) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      InputDecorator(decoration: InputDecoration(labelText: label, border: const OutlineInputBorder()),
        child: DropdownButtonHideUnderline(child: DropdownButton<String>(key: ValueKey(key), value: chosen.id,
          isExpanded: true, isDense: false, itemHeight: null, menuWidth: menuWidth,
          items: [for (final m in models) DropdownMenuItem(value: m.id, child: Text(m.label,
              maxLines: 2, overflow: TextOverflow.ellipsis))],
          onChanged: (id) { if (id != null) _modelsChanged(select(id)); },
        )),
      ),
      Padding(padding: const EdgeInsets.only(top: 4, left: 2), child: Text(chosen.needsZdrOff
          ? '${chosen.note} It answers only when zero data retention is off for it in the '
              'OpenRouter account (openrouter.ai, Settings, Privacy).' : chosen.note,
          style: TextStyle(fontSize: 11, color: chosen.needsZdrOff ? skin.accentWarn : skin.textSecondary))),
    ]);
    return _infoCard(skin, 'OpenRouter transcription (text only)', [
      Text('One model writes down each finished sentence and another translates it. Nothing is spoken. '
          'If a model fails, the default is tried once for that sentence. The default has a backup too.',
          style: TextStyle(fontSize: 12, color: skin.textSecondary, height: 1.35)),
      const SizedBox(height: 14),
      picker('transcribe-stt-picker', 'Writes down the speech', OpenRouterTextModels.stt,
          OpenRouterTextModels.sttInfo(s.openrouterSttModel), (id) => s.copyWith(openrouterSttModel: id)),
      const SizedBox(height: 16),
      picker('transcribe-translator-picker', 'Translates the text', OpenRouterTextModels.translators,
          OpenRouterTextModels.translatorInfo(s.openrouterTranslatorModel),
          (id) => s.copyWith(openrouterTranslatorModel: id)),
      if (!c.keys.hasOpenRouterKey) Align(alignment: Alignment.centerLeft, child: TextButton.icon(
          onPressed: openKeys, icon: const Icon(Icons.key, size: 15), label: const Text('Add the OpenRouter key'))),
    ], trailing: KeyStatusChip(saved: c.keys.hasOpenRouterKey));
  }

  Future<void> _toggleConsent(bool enabled) async {
    if (!enabled) {
      c.setOtherSpeakerConsent(false);
      return;
    }
    final session = c.session;
    final yes = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
      scrollable: true, insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
      title: const Text('Clone Other Speaker Voice?'),
      content: const Text('Turn this ON only if the other speaker explicitly consented to having their voice mimicked '
          'during this call. It resets OFF automatically on the next session.'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Keep OFF')),
        FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Yes, They Consented')),
      ],
    ));
    if (yes == true && mounted && identical(c.session, session)) c.setOtherSpeakerConsent(true);
  }

  Widget _otherConsentSwitch() => SwitchListTile(key: const ValueKey('other-speaker-consent-switch'),
      contentPadding: EdgeInsets.zero, title: const Text('Clone other speaker voice (this session)'),
      subtitle: Text(c.canGrantOtherConsent ? 'Resets OFF every call — turn ON only with explicit consent' :
          'Available once a live conversation starts — resets OFF every call.'),
      value: c.otherSpeakerConsent, onChanged: c.canGrantOtherConsent ? _toggleConsent : null);

  List<Widget> _consentControls(AppSkinPalette skin, double? menuWidth, VoicePolicy p, {required bool gemini}) {
    final copiesOther = gemini ? p.copiesGeminiVoice(Lang.zh, c.directionFilter) :
        p.forQwen(Lang.zh, c.directionFilter).frequency != null;
    return [
      _otherConsentSwitch(),
      if (c.otherSpeakerConsent && !copiesOther)
        Text(switch (c.directionFilter) {
          _ when gemini && !p.selfRightsConfirmed => 'Confirm rights to your own voice in Keys to enable copying.',
          _ when gemini && !p.shouldClone(Lang.en) => 'Enable “Clone my voice” to copy from the shared microphone.',
          DirectionFilter.you =>
              'Paused while direction is set to You only — switch to Them or Both to hear their voice.',
          _ when !p.selfRightsConfirmed =>
              'Paused in Both mode (shared mic): confirm rights to your own voice in Keys, or switch to Them.',
          _ => 'In Both mode, select your enrolled voice or switch to Them to copy only their voice.',
        }, key: const ValueKey('other-consent-inactive-note'), style: TextStyle(color: skin.accentWarn)),
      if (!gemini) ...[
        const Text('Qwen Other-Speaker Clone Frequency'),
        DropdownButton<String>(key: const ValueKey('clone-frequency'), isExpanded: true, itemHeight: null,
            menuWidth: menuWidth,
            value: p.cloneFrequency, items: const [
              DropdownMenuItem(value: 'once', child: Text('once — lock timbre at start')),
              DropdownMenuItem(value: 'always', child: Text('always — adapt every turn')),
            ], onChanged: (v) { if (v != null) _modelsChanged(c.settings.copyWith(cloneFrequency: v)); }),
      ],
    ];
  }

  Widget _audio(AppSkinPalette skin) {
    final device = c.settings.outputDeviceId;
    final width = MediaQuery.sizeOf(context).width;
    return _page('Audio', [
      _infoCard(skin, 'Audio Mode', [
        DropdownButton<AudioRoutingMode>(key: const ValueKey('settings-audio-mode-dropdown'),
          isExpanded: true, itemHeight: null, menuWidth: width < 400 ? width - 16 : null,
          value: c.audioMode,
          items: [for (final mode in AudioRoutingMode.values) DropdownMenuItem(value: mode, child: Text(mode.label))],
          onChanged: (mode) {
            if (mode == null) return;
            final problem = c.setAudioMode(mode);
            setState(() => _audioModeError = problem);
          },
        ),
        Text(c.audioMode == AudioRoutingMode.speakerEchoGuard
            ? 'Recognition pauses while the speaker plays a translation.' : 'You can speak while translations play.',
            style: TextStyle(fontSize: 12, color: skin.textSecondary)),
        if (_audioModeError case final msg?) Text(msg, style: TextStyle(color: skin.errorText)),
      ]),
      _infoCard(skin, 'Earbud Left / Right Split', [EarSplitSelector(controller: c)]),
      _infoCard(skin, 'Audio Delivery Smoothness', [
        DropdownButton<PlaybackSmoothnessMode>(
          key: const ValueKey('settings-smoothness-dropdown'),
          isExpanded: true, value: c.settings.smoothnessMode,
          items: [
            for (final m in PlaybackSmoothnessMode.values)
              DropdownMenuItem(value: m, child: Text(m.label, maxLines: 1, overflow: TextOverflow.ellipsis)),
          ],
          onChanged: (mode) {
            if (mode == null || mode == c.settings.smoothnessMode) return;
            final problem = c.setSmoothnessMode(mode);
            setState(() => _smoothnessError = problem);
          },
        ),
        const SizedBox(height: 6),
        Text(c.settings.smoothnessMode.description, style: TextStyle(fontSize: 12, color: skin.textSecondary)),
        if (_smoothnessError case final msg?) Text(msg, style: TextStyle(color: skin.errorText)),
      ]),
      if (c.isWindows) _infoCard(skin, 'Output device', [
        DropdownButton<String>(isExpanded: true, value: device,
          items: [
            const DropdownMenuItem(value: '', child: Text('System default')),
            if (device.isNotEmpty && !_devices.any((d) => d.id == device))
              DropdownMenuItem(value: device, child: const Text('The saved device (not connected)')),
            for (final d in _devices)
              if (d.id.isNotEmpty) DropdownMenuItem(value: d.id, child: Text(d.name, overflow: TextOverflow.ellipsis)),
          ],
          onChanged: c.busy ? null : (v) {
            final problem = c.saveSettings(c.settings.copyWith(outputDeviceId: v ?? ''));
            setState(() => _audioError = problem);
          },
        ),
        if (_audioError case final msg?) Text(msg, style: TextStyle(color: skin.errorText)),
      ]),
      _infoCard(skin, 'Speakers', [
        SwitchListTile(key: const ValueKey('detect-speakers'), contentPadding: EdgeInsets.zero,
            title: const Text('Detect multiple speakers by voice'),
            subtitle: const Text('On-device voice clustering (works offline; never enables voice cloning)'),
            value: c.settings.detectSpeakers, onChanged: (value) {
              final problem = c.saveSettings(c.settings.copyWith(detectSpeakers: value));
              if (problem != null) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(problem)));
            }),
        if (c.isCallActive) const Text('Changes apply at the next Start.'),
      ]),
      _infoCard(skin, 'Device check', [
        Text(c.running || c.stopping ? 'Available after Stop.' : c.busy ?
            'Checking for ${AppController.checkMs ~/ 1000} s...' :
            'Opens the microphone for ${AppController.checkMs ~/ 1000} s and gives the output only silence.'),
        const SizedBox(height: 8),
        Align(alignment: Alignment.centerLeft, child: OutlinedButton(key: const ValueKey('device-check'),
            onPressed: c.busy ? null : c.checkDevices, child: const Text('Check'))),
        if (c.lastDeviceCheck case final result? when !c.busy)
          DeviceCheckSummary(result: result, details: c.deviceCheck!),
      ]),
    ]);
  }

  Widget _glossary(AppSkinPalette skin) => _page('Glossary', [
    _infoCard(skin, 'Glossary (English → Mandarin)', [
      if (c.glossaryStore.lastError case final message?) Text(message, style: TextStyle(color: skin.accentWarn)),
      const Text('Applied live on Qwen 3.8 (up to 200 terms) and OpenRouter (up to 60 terms). Not used by Gemini 4.',
          key: ValueKey('glossary-engine-note')),
      for (final row in _rows) Padding(key: ObjectKey(row), padding: const EdgeInsets.only(bottom: 8),
        child: Row(children: [
          Expanded(child: TextField(controller: row.en, onChanged: _glossaryEdited,
              decoration: const InputDecoration(labelText: 'English'))),
          const SizedBox(width: 8),
          Expanded(child: TextField(controller: row.zh, onChanged: _glossaryEdited,
              decoration: const InputDecoration(labelText: 'Mandarin'))),
          IconButton(tooltip: 'Remove', icon: const Icon(Icons.close), onPressed: () {
            _rows.remove(row);
            _glossaryEdited();
            WidgetsBinding.instance.addPostFrameCallback((_) => row.dispose());
          }),
        ]),
      ),
      Wrap(spacing: 10, runSpacing: 6, children: [
        OutlinedButton.icon(onPressed: () { _rows.add(_GlossaryRow('', '')); _glossaryEdited(); },
            icon: const Icon(Icons.add), label: const Text('Add term')),
        FilledButton(onPressed: _saveGlossary, child: const Text('Save glossary')),
      ]),
      if (_glossaryMessage case final msg?) Text(msg),
    ]),
  ]);

  Widget _keys(AppSkinPalette skin) => _page('Keys', [
    _infoCard(skin, 'Provider keys', [KeysProfileForm(key: _keysForm, controller: c,
        onDirtyChanged: (dirty) { if (dirty != _keysDirty) setState(() => _keysDirty = dirty); })]),
  ]);

  void _glossaryEdited([String? _]) => setState(() {
    _glossaryDirty = !listEquals(_rowValues, _savedRows);
    _glossaryMessage = null;
  });
}
