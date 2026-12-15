/// The engine of `tool/replay.dart`: a saved 16 kHz recording goes through a session at real speed
/// and in silence, with stand-ins for whichever stages are not real. The tool runs it from the
/// command line; the tests run it on the fake clock. It is not part of the app.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:live_translator_2/demo/demo.dart';
import 'package:live_translator_2/pipeline/clock.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/session.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/pipeline/translation.dart';
import 'package:live_translator_2/pipeline/usage.dart';
import 'package:live_translator_2/store/files.dart';

/// One sentence of the recording, for the stand-ins: its words, language and translation, and
/// the sample where its speech ends, if known.
class ScriptLine {
  const ScriptLine(this.text, this.lang, this.translation, {this.speechEnd});

  final String text;
  final Lang lang;
  final String translation;
  final int? speechEnd;
}

/// The samples of a 16 kHz PCM16 WAV.
Uint8List readRecording(File file) {
  final wav = readWav(file.readAsBytesSync());
  if (wav == null || wav.sampleRate != micSampleRate) throw FormatException('${file.path}: not a 16 kHz PCM16 WAV');
  return Uint8List.fromList(wav.pcm16);
}

/// What a sentence without the measured value counts as: over any limit.
const int overLimit = 1 << 52;

/// What one sentence counts in a latency, the one rule of `tool/replay.dart` and `tool/compare.dart` (README
/// section 6): its value of [field]; without one, over the limit ([overLimit]), whether it ended or a crash cut the
/// journal; null (left out) only when Stop cut it (`reason: stopped`).
int? latencyOf(Map<String, Object?> s, String field) => switch (s[field]) {
      final num ms => ms.round(),
      _ => s['reason'] == 'stopped' ? null : overLimit,
    };

/// The median and 95th percentile of [values] by nearest rank (the value of rank ceil(q n)), or null without any.
({int median, int p95})? rankSpread(List<int> values) {
  final v = [...values]..sort();
  int at(double q) => v[((q * v.length).ceil() - 1).clamp(0, v.length - 1)];
  return v.isEmpty ? null : (median: at(0.5), p95: at(0.95));
}

/// The longest pause between two clips: two minutes.
const int maxPauseMs = 120000;

/// The clips of a benchmark manifest as one recording: [leadMs] of silence, then each clip and
/// the pause after it. [pausesMs] is one pause or a pattern taken in turn, each [maxPauseMs] at
/// most. Without [lengthMs] the clips play once; with it they repeat from the first while a whole
/// clip still fits, and the recording is exactly that long (the last pause is cut or filled with
/// silence). The manifest gives each clip's words, translation and end of speech; a repeated clip
/// has its own line of the script.
({Uint8List pcm, List<ScriptLine> script}) readManifest(File manifest,
    {int leadMs = 1000, List<int> pausesMs = const [1500], int? lengthMs}) {
  if (pausesMs.isEmpty || pausesMs.any((p) => p < 0 || p > maxPauseMs)) {
    throw FormatException('a pause is 0 to $maxPauseMs ms: $pausesMs');
  }
  if (lengthMs != null && lengthMs <= 0) throw FormatException('the length is over 0 ms: $lengthMs');
  final turns = ((jsonDecode(manifest.readAsStringSync()) as Map<String, Object?>)['turns'] as List<Object?>)
      .cast<Map<String, Object?>>();
  final clips = [for (final t in turns) readRecording(clipFile(manifest, t['file'] as String))];
  final full = lengthMs == null ? null : lengthMs * 32;
  final pcm = BytesBuilder(copy: false)..add(Uint8List(full == null ? leadMs * 32 : math.min(leadMs * 32, full)));
  final script = <ScriptLine>[];
  bool fits(int n) => full == null ? n < clips.length : pcm.length + clips[n % clips.length].length <= full;
  for (var n = 0; clips.isNotEmpty && fits(n); n++) {
    final (t, at) = (turns[n % clips.length], pcm.length ~/ 2);
    pcm.add(clips[n % clips.length]);
    script.add(ScriptLine(t['source'] as String, langFromCode(t['source_language'] as String?) ?? Lang.en,
        t['reference'] as String, speechEnd: at + (t['speech_end_frame'] as int)));
    final pause = pausesMs[n % pausesMs.length] * 32;
    pcm.add(Uint8List(full == null ? pause : math.min(pause, full - pcm.length)));
  }
  if (full != null && pcm.length < full) pcm.add(Uint8List(full - pcm.length));
  return (pcm: pcm.takeBytes(), script: script);
}

/// A clip of [manifest]: a file of the manifest's own folder, or an absolute path (P1b-4's manifest of 36 turns names
/// v1's six clips so).
File clipFile(File manifest, String file) =>
    File(file).isAbsolute ? File(file) : File(joinPath(manifest.parent.path, file));

/// The recording as a microphone: 100 ms frames at real speed, then silence until Stop.
class WavMic implements MicSource {
  WavMic(this.pcm);

  final Uint8List pcm;
  final Completer<void> _fed = Completer<void>();
  StreamController<Uint8List>? _out;
  Timer? _timer;
  int _at = 0;

  /// Completes once the whole recording has been delivered, or the session has stopped the microphone (a refusal).
  Future<void> get fed => _fed.future;

