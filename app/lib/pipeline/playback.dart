import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';

import '../config/settings.dart';
import 'audio_sink.dart';
import 'clock.dart';
import 'language.dart';
import 'speaker_turn_arbiter.dart';
import 'stages.dart';

export 'audio_sink.dart';

part 'playback_pacing.dart';

/// Each ear plays sentences in order. Only the head feeds the sink. Losing its output drops the sounding sentence.
/// The others wait whole. When more than [maxUnplayedMs] of unplayed audio precedes a newer sentence with audio,
/// the oldest sentences on that ear become text only until the wait is within the limit.
class PlaybackQueue {
  PlaybackQueue(
    this._sink, {
    Clock? clock,
    this._smoothnessMode = PlaybackSmoothnessMode.instantStream,
    bool speakerMode = false,
    this.maxUnplayedMs = 4000,
    this.maxUnvoicedWaitMs = 3500,
    this.onFirstAudio,
    this.onAudio,
    this.onOutputChanged,
    this.onPlayed,
    this.onDropped,
  }) : _clock = clock ?? SystemClock() { _arbiter.enabled = speakerMode; }

  final AudioSink _sink;
  final Clock _clock;
  final int maxUnplayedMs;
  final int maxUnvoicedWaitMs;
  PlaybackSmoothnessMode _smoothnessMode;
  PlaybackSmoothnessMode get smoothnessMode => _smoothnessMode;
  final Map<Lang, ({int startMs, int bytes})> _bursts = {};
  final _deliveryPaceRatios = <Lang, double>{};
  double? _lastPace;
  double? get deliveryPaceRatio => _lastPace;

  /// Audio handed to the sink ahead of what it plays (only the head sentence's audio).
  static const int leadMs = 1000;
  static const Duration tick = Duration(milliseconds: 100);
  static const int pauseMaxHoldAudioMs = 2000;
  static const int pacePieceMs = 1000;
  static const int pacePieceBytes = voiceSampleRate * 2 * pacePieceMs ~/ 1000;
  static const int paceMaxHoldMs = 1500;
  static const double paceSlowThreshold = 0.6;
  static const int paceMinMeasureMs = 600;
  static const int pacePlayingFloorMs = 60;

  /// The first audio of a sentence went to the sink.
  final void Function(String id)? onFirstAudio;

  /// Audio of a sentence went to the sink, which now holds [queuedMs] of it: its voice sounds
  /// until that has played, however long its stream stays open after it.
  final void Function(String id, int queuedMs)? onAudio;
  /// The lane was serviced or cleared. Its output may have started, drained or been cut.
  final void Function(Lang lane)? onOutputChanged;

  /// A sentence's audio has been played out ([voiced] is false when it had none).
  final void Function(String id, bool voiced)? onPlayed;

  /// A voice lost its place due to backlog, a reservation timeout, lost output or revoked consent.
  final void Function(String id, String reason)? onDropped;

  /// Captured at open so that a later direction switch cannot change whose permission a queued voice used.
  Set<Lang> Function(Lang source)? voiceConsents;
  final Map<Lang, List<_Slot>> _lanes = {Lang.zh: <_Slot>[], Lang.en: <_Slot>[]};
  Timer? _timer;
  int _nextTick = 0;
  late final _arbiter = SpeakerTurnArbiter(_clock, _serviceBoth);

  void _serviceBoth() {
    for (final lane in Lang.values) { if (_lanes[lane]!.isNotEmpty) _service(lane); }
  }

  void setSpeakerMode(bool enabled) {
    if (_arbiter.enabled == enabled) return;
    Lang? active;
    if (enabled) {
      active = Lang.values.where((lane) => _lanes[lane]!.firstOrNull?.started == true && _sink.queuedMs(lane) > 0)
          .firstOrNull;
      for (final lane in Lang.values) {
        final head = _lanes[lane]!.firstOrNull;
        if (head == null || !head.started || _sink.queuedMs(lane) == 0 && head.ended) continue;
        active ??= lane;
        if (active == lane) continue;
        head.requeue(_arbiter.reclaim(lane, _sink.queuedMs(lane)));
        _sink.clear(lane);
      }
    }
    _arbiter.setMode(enabled, active);
    _serviceBoth();
  }

