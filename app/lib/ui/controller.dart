import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:local_audio_stream/local_audio_stream.dart';

import '../audio/foreground.dart';
import '../audio/mic.dart';
import '../audio/mixer.dart';
import '../config/keys.dart';
import '../config/paths.dart';
import '../config/settings.dart';
import '../demo/demo.dart';
import '../pipeline/acoustic_speaker.dart';
import '../pipeline/clock.dart';
import '../pipeline/language.dart';
import '../pipeline/session.dart';
import '../pipeline/stages.dart';
import '../pipeline/translation.dart';
import '../pipeline/usage.dart';
import '../providers/alibaba/qwen_live.dart';
import '../providers/alibaba/qwen_live_set.dart';
import '../providers/call_stages.dart';
import '../providers/google/gemini_live.dart';
import '../providers/paired_live.dart';
import '../store/files.dart';
import '../store/history.dart';
import '../store/journal.dart';
import 'controller_devices.dart';
import 'controller_history.dart';

export '../providers/call_stages.dart';
export 'controller_history.dart' show sentenceSearchText;

const String appVersion = '0.5.0+27';

class _Signal extends ChangeNotifier {
  void emit() => notifyListeners();
}

/// Live Translator 1's warning when Android refuses the foreground service.
const String noBackgroundWarning = 'Android background protection did not start (enable notifications in '
    'Settings so lock-screen capture stays alive).';

/// The app's state for the screens: settings, keys, glossary, the current call and History.
class AppController extends ChangeNotifier {
  AppController({required this.paths, Clock? clock, AudioStreamBackend? backend, FileOps? ops, bool? windows,
      this._stages, this._speakerEmbedder = const AcousticSpeakerEmbedder(),
      MicSource Function(Future<void> Function() beforeCapture)? mic, ForegroundService? foreground})
      : clock = clock ?? SystemClock(), isWindows = windows ?? Platform.isWindows, _ops = ops ?? FileOps(),
        mixer = MixerSink(backend: backend), foreground = foreground ?? ForegroundService() {
    mixer.readExternalHeadset = this.foreground.readAudioRoute;
    this.foreground.watchAudioRoute((has) => mixer.externalHeadsetConnected = has);
    _mic = mic ?? (before) => defaultMic(windows: isWindows, beforeCapture: before,
        speakerMode: settings.audioMode == AudioRoutingMode.speakerEchoGuard);
    keyStore = KeyStore(paths.ownKeys, v1File: paths.v1Keys, dropFile: paths.droppedKeys, ops: _ops);
    settingsStore = SettingsStore(paths.settings, ops: _ops);
    glossaryStore = GlossaryStore(paths.glossary, ops: _ops);
    history = HistoryIndex(paths.sessionsDir, ops: _ops);
    _deviceChecks = DeviceCheckRunner(clock: this.clock, makeMic: _mic, mixer: mixer, foreground: this.foreground,
        ops: _ops, deviceCheckFile: File(joinPath(paths.sessionsDir.path, 'device_check.json')), version: appVersion,
        settings: () => settings, redact: redact, changed: notifyListeners, disposed: () => _disposed,
        claim: () => ++_activeOwner, owns: (id) => _activeOwner == id);
    _historyOps = HistoryCoordinator(history: history, ops: _ops, background: ops == null, mixer: mixer,
        settings: () => settings, current: () => session, busy: () => busy, redact: redact,
        onRetried: (issue) { error = issue; scheduleMicrotask(notifyListeners); },
        onDeleted: () { session = null; error = null; notifyListeners(); });
    _historyOps.pruneAudio(this.clock.wallNow);
    settings = settingsStore.load();
    error ??= settingsStore.lastError;
    skinNotifier = ValueNotifier(settings.appSkin);
    mixer.setSpeakerMode(settings.audioMode == AudioRoutingMode.speakerEchoGuard);
    if (keyStore.importDropped()) infoNotice = _imported;
    _loadKeys();
    glossary = glossaryStore.load();
    error ??= glossaryStore.lastError;
  }

  final AppPaths paths;
  final Clock clock;
  final bool isWindows;
  final FileOps _ops;
  final CallStages Function(Keys keys, AppSettings settings)? _stages;
  final AcousticSpeakerEmbedder _speakerEmbedder;
  late final MicSource Function(Future<void> Function() beforeCapture) _mic;
  final ForegroundService foreground;
  final MixerSink mixer;
  late final KeyStore keyStore;
  late final SettingsStore settingsStore;
  late final GlossaryStore glossaryStore;
  late final HistoryIndex history;
  late final DeviceCheckRunner _deviceChecks;
  late final HistoryCoordinator _historyOps;

