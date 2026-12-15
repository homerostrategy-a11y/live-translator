import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../audio/foreground.dart';
import '../audio/mixer.dart';
import '../config/settings.dart';
import '../pipeline/clock.dart';
import '../pipeline/devices.dart';
import '../pipeline/language.dart';
import '../pipeline/stages.dart';
import '../providers/call_stages.dart';
import '../store/files.dart';

/// A late Stop may release its own resources, but cannot close a newer owner's devices.
class LiveCall {
  LiveCall(this.owner, this.stages, this.mic);
  final int owner;
  final CallStages stages;
  final MicSource mic;
  Future<void>? _ending;

  Future<void> end(bool Function() ownsDevices, void Function() closeOutput, ForegroundService service) =>
      _ending ??= _release(ownsDevices, closeOutput, service);

  Future<void> _release(bool Function() ownsDevices, void Function() closeOutput, ForegroundService service) async {
    try {
      try {
        if (ownsDevices()) closeOutput();
      } finally {
        stages.close();
      }
    } finally {
      const limit = DeviceCheckRunner.nativeLimit;
      if (mic case final DisposableMic m) await atMost(Future<void>.sync(m.dispose), limit);
      if (ownsDevices()) await atMost(service.stop(owner: owner), limit, propagateErrors: true);
    }
  }
}

class DeviceCheckRunner {
  DeviceCheckRunner({required this.clock, required this.mixer, required this.foreground, required this.makeMic,
      required this.ops, required this.deviceCheckFile, required this.version, required this.redact,
      required this.settings, required this.claim, required this.owns, required this.disposed, required this.changed});

  final Clock clock;
  final MixerSink mixer;
  final ForegroundService foreground;
  final MicSource Function(Future<void> Function()) makeMic;
  final FileOps ops;
  final File deviceCheckFile;
  final String version;
  final String Function(Object?) redact;
  final AppSettings Function() settings;
  final int Function() claim;
  final bool Function(int) owns;
  final bool Function() disposed;
  final void Function() changed;

  static const int checkMs = 5000, silenceMs = 1000, stepLimitMs = 3000;
  static const nativeLimit = Duration(milliseconds: stepLimitMs);
  String? deviceCheck;
  Map<String, Object?>? lastDeviceCheck;
  bool checking = false;

  Future<Map<String, Object?>?> checkDevices(Future<void> ended) async {
    if (checking || disposed()) return null;
    checking = true;
    changed();
    try {
      await atMost(ended, nativeLimit);
      if (disposed()) return null;
      return await _runDeviceCheck(claim());
    } finally {
      checking = false;
      if (!disposed()) changed();
    }
  }

  Future<void> _stopForeground(int owner) async {
    if (owns(owner)) await foreground.stop(owner: owner);
  }

  /// Five seconds of capture after permission, with one second of silence to each ear.
  Future<Map<String, Object?>?> _runDeviceCheck(int owner) async {
    final s = settings(), mic = <String>[], out = <String>[];
    Future<void> step(List<String> errors, FutureOr<void> Function() action, String prefix) async {
      try {
        await atMost<void>(Future<void>.sync(action), nativeLimit, propagateErrors: true,
            onTimeout: () => errors.add('${prefix}it had not ended after $stepLimitMs ms.'));
      } catch (e) {
        errors.add('$prefix$e');
      }
    }

    var accepting = true;
    bool current() => accepting && owns(owner) && !disposed();
    final m = makeMic(() async {
      if (!current()) throw StateError('The device check has ended.');
      await foreground.start(owner: owner);
      if (!current()) throw StateError('The device check has ended.');
    });
    StreamSubscription<Uint8List>? input;
    var samples = 0, from = clock.nowMs, readMs = 0, got = 0, expected = 0;
    var opened = false, started = false, took = false;
    int? endedAt;
    var checkedSplit = mixer.effectiveSplit;
    try {
      try {
        if (m is PermissionMic) await m.requestPermission();
        if (!current()) return null;
        final opening = m is PermissionMic ? m.startPermitted() : m.start();
        final stream = await atMost(opening, nativeLimit, propagateErrors: true, onTimeout: () {
          accepting = false;
          mic.add('Opening the microphone exceeded $stepLimitMs ms.');
          unawaited(opening.then<void>((_) => atMost(m.stop(), nativeLimit), onError: (Object _) {}));
        });
        if (stream != null) {
          input = stream.listen((pcm) => samples += pcm.length ~/ 2,
              onError: (Object e) => mic.add('$e'), onDone: () => endedAt ??= clock.nowMs - from);
          started = true;
        }
      } catch (e) {
        mic.add('$e');
      }
      from = clock.nowMs;
      await Future<void>.delayed(const Duration(milliseconds: 120));
      if (disposed() || !owns(owner)) return null;
      await step(out, () {
        if (!(opened = mixer.open(deviceId: s.outputDeviceId, split: s.earSplit))) out.add('${mixer.lastError}');
      }, 'The output did not open: ');
      if (opened) {
        await step(out, () {
          final zeros = Uint8List(voiceSampleRate * silenceMs ~/ 1000 * 2);
          for (final lane in Lang.values) { mixer.push(lane, zeros); }
          final n = mixer.refusedPushes;
          if (n > 0) out.add('The output refused $n of its ${Lang.values.length} pushes of silence.');
        }, 'The output did not take the silence: ');
      }
      took = opened && out.isEmpty;
      checkedSplit = mixer.effectiveSplit;
      await Future<void>.delayed(Duration(milliseconds: from + checkMs - clock.nowMs));
      if (disposed() || !owns(owner)) return null;
      readMs = started ? clock.nowMs - from : 0;
      got = samples;
      expected = micSampleRate * readMs ~/ 1000;
      final ended = endedAt;
      if (mic.isEmpty && (ended != null || got < expected * 0.8 || got > expected * 1.1)) {
        mic.add('${ended == null ? '' : 'The stream ended at $ended of $readMs ms. '}$got of $expected samples came.');
      }
      await step(out, () => out.addAll([if (opened) ?mixer.fault]), 'The output could not be read: ');
    } finally {
      accepting = false;
      unawaited(input?.cancel());
      if (owns(owner)) await step(out, mixer.close, 'The output did not close: ');
      await step(mic, m is DisposableMic ? m.dispose : m.stop, 'The microphone did not stop: ');
      await step(mic, () => _stopForeground(owner), 'The foreground service did not stop: ');
    }
    if (disposed() || !owns(owner)) return null;
    final result = {
      'checked_at': clock.wallNow.toIso8601String(), 'build': version, 'platform': Platform.operatingSystem,
      'microphone': {'passed': mic.isEmpty, 'samples': got, 'expected': expected, 'read_ms': readMs,
          'rate_hz': micSampleRate, 'error': mic.isEmpty ? null : redact(mic.join(' '))},
      'output': {'passed': opened && out.isEmpty, 'device': s.outputDeviceId,
          'ear_split': checkedSplit.name, 'rate_hz': voiceSampleRate,
          'silence_ms_each_ear': took ? silenceMs : 0,
          'refused_pushes': mixer.refusedPushes, 'error': out.isEmpty ? null : redact(out.join(' '))},
    };
    final text = const JsonEncoder.withIndent('  ').convert(result);
    lastDeviceCheck = result;
    try {
      ops.writeTextAtomic(deviceCheckFile, '$text\n');
      deviceCheck = '$text\nSaved to ${deviceCheckFile.path}';
    } catch (e) {
      deviceCheck = '$text\nNot saved: ${redact(e)}';
    }
    return result;
  }
}