  /// Most unplayed voice ahead of a newer sentence on one ear, measured before applying the backlog limit.
  int peakWaitMs = 0;

  /// Sentences the 4 s rule dropped.
  int droppedForBacklog = 0;

  int length(Lang lane) => _lanes[lane]!.length;

  /// Stop queued and playing audio on this ear that relied on the withdrawn permission.
  void revokeVoice(Lang lane, {Lang? speaker}) {
    final slots = _lanes[lane]!, count = slots.length;
    for (var i = count - 1; i >= 0; i--) {
      if (speaker == null || slots[i].consents.contains(speaker)) _drop(lane, 'voice_consent_revoked', i);
    }
    if (slots.length == count) return;
    if (slots.isEmpty) _resetPace(lane);
    _service(lane);
  }

  void setSmoothnessMode(PlaybackSmoothnessMode mode) {
    if (_smoothnessMode == mode) return;
    _smoothnessMode = mode;
    for (final lane in Lang.values) {
      if (mode == PlaybackSmoothnessMode.instantStream) _lanes[lane]!.firstOrNull?.releasePace();
      _service(lane);
    }
  }

  /// Unplayed milliseconds on [lane]: what the sink holds plus what waits here.
  int unplayedMs(Lang lane) {
    final slots = _lanes[lane]!;
    if (slots.isEmpty) return 0;
    final held = slots.fold<int>(0, (n, s) => n + s.heldBytes);
    return (slots.first.started ? _sink.queuedMs(lane) : 0) + voiceMs(held);
  }

  /// Reserves the place of sentence [id] on [lane]; sentences play in the order they are opened.
  void open(String id, Lang lane, {Set<Lang>? consents}) {
    if (_find(id) != null) return;
    _lanes[lane]!.add(_Slot(id, consents ?? voiceConsents?.call(lane.other) ?? const {}, _clock.nowMs));
  }

  void add(String id, Uint8List pcm16) {
    if (_find(id) case (final lane, final index) when pcm16.isNotEmpty) {
      final slot = _lanes[lane]![index];
      _measure(lane, pcm16.length);
      slot.chunks.add(pcm16);
      slot.heldBytes += pcm16.length;
      _service(lane);
    }
  }

  /// All audio of sentence [id] has arrived.
  void end(String id) {
    if (_find(id) case (final lane, final index)) {
      _resetPace(lane);
      _lanes[lane]![index].ended = true;
      _service(lane);
    }
  }

  /// Takes sentence [id] off its ear (its voice failed, or the call stops).
  void cancel(String id) {
    if (_find(id) case (final lane, final index)) {
      _resetPace(lane);
      final slot = _lanes[lane]!.removeAt(index);
      if (index == 0 && slot.started) { _sink.clear(lane); _arbiter.finished(lane); }
      _service(lane);
    }
  }

  /// Empties both ears; returns the ids that were still waiting or playing.
  List<String> clear() {
    final ids = <String>[];
    for (final lane in Lang.values) {
      final slots = _lanes[lane]!;
      if (slots.isNotEmpty && slots.first.started) _sink.clear(lane);
      ids.addAll(slots.map((s) => s.id));
      slots.clear();
      onOutputChanged?.call(lane);
    }
    _timer?.cancel();
    _timer = null;
    _arbiter.clear();
    _bursts.clear();
    _deliveryPaceRatios.clear();
    _lastPace = null;
    return ids;
  }

  /// The ear of sentence [id] and its place there; null when it is on neither.
  (Lang, int)? _find(String id) {
    for (final lane in Lang.values) {
      final index = _lanes[lane]!.indexWhere((s) => s.id == id);
      if (index >= 0) return (lane, index);
    }
    return null;
  }