  late AppSettings settings;
  late final ValueNotifier<AppSkinId> skinNotifier;
  EngineChoice? activeEngine;
  String? _activeDetail;
  DirectionFilter directionFilter = DirectionFilter.both;
  Keys keys = const Keys();
  late Map<String, String> glossary;
  Session? session;
  LiveCall? _call;
  int _activeOwner = 0;
  bool _disposed = false, _exiting = false;
  Future<void> _ended = Future.value(), _stopInProgress = Future.value();
  bool _waiting = false; // Start waits for it: the app is busy
  String? error;
  static const _imported = 'Imported provider keys from USB file.';
  String? infoNotice;
  void clearInfoNotice() { infoNotice = null; notifyListeners(); }

  final _signal = _Signal();
  late final ChangeNotifier transcriptUpdates = _signal;
  Record? _lastState;

  // Only fields visible outside the transcript participate in this comparison.
  Record? get _screenState {
    final s = session;
    if (s == null) return null;
    return (s, s.status, error, s.refusal, s.devices.micSilent, s.devices.outputLost, s.recordingActive,
        s.showRecognizerStatus, s.recognizerConnecting, s.recognizerTlsError, s.reconnects, s.idleReminder,
        s.autoEchoGuardActive, s.isMicPausedBySpeaker, s.audioMode, otherSpeakerConsent, unsavedLines > 0);
  }

  void _sessionChanged() {
    if (_disposed) return;
    if (_lastState != _screenState) return notifyListeners();
    _signal.emit();
  }

  @override
  void notifyListeners() {
    if (_disposed) return;
    _lastState = _screenState;
    _signal.emit();
    super.notifyListeners();
  }

  bool get running => session?.status == SessionStatus.running;
  bool get stopping => session?.status == SessionStatus.stopping;
  bool get isCallActive => running || stopping;
  bool get canOpenHistory => !_disposed && !_exiting && (canOpenSettings || stopping);
  bool get busy => running || stopping || _waiting || _deviceChecks.checking || _disposed || _exiting;
  bool get canOpenSettings => running || !busy;
  AudioRoutingMode get audioMode => isCallActive ? session!.audioMode : settings.audioMode;
  bool _otherSpeakerConsent = false;
  bool get otherSpeakerConsent => running && _otherSpeakerConsent;
  bool get canGrantOtherConsent => running &&
      (activeEngine == EngineChoice.qwenLive || activeEngine == EngineChoice.gemini4Live);
  VoicePolicy get voicePolicy => VoicePolicy.fromProfile(keys, settings, otherSpeakerConsent: otherSpeakerConsent,
      engine: isCallActive ? activeEngine : null);
  String redact(Object? error) => redactSecrets('$error', keys: keys.secretValues);

  String _detailFor(EngineChoice engine) => switch (engine) {
    EngineChoice.offlineDemo => 'No network, no sound',
    EngineChoice.qwenLive => '$qwenLiveModel · ${keys.region}',
    EngineChoice.gemini4Live => '$geminiLiveModel · global',
    EngineChoice.openrouterText => '${settings.openrouterSttModel} + ${settings.openrouterTranslatorModel} · text only',
  };

  ({String title, String detail}) get engineInfo {
    final engine = isCallActive ? activeEngine : settings.engine;
    if (engine == null) return (title: 'Offline Demo', detail: _detailFor(EngineChoice.offlineDemo));
    return (title: engine.title, detail: isCallActive ? _activeDetail ?? _detailFor(engine) : _detailFor(engine));
  }

  bool get demoSelected => isCallActive ? activeEngine == null : settings.engine == EngineChoice.offlineDemo;
  String get _missingKeyMessage {
    final name = switch (settings.engine) {
      EngineChoice.qwenLive => 'an Alibaba Model Studio',
      EngineChoice.gemini4Live => 'a Google AI Studio',
      EngineChoice.openrouterText => 'an OpenRouter',
      EngineChoice.offlineDemo => '',
    };
    return 'Add $name API key in Settings > Keys to use ${settings.engine.title}.';
  }
  bool get missingKeyError => error != null && error == _missingKeyMessage;

