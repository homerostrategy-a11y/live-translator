import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import '../pipeline/clock.dart';
import '../pipeline/language.dart';
import '../pipeline/playback.dart';
import '../pipeline/stages.dart';

/// The offline demo: a scripted English/Mandarin conversation run through the real session with
/// stand-in providers. No network, no microphone and no sound: the voice is silence and the sink
/// only keeps time.
class DemoLine {
  const DemoLine(this.lang, this.text, this.translation, {this.pauseMs = 900});

  final Lang lang;
  final String text;
  final String translation;

  /// Silence before the next line.
  final int pauseMs;
}

const List<DemoLine> demoScript = [
  DemoLine(Lang.en, 'Hello, thank you for meeting me today.', '你好，谢谢你今天来见我。'),
  DemoLine(Lang.zh, '不客气，很高兴见到你。', 'You are welcome, nice to meet you.'),
  DemoLine(Lang.en, 'I would like to order 200 units.', '我想订购200件。', pauseMs: 300),
  DemoLine(Lang.zh, '好的。', 'OK.'),
  DemoLine(Lang.zh, '每件的价格是45元。', 'The price is 45 yuan per unit.', pauseMs: 1200),
  DemoLine(Lang.en, 'Can you deliver them by Friday?', '你们能在周五之前送到吗？', pauseMs: 600),
  DemoLine(Lang.en, 'We need them for a trade fair.', '我们展会需要用。'),
  DemoLine(Lang.zh, '可以，没问题。我们用WeChat联系吧。', 'Yes, no problem. Let us keep in touch on WeChat.', pauseMs: 300),
  DemoLine(Lang.en, 'OK.', '好的。'),
  DemoLine(Lang.en, 'Thank you, see you on Friday.', '谢谢，周五见。', pauseMs: 2000),
];

/// Silent microphone frames of 100 ms, in real time.
class DemoMic implements MicSource {
  StreamController<Uint8List>? _out;
  Timer? _timer;

  @override
  Future<Stream<Uint8List>> start() async {
    final out = _out = StreamController<Uint8List>();
    _timer = Timer.periodic(const Duration(milliseconds: 100), (_) => out.add(Uint8List(3200)));
    return out.stream;
  }

  @override
  Future<void> stop() async {
    _timer?.cancel();
    unawaited(_out?.close());
  }
}

class _Utterance {
  _Utterance(this.line, this.start, this.end);

  final DemoLine line;
  final int start;
  final int end;
}

/// Hears the script by sample position: partials while a line is "spoken", the final 0.5 s after
/// it ends (the recognizer's own end of sentence).
class DemoRecognizer implements Recognizer {
  DemoRecognizer(List<DemoLine> script, {int startMs = 1000}) {
    var at = startMs;
    for (final line in script) {
      final ms = math.max(600, line.text.runes.length * (line.lang == Lang.zh ? 230 : 70));
      _utterances.add(_Utterance(line, at * 16, (at + ms) * 16));
      at += ms + line.pauseMs;
    }
  }

  final List<_Utterance> _utterances = [];

  @override
  Future<RecognizerConnection> connect({required int firstSample}) async => _DemoConnection(
        _utterances.where((u) => u.end > firstSample).toList(),
      );

  @override
  Future<String> rehear(Uint8List pcm16, {required Lang pinned}) async => '';
}

class _DemoConnection implements RecognizerConnection {
  _DemoConnection(this._utterances);

  final List<_Utterance> _utterances;
  final StreamController<RecognizerEvent> _events = StreamController<RecognizerEvent>();
  int _next = 0;
  int _heard = 0;
  int _lastPartial = 0;

  @override
  Stream<RecognizerEvent> get events => _events.stream;

  @override
  void send(MicFrame frame) {
    _heard = frame.endSample;
    while (_next < _utterances.length && !_events.isClosed) {
      final u = _utterances[_next];
      if (_heard >= u.end + 8000) {
        _events.add(FinalSentence(u.line.text, startSample: u.start, endSample: u.end, label: u.line.lang.code));
        _next++;
        continue;
      }
      if (_heard > u.start && _heard - _lastPartial >= 4800) {
        final chars = u.line.text.runes.toList();
        final n = (chars.length * (_heard - u.start) / (u.end - u.start)).ceil().clamp(1, chars.length);
        _events.add(PartialText(String.fromCharCodes(chars.take(n)), startSample: u.start, label: u.line.lang.code));
        _lastPartial = _heard;
      }
      break;
    }
  }

  @override
  void commit() {
    if (_next >= _utterances.length || _events.isClosed) return;
    final u = _utterances[_next];
    if (_heard <= u.start) return;
    _events.add(FinalSentence(u.line.text, startSample: u.start, endSample: math.min(u.end, _heard),
        label: u.line.lang.code));
    _next++;
  }

  @override
  Future<void> close() async {
    unawaited(_events.close());
  }
}

/// The script's own translations: the first piece after 0.3 to 0.7 s, then six characters every
/// 60 ms, as a streaming translator gives them.
class DemoTranslator implements Translator {
  DemoTranslator(List<DemoLine> script) : _table = {for (final l in script) l.text: l.translation};

  final Map<String, String> _table;

  @override
  Stream<TranslationUpdate> translate(TranslationRequest request) async* {
    await Future<void>.delayed(Duration(milliseconds: 300 + request.text.length * 37 % 400));
    final answer = (_table[request.text] ?? (request.to == Lang.zh ? '（演示）' : '(demo)')).runes.toList();
    for (var n = 6; n < answer.length; n += 6) {
      yield TranslationUpdate(String.fromCharCodes(answer.take(n)));
      await Future<void>.delayed(const Duration(milliseconds: 60));
    }
    yield TranslationUpdate(String.fromCharCodes(answer));
  }
}

/// Silence as long as the sentence would take to say, streamed faster than real time.
class DemoVoice implements Voice {
  @override
  Stream<Uint8List> speak(String text, Lang lang) async* {
    await Future<void>.delayed(const Duration(milliseconds: 350));
    final totalMs = math.max(400, text.runes.length * (lang == Lang.zh ? 220 : 65));
    for (var ms = 0; ms < totalMs; ms += 200) {
      yield Uint8List(math.min(200, totalMs - ms) * voiceSampleRate * 2 ~/ 1000);
      await Future<void>.delayed(const Duration(milliseconds: 60));
    }
  }
}

/// Plays nothing; keeps the time each ear would take to play what it was given.
class SilentSink implements AudioSink {
  SilentSink(this._clock);

  final Clock _clock;
  final Map<Lang, int> _endsAt = {};

  @override
  bool push(Lang lane, Uint8List pcm16) {
    final now = _clock.nowMs;
    _endsAt[lane] = math.max(now, _endsAt[lane] ?? 0) + voiceMs(pcm16.length);
    return true;
  }

  @override
  void endSentence(Lang lane) {}

  @override
  int queuedMs(Lang lane) => math.max(0, (_endsAt[lane] ?? 0) - _clock.nowMs);

  @override
  void clear(Lang lane) => _endsAt[lane] = _clock.nowMs;

  @override
  int get output => 1;
}
