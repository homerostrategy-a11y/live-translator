import 'dart:async';

import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/stages.dart';

/// A translator that answers after [delay] (or a per-text delay), can fail per text, and keeps
/// every request. Without a scripted answer it returns the text marked with its target language.
/// An answer in [pieces] streams: the first piece after the delay, the next ones [pieceGap]
/// apart, each update holding the text so far; it can break after some pieces.
class FakeTranslator implements Translator {
  FakeTranslator({this.delay = const Duration(milliseconds: 400), Map<String, String>? answers})
      : answers = answers ?? {};

  Duration delay;
  Duration pieceGap = const Duration(milliseconds: 150);
  final Map<String, String> answers;
  final Map<String, List<String>> pieces = {};
  final Map<String, int> breakAfterPieces = {};
  final Map<String, Duration> slow = {};
  final Set<String> failing = {};

  /// The next n requests fail, whatever their text. A failure throws [failure].
  int failNext = 0;
  Object failure = StateError('translator failed (fake)');

  /// The next n requests break after their first piece, whatever their text.
  int breakNext = 0;
  final List<TranslationRequest> requests = [];

  /// Reported with the last update of each answer.
  Usage? usage;

  int requestsFor(String text) => requests.where((r) => r.text == text).length;

  static String marked(String text, Lang to) => to == Lang.zh ? '【中】$text' : '[EN] $text';

  @override
  Stream<TranslationUpdate> translate(TranslationRequest request) async* {
    requests.add(request);
    await Future<void>.delayed(slow[request.text] ?? delay);
    if (failNext > 0) {
      failNext--;
      throw failure;
    }
    if (failing.contains(request.text)) throw failure;
    final breaks = breakNext > 0 ? 1 : breakAfterPieces[request.text];
    if (breakNext > 0) breakNext--;
    final parts = pieces[request.text] ?? [answers[request.text] ?? marked(request.text, request.to)];
    var text = '';
    for (var i = 0; i < parts.length; i++) {
      if (i > 0) await Future<void>.delayed(pieceGap);
      if (breaks == i) throw StateError('translator stream broke (fake)');
      text += parts[i];
      yield TranslationUpdate(text, usage: i == parts.length - 1 ? usage : null);
    }
  }
}
