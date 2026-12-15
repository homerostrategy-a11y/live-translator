import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/config/settings.dart';
import 'package:live_translator_2/pipeline/clock.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/turns.dart';
import 'package:local_audio_stream/local_audio_stream.dart';

import 'fakes/call_check.dart';
import 'fakes/call_plan.dart';
import 'fakes/hand_calls.dart';
import 'fakes/harness.dart';

/// The journal's rows of one trace, each as the values of [fields].
List<List<Object?>> rows(Harness h, String event, List<String> fields) =>
    [for (final t in h.memory.traces(event)) [for (final f in fields) t[f]]];

/// A sentence's times in the journal: when its speech ended, and how long its text and its voice took from there.
List<Object?> times(Harness h, String heard) {
  final r = h.record(heard);
  return [r['speech_end_mono_ms'], r['heard_final_ms'], r['first_audio_mixer_ms']];
}

void main() {
  group('The microphone', () {
    test('a live stream of zero PCM shows silenced, reopens with backoff, and clears on its first nonzero packet', () {
      fakeAsync((async) {
        final h = Harness(async, []);
        h.mic.silenced = true;
        h.start();
        h.run(3);
        expect(h.session.devices.micSilent, isFalse);
        h.run(0.1);
        expect(h.session.devices.micSilent, isTrue);
        expect(rows(h, 'mic', ['state', 'silent_ms']), [
          ['silenced', 3000], ['reopened', null],
        ]);
        h.run(4.9);
        expect(h.mic.starts, 2);
        h.run(0.1);
        expect(h.mic.starts, 3);
        h.mic.silenced = false;
        h.run(0.1);
        expect(h.session.devices.micSilent, isFalse);
        expect(rows(h, 'mic', ['state']).last, ['resumed']);
        h.stop();
        h.drain();
      });
    });

    test('a muted headset gets two reopens per silent stretch or manual Resume', () => fakeAsync((a) {
      final h = Harness(a, []);
      h.mic.silenced = true;
      h.start();
      h.run(60);
      expect(h.mic.starts, 3);
      expect(h.session.devices.micSilent, isTrue);
      h.mic.silenced = false;
      h.run(.1);
      expect(h.session.devices.micSilent, isFalse);
      h.mic.silenced = true;
      h.run(20);
      expect(h.mic.starts, 5);
      h.session.devices.resume();
      h.run(.1);
      expect(h.mic.starts, 6);
      h.run(20);
      expect(h.mic.starts, 8);
      expect(h.session.devices.micSilent, isTrue);
      h.stop();
      h.drain();
    }));

    test('away for 30 s (a phone call): rows when noticed and when back, and every sentence keeps its times', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('Good morning.', at: 1.0, seconds: 1.0),
          Utterance('你好，很高兴见到你。', at: 4.0, seconds: 1.6), // its last sample is the last before the gap
          Utterance('See you at ten.', at: 8.0, seconds: 1.0), // 2.4 s of audio after it is back
        ]);
        h.start();
        h.run(5.65);
        h.mic
          ..away = true
          ..report('pause');
        h.run(30);
        h.mic
          ..away = false
          ..report('record');
        h.run(8.35);
        h.stop();

        // The second sentence ended 5.6 s into the call; its final needed 0.5 s more audio, which came 30 s later.
        expect(times(h, 'Good morning.'), [2000, 500, 1200]);
        expect(times(h, '你好，很高兴见到你。'), [5600, 30500, 31200]);
        expect(times(h, 'See you at ten.'), [39000, 500, 1200]);
        expect(h.sentences.map((s) => s.state), everyElement(SentenceState.played));

        expect(rows(h, 'mic', ['report', 'state', 'silent_ms', 'gap_ms', 'sample', 'at_ms']), [
          ['pause', null, null, null, null, 5650],
          [null, 'stalled', 2400, null, null, 8000],
          for (final at in [11000, 16000, 21000, 26000, 31000])
            [null, 'reopened', null, null, null, at],
          ['record', null, null, null, null, 35650],
          [null, 'resumed', null, 30000, 89600, 35700],
        ]);

        // The recording has no samples for the gap, and positions are positions in the recording.
        expect(h.mic.delivered, 14 * micSampleRate, reason: '14 s of audio in a call of 44 s');
        expect(h.memory.recorded, h.mic.delivered * 2);
        expect([for (final r in h.records) (r['start_sample'], r['end_sample'])],
            [(16000, 32000), (64000, 89600), (128000, 144000)]);
        expect(h.memory.rows.last['type'], 'session_end');
        h.drain();
      });
    });

    test('the voice heard back before the microphone went is still the app\'s own voice when its text comes after', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('Meet me in Bolton.', at: 1.0, seconds: 1.5),
          Utterance('在博尔顿见我。', at: 3.8, seconds: 0.6), // the earpiece, heard back while the voice sounds
          Utterance('好的，几点？', at: 6.0, seconds: 1.0), // the partner, once the microphone is back
        ]);
        h.translator.answers['Meet me in Bolton.'] = '在博尔顿见我。';
        h.start();
        h.run(4.45); // the echo's audio is in; its text needs 0.5 s more audio
        h.mic.away = true;
        h.run(30);
        h.mic.away = false;
        h.run(10);
        h.stop();

        expect(h.audio.endsAt[0], 4300, reason: 'the voice left the output 4.3 s into the call');
        expect(h.sentences.map((s) => s.heard), ['Meet me in Bolton.', '好的，几点？']);
        final ignored = h.memory.traces('ignored').single;
        expect([ignored['reason'], ignored['heard_text'], ignored['echo_of'], ignored['at_ms']],
            ['echo', '在博尔顿见我。', 's1', 34900]);
        expect(h.voicesIn(Lang.en), [FakeTranslator.marked('好的，几点？', Lang.en)]);
        h.drain();
      });
    });

    test('a capture that ends, or gives an error, is opened again at once, and the positions go on', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('The first sentence.', at: 1.0, seconds: 1.0),
          Utterance('The second sentence.', at: 4.0, seconds: 1.0),
          Utterance('The third sentence.', at: 8.0, seconds: 1.0),
        ]);
        h.start();
        h.run(3.05);
        h.mic.end();
        h.run(3.5);
        h.mic.fail(StateError('device error (fake)'));
        h.run(6);
        h.stop();

        expect(h.sentences.map((s) => (s.heard, s.state)), [
          ('The first sentence.', SentenceState.played),
          ('The second sentence.', SentenceState.played),
          ('The third sentence.', SentenceState.played),
        ]);
        expect(rows(h, 'mic', ['state', 'tries', 'error', 'at_ms']), [
          ['ended', null, null, 3050],
          ['reopened', 1, null, 3050],
          ['error', null, contains('device error'), 6550],
          ['reopened', 1, null, 6550],
        ]);
        expect([h.mic.starts, h.mic.stops], [3, 3], reason: 'each capture is stopped before the next, and at Stop');
        expect([for (final r in h.records) (r['start_sample'], r['end_sample'])],
            [(16000, 32000), (64000, 80000), (128000, 144000)]);
        // Each reopening cost 50 ms of capture, too little to be a gap.
        expect([for (final r in h.records) r['speech_end_mono_ms']], [2000, 5050, 9050]);
        expect(h.memory.recorded, h.mic.delivered * 2);
        h.drain();
      });
    });

    test('a capture that cannot open again is tried every 5 s, with a row when it is back and the gap it left', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('Before the fault.', at: 1.0, seconds: 1.0),
          Utterance('After the fault.', at: 4.0, seconds: 1.0),
        ]);
        h.start();
        h.run(3.95);
        h.mic
          ..failStarts = 3
          ..end();
        h.run(14.9);
        expect(h.mic.starts, 4, reason: 'tried at 3.95, 8.95 and 13.95 s');
        h.run(6.15);
        h.stop();

        // Opened at 18.95 s, its first frame at 19.05 s: the capture was not silent for 2 s, so no row says stalled.
        expect(rows(h, 'mic', ['state', 'tries', 'error', 'gap_ms', 'sample', 'at_ms']), [
          ['ended', null, null, null, null, 3950],
          ['reopen_failed', 1, contains('microphone busy'), null, null, 3950],
          ['reopened', 4, null, null, null, 18950],
          ['resumed', null, null, 15050, 62400, 19050],
        ]);
        expect(times(h, 'Before the fault.'), [2000, 500, 1200]);
        expect(times(h, 'After the fault.'), [20050, 500, 1200]);
        expect(h.record('After the fault.')['start_sample'], 64000);
        h.drain();
      });
    });

    test('a capture that ends before it gave any audio is opened again after 5 s, not at once', () {
      fakeAsync((async) {
        final h = Harness(async, [Utterance('Good morning.', at: 1.0, seconds: 1.0)]);
        h.start();
        h.mic.end();
        h.run(5.05);
        h.mic.end(); // the second capture ends before its first frame as well
        h.run(10);
        h.stop();

        expect(rows(h, 'mic', ['state', 'tries', 'at_ms']), [
          ['ended', null, 0],
          ['reopened', 1, 5000],
          ['ended', null, 5050],
          ['reopened', 1, 10050],
        ]);
        expect(h.mic.starts, 3);
        expect(times(h, 'Good morning.'), [12050, 500, 1200], reason: 'the recording begins 10.05 s into the call');
        h.drain();
      });
    });

    test('a microphone silent from the start reports a stall at 2 s and reopens at 5 s', () {
      fakeAsync((async) {
        final h = Harness(async, [Utterance('Good morning.', at: 1.0, seconds: 1.0)]);
        h.mic.away = true;
        h.start();
        h.run(4.999);
        expect(h.mic.starts, 1);
        h.run(0.001);
        h.mic.away = false;
        h.run(6);
        h.stop();

        expect(rows(h, 'mic', ['state', 'silent_ms', 'gap_ms', 'sample', 'at_ms']), [
          ['stalled', 2000, null, null, 2000],
          ['reopened', null, null, null, 5000],
          ['resumed', null, 5000, 0, 5100],
        ]);
        expect(times(h, 'Good morning.'), [7000, 500, 1200]);
        h.drain();
      });
    });

    test('Stop while a capture is still being tried: the call ends and nothing is left running', () {
      fakeAsync((async) {
        final h = Harness(async, [Utterance('Before the fault.', at: 1.0, seconds: 1.0)]);
        h.start();
        h.run(3.05);
        h.mic
          ..failStarts = 1000
          ..end();
        h.run(7);
        h.stop();
        expect(async.pendingTimers, isEmpty, reason: 'the next try is not left waiting');
        expect(h.memory.rows.last['type'], 'session_end');
        h.drain();
        expect(h.mic.starts, 3, reason: 'tried at 3.05 and 8.05 s, and never after Stop');
        expect(h.sentence('Before the fault.').state, SentenceState.played);
      });
    });
  });

  group('The output', () {
    test('a healthy route change keeps the active sentence and immediately guards a transition to speaker', () {
      fakeAsync((async) {
        final h = Harness(async, [Utterance('Keep talking.', at: 1, seconds: 1)]);
        h.voice.fixedMs['【中】Keep talking.'] = 4000;
        h.sink.externalHeadsetConnected = true;
        h.start();
        h.run(4);
        final generation = h.sink.output;
        expect(h.sink.queuedMs(Lang.zh), greaterThan(0));
        h.audio.reroutes++;
        h.run(0.2);
        expect(h.session.autoEchoGuardActive, isFalse);
        h.sink.externalHeadsetConnected = false;
        expect(h.session.autoEchoGuardActive, isTrue);
        expect(h.sink.output, generation);
        h.run(6);
        expect(h.sentence('Keep talking.').state, SentenceState.played);
        expect([h.audio.opens, h.audio.closes], [1, 0]);
        h.stop();
        h.drain();
      });
    });
    test('of a chosen device, away for 40 s (earbuds): rows, text only by the rules meanwhile, sound again after', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('Number one.', at: 1.0, seconds: 0.8),
          Utterance('Number two.', at: 7.0, seconds: 0.8), // sounding when the earbuds go
          Utterance('Number three.', at: 14.0, seconds: 0.8), // these three are voiced while there is no output
          Utterance('Number four.', at: 18.0, seconds: 0.8),
          Utterance('Number five.', at: 22.0, seconds: 0.8),
          Utterance('Number six.', at: 55.0, seconds: 0.8),
        ]);
        for (final t in ['one', 'two', 'three', 'four', 'five', 'six']) {
          h.voice.fixedMs['【中】Number $t.'] = 3000;
        }
        h.sink.open(deviceId: 'dev-headset');
        h.start();
        h.run(9.5);
        h.audio
          ..stop()
          ..openResult = -3;
        h.run(40);
        final before = h.audio.pushedMs[0];
        h.audio.openResult = 3;
        h.run(12.5);
        h.stop();

        expect(rows(h, 'output', ['state', 'away_ms', 'at_ms']), [
          ['stopped', null, 10000],
          ['reopened', 40000, 50000],
        ]);
        expect(h.sentences.map((s) => (s.heard, s.state, s.reason)), [
          ('Number one.', SentenceState.played, null),
          ('Number two.', SentenceState.textOnly, 'output_lost'),
          ('Number three.', SentenceState.textOnly, 'backlog'),
          ('Number four.', SentenceState.played, null),
          ('Number five.', SentenceState.played, null),
          ('Number six.', SentenceState.played, null),
        ]);
        expect(h.audio.pushedMs[0] - before, 9000, reason: 'four, five and six sounded whole once the output was back');
        expect(h.audio.openedDevice, 'dev-headset');
        expect(h.record('Number three.')['first_audio_mixer_ms'], isNull, reason: 'it never reached an output');
        expect(h.record('Number four.')['first_audio_mixer_ms'], inInclusiveRange(31200, 31300));
        final end = h.memory.rows.last;
        expect([end['voices_dropped_for_backlog'], end['max_voice_backlog_ms']], [1, 6000]);
        h.drain();
      });
    });

    test('of the system default: stopped, or the default moved to another device, it is opened again at the next check',
        () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('Number one.', at: 1.0, seconds: 0.8),
          Utterance('Number two.', at: 11.0, seconds: 0.8),
          Utterance('Number three.', at: 26.0, seconds: 0.8),
        ]);
        h.start();
        h.run(6);
        h.audio.stop();
        h.run(15);
        h.audio.devices = const [
          PlaybackDeviceInfo(id: 'dev-speakers', name: 'Speakers', isDefault: false),
          PlaybackDeviceInfo(id: 'dev-headset', name: 'Headset', isDefault: true),
        ];
        h.run(15);
        h.stop();

        expect(rows(h, 'output', ['state', 'away_ms', 'at_ms']), [
          ['stopped', null, 10000],
          ['reopened', 0, 10000],
          ['moved', null, 25000],
          ['reopened', 0, 25000],
        ]);
        expect(h.sentences.map((s) => s.state), everyElement(SentenceState.played));
        expect([h.audio.opens, h.audio.openedDevice], [3, null], reason: 'opened on the system default each time');
        h.drain();
      });
    });

    test('opened again under a sentence that is sounding: that sentence ends there, text only', () {
      fakeAsync((async) {
        final h = Harness(async, [
          Utterance('Number one.', at: 1.0, seconds: 0.8),
          Utterance('Number two.', at: 7.0, seconds: 0.8), // its voice sounds from 9 s to 12 s
          Utterance('Number three.', at: 13.0, seconds: 0.8),
        ]);
        h.voice.fixedMs['【中】Number two.'] = 3000;
        h.start();
        h.run(9.5);
        h.audio.devices = const [
          PlaybackDeviceInfo(id: 'dev-speakers', name: 'Speakers', isDefault: false),
          PlaybackDeviceInfo(id: 'dev-headset', name: 'Headset', isDefault: true),
        ];
        h.run(0.65);
        // The check at 10 s opened the output on the new default; what the old one still held of the voice is gone.
        expect(rows(h, 'output', ['state', 'away_ms', 'at_ms']), [
          ['moved', null, 10000],
          ['reopened', 0, 10000],
        ]);
        expect((h.sentence('Number two.').state, h.sentence('Number two.').reason),
            (SentenceState.textOnly, 'output_lost'), reason: 'a voice with a hole in it is not marked played');
        final pushed = h.audio.pushedMs[0];
        h.run(2.35);
        expect(h.audio.pushedMs[0], pushed, reason: 'the rest of that voice does not go to the new output');
        h.run(7.5);
        h.stop();
        expect(h.sentences.map((s) => (s.heard, s.state, s.reason)), [
          ('Number one.', SentenceState.played, null),
          ('Number two.', SentenceState.textOnly, 'output_lost'),
          ('Number three.', SentenceState.played, null),
        ]);
        expect(h.audio.pushedMs[0] - pushed, 960, reason: 'the next sentence sounds whole on the new output');
        h.drain();
      });
    });

    test('a fully refused sentence has no first mixer audio and ends as text only', () {
      fakeAsync((async) {
        final h = Harness(async, [Utterance('Number one.', at: 1.0, seconds: 0.8)]);
        h.audio.refusePushes = true;
        h.start();
        h.run(8);
        h.stop();
        expect(h.sink.refusedPushes, 5, reason: '840 ms of voice in pieces of 200 ms');
        expect(h.memory.rows.last['refused_pushes'], 5);
        expect(h.memory.rows.where((row) => row.containsKey('first_audio_mixer_ms')), isEmpty);
        expect((h.sentences.single.state, h.sentences.single.reason), (SentenceState.textOnly, 'no_audio'));
        h.drain();
      });
    });

    const androidDefault = PlaybackDeviceInfo(id: '0', name: 'Default Playback Device', isDefault: false);
    const combined = PlaybackDeviceInfo(id: 'realtek', name: 'Speakers/Headphones (Realtek)', isDefault: true);
    const singularCombo = PlaybackDeviceInfo(
      id: 'realtek', name: 'Speaker/Headphone (Realtek High Definition Audio(SST))', isDefault: true,
    );
    const realtekUsb = PlaybackDeviceInfo(id: 'realtek-usb', name: 'Speakers (Realtek USB Audio)', isDefault: true);
    const realtekPhones = PlaybackDeviceInfo(
      id: 'front-jack', name: 'Headphones (Realtek USB Audio)', isDefault: true,
    );
    const greekPhones = PlaybackDeviceInfo(
      id: 'headphones', name: 'Ακουστικά (Realtek(R) Audio)', isDefault: true,
    );
    const headset = PlaybackDeviceInfo(id: 'bt', name: 'Bluetooth Headset', isDefault: true);
    const logitech = PlaybackDeviceInfo(id: 'usb', name: 'Speakers (Logitech USB Headset)', isDefault: true);
    const usbAudio = PlaybackDeviceInfo(id: 'usb', name: 'Speakers (USB Audio Device)', isDefault: true);
    const speakers = PlaybackDeviceInfo(id: 'internal', name: 'Built-in Speakers', isDefault: true);
    for (final (route, devices, deviceId, hasHeadset, expected) in const [
      ('Android earbuds disconnect', [androidDefault], '', false, AudioRoutingMode.speakerEchoGuard),
      ('Android earbuds connect mid-conversation', [androidDefault], '', true, AudioRoutingMode.headsetFullDuplex),
      ('Android route unknown', [androidDefault], '', null, AudioRoutingMode.speakerEchoGuard),
      ('empty device list', <PlaybackDeviceInfo>[], '', null, AudioRoutingMode.speakerEchoGuard),
      ('pinned output', <PlaybackDeviceInfo>[], 'chosen', null, AudioRoutingMode.headsetFullDuplex),
      ('Windows combined speakers and headphones', [combined], '', null, AudioRoutingMode.speakerEchoGuard),
      ('Windows singular Speaker/Headphone', [singularCombo], '', null, AudioRoutingMode.speakerEchoGuard),
      ('Windows Realtek USB speakers', [realtekUsb], '', null, AudioRoutingMode.speakerEchoGuard),
      ('Windows Realtek USB headphones', [realtekPhones], '', null, AudioRoutingMode.headsetFullDuplex),
      ('Windows Greek Realtek headphones', [greekPhones], '', null, AudioRoutingMode.headsetFullDuplex),
      ('Windows built-in speakers', [speakers], '', null, AudioRoutingMode.speakerEchoGuard),
      ('Windows Logitech USB headset', [logitech], '', null, AudioRoutingMode.headsetFullDuplex),
      ('Windows USB Audio Device', [usbAudio], '', null, AudioRoutingMode.headsetFullDuplex),
      ('Bluetooth headset', [headset], '', null, AudioRoutingMode.headsetFullDuplex),
    ]) {
      test('$route selects ${expected.name} after the lost output reopens', () {
        fakeAsync((async) {
          final h = Harness(async, []);
          h.audio.devices = devices;
          h.sink.open(deviceId: deviceId);
          if (hasHeadset != null) h.sink.externalHeadsetConnected = !hasHeadset;
          h.start();
          h.audio
            ..stop()
            ..openResult = -3;
          h.run(5);
          expect(h.session.autoEchoGuardActive, isFalse);
          h.sink.externalHeadsetConnected = hasHeadset;
          h.audio.openResult = 3;
          h.run(5);
          expect(rows(h, 'output', ['state']), [['stopped'], ['reopened']]);
          expect(h.session.audioMode, expected);
          expect(h.session.autoEchoGuardActive, expected == AudioRoutingMode.speakerEchoGuard);
          h.stop();
          h.drain();
        });
      });
    }

    test('Android switching from Speaker to connected earbuds keeps full duplex after the reroute', () {
      fakeAsync((async) {
        final h = Harness(async, []);
        h.audio.devices = const [androidDefault];
        h.sink.externalHeadsetConnected = true;
        h.start();
        h.session.setAudioMode(AudioRoutingMode.speakerEchoGuard);
        h.session.setAudioMode(AudioRoutingMode.headsetFullDuplex);
        h.audio.stop();
        h.run(5);
        expect(rows(h, 'output', ['state']), [['stopped'], ['reopened']]);
        expect(h.session.audioMode, AudioRoutingMode.headsetFullDuplex);
        expect(h.session.autoEchoGuardActive, isFalse);
        h.stop();
        h.drain();
      });
    });
  });

  group('Through the real adapters, in calls written by hand', () {
    List<List<Object?>> traces(CallRun run, String event, List<String> fields) =>
        [for (final t in run.room.journal.traces(event)) [for (final f in fields) t[f]]];
    List<Map<String, Object?>> cards(CallRun run) => run.room.journal.record.sentences;

    const model = 'qwen3-asr-flash-realtime'; // the task protocol's run: tool_task_calls_test.dart (P1b-5)
    for (final c in deviceCalls) {
      test('$model: ${c.name}', () => c.run(null));
    }

    test('earbuds that drop under a voice and stay away, then a system default that moves under another', () {
      final run = runPlan(CallPlan.scripted()
        ..say(1000, 'We need the price today.', Lang.en) // its voice sounds from 3.8 s
        ..say(12000, 'Thank you very much.', Lang.en) // voiced while there is no output
        ..say(23000, 'Send the invoice with the contract to our office this weekend.', Lang.en)
        ..outputFaults.addAll(const [OutputFault(4500, awayMs: 9000), OutputFault(29000, moved: true)])
        ..stopAtMs = 40000);

      expect(run.violations, isEmpty);
      expect(traces(run, 'output', ['state', 'away_ms', 'at_ms']), [
        ['stopped', null, 5000],
        ['reopened', 10000, 15000],
        ['moved', null, 30000],
        ['reopened', 0, 30000],
      ]);
      expect([for (final s in cards(run)) (s['heard_text'], s['state'], s['reason'])], [
        ('We need the price today.', 'text_only', 'output_lost'),
        ('Thank you very much.', 'played', null),
        ('Send the invoice with the contract to our office this weekend.', 'text_only', 'output_lost'),
      ]);
      final waited = cards(run)[1];
      final firstAudio = (waited['speech_end_mono_ms'] as int) + (waited['first_audio_mixer_ms'] as int);
      expect(firstAudio, inInclusiveRange(15000, 15100),
          reason: 'it waited whole and sounded as soon as there was an output again');
      expect(run.room.audio.asked.toSet(), hasLength(1),
          reason: 'each time the same output, with the ears as they were');
    });
  });

  test('the sample clock: a sample captured before a gap keeps its time', () {
    fakeAsync((async) {
      final clock = FakeClock(async);
      final samples = SampleClock(clock);
      void capture(int frames) {
        for (var i = 0; i < frames; i++) {
          async.elapse(const Duration(milliseconds: 100));
          samples.advance(1600);
        }
      }

      capture(50);
      expect(samples.msOfSample(64000), 4000);
      async.elapse(const Duration(seconds: 30)); // a phone call
      capture(10);
      expect(samples.samples, 96000, reason: 'the gap has no samples');
      expect(samples.msOfSample(64000), 4000, reason: 'captured 4 s into the call, whatever came later');
      expect(samples.msOfSample(88000), 35500, reason: 'after the gap: counted back from the newest frame');
    });
  });

  test('the sample clock: only a frame 0.5 s or more late is a gap; speech that ends at a gap ended before it', () {
    fakeAsync((async) {
      final samples = SampleClock(FakeClock(async));
      void frame({int lateMs = 0}) {
        async.elapse(Duration(milliseconds: 100 + lateMs));
        samples.advance(1600);
      }

      for (var i = 0; i < 10; i++) {
        frame();
      }
      frame(lateMs: 400); // a hiccup in delivery
      expect(samples.gapBefore, 0);
      expect(samples.msOfSample(16000), 1400, reason: 'counted back from the newest frame, the hiccup included');
      frame(lateMs: 500);
      expect(samples.gapBefore, 500);
      expect([samples.msOfSample(17600), samples.msOfSample(17600, end: true)], [2000, 1500],
          reason: 'the first sample after the gap, and the end of what was said before it');
      frame();
      expect(samples.gapBefore, 0);
      frame(lateMs: 9900);
      expect(samples.gapBefore, 9900);
      expect([
        samples.msOfSample(16000),
        samples.msOfSample(19200),
        samples.msOfSample(20800, end: true),
        samples.msOfSample(20800),
      ], [1400, 2100, 2200, 12100], reason: 'each stretch of capture keeps its own times');

      // Only the last 64 gaps are kept: after 100 more the oldest samples are counted from the oldest kept one.
      for (var i = 0; i < 100; i++) {
        frame(lateMs: 900);
      }
      final now = async.elapsed.inMilliseconds;
      expect([samples.msOfSample(samples.samples - 1600), samples.msOfSample(samples.samples - 3200)],
          [now - 100, now - 1100], reason: 'the newest two frames, a gap between them');
      expect(samples.msOfSample(16000), greaterThan(1400));
    });
  });
}
