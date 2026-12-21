import 'dart:convert';
import 'dart:io';

import '../pipeline/language.dart';
import '../providers/openrouter/openrouter_models.dart';
import '../store/files.dart';
import 'keys.dart';

enum EngineChoice {
  qwenLive('qwen_live', 'Qwen 3.8 LiveTranslate', 'Qwen 3.8', 'Alibaba · no VPN needed in China'),
  gemini4Live('gemini4_live', 'Gemini 4 Live Translate', 'Gemini 4', 'Google · global'),
  openrouterText('openrouter_text', 'OpenRouter Transcription', 'OpenRouter', 'text only, no voice',
      'OpenRouter transcription'),
  offlineDemo('offline_demo', 'Offline Demo', 'Demo', 'No network, no sound');

  const EngineChoice(this.id, this.title, this.shortLabel, this._description, [this._pickerTitle]);
  final String id, title, shortLabel, _description;
  final String? _pickerTitle;
  String get label => '${_pickerTitle ?? title} ($_description)';
}

extension EngineChoiceMeta on EngineChoice {
  static EngineChoice fromId(String? raw) => switch (raw?.trim().toLowerCase()) {
    'gemini4_live' || 'gemini4' || 'gemini' || 'gemini_live' => EngineChoice.gemini4Live,
    'openrouter_text' || 'openrouter' => EngineChoice.openrouterText,
    'offline_demo' || 'demo' || 'mock' => EngineChoice.offlineDemo,
    _ => EngineChoice.qwenLive,
  };
}

extension EngineKeys on Keys {
  bool hasKeyFor(EngineChoice engine) => switch (engine) {
    EngineChoice.qwenLive => hasKey,
    EngineChoice.gemini4Live => hasGeminiKey,
    EngineChoice.openrouterText => hasOpenRouterKey,
    EngineChoice.offlineDemo => true,
  };
}

/// Which sources pass from the single recognizer to translation. Each app launch starts with both.
enum DirectionFilter { both, you, them }

extension DirectionFilterMeta on DirectionFilter {
  String get label => switch (this) {
        DirectionFilter.both => 'Both',
        DirectionFilter.you => 'You',
        DirectionFilter.them => 'Them',
      };

  String get statusLabel => switch (this) {
        DirectionFilter.both => 'Both (Simultaneous)',
        DirectionFilter.you => 'You (EN → ZH)',
        DirectionFilter.them => 'Them (ZH → EN)',
      };

  Lang? get pinnedLang => switch (this) {
        DirectionFilter.both => null,
        DirectionFilter.you => Lang.en,
        DirectionFilter.them => Lang.zh,
      };

  bool allows(Lang lang) => pinnedLang == null || pinnedLang == lang;
}

/// A null frequency uses a stock voice. A locked enrollment uses "never", so no microphone audio trains it.
typedef QwenVoice = ({String name, String? frequency});

extension QwenVoiceMode on QwenVoice {
  String get summary => switch (frequency) {
    null => 'Stock voice ($name)',
    'never' => 'Enrolled voice ($name)',
    _ => 'Live voice clone ($frequency)',
  };
}

class VoicePolicy {
  const VoicePolicy({this.cloneSelfEnToZh = false, this.cloneFrequency = 'once', this.otherSpeakerConsent = false,
      this.selfRightsConfirmed = true, this.stockVoice = 'Tina', this.selfVoiceId = ''});

  VoicePolicy.fromProfile(Keys keys, AppSettings settings, {this.otherSpeakerConsent = false, EngineChoice? engine})
      : cloneSelfEnToZh = switch (engine ?? settings.engine) {
          EngineChoice.gemini4Live => settings.copySelfOnGemini ?? settings.cloneSelfEnToZh,
          EngineChoice.qwenLive => (settings.useEnrolledQwenVoice ?? settings.cloneSelfEnToZh) &&
              keys.selfVoiceId.trim().isNotEmpty,
          _ => settings.cloneSelfEnToZh,
        },
        cloneFrequency = settings.cloneFrequency,
        selfRightsConfirmed = keys.voiceRightsConfirmedSelf, stockVoice = keys.stockVoice,
        selfVoiceId = keys.selfVoiceId;