  Future<void> start({bool demo = false}) async {
    if (busy) return;
    _otherSpeakerConsent = false;
    _waiting = true;
    notifyListeners();
    await atMost(_ended, DeviceCheckRunner.nativeLimit);
    _waiting = false;
    if (_disposed || _exiting) return;
    final useDemo = demo || settings.engine == EngineChoice.offlineDemo;
    if (!useDemo && !keys.hasKeyFor(settings.engine)) {
      _fail(_missingKeyMessage);
      return;
    }
    error = _historyOps.saveLast() ? settingsStore.lastError ?? glossaryStore.lastError
        : 'The call before this one was not saved: $unsavedLines lines are lost.';
    await (useDemo ? startDemo() : startLive());
  }

  Future<void> startLive() => _begin(demo: false);
  Future<void> startDemo() => _begin(demo: true);

  LiveCall _prepareLive() {
    final stages = _stages?.call(keys, settings) ?? liveStages(keys, settings, glossary: glossary);
    final owner = ++_activeOwner;
    final mic = _mic(() async {
      if (_call?.owner != owner || _disposed) throw StateError('The conversation has ended.');
      final started = await foreground.start(owner: owner);
      if (_call?.owner != owner || _disposed) throw StateError('The conversation has ended.');
      if (!started) error = noBackgroundWarning;
    });
    return _call = LiveCall(owner, stages, mic);
  }

  /// Demo and live use the same journal, recording switches, playback policy and change signals.
  Session _createSession(LiveCall? call) {
    final stages = call?.stages, rec = stages?.recognizer;
    if (rec is PairedLiveSet) rec.updateVoicePolicy(voicePolicy, directionFilter);
    final s = Session(
      clock: clock, mic: call?.mic ?? DemoMic(), recognizer: rec ?? DemoRecognizer(demoScript),
      translator: stages?.translator ?? DemoTranslator(demoScript), voice: stages?.voice ?? DemoVoice(),
      sink: call == null ? SilentSink(clock) : mixer,
      journal: FileJournal.create(paths.sessionsDir, clock.wallNow, ops: _ops),
      glossary: glossary, prices: stages?.prices ?? const StagePrices(),
      speedups: stages?.speedups ?? const Speedups(), deadlines: stages?.deadlines ?? const Deadlines(),
      setup: stages == null ? const {} :
          {...stages.setup, if (rec is PairedLiveSet) ...rec.setup, 'platform': Platform.operatingSystem},
      directionFilter: directionFilter, audioMode: settings.audioMode, smoothnessMode: settings.smoothnessMode,
      saveSourceAudio: settings.saveSourceAudio,
      speakerEmbedder: call != null && settings.detectSpeakers ? _speakerEmbedder : null,
      mode: call == null ? 'offline_demo' : 'live', build: appVersion, onChange: _sessionChanged,
      onRefused: call == null ? null : stop,
      onCaptureEnding: call == null ? null : () { if (_activeOwner == call.owner) mixer.close(); },
    );
    if (rec is PairedLiveSet) s.playback.voiceConsents = rec.voiceConsents;
    return s;
  }

  Future<void> _begin({required bool demo}) async {
    if (busy) return;
    _otherSpeakerConsent = false;
    final kind = demo ? 'demo' : 'call';
    LiveCall? call;
    final Session s;
    try {
      if (!demo) call = _prepareLive();
      s = _createSession(call);
    } catch (e) {
      if (call != null) await (_ended = _endCall(call));
      if (!_disposed && (call == null || _activeOwner == call.owner)) _fail('The $kind could not start: $e');
      return;
    }
    activeEngine = demo ? null : settings.engine;
    _activeDetail = demo ? null : _detailFor(settings.engine);
    session = s;
    notifyListeners();
    try {
      await s.start();
    } catch (e) {
      if (s.status == SessionStatus.stopping) return;
      if (call != null) {
        if (session != s || _call != call || _disposed) return _endCall(call);
        await (_ended = _endCall(call));
        if (_activeOwner != call.owner) return;
      }
      if (session == s && !_disposed) _fail('The $kind could not start: $e');
      return;
    }
    if (call == null || s.voice.isSilent) return;
    // Opening a Bluetooth microphone may change the output profile.
    await Future<void>.delayed(const Duration(milliseconds: 120));
    if (!s.running || _call != call || _disposed) return;
    if (!mixer.open(deviceId: settings.outputDeviceId, split: settings.earSplit)) {
      final problem = redact(mixer.lastError ?? 'The audio output could not be opened.');
      s.trace('output', {'state': 'failed', 'error': problem});
      await stop();
      if (_activeOwner == call.owner && session == s && !_disposed) _fail('$problem The call was stopped.');
    }
  }

