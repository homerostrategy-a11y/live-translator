import 'dart:async';
import 'dart:typed_data';

import '../config/settings.dart';
import '../store/journal.dart';
import 'audio_decision.dart';
import 'audio_ring.dart';
import 'bilingual.dart';
import 'clock.dart';
import 'devices.dart';
import 'echo.dart';
import 'fallback.dart';
import 'figures.dart';
import 'language.dart';
import 'playback.dart';
import 'recognition.dart';
import 'speaker_guard.dart';
import 'speaker_id.dart';
import 'stages.dart';
import 'translation.dart';
import 'turns.dart';
import 'usage.dart';
import 'voicing.dart';

part 'session_recognition.dart';

enum SessionStatus { idle, running, stopping, stopped }

typedef FigureChecker = FutureOr<FigureCheck> Function(String heard, String translation);

/// Runs one conversation with one recognizer stream, one translation and one voice per sentence.
class Session {
  Session({
    required this.clock,
    required this.mic,
    required this.recognizer,
    required this.translator,
    required this.voice,
    required AudioSink sink,
    required this.journal,
    Map<String, String> glossary = const {},
    this.deadlines = const Deadlines(),
    this.audioDecision = const NoopAudioDecision(),
    this.speakerEmbedder,
    this.speedups = const Speedups(),
    this.prices = const StagePrices(),
    this.setup = const {},
    this._directionFilter = DirectionFilter.both,
    PlaybackSmoothnessMode smoothnessMode = PlaybackSmoothnessMode.instantStream,
    AudioRoutingMode audioMode = AudioRoutingMode.headsetFullDuplex,
    this.saveSourceAudio = true,
    this.mode = 'live',
    this.build = '',
    this.figureCheck = checkFigures,
    this.onChange,
    this.onRefused,
    this.onCaptureEnding,
    int maxLiveTurns = 120,
  })  : sampleClock = SampleClock(clock),
        book = TurnBook(maxTurns: maxLiveTurns, onRegroup: (moved) =>
            journal.append({'type': 'sentence_update', 'id': moved.id, 'turn_id': moved.turnId})),
        echo = EchoGuard(clock) {
    book.samples = sampleClock;
    if (recognizer case final ReportingStage stage) stage.onTrace = trace;
    meter = UsageMeter(prices, sampleClock, realtimeTotals: recognizer is ReportsRealtimeUsage);
    _speaker = SpeakerGuard(clock, sink, audioMode, changed,
        onMute: (muted) => trace('speaker_guard', {'muted': muted, 'sample': sampleClock.samples}));
    playback = PlaybackQueue(sink, clock: clock, smoothnessMode: smoothnessMode,
        speakerMode: audioMode == AudioRoutingMode.speakerEchoGuard,
        onOutputChanged: _speaker.outputChanged,
        onFirstAudio: _onFirstAudio, onAudio: echo.sounding, onPlayed: _onPlayed, onDropped: _onDropped);
    voicing = Voicing(this, voice, playback, meter, clock, deadlines.firstAudio);
    translating = Translating(this, translator, recognizer, book, playback, meter,
        startVoiceEarly: voice is BoundTurnVoice, cancelVoice: voicing.cancel,
        speak: voicing.speak, clock: clock, deadlines: deadlines, speedups: speedups, glossary: glossary);
    if (speedups.earlyTranslation) _early = EarlyTranslations(speedups, start: translating.early, trace: trace);
    devices = DeviceWatch(clock, sampleClock, mic, sink, deadlines.stopGrace,
        detectSilence: mode != 'offline_demo' && mode != 'replay',
        onAudio: _onMic, trace: trace, onChange: changed, onSpeakerFallback: () {
          if (running && this.audioMode == AudioRoutingMode.headsetFullDuplex) {
            setAudioMode(AudioRoutingMode.speakerEchoGuard, outputFallback: true);
          }
        });
    devices.setSpeakerMode(audioMode == AudioRoutingMode.speakerEchoGuard);
  }

  final Clock clock;
  final MicSource mic;
  final Recognizer recognizer;
  final Translator translator;
  final Voice voice;
  final Journal journal;
  Map<String, String> get glossary => translating.glossary;
  final Deadlines deadlines;
  final AudioDecision audioDecision;
  final SpeakerEmbedder? speakerEmbedder;
  final SpeakerTracker speakers = SpeakerTracker();
  final _speakerJobs = _SpeakerJobs();
  void renameSpeaker(String speakerId, String newLabel) => _renameSpeaker(speakerId, newLabel);
  final Speedups speedups;
  final StagePrices prices;
  /// Adapter-specific fields for `session_start`.
  final Map<String, Object?> setup;
  /// Whether to open a microphone recording at Start.
  final bool saveSourceAudio;
  final String mode, build;