  final bool cloneSelfEnToZh, otherSpeakerConsent, selfRightsConfirmed;
  final String cloneFrequency, stockVoice, selfVoiceId;

  bool shouldClone(Lang sourceLang) => sourceLang == Lang.en ? cloneSelfEnToZh && selfRightsConfirmed :
      otherSpeakerConsent;

  bool copiesGeminiVoice(Lang sourceLang, DirectionFilter direction) =>
      direction.allows(sourceLang) && shouldClone(Lang.en) && otherSpeakerConsent;

  QwenVoice forQwen(Lang lang, DirectionFilter direction) {
    final locked = selfVoiceId.trim(), self = shouldClone(Lang.en);
    // The enrolled voice never samples the microphone, even when the input direction changes.
    if (lang == Lang.en && self && locked.isNotEmpty) return (name: locked, frequency: 'never');
    final live = lang == Lang.en ? self && direction == DirectionFilter.you :
        otherSpeakerConsent && (direction == DirectionFilter.them || direction == DirectionFilter.both && self);
    if (live) return (name: 'default', frequency: cloneFrequency == 'always' ? 'always' : 'once');
    return (name: stockVoice.trim().isEmpty ? 'Tina' : stockVoice.trim(), frequency: null);
  }
}

enum TranscriptViewMode { speakers, bubbles, faceToFace }

extension TranscriptViewModeMeta on TranscriptViewMode {
  String get id => switch (this) {
        TranscriptViewMode.speakers => 'speakers',
        TranscriptViewMode.bubbles => 'bubbles',
        TranscriptViewMode.faceToFace => 'face_to_face',
      };

  String get shortLabel => switch (this) {
        TranscriptViewMode.speakers => 'Speakers',
        TranscriptViewMode.bubbles => 'Bubbles',
        TranscriptViewMode.faceToFace => 'Split',
      };

  String get label => switch (this) {
        TranscriptViewMode.speakers => 'Speakers (heard + translation, live)',
        TranscriptViewMode.bubbles => 'Chat Bubbles',
        TranscriptViewMode.faceToFace => 'Face-to-Face Split',
      };

  static TranscriptViewMode fromId(String? raw) => switch (raw?.trim().toLowerCase()) {
        'bubbles' => TranscriptViewMode.bubbles,
        'face_to_face' || 'facetoface' => TranscriptViewMode.faceToFace,
        _ => TranscriptViewMode.speakers,
      };
}

enum PlaybackSmoothnessMode { paceBuffered, waitForPause, instantStream }

extension PlaybackSmoothnessModeMeta on PlaybackSmoothnessMode {
  String get id => switch (this) {
        PlaybackSmoothnessMode.paceBuffered => 'pace_buffered',
        PlaybackSmoothnessMode.waitForPause => 'wait_for_pause',
        PlaybackSmoothnessMode.instantStream => 'instant_stream',
      };

  String get buttonLabel => switch (this) {
        PlaybackSmoothnessMode.paceBuffered => 'Pace',
        PlaybackSmoothnessMode.waitForPause => 'Pause',
        PlaybackSmoothnessMode.instantStream => 'Instant',
      };

  String get shortLabel => switch (this) {
        PlaybackSmoothnessMode.paceBuffered => 'Pace Buffer',
        PlaybackSmoothnessMode.waitForPause => 'Wait Pause',
        PlaybackSmoothnessMode.instantStream => 'Instant',
      };

  String get label => switch (this) {
        PlaybackSmoothnessMode.paceBuffered => 'Pace-Buffered (plays at once; on a slow line plays in pieces '
            'of about 1 s)',
        PlaybackSmoothnessMode.waitForPause => 'Wait for Pause (buffers each sentence’s voice)',
        PlaybackSmoothnessMode.instantStream => 'Instant Stream (Plays after base pre-roll · lowest start delay)',
      };

