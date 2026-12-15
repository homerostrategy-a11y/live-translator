part of 'local_audio_stream.dart';

/// One WASAPI take. Native open runs off the UI isolate; close detaches the handle immediately.
class NativeCaptureStream {
  NativeCaptureStream({CaptureStreamBackend? backend}) : _given = backend;
  final CaptureStreamBackend? _given;
  CaptureStreamBackend get _backend => _given ?? LocalAudioStreamBindings.instance;
  final _frames = MicFrames();
  final _reports = StreamController<String>.broadcast(sync: true);
  Stream<String> get reports => _reports.stream;
  int _dropped = 0;
  StreamController<Uint8List>? _out;
  Timer? _poll;
  int _generation = 0, _handle = -1;

  Future<Stream<Uint8List>> start() async {
    if (_out case final out?) _finish(out, flush: true);
    final generation = ++_generation;
    final backend = _backend;
    final open = backend.openCapture();
    final handle = await open.timeout(const Duration(seconds: 3), onTimeout: () {
      unawaited(open.then<void>((h) {
        if (h >= 0) backend.closeCapture(h);
      }, onError: (Object _) {}));
      throw TimeoutException('Opening the Windows microphone exceeded 3000 ms.');
    });
    if (handle < 0) throw StateError('The Windows microphone could not be opened.');
    if (_generation != generation) {
      backend.closeCapture(handle);
      throw StateError('The microphone open was cancelled.');
    }
    _handle = handle;
    _dropped = 0;
    _frames.reset();
    final out = _out = StreamController<Uint8List>();
    _poll = Timer.periodic(const Duration(milliseconds: 20), (_) {
      try {
        _read(out);
      } catch (error, stack) {
        for (final frame in _frames.flush()) { out.add(frame); }
        out.addError(error, stack);
        _finish(out, flush: false);
      }
    });
    return out.stream;
  }

  void _read(StreamController<Uint8List> out) {
    final backend = _backend, lost = !backend.isCaptureHealthy(_handle);
    final dropped = backend.captureDroppedFrames(_handle);
    if (dropped > _dropped) {
      _reports.add('capture_overflow:${dropped - _dropped}');
      _dropped = dropped;
    }
    // A stopped endpoint has a finite tail. Native reads signal loss only after that tail is exhausted.
    do {
      final pcm = backend.readCapture(_handle);
      if (pcm.isEmpty && lost) throw StateError('The Windows microphone stopped.');
      for (final frame in _frames.process(pcm)) { out.add(frame); }
    } while (lost);
  }

  void _finish(StreamController<Uint8List> out, {required bool flush}) {
    _poll?.cancel();
    _out = null;
    try {
      if (flush) {
        try {
          _read(out);
        } on StateError {
          // The endpoint disappeared between the last poll and Stop. Preserve the samples already buffered.
        }
        for (final frame in _frames.flush()) { out.add(frame); }
      }
    } finally {
      final handle = _handle;
      _handle = -1;
      try {
        _backend.closeCapture(handle);
      } finally {
        unawaited(out.close());
      }
    }
  }

  Future<void> stop() async {
    _generation++;
    final out = _out;
    if (out != null) _finish(out, flush: true);
  }

  Future<void> dispose() async {
    await stop();
    await _reports.close();
  }
}
