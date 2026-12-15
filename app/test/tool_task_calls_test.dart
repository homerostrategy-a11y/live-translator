// P1b-5, fix round 1, point 9: the DashScope task protocol's calls, run against `tool/dashscope_task.dart` since the
// task recognizers left `lib` (README section 3, "When the losing adapters leave": that protocol's kind of call is run
// from `tool/`'s tests). The six calls written by hand (`fakes/hand_calls.dart`), with the same expected values as on
// the realtime protocol, through each of its two adapters (fix round 2, item I: `fun-asr-realtime` and
// `qwen-audio-3.1-asr-flash-streaming`). The random calls of the kept seeds whose draw is the task protocol run
// through `fun-asr-realtime` only: the protocol's code is the same for both, and the suite stays within its 60 s. The
// second adapter's own code is its parameters and its token billing. The hand calls run its parameters. They do not
// run its token billing: the fake recognizer's sentences (`fakes/room_asr.dart`, `_sentence`) carry no `usage`, so
// `_tokens` in `tool/dashscope_task.dart` returns at `u == null`. Its token billing is tested in
// `task_recognizers_test.dart` ("qwen-audio-3.1-asr-flash-streaming: run-task, binary audio, sentences and tokens").
import 'package:flutter_test/flutter_test.dart';

import 'fakes/call_check.dart';
import 'fakes/call_plan.dart';
import 'fakes/hand_calls.dart';

void main() {
  const model = 'fun-asr-realtime (the task protocol)';
  for (final adapter in ['fun-asr-realtime', 'qwen-audio-3.1-asr-flash-streaming']) {
    for (final c in [...reconnectCalls, ...deviceCalls]) {
      test('$adapter (the task protocol): ${c.name}', () => c.run(adapter));
    }
  }

  test('$model: the random calls of seeds 0 to 124 whose draw is the task protocol keep every invariant', () {
    // The seeds of random_calls_test.dart's kept range; 35 in 100 draw the task protocol.
    final failed = <int, List<Violation>>{};
    final seen = <String>{};
    var calls = 0;
    for (var seed = 0; seed <= 124; seed++) {
      if (!CallPlan.draw(seed).drewTask) continue;
      calls++;
      final run = runCall(seed, change: (p) => p.taskProtocol = true);
      if (run.violations.isNotEmpty) failed[seed] = run.violations;
      seen.addAll(run.seen.keys);
    }
    expect(failed.entries.map((e) => 'seed ${e.key}: ${e.value.take(3).join('; ')}'), isEmpty);
    expect(calls, greaterThan(30));
    expect(seen, containsAll(['calls on the task protocol', 'reconnects', 'connections lost in a sentence']));
    expect(seen, isNot(contains('calls on the realtime protocol')));
  }, timeout: const Timeout(Duration(minutes: 10)));
}