  String get description => switch (this) {
        PlaybackSmoothnessMode.paceBuffered => 'Plays the reply as it arrives. When the voice arrives slower than '
            'real time, it is collected into pieces of about one second (never held longer than 1.5 s) so words '
            'are not chopped into crumbs.',
        PlaybackSmoothnessMode.waitForPause => 'Subtitles appear live. Holds up to 2 seconds of audio for each '
            'sentence while its voice finishes arriving.',
        PlaybackSmoothnessMode.instantStream => 'Plays each chunk as soon as base pre-roll fills '
            '(best when server pace is near 1.0x).',
      };

  static PlaybackSmoothnessMode fromId(String? raw) {
    final id = raw?.trim().toLowerCase();
    return PlaybackSmoothnessMode.values.firstWhere((m) => m.id == id || m.name.toLowerCase() == id,
        orElse: () => PlaybackSmoothnessMode.instantStream);
  }
}

enum AudioRoutingMode {
  headsetFullDuplex('headset_full_duplex', 'Headset (Full-Duplex)', 'Headset Mode', 'Headset'),
  speakerEchoGuard('speaker_echo_guard', 'Speaker (Auto Echo-Guard)', 'Speaker · Echo Guard', 'Speaker');

  const AudioRoutingMode(this.id, this.label, this.chipLabel, this.shortLabel);
  final String id, label, chipLabel, shortLabel;

  static AudioRoutingMode fromId(String? raw) => switch (raw?.trim().toLowerCase()) {
    'speaker_echo_guard' || 'speaker' => speakerEchoGuard,
    _ => headsetFullDuplex,
  };
}

/// Which ear hears which voice. Chinese voice on the left and English on the right by default.
enum EarSplit {
  zhLeft(1, '中文 left, English right'),
  enLeft(2, 'English left, 中文 right'),
  both(0, 'Both voices in both ears');

  const EarSplit(this.nativeMode, this.label);

  /// The native mixer's stereo mode (lane 0 is Chinese, lane 1 English).
  final int nativeMode;
  final String label;

  String get shortLabel => switch (this) {
        EarSplit.both => 'Both Ears',
        EarSplit.zhLeft => 'L:ZH · R:EN',
        EarSplit.enLeft => 'L:EN · R:ZH',
      };
}

enum AppSkinId {
  obsidianStudio,
  odysseusIvory,
  shenzhenJade,
  amoledMidnight,
  nordicDaylight,
  imperialLounge,
}

extension AppSkinIdMeta on AppSkinId {
  String get id => switch (this) {
        AppSkinId.obsidianStudio => 'obsidian_studio',
        AppSkinId.odysseusIvory => 'odysseus_ivory',
        AppSkinId.shenzhenJade => 'shenzhen_jade',
        AppSkinId.amoledMidnight => 'amoled_midnight',
        AppSkinId.nordicDaylight => 'nordic_daylight',
        AppSkinId.imperialLounge => 'imperial_lounge',
      };

  String get title => switch (this) {
        AppSkinId.obsidianStudio => 'Obsidian Studio',
        AppSkinId.odysseusIvory => 'Odysseus Ivory',
        AppSkinId.shenzhenJade => 'Ink & Jade',
        AppSkinId.amoledMidnight => 'Midnight OLED',
        AppSkinId.nordicDaylight => 'Nordic Daylight',
        AppSkinId.imperialLounge => 'Velvet & Gold',
      };

  String get subtitle => switch (this) {
        AppSkinId.obsidianStudio => 'Sapphire & emerald dark studio',
        AppSkinId.odysseusIvory => 'Warm paper, Aegean blue & vermilion',
        AppSkinId.shenzhenJade => 'Pine inkstone, celadon jade & bronze',
        AppSkinId.amoledMidnight => 'Pure #000 black for S23 battery & night',
        AppSkinId.nordicDaylight => 'Crisp snow white & cobalt daylight',
        AppSkinId.imperialLounge => 'Espresso obsidian & champagne gold',
      };

