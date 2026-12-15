import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/audio/mic.dart';
import 'package:live_translator_2/audio/mixer.dart';
import 'package:live_translator_2/config/paths.dart';
import 'package:live_translator_2/config/settings.dart';
import 'package:live_translator_2/pipeline/clock.dart';
import 'package:live_translator_2/pipeline/devices.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/session.dart';
import 'package:live_translator_2/pipeline/speaker_id.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/pipeline/turns.dart';
import 'package:live_translator_2/pipeline/usage.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/store/journal.dart';
import 'package:live_translator_2/store/retention.dart';
import 'package:live_translator_2/ui/app.dart';
import 'package:live_translator_2/ui/controller.dart';
import 'package:local_audio_stream/local_audio_stream.dart';

import 'call_state_widget_test.dart' show TesterClock;
import 'fakes/harness.dart';

class _Writes extends FileOps {
  final flushes = <bool>[];
  @override
  void appendBytes(File file, int offset, List<int> bytes, {bool flush = true}) {
    flushes.add(flush);
    super.appendBytes(file, offset, bytes, flush: flush);
  }
}

class _Driver implements CaptureStreamBackend {
  int dropped = 0;
  bool healthy = true;
  final packets = <Uint8List>[];
  @override
  Future<int> openCapture({int sampleRate = 16000, int bufferMs = 1000}) async => 7;
  @override
  int captureDroppedFrames(int handle) => dropped;
  @override
  bool isCaptureHealthy(int handle) => healthy;
  @override
  Uint8List readCapture(int handle) {
    if (packets.isNotEmpty) return packets.removeAt(0);
    if (!healthy) throw StateError('unplugged');
    return Uint8List(0);
  }
  @override
  void closeCapture(int handle) {}
}

class _PendingVoice implements SpeakerEmbedder {
  final cue = Completer<SpeakerCue?>();
  @override
  Future<SpeakerCue?> extract(Uint8List pcm16k) => cue.future;
}

// The worker must reopen this path on its own isolate. Walking this object on the caller is an error.
class _PathOnly implements Directory {
  _PathOnly(this.path);
  @override
  final String path;
  @override
  dynamic noSuchMethod(Invocation invocation) => throw StateError('Unexpected directory access on the caller');
}

Directory _temp() {
  final dir = Directory.systemTemp.createTempSync('lt2_hardening_');
  addTearDown(() => dir.deleteSync(recursive: true));
  return dir;
}

