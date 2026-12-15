import 'dart:async';
import 'dart:typed_data';

import '../pipeline/language.dart';
import '../pipeline/stages.dart';
import '../pipeline/translation.dart';

/// The session timing selected by a realtime recognizer that supplies its own translated voice.
abstract interface class SpeechToSpeechRecognizer implements TimedRecognizer {}

/// Each listener sees the saved prefix, subsequent events and the same terminal result, in order.
class _Replay<T> {
  final _prefix = <T>[];
  final _listeners = <MultiStreamController<T>>{};
  bool closed = false;
  Object? _error;

  Stream<T> get stream => Stream.multi((out) {
    for (final value in _prefix) { out.add(value); }
    if (closed) {
      if (_error case final error?) out.addError(error);
      unawaited(out.close());
    } else {
      _listeners.add(out);
      out.onCancel = () { _listeners.remove(out); };
    }
  });

  void add(T value) {
    if (closed) return;
    _prefix.add(value);
    for (final out in _listeners) { out.add(value); }
  }

  void close([Object? error]) {
    if (closed) return;
    closed = true;
    _error = error;
    for (final out in _listeners) {
      if (error != null) out.addError(error);
      unawaited(out.close());
    }
    _listeners.clear();
  }
}

class LiveTurnChannel implements BoundTurn {
  final _text = _Replay<TranslationUpdate>();
  final _audio = _Replay<Uint8List>();
  final _done = Completer<void>();

  @override
  Stream<TranslationUpdate> get text => _text.stream;
  @override
  Stream<Uint8List> get audio => _audio.stream;
  Future<void> get done => _done.future;
  bool get hasText => _text._prefix.isNotEmpty;
  void addText(String text, {Usage? usage, bool whole = false}) =>
      _text.add(TranslationUpdate(text, usage: usage, whole: whole));
  void addAudio(Uint8List pcm24k) => _audio.add(pcm24k);
  void completeText() { _text.close(); _checkDone(); }
  void completeAudio() { _audio.close(); _checkDone(); }
  void close() { completeText(); completeAudio(); }
  void fail(Object error) { _text.close(error); _audio.close(error); _checkDone(); }
  void _checkDone() {
    if (_text.closed && _audio.closed && !_done.isCompleted) _done.complete();
  }
}

/// The cascade signatures are also used by offline replay. Live replies always travel with their input final.
class SpeechToSpeechBridge implements Translator, BoundTurnVoice {
  final _open = <LiveTurnChannel>{};

  LiveTurnChannel open() {
    final turn = LiveTurnChannel();
    _open.add(turn);
    unawaited(turn.done.then((_) => _open.remove(turn)));
    return turn;
  }

  @override
  Stream<TranslationUpdate> translate(TranslationRequest request) => Stream.error(StateError('No bound live reply'));
  @override
  Stream<Uint8List> speakTurn(String heard, Lang sourceLang) => speak(heard, sourceLang);
  @override
  Stream<Uint8List> speak(String text, Lang lang) => Stream.error(StateError('No bound live voice'));

  void closeAll([Object? error]) {
    for (final turn in _open) { error == null ? turn.close() : turn.fail(error); }
    _open.clear();
  }
}
