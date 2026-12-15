import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:local_audio_stream/local_audio_stream.dart';

import '../config/settings.dart';
import '../pipeline/devices.dart';
import '../pipeline/language.dart';
import '../pipeline/playback.dart';
import '../pipeline/stages.dart';
import '../store/files.dart';

export 'package:local_audio_stream/local_audio_stream.dart' show softLimit, toFloat, resamplePcm16;

/// Native voice playback, with Chinese on lane 0 and English on lane 1.
class MixerSink implements SpeakerOutput, RoutedOutput {
  MixerSink({AudioStreamBackend? backend, this.gain = 1.5, bool? followDefault})
      : _given = backend,
        followDefault = followDefault ?? Platform.isWindows;

  final bool followDefault; // Track the default Windows playback device.
  AudioStreamBackend? _given;
  AudioStreamBackend get _backend => _given ??= LocalAudioStreamBindings.instance;
  final double gain;
  int _handle = -1;
  int _opened = 0;
  Timer? _replay;
  bool _wanted = false, _wasStopped = false;
  String _deviceId = '';
  EarSplit _split = EarSplit.zhLeft;
  bool _speakerMode = false;
  EarSplit get effectiveSplit => _speakerMode ? EarSplit.both : _split;
  static const _prerollMs = 240;
  final _newAudio = <Lang>{};
  final _released = <Lang>{};
  String? _defaultAtOpen;
  int _reroutes = 0, _routeRevision = 0;
  bool? _headset;
  Future<bool?> Function()? readExternalHeadset;
  @override
  void Function()? onOutputFallbackToSpeaker;
  bool? get externalHeadsetConnected => _headset;
  set externalHeadsetConnected(bool? has) {
    final before = _headset;
    _headset = has;
    _routeRevision++;
    if (_handle >= 0 && before != false && has == false) onOutputFallbackToSpeaker?.call();
  }
  static final _speakerCombo = RegExp(r'speakers?\s*/\s*headphones?|ηχεία\s*/\s*ακουστικά', caseSensitive: false);
  static final _headphones =
      RegExp(r'head|ear|bud|pod|bt|bluetooth|handset|ακουστικ|(?<!realtek\s)usb\s+audio', caseSensitive: false);
  @override
  int refusedPushes = 0;
  String? lastError;
  bool get isOpen {
    if (_handle < 0 || !_backend.isOutputHealthy(_handle)) return false;
    final count = _backend.outputRerouteCount(_handle);
    if (count > _reroutes) {
      _reroutes = count;
      if (followDefault) _defaultAtOpen = _defaultDevice?.id;
      unawaited(_checkRoute(_opened, ++_routeRevision));
    }
    return true;
  }

  Future<void> _checkRoute(int opened, int revision) async {
    final has = await readExternalHeadset?.call();
    if (_handle < 0 || opened != _opened || revision != _routeRevision) return;
    if (has != null) _headset = has;
    if (fellBackToSpeaker) onOutputFallbackToSpeaker?.call();
  }

  List<PlaybackDeviceInfo> devices() {
    try {
      return _backend.listPlaybackDevices();
    } catch (_) {
      return const [];
    }
  }

  bool open({String deviceId = '', EarSplit split = EarSplit.zhLeft}) {
    close();
    _wanted = true;
    _wasStopped = false;
    _deviceId = deviceId;
    _split = split;
    refusedPushes = 0;
    return reopen();
  }

  @override
  bool reopen() {
    _shut();
    _opened++;
    _reroutes = 0;
    try {
      _handle = _backend.openOutput(
        deviceId: _deviceId.isEmpty ? null : _deviceId,
        sampleRate: voiceSampleRate,
        bufferMs: 8000,
        prerollMs: _prerollMs,
        stereoMode: effectiveSplit.nativeMode,
      );
      const gone = 'The output device chosen in Settings is not connected: connect it, or choose System default there.';
      lastError = _handle >= 0 ? null : _handle == -8 ? gone : 'The audio output could not be opened (code $_handle).';
    } catch (e) {
      _handle = -1;
      lastError = 'The audio output is not available: $e';
    }
    _defaultAtOpen = followDefault ? _defaultDevice?.id : null;
    return _handle >= 0;
  }

  void setSplit(EarSplit split) {
    _split = split;
    if (_handle >= 0) _backend.setStereoMode(_handle, effectiveSplit.nativeMode);
  }

