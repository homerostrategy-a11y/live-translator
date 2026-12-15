/// The arithmetic of `tool/compare.dart`: section 7's chance test, the latency spread on one zero
/// and the way rates are written. It is not part of the app.
library;

import 'dart:math' as math;

import 'replay_engine.dart' show overLimit, rankSpread;

/// Section 7's chance test: Fisher's exact test on the two sides' utterances with the fault and
/// without it, one-sided. Section 7 calls a count worse only when v2's rate is higher and a
/// difference that large would come by chance less than once in twenty, so only that side is
/// tested: the probability, with the table's margins fixed, that v2 holds [v2Faulty] or more of
/// the faulty utterances. Exact, as a fraction of whole numbers: (numerator, denominator).
(BigInt, BigInt) fisherWorseExact(
    {required int v2Faulty, required int v2Total, required int v1Faulty, required int v1Total}) {
  final n = v1Total + v2Total, k = v1Faulty + v2Faulty;
  BigInt choose(int a, int b) => b < 0 || b > a
      ? BigInt.zero
      : List.generate(b, (i) => i).fold(BigInt.one, (p, i) => p * BigInt.from(a - i) ~/ BigInt.from(i + 1));
  var sum = BigInt.zero;
  for (var x = v2Faulty; x <= math.min(k, v2Total); x++) {
    sum += choose(v2Total, x) * choose(v1Total, k - x);
  }
  final all = choose(n, k);
  return k == 0 || sum > all ? (BigInt.one, BigInt.one) : (sum, all);
}

/// [fisherWorseExact] as a decimal, for printing.
double fisherWorse({required int v2Faulty, required int v2Total, required int v1Faulty, required int v1Total}) {
  final (p, q) = fisherWorseExact(v2Faulty: v2Faulty, v2Total: v2Total, v1Faulty: v1Faulty, v1Total: v1Total);
  return p / q;
}

/// The chance below which a difference is not taken as chance: once in twenty, as [chanceOneIn] for the exact test.
const double chanceLevel = 0.05;
const int chanceOneIn = 20;

/// The exact test of section 7's "less than once in twenty": p = [num] / [den] < 1/20, in whole numbers.
bool underChance((BigInt, BigInt) p) => p.$1 * BigInt.from(chanceOneIn) < p.$2;

/// The median and p95 of one latency over the sentences counted, by the replay tool's own rule (`rankSpread` in
/// `tool/replay_engine.dart`: the value of rank ceil(q n), nearest rank). [overLimit] is over the limit.
({int median, int p95})? latencySpread(List<int> values) => rankSpread(values);

/// A latency as the table writes it.
String showMs(int ms) => ms == overLimit ? 'over the limit' : '$ms ms';

/// Section 6's speed gate, from the last voiced sample: text (median, p95) and voice.
const ({int median, int p95}) textGate = (median: 1000, p95: 1800), voiceGate = (median: 1600, p95: 2500);

/// A count per 100 utterances, with one decimal.
String per100(int events, int outOf) =>
    outOf == 0 ? 'no utterances' : '${(events * 100 / outOf).toStringAsFixed(1)} per 100';

/// Rows counted by their reason, as "n (reason a, reason b)", reasons in the order they first appear.
String byReason(Iterable<String> reasons) {
  final n = <String, int>{};
  for (final r in reasons) {
    n[r] = (n[r] ?? 0) + 1;
  }
  final all = n.values.fold(0, (a, b) => a + b);
  return n.isEmpty ? '0' : '$all (${[for (final e in n.entries) '${e.key} ${e.value}'].join(', ')})';
}

/// Call minutes with two decimals.
String minutes(int ms) => (ms / 60000).toStringAsFixed(2);

/// Restarts per call minute, and per hour.
String perMinute(int events, int ms) => ms == 0
    ? 'no call minutes'
    : '${(events * 60000 / ms).toStringAsFixed(3)} per minute (${(events * 3600000 / ms).toStringAsFixed(1)} per hour)';
