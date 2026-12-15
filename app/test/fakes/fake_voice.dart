import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/stages.dart';

/// Voice audio of [ms] milliseconds (silence; nothing is ever played).
Uint8List voicePcm(int ms) => Uint8List(ms * voiceSampleRate ~/ 1000 * 2);

/// A streamed voice: after [firstChunk], [msPerChar] of audio per character (at least
/// [minMs]) in [chunkMs] pieces, [chunkGap] apart. Per text it can fail before any audio, stay
/// silent past every deadline, break after its first chunk, or keep its stream open for a while
/// after its last audio.
class FakeVoice implements Voice {
  FakeVoice({
    this.firstChunk = const Duration(milliseconds: 300),
    this.msPerChar = 60,
    this.minMs = 600,
    this.chunkMs = 200,
    this.chunkGap = const Duration(milliseconds: 40),
  });

  Duration firstChunk;
  int msPerChar;
  int minMs;
  final int chunkMs;
  final Duration chunkGap;
  final Set<String> failing = {};

  /// What a clause in [failing] throws.
  Object failure = StateError('voice failed (fake)');
  final Set<String> silent = {};
  final Set<String> breakAfterFirst = {};
  final Map<String, Duration> openAfter = {};
  final Map<String, int> fixedMs = {};
  final List<({String text, Lang lang})> requests = [];

  int requestsFor(String text) => requests.where((r) => r.text == text).length;

  int lengthMs(String text) => fixedMs[text] ?? math.max(minMs, text.runes.length * msPerChar);

  @override
  Stream<Uint8List> speak(String text, Lang lang) async* {
    requests.add((text: text, lang: lang));
    if (silent.contains(text)) {
      await Future<void>.delayed(const Duration(seconds: 10)); // past both first-audio deadlines
      return;
    }
    await Future<void>.delayed(firstChunk);
    if (failing.contains(text)) throw failure;
    final total = lengthMs(text);
    for (var at = 0; at < total; at += chunkMs) {
      yield voicePcm(math.min(chunkMs, total - at));
      if (breakAfterFirst.contains(text)) throw StateError('voice stream broke (fake)');
      await Future<void>.delayed(chunkGap);
    }
    final open = openAfter[text];
    if (open != null) await Future<void>.delayed(open);
  }
}
