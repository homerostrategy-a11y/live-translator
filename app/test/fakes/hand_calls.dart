/// The six calls written by hand that ran on both recognizer protocols before P1b-5 (README section 3, "When the losing
/// adapters leave"): on the realtime protocol from `reconnect_test.dart` and `device_faults_test.dart`, on the task
/// protocol from `tool_task_calls_test.dart` (P1b-5, fix round 1, point 9), through each of `tool/`'s two adapters
/// (fix round 2, item I). Each is the body of one test, given the task protocol's adapter by its model, or null for
/// the realtime protocol.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/turns.dart';

import 'call_check.dart';
import 'call_plan.dart';

typedef HandCall = ({String name, void Function(String? task) run});

List<Sentence> cardsOf(CallRun run) => [for (final t in run.session.book.turns) ...t.sentences];

void expectInPlace(CallRun run, List<Planned> spoken) {
  final cards = cardsOf(run);
  expect(cards.map((s) => s.heard), spoken.map((p) => p.text), reason: 'none repeated, none lost');
  for (final (i, s) in cards.indexed) {
    expect(s.startSample, closeTo(spoken[i].atMs * 16, 1600), reason: 'the start of "${s.heard}"');
    expect(s.endSample, closeTo((spoken[i].atMs + spoken[i].ms) * 16, 1600), reason: 'the end of "${s.heard}"');
  }
}

List<Object?> firstSamples(CallRun run) =>
    [for (final t in run.room.journal.traces('connection')) if (t['state'] == 'open') t['first_sample']];

List<List<Object?>> traces(CallRun run, String event, List<String> fields) =>
    [for (final t in run.room.journal.traces(event)) [for (final f in fields) t[f]]];

List<Map<String, Object?>> cards(CallRun run) => run.room.journal.record.sentences;

/// Positions after a reconnect, through the real adapter's time-keeping on a fake socket: the service behind it
/// reports times of its own stream, as the real ones do, and knows which samples it was sent.
final List<HandCall> reconnectCalls = [
  (
    name: 'a close 90 s after the last sentence, then one in the middle of a sentence',
    run: (task) {
        final run = runPlan(CallPlan.scripted()
          ..taskModel = task
          ..say(1000, 'We need the price today.', Lang.en)
          ..say(94000, '我们明天去工厂看样品。', Lang.zh)
          ..say(100000, 'Send the invoice with the contract to our office this weekend.', Lang.en)
          ..say(106000, 'Thank you very much.', Lang.en)
          ..faults.addAll(const [Fault(92700), Fault(101500)])
          ..stopAtMs = 112000);

        expectInPlace(run, run.plan.speech);
        // Rule 6: 5 s back when no sentence was in progress, else the start of that sentence.
        expect(firstSamples(run), [0, closeTo((92700 - 5000) * 16, 1600), 100000 * 16]);
        expect(run.room.journal.traces('duplicate_final'), isEmpty);
        expect(run.violations, isEmpty);
    },
  ),
  (
    name: 'two sentences in progress when a connection closes: the next one starts at the older',
    run: (task) {
        // The line drops in the first sentence and comes back when the second has begun. The new
        // connection hears both in its replay, shows live text of both, and closes at once, before
        // the first one's final (the service takes 120 ms for a final).
        final run = runPlan(CallPlan.scripted()
          ..taskModel = task
          ..finalLatencyMs = 120
          ..say(1000, 'We need the price today.', Lang.en)
          ..say(3300, 'Send the invoice with the contract.', Lang.en)
          ..faults.add(const Fault(2500, failConnects: 2, againAfterMs: 0))
          ..stopAtMs = 12000);

        expect(run.asr.conns.map((c) => c.unfinished.length), [1, 2, 0]);
        expectInPlace(run, run.plan.speech);
        expect(firstSamples(run), [0, 16000, 16000]);
        expect(run.violations, isEmpty);
    },
  ),
  (
    name: 'two sentences in progress: the 15 s cap counts from the newer one',
    run: (task) {
        // The line is down from the first sentence until 2 s into a monologue of 17 s. The new
        // connection hears both in its replay and takes 300 ms for the first one's final: for that
        // long the older sentence in progress began 20 s ago and the one being spoken 2 s ago.
        final run = runPlan(CallPlan.scripted()
          ..taskModel = task
          ..finalLatencyMs = 300
          ..say(1000, 'We need the price today.', Lang.en)
          ..say(19000, 'Send the invoice with the contract to our office this weekend.', Lang.en, ms: 17000)
          ..faults.add(const Fault(2500, failConnects: 6))
          ..stopAtMs = 45000);

        expect(run.asr.conns.map((c) => c.readyMs), [0, 21000]);
        expect(firstSamples(run), [0, 16000]);
        // One cut, 15 s after the monologue began: none when the line came back.
        final commits = run.room.journal.traces('commit');
        expect(commits.map((c) => (c['reason'], c['at_ms'])), [('cap', 34000)]);
        expect(commits.single['start_sample'], closeTo(19000 * 16, 1600));
        final cards = cardsOf(run);
        expect(cards.map((s) => s.heard).join(' '), run.plan.speech.map((p) => p.text).join(' '));
        expect(cards, hasLength(3), reason: 'the first sentence, and the monologue cut once');
        expect([cards[1].startSample, cards[1].endSample], [closeTo(19000 * 16, 1600), closeTo(34000 * 16, 3200)]);
        expect(run.violations, isEmpty);
    },
  ),
  (
    name: 'two sentences in progress at Stop: it waits for the final of each',
    run: (task) {
        // The line comes back 0.7 s into the second sentence, and Stop is pressed 100 ms later: the
        // live text of both is on the screen, and the service takes 300 ms for a final.
        final run = runPlan(CallPlan.scripted()
          ..taskModel = task
          ..finalLatencyMs = 300
          ..say(1000, 'We need the price today.', Lang.en)
          ..say(3300, 'Send the invoice with the contract.', Lang.en)
          ..faults.add(const Fault(2500, failConnects: 2))
          ..stopAtMs = 4100);

        expect(run.asr.conns.map((c) => c.readyMs), [0, 4000]);
        // Both are cards, the second with what was said until Stop: the first one's final came
        // 300 ms after the replay, the second one's 300 ms after Stop ended it.
        final cards = cardsOf(run);
        expect(cards.map((s) => s.heard), ['We need the price today.', 'Send the']);
        expect([cards[1].startSample, cards[1].endSample], [closeTo(3300 * 16, 1600), closeTo(4100 * 16, 1600)]);
        expect(run.asr.heard.map((h) => h.atMs), [4300, 4400]);
        expect(run.stopTookMs, lessThan(1500), reason: 'and Stop did not wait out its grace');
        expect(run.violations, isEmpty);
    },
  ),
  (
    name: 'after an outage longer than the 60 s kept, the audio still held is in its own place',
    run: (task) {
        // Seventeen failed dials and eighteen 250 ms handshakes span 78 s.
        // The oldest audio in the ring changes during the final handshake.
        final run = runPlan(CallPlan.scripted()
          ..taskModel = task
          ..connectMs = 250
          ..say(1000, 'We need the price today.', Lang.en)
          ..say(20000, 'This order is said while the line is down.', Lang.en)
          ..say(60000, '我们明天去工厂看样品。', Lang.zh)
          ..say(75000, 'Thank you very much.', Lang.en)
          ..faults.add(const Fault(5000, failConnects: 17))
          ..stopAtMs = 100000);

        final speech = run.plan.speech;
        expect(run.asr.conns, hasLength(2));
        final second = run.asr.conns[1];
        expect(second.readyMs, 83000);
        expect(second.received.first.$1, (83000 - 60000) * 16, reason: 'the oldest sample still kept');
        // The sentence at 20 s is gone. The rest keeps its place.
        expectInPlace(run, [speech[0], speech[2], speech[3]]);
        expect(firstSamples(run), [0, second.received.first.$1]);
        expect(run.violations, isEmpty);
    },
  ),
];

