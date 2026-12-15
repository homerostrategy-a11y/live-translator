/// The devices of a call and their faults: a microphone that stops delivering and returns (a phone
/// call), a capture that ends or gives an error, and an output that goes away and comes back
/// (earbuds). Each is noticed, written to the journal and put right where the app can; the call
/// carries on. Rule 6 (no watchdog) is about provider connections: no timer here touches one.
library;

import 'dart:async';
import 'dart:typed_data';

import 'clock.dart';
import 'stages.dart';

/// A microphone that tells what its capture does by itself: `pause` when the system takes it (a
/// phone call), `record` when it has it back, `stop`, and why a take ended that the app did not end.
abstract class ReportingMic implements MicSource {
  Stream<String> get reports;
}

/// Capture profiles are applied when the platform opens a take.
abstract interface class RoutableMic implements MicSource {
  bool get speakerMode;
  set speakerMode(bool enabled);
}

/// Permission can take as long as the user needs. Opening the device after permission has a deadline.
abstract interface class PermissionMic implements MicSource {
  Future<void> requestPermission();
  Future<Stream<Uint8List>> startPermitted();
}

/// The output, as far as the watch needs it.
abstract class OutputDevice {
  /// Why the output cannot play where it was opened, or null: `stopped` (its device went away),
  /// `closed` (it could not be opened again) or `moved` (the system default is another device now).
  String? get fault;

  /// Opens the output again as it was last opened.
  bool reopen();
  bool get fellBackToSpeaker => false;

  /// Pushes the output refused since it was opened for the call (its buffer was full).
  int get refusedPushes;
}

abstract interface class RoutedOutput implements OutputDevice {
  set onOutputFallbackToSpeaker(void Function()? handler);
}

/// Watches the microphone and the output of one call.
///
/// The microphone: [stalledAfterMs] without samples is a row (`stalled`), and so are the first
/// samples after a gap the sample clock counts, with the gap's length and the place in the
/// recording where it goes on (`resumed`). After [every] without samples the watch reopens the
/// capture. With [detectSilence], digital zeros also trigger recovery. Automatic attempts are at least [every] apart.
///
/// The output is checked every [every], as Live Translator 1 does: a fault is a row, and the
/// output is opened again as soon as it can be, with a row.
class DeviceWatch {
  DeviceWatch(this._clock, this._samples, this._mic, Object output, this._grace,
      {required this.onAudio, required this.trace, this.onChange, this.onSpeakerFallback, this.detectSilence = true})
      : _output = output is OutputDevice ? output : null;

  static const int stalledAfterMs = 2000;
  static const Duration every = Duration(seconds: 5);

  final Clock _clock;
  final SampleClock _samples;
  final MicSource _mic;
  final bool detectSilence;
  final OutputDevice? _output;

  /// How long stopping a capture may take.
  final Duration _grace;

  /// Every frame of the microphone, in order; it moves the sample clock on.
  final void Function(Uint8List pcm16) onAudio;
  final void Function(String event, Map<String, Object?> fields) trace;
  final void Function()? onChange; // [micSilent] or [outputLost], which the live view shows, has changed
  final void Function()? onSpeakerFallback;

  StreamSubscription<Uint8List>? _audio;
  Completer<void>? _captureEnd;
  StreamSubscription<String>? _reports;
  Timer? _second, _check, _retry;
  bool _stopped = false, _stalled = false, _gotAudio = false, _ended = false;
  bool _silenced = false, _waitingForLateOpen = false;
  int? _zeroSince;
  int _nextRecovery = 0;
  int _silenceRecoveries = 0;

  /// When the last frame came, and since when the open capture has been silent.
  int _lastMs = 0, _quietMs = 0, _tries = 0;
  int? _outputLostMs;
  String? _lastError;

  int get refusedPushes => _output?.refusedPushes ?? 0;

