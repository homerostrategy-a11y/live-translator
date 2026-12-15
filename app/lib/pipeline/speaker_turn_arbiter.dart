import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'clock.dart';
import 'language.dart';
import 'stages.dart';

const int speakerSwitchGapMs = 220;

/// Grants one loudspeaker turn per sentence. The opposite ready lane gets first choice at a sentence boundary.
class SpeakerTurnArbiter {
  SpeakerTurnArbiter(this.clock, this.wake);
  final Clock clock;
  final void Function() wake;
  bool enabled = false;
  Lang? _activeLane, _lastLane;
  int _endedAt = 0;
  Timer? _gap;

  bool admit(Lang lane, bool Function() oppositeReady) {
    if (!enabled) return true;
    if (_activeLane != null) return _activeLane == lane;
    if (_lastLane == lane && oppositeReady()) return false;
    if (_lastLane == lane.other) {
      final left = _endedAt + speakerSwitchGapMs - clock.nowMs;
      if (left > 0) {
        _gap ??= Timer(Duration(milliseconds: left), () { _gap = null; wake(); });
        return false;
      }
    }
    return true;
  }

  void finished(Lang lane) {
    _submitted.remove(lane);
    if (_activeLane != lane) return;
    _activeLane = null;
    _lastLane = lane;
    _endedAt = clock.nowMs;
    _gap?.cancel();
    _gap = Timer(Duration.zero, () { _gap = null; wake(); });
  }

  void setMode(bool value, Lang? alreadyPlaying) {
    _gap?.cancel();
    _gap = null;
    enabled = value;
    _lastLane = null;
    _activeLane = value ? alreadyPlaying : null;
  }

  // Retain just the sink's unplayed tail. When two headset lanes are sounding at a mode change,
  // the second tail can return to its sentence's queue before the hardware switches to the loudspeaker.
  final _submitted = <Lang, Queue<Uint8List>>{};
  void pushed(Lang lane, int queuedMs, Uint8List chunk) {
    if (enabled) _activeLane = lane;
    final tail = _submitted.putIfAbsent(lane, Queue.new);
    _keepTail(tail, queuedMs);
    tail.addLast(chunk);
  }

  Iterable<Uint8List> reclaim(Lang lane, int queuedMs) {
    final tail = _submitted.remove(lane) ?? Queue<Uint8List>();
    _keepTail(tail, queuedMs);
    return tail;
  }

  void _keepTail(Queue<Uint8List> chunks, int ms) {
    var discard = chunks.fold<int>(0, (n, c) => n + c.length) - ms * voiceSampleRate * 2 ~/ 1000;
    while (discard > 0 && chunks.isNotEmpty) {
      final first = chunks.removeFirst();
      if (discard < first.length) chunks.addFirst(Uint8List.sublistView(first, discard));
      discard -= first.length;
    }
  }

  void clear() {
    setMode(enabled, null);
    _submitted.clear();
  }
}