  @override
  void setSpeakerMode(bool enabled) {
    if (_speakerMode == enabled) return;
    _speakerMode = enabled;
    if (enabled) _newAudio.addAll(Lang.values);
    if (_handle >= 0) _backend.setStereoMode(_handle, effectiveSplit.nativeMode);
  }

  void close() {
    _wanted = false;
    _shut();
  }
  void _shut() {
    _newAudio.clear();
    _released.clear();
    _replay?.cancel();
    _replay = null;
    final old = _handle;
    _handle = -1;
    if (old >= 0) _backend.closeOutput(old);
  }

  PlaybackDeviceInfo? get _defaultDevice => devices().where((d) => d.isDefault).firstOrNull;
  @override
  bool get fellBackToSpeaker {
    final device = _deviceId.isEmpty ? _defaultDevice : null;
    if (device?.isHeadset case final headset?) return !headset;
    if (_headset case final hasHeadset?) return !hasHeadset;
    if (_deviceId.isNotEmpty) return false;
    final name = device?.name;
    return name == null ? _wasStopped || _reroutes > 0 : _speakerCombo.hasMatch(name) || !_headphones.hasMatch(name);
  }
  @override
  int get output => !_wanted ? -1 : (isOpen ? _opened : 0);
  @override
  String? get fault {
    if (!_wanted) return null;
    if (_handle < 0) return 'closed';
    _wasStopped = !isOpen;
    if (_wasStopped) return 'stopped';
    final now = followDefault && _deviceId.isEmpty ? _defaultDevice?.id : null;
    return now != null && _defaultAtOpen != null && now != _defaultAtOpen ? 'moved' : null;
  }

  int _lane(Lang lane) => lane == Lang.zh ? 0 : 1;
  @override
  bool push(Lang lane, Uint8List pcm16) {
    if (_handle < 0 || pcm16.length < 2 || _backend.pushLane(_handle, _lane(lane), toFloat(pcm16, gain)) != 0) {
      refusedPushes++;
      return false;
    }
    if (_speakerMode) _newAudio.add(lane);
    return true;
  }

  @override
  void endSentence(Lang lane) {
    if (_handle < 0) return;
    _backend.endTurn(_handle, _lane(lane));
    if (_speakerMode) _released.add(lane); // endTurn releases even a short pre-roll
  }

  @override
  int queuedMs(Lang lane) => _handle < 0 ? 0 : _backend.laneStats(_handle, _lane(lane)).queuedMs;
  @override
  int soundingMs(Lang lane) {
    if (!isOpen) return 0;
    final stats = _backend.laneStats(_handle, _lane(lane));
    // Consume both signals on this read so a stalled queue cannot extend the mic pause.
    final prerollReady = _newAudio.remove(lane) && stats.queuedMs >= _prerollMs;
    final released = _released.remove(lane) && stats.queuedMs > 0;
    return stats.isPlaying || prerollReady || released ? stats.queuedMs : 0;
  }

  @override
  void clear(Lang lane) {
    _newAudio.remove(lane);
    _released.remove(lane);
    if (_handle >= 0) _backend.clearLane(_handle, _lane(lane), fadeMs: 15);
  }

  /// Plays a saved WAV (History replay) on the ear of [lane], replacing a replay in progress.
  bool playWav(Uint8List wav, Lang lane) =>
      switch (readWav(wav)) { final w? => playPcm(w.pcm16, w.sampleRate, lane), null => false };
  bool playPcm(Uint8List pcm16, int rate, Lang lane) {
    if (!isOpen && !(_wanted ? reopen() : open(deviceId: _deviceId, split: _split))) return false; // its own device
    final pcm = rate == voiceSampleRate ? pcm16 : resamplePcm16(pcm16, rate, voiceSampleRate);
    _replay?.cancel();
    Lang.values.forEach(clear); // a replay in progress ends, on either ear
    const piece = voiceSampleRate * 2 ~/ 2; // 0.5 s
    var at = 0;
    void finish() { _replay?.cancel(); _replay = null; }
    void feed() {
      if (!isOpen) return finish();
      while (at < pcm.length && queuedMs(lane) < 2000) {
        final end = at + piece < pcm.length ? at + piece : pcm.length;
        if (!push(lane, Uint8List.sublistView(pcm, at, end))) {
          if (queuedMs(lane) > 0) break;
          return finish();
        }
        at = end;
      }
      if (at >= pcm.length) { endSentence(lane); finish(); }
    }
    _replay = Timer.periodic(const Duration(milliseconds: 200), (_) => feed());
    feed();
    return true;
  }
}