  /// Reads the sink queue once, applies the backlog limit, and feeds the head until it plays out.
  void _service(Lang lane) {
    final slots = _lanes[lane]!;
    final output = _sink.output;
    if (slots.isNotEmpty && slots.first.started && slots.first.output != output) _drop(lane, 'output_lost');
    _expireReservations(lane, slots);
    var queued = slots.isNotEmpty && slots.first.started ? _sink.queuedMs(lane) : 0;
    var wait = _waitMs(slots, queued);
    if (wait > peakWaitMs) peakWaitMs = wait;
    while (wait > maxUnplayedMs) {
      droppedForBacklog++;
      _drop(lane, 'backlog');
      _expireReservations(lane, slots);
      queued = 0;
      wait = _waitMs(slots, queued);
    }
    while (output != 0 && slots.isNotEmpty) {
      final head = slots.first;
      if (head.chunks.isNotEmpty && (!_canFeed(lane, head, queued, slots) ||
          !_arbiter.admit(lane, () => _readyOn(lane.other)))) { break; }
      while (head.chunks.isNotEmpty && queued < leadMs) {
        final chunk = head.chunks.first;
        final accepted = _sink.push(lane, chunk);
        if (!accepted && queued > 0) break;
        head.heldBytes -= head.chunks.removeFirst().length;
        if (!accepted) continue;
        _arbiter.pushed(lane, queued, chunk);
        queued += voiceMs(chunk.length);
        head.output = output;
        if (!head.firstReported) {
          head.firstReported = true;
          onFirstAudio?.call(head.id);
        }
        onAudio?.call(head.id, queued);
      }
      if (!head.ended || head.chunks.isNotEmpty) break;
      if (head.started && !head.endSent) {
        head.endSent = true;
        _sink.endSentence(lane);
        if (queued > 0) onAudio?.call(head.id, queued); // a rest held back plays now
      }
      if (head.started && queued > 0) break;
      slots.removeAt(0);
      if (head.started) _arbiter.finished(lane);
      queued = 0;
      onPlayed?.call(head.id, head.firstReported);
      _expireReservations(lane, slots);
    }
    onOutputChanged?.call(lane);
    _schedule();
  }

  bool _readyOn(Lang lane) {
    final slots = _lanes[lane]!, head = slots.firstOrNull;
    return head != null && head.chunks.isNotEmpty && _canFeed(lane, head, 0, slots);
  }

  void _drop(Lang lane, String reason, [int index = 0]) {
    final old = _lanes[lane]!.removeAt(index);
    if (!old.ended) _resetPace(lane);
    if (old.started) { _sink.clear(lane); _arbiter.finished(lane); }
    onDropped?.call(old.id, reason);
  }

  void _schedule() {
    final busy = _lanes.values.any((s) => s.isNotEmpty);
    if (!busy) {
      _timer?.cancel();
      _timer = null;
    } else {
      var delay = tick.inMilliseconds;
      for (final MapEntry(key: lane, value: slots) in _lanes.entries) {
        final head = slots.firstOrNull;
        if (_reservationLeft(slots) case final left? when left > 0 && left < delay) delay = left;
        if (_arbiter.enabled && head != null && head.started && head.ended && head.chunks.isEmpty) {
          final left = _sink.queuedMs(lane);
          if (left > 0 && left < delay) delay = left;
        }
        if (head?.paceHoldStartMs case final since?) {
          final left = since + paceMaxHoldMs - _clock.nowMs;
          if (left > 0 && left < delay) delay = left;
        }
      }
      if (_timer != null && _nextTick <= _clock.nowMs + delay) return;
      _timer?.cancel();
      _nextTick = _clock.nowMs + delay;
      _timer = Timer(Duration(milliseconds: delay), () { _timer = null; _serviceBoth(); });
    }
  }
}