/// A device fault in a call through the real adapters.
final List<HandCall> deviceCalls = [
  (
    name: 'a phone call in the middle of a sentence, then a capture that fails and stays shut for 10 s',
    run: (task) {
        final run = runPlan(CallPlan.scripted()
          ..taskModel = task
          ..micReports = true
          ..say(1000, 'We need the price today.', Lang.en)
          ..say(6000, 'Send the invoice with the contract to our office this weekend.', Lang.en)
          ..say(45000, '我们明天去工厂看样品。', Lang.zh)
          ..say(70000, 'Thank you very much.', Lang.en)
          ..micGaps.add((7500, 37500))
          ..micEnds.add(const MicEnd(46000, withError: true, failStarts: 2))
          ..stopAtMs = 80000);

        expect(run.violations, isEmpty);
        // What was said into the phone call, and while there was no capture, is in no recording. Each sentence
        // lies where its samples are, and ended when its last sample was captured, however late its text came.
        expect([
          for (final s in cards(run)) (s['heard_text'], s['start_sample'], s['end_sample'], s['speech_end_mono_ms'])
        ], [
          ('We need the price today.', 16000, 42400, 2650),
          ('Send the invoice with', 96000, 118400, 7400),
          ('我们明天', 238400, 252800, 45900),
          ('Thank you very much.', 476800, 497920, 71320),
        ]);
        expect(cards(run).map((s) => s['state']), everyElement('played'));
        const stallReopens = [13000, 18000, 23000, 28000, 33000];
        expect(traces(run, 'mic', ['report', 'state', 'silent_ms', 'gap_ms', 'sample', 'tries', 'at_ms']), [
          ['pause', null, null, null, null, null, 7500],
          [null, 'stalled', 2600, null, null, null, 10000],
          for (final at in stallReopens)
            [null, 'reopened', null, null, null, 1, at],
          ['record', null, null, null, null, null, 37500],
          [null, 'resumed', null, 30100, 118400, null, 37600],
          ['stop', null, null, null, null, null, 46000],
          [null, 'error', null, null, null, null, 46000],
          [null, 'reopen_failed', null, null, null, 1, 46000],
          [null, 'reopened', null, null, null, 3, 56000],
          [null, 'resumed', null, 10100, 252800, null, 56100],
        ]);
        expect(run.room.mic.startCalls, [
          (0, true),
          for (final at in stallReopens) (at, true),
          (46000, false), (51000, false), (56000, true),
        ]);
        expect(run.asr.conns, hasLength(1),
            reason: 'no device fault touches the connection to the recognizer (rule 6)');
    },
  ),
];
