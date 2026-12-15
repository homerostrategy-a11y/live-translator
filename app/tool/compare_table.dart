/// Section 7's table: one call or one app's calls together, and the chance test between the apps.
/// What `tool/compare.dart` prints. It is not part of the app.
library;

import 'compare_stats.dart';

/// The six counts of section 7, in their order.
enum Fault {
  duplicate('Duplicate cards'),
  lost('Lost speech'),
  wrongDirection('Wrong direction'),
  notSpeech('Cards for a sound that was not speech'),
  restart('Restarts without a network drop'),
  noVoice('Utterances without voice');

  const Fault(this.title);
  final String title;
}

/// The five counts whose unit is the utterance (the chance test's).
const List<Fault> perUtterance = [Fault.duplicate, Fault.lost, Fault.wrongDirection, Fault.notSpeech, Fault.noVoice];

/// One call, or an app's calls taken together, as section 7 counts it.
class CallTable {
  CallTable(this.app, this.name);

  final String app, name;
  int durationMs = 0;

  /// Saved utterances, and the lost ones added to the total (null: not available).
  int saved = 0;
  int? lost = 0;

  /// Utterances with each fault (restarts: restarts); null where the count is not available.
  final Map<Fault, int?> events = {for (final f in Fault.values) f: 0};

  /// Each latency on the common zero, per sentence counted (`latencyOf` of `replay_engine.dart`; `overLimit`: over).
  final List<int> text = [], voice = [];

  /// Sentences a microphone gap held up, counted apart (null: the journal cannot say).
  List<String>? heldByGap = [];

  /// The flagged items and the notes under the table, the green sentences and the lines "also shown".
  final List<String> items = [], notes = [], greens = [], also = [];

  /// Utterances [fault] is divided by: the lost ones are added for lost speech only.
  int? outOf(Fault fault) => fault == Fault.lost ? (lost == null ? null : saved + lost!) : saved;

  /// The calls of one app together: the sums, and "not available" where any call has it so.
  factory CallTable.sum(String app, List<CallTable> calls) {
    final t = CallTable(app, '${calls.length} call${calls.length == 1 ? '' : 's'}');
    int? add(int? a, int? b) => a == null || b == null ? null : a + b;
    for (final c in calls) {
      t
        ..durationMs += c.durationMs
        ..saved += c.saved
        ..lost = add(t.lost, c.lost)
        ..text.addAll(c.text)
        ..voice.addAll(c.voice)
        ..heldByGap = t.heldByGap == null || c.heldByGap == null ? null : [...t.heldByGap!, ...c.heldByGap!];
      for (final f in Fault.values) {
        t.events[f] = add(t.events[f], c.events[f]);
      }
    }
    return t;
  }

  String countLine(Fault f) {
    final n = events[f], out = outOf(f);
    if (f == Fault.restart) {
      return '${f.title} | $n | ${minutes(durationMs)} call minutes | ${perMinute(n!, durationMs)}';
    }
    final outText =
        out == null ? 'not available' : (f == Fault.lost ? '$saved saved + $lost lost = $out' : '$out saved');
    if (n == null) return '${f.title} | not available | $outText | not available';
    return '${f.title} | $n | $outText | ${per100(n, out!)}';
  }

  String _latency(String title, List<int> values) {
    final s = latencySpread(values);
    if (s == null) return '$title: no sentence to count';
    return '$title: median ${showMs(s.median)}, p95 ${showMs(s.p95)} (${values.length} counted)';
  }

  /// The table as the tool prints it; [full] adds the items, the green sentences and the lines also shown.
  String render({bool full = true}) {
    final b = StringBuffer()
      ..writeln(full ? '== $app call $name ==' : '== $app, $name ==')
      ..writeln('Length: ${minutes(durationMs)} call minutes. Utterances: $saved saved, '
          '${lost == null ? 'lost not available' : '$lost lost'}.')
      ..writeln('Count | Events | Out of | Rate');
    for (final f in Fault.values) {
      b.writeln(countLine(f));
    }
    if (full) items.forEach(b.writeln);
    if (full) notes.forEach(b.writeln);
    b
      ..writeln(_latency('Translated text appears', text))
      ..writeln(_latency('Voice starts', voice))
      ..writeln('Speed gate: text median ${textGate.median} ms, p95 ${textGate.p95} ms; '
          'voice median ${voiceGate.median} ms, p95 ${voiceGate.p95} ms');
    final gap = heldByGap;
    b.writeln(gap == null
        ? "Held up by a microphone gap: not in v1's journal"
        : 'Held up by a microphone gap, counted apart: ${gap.length}${gap.isEmpty ? '' : ' (${gap.join(', ')})'}');
    if (!full) return b.toString();
    b.writeln('Green marks: ${greens.length}');
    for (final g in greens) {
      b.writeln('Green mark: $g');
    }
    also.forEach(b.writeln);
    return b.toString();
  }
}

/// The chance test between the two apps' calls taken together (section 7, "Chance").
String chanceTable(CallTable v1, CallTable v2) {
  final b = StringBuffer()
    ..writeln("== Chance test: Fisher's exact test, one-sided ==")
    ..writeln('One-sided because section 7 calls a count worse only when v2 has the higher rate and a difference that '
        'large would come by chance less than once in twenty: p is the chance that v2 holds as many of the faulty '
        'utterances or more, the table\'s margins fixed. Worse: v2 higher and p under $chanceLevel.');
  double sum(CallTable t) => perUtterance.fold(0, (s, f) => s + t.events[f]! * 100 / t.outOf(f)!);
  var all = true;
  for (final f in perUtterance) {
    final (a, n2, c, n1) = (v2.events[f], v2.outOf(f), v1.events[f], v1.outOf(f));
    if (a == null || n2 == null || c == null || n1 == null || n1 == 0 || n2 == 0) {
      all = false;
      b.writeln('${f.title} | not available');
      continue;
    }
    final exact = fisherWorseExact(v2Faulty: a, v2Total: n2, v1Faulty: c, v1Total: n1);
    final p = exact.$1 / exact.$2;
    final worse = a * n1 > c * n2 && underChance(exact);
    final verdict = worse ? 'worse' : 'not worse';
    b.writeln('${f.title} | v1 $c of $n1 | v2 $a of $n2 | p ${p.toStringAsFixed(4)} | $verdict');
  }
  String rate(CallTable t) => perMinute(t.events[Fault.restart]!, t.durationMs).split(' (').first;
  b.writeln('${Fault.restart.title} | v1 ${rate(v1)} | v2 ${rate(v2)} | rates, outside the chance test');
  b.writeln(all
      ? 'Five counts in all | v1 ${sum(v1).toStringAsFixed(1)} per 100 | v2 ${sum(v2).toStringAsFixed(1)} per 100'
      : 'Five counts in all | not available');
  return b.toString();
}