  Future<void> stop() {
    final s = session;
    if (s == null || !s.running) return _stopInProgress;
    return _ended = _stopInProgress = _finishStop(s, _call);
  }

  Future<void> stopForExit() async {
    _exiting = true;
    session?.boundStopForExit(const Duration(milliseconds: 2500));
    await atMost(stop(), DeviceCheckRunner.nativeLimit);
    try {
      mixer.close(); // History replay can own an output even with no active conversation.
    } catch (e) {
      error = redact('Closing the audio output failed: $e');
    }
  }

  Future<void> _finishStop(Session s, LiveCall? call) async {
    await s.stop();
    if (call != null) await _endCall(call);
    if (session != s || _disposed) return;
    final journal = s.journal;
    _historyOps.pruneAudio(clock.wallNow);
    if (journal is FileJournal) error = _historyOps.problems(journal) ?? error;
    notifyListeners();
  }

  Future<void> _endCall(LiveCall call) {
    if (_call == call) _call = null;
    return call.end(() => _activeOwner == call.owner, () {
      mixer.close();
      mixer.setSpeakerMode(settings.audioMode == AudioRoutingMode.speakerEchoGuard);
    }, foreground);
  }

  void _fail(String message) { error = redact(message); notifyListeners(); }

  // Settings
  void setDirectionFilter(DirectionFilter next) {
    if (directionFilter == next) return;
    directionFilter = next;
    _refreshVoicePolicy();
    session?.setDirectionFilter(next);
    notifyListeners();
  }
  void toggleSingleMicDirection() =>
      setDirectionFilter(directionFilter == DirectionFilter.you ? DirectionFilter.them : DirectionFilter.you);
  String? setSmoothnessMode(PlaybackSmoothnessMode next) => saveSettings(settings.copyWith(smoothnessMode: next));
  String? setAudioMode(AudioRoutingMode next) {
    final problem = saveSettings(settings.copyWith(audioMode: next));
    if (problem == null && running && session!.autoEchoGuardActive) session!.setAudioMode(next);
    return problem;
  }
  String? setAppSkin(AppSkinId skin) => saveSettings(settings.copyWith(appSkin: skin));
  String? setEngine(EngineChoice engine) => saveSettings(settings.copyWith(engine: engine));
  String? setCloneSelfEnToZh(bool enabled) => saveSettings(settings.copyWith(
      cloneSelfEnToZh: enabled, useEnrolledQwenVoice: enabled, copySelfOnGemini: enabled));
  String? setCloneFrequency(String frequency) =>
      saveSettings(settings.copyWith(cloneFrequency: frequency == 'always' ? 'always' : 'once'));

  void setOtherSpeakerConsent(bool enabled) {
    if (enabled && !canGrantOtherConsent || _otherSpeakerConsent == enabled) return;
    _otherSpeakerConsent = enabled;
    if (running) session!.trace('consent', {'other_speaker_consent': enabled});
    _refreshVoicePolicy(revoked: enabled ? null : Lang.zh);
    notifyListeners();
  }

  void _refreshVoicePolicy({Lang? revoked}) {
    final s = session, rec = s?.recognizer;
    if (s == null || !s.running || rec is! PairedLiveSet) return;
    final changed = rec.updateVoicePolicy(voicePolicy, directionFilter);
    if (changed.isNotEmpty || revoked != null) s.link.discardBufferedAudio();
    if (revoked != null) {
      for (final lane in Lang.values) { s.playback.revokeVoice(lane, speaker: revoked); }
    }
  }
  String? setTranscriptFontScale(TranscriptFontScale scale) =>
      saveSettings(settings.copyWith(transcriptFontScale: scale));
  String? setTranscriptViewMode(TranscriptViewMode mode) => saveSettings(settings.copyWith(transcriptViewMode: mode));