  /// Optional check of a final translation, independent of voice and playback.
  final FigureChecker? figureCheck;
  final Set<Future<void>> _checks = {};
  void Function()? onChange;

  /// The first account refusal, superseded by a recognizer refusal that ends the call.
  Refusal? refusal;
  final Future<void> Function()? onRefused;
  final void Function()? onCaptureEnding;
  final SampleClock sampleClock;
  final TurnBook book;
  DirectionFilter _directionFilter;
  DirectionFilter get directionFilter => _directionFilter;
  PlaybackSmoothnessMode get smoothnessMode => playback.smoothnessMode;
  late final SpeakerGuard _speaker;
  AudioRoutingMode get audioMode => _speaker.mode;
  bool autoEchoGuardActive = false;
  bool get isMicPausedBySpeaker => _speaker.paused;

  final EchoGuard echo;
  late final UsageMeter meter;
  late final PlaybackQueue playback;
  late final Voicing voicing;
  late final Translating translating;

  late final DeviceWatch devices;
  final AudioRing ring = AudioRing();
  late final RecognizerLink link = RecognizerLink(recognizer, ring, sampleClock, deadlines,
      onUsage: (u) => meter.totals.translate += u,
      onPartial: _onPartial, onFinal: _onFinal, onClosed: _onLinkClosed, onOpen: changed, onConnectError: changed,
      trace: trace, onIgnored: _onIgnored, onRevision: _onRevision,
      onRefused: (r) => refused(r, ends: true));

  /// Give a quick handshake or reconnect one second before showing its status.
  Timer? _downLook;
  bool get recognizerConnecting =>
      running && !link.connected && !link.everOpened && link.reconnects == 0 && !link.hadConnectError;
  bool get showRecognizerStatus => running && !link.connected && _downLook?.isActive == false;
  bool get recognizerDown => showRecognizerStatus && !recognizerConnecting;
  bool get recognizerTlsError => link.tlsError;
  void _linkDown() => _downLook = running ? Timer(const Duration(seconds: 1), changed) : null;

  SessionStatus status = SessionStatus.idle;
  int _startMs = 0, _lastActivityMs = 0;
  Timer? _idleLook;
  static const _idleMs = 30 * 60 * 1000;
  bool get idleReminder => running && mode == 'live' && elapsedMs - _lastActivityMs >= _idleMs;

  void _activity() {
    _lastActivityMs = elapsedMs;
    if (_idleLook == null && running && mode == 'live') _checkIdle();
  }

  // One wake-up for a whole quiet period. Recognized speech moves the deadline without a timer per word.
  void _checkIdle() {
    _idleLook = null;
    if (!running) return;
    final left = _lastActivityMs + _idleMs - elapsedMs;
    if (left <= 0) return changed();
    _idleLook = Timer(Duration(milliseconds: left), _checkIdle);
  }
  bool _recording = false;
  bool get recordingActive => _recording && switch (journal) { FileJournal j => !j.recordingFailed, _ => true };
  EarlyTranslations? _early;
  final Map<String, Sentence> _open = {};

  bool get running => status == SessionStatus.running;
  bool get stopped => status == SessionStatus.stopped;
  int get elapsedMs => clock.nowMs - _startMs;
  int get reconnects => link.reconnects;
  /// Sentences not yet in a final state, stages and voice requests in flight.
  int get inFlight => _open.length + translating.length + voicing.length;

  Future<void> start() async {
    if (status != SessionStatus.idle) return;
    status = SessionStatus.running;
    _startMs = clock.nowMs;
    if (mode == 'live') _checkIdle();
    final recording = saveSourceAudio ? journal.startRecording(micSampleRate) : null;
    _recording = recording != null;
    journal.append({
      'type': 'session_start', 'session': journal.callId,
      'app': 'live_translator_2', 'build': build, 'mode': mode,
      'started_at': clock.wallNow.toIso8601String(),
      'lang1': 'en', 'lang2': 'zh',
      'save_source_audio': saveSourceAudio, 'recording': ?recording,
      'speedups': speedups.toJson(),
      if (!prices.isEmpty) 'models': prices.models,
      ...setup,
      'direction_filter': _directionFilter.name,
      'audio_mode': audioMode.id, 'smoothness_mode': playback.smoothnessMode.id,
    });
    changed();
    warmUp([translator, voice], (e) { trace('warm_up', {'error': redactSecrets('$e')}); refused(e); });
    try {
      await devices.start();
    } catch (e) {
      trace('mic', {'state': 'failed', 'error': redactSecrets('$e')});
      await stop();
      rethrow;
    }
    if (status != SessionStatus.running) return;
    _linkDown();
    link.start();
  }

  void stopRecording() {
    if (!_recording) return;
    _recording = false;
    if (!running) return;
    trace('recording', {'state': 'stopped', 'samples': sampleClock.samples});
    changed();
  }

