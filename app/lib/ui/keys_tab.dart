import 'package:flutter/material.dart';

import '../config/keys.dart';
import '../config/settings.dart';
import 'controller.dart';
import 'theme.dart';

class KeyStatusChip extends StatelessWidget {
  const KeyStatusChip({super.key, required this.saved});
  final bool saved;

  @override
  Widget build(BuildContext context) {
    final skin = AppTheme.of(context), color = saved ? skin.accentThem : skin.accentWarn;
    return Align(alignment: Alignment.centerLeft, child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(color: color.withValues(alpha: 0.16), borderRadius: BorderRadius.circular(6)),
      child: Text(saved ? 'Key saved' : 'Key missing',
          style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: color)),
    ));
  }
}

class KeysProfileForm extends StatefulWidget {
  const KeysProfileForm({super.key, required this.controller, this.onDirtyChanged});
  final AppController controller;
  final ValueChanged<bool>? onDirtyChanged;
  @override
  KeysProfileFormState createState() => KeysProfileFormState();
}

class KeysProfileFormState extends State<KeysProfileForm> with AutomaticKeepAliveClientMixin {
  AppController get c => widget.controller;
  final alibaba = TextEditingController(), gemini = TextEditingController(), openrouter = TextEditingController();
  final _advancedStorage = PageStorageBucket();
  late final stock = TextEditingController(text: c.keys.stockVoice);
  late final enrolled = TextEditingController(text: c.keys.selfVoiceId);
  late final workspace = TextEditingController(text: c.keys.workspaceId);
  late String region = c.keys.region;
  late bool rights = c.keys.voiceRightsConfirmedSelf;
  bool clearAlibaba = false, clearGemini = false, clearOpenRouter = false, workspaceEdited = false;
  String? message;
  bool isError = false;

  @override
  bool get wantKeepAlive => true;

  @override
  void dispose() {
    for (final field in [alibaba, gemini, openrouter, stock, enrolled, workspace]) { field.dispose(); }
    super.dispose();
  }

  bool get _dirty => clearAlibaba || clearGemini || clearOpenRouter ||
      alibaba.text.isNotEmpty || gemini.text.isNotEmpty || openrouter.text.isNotEmpty ||
      region != c.keys.region || stock.text != c.keys.stockVoice || enrolled.text != c.keys.selfVoiceId ||
      workspace.text != c.keys.workspaceId || rights != c.keys.voiceRightsConfirmedSelf;

  void _edited([VoidCallback? change]) {
    setState(() { change?.call(); message = null; });
    widget.onDirtyChanged?.call(_dirty);
  }

  bool saveNow() {
    final clearing = clearAlibaba;
    final problem = c.saveKeys((store) => store.saveProfile(apiKey: alibaba.text, clearAlibaba: clearAlibaba,
        region: region, stockVoice: stock.text, selfVoiceId: enrolled.text, voiceRightsConfirmedSelf: rights,
        workspaceId: workspaceEdited ? workspace.text : null,
        geminiApiKey: gemini.text, clearGemini: clearGemini,
        openrouterApiKey: openrouter.text, clearOpenRouter: clearOpenRouter));
    if (problem == null) {
      for (final field in [alibaba, gemini, openrouter]) { field.clear(); }
      stock.text = c.keys.stockVoice;
      enrolled.text = c.keys.selfVoiceId;
      workspace.text = c.keys.workspaceId;
      region = c.keys.region;
      rights = c.keys.voiceRightsConfirmedSelf;
      clearAlibaba = clearGemini = clearOpenRouter = workspaceEdited = false;
    }
    setState(() {
      isError = problem != null;
      message = problem ?? (clearing && c.keys.source == KeySource.liveTranslator1 && c.keys.hasKey
          ? 'Local key cleared. Using the read-only Alibaba key of Live Translator 1.' : 'Profile saved.');
    });
    widget.onDirtyChanged?.call(_dirty);
    return problem == null;
  }

