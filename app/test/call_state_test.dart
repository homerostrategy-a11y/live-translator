/// The call's state for the live view, as the session knows it: the microphone gives nothing, there
/// is no output where one was asked for, the recognizer's connection is down. And Resume, which
/// opens the microphone's capture again.
library;

import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_audio_stream/local_audio_stream.dart';

import 'fakes/harness.dart';

/// What the live view's line holds now. The line is the running call's.
String state(Harness h) => !h.session.running
    ? ''
    : [
        if (h.session.devices.micSilent) 'microphone',
        if (h.session.devices.outputLost) 'output',
        if (h.session.showRecognizerStatus && h.session.recognizerConnecting) 'connecting',
        if (h.session.recognizerDown) 'recognizer',
      ].join(', ');

/// Each change of the line as the screen learns of it: the session says that something changed, and
/// the line is read then. A state that came or went without a word to the screen is not in the list.
List<(int, String)> watch(Harness h) {
  final seen = <(int, String)>[];
  var last = '';
  h.session.onChange = () {
    final now = state(h);
    if (now != last) seen.add((h.session.elapsedMs, last = now));
  };
  return seen;
}

/// The journal's rows of one trace, each as the values of [fields].
List<List<Object?>> rows(Harness h, String event, List<String> fields) =>
    [for (final t in h.memory.traces(event)) [for (final f in fields) t[f]]];

List<Utterance> script() => [
      Utterance('Good morning.', at: 1.0, seconds: 1.0),
      Utterance('你好，很高兴见到你。', at: 4.0, seconds: 1.6),
    ];