  String get modeBadge => switch (this) {
        AppSkinId.obsidianStudio => 'DARK',
        AppSkinId.odysseusIvory => 'WARM LIGHT',
        AppSkinId.shenzhenJade => 'DARK',
        AppSkinId.amoledMidnight => 'TRUE OLED',
        AppSkinId.nordicDaylight => 'LIGHT',
        AppSkinId.imperialLounge => 'LUXE DARK',
      };

  static AppSkinId fromId(String? raw) {
    final norm = (raw ?? '').trim().toLowerCase();
    for (final v in AppSkinId.values) {
      if (v.id == norm || v.name.toLowerCase() == norm) return v;
    }
    return AppSkinId.obsidianStudio;
  }
}

/// Independent live transcript typography scale so conversation panes scale cleanly
/// for handheld or across-the-table reading without overflowing compact toolbars.
enum TranscriptFontScale {
  compact,
  standard,
  large,
  theatre,
}

extension TranscriptFontScaleMeta on TranscriptFontScale {
  String get id => switch (this) {
        TranscriptFontScale.compact => 'compact',
        TranscriptFontScale.standard => 'standard',
        TranscriptFontScale.large => 'large',
        TranscriptFontScale.theatre => 'theatre',
      };

  String get label => switch (this) {
        TranscriptFontScale.compact => 'Compact',
        TranscriptFontScale.standard => 'Default',
        TranscriptFontScale.large => 'Large',
        TranscriptFontScale.theatre => 'Theatre',
      };

  double get factor => switch (this) {
        TranscriptFontScale.compact => 0.90,
        TranscriptFontScale.standard => 1.00,
        TranscriptFontScale.large => 1.16,
        TranscriptFontScale.theatre => 1.32,
      };

  static TranscriptFontScale fromId(String? raw) {
    final norm = (raw ?? '').trim().toLowerCase();
    for (final v in TranscriptFontScale.values) {
      if (v.id == norm || v.name.toLowerCase() == norm) return v;
    }
    return TranscriptFontScale.standard;
  }
}

class AppSettings {
  const AppSettings({
    this.engine = EngineChoice.qwenLive,
    String? openrouterSttModel,
    String? openrouterTranslatorModel,
    this.cloneSelfEnToZh = false,
    this.useEnrolledQwenVoice,
    this.copySelfOnGemini,
    this.cloneFrequency = 'once',
    this.appSkin = AppSkinId.obsidianStudio,
    this.transcriptFontScale = TranscriptFontScale.standard,
    this.transcriptViewMode,
    this.earSplit = EarSplit.zhLeft,
    this.audioMode = AudioRoutingMode.headsetFullDuplex,
    this.smoothnessMode = PlaybackSmoothnessMode.instantStream,
    this.outputDeviceId = '',
    this.saveSourceAudio = false,
    this.detectSpeakers = true,
  }) : _sttModel = openrouterSttModel, _translatorModel = openrouterTranslatorModel;

  factory AppSettings.fromJson(Map<String, Object?> j) => AppSettings(
        engine: EngineChoiceMeta.fromId(j['engine']?.toString()),
        openrouterSttModel: j['openrouter_stt_model']?.toString(),
        openrouterTranslatorModel: j['openrouter_translator_model']?.toString(),
        cloneSelfEnToZh: j['clone_self_en_to_zh'] == true,
        useEnrolledQwenVoice: switch (j['use_enrolled_qwen_voice']) { bool selected => selected, _ => null },
        copySelfOnGemini: switch (j['copy_self_on_gemini']) { bool selected => selected, _ => null },
        cloneFrequency: j['clone_frequency'] == 'always' ? 'always' : 'once',
        appSkin: AppSkinIdMeta.fromId(j['app_skin']?.toString()),
        transcriptFontScale: TranscriptFontScaleMeta.fromId(j['transcript_font_scale']?.toString()),
        transcriptViewMode: switch (j['transcript_view_mode']) {
          null => null,
          'speakers' when j['transcript_view_mode_explicit'] != true => null,
          final mode => TranscriptViewModeMeta.fromId(mode.toString()),
        },
        earSplit: EarSplit.values.firstWhere((e) => e.name == j['ear_split'], orElse: () => EarSplit.zhLeft),
        audioMode: AudioRoutingMode.fromId(j['audio_mode']?.toString()),
        smoothnessMode: PlaybackSmoothnessModeMeta.fromId(j['smoothness_mode']?.toString()),
        outputDeviceId: j['output_device_id']?.toString() ?? '',
        saveSourceAudio: j['save_source_audio'] == true,
        detectSpeakers: j['detect_speakers'] != false,
      );

