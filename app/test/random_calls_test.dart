import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'fakes/call_check.dart';
import 'fakes/call_plan.dart';

/// The seeds kept in the suite: as many as run in 10 s on the PC they were measured on (125 calls
/// in 9.8 to 10.0 s, 5 Dec 2026).
const (int, int) keptSeeds = (0, 124);

/// What the kept seeds have to exercise between them, as the checker counts it (`CallRun.seen`):
/// every kind of thing a plan can hold. A change to the generator that loses one fails the suite.
const List<String> exercised = [
  // Who speaks, and when.
  'pauses of a minute or more',
  'replies of one or two words',
  'sentences of two speakers',
  'sentences cut at 15 s',
  'sounds ignored',
  're-hearings',
  'empty finals',
  'sentences the recognizer failed on',
  // The recognizer's line.
  'calls on the realtime protocol',
  'reconnects',
  'reconnects over 60 s after the last sentence',
  'connections lost in a sentence',
  'connections lost before the first word of a sentence',
  'connections that failed to open',
  // Slow, failing and late stages.
  'early translations used',
  'early translations dropped',
  'ended not_translated, translator_error',
  'ended not_translated, translator_timeout',
  'ended not_translated, off_pair',
  'ended text_only, late_translation',
  'ended text_only, voice_error',
  'ended text_only, voice_timeout',
  'ended text_only, backlog',
  'sentences played',
  // The app's own voice heard back.
  'echo drops',
  'a person and the voice heard back in one sentence',
  'cards made of the voice heard back',
  'people repeating a voice, kept',
  // The microphone and the output.
  'microphone gaps',
  'microphone gaps noticed while they lasted',
  'calls whose microphone gave nothing at first',
  'sentences with a microphone gap in them or at their end',
  'captures that ended',
  'captures that could not be opened again at once',
  'sentences over a new capture',
  'outputs that went',
  'outputs opened again',
  'outputs opened again after 5 s or more',
  'outputs that followed the system default',
  'calls that began without an output',
  'calls on a chosen output',
  'ended text_only, output_lost',
  // Stop.
  'Stop before the last words',
  'Stop waited for a sentence or a stage',
  'ended text_only, stopped',
  'ended not_translated, stopped',
];

/// Seeds outside the kept range whose calls hold a fault the random calls once found, each with what
/// its call pins. They stay in the suite by name, and each fails when its fault is put back. The
/// first was found by seed 775 as the generator then was; of the seeds 0 to 1999 only 1661 holds
/// such a call now.
const Map<int, String> regressions = {
  1661: 'two sentences in progress when a connection closes: the replay starts at the older',
  2435: 'a person repeats a voice whose stream closed 5.8 s after its audio had ended: kept',
  6274: 'a voice that answers nothing to each of ten clauses ends as a timeout, and that is its cause',
  310351: 'a translation that ends while Stop waits, its voice asked for: text only in the journal and on the screen',
};

/// The seed range set from outside, as `first-last` or one seed: `--dart-define=LT2_SEEDS=1000-1999`
/// on the `flutter test` command line, or the environment variable `LT2_SEEDS`.
(int, int)? outsideSeeds() {
  const defined = String.fromEnvironment('LT2_SEEDS');
  final text = (defined.isNotEmpty ? defined : Platform.environment['LT2_SEEDS'] ?? '').trim();
  if (text.isEmpty) return null;
  final m = RegExp(r'^(\d+)(?:-(\d+))?$').firstMatch(text);
  if (m == null) throw FormatException('LT2_SEEDS is first-last or one seed: "$text"');
  final first = int.parse(m[1]!), last = int.parse(m[2] ?? m[1]!);
  if (last < first) throw FormatException('LT2_SEEDS ends before it begins: "$text"');
  return (first, last);
}

