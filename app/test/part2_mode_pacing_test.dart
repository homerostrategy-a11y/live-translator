import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/audio/mixer.dart';
import 'package:live_translator_2/config/settings.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/playback.dart';
import 'package:live_translator_2/pipeline/translation.dart';
import 'package:live_translator_2/pipeline/turns.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/ui/app.dart';
import 'package:live_translator_2/ui/controller.dart';

import 'app_smoke_test.dart' show wait;
import 'fakes/harness.dart';
import 'part1_ui_skins_test.dart' show controllerFor, keyed, press;

const pace = PlaybackSmoothnessMode.paceBuffered;
const pause = PlaybackSmoothnessMode.waitForPause;
const instant = PlaybackSmoothnessMode.instantStream;

const paceText = 'Plays the reply as it arrives. When the voice arrives slower than real time, it is collected '
    'into pieces of about one second (never held longer than 1.5 s) so words are not chopped into crumbs.';
const pauseText = 'Subtitles appear live. Holds up to 2 seconds of audio for each sentence '
    'while its voice finishes arriving.';
const instantText = 'Plays each chunk as soon as base pre-roll fills (best when server pace is near 1.0x).';

class _Playback {
  _Playback(this.time, PlaybackSmoothnessMode mode, {int maxUnplayedMs = 4000}) {
    final clock = FakeClock(time);
    audio = FakeAudio(clock);
    sink = MixerSink(backend: audio)..open();
    queue = PlaybackQueue(sink, clock: clock, smoothnessMode: mode, maxUnplayedMs: maxUnplayedMs,
        onFirstAudio: (id) => events.add('first $id'), onPlayed: (id, voiced) => events.add('played $id $voiced'),
        onDropped: (id, reason) => events.add('$reason $id'));
    queue.open('a', Lang.zh);
  }

  final FakeAsync time;
  late final FakeAudio audio;
  late final MixerSink sink;
  late final PlaybackQueue queue;
  final events = <String>[];

  void elapse(int ms) => time.elapse(Duration(milliseconds: ms));
  void add(int ms, [String id = 'a']) => queue.add(id, voicePcm(ms));

  // 120 ms of PCM in 600 ms of wall time. The first 60 ms have already played.
  void slowStart() {
    add(60);
    elapse(600);
    add(60);
    expect(queue.deliveryPaceRatio, closeTo(0.2, 0.0001));
    expect(audio.pushedMs[0], 60);
  }
}