  String? saveSettings(AppSettings next) {
    if (running && !next.saveSourceAudio && session!.recordingActive) session!.stopRecording();
    final settingsWarning = settingsStore.lastError;
    try {
      settingsStore.save(next);
    } catch (e) {
      return redact('Settings could not be saved: $e');
    }
    final routingChanged = settings.audioMode != next.audioMode;
    if (routingChanged && (!running || activeEngine == null)) {
      mixer.setSpeakerMode(next.audioMode == AudioRoutingMode.speakerEchoGuard);
    }
    if (settings.earSplit != next.earSplit) mixer.setSplit(next.earSplit);
    final pacingChanged = settings.smoothnessMode != next.smoothnessMode;
    final previouslyCloned = voicePolicy.shouldClone(Lang.en);
    if (error == settingsWarning || missingKeyError && next.engine != settings.engine) error = glossaryStore.lastError;
    settings = next;
    skinNotifier.value = next.appSkin;
    if (routingChanged && running) session!.setAudioMode(next.audioMode);
    _refreshVoicePolicy(revoked: previouslyCloned && !voicePolicy.shouldClone(Lang.en) ? Lang.en : null);
    if (pacingChanged) session?.setSmoothnessMode(next.smoothnessMode);
    notifyListeners();
    return null;
  }

  /// Saves the key into the app's own keys file; returns why it was refused, or null.
  String? saveKey(String key) => saveKeys((store) => store.save(key));

  void _loadKeys() {
    for (final secret in keys.secretValues) { secretTexts.remove(secret); }
    keys = keyStore.load();
    secretTexts.addAll(keys.secretValues);
  }

  String? saveKeys(void Function(KeyStore) write) {
    if (busy) return 'Stop the conversation to save keys.';
    try {
      write(keyStore);
    } on FormatException catch (e) {
      return redact(e.message);
    } catch (e) {
      return 'The key could not be saved.';
    }
    _loadKeys();
    if (missingKeyError && keys.hasKeyFor(settings.engine)) error = null;
    notifyListeners();
    return null;
  }

  String? saveGlossary(Map<String, String> phrases) {
    final warning = glossaryStore.lastError;
    try {
      glossaryStore.save(phrases);
    } catch (e) {
      return redact('The glossary could not be saved: $e');
    }
    glossary = glossaryStore.load();
    if (error == warning) error = glossaryStore.lastError;
    session?.setGlossary(glossary);
    if (session?.recognizer case final QwenLiveSet qwen) qwen.updateGlossary(glossary);
    notifyListeners();
    return null;
  }
  List<PlaybackDeviceInfo> outputDevices() => mixer.devices();

  static const int checkMs = DeviceCheckRunner.checkMs, silenceMs = DeviceCheckRunner.silenceMs,
      stepLimitMs = DeviceCheckRunner.stepLimitMs;
  String? get deviceCheck => _deviceChecks.deviceCheck;
  set deviceCheck(String? value) => _deviceChecks.deviceCheck = value;
  Map<String, Object?>? get lastDeviceCheck => _deviceChecks.lastDeviceCheck;
  set lastDeviceCheck(Map<String, Object?>? value) => _deviceChecks.lastDeviceCheck = value;
  File get deviceCheckFile => _deviceChecks.deviceCheckFile;
  Future<Map<String, Object?>?> checkDevices() => busy ? Future.value() : _deviceChecks.checkDevices(_ended);

  String? get activeCallId => _historyOps.activeSessionId;
  int get unsavedLines => _historyOps.unsavedLines;
  Future<int> readRecordingStorageBytes() => _historyOps.readRecordingStorageBytes();
  List<CallSummary> listCalls() => _historyOps.listCalls();
  Future<List<CallSummary>> listCallsAsync() => _historyOps.listCallsAsync();
  CallRecord? loadCall(String id) => _historyOps.loadCall(id);
  Future<CallRecord?> readSavedCall(String id) => _historyOps.readSavedCall(id);
  Future<Map<String, String>> searchTextFor(Iterable<CallSummary> calls) => _historyOps.searchTextFor(calls);
  void deleteCall(String id) => _historyOps.deleteCall(id);
  File? exportCall(String id) => _historyOps.exportCall(id);
  String? replay(String relativeWav, Lang lane) => _historyOps.replay(relativeWav, lane);
  String? Function()? heardReplay(CallRecord call, Map<String, Object?> s) => _historyOps.heardReplay(call, s);
  void stopReplay() => _historyOps.stopReplay();

  @override
  void dispose() {
    _disposed = true;
    session?.onChange = null;
    if (_call case final call?) unawaited(_endCall(call));
    for (final secret in keys.secretValues) { secretTexts.remove(secret); }
    mixer.close();
    skinNotifier.dispose();
    transcriptUpdates.dispose();
    super.dispose();
  }
}