  Widget _field(String key, String label, TextEditingController field, {bool secret = false, bool? saved,
      String? hint, bool enabled = true}) => Padding(padding: const EdgeInsets.only(top: 12), child: Column(
    crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Text(label),
      if (saved != null) KeyStatusChip(saved: saved),
      Semantics(key: PageStorageKey(key), label: label, child: TextField(
          key: ValueKey(key), controller: field, enabled: enabled && !c.busy,
          obscureText: secret, enableSuggestions: false, autocorrect: false, maxLines: 1,
          decoration: InputDecoration(hintText: hint), onChanged: (_) {
            if (identical(field, workspace)) workspaceEdited = true;
            _edited();
          })),
    ],
  ));

  Widget _clearKey(String provider, TextEditingController field, bool clear, ValueChanged<bool> change) =>
      CheckboxListTile(contentPadding: EdgeInsets.zero, title: Text('Clear $provider key'), value: clear,
          onChanged: c.busy ? null : (v) => _edited(() {
            change(v == true);
            if (v == true) field.clear();
          }));

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final keys = c.keys;
    final width = MediaQuery.sizeOf(context).width;
    const regions = {'cn-beijing': 'China (Beijing · No VPN)', 'ap-southeast-1': 'Singapore (Intl)'};
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (keys.source == KeySource.liveTranslator1) const Text('Using the profile of Live Translator 1 (read only).'),
      if (!keys.hasKeyFor(c.settings.engine)) Text('Add the key below to use ${c.settings.engine.title}.'),
      const Text('Leave an API key blank to keep its saved value.'),
      if (c.keyStore.lastError case final error?) Text(error, style: TextStyle(color: AppTheme.of(context).errorText)),
      _field('key-field', 'Alibaba Model Studio API Key', alibaba, secret: true, saved: keys.hasKey,
          enabled: !clearAlibaba),
      if (keys.hasKey) _clearKey('Alibaba', alibaba, clearAlibaba, (v) => clearAlibaba = v),
      _field('gemini-key-field', 'Google AI Studio API Key', gemini, secret: true, saved: keys.hasGeminiKey,
          enabled: !clearGemini),
      if (keys.hasGeminiKey) _clearKey('Gemini', gemini, clearGemini, (v) => clearGemini = v),
      _field('openrouter-key-field', 'OpenRouter API Key', openrouter, secret: true, saved: keys.hasOpenRouterKey,
          enabled: !clearOpenRouter),
      if (keys.hasOpenRouterKey) _clearKey('OpenRouter', openrouter, clearOpenRouter, (v) => clearOpenRouter = v),
      _field('self-voice-id-field', 'Your Enrolled Qwen Voice ID', enrolled),
      CheckboxListTile(key: const ValueKey('self-rights-checkbox'), contentPadding: EdgeInsets.zero, value: rights,
          title: const Text('I confirm rights to clone my own voice'),
          onChanged: c.busy ? null : (v) => _edited(() => rights = v == true)),
      PageStorage(bucket: _advancedStorage, child: ExpansionTile(
          key: const ValueKey('keys-advanced-tile'), tilePadding: EdgeInsets.zero,
          title: const Text('Advanced Alibaba settings'), expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('Alibaba Region'),
            DropdownButton<String>(key: const ValueKey('alibaba-region'), value: region,
                isExpanded: true, itemHeight: null, menuWidth: width < 400 ? width - 16 : null,
                items: [
                  if (!regions.containsKey(region))
                    DropdownMenuItem(value: region, enabled: false, child: Text(region)),
                  for (final r in regions.entries) DropdownMenuItem(value: r.key, child: Text(r.value)),
                ], onChanged: c.busy ? null : (v) { if (v != null) _edited(() => region = v); }),
            _field('stock-voice-field', 'Qwen Stock Voice', stock, hint: 'Tina'),
            _field('workspace-id-field', 'Alibaba Workspace ID (optional)', workspace),
          ])),
      if (c.busy) const Text('Stop the conversation to edit keys.'),
      Align(alignment: Alignment.centerLeft, child: FilledButton(onPressed: c.busy ? null : saveNow,
          child: const Text('Save'))),
      if (message != null) Text(message!, style: isError ? TextStyle(color: AppTheme.of(context).errorText) : null),
    ]);
  }
}