  /// The microphone gives nothing, until samples come: a silence that was noticed (the `stalled` row), or a
  /// capture that ended and was not opened again at once. And there is no output where one was asked for, from
  /// the look that found it gone until it is open again.
  bool get micSilent => _stalled || _ended || _silenced;
  bool get outputLost => _outputLostMs != null;

  /// Opens the microphone and starts watching. A microphone that cannot start is the caller's error.
  Future<void> start() async {
    final mic = _mic;
    if (mic is ReportingMic) {
      _reports = mic.reports.listen((r) {
        const prefix = 'capture_overflow:';
        final dropped = r.startsWith(prefix) ? int.tryParse(r.substring(prefix.length)) : null;
        if (dropped != null && dropped > 0) {
          trace('capture_overflow', {'dropped_frames': dropped});
        } else {
          trace('mic', {'report': redactSecrets(r)});
        }
      });
    }
    final stream = await _startMic();
    if (_stopped) return mic.stop(); // Stop came while the microphone was starting
    if (_output case final RoutedOutput out) out.onOutputFallbackToSpeaker = onSpeakerFallback;
    _lastMs = _clock.nowMs;
    _listen(stream);
    _second = Timer.periodic(const Duration(seconds: 1), (_) => _checkMic());
    _check = Timer.periodic(every, (_) => _checkOutput());
  }

  void setSpeakerMode(bool enabled) {
    final mic = _mic;
    if (mic is! RoutableMic || mic.speakerMode == enabled) return;
    mic.speakerMode = enabled;
    if (_audio != null) resume();
  }

  Future<Stream<Uint8List>> _startMic({bool reopening = false}) async {
    final mic = _mic;
    final open = reopening && mic is PermissionMic ? mic.startPermitted : mic.start;
    if (mic is! RoutableMic) return open();
    // A route change can arrive during the permission dialog or an asynchronous platform open.
    while (true) {
      final requested = mic.speakerMode;
      final stream = await open();
      if (_stopped || requested == mic.speakerMode) return stream;
      await atMost(mic.stop(), _grace);
      if (_stopped) return stream;
    }
  }

  /// Ends the watch and the capture; no timer is left.
  Future<void> stop() async {
    _stopped = true;
    _second?.cancel();
    _check?.cancel();
    _retry?.cancel();
    if (_output case final RoutedOutput out) out.onOutputFallbackToSpeaker = null;
    final audio = _audio;
    _audio = null;
    final ended = _captureEnd;
    // The recorder may finish its platform stop before the last stream event reaches Dart.
    await atMost(Future.wait([_mic.stop(), if (audio != null && _mic is DisposableMic && ended != null) ended.future]),
        _grace);
    unawaited(_reports?.cancel());
    unawaited(audio?.cancel());
  }

  void _listen(Stream<Uint8List> stream) {
    _gotAudio = false;
    _quietMs = _clock.nowMs;
    _zeroSince = null;
    final ended = _captureEnd = Completer<void>();
    _audio = stream.listen(_onData, onError: (Object e) => _lost('error', e), onDone: () {
      ended.complete();
      _lost('ended');
    });
  }

  void _onData(Uint8List pcm) {
    if (pcm.length < 2) return;
    if (_stopped) return onAudio(pcm);
    final was = micSilent, wasSilenced = _silenced;
    final count = pcm.length ~/ 2, late = _clock.nowMs - _lastMs - _samples.samplesToMs(count);
    _lastMs = _quietMs = _clock.nowMs;
    _gotAudio = true;
    onAudio(pcm);
    if (detectSilence && pcm.every((b) => b == 0)) {
      if (late >= stalledAfterMs) _zeroSince = null;
      final zeroMs = _lastMs - (_zeroSince ??= _lastMs);
      if (!_silenced && zeroMs >= 3000) {
        _silenced = true;
        trace('mic', {'state': 'silenced', 'silent_ms': zeroMs});
      }
    } else {
      _zeroSince = null;
      _silenced = false;
      _silenceRecoveries = 0;
      _nextRecovery = 0;
    }
    if (!_silenced && (_stalled || wasSilenced || _samples.gapBefore > 0)) {
      trace('mic', {'state': 'resumed', 'gap_ms': late, 'sample': _samples.samples - count});
    }
    _stalled = _ended = false;
    if (was != micSilent) onChange?.call();
    if (_silenced) _recover('silenced');
  }