void main() {
  test('translations force a disk checkpoint before speech finishes', () {
    final ops = _Writes(), journal = FileJournal(_temp(), 'session_test', ops: ops);
    journal.append({'type': 'sentence_update', 'id': 's1', 'first_text_ms': 9});
    journal.append({'type': 'sentence_update', 'id': 's1', 'translated_text': '你好'});
    expect(ops.flushes, [false, true]);
    journal.finish();
  });

  test('retention worker protects the active recording and clips even at zero budget', () async {
    final dir = _temp();
    final clips = Directory(joinPath(dir.path, 'session_live_audio'))..createSync();
    File(joinPath(dir.path, 'session_live.wav')).writeAsBytesSync(Uint8List(3));
    File(joinPath(clips.path, 'clip.wav')).writeAsBytesSync(Uint8List(5));
    File(joinPath(dir.path, 'session_old.wav')).writeAsBytesSync(Uint8List(7));
    final pathOnly = _PathOnly(dir.path);
    await IOOverrides.runZoned(() async {
      expect(await recordingBytesAsync(pathOnly), 15);
      await pruneRecordingsAsync(pathOnly, maxBytes: 0, activeSessionId: 'session_live');
    }, createDirectory: (_) => throw StateError('Directory opened on the UI isolate'));
    expect(await recordingBytesAsync(dir), 8);
    await pruneRecordingsAsync(dir, maxBytes: 0);
    expect(await recordingBytesAsync(dir), 0);
  });

  testWidgets('USB notice dismisses, REC follows capture and partials update only the transcript', (t) async {
    final dir = _temp(), clock = TesterClock(t);
    final drop = File(joinPath(dir.path, 'drop'))..writeAsStringSync('{"dashscope_api_key":"fixture"}');
    final c = AppController(paths: AppPaths.inFolder(dir, Directory(joinPath(dir.path, 'out')), droppedKeys: drop),
        clock: clock, backend: FakeAudio(clock), ops: FileOps(), mic: (_) => FakeMic(),
        stages: (_, _) => (recognizer: FakeRecognizer([]), translator: FakeTranslator(), voice: FakeVoice(),
            prices: const StagePrices(), setup: const <String, Object?>{}, close: () {}));
    addTearDown(c.dispose);
    c.saveSettings(c.settings.copyWith(saveSourceAudio: true, transcriptViewMode: TranscriptViewMode.speakers));
    await t.pumpWidget(LiveTranslatorApp(controller: c));
    final notice = find.text('Imported provider keys from USB file.');
    expect(notice, findsOneWidget);
    await t.tap(find.byTooltip('Dismiss notice'));
    await t.pump();
    expect(notice, findsNothing);
    expect(c.infoNotice, isNull);
    expect(find.text('REC'), findsNothing);
    unawaited(c.start());
    await t.pump();
    await t.pump(const Duration(milliseconds: 200));
    expect(find.text('REC'), findsOneWidget);
    expect(find.byTooltip('Recording microphone audio locally'), findsOneWidget);
    expect(find.bySemanticsLabel('Recording microphone audio'), findsOneWidget);
    var chrome = 0, transcript = 0;
    c.addListener(() => chrome++);
    c.transcriptUpdates.addListener(() => transcript++);
    final bar = t.widget<AppBar>(find.byType(AppBar));
    c.session!.book.setPartial('Partial words', startSample: 0);
    c.session!.changed();
    await t.pump();
    expect((chrome, transcript), (0, 1));
    expect(t.widget<AppBar>(find.byType(AppBar)), same(bar));
    expect(find.textContaining('Partial words', findRichText: true), findsWidgets);
    c.session!.stopRecording();
    await t.pump();
    expect(find.text('REC'), findsNothing);
    expect((chrome, transcript), (1, 2));
    unawaited(c.stop());
    await t.pump();
    await t.pump(const Duration(seconds: 3));
    await t.pumpWidget(const SizedBox());
  });

  test('capture drains complete and partial frames before reporting device loss', () {
    fakeAsync((a) {
      final driver = _Driver(), events = <String>[];
      final mic = NativeCaptureMic(backend: driver);
      unawaited(mic.start().then((stream) => stream.listen((f) => events.add('pcm ${f.length}'),
          onError: (Object _) => events.add('error'), onDone: () => events.add('done'))));
      a.flushMicrotasks();
      driver.packets.add(Uint8List(100));
      a.elapse(const Duration(milliseconds: 20));
      driver.healthy = false;
      driver.packets.addAll([Uint8List(2560), Uint8List(2560)]);
      a.elapse(const Duration(milliseconds: 20));
      expect(events, ['pcm 2560', 'pcm 2560', 'pcm 2560', 'error', 'done']);
    });
  });

  test('DeviceWatch records only new capture losses, once per counter change', () {
    fakeAsync((a) {
      final driver = _Driver(), clock = FakeClock(a), journal = MemoryJournal();
      final watch = DeviceWatch(clock, SampleClock(clock), NativeCaptureMic(backend: driver), Object(),
          const Duration(seconds: 1), onAudio: (_) {},
          trace: (name, fields) => journal.append({'type': 'trace', 'event': name, ...fields}));
      unawaited(watch.start());
      a.flushMicrotasks();
      driver.dropped = 32;
      a.elapse(const Duration(milliseconds: 60));
      driver.dropped = 47;
      a.elapse(const Duration(milliseconds: 20));
      unawaited(watch.stop());
      a.flushMicrotasks();
      final rows = journal.record.traces.where((t) => t['event'] == 'capture_overflow');
      expect(rows.map((t) => t['dropped_frames']), [32, 15]);
    });
  });

  test('hardware form factor overrides a misleading name in both directions', () {
    fakeAsync((a) {
      final audio = FakeAudio(FakeClock(a)), mixer = MixerSink(backend: audio, followDefault: true);
      for (final (name, headset, speaker) in [
        ('Speakers (Arctis 7 Game)', true, false), ('Bluetooth headset', false, true), ('Speakers', null, true),
      ]) {
        mixer.externalHeadsetConnected = headset == null ? null : !headset;
        audio.devices = [PlaybackDeviceInfo(id: 'a', name: name, isDefault: true, isHeadset: headset)];
        expect(mixer.fellBackToSpeaker, speaker);
      }
    });
  });

  for (final (system, ms) in [(true, 100), (true, 150), (false, 0)]) {
    test('Stop bounds an outstanding speaker check on system clock=$system at $ms ms', () {
      fakeAsync((a) {
        final Clock clock = system ? SystemClock() : FakeClock(a);
        final job = _PendingVoice(), journal = MemoryJournal();
        final s = Session(clock: clock, mic: FakeMic(), recognizer: FakeRecognizer([]),
            translator: FakeTranslator(), voice: FakeVoice(), sink: MixerSink(backend: FakeAudio(clock)),
            journal: journal, speakerEmbedder: job);
        unawaited(s.start());
        a.flushMicrotasks();
        s.ring.add(MicFrame(Uint8List(32000), 0));
        final sentence = Sentence(id: 's1', lang: Lang.en, heard: 'Hello', startSample: 0,
            endSample: 16000, speechEndMs: 1000);
        s.book.place(sentence);
        journal.append({'type': 'sentence', 'id': sentence.id});
        s.identifySpeaker(sentence);
        a.flushMicrotasks();
        unawaited(s.stop());
        a.elapse(Duration.zero);
        expect(s.stopped, !system);
        if (system) {
          a.elapse(Duration(milliseconds: ms - 1));
          expect(s.stopped, isFalse);
          a.elapse(const Duration(milliseconds: 1));
          expect(s.stopped, ms == 150);
        }
        job.cue.complete(const SpeakerCue(embedding: [1, 0], voicedMs: 1000));
        a.flushMicrotasks();
        expect(s.stopped, isTrue);
        expect(journal.record.sentences.single['speaker_id'], ms == 100 ? 'spk_1' : null);
        expect(a.elapsed.inMilliseconds, ms);
      });
    });
  }
}
