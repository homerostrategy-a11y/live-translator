import 'dart:math' as math;
import 'dart:typed_data';

import 'clock.dart';
import 'language.dart';

const _auxOrStarter = {
  'am', 'is', 'are', 'was', 'were', 'can', 'could', 'will', 'would', 'should', 'may', 'do', 'does', 'did',
  'have', 'has', 'had', 'what', 'where', 'when', 'why', 'how', 'who', 'please', 'let',
};
const _subjectOrPrompt = {
  'i', 'you', 'he', 'she', 'we', 'they', 'it', 'what', 'where', 'when', 'why', 'how', 'who', 'please', 'let',
};
const _contractions = {
  "i'm", "you're", "we're", "they're", "he's", "she's", "it's", "don't", "doesn't", "didn't", "can't", "won't",
  "wouldn't", "couldn't", "shouldn't", "let's", "i'll", "we'll", "you'll", "i've", "we've", "you've",
};
final _word = RegExp(r"[A-Za-z]+(?:['’][A-Za-z]+)*");
final _digits = RegExp(r'[0-9０-９]+');
final _token = RegExp("${_word.pattern}|.", unicode: true);
final _end = RegExp(r'(?:\.(?!\d)|[?!。？！;；])+[”’」）》"]*');

bool _englishClause(String text, Map<String, String> glossary, {required bool punctuated, required int minWords}) {
  // Exclude actual glossary phrases, without excluding their individual words in unrelated sentences.
  for (final term in glossary.keys) {
    if (term.trim().isEmpty || !text.toLowerCase().contains(term.trim().toLowerCase())) continue;
    final exact = RegExp('(?<![a-z])${RegExp.escape(term.trim())}(?![a-z])', caseSensitive: false);
    text = text.replaceAll(exact, ' ');
  }
  final distinct = <String>{};
  var hasAuxOrStarter = false, hasSubjectOrPrompt = false;
  for (final match in _word.allMatches(text)) {
    final raw = match[0]!, word = raw.toLowerCase().replaceAll('’', "'");
    if (raw.length == 1 ? word != 'i' : raw == raw.toUpperCase()) continue;
    if (isCountWord(word) || !distinct.add(word)) continue;
    final stem = word.split("'").first;
    if (_auxOrStarter.contains(stem) || _contractions.contains(word)) hasAuxOrStarter = true;
    if (_subjectOrPrompt.contains(stem)) hasSubjectOrPrompt = true;
  }
  return distinct.length >= minWords && hasAuxOrStarter && (punctuated || hasSubjectOrPrompt);
}

typedef BilingualPart = ({String text, Lang lang});

/// Split only complete changes of speaker language. Any ambiguous insertion keeps the original hearing intact.
List<BilingualPart> splitBilingualTurn(String text, {Map<String, String> glossary = const {}}) {
  final decision = decideLanguage(text);
  if (decision.lang == null) return [];
  final single = [(text: text, lang: decision.lang!)];
  if (!text.runes.any(isHan) || !_word.hasMatch(text) || stripNonSpeech(text) != text.trim()) return single;

  final parts = <BilingualPart>[];
  final stops = <int>{}; // Indices of parts ending at a punctuated change of script.
  Lang? lang;
  var start = 0, last = 0;
  for (final token in _token.allMatches(text)) {
    final r = token[0]!.runes.first;
    final next = isHan(r) ? Lang.zh : (r >= 65 && r <= 90 || r >= 97 && r <= 122) ? Lang.en : null;
    if (next == null) continue;
    if (lang != null && lang != next) {
      // Keep sentence punctuation with its speaker and a following number with the next clause.
      final boundary = _end.firstMatch(text.substring(last, token.start));
      if (boundary != null) stops.add(parts.length);
      final cut = boundary == null ? token.start : last + boundary.end;
      parts.add((text: text.substring(start, cut).trim(), lang: lang));
      start = cut;
    }
    lang = next;
    last = token.end;
  }
  if (parts.isEmpty || lang == null) return single;
  parts.add((text: text.substring(start).trim(), lang: lang));
  for (final (i, part) in parts.indexed) {
    final before = stops.contains(i - 1), after = stops.contains(i);
    if (part.lang == Lang.zh) {
      final punctuated = (i == 0 || before) && (i == parts.length - 1 || after);
      if (part.text.runes.where(isHan).length < (punctuated ? 3 : 5)) return single;
    } else {
      // A framing verb usually owns its complement. A comma needs stronger evidence of a new reply.
      final lead = i == 0 || before ? '' : parts[i - 1].text;
      final opener = mandarinOpener.hasMatch(lead);
      if (opener) {
        if (!lead.endsWith('，') && !lead.endsWith(',')) return single;
        if (!RegExp(r'^[A-Z]').hasMatch(part.text)) return single;
      }
      if (!_englishClause(part.text, glossary, punctuated: before || after, minWords: opener ? 4 : 3)) return single;
    }
    if (i > 0 && i < parts.length - 1 && !after) return single;
  }
  return parts;
}

double _spokenUnits(String text) {
  final units = text.runes.where(isHan).length + _digits.allMatches(text).length;
  return math.max(1.0, 1.35 * _word.allMatches(text).length + units);
}

/// Absolute sample boundaries, including both ends. Adjacent clauses share a single boundary.
/// An impossibly short hearing stays on one card.
List<int> splitBilingualCuts(List<BilingualPart> parts, int startSample, int endSample, Uint8List pcm16k) =>
    splitBilingualAudio(parts, startSample, endSample, pcm16k).cuts;