  final EngineChoice engine;
  final String? _sttModel, _translatorModel;
  String get openrouterSttModel => OpenRouterTextModels.sttOrDefault(_sttModel);
  String get openrouterTranslatorModel => OpenRouterTextModels.translatorOrDefault(_translatorModel);
  final bool cloneSelfEnToZh;
  /// Each engine inherits the earlier shared preference until its own selector is used.
  final bool? useEnrolledQwenVoice, copySelfOnGemini;
  final String cloneFrequency;
  final AppSkinId appSkin;
  final TranscriptFontScale transcriptFontScale;
  final TranscriptViewMode? transcriptViewMode;
  TranscriptViewMode transcriptViewModeFor({required bool wide}) =>
      transcriptViewMode ?? (wide ? TranscriptViewMode.speakers : TranscriptViewMode.bubbles);
  final EarSplit earSplit;
  final AudioRoutingMode audioMode;
  final PlaybackSmoothnessMode smoothnessMode;

  /// Windows output device; empty for the system default.
  final String outputDeviceId;

  /// The call's microphone audio is recorded (one 16 kHz WAV next to its journal).
  final bool saveSourceAudio;
  final bool detectSpeakers;

  Map<String, Object?> toJson() => {
        'engine': engine.id,
        'openrouter_stt_model': openrouterSttModel,
        'openrouter_translator_model': openrouterTranslatorModel,
        'clone_self_en_to_zh': cloneSelfEnToZh,
        'use_enrolled_qwen_voice': ?useEnrolledQwenVoice,
        'copy_self_on_gemini': ?copySelfOnGemini,
        'clone_frequency': cloneFrequency == 'always' ? 'always' : 'once',
        'app_skin': appSkin.id,
        'transcript_font_scale': transcriptFontScale.id,
        if (transcriptViewMode case final mode?) ...{
          'transcript_view_mode': mode.id, 'transcript_view_mode_explicit': true,
        },
        'ear_split': earSplit.name,
        'audio_mode': audioMode.id,
        'smoothness_mode': smoothnessMode.id,
        'output_device_id': outputDeviceId,
        'save_source_audio': saveSourceAudio,
        'detect_speakers': detectSpeakers,
      };

  AppSettings copyWith({
    EngineChoice? engine,
    String? openrouterSttModel,
    String? openrouterTranslatorModel,
    bool? cloneSelfEnToZh,
    bool? useEnrolledQwenVoice,
    bool? copySelfOnGemini,
    String? cloneFrequency,
    AppSkinId? appSkin,
    TranscriptFontScale? transcriptFontScale,
    TranscriptViewMode? transcriptViewMode,
    EarSplit? earSplit,
    AudioRoutingMode? audioMode,
    PlaybackSmoothnessMode? smoothnessMode,
    String? outputDeviceId,
    bool? saveSourceAudio,
    bool? detectSpeakers,
  }) =>
      AppSettings(
        engine: engine ?? this.engine,
        openrouterSttModel: openrouterSttModel ?? this.openrouterSttModel,
        openrouterTranslatorModel: openrouterTranslatorModel ?? this.openrouterTranslatorModel,
        cloneSelfEnToZh: cloneSelfEnToZh ?? this.cloneSelfEnToZh,
        useEnrolledQwenVoice: useEnrolledQwenVoice ?? this.useEnrolledQwenVoice,
        copySelfOnGemini: copySelfOnGemini ?? this.copySelfOnGemini,
        cloneFrequency: cloneFrequency ?? this.cloneFrequency,
        appSkin: appSkin ?? this.appSkin,
        transcriptFontScale: transcriptFontScale ?? this.transcriptFontScale,
        transcriptViewMode: transcriptViewMode ?? this.transcriptViewMode,
        earSplit: earSplit ?? this.earSplit,
        audioMode: audioMode ?? this.audioMode,
        smoothnessMode: smoothnessMode ?? this.smoothnessMode,
        outputDeviceId: outputDeviceId ?? this.outputDeviceId,
        saveSourceAudio: saveSourceAudio ?? this.saveSourceAudio,
        detectSpeakers: detectSpeakers ?? this.detectSpeakers,
      );
}