  /// While recording, sample index n is the WAV's sample n.
  void _onMic(Uint8List pcm) {
    if (status == SessionStatus.stopped) return;
    if (recordingActive) {
      journal.recordAudio(pcm);
      if (!recordingActive) changed();
    }
    final frame = MicFrame(_speaker.paused ? Uint8List(pcm.length) : pcm, sampleClock.advance(pcm.length ~/ 2));
    ring.add(frame);
    link.send(frame);
  }

  void setGlossary(Map<String, String> next) {
    translating.glossary = Map<String, String>.unmodifiable(next);
    _early?.reset('glossary_changed');
  }

  void setDirectionFilter(DirectionFilter next) {
    if (_directionFilter == next) return;
    _directionFilter = next;
    _clearFilteredPartial();
    if (running) trace('direction_filter', {'filter': next.name});
    changed();
  }

  void setSmoothnessMode(PlaybackSmoothnessMode next) {
    if (playback.smoothnessMode == next) return;
    playback.setSmoothnessMode(next);
    if (running) trace('smoothness_mode', {'mode': next.id});
    changed();
  }

  void setAudioMode(AudioRoutingMode next, {bool outputFallback = false}) {
    if (status == SessionStatus.stopping || stopped) return;
    final wasAutomatic = autoEchoGuardActive;
    autoEchoGuardActive = outputFallback;
    if (next == audioMode) {
      if (wasAutomatic != outputFallback) changed();
      return;
    }
    if (running) trace('audio_mode', {'mode': next.id, if (outputFallback) 'reason': 'output_fallback'});
    final speaker = next == AudioRoutingMode.speakerEchoGuard;
    if (speaker) playback.setSpeakerMode(true); // Reclaim stereo tails before selecting the mono sink.
    _speaker.setMode(next);
    if (!speaker) playback.setSpeakerMode(false);
    devices.setSpeakerMode(speaker);
  }

  void _onLinkClosed(String reason) {
    book.partial = null;
    _early?.reset('connection_closed');
    _downLook?.cancel();
    _linkDown();
    changed();
  }

  void _onFirstAudio(String id) {
    final s = _open[id];
    if (s == null) return;
    echo.playing(s, () => s.translation ?? s.arriving ?? ''); // the clauses that came stay when the voice is cut
    s.firstAudioMs = elapsedMs - s.speechEndMs;
    journal.append({'type': 'sentence_update', 'id': id, 'first_audio_mixer_ms': s.firstAudioMs});
  }

  void _onPlayed(String id, bool voiced) {
    final s = _open[id];
    if (s != null) finish(s, voiced ? SentenceState.played : SentenceState.textOnly, voiced ? null : 'no_audio');
  }

  void _onDropped(String id, String reason) {
    voicing.cancel(id);
    final s = _open[id];
    if (s != null) finish(s, SentenceState.textOnly, reason);
  }

  /// The `ignored` row of [text], heard from [startSample] to [endSample], that repeats the voice of [of]: the same
  /// from the check at the final and from the one on re-hearing, for the late-echo check by ear.
  void echoDropped(String text, Sentence of, int startSample, int endSample) => trace('ignored', {'reason': 'echo',
      'heard_text': text, 'echo_of': of.id, 'start_sample': startSample, 'end_sample': endSample,
      'speech_start_mono_ms': sampleClock.msOfSample(startSample) - _startMs,
      'voice_end_mono_ms': echo.endOf(of)! - _startMs});

  /// A sentence with figures gets one `sentence_update` with its `figures`; a check that fails leaves a trace.
  void translated(Sentence s) {
    final check = figureCheck, heard = s.heard, translation = s.translation;
    if (!s.supportsFigures || check == null || translation == null || stopped) return;
    late final Future<void> run;
    run = Future<void>(() async {
      if (!textHasFigures(heard, translation)) return;
      final r = await check(heard, translation);
      if (stopped || s.heard != heard || s.translation != translation) return;
      s.figures = r;
      journal.append({'type': 'sentence_update', 'id': s.id, 'figures': r.toJson()});
      changed();
    }).catchError((Object e) => trace('figures', {'id': s.id, 'error': redactSecrets('$e')})).whenComplete(() {
      _checks.remove(run);
    });
    _checks.add(run);
  }

  /// A stage was refused ([e] is a [Refusal]; any other error is not): the line shows it; the recognizer's refusal
  /// [ends] the call, and replaces one that did not. After Stop began, none changes it (rule 5: `session_end` has it).
  void refused(Object? e, {bool ends = false}) {
    if (e is! Refusal || !running) return;
    if (ends || refusal == null) refusal = e.redacted();
    changed();
    if (ends) unawaited((onRefused ?? stop)());
  }

