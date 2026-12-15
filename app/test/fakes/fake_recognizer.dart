import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:live_translator_2/pipeline/clock.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/stages.dart';

import 'fake_audio.dart';

/// One scripted sentence, placed on the microphone's sample clock.
class Utterance {
  Utterance(this.text, {required double at, required double seconds, String? label})
      : start = (at * micSampleRate).round(),
        end = ((at + seconds) * micSampleRate).round(),
        label = label ?? (RegExp(r'[一-鿿]').hasMatch(text) ? 'zh' : 'en');

  final String text;
  final String label;
  final int start;
  final int end;
}

/// A streaming recognizer for both languages that "hears" the script from the audio it is sent:
/// partials while an utterance's audio arrives, its final once [eosMs] of audio after its end
/// has arrived. Each connection checks that the audio it gets is continuous and matches what
/// the microphone captured.
class FakeRecognizer implements Recognizer {
  FakeRecognizer(this.script, {this.eosMs = 500, this.partialEveryMs = 300, this.checkAudio = false});

  final List<Utterance> script;
  final int eosMs;
  final int partialEveryMs;

  /// Compare every received sample with the microphone pattern (slower).
  final bool checkAudio;
  final List<FakeConnection> connections = [];
  int connectCalls = 0;

  /// The next n connects fail, with [connectError].
  int failConnects = 0;
  Object connectError = const SocketException('connection refused (fake)');

  /// The next n connections open and then close at once, as a server that accepts and errs (with [closeRefusal]).
  int closeAtOnce = 0;
  Refusal? closeRefusal;
  Duration connectDelay = Duration.zero;

  /// Re-send the final of the last utterance before a new connection's first sample, as a
  /// provider might after a reconnect.
  bool repeatLastFinal = false;

  /// A final whose text differs from the live text it grew from (utterance text -> final text).
  final Map<String, String> finalText = {};

  /// Utterances the recognizer fails on: their final has no text and says why.
  final Set<String> failing = {};

  final List<({Uint8List pcm, Lang pinned})> rehears = [];
  String rehearAnswer = '';
  Duration rehearDelay = const Duration(milliseconds: 300);

  FakeConnection get current => connections.last;

  @override
  Future<RecognizerConnection> connect({required int firstSample}) async {
    connectCalls++;
    if (connectDelay > Duration.zero) await Future<void>.delayed(connectDelay);
    if (failConnects > 0) {
      failConnects--;
      throw connectError;
    }
    final c = FakeConnection(this, firstSample);
    connections.add(c);
    if (closeAtOnce > 0) {
      closeAtOnce--;
      c._emit(ConnectionClosed('error right after opening (fake)', refusal: closeRefusal));
    }
    return c;
  }

  @override
  Future<String> rehear(Uint8List pcm16, {required Lang pinned}) async {
    rehears.add((pcm: pcm16, pinned: pinned));
    await Future<void>.delayed(rehearDelay);
    return rehearAnswer;
  }
}

class FakeConnection implements RecognizerConnection {
  FakeConnection(this.owner, this.firstSample) {
    while (_next < owner.script.length && owner.script[_next].end <= firstSample) {
      _next++;
    }
    if (owner.repeatLastFinal && _next > 0) {
      final u = owner.script[_next - 1];
      _emit(FinalSentence(u.text, startSample: u.start, endSample: u.end, label: u.label));
    }
  }

  final FakeRecognizer owner;
  final int firstSample;
  final StreamController<RecognizerEvent> _events = StreamController<RecognizerEvent>();
  final List<RecognizerEvent> emitted = [];
  int _next = 0;
  int _lastPartial = 0;
  int? heardFrom;
  int heardTo = 0;
  int frames = 0;
  int gaps = 0;
  int overlaps = 0;
  int wrongSamples = 0;
  int commits = 0;
  bool closed = false;

  @override
  Stream<RecognizerEvent> get events => _events.stream;

  void _emit(RecognizerEvent e) {
    if (closed) return;
    emitted.add(e);
    _events.add(e);
  }

  @override
  void send(MicFrame frame) {
    if (closed) return;
    frames++;
    if (heardFrom == null) {
      heardFrom = frame.firstSample;
      if (frame.firstSample != firstSample) gaps++;
    } else if (frame.firstSample > heardTo) {
      gaps++;
    } else if (frame.firstSample < heardTo) {
      overlaps++;
    }
    if (owner.checkAudio) wrongSamples += badSamples(frame);
    heardTo = math.max(heardTo, frame.endSample);
    _hear();
  }

  void _hear() {
    final eos = owner.eosMs * micSampleRate ~/ 1000;
    while (_next < owner.script.length) {
      final u = owner.script[_next];
      if (heardTo >= u.end + eos) {
        final failed = owner.failing.contains(u.text);
        _emit(FinalSentence(failed ? '' : owner.finalText[u.text] ?? u.text,
            startSample: u.start, endSample: u.end, label: u.label, failure: failed ? 'failed (fake)' : null));
        _next++;
        continue;
      }
      final every = owner.partialEveryMs * micSampleRate ~/ 1000;
      if (heardTo > u.start && heardTo - _lastPartial >= every) {
        _lastPartial = heardTo;
        final chars = u.text.runes.toList();
        final heard = math.min(heardTo, u.end) - u.start;
        final n = (chars.length * heard / (u.end - u.start)).ceil().clamp(1, chars.length);
        _emit(PartialText(String.fromCharCodes(chars.take(n)), startSample: u.start, label: u.label));
      }
      return;
    }
  }

  @override
  void commit() {
    commits++;
    if (_next >= owner.script.length) return;
    final u = owner.script[_next];
    if (heardTo <= u.start) return;
    _emit(FinalSentence(u.text, startSample: u.start, endSample: math.min(u.end, heardTo), label: u.label));
    _next++;
  }

  /// The server refuses the account or its key on this open connection: it closes with [refusal].
  void refuse(Refusal refusal) => _emit(ConnectionClosed('$refusal', refusal: refusal));

  /// The server drops the connection (the stream ends).
  void drop() {
    if (closed) return;
    closed = true;
    unawaited(_events.close());
  }

  @override
  Future<void> close() async {
    if (closed) return;
    closed = true;
    unawaited(_events.close()); // not awaited: see FakeMic.stop
  }
}