/// Voice identification needs a real pause at every boundary. Text estimates still suffice for separate cards.
({List<int> cuts, bool acoustic}) splitBilingualAudio(List<BilingualPart> parts, int startSample, int endSample,
    Uint8List pcm16k) {
  final span = endSample - startSample;
  if (parts.length < 2 || span < parts.length) return (cuts: [startSample, endSample], acoustic: false);
  final speech = _speechWindow(pcm16k, span);
  final activeSpan = speech.end - speech.start;
  final weights = [for (final part in parts) _spokenUnits(part.text)];
  final total = weights.reduce((a, b) => a + b);
  final targets = <int>[];
  var used = 0.0;
  for (var i = 0; i < weights.length - 1; i++) {
    used += weights[i];
    targets.add(speech.start + (activeSpan * used / total).round());
  }

  final cuts = [startSample];
  var acoustic = true;
  final radius = math.min((activeSpan * .35).round(), _maxRadius);
  for (final (i, target) in targets.indexed) {
    final previous = cuts.last - startSample;
    final from = math.max(previous, speech.start) + _minClause;
    final to = speech.end - _minClause;
    final candidates = <_Pause>[];
    for (final pause in speech.pauses) {
      if (pause.start < from) continue;
      if (pause.end > to) break;
      // Keep the whole run inside the speech margins. Its midpoint belongs to just the nearer target.
      final center = (pause.start + pause.end) ~/ 2;
      if ((center - target).abs() > radius) continue;
      if (i > 0 && center <= (targets[i - 1] + target) ~/ 2) continue;
      if (i + 1 < targets.length && center > (target + targets[i + 1]) ~/ 2) break;
      candidates.add(pause);
    }
    final pause = _bestPause(candidates, target, speech.speechFloor);
    // Leave at least one sample for every remaining clause, even after rounding or a late pause.
    final cut = startSample + (pause ?? target);
    cuts.add(cut.clamp(cuts.last + 1, endSample - (targets.length - i)).toInt());
    if (pause == null || cuts.last != cut) acoustic = false;
  }
  cuts.add(endSample);
  return (cuts: cuts, acoustic: acoustic);
}

const _frame = micSampleRate * 40 ~/ 1000;
const _minClause = micSampleRate * 120 ~/ 1000;
const _maxRadius = micSampleRate * 900 ~/ 1000;
const _contextFrames = 6; // 240 ms on each side of a pause.
const _minVoice = .005;

typedef _Pause = ({int start, int end, double rms}); // Samples relative to the clip, end exclusive.

({int start, int end, double speechFloor, List<_Pause> pauses}) _speechWindow(Uint8List pcm16k, int span) {
  final fallback = (start: 0, end: span, speechFloor: _minVoice, pauses: const <_Pause>[]);
  // A clipped ring slice can be missing its beginning, so its frame positions are unreliable.
  if (pcm16k.length < span * 2) return fallback;
  final data = ByteData.sublistView(pcm16k);
  final levels = <double>[];
  for (var start = 0; start < span; start += _frame) {
    final end = math.min(start + _frame, span);
    var energy = 0;
    for (var i = start; i < end; i++) {
      final sample = data.getInt16(i * 2, Endian.little);
      energy += sample * sample;
    }
    levels.add(math.sqrt(energy / (end - start)) / 32768);
  }
  final sorted = levels.toList()..sort();
  final voiced = sorted.where((rms) => rms > _minVoice).toList();
  if (voiced.isEmpty) return fallback;
  // Follow the room noise even if the speaker nearest the microphone dominates the median.
  final noiseFloor = sorted[(sorted.length - 1) ~/ 30];
  final voicedMedian = (voiced[(voiced.length - 1) ~/ 2] + voiced[voiced.length ~/ 2]) / 2;
  final speechFloor = math.max(_minVoice, math.min(noiseFloor * 2.0, voicedMedian * .25));

  // Only a voiced frame can close a pause. This excludes both ends and single-frame stop closures.
  final pauses = <_Pause>[];
  final first = levels.indexWhere((rms) => rms > speechFloor);
  var last = first;
  for (var i = first + 1; i < levels.length; i++) {
    if (levels[i] <= speechFloor) continue;
    final start = last + 1;
    if (i - start >= 2) {
      final runRms = levels.getRange(start, i).reduce((a, b) => a + b) / (i - start);
      // Both windows include a voiced frame at the gap edge, so each maximum is voiced.
      final left = levels.getRange(math.max(0, start - _contextFrames), start).reduce(math.max);
      final right = levels.getRange(i, math.min(levels.length, i + _contextFrames)).reduce(math.max);
      if (runRms <= .35 * math.min(left, right)) {
        pauses.add((start: start * _frame, end: i * _frame, rms: runRms));
      }
    }
    last = i;
  }
  return (start: first * _frame, end: math.min(span, (last + 1) * _frame), speechFloor: speechFloor, pauses: pauses);
}

int? _bestPause(List<_Pause> pauses, int target, double speechFloor) {
  if (pauses.isEmpty) return null;
  // A run of exact zeros must not disqualify a nearby gap with a little background noise.
  final quietest = pauses.map((p) => p.rms).reduce(math.min);
  final floor = math.max(quietest, speechFloor * .5);
  var bestLength = 0;
  int? cut, bestDistance;
  for (final pause in pauses) {
    if (pause.rms > 2 * floor) continue;
    final length = pause.end - pause.start;
    // With measurable room noise, retain the depth check for brief, shallow consonant dips.
    if (quietest > 0 && length <= _minClause && pause.rms > math.max(floor, 2 * quietest)) continue;
    // Distance to the nearer edge is negative inside the pause.
    final distance = math.max(pause.start - target, target - pause.end);
    if (bestDistance == null || distance < bestDistance || (distance == bestDistance && length > bestLength)) {
      cut = (pause.start + pause.end) ~/ 2;
      bestDistance = distance;
      bestLength = length;
    }
  }
  return cut;
}