  @override
  Future<Stream<Uint8List>> start() async {
    final out = _out = StreamController<Uint8List>();
    _timer = Timer.periodic(const Duration(milliseconds: 100), (_) {
      final frame = Uint8List(3200);
      if (_at < pcm.length) frame.setRange(0, math.min(3200, pcm.length - _at), pcm, _at);
      _at += 3200;
      out.add(frame);
      if (_at >= pcm.length && !_fed.isCompleted) _fed.complete();
    });
    return out.stream;
  }

  @override
  Future<void> stop() async {
    _timer?.cancel();
    unawaited(_out?.close());
    if (!_fed.isCompleted) _fed.complete();
  }
}

/// A stand-in recognizer that listens to the recording itself: speech is any 10 ms whose mean
/// level is over [threshold], and a sentence ends after [eosMs] without speech; its final comes
/// [finalDelayMs] later, as a recognizer's final pass would. The words come from the script in
/// order ("Sentence n." past its end); the live text grows with the speech and is whole once the
/// speaker has stopped for 100 ms.
class ScriptedRecognizer implements Recognizer {
  ScriptedRecognizer(this.script, {this.eosMs = 400, this.threshold = 100, this.finalDelayMs = 50});

  final List<ScriptLine> script;
  final int eosMs;
  final int threshold;
  final int finalDelayMs;
  int _next = 0;

  ScriptLine get _line => _next < script.length ? script[_next] : ScriptLine('Sentence ${_next + 1}.', Lang.en, '');

  @override
  Future<RecognizerConnection> connect({required int firstSample}) async => _Listening(this);

  @override
  Future<String> rehear(Uint8List pcm16, {required Lang pinned}) async => '';
}

class _Listening implements RecognizerConnection {
  _Listening(this.owner);

  final ScriptedRecognizer owner;
  final StreamController<RecognizerEvent> _events = StreamController<RecognizerEvent>();
  int? _start;
  int _lastLoud = 0;
  String _shown = '';

  @override
  Stream<RecognizerEvent> get events => _events.stream;

  @override
  void send(MicFrame frame) {
    if (_events.isClosed) return;
    final d = ByteData.sublistView(frame.pcm16);
    for (var w = 0; w + 160 <= frame.sampleCount; w += 160) {
      var sum = 0;
      for (var i = w; i < w + 160; i++) {
        sum += d.getInt16(i * 2, Endian.little).abs();
      }
      if (sum ~/ 160 > owner.threshold) {
        _start ??= frame.firstSample + w;
        _lastLoud = frame.firstSample + w + 160;
      }
    }
    final start = _start;
    if (start == null) return;
    final quiet = frame.endSample - _lastLoud;
    if (quiet >= owner.eosMs * 16) return commit();
    final line = owner._line;
    final end = line.speechEnd;
    final share = quiet >= 1600 || end == null || end <= start ? 1.0 : (frame.endSample - start) / (end - start);
    final text = line.text.substring(0, (line.text.length * share).ceil().clamp(1, line.text.length));
    if (text == _shown) return;
    _shown = text;
    _events.add(PartialText(text, startSample: start, label: line.lang.code));
  }

  @override
  void commit() {
    final start = _start;
    if (start == null || _events.isClosed) return;
    final line = owner._line;
    final f = FinalSentence(line.text,
        startSample: start, endSample: math.max(start, _lastLoud), label: line.lang.code);
    owner._next++;
    _start = null;
    _shown = '';
    Timer(Duration(milliseconds: owner.finalDelayMs), () {
      if (!_events.isClosed) _events.add(f);
    });
  }

  @override
  Future<void> close() async => _events.close();
}

/// Plays [pcm] into a session at real speed, waits until its sentences have ended (at most
/// [settle] after the end-of-sentence wait), and stops it. The translator gets [glossary], as in a call.
/// [eosMs] is the recognizer's end-of-sentence wait: speech up to the end has that long to end, 6 s at most (the
/// recognizers' own cap). A refusal that ends the call ends the replay: it returns once that Stop has finished.
Future<Session> replay(
  Uint8List pcm, {
  required Clock clock,
  required Journal journal,
  required Recognizer recognizer,
  required Translator translator,
  required Voice voice,
  StagePrices prices = const StagePrices(),
  Map<String, Object?> setup = const {},
  Map<String, String> glossary = const {},
  Speedups speedups = const Speedups(),
  int eosMs = 400,
  Duration settle = const Duration(seconds: 15),
}) async {
  final mic = WavMic(pcm);
  Future<void>? refused; // the Stop a refusal started (a second stop() would return before it has finished)
  final ended = Completer<void>(); // that Stop has finished: the wait for the last sentence ends with it
  late final Session session;
  session = Session(
      clock: clock,
      mic: mic,
      recognizer: recognizer,
      translator: translator,
      voice: voice,
      sink: SilentSink(clock),
      journal: journal,
      glossary: glossary,
      prices: prices,
      setup: setup,
      speedups: speedups,
      mode: 'replay',
      build: 'replay',
      onRefused: () => refused = session.stop().whenComplete(ended.complete));
  await session.start();
  await mic.fed;
  if (session.running) {
    // The last sentence's end of sentence: 2 s, or the recognizer's wait (6 s at most) and the 1.6 s that 2 s leaves
    // after 400 ms. The settle time counts from after it.
    final eos = Completer<void>();
    final timer = Timer(Duration(milliseconds: math.max(2000, math.min(eosMs, 6000) + 1600)), eos.complete);
    await Future.any([eos.future, ended.future]);
    timer.cancel();
    final until = clock.nowMs + settle.inMilliseconds;
    while (session.running && session.inFlight > 0 && clock.nowMs < until) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }
  await (refused ?? session.stop());
  return session;
}
