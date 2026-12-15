part of 'playback.dart';

class _Slot {
  _Slot(this.id, this.consents, this.openedAtMs);

  final String id;
  final int openedAtMs;
  final Set<Lang> consents;
  final chunks = Queue<Uint8List>();
  int heldBytes = 0;
  bool ended = false;
  bool endSent = false, firstReported = false;
  bool pauseReleased = false;
  bool paceReleased = false;
  int? paceHoldStartMs;

  void requeue(Iterable<Uint8List> tail) {
    for (final chunk in tail.toList().reversed) {
      chunks.addFirst(chunk);
      heldBytes += chunk.length;
    }
    output = 0;
    endSent = false;
  }

  void releasePace() {
    paceReleased = true;
    paceHoldStartMs = null;
  }

  /// The output its first audio went to; 0 until then.
  int output = 0;
  bool get started => output != 0;
}

extension _Pacing on PlaybackQueue {
  int? _reservationLeft(List<_Slot> slots) {
    if (slots.length < 2) return null;
    final head = slots.first;
    if (head.started || head.ended || head.chunks.isNotEmpty || !slots.skip(1).any((s) => s.chunks.isNotEmpty)) {
      return null;
    }
    return head.openedAtMs + maxUnvoicedWaitMs - _clock.nowMs;
  }

  void _expireReservations(Lang lane, List<_Slot> slots) {
    while ((_reservationLeft(slots) ?? 1) <= 0) {
      _drop(lane, 'voice_wait_timeout');
    }
  }

  void _resetPace(Lang lane) {
    _bursts.remove(lane);
    _deliveryPaceRatios.remove(lane);
  }

  /// Voice that plays on an ear before the newest sentence that has audio.
  int _waitMs(List<_Slot> slots, int queued) {
    final newest = slots.lastIndexWhere((s) => s.started || s.heldBytes > 0);
    var ms = newest > 0 ? queued : 0;
    for (var i = 0; i < newest; i++) {
      ms += voiceMs(slots[i].heldBytes);
    }
    return ms;
  }

  void _measure(Lang lane, int bytes) {
    final now = _clock.nowMs;
    final burst = _bursts[lane];
    final burstStartMs = burst?.startMs ?? now;
    final burstBytes = (burst?.bytes ?? 0) + bytes;
    _bursts[lane] = (startMs: burstStartMs, bytes: burstBytes);
    final wallMs = now - burstStartMs;
    if (wallMs >= PlaybackQueue.paceMinMeasureMs) {
      _lastPace = _deliveryPaceRatios[lane] = (voiceMs(burstBytes) / wallMs).clamp(0.05, 5.0);
    }
  }

  bool _canFeed(Lang lane, _Slot head, int queued, List<_Slot> slots) {
    if (_smoothnessMode == PlaybackSmoothnessMode.waitForPause) {
      if (head.pauseReleased) return true;
      final capBytes = voiceSampleRate * 2 * math.min(PlaybackQueue.pauseMaxHoldAudioMs, maxUnplayedMs ~/ 2) ~/ 1000;
      final followerHasAudio = slots.length > 1 && slots.skip(1).any((s) => s.heldBytes > 0);
      head.pauseReleased = head.ended || head.heldBytes >= capBytes || followerHasAudio;
      return head.pauseReleased;
    }
    if (_smoothnessMode == PlaybackSmoothnessMode.instantStream) return true;
    final ratio = _deliveryPaceRatios[lane];
    final slow = ratio != null && ratio < PlaybackQueue.paceSlowThreshold;
    if (slow && !head.ended && !(head.paceReleased && queued > PlaybackQueue.pacePlayingFloorMs)) {
      head.paceReleased = false;
      final now = _clock.nowMs;
      final since = head.paceHoldStartMs ??= now;
      if (head.heldBytes < PlaybackQueue.pacePieceBytes && now - since < PlaybackQueue.paceMaxHoldMs) return false;
    }
    head.releasePace();
    return true;
  }
}