void main() {
  group('The microphone gives nothing', () {
    test('away (a phone call): from the look that notices until the first samples', () {
      fakeAsync((async) {
        final h = Harness(async, script());
        final seen = watch(h);
        h.start();
        h.run(5.65);
        h.mic.away = true;
        h.run(2.3);
        expect(state(h), '', reason: 'not noticed yet');
        h.run(0.1);
        expect(state(h), 'microphone');
        h.run(27.6);
        h.mic.away = false;
        h.run(8.35);
        expect(seen, [(8000, 'microphone'), (35700, '')]);
        expect(rows(h, 'mic', ['state', 'at_ms']), [
          ['stalled', 8000],
          for (final at in [11000, 16000, 21000, 26000, 31000]) ['reopened', at],
          ['resumed', 35700],
        ]);
        h.stop();
        h.drain();
      });
    });

    test('a capture that ended and cannot be opened again: from the try that failed until samples come', () {
      fakeAsync((async) {
        final h = Harness(async, script());
        final seen = watch(h);
        h.start();
        h.run(3.95);
        h.mic
          ..failStarts = 3
          ..end();
        h.run(14.9);
        expect(state(h), 'microphone');
        h.run(6.15);
        // Opened at 18.95 s; its first samples at 19.05 s.
        expect(seen, [(3950, 'microphone'), (19050, '')]);
        h.stop();
        h.drain();
      });
    });

    test('a capture that ended before it gave any audio: until the samples of the next one, 5 s later', () {
      fakeAsync((async) {
        final h = Harness(async, script());
        final seen = watch(h);
        h.start();
        h.mic.end();
        h.run(4.9);
        expect(state(h), 'microphone');
        h.run(5);
        expect(seen, [(0, 'microphone'), (5100, '')]);
        h.stop();
        h.drain();
      });
    });

    test('a capture that ended and is opened again at once is not a line', () {
      fakeAsync((async) {
        final h = Harness(async, script());
        final seen = watch(h);
        h.start();
        h.run(3.05);
        h.mic.end();
        h.run(3.5);
        h.mic.fail(StateError('device error (fake)'));
        h.run(3);
        expect(rows(h, 'mic', ['state', 'at_ms']), [
          ['ended', 3050],
          ['reopened', 3050],
          ['error', 6550],
          ['reopened', 6550],
        ]);
        expect(seen, isEmpty);
        h.stop();
        h.drain();
      });
    });
  });

  group('No output where one was asked for', () {
    test('earbuds away for 40 s: from the look that notices until the output is open again', () {
      fakeAsync((async) {
        final h = Harness(async, script());
        final seen = watch(h);
        h.sink.open(deviceId: 'dev-headset');
        h.start();
        h.run(9.5);
        h.audio
          ..stop()
          ..openResult = -3;
        h.run(0.4);
        expect(state(h), '', reason: 'the output is looked at every 5 s');
        h.run(0.1);
        expect(state(h), 'output');
        h.run(39.5);
        expect(state(h), 'output');
        h.audio.openResult = 3;
        h.run(12.5);
        expect(seen, [(10000, 'output'), (50000, '')]);
        expect(rows(h, 'output', ['state', 'at_ms']), [
          ['stopped', 10000],
          ['reopened', 50000],
        ]);
        h.stop();
        h.drain();
      });
    });

    test('an output opened again at the look that found it gone is not a line', () {
      fakeAsync((async) {
        final h = Harness(async, script());
        final seen = watch(h);
        h.start();
        h.run(6);
        h.audio.stop();
        h.run(15);
        h.audio.devices = const [
          PlaybackDeviceInfo(id: 'dev-speakers', name: 'Speakers', isDefault: false),
          PlaybackDeviceInfo(id: 'dev-headset', name: 'Headset', isDefault: true),
        ];
        h.run(10);
        expect(rows(h, 'output', ['state', 'at_ms']), [
          ['stopped', 10000],
          ['reopened', 10000],
          ['moved', 25000],
          ['reopened', 25000],
        ]);
        expect(seen, isEmpty);
        h.stop();
        h.drain();
      });
    });
  });

  group('The recognizer\'s connection is down', () {
    test('a line once it has lasted a second, until the next connection is open; a shorter reconnect is none', () {
      fakeAsync((async) {
        final h = Harness(async, [Utterance('Good morning.', at: 4.0, seconds: 1.0)]);
        final seen = watch(h);
        h.recognizer.connectDelay = const Duration(milliseconds: 2500); // the first connection is slow to open
        h.start();
        h.run(0.9);
        expect(state(h), '');
        expect(h.session.recognizerConnecting, isTrue);
        h.run(0.1);
        expect(state(h), 'connecting');
        h.run(7);
        h.recognizer
          ..connectDelay = Duration.zero
          ..current.drop(); // at 8 s: the next one opens at once
        h.run(6);
        h.recognizer
          ..connectDelay = const Duration(milliseconds: 900)
          ..current.drop(); // at 14 s: the next one opens 0.9 s later
        h.run(6);
        h.recognizer
          ..connectDelay = Duration.zero
          ..failConnects = 3
          ..current.drop(); // at 20 s: tries fail at 20, 20.5 and 21.5 s; open at 23.5 s
        h.run(6);
        expect(rows(h, 'connection', ['state', 'at_ms']), [
          ['open', 2500],
          ['closed', 8000],
          ['open', 8000],
          ['closed', 14000],
          ['open', 14900],
          ['closed', 20000],
          ['failed', 20000],
          ['failed', 20500],
          ['failed', 21500],
          ['open', 23500],
        ]);
        expect(seen, [(1000, 'connecting'), (2500, ''), (21000, 'recognizer'), (23500, '')]);
        // Two closes 0.3 s apart, and Stop 0.2 s after the second: neither look is left waiting.
        h.run(3);
        h.recognizer.current.drop(); // at 29 s: the next one opens at once
        h.run(0.3);
        h.recognizer.current.drop();
        h.run(0.2);
        expect(h.memory.traces('connection').map((t) => (t['state'], t['at_ms'])).skip(10),
            [('closed', 29000), ('open', 29000), ('closed', 29300)]);
        h.stop();
        expect(async.pendingTimers, isEmpty);
        expect(seen, hasLength(4));
        h.drain();
      });
    });

    test('a failed first handshake changes the visible status as soon as the failure arrives', () {
      fakeAsync((async) {
        final h = Harness(async, []);
        final seen = watch(h);
        h.recognizer..connectDelay = const Duration(milliseconds: 1250)..failConnects = 1;
        h.start();
        h.run(1);
        expect((h.session.link.everOpened, h.session.link.hadConnectError), (false, false));
        h.run(0.25);
        expect((h.session.link.everOpened, h.session.link.hadConnectError, h.session.reconnects), (false, true, 0));
        expect(h.session.recognizerConnecting, isFalse);
        h.run(1.25);
        expect(h.session.link.everOpened, isTrue);
        expect(seen, [(1000, 'connecting'), (1250, 'recognizer'), (2500, '')]);
        h.stop();
        h.drain();
      });
    });
  });

  test('all three at once, and none after Stop', () {
    fakeAsync((async) {
      final h = Harness(async, script());
      final seen = watch(h);
      h.start();
      h.run(5.65);
      h.mic.away = true;
      h.audio
        ..stop()
        ..openResult = -3;
      h.recognizer
        ..failConnects = 1000
        ..current.drop();
      h.run(6);
      expect(state(h), 'microphone, output, recognizer');
      expect(seen.map((s) => s.$2), ['recognizer', 'microphone, recognizer', 'microphone, output, recognizer']);
      h.stop();
      expect(seen.last.$2, '', reason: 'the screen was told at Stop');
      expect(async.pendingTimers, isEmpty, reason: 'the look a second after a connection closed is not left waiting');
      h.drain();
    });
  });

  test('a connection that closes while Stop waits for the microphone starts no look', () {
    fakeAsync((async) {
      final h = Harness(async, script());
      final seen = watch(h);
      h.start();
      h.run(8);
      h.mic.stopDelay = const Duration(milliseconds: 300);
      var stopped = false;
      unawaited(h.session.stop().then((_) => stopped = true));
      h.run(0.1);
      h.recognizer
        ..failConnects = 1000
        ..current.drop();
      h.run(0.3);
      expect(stopped, isTrue);
      expect(async.pendingTimers, isEmpty, reason: 'no timer of the call is left after Stop');
      h.run(2);
      expect(seen, isEmpty);
      h.drain();
    });
  });

  group('Resume', () {
    test('stops the capture and opens it again now, with a row for the ask and one for the result', () {
      fakeAsync((async) {
        final h = Harness(async, script());
        final seen = watch(h);
        h.session.devices.resume(); // before Start: nothing to open again
        h.start();
        h.run(5.65);
        h.mic.away = true; // the system does not end the pause it began
        h.run(6.35);
        expect((h.mic.starts, h.mic.stops), (2, 1));
        h.session.devices.resume();
        async.flushMicrotasks();
        expect((h.mic.starts, h.mic.stops), (3, 2), reason: 'manual Resume also works during automatic backoff');
        expect(state(h), 'microphone', reason: 'open again, and no samples yet');
        h.run(2);
        h.mic.away = false;
        h.run(4);
        expect(rows(h, 'mic', ['state', 'tries', 'gap_ms', 'sample', 'at_ms']), [
          ['stalled', null, null, null, 8000],
          ['reopened', 1, null, null, 11000],
          ['resume_asked', null, null, null, 12000],
          ['reopened', 1, null, null, 12000],
          ['resumed', null, 8400, 89600, 14100],
        ]);
        expect(seen, [(8000, 'microphone'), (14100, '')]);
        // The sentences after it are heard where the recording goes on.
        expect(h.memory.recorded, h.mic.delivered * 2);
        h.stop();
        h.session.devices.resume(); // after Stop: nothing
        async.flushMicrotasks();
        expect((h.mic.starts, h.mic.stops), (3, 3));
        expect(h.memory.traces('mic'), hasLength(5));
        h.drain();
      });
    });

    test('a capture that does not open at Resume is a row, and is tried again every 5 s', () {
      fakeAsync((async) {
        final h = Harness(async, script());
        h.start();
        h.run(5.65);
        h.mic.away = true;
        h.run(4.35);
        h.mic
          ..away = false
          ..failStarts = 2;
        h.session.devices.resume();
        h.run(9.9);
        expect(h.mic.starts, 3, reason: 'Resume at 10 s and its retry at 15 s');
        expect(state(h), 'microphone');
        h.run(0.3);
        expect(rows(h, 'mic', ['state', 'tries', 'error', 'at_ms']), [
          ['stalled', null, null, 8000],
          ['resume_asked', null, null, 10000],
          ['reopen_failed', 1, contains('microphone busy'), 10000],
          ['reopened', 3, null, 20000],
          ['resumed', null, null, 20100],
        ]);
        expect(state(h), '');
        h.stop();
        h.drain();
      });
    });

    test('while a capture that ended waits for its next try: it is opened now, and that try is not made', () {
      fakeAsync((async) {
        final h = Harness(async, script());
        h.start();
        h.run(3.95);
        h.mic
          ..failStarts = 1
          ..end(); // the next try would be at 8.95 s
        h.run(2.05);
        h.session.devices.resume();
        h.run(6);
        expect(rows(h, 'mic', ['state', 'tries', 'at_ms']), [
          ['ended', null, 3950],
          ['reopen_failed', 1, 3950],
          ['resume_asked', null, 6000],
          ['reopened', 1, 6000],
          ['resumed', null, 6100],
        ]);
        expect(h.mic.starts, 3, reason: 'at Start, at 3.95 s and at Resume');
        h.stop();
        h.drain();
      });
    });

    test('pressed again while the capture is opening: one capture, and Stop meanwhile leaves nothing running', () {
      fakeAsync((async) {
        final h = Harness(async, script());
        h.start();
        h.run(5.65);
        h.mic
          ..away = true
          ..startDelay = const Duration(milliseconds: 300);
        h.run(4.35);
        h.session.devices.resume();
        h.run(0.1);
        h.session.devices.resume();
        h.run(0.1);
        h.session.devices.resume();
        h.run(1.8);
        expect((h.mic.starts, h.mic.stops), (2, 1));
        expect(rows(h, 'mic', ['state', 'tries', 'at_ms']), [
          ['stalled', null, 8000],
          ['resume_asked', null, 10000],
          ['resume_asked', null, 10100],
          ['resume_asked', null, 10200],
          ['reopened', 1, 10300],
        ]);
        h.session.devices.resume();
        h.run(0.1);
        h.stop(); // the capture asked for at 12 s is still opening
        expect(async.pendingTimers, isEmpty);
        expect((h.mic.starts, h.mic.stops), (3, 4), reason: 'the late open is stopped too');
        expect(h.memory.rows.last['type'], 'session_end');
        h.drain();
      });
    });
  });
}
