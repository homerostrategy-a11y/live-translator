import 'dart:async';
import 'dart:math' as math;

import '../config/settings.dart';
import 'audio_sink.dart';
import 'clock.dart';
import 'language.dart';

/// Follows audio at the output on both lanes. A slow voice stream can stay open long after its
/// last sound. Only sound and its acoustic release tail pause recognition.
class SpeakerGuard {
  SpeakerGuard(this._clock, this._sink, this._mode, this._changed, {this.onMute}) {
    _routeOutput();
  }

  static const int releaseTailMs = 450;
  final Clock _clock;
  final AudioSink _sink;
  final void Function() _changed;
  final void Function(bool muted)? onMute;
  AudioRoutingMode _mode;
  AudioRoutingMode get mode => _mode;
  final Map<Lang, int> _ends = {};
  Timer? _timer;
  int? _releaseAt;
  bool _disposed = false;

  bool get paused => _releaseAt != null;

  void setMode(AudioRoutingMode next) {
    if (_disposed || next == _mode) return;
    _mode = next;
    _routeOutput();
    _ends.clear();
    if (_mode == AudioRoutingMode.speakerEchoGuard) {
      for (final lane in Lang.values) { _read(lane); }
    }
    _schedule(modeChanged: true);
  }

  void _routeOutput() {
    if (_sink case final SpeakerOutput out) out.setSpeakerMode(_mode == AudioRoutingMode.speakerEchoGuard);
  }

  void outputChanged(Lang lane) {
    if (_disposed || _mode != AudioRoutingMode.speakerEchoGuard) return;
    _read(lane);
    _schedule();
  }

  void _read(Lang lane) {
    final now = _clock.nowMs;
    final ms = switch (_sink) {
      final SpeakerOutput out => out.soundingMs(lane),
      final out => out.output > 0 ? out.queuedMs(lane) : 0,
    };
    if (ms > 0) {
      _ends[lane] = now + ms;
    } else if ((_ends[lane] ?? now) > now) {
      _ends[lane] = now; // cut or lost output: start the tail here
    }
  }

  void _schedule({bool modeChanged = false}) {
    final now = _clock.nowMs;
    final until = _ends.values.fold(now, (last, end) => math.max(last, end + releaseTailMs));
    final next = until > now ? until : null;
    final wasPaused = paused;
    if (next != _releaseAt) {
      _timer?.cancel();
      _releaseAt = next;
      if (next != null) {
        _timer = Timer(Duration(milliseconds: next - now), () {
          for (final lane in Lang.values) { _read(lane); }
          _schedule();
        });
      }
    }
    if (paused != wasPaused) onMute?.call(paused);
    if (modeChanged || paused != wasPaused) _changed();
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    if (paused) onMute?.call(false);
    _releaseAt = null;
    _ends.clear();
  }
}