/// Every failing seed with its invariants, so that one seed can be run again alone.
String report(Map<int, List<Violation>> failed, int calls) {
  final byInvariant = <String, Set<int>>{};
  for (final MapEntry(key: seed, value: list) in failed.entries) {
    for (final v in list) {
      (byInvariant[v.invariant] ??= {}).add(seed);
    }
  }
  final names = byInvariant.keys.toList()..sort((a, b) => byInvariant[b]!.length.compareTo(byInvariant[a]!.length));
  return [
    '${failed.length} of $calls random calls broke an invariant.',
    for (final name in names) '  $name: ${byInvariant[name]!.length} seeds (${byInvariant[name]!.take(12).join(', ')}'
        '${byInvariant[name]!.length > 12 ? ', ...' : ''})',
    'Failing seeds: ${failed.keys.join(', ')}',
    for (final MapEntry(key: seed, value: list) in failed.entries.take(40)) ...[
      for (final v in list.take(3)) '  $v',
      if (list.length > 3) '  seed $seed: and ${list.length - 3} more',
    ],
    'Run one again with LT2_SEEDS=<seed>.',
  ].join('\n');
}

void main() {
  test('the plan of a seed is always the same, and people never say a voice\'s words by chance', () {
    expect(CallPlan.vocabulariesApart, isTrue);
    String drawn(int seed) {
      final p = CallPlan.draw(seed);
      return [
        for (final s in p.speech) '${s.atMs} ${s.ms} ${s.text} ${s.label} ${p.mtKind(s.text)} ${p.voice[s.text]}',
        for (final f in p.faults) '${f.atMs} ${f.failConnects} ${f.againAfterMs} ${f.withError}',
        for (final e in p.micEnds) '${e.atMs} ${e.withError} ${e.failStarts} ${e.againMs}',
        for (final f in p.outputFaults) '${f.atMs} ${f.awayMs} ${f.moved}',
        '${p.micGaps} ${p.micReports} ${p.outputDevice}',
        '${p.stopAtMs} ${p.eosMs} ${p.frameMs} ${p.echoMode} ${p.repeatPct} ${p.voicePace}',
      ].join('\n');
    }

    for (final seed in [0, 1, 7, 123456]) {
      expect(drawn(seed), drawn(seed));
    }
    expect(drawn(1), isNot(drawn(2)));
  });

  final (first, last) = outsideSeeds() ?? keptSeeds;
  group('PairedLiveSet with direction changes, outages and Resume', () {
    final end = (first, last) == keptSeeds ? 15 : last;
    test('paired calls $first to $end preserve ownership, recovery and Stop invariants', () {
      final failed = <int, List<Violation>>{};
      for (var seed = first; seed <= end; seed++) {
        final violations = runPairedCall(seed);
        if (violations.isNotEmpty) failed[seed] = violations;
      }
      if (failed.isNotEmpty) fail(report(failed, end - first + 1));
    }, timeout: const Timeout(Duration(minutes: 60)));
  });

  // The calls are run once, by the first test that asks for them.
  late final ({Map<int, List<Violation>> failed, Set<String> seen}) calls = () {
    final failed = <int, List<Violation>>{};
    final seen = <String>{};
    for (var seed = first; seed <= last; seed++) {
      // One seed alone is run with the place each leftover timer was made.
      final run = runCall(seed, timerTraces: first == last);
      if (run.violations.isNotEmpty) failed[seed] = run.violations;
      seen.addAll(run.seen.keys);
    }
    return (failed: failed, seen: seen);
  }();
  test('random calls $first to $last keep every invariant', () {
    if (calls.failed.isNotEmpty) fail(report(calls.failed, last - first + 1));
  }, timeout: const Timeout(Duration(minutes: 60)));

  if ((first, last) != keptSeeds) return;
  for (final MapEntry(key: seed, value: found) in regressions.entries) {
    test('seed $seed: $found', () {
      final run = runCall(seed, timerTraces: true);
      expect(run.violations.map((v) => '$v'), isEmpty);
    });
  }
  test('the kept seeds exercise every kind of thing a plan can hold', () {
    final missing = exercised.where((part) => !calls.seen.contains(part));
    expect(missing, isEmpty, reason: 'no call of seeds $first to $last had these');
  }, timeout: const Timeout(Duration(minutes: 60)));
}