  void _checkMic() {
    final silent = _clock.nowMs - _quietMs;
    if (_audio == null || silent < stalledAfterMs) return;
    if (!_stalled) {
      _stalled = true;
      trace('mic', {'state': 'stalled', 'silent_ms': silent});
      onChange?.call();
    }
    if (silent >= every.inMilliseconds) _recover('stalled');
  }

  void _recover(String reason) {
    if (_audio == null || _clock.nowMs < _nextRecovery) return;
    if (reason == 'silenced') {
      if (_silenceRecoveries >= 2) return;
      _silenceRecoveries++;
    }
    _restart(reason);
  }

  void _lost(String state, [Object? error]) {
    if (_audio == null || _stopped) return;
    unawaited(_audio?.cancel());
    _audio = null;
    trace('mic', {'state': state, if (error != null) 'error': redactSecrets('$error')});
    _tries = 0;
    _lastError = null;
    // A capture that opens and breaks before it gives any audio is not opened again without a pause.
    _retry = Timer(_gotAudio ? Duration.zero : every, () => unawaited(_reopen(null)));
    _ended = !_gotAudio;
    onChange?.call();
  }

  /// The Resume action: the capture is stopped and opened again now, with a row for the ask; the row of that
  /// try is the result. A capture that does not open is tried again every [every], as one that ended is.
  void resume() {
    if (_stopped || _second == null) return;
    _silenceRecoveries = 0;
    trace('mic', {'state': 'resume_asked'});
    if (_audio == null && _retry?.isActive != true) return; // it is being opened now
    _restart(null);
  }

  void _restart(String? reason) {
    _retry?.cancel();
    unawaited(_audio?.cancel());
    _audio = null;
    _tries = 0;
    _lastError = null;
    _nextRecovery = _clock.nowMs + every.inMilliseconds;
    scheduleMicrotask(() => unawaited(_reopen(reason)));
  }

  Future<void> _reopen(String? reason) async {
    if (_stopped) return;
    if (reason != null) _nextRecovery = _clock.nowMs + every.inMilliseconds;
    _tries++;
    try {
      if (_waitingForLateOpen) throw TimeoutException('The microphone is still opening.');
      await atMost(_mic.stop(), _grace);
      if (_stopped) return;
      final open = _startMic(reopening: true);
      final stream = await open.timeout(const Duration(seconds: 3), onTimeout: () {
        _waitingForLateOpen = true;
        unawaited(open.then<void>((_) => atMost(_mic.stop(), _grace), onError: (Object _) {})
            .whenComplete(() => _waitingForLateOpen = false));
        throw TimeoutException('Opening the microphone exceeded 3000 ms.');
      });
      if (_stopped) return _mic.stop();
      _listen(stream);
      trace('mic', {'state': 'reopened', 'tries': _tries, 'reason': ?reason});
    } catch (e) {
      if (_stopped) return;
      final error = redactSecrets('$e');
      if (error != _lastError) trace('mic', {'state': 'reopen_failed', 'tries': _tries, 'error': error});
      _lastError = error;
      _retry = Timer(every, () => unawaited(_reopen(reason)));
      _ended = true;
      onChange?.call();
    }
  }

  void _checkOutput() {
    final out = _output, fault = out?.fault;
    if (out == null || fault == null) return;
    if (_outputLostMs == null) trace('output', {'state': fault});
    final lost = _outputLostMs ??= _clock.nowMs;
    if (out.reopen()) {
      trace('output', {'state': 'reopened', 'away_ms': _clock.nowMs - lost});
      _outputLostMs = null;
      if (out.fellBackToSpeaker) onSpeakerFallback?.call();
    }
    onChange?.call();
  }
}
