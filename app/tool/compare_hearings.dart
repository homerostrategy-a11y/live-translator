/// Section 7's other hearings of a v2 call: its utterances, the silent replays through the other
/// live recognizers, the second hearing of single sentences (`tool/rehear.dart`) and the
/// cross-check. Lost places and the script are in `compare_lost.dart`. It is not part of the app.
library;

import 'dart:convert';
import 'dart:io';

import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/store/journal.dart';

typedef Row = Map<String, Object?>;

/// v1's end-of-turn wait: sentences of one side with a pause under it are one utterance.
const int joinSamples = 8800; // 0.55 s at 16 kHz

int startOf(Row s) => (s['start_sample'] as num?)?.toInt() ?? 0;
int endOf(Row s) => (s['end_sample'] as num?)?.toInt() ?? startOf(s);
bool overlap(int a0, int a1, int b0, int b1) => a0 < b1 && b0 < a1;

/// One utterance: sentences of one side joined while the pause between them is under 0.55 s.
class Utterance {
  Utterance(Row first) : side = '${first['lang']}', start = startOf(first), end = endOf(first) {
    sentences.add(first);
  }

  final String side;
  final List<Row> sentences = [];
  int start, end;
}

/// The saved utterances of a call, in the order they began. Sentences are joined per side: a sentence joins the last
/// utterance of its own side when the pause from that utterance's end is under 0.55 s, whatever the other side said
/// in between.
List<Utterance> utterancesOf(List<Row> sentences) {
  final ordered = [...sentences]..sort((a, b) => startOf(a).compareTo(startOf(b)));
  final out = <Utterance>[];
  final lastOf = <String, Utterance>{};
  for (final s in ordered) {
    final last = lastOf['${s['lang']}'];
    if (last != null && startOf(s) - last.end < joinSamples) {
      last.sentences.add(s);
      if (endOf(s) > last.end) last.end = endOf(s);
    } else {
      out.add(lastOf['${s['lang']}'] = Utterance(s));
    }
  }
  return out;
}

/// What one hearing says at one place: nothing, or speech (in a language, where it names one).
typedef Claim = ({bool speech, Lang? lang});
const Claim heardNothing = (speech: false, lang: null);

/// The sentence of [replay] that overlaps the samples from [start] to [end] most, or null.
Row? sentenceAt(CallRecord replay, int start, int end) {
  Row? best;
  var most = 0;
  for (final s in replay.sentences) {
    final shared = (endOf(s) < end ? endOf(s) : end) - (startOf(s) > start ? startOf(s) : start);
    if (shared > most) (best, most) = (s, shared);
  }
  return best;
}

/// Every sentence of [replay] that at least half lies inside the samples from [start] to [end], in the order they
/// began: a row that only touches them, as at a boundary placed a little earlier, is the hearing of another sentence.
List<Row> sentencesAt(CallRecord replay, int start, int end) => [
      for (final s in replay.sentences)
        if (overlap(start, end, startOf(s), endOf(s)) &&
            2 * ((endOf(s) < end ? endOf(s) : end) - (startOf(s) > start ? startOf(s) : start))
                >= endOf(s) - startOf(s))
          s,
    ]..sort((a, b) => startOf(a).compareTo(startOf(b)));

/// What [replay] heard at the samples from [start] to [end]: its sentence that overlaps them most.
Claim heardAt(CallRecord replay, int start, int end) {
  final best = sentenceAt(replay, start, end);
  return best == null ? heardNothing : (speech: true, lang: langFromCode('${best['lang']}'));
}

/// One place heard again by the non-realtime recognizer, with the Mandarin pin and the English pin.
class SecondHearing {
  SecondHearing(this.id, this.start, this.end, this.zh, this.en);

  final String id, zh, en;
  final int start, end;

  /// What one pin's text says: nothing, speech in a language, or speech that names none (digits only, or as many Han
  /// characters as Latin words: v2's rule then falls back, so the text itself names no language). A text outside the
  /// pair is null.
  static Claim? _pin(String text) {
    final d = decideLanguage(text);
    if (d.verdict == Verdict.empty) return heardNothing;
    if (d.verdict != Verdict.decided) return null;
    return (speech: true, lang: d.reason == 'fallback' ? null : d.lang);
  }