Map<String, Object?>? _readJson(File file) {
  try {
    final raw = jsonDecode(file.readAsStringSync());
    return raw is Map<String, Object?> ? raw : null;
  } catch (_) {
    return null;
  }
}

String _pretty(Object json) => '${const JsonEncoder.withIndent('  ').convert(json)}\n';

/// A damaged settings file is preserved until a successful save.
class SettingsStore {
  SettingsStore(this.file, {FileOps? ops}) : _ops = ops ?? FileOps();

  final File file;
  final FileOps _ops;
  String? lastError;

  AppSettings load() {
    lastError = null;
    try {
      if (!file.existsSync()) return const AppSettings();
      final json = _readJson(file);
      if (json != null) return AppSettings.fromJson(json);
    } on FileSystemException { /* An inaccessible file also needs the safe settings. */ }
    lastError = 'Settings file could not be read; using Offline Demo with recording off. '
        'Review Settings before starting.';
    return const AppSettings(engine: EngineChoice.offlineDemo, saveSourceAudio: false);
  }

  void save(AppSettings settings) {
    _ops.writeTextAtomic(file, _pretty(settings.toJson()));
    lastError = null;
  }
}

/// The glossary in Live Translator 1's format: `{"description": "...", "phrases": {"English":
/// "中文"}}` (a flat object of pairs is read too).
class GlossaryStore {
  GlossaryStore(this.file, {FileOps? ops}) : _ops = ops ?? FileOps();

  final File file;
  final FileOps _ops;
  String? lastError;
  bool _loadFailed = false;

  void _preserve() {
    final base = '${file.path}.corrupt', bytes = file.readAsBytesSync();
    File? backup;
    for (var next = 1; next <= 5; next++) {
      final slot = File(next == 1 ? base : '$base.$next');
      final type = FileSystemEntity.typeSync(slot.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) backup ??= slot;
      if (type != FileSystemEntityType.file) continue;
      final saved = slot.readAsBytesSync();
      if (saved.length == bytes.length && bytes.asMap().keys.every((i) => saved[i] == bytes[i])) return;
      if (next == 5) backup ??= slot;
    }
    if (backup == null) throw FileSystemException('No glossary backup slot available', base);
    _ops.writeAtomic(backup, bytes);
  }

  Map<String, String> load() {
    lastError = null;
    _loadFailed = false;
    final Map<String, Object?>? json;
    try {
      if (!file.existsSync()) return {};
      json = _readJson(file);
      if (json == null) {
        _loadFailed = true;
        _preserve();
        lastError = 'Glossary file could not be read; backed up before starting empty.';
        return {};
      }
    } on FileSystemException {
      _loadFailed = true;
      lastError = 'Glossary file could not be read or backed up. The original was left in place.';
      return {};
    }
    final flat = json['phrases'] is! Map<String, Object?>;
    final phrases = flat ? json : json['phrases'] as Map<String, Object?>;
    return {
      for (final e in phrases.entries)
        if (e.value case final String term when !flat || e.key != 'description')
          if (e.key.trim().isNotEmpty && term.trim().isNotEmpty)
            e.key.trim(): term.trim(),
    };
  }

  void save(Map<String, String> phrases) {
    final json = _readJson(file);
    if ((_loadFailed || json == null) && file.existsSync()) _preserve();
    final description = json?['description'] ??
        'English to Chinese terms for Live Translator 2, in the format of Live Translator 1.';
    _ops.writeTextAtomic(file, _pretty({'description': description, 'phrases': phrases}));
    _loadFailed = false;
    lastError = null;
  }
}