  /// Puts [s] in its final [state] with its journal row, unless it is final already.
  void finish(Sentence s, SentenceState state, String? reason) {
    if (s.state.isFinal) return;
    voicing.cancel(s.id); // a voice still asked for would put a final sentence back to speaking
    echo.ended(s.id);
    // A voice can end or lose its place before the translation has arrived. Record its outcome once text settles.
    final voiceFirst = (s.boundTurn != null || voice is BoundTurnVoice) && state != SentenceState.notTranslated;
    final lostSlot = reason == 'backlog' || reason == 'voice_wait_timeout';
    if ((s.arriving != null || (s.translation == null && (voiceFirst || lostSlot))) && !stopped) {
      s.voiceEnded = (state, reason);
      return;
    }
    s
      ..boundTurn = null
      ..resolveRehear = null
      ..state = state
      ..reason = reason;
    _open.remove(s.id);
    journal.append({'type': 'sentence_update', 'id': s.id, 'state': state.code, 'reason': ?reason,
        ...meter.sentenceFields(s.usage)});
    changed();
  }

  final _exitDeadline = Completer<void>();
  Timer? _exitTimer;
  void boundStopForExit(Duration grace) {
    if (running || status == SessionStatus.stopping) _exitTimer ??= Timer(grace, () => _exitDeadline.complete());
  }
  Future<void> _waitForStop<T>(Future<T> work) => Future.any<void>([work.then<void>((_) {}), _exitDeadline.future]);

  /// Commits pending speech and gives translations a short grace before finalizing every sentence and exporting.
  Future<void> stop() async {
    if (status != SessionStatus.running) return;
    status = SessionStatus.stopping;
    _idleLook?.cancel();
    final retiring = recognizer is RetiringConnections ? recognizer as RetiringConnections : null;
    final drain = retiring?.drainRetiring();
    _speaker.dispose();
    _downLook?.cancel();
    // Silence both ears before closing output. Unfinished translations keep their grace period.
    voicing.cancelAll();
    for (final id in playback.clear()) {
      final s = _open[id];
      if (s != null && s.translation != null) finish(s, SentenceState.textOnly, 'stopped');
    }
    changed();
    try {
      onCaptureEnding?.call();
    } catch (e) {
      trace('output', {'state': 'close_failed', 'error': redactSecrets('$e')});
    }
    await _waitForStop(devices.stop());
    final recognitionStoppedAt = clock.nowMs;
    await _waitForStop(link.stop(draining: drain, keepForTranslation: retiring != null));
    book.partial = null;
    _early?.reset('stopped');
    final pending = translating.pending;
    final recognitionWait = Duration(milliseconds: clock.nowMs - recognitionStoppedAt);
    // An inferred input final can precede the server's own Stop response. Keep its remaining recognition grace.
    final remaining = drain != null ? deadlines.stopGrace - recognitionWait :
        link.settledDuringStop ? deadlines.stopGrace * 2 - recognitionWait : deadlines.stopGrace;
    if (pending.isNotEmpty && remaining > Duration.zero) {
      await _waitForStop(atMost(Future.wait(pending), remaining));
    }
    retiring?.stopDraining();
    translating.cancelAll();
    await Future<void>.delayed(Duration.zero); // the cancelled stages finish their sentences
    if (_checks.isNotEmpty) await _waitForStop(atMost(Future.wait(_checks.toList()), deadlines.stopGrace));
    for (final s in _open.values.toList()) {
      final state = s.translation == null ? SentenceState.notTranslated : SentenceState.textOnly;
      finish(s..arriving = null, state, 'stopped'); // its translation was cancelled: nothing more arrives
    }
    for (final stage in {translator, voice}) {
      if (stage is WarmStage) stage.close().ignore(); // the warm stages close, without waiting
    }
    await _speakerJobs.finishOrAbandon(this);
    final usage = meter.callFields(link.sentSamples, elapsedMs);
    stopRecording();
    status = SessionStatus.stopped;
    journal.append({
      'type': 'session_end',
      'ended_at': clock.wallNow.toIso8601String(),
      'duration_ms': elapsedMs,
      'sentences': book.totalSentences, 'turns': book.totalTurns,
      'reconnects': reconnects,
      'max_voice_backlog_ms': playback.peakWaitMs,
      'voices_dropped_for_backlog': playback.droppedForBacklog,
      'refused_pushes': devices.refusedPushes,
      'refusal': ?refusal?.text,
      ...usage,
    });
    journal.finish();
    _exitTimer?.cancel();
    changed();
  }

  /// A `trace` row, unless the call has stopped.
  void trace(String event, Map<String, Object?> fields) {
    if (status == SessionStatus.stopped) return;
    journal.append({'type': 'trace', 'event': event, 'at_ms': elapsedMs, ...fields});
  }

  void changed() => onChange?.call();
}