  /// What the two pinned hearings agree on; null when they split (one hears speech and the other none, or each
  /// places it in another language). Speech with no language is a claim of speech that names no language: it settles
  /// no question of direction. A text's language is v2's own rule (`decideLanguage`).
  Claim? get claim {
    final (a, b) = (_pin(zh), _pin(en));
    if (a == null || b == null || a.speech != b.speech) return null;
    if (!a.speech) return heardNothing;
    if (a.lang != null && b.lang != null && a.lang != b.lang) return null;
    return (speech: true, lang: a.lang == null || b.lang == null ? null : a.lang);
  }

  Map<String, Object?> toJson() => {'id': id, 'start_sample': start, 'end_sample': end, 'zh': zh, 'en': en};
}

/// `tool/rehear.dart`'s output file for the call of [journal], whose recording is named by [recording]: the second
/// hearings by id; one that failed (`error`) is none. A file that does not name this journal and this recording was
/// made from another call, and is refused. So is one made by the stand-in (`recognizer: fake`, `tool/rehear.dart`'s
/// default), or that names no recognizer: the stand-in hears nothing, and its empty answers are no evidence.
Map<String, SecondHearing> readSecondHearings(File file, {required File journal, required Object? recording}) {
  final heard = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
  final call = journal.uri.pathSegments.last;
  if (heard['call'] != call || recording == null || heard['recording'] != recording) {
    throw FormatException('--rehear ${file.path} was made from call ${heard['call']} and recording '
        '${heard['recording']}, not from $call and its recording ${recording ?? '(none)'}');
  }
  final recognizer = heard['recognizer'];
  if (recognizer is! String || recognizer.isEmpty || recognizer == 'fake') {
    final who = recognizer == 'fake' ? 'was made by the stand-in recognizer (fake)' : 'names no recognizer';
    throw FormatException('--rehear ${file.path} $who: the stand-in hears nothing, and its file cannot settle a count');
  }
  return {
    for (final s in (heard['sentences'] as List<Object?>).cast<Map<String, Object?>>())
      if (s['error'] == null)
        '${s['id']}': SecondHearing('${s['id']}', (s['start_sample'] as num).toInt(), (s['end_sample'] as num).toInt(),
            '${s['zh'] ?? ''}', '${s['en'] ?? ''}'),
  };
}

enum Outcome { agrees, wrong, split, unheard }

/// Section 7's cross-check of the call's own hearing: wrong where at least two others agree against it. With two or
/// more others it is confirmed when fewer than two of them differ from it in any way ([differs]: by default, being
/// [against] it), and settled by what two of them heard when they differ in the same way (two that hear the other
/// language say it was speech); where two differ, each in its own way (one hears the other language, one hears
/// nothing), it is not settled and goes to the second hearing as below. With fewer than two others, a disagreement
/// with the one other (or any place, with none) is settled by the second hearing: wrong where it sides with the
/// other ([against] it); split pins leave it unsettled; without one, or with one that cannot say ([against] gives
/// null), it is not settled ([Outcome.unheard]).
Outcome crossCheck(List<Claim> others, bool? Function(Claim) against, SecondHearing? second,
    {bool Function(Claim)? differs}) {
  if (others.length >= 2) {
    if (others.where((c) => against(c) == true).length >= 2) return Outcome.wrong;
    final differing = others.where(differs ?? (c) => against(c) == true).toList();
    if (differing.length < 2) return Outcome.agrees;
    final same = differing.where((c) => differing.where((d) => d == c).length >= 2).firstOrNull;
    if (same != null) return against(same) == true ? Outcome.wrong : Outcome.agrees;
  }
  if (others.length == 1 && against(others.single) != true) return Outcome.agrees;
  if (second == null) return Outcome.unheard;
  final c = second.claim;
  if (c == null) return Outcome.split;
  return switch (against(c)) { null => Outcome.unheard, true => Outcome.wrong, false => Outcome.agrees };
}