void main() {
  test('the three direction choices label and admit the intended source languages', () {
    expect(DirectionFilter.values.map((f) => (f.label, f.statusLabel, f.pinnedLang, f.allows(Lang.en),
        f.allows(Lang.zh))), [
      ('Both', 'Both (Simultaneous)', null, true, true),
      ('You', 'You (EN → ZH)', Lang.en, true, false),
      ('Them', 'Them (ZH → EN)', Lang.zh, false, true),
    ]);
  });

  test('smoothness round-trips stable IDs and reads old settings, enum names and unknown values', () {
    expect(const AppSettings().smoothnessMode, instant);
    for (final raw in [null, 'missing', 7]) {
      expect(AppSettings.fromJson({'smoothness_mode': raw}).smoothnessMode, instant);
    }
    expect(AppSettings.fromJson({'ear_split': 'both'}).smoothnessMode, instant);
    for (final (mode, id, button, short, label, description) in [
      (pace, 'pace_buffered', 'Pace', 'Pace Buffer',
          'Pace-Buffered (plays at once; on a slow line plays in pieces of about 1 s)', paceText),
      (pause, 'wait_for_pause', 'Pause', 'Wait Pause',
          'Wait for Pause (buffers each sentence’s voice)', pauseText),
      (instant, 'instant_stream', 'Instant', 'Instant',
          'Instant Stream (Plays after base pre-roll · lowest start delay)', instantText),
    ]) {
      expect((mode.id, mode.buttonLabel, mode.shortLabel, mode.label, mode.description),
          (id, button, short, label, description));
      for (final raw in [id, id.toUpperCase(), mode.name, mode.name.toUpperCase()]) {
        expect(AppSettings.fromJson({'smoothness_mode': raw}).smoothnessMode, mode);
      }
      final json = const AppSettings().copyWith(smoothnessMode: mode).copyWith(earSplit: EarSplit.both).toJson();
      expect(json['smoothness_mode'], id);
      expect(json.containsKey('direction_filter'), isFalse);
      final restored = AppSettings.fromJson(json);
      expect((restored.smoothnessMode, restored.earSplit), (mode, EarSplit.both));
    }
  });

  group('Voice delivery on the fake mixer', () {
    test('Instant sends each chunk immediately even when the server falls behind', () => fakeAsync((time) {
      final r = _Playback(time, instant)..add(60)..elapse(600)..add(60);
      expect(r.queue.deliveryPaceRatio, closeTo(0.2, 0.0001));
      expect(r.audio.pushedMs, [120, 0]);
      r.queue.clear();
    }));

    test('Pause holds a 1500 ms sentence until end and then plays it continuously', () => fakeAsync((time) {
      final r = _Playback(time, pause);
      for (var i = 0; i < 3; i++) {
        r.add(500);
      }
      r.elapse(2000);
      expect(r.events, isEmpty);
      expect(r.audio.pushes, 0);
      r.queue.end('a');
      expect(r.events, ['first a']);
      expect(r.audio.pushedMs, [1000, 0]);
      expect(r.audio.endTurns[0], 0);
      r.elapse(100);
      expect(r.audio.pushedMs[0], 1500);
      expect(r.audio.endTurns[0], 1);
      r.elapse(1399);
      expect(r.events, ['first a']);
      r.elapse(1);
      expect(r.events, ['first a', 'played a true']);
      expect(time.pendingTimers, isEmpty);
    }));

    test('Pause plays a 4500 ms stream and its same-ear follower in full', () => fakeAsync((time) {
      final r = _Playback(time, pause);
      for (var ms = 100; ms <= 4500; ms += 100) {
        r.elapse(100);
        r.add(100);
        if (ms < 2000) expect(r.audio.pushes, 0);
        if (ms == 2000) {
          expect(r.events, ['first a']);
          expect(r.audio.pushedMs[0], 1000);
        }
      }
      expect(r.queue.unplayedMs(Lang.zh), 2000);
      r.queue.open('b', Lang.zh);
      r.add(500, 'b');
      r.queue.end('a');
      r.queue.end('b');
      expect(r.events, ['first a']);
      r.elapse(2500);
      expect(r.events, ['first a', 'played a true', 'first b', 'played b true']);
      expect(r.audio.pushedMs, [5000, 0]);
      expect(r.audio.endTurns, [2, 0]);
      expect(r.queue.droppedForBacklog, 0);
      expect(time.pendingTimers, isEmpty);
    }));

    test('a same-ear follower releases a short Pause sentence for the rest of its turn', () => fakeAsync((time) {
      final r = _Playback(time, pause)..add(300);
      r.queue.open('reserved', Lang.zh);
      r.queue.open('b', Lang.zh);
      r.queue.open('other', Lang.en);
      r.add(100, 'other');
      r.elapse(400);
      expect(r.events, isEmpty);
      r.add(100, 'b');
      expect(r.events, ['first a']);
      expect(r.audio.pushedMs, [300, 0]);
      r.queue.cancel('b');
      r.elapse(400);
      r.add(100);
      expect(r.audio.pushedMs, [400, 0]);
      r.queue.end('a');
      r.elapse(100);
      expect(r.events, ['first a', 'played a true']);
      r.queue.clear();
      expect(time.pendingTimers, isEmpty);
    }));

    test('Pause caps held audio at half a smaller backlog limit', () => fakeAsync((time) {
      final r = _Playback(time, pause, maxUnplayedMs: 1001)..add(499);
      expect(r.audio.pushes, 0);
      r.add(1);
      expect(r.events, ['first a']);
      expect(r.audio.pushedMs[0], 500);
      r.queue.end('a');
      r.elapse(500);
      expect(r.events, ['first a', 'played a true']);
    }));

    test('Pause drops the oldest when 5000 ms are queued ahead of a third sentence', () => fakeAsync((time) {
      final r = _Playback(time, pause);
      r.queue.open('b', Lang.zh);
      for (final id in ['a', 'b']) {
        for (var i = 0; i < 5; i++) {
          r.add(500, id);
        }
      }
      expect(r.events, ['first a']);
      r.queue.open('c', Lang.zh);
      r.add(100, 'c');
      expect(r.queue.peakWaitMs, 5000);
      expect(r.queue.droppedForBacklog, 1);
      expect(r.events, ['first a', 'backlog a', 'first b']);
      r.queue.end('b');
      r.queue.end('c');
      r.elapse(2600);
      expect(r.events, ['first a', 'backlog a', 'first b', 'played b true', 'first c', 'played c true']);
      expect(time.pendingTimers, isEmpty);
    }));

    test('Pause loses only the sentence that started on the replaced output', () => fakeAsync((time) {
      final r = _Playback(time, pause)..add(300);
      expect(r.sink.reopen(), isTrue);
      r.elapse(100);
      expect(r.audio.pushes, 0);
      expect(r.events, isEmpty);
      r.queue.end('a');
      r.queue.open('b', Lang.zh);
      r.add(150, 'b');
      expect(r.sink.reopen(), isTrue);
      r.elapse(100);
      expect(r.events, ['first a', 'output_lost a']);
      r.queue.end('b');
      r.elapse(200);
      expect(r.events, ['first a', 'output_lost a', 'first b', 'played b true']);
      expect(time.pendingTimers, isEmpty);
    }));

    test('switching out of Pause re-evaluates both ears before the next tick', () => fakeAsync((time) {
      final r = _Playback(time, pause)..add(80);
      r.queue.open('b', Lang.en);
      r.add(120, 'b');
      expect(r.audio.pushedMs, [0, 0]);
      r.queue.setSmoothnessMode(instant);
      expect(r.audio.pushedMs, [80, 120]);
      r.queue.setSmoothnessMode(pause);
      r.add(40);
      expect(r.audio.pushedMs, [80, 120]);
      r.queue.setSmoothnessMode(pace);
      expect(r.audio.pushedMs, [120, 120]);
      r.queue.clear();
    }));

    test('Pace plays a fast stream and streams at exactly the 0.6 threshold', () => fakeAsync((time) {
      final r = _Playback(time, pace)..add(120)..elapse(500)..add(30)..elapse(99);
      expect(r.queue.deliveryPaceRatio, isNull);
      expect(r.audio.pushedMs[0], 150);
      r.elapse(1);
      r.add(210);
      expect(r.queue.deliveryPaceRatio, closeTo(0.6, 0.0001));
      expect(r.audio.pushedMs[0], 360);
      r.elapse(400);
      r.add(640);
      expect(r.queue.deliveryPaceRatio, 1.0);
      expect(r.audio.pushedMs[0], 1000);
      r.queue.clear();
    }));

    test('Pace releases at 1000 ms, streams over a playing piece, then holds at the 60 ms floor', () =>
        fakeAsync((time) {
      final r = _Playback(time, pace)..slowStart()..elapse(600)..add(440)..elapse(600)..add(499);
      expect(r.audio.pushedMs[0], 60, reason: '999 ms collected');
      r.add(1);
      expect(r.audio.pushedMs[0], 1060);
      r.elapse(510);
      r.add(30);
      expect(r.audio.pushedMs[0], 1090);
      r.elapse(460);
      expect(r.audio.queuedMs(0), 60);
      r.add(40);
      expect(r.audio.pushedMs[0], 1090);
      r.queue.end('a');
      expect(r.audio.pushedMs[0], 1130);
      r.elapse(200);
      expect(r.events, ['first a', 'played a true']);
    }));

    test('Pace releases short pieces on the 1500 ms timer and immediately on end or Instant', () {
      for (final release in ['timer', 'end', 'Instant']) {
        fakeAsync((time) {
          final r = _Playback(time, pace)..slowStart()..elapse(1499);
          expect(r.audio.pushedMs[0], 60);
          switch (release) {
            case 'timer': r.elapse(1);
            case 'end': r.queue.end('a');
            case 'Instant': r.queue.setSmoothnessMode(instant);
          }
          expect(r.audio.pushedMs[0], 120, reason: release);
          r.queue.clear();
          expect(time.pendingTimers, isEmpty);
        });
      }
    });

    test('a hold starting between mixer ticks gets its full 1500 ms and releases on its deadline', () =>
        fakeAsync((time) {
      final r = _Playback(time, pace)..add(60)..elapse(653)..add(80)..elapse(1499);
      expect(r.audio.pushedMs[0], 60);
      r.elapse(1);
      expect(r.audio.pushedMs[0], 140);
      r.queue.clear();
      expect(time.pendingTimers, isEmpty);
    }));

    test('each ear measures its own burst, bounded and restarted at end, cancel and clear', () => fakeAsync((time) {
      final r = _Playback(time, instant)..add(10)..elapse(600);
      r.queue.open('b', Lang.en);
      r.add(300, 'b');
      expect(r.queue.deliveryPaceRatio, isNull);
      r.add(10);
      expect(r.queue.deliveryPaceRatio, 0.05);
      r.queue.end('a');
      r.elapse(600);
      r.add(300, 'b');
      expect(r.queue.deliveryPaceRatio, 1.0);
      r.queue.open('c', Lang.zh);
      r.add(60, 'c');
      expect(r.queue.deliveryPaceRatio, 1.0, reason: 'the previous burst on the Chinese ear ended');
      r.queue.cancel('b');
      r.queue.open('d', Lang.en);
      r.add(6000, 'd');
      expect(r.queue.deliveryPaceRatio, 1.0);
      r.elapse(600);
      r.add(60, 'd');
      expect(r.queue.deliveryPaceRatio, 5.0);
      r.queue.clear();
      expect(r.queue.deliveryPaceRatio, isNull);
      r.elapse(700);
      r.queue.open('e', Lang.en);
      r.add(60, 'e');
      expect(r.queue.deliveryPaceRatio, isNull);
      r.queue.clear();
    }));

    test('an unfinished stream dropped with its output cannot count toward the next burst', () => fakeAsync((time) {
      final r = _Playback(time, instant)..add(60)..elapse(600)..add(60);
      r.sink.reopen();
      r.elapse(100);
      expect(r.events.last, 'output_lost a');
      r.queue.open('b', Lang.zh);
      r.add(200, 'b');
      expect(r.queue.deliveryPaceRatio, closeTo(0.2, 0.0001));
      r.queue.clear();
    }));
  });

  for (final (filter, allowed, blocked, previous, next) in [
    (DirectionFilter.you, Lang.en, Lang.zh, '早上好', 'See you soon'),
    (DirectionFilter.them, Lang.zh, Lang.en, 'Good morning', '回头见'),
  ]) {
    test('$filter hides opposite speech and pins unlabeled numbers after an opposite turn', () => fakeAsync((time) {
      final ignored = blocked == Lang.zh ? '在哪里' : 'Where is it';
      final h = Harness(time, [
        Utterance(previous, at: 0.1, seconds: 0.4),
        Utterance(ignored, at: 1.5, seconds: 1),
        Utterance('250', at: 3.3, seconds: 0.6, label: 'und'),
        Utterance(next, at: 4.8, seconds: 0.5),
      ])..start()..run(1.2);
      expect(h.session.book.lastLang, blocked);
      h.session.setDirectionFilter(filter);
      h.run(1.1);
      expect(h.session.book.partial, isNull);
      h.run(0.8);
      final ignoredRow = h.memory.traces('ignored').single;
      expect([for (final k in ['reason', 'direction_filter', 'lang', 'heard_text', 'start_sample', 'end_sample'])
        ignoredRow[k]], ['direction_filter', filter.name, blocked.code, ignored, 24000, 40000]);
      h.run(0.9);
      expect((h.session.book.partial?.text, h.session.book.partial?.lang), ('250', allowed));
      h.run(3);
      expect(h.sentences.map((s) => (s.heard, s.lang)), [(previous, blocked), ('250', allowed), (next, allowed)]);
      expect(h.translator.requests.map((r) => r.text), [previous, '250', next]);
      expect(h.recognizer.connectCalls, 1);
      h.stop();
      h.drain();
    }));
  }

  test('switching live clears a partial and its early request while one recognizer keeps receiving frames', () =>
      fakeAsync((time) {
    final h = Harness(time, [
      Utterance('你好', at: 0.1, seconds: 1), Utterance('明天见', at: 2, seconds: 0.4),
      Utterance('See you here', at: 3.4, seconds: 0.6),
    ], speedups: const Speedups(stableMs: 100))..start()..run(0.45);
    final link = h.recognizer.current;
    expect(h.session.book.partial?.lang, Lang.zh);
    expect(h.translator.requests, hasLength(1));
    h.session.setDirectionFilter(DirectionFilter.you);
    expect(h.session.book.partial, isNull);
    h.run(1.3);
    expect(h.translator.requests, hasLength(1));
    expect(h.memory.traces('early_translation').single['reason'], 'direction_filter');
    expect(h.sentences, isEmpty);
    h.session.setDirectionFilter(DirectionFilter.them);
    h.session.setDirectionFilter(DirectionFilter.them);
    h.run(1.45);
    expect(h.sentences.single.heard, '明天见');
    h.session.setDirectionFilter(DirectionFilter.both);
    h.run(2.2);
    expect(h.sentences.map((s) => s.heard), ['明天见', 'See you here']);
    expect(h.memory.traces('direction_filter').map((r) => r['filter']), ['you', 'them', 'both']);
    expect(h.recognizer.current, same(link));
    expect((h.recognizer.connectCalls, h.mic.starts, link.gaps, link.closed), (1, 1, 0, false));
    expect((h.session.reconnects, h.session.running), (0, true));
    h.stop();
    h.drain();
  }));

  test('session_start records both modes and each live pacing change is traced once', () => fakeAsync((time) {
    final h = Harness(time, []);
    h.session.setDirectionFilter(DirectionFilter.them);
    h.session.setSmoothnessMode(pause);
    h.start();
    final start = h.memory.rows.singleWhere((r) => r['type'] == 'session_start');
    expect((start['direction_filter'], start['smoothness_mode']), ('them', 'wait_for_pause'));
    for (final mode in [instant, instant, pace]) {
      h.session.setSmoothnessMode(mode);
      expect((h.session.playback.smoothnessMode, h.session.smoothnessMode), (mode, mode));
    }
    h.stop();
    h.session.setSmoothnessMode(pause);
    h.session.setDirectionFilter(DirectionFilter.both);
    expect(h.memory.traces('smoothness_mode').map((r) => r['mode']), ['instant_stream', 'pace_buffered']);
    expect(h.memory.traces('direction_filter'), isEmpty);
    h.drain();
  }));

  for (final (filter, answer) in [(DirectionFilter.them, 'Meet me outside'), (DirectionFilter.you, '外面见')]) {
    test('a pending second hearing obeys $filter before moving the card or requesting a voice', () => fakeAsync((time) {
      final h = Harness(time, [Utterance('안녕하세요', at: 0.1, seconds: 0.4)]);
      h.recognizer.rehearAnswer = answer;
      h.start();
      h.run(1.1);
      expect(h.sentences.single.state, SentenceState.rehearing);
      expect(h.session.playback.length(Lang.en), 1);
      h.session.setDirectionFilter(filter);
      h.run(1);
      final record = h.records.single;
      expect((record['heard_text'], record['lang'], record['reason']), ('안녕하세요', 'zh', 'direction_filter'));
      expect(h.sentences.single.state, SentenceState.notTranslated);
      if (filter == DirectionFilter.them) {
        expect((record['reheard_text'], record['reheard_lang']), ('Meet me outside', 'en'));
      }
      expect(h.translator.requests, isEmpty);
      expect(h.voice.requests, isEmpty);
      expect(h.session.playback.length(Lang.en), 0);
      h.stop();
      h.drain();
    }));
  }

  for (final (width, height, scale) in [
    (360.0, 640.0, 1.0), (360.0, 640.0, 2.0), (320.0, 568.0, 2.0), (1280.0, 800.0, 1.0),
  ]) {
    testWidgets('empty speakers collapse and expand at ${width}x$height with ${scale}x text', (tester) async {
      _display(tester, Size(width, height), scale);
      final c = controllerFor(tester)..setTranscriptViewMode(TranscriptViewMode.speakers);
      await tester.pumpWidget(LiveTranslatorApp(controller: c));
      final selector = width < 820 ? 'direction-filter-segmented' : 'sidebar-direction-segmented';
      for (final (pick, speaker, reason) in [('You', 2, 'Paused (You only)'), ('Them', 1, 'Paused (Them only)')]) {
        await _pick(tester, selector, pick);
        expect(find.descendant(of: keyed('speaker-$speaker'), matching: find.text(reason)), findsOneWidget);
        expect(keyed('speaker-$speaker-turns'), findsNothing);
        expect(keyed('speaker-${3 - speaker}-turns'), findsOneWidget);
        expect(tester.getTopLeft(keyed('speaker-1')).dy, lessThan(tester.getTopLeft(keyed('speaker-2')).dy));
        expect(tester.takeException(), isNull);
      }
      await _pick(tester, selector, 'Both');
      expect(keyed('speaker-1-turns'), findsOneWidget);
      expect(keyed('speaker-2-turns'), findsOneWidget);
      if (width < 820) {
        await press(tester, keyed('ear-split-pill'));
        await _pick(tester, 'quick-smoothness-segmented', 'Pause');
        expect(find.text(pauseText), findsOneWidget);
        await press(tester, find.text('All Audio'));
        await press(tester, keyed('settings-smoothness-dropdown'));
        await press(tester, find.text(instant.label).last);
        expect(find.text(instantText), findsOneWidget);
      }
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('changing direction and quick audio during the demo preserves both speakers’ past turns', (tester) async {
    _display(tester, const Size(360, 640), 1);
    final c = controllerFor(tester)..setEngine(EngineChoice.offlineDemo)
      ..setTranscriptViewMode(TranscriptViewMode.speakers);
    await tester.pumpWidget(LiveTranslatorApp(controller: c));
    await _pick(tester, 'direction-filter-segmented', 'You');
    await press(tester, keyed('ear-split-pill'));
    await _pick(tester, 'quick-smoothness-segmented', 'Pause');
    await tester.binding.handlePopRoute();
    await wait(tester, 0.5);
    await press(tester, keyed('start-stop'));
    final session = c.session!;
    try {
      expect((session.mode, session.directionFilter, session.smoothnessMode),
          ('offline_demo', DirectionFilter.you, pause));
      await wait(tester, 4.7);
      await _pick(tester, 'direction-filter-segmented', 'Them');
      expect(keyed('speaker-1-turns'), findsOneWidget);
      expect(find.text('Paused (Them only)'), findsOneWidget);
      expect(find.text('Hello, thank you for meeting me today.'), findsOneWidget);
      await press(tester, keyed('ear-split-pill'));
      await _pick(tester, 'quick-smoothness-segmented', 'Instant');
      expect(find.text(instantText), findsOneWidget);
      expect((c.settingsStore.load().smoothnessMode, session.smoothnessMode), (instant, instant));
      await tester.binding.handlePopRoute();
      await wait(tester, 3);
      await _pick(tester, 'direction-filter-segmented', 'You');
      expect(keyed('speaker-2-turns'), findsOneWidget);
      expect(find.text('Paused (You only)'), findsOneWidget);
      expect(find.text('不客气，很高兴见到你。'), findsOneWidget);
      expect(c.session, same(session));
      expect((session.reconnects, session.running), (0, true));
      expect(tester.takeException(), isNull);
    } finally {
      final stopped = c.stop();
      await wait(tester, 5);
      await stopped;
    }
  });

  testWidgets('Windows F8 switches one fake live microphone and sidebar and Settings save the chosen pace',
      (tester) async {
    _display(tester, const Size(1280, 800), 1);
    final mic = FakeMic();
    final c = controllerFor(tester, microphone: mic);
    c.saveKey('sk-fake-key-for-tests');
    await tester.pumpWidget(LiveTranslatorApp(controller: c));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.f8);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.f8);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.f8);
    await tester.pump();
    expect(c.directionFilter, DirectionFilter.you);
    await _pick(tester, 'sidebar-smoothness-segmented', 'Pause');
    expect(find.text(pauseText), findsOneWidget);
    expect(c.settingsStore.load().smoothnessMode, pause);
    await press(tester, keyed('start-stop'));
    final session = c.session!;
    try {
      expect((session.mode, session.directionFilter, session.smoothnessMode), ('live', DirectionFilter.you, pause));
      await tester.sendKeyEvent(LogicalKeyboardKey.f8);
      await tester.pump();
      expect(session.directionFilter, DirectionFilter.them);
      await tester.sendKeyEvent(LogicalKeyboardKey.f8);
      await tester.pump();
      expect(session.directionFilter, DirectionFilter.you);
      await _pick(tester, 'sidebar-smoothness-segmented', 'Instant');
      expect((session.smoothnessMode, c.settingsStore.load().smoothnessMode), (instant, instant));
      expect((mic.starts, mic.stops, session.reconnects), (1, 0, 0));
    } finally {
      final stopped = c.stop();
      await wait(tester, 4);
      await stopped;
    }
    await press(tester, find.byTooltip('Settings'));
    await press(tester, find.text('Audio'));
    await press(tester, keyed('settings-smoothness-dropdown'));
    await press(tester, find.text(pace.label).last);
    expect(find.descendant(of: keyed('settings-smoothness-dropdown'), matching: find.text(pace.label)), findsOneWidget);
    expect(c.settingsStore.load().smoothnessMode, pace);
    await press(tester, keyed('settings-smoothness-dropdown'));
    await press(tester, find.text(pause.label).last);
    final restart = AppController(paths: c.paths, windows: true);
    expect((restart.directionFilter, restart.settings.smoothnessMode), (DirectionFilter.both, pause));
    restart.dispose();
    expect(tester.takeException(), isNull);
  });

  testWidgets('failed writes show the error and restore the saved option on both controls', (tester) async {
    _display(tester, const Size(360, 640), 1);
    var full = true;
    final c = controllerFor(tester, ops: FileOps(pause: (_) {}, beforeAttempt: (_) {
      if (full) throw const FileSystemException('disk full (fake)');
    }));
    await tester.pumpWidget(LiveTranslatorApp(controller: c));
    await press(tester, keyed('ear-split-pill'));
    await _pick(tester, 'quick-smoothness-segmented', 'Pace');
    expect(find.textContaining('disk full'), findsOneWidget);
    expect(find.text(instantText), findsOneWidget);
    await press(tester, find.text('All Audio'));
    final field = keyed('settings-smoothness-dropdown');
    await press(tester, field);
    await press(tester, find.text(pause.label).last);
    expect(find.textContaining('disk full'), findsOneWidget);
    expect(tester.widget<DropdownButton<PlaybackSmoothnessMode>>(field).value, instant);
    full = false;
    await press(tester, field);
    await press(tester, find.text(pause.label).last);
    expect(find.textContaining('disk full'), findsNothing);
    expect(find.text(pauseText), findsOneWidget);
    expect(c.settingsStore.load().smoothnessMode, pause);
    expect(c.setSmoothnessMode(instant), isNull);
    await tester.pump();
    expect(tester.widget<DropdownButton<PlaybackSmoothnessMode>>(field).value, instant);
    expect(find.text(instantText), findsOneWidget);
  });
}

void _display(WidgetTester tester, Size size, double scale) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
}

Future<void> _pick(WidgetTester tester, String selector, String label) =>
    press(tester, find.descendant(of: keyed(selector), matching: find.text(label)));
