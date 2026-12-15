import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/store/export.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/store/history.dart';
import 'package:live_translator_2/store/journal.dart';

import '../tool/replay_engine.dart' show readRecording;
import 'fakes/harness.dart';
import 'fakes/json_map.dart';
import 'fakes/scripted_file_ops.dart';

/// File operations whose first [busyAttempts] attempts meet a locked file; pauses are recorded.
FileOps busyOps(List<Duration> pauses, {int busyAttempts = 0}) => ScriptedFileOps(
      pause: pauses.add,
      beforeAttempt: (n) {
        if (n <= busyAttempts) throw const FileSystemException('locked by another process (fake)');
      },
    );

List<String> lines(File f) => f.readAsLinesSync();

/// File operations whose delete of a path ending in [held] fails, as for a file another program holds open.
class _HeldOps extends FileOps {
  _HeldOps(this.held) : super(pause: (_) {});

  String? held;

  @override
  void delete(FileSystemEntity entity) {
    if (held != null && entity.path.endsWith(held!)) {
      throw FileSystemException('held by another program (fake)', entity.path);
    }
    super.delete(entity);
  }
}

/// File operations whose next append, once [cut] is set, writes only that many bytes of its text and fails: a disk
/// that fills in the middle of a batch.
class _CutOps extends FileOps {
  _CutOps({void Function(Duration)? pause}) : super(pause: pause ?? (_) {});

  int? cut;
  final flushes = <bool>[];

  @override
  void appendBytes(File file, int offset, List<int> bytes, {bool flush = true}) {
    flushes.add(flush);
    final at = cut;
    if (at == null) return super.appendBytes(file, offset, bytes, flush: flush);
    if (file.lengthSync() > offset) throw const FileSystemException('disk still full');
    file.writeAsBytesSync(bytes.sublist(0, at), mode: FileMode.append, flush: true);
    throw const FileSystemException('disk full (fake)');
  }
}

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('lt2_store_'));
  tearDown(() => FileOps().delete(dir));

  group('Atomic file writes', () {
    test('replace an existing file and leave no temporary file behind', () {
      final f = File(joinPath(dir.path, 'history.json'))..writeAsStringSync('old');
      FileOps().writeTextAtomic(f, 'new');
      expect(f.readAsStringSync(), 'new');
      expect(dir.listSync().map((e) => e.uri.pathSegments.last), ['history.json']);
    });

    test('a locked file is tried again after 80 and 250 ms', () {
      final pauses = <Duration>[];
      final f = File(joinPath(dir.path, 'a.json'));
      busyOps(pauses, busyAttempts: 2).writeTextAtomic(f, 'ok');
      expect(f.readAsStringSync(), 'ok');
      expect(pauses.map((d) => d.inMilliseconds), [80, 250]);
    });

    test('a file locked through all four attempts fails after pauses of 80, 250 and 600 ms', () {
      final pauses = <Duration>[];
      final f = File(joinPath(dir.path, 'a.json'));
      expect(() => busyOps(pauses, busyAttempts: 4).writeTextAtomic(f, 'x'), throwsA(isA<FileSystemException>()));
      expect(pauses.map((d) => d.inMilliseconds), [80, 250, 600]);
      expect(f.existsSync(), isFalse);
    });

    test('WAV files are mono PCM16 and read back', () {
      final pcm = Uint8List.fromList([1, 0, 255, 127, 0, 128]);
      final wav = wavBytes(pcm, 16000);
      expect(wav.length, 44 + 6);
      expect(ascii.decode(wav.sublist(0, 4)), 'RIFF');
      final back = readWav(wav)!;
      expect([back.sampleRate, back.pcm16], [16000, pcm]);
      expect(readWav(Uint8List(10)), isNull);
    });
  });

  group('The journal', () {
    test('keeps a line the busy file refused and writes it, in order, with the next one', () {
      var busy = true;
      final ops = ScriptedFileOps(
          pause: (_) {},
          beforeAttempt: (_) {
            if (busy) throw const FileSystemException('locked (fake)');
          });
      final j = FileJournal(dir, 'session_x', ops: ops);
      j.append({'type': 'session_start', 'n': 1});
      expect(j.file.existsSync(), isFalse);
      expect(j.lastError, contains('locked'));
      busy = false;
      j.append({'type': 'trace', 'n': 2});
      expect(lines(j.file).map((l) => l.isEmpty ? null : (jsonDecode(l) as JsonMap)['n']), [1, 2]);
      expect(j.lastError, isNull);
    });

    test('a live lock gets one attempt per append and one timer, then finish retries the remaining rows', () {
      fakeAsync((async) {
        final pauses = <Duration>[];
        var attempts = 0, shut = true;
        final ops = ScriptedFileOps(
            pause: pauses.add,
            beforeAttempt: (_) {
              attempts++;
              if (shut) throw const FileSystemException('disk full (fake)');
            });
        final j = FileJournal(dir, 'session_x', ops: ops);
        j.append({'type': 'session_start', 'n': 1});
        expect([attempts, pauses], [1, isEmpty]);
        j.append({'type': 'trace', 'n': 2});
        j.append({'type': 'trace', 'n': 3});
        expect([attempts, pauses.length, j.pendingLines], [3, 0, 3]);
        expect(async.nonPeriodicTimerCount, 1);

        shut = false;
        async.elapse(const Duration(milliseconds: 249));
        expect(j.pendingLines, 3);
        async.elapse(const Duration(milliseconds: 1));
        expect(lines(j.file).map((l) => (jsonDecode(l) as JsonMap)['n']), [1, 2, 3]);
        expect([attempts, pauses.length, j.pendingLines], [4, 0, 0]);
        shut = true;
        j.append({'type': 'session_end', 'n': 4});
        j.finish();
        expect(pauses.map((d) => d.inMilliseconds), [80, 250, 600]);
        expect([async.nonPeriodicTimerCount, j.pendingLines], [0, 1]);
        shut = false;
        j.finish();
        expect(lines(j.file).map((l) => (jsonDecode(l) as JsonMap)['n']), [1, 2, 3, 4]);
      });
    });

    test('live voice locks never sleep and the journal still records their outcome', () {
      final pauses = <Duration>[];
      var attempts = 0, shut = false;
      final ops = ScriptedFileOps(
          pause: pauses.add,
          beforeAttempt: (_) {
            attempts++;
            if (shut) throw const FileSystemException('audio folder refused (fake)');
          });
      final j = FileJournal(dir, 'session_x', ops: ops);
      String? voice(String name, {required bool refused}) {
        shut = refused;
        final path = j.saveWav(name, Uint8List(480), 24000);
        shut = false;
        j.append({'type': 'sentence_update', 'id': name, 'voice_wav': path});
        return path;
      }

      expect(voice('s1_voice', refused: true), isNull);
      expect([attempts, pauses.length], [2, 0]);
      expect(voice('s2_voice', refused: true), isNull);
      expect(voice('s3_voice', refused: true), isNull);
      expect([attempts, pauses.length, j.lastError], [6, 0, isNull],
          reason: 'one try each and no pause, lines written');
      expect(voice('s4_voice', refused: false), 'session_x_audio/s4_voice.wav');
      expect(j.audioError, isNull, reason: 'retry pending');
      expect(voice('s5_voice', refused: true), isNull);
      expect([attempts, pauses.length], [10, 0]);
      j.finish();
      expect(j.audioError, isNull);
    });

    test('a timed retry completes a partial UTF-8 checkpoint and finish syncs a trailing trace', () {
      fakeAsync((async) {
        final pauses = <Duration>[], ops = _CutOps(pause: pauses.add);
        final j = FileJournal(dir, 'session_timer', ops: ops);
        final rows = [
          {'type': 'session_start'}, {'type': 'trace', 'event': 'input'},
          {'type': 'sentence_update', 'id': 's1', 'state': 'played', 'text': '你好'},
          {'type': 'trace', 'event': 'later'}, {'type': 'sentence_update', 'id': 's2', 'first_text_ms': 12},
          {'type': 'session_end'}, {'type': 'trace', 'event': 'last'},
        ];
        j.append(rows[0]);
        j.append(rows[1]);
        ops.cut = utf8.encode(jsonEncode(rows[2]).split('你').first).length + 1;
        j.append(rows[2]);
        j.append(rows[3]);
        expect([j.pendingLines, pauses, async.nonPeriodicTimerCount], [2, isEmpty, 1]);
        ops.cut = null;
        async.elapse(const Duration(milliseconds: 250));
        expect(j.pendingLines, 0);
        expect(ops.flushes, [true, false, true, true, true]);
        for (final row in rows.skip(4)) { j.append(row); }
        j.finish();
        expect(ops.flushes.skip(5), [false, true, false, true]);
        expect([pauses, async.pendingTimers], [isEmpty, isEmpty]);
        expect(lines(j.file).map(jsonDecode), rows);
      });
    });

    test('is not finished while lines are pending: finish again writes them, and only then the export', () {
      var full = false;
      final ops = ScriptedFileOps(
          pause: (_) {},
          beforeAttempt: (_) {
            if (full) throw const FileSystemException('disk full (fake)');
          });
      final j = FileJournal(dir, 'session_x', ops: ops);
      j.append({'type': 'session_start', 'started_at': '2026-12-05T10:00:00.000', 'mode': 'test'});
      full = true;
      j.append({'type': 'sentence', 'id': 's1', 'turn_id': 't1', 'heard_text': 'The crates leave on Friday.'});
      j.append({'type': 'session_end', 'ended_at': '2026-12-05T10:01:00.000', 'duration_ms': 60000});
      j.finish();
      expect(j.pendingLines, 2);
      expect(j.lastError, contains('disk full'));
      expect(lines(j.file), hasLength(1));
      expect(File(joinPath(dir.path, 'session_x.md')).existsSync(), isFalse, reason: 'no export of half a call');

      full = false;
      j.finish();
      expect(j.pendingLines, 0);
      expect(j.lastError, isNull);
      final call = CallRecord.read(j.file);
      expect([call.sentences.single['id'], call.end?['duration_ms']], ['s1', 60000]);
      expect(File(joinPath(dir.path, 'session_x.md')).readAsStringSync(), contains('The crates leave on Friday.'));
      expect(HistoryIndex(dir).list().single.endedAt, '2026-12-05T10:01:00.000');
    });

    test('a batch that a full disk cut is written again on a line of its own: no row is lost', () {
      final ops = _CutOps();
      final j = FileJournal(dir, 'session_x', ops: ops);
      j.append({'type': 'session_start', 'mode': 'test'});
      ops.cut = 20;
      j.append({'type': 'sentence', 'id': 's1', 'turn_id': 't1', 'heard_text': 'The crates leave on Friday.'});
      expect([j.pendingLines, lines(j.file).last], [1, '{"type":"sentence","'], reason: 'a fragment stays on disk');
      ops.cut = null;
      j.append({'type': 'sentence_update', 'id': 's1', 'state': 'played'});
      expect(lines(j.file).map(jsonDecode), hasLength(3));
      expect(j.pendingLines, 0);
      final call = CallRecord.read(j.file);
      expect(call.sentences.map((s) => (s['heard_text'], s['state'])), [('The crates leave on Friday.', 'played')]);
    });

    test('folds sentence updates into each sentence and skips a line cut by a crash', () {
      final call = CallRecord.fold('session_x', [
        jsonEncode({'type': 'session_start', 'started_at': '2026-12-05T10:30:00.000', 'mode': 'live'}),
        jsonEncode({'type': 'sentence', 'id': 's1', 'turn_id': 't1', 'heard_text': 'Hello.', 'speaker': 1}),
        jsonEncode({'type': 'sentence_update', 'id': 's1', 'translated_text': '你好。', 'first_text_ms': 800}),
        jsonEncode({'type': 'trace', 'event': 'connection', 'state': 'closed'}),
        jsonEncode({'type': 'sentence_update', 'id': 's1', 'state': 'played'}),
        '{"type": "sentence", "id": "s2", "heard_te',
      ]);
      expect(call.sentences.single, {
        'id': 's1',
        'turn_id': 't1',
        'heard_text': 'Hello.',
        'speaker': 1,
        'translated_text': '你好。',
        'first_text_ms': 800,
        'state': 'played',
      });
      expect(call.reconnects, 1);
      expect(call.end, isNull);
      expect([call.summary.title, call.summary.endedAt, call.summary.turns], ['Hello.', null, 1]);
    });
  });

  group('History', () {
    FileJournal writeCall(String stamp, String heard, {bool stopped = true}) {
      final j = FileJournal(dir, 'session_$stamp');
      // A crash leaves plain files on disk without an active writer in the new process.
      if (!stopped) {
        j.file.writeAsStringSync([
          {'type': 'session_start', 'started_at': '2026-12-05T10:00:00.000', 'mode': 'live'},
          {'type': 'sentence', 'id': 's1', 'turn_id': 't1', 'heard_text': heard, 'speaker': 1},
        ].map(jsonEncode).join('\n'));
        return j;
      }
      j.append({'type': 'session_start', 'started_at': '2026-12-05T10:00:00.000', 'mode': 'live',
          'recording': j.startRecording(16000)});
      j.recordAudio(Uint8List(640));
      j.append({'type': 'sentence', 'id': 's1', 'turn_id': 't1', 'heard_text': heard, 'speaker': 1});
      j.saveWav('s1_source', Uint8List(320), 16000);
      j.append({'type': 'session_end', 'ended_at': '2026-12-05T10:05:00.000', 'duration_ms': 300000});
      j.finish();
      return j;
    }

    test('lists calls newest first, including one that never reached Stop', () {
      writeCall('2026-12-05_100000_000', 'Older call.');
      writeCall('2026-12-05_110000_000', 'Newer call, the app was closed.', stopped: false);
      final calls = HistoryIndex(dir).list();
      expect(calls.map((c) => c.title), ['Newer call, the app was closed.', 'Older call.']);
      expect(calls.first.endedAt, isNull);
      expect(calls.last.durationMs, 300000);
      // The index now holds both.
      final index = jsonDecode(File(joinPath(dir.path, 'history.json')).readAsStringSync()) as JsonMap;
      expect((index['calls'] as List<Object?>).map((c) => (c as JsonMap)['id']), [
        'session_2026-12-05_110000_000',
        'session_2026-12-05_100000_000',
      ]);
    });

    test('a journal cut inside a character reads up to its last whole line, and the list keeps every call', () {
      writeCall('2026-12-05_100000_000', 'A good call.');
      // A crash cut the last line two bytes into a three-byte character: not valid UTF-8.
      final rows = [
        {'type': 'session_start', 'started_at': '2026-12-05T11:00:00.000', 'mode': 'live'},
        {'type': 'sentence', 'id': 's1', 'turn_id': 't1', 'heard_text': '这批货星期五发。', 'speaker': 2},
        {'type': 'sentence', 'id': 's2', 'turn_id': 't2', 'heard_text': '中文'},
      ];
      final bytes = utf8.encode(rows.map(jsonEncode).join('\n'));
      final at = bytes.length - utf8.encode('文"}').length - 1;
      expect(bytes.sublist(at - 2, at + 1), utf8.encode('中'));
      final cut =
          File(joinPath(dir.path, 'session_2026-12-05_110000_000.jsonl'))..writeAsBytesSync(bytes.sublist(0, at));
      expect(() => utf8.decode(cut.readAsBytesSync()), throwsFormatException);

      final call = CallRecord.read(cut);
      expect([call.start['mode'], call.sentences.single['heard_text']], ['live', '这批货星期五发。']);
      final calls = HistoryIndex(dir).list();
      expect(calls.map((c) => (c.title, c.endedAt != null)), [('这批货星期五发。', false), ('A good call.', true)]);
    });

    test('a journal that cannot be read is left out of the list and the index, and is read again next time', () {
      writeCall('2026-12-05_100000_000', 'A good call.');
      const id = 'session_2026-12-05_110000_000';
      final locked = File(joinPath(dir.path, '$id.jsonl'))
        ..writeAsStringSync('${jsonEncode({'type': 'session_start', 'started_at': '2026-12-05T11:00:00.000'})}\n');
      // Another program holds the whole file locked: on Windows it cannot be read at all.
      final disk = FileOps();
      final holder = disk.retry(() => locked.openSync(mode: FileMode.append));
      try {
        disk.retry(() => holder.lockSync(FileLock.exclusive, 0, 1 << 20));
        expect(locked.readAsBytesSync, throwsA(isA<FileSystemException>()));
        expect(HistoryIndex(dir).list().map((c) => c.title), ['A good call.']);
        final index = File(joinPath(dir.path, 'history.json'));
        expect(disk.retry(() => index.readAsStringSync()), isNot(contains(id)));
        holder.unlockSync(0, 1 << 20);
      } finally {
        holder.closeSync();
      }
      disk.retry(locked.readAsBytesSync); // Verify the OS has released the lock before the next snapshot.
      expect(HistoryIndex(dir).list().map((c) => c.id), [id, 'session_2026-12-05_100000_000']);
    }, skip: Platform.isWindows ? false : 'a lock keeps other readers out only on Windows');

    test('is rebuilt from the journals when its index is lost or damaged', () {
      writeCall('2026-12-05_100000_000', 'Kept in the journal.');
      File(joinPath(dir.path, 'history.json')).writeAsStringSync('{ damaged');
      expect(HistoryIndex(dir).list().single.title, 'Kept in the journal.');
    });

    test('deleting a call removes its journal, export, recording, audio and entry', () {
      final j = writeCall('2026-12-05_100000_000', 'To be deleted.');
      final kept = writeCall('2026-12-05_120000_000', 'To be kept.');
      expect(j.audioDir.existsSync(), isTrue);
      expect(j.recordingFile.existsSync(), isTrue);
      expect(File(joinPath(dir.path, '${j.callId}.md')).existsSync(), isTrue);
      final history = HistoryIndex(dir);
      history.delete(j.callId);
      expect(j.file.existsSync(), isFalse);
      expect(j.recordingFile.existsSync(), isFalse);
      expect(kept.recordingFile.existsSync(), isTrue);
      expect(j.audioDir.existsSync(), isFalse);
      expect(File(joinPath(dir.path, '${j.callId}.md')).existsSync(), isFalse);
      expect(history.list().map((c) => c.title), ['To be kept.']);
    });

    test('a delete that fails on a held file keeps the call listed, and done again it removes the rest', () {
      final j = writeCall('2026-12-05_100000_000', 'Its recording is held.');
      final ops = _HeldOps('${j.callId}.wav');
      final history = HistoryIndex(dir, ops: ops);
      expect(() => history.delete(j.callId), throwsA(isA<FileSystemException>()));
      expect(j.file.existsSync(), isTrue, reason: 'the journal goes last');
      expect(history.list().map((c) => c.title), ['Its recording is held.'], reason: 'Delete can be pressed again');
      ops.held = null;
      history.delete(j.callId);
      expect([j.file, j.recordingFile, j.audioDir].map((e) => e.existsSync()), everyElement(isFalse));
      expect(history.list(), isEmpty);
    });

    test('names the WAVs of a call by their path in the journal', () {
      final j = writeCall('2026-12-05_100000_000', 'With audio.');
      final record = HistoryIndex(dir).load(j.callId)!;
      expect(record.sentences.single['heard_text'], 'With audio.');
      final wav = File(HistoryIndex(dir).audioPath('${j.callId}_audio/s1_source.wav'));
      expect(readWav(wav.readAsBytesSync())!.sampleRate, 16000);
    });
  });

  group('The Markdown export', () {
    test('is rendered from the journal: header, one row per sentence and its marks', () {
      final call = CallRecord.fold('session_x', [
        jsonEncode(
            {'type': 'session_start', 'started_at': '2026-12-05T10:30:00.000', 'mode': 'live', 'build': '0.1.0+1'}),
        jsonEncode({'type': 'sentence', 'id': 's1', 'turn_id': 't1', 'speaker': 1, 'heard_text': 'I need 200 | units.',
            'timestamp': '2026-12-05T10:30:04.000'}),
        jsonEncode({'type': 'sentence_update', 'id': 's1', 'translated_text': '我需要200件。', 'first_text_ms': 900,
            'first_audio_mixer_ms': 1500, 'state': 'played'}),
        jsonEncode(
            {'type': 'sentence', 'id': 's2', 'turn_id': 't2', 'speaker': 2, 'heard_text': '好的。', 'reheard': true}),
        jsonEncode({'type': 'sentence_update', 'id': 's2', 'state': 'not_translated', 'reason': 'translator_timeout'}),
        jsonEncode({'type': 'session_end', 'ended_at': '2026-12-05T10:31:05.000', 'duration_ms': 65000}),
      ]);
      final md = renderMarkdown(call);
      expect(md, contains('- Duration: 1 min 5 s'));
      expect(md, contains('- Sentences: 2 in 2 cards (played 1, not translated 1)'));
      expect(md, contains(
          '| t1 | 10:30:04 | Speaker 1 (EN) | I need 200 / units. | 我需要200件。 | played figures pending | 900 | 1500 |'));
      expect(md, contains('| t2 |  | Speaker 2 (ZH) | 好的。 |  | not translated (translator timeout) re-heard |  |  |'));
      final f = writeExport(dir, call);
      expect(f.readAsStringSync(), md);
    });

    test('a sentence whose reason is translation_broken and that has the flag says so once', () {
      final call = CallRecord.fold('session_y', [
        jsonEncode({'type': 'sentence', 'id': 's1', 'turn_id': 't1', 'speaker': 1, 'heard_text': 'We ship tomorrow.'}),
        jsonEncode({'type': 'sentence_update', 'id': 's1', 'translated_text': '我们明天', 'translation_broken': true,
            'state': 'text_only', 'reason': 'translation_broken'}),
      ]);
      expect(renderMarkdown(call), contains('| text only (translation broken) |'));
    });
  });

  group('The recording', () {
    test('the switch turns recording off; voice audio is still kept', () {
      fakeAsync((async) {
        final journal = FileJournal(dir, 'session_quiet');
        final h = Harness(async, [Utterance('No recording of this.', at: 1.0, seconds: 1.0)],
            journal: journal, saveSourceAudio: false);
        h.start();
        h.run(6);
        h.stop();
        final names = journal.audioDir.listSync().map((e) => e.uri.pathSegments.last).toList();
        expect(names, ['s1_voice.wav']);
        expect(journal.recordingFile.existsSync(), isFalse);
        final call = CallRecord.read(journal.file);
        expect(call.start['save_source_audio'], false);
        expect(call.start.containsKey('recording'), isFalse);
        expect(call.sentences.single.containsKey('source_wav'), isFalse);
        h.drain();
      });
    });

    test('an error of the recording or of a voice file is kept apart from the write error and outlives the next line',
        () {
      var shut = false;
      final ops = ScriptedFileOps(
          pause: (_) {},
          beforeAttempt: (_) {
            if (shut) throw const FileSystemException('disk full (fake)');
          });
      // A folder stands where the recording would go.
      Directory(joinPath(dir.path, 'session_x.wav')).createSync();
      final j = FileJournal(dir, 'session_x', ops: ops);
      expect(j.startRecording(16000), isNull);
      j.append({'type': 'session_start', 'save_source_audio': true});
      expect([j.lastError, j.audioError], [isNull, startsWith('The recording could not be started: ')]);

      // A voice file that could not be written, and then the sentence's line, which could.
      final k = FileJournal(dir, 'session_y', ops: ops);
      shut = true;
      expect(k.saveWav('s1_voice', Uint8List(480), 24000), isNull);
      shut = false;
      k.append({'type': 'sentence_update', 'id': 's1', 'state': 'played'});
      expect([k.lastError, k.pendingLines], [isNull, 0]);
      shut = true;
      k.finish();
      expect(k.audioError, startsWith('Audio write failed: '));
    });

    test('a journal not finished for lines pending still closes its recording, and its write error stays', () {
      var full = false;
      final ops = ScriptedFileOps(
          pause: (_) {},
          beforeAttempt: (_) {
            if (full) throw const FileSystemException('disk full (fake)');
          });
      final j = FileJournal(dir, 'session_x', ops: ops);
      expect(j.startRecording(16000), 'session_x.wav');
      j.append({'type': 'session_start', 'recording': 'session_x.wav'});
      j.recordAudio(Uint8List(3200));
      full = true;
      j.append({'type': 'session_end', 'duration_ms': 100});
      j.finish();
      expect([j.pendingLines, j.lastError, j.audioError], [1, startsWith('Journal write failed: '), isNull]);
      final head = ByteData.sublistView(j.recordingFile.readAsBytesSync());
      expect([head.getUint32(4, Endian.little), head.getUint32(40, Endian.little)], [36 + 3200, 3200],
          reason: 'closed: its sizes are final');
      j.recordAudio(Uint8List(3200));
      expect(j.recordingFile.lengthSync(), 44 + 3200, reason: 'nothing more is added to it');
      full = false;
      j.finish();
      expect([j.pendingLines, j.lastError], [0, isNull]);
    });

    test("a voice file that fails after the recording did keeps the recording's error for Stop", () {
      var full = false;
      final ops = ScriptedFileOps(
          pause: (_) {},
          beforeAttempt: (_) {
            if (full) throw const FileSystemException('disk full (fake)');
          });
      Directory(joinPath(dir.path, 'session_x.wav')).createSync();
      final j = FileJournal(dir, 'session_x', ops: ops);
      expect(j.startRecording(16000), isNull);
      full = true;
      expect(j.saveWav('s1_voice', Uint8List(480), 24000), isNull);
      expect(j.audioError, startsWith('The recording could not be started: '),
          reason: 'the voice file must not hide it');
      j.finish();
    });

    test('is written as it comes; cut by a crash, it still reads to its end, and the replay tool reads it', () {
      final j = FileJournal(dir, 'session_crash');
      expect(j.startRecording(16000), 'session_crash.wav');
      final pcm = Uint8List(16000 * 2 * 3); // 3 s
      for (var i = 0; i < pcm.length; i += 2) {
        pcm[i] = i ~/ 2 % 251;
      }
      for (var at = 0; at < pcm.length; at += 640) {
        j.recordAudio(Uint8List.sublistView(pcm, at, at + 640));
      }
      // No finish: the app died. The header's sizes are not final.
      final bytes = j.recordingFile.readAsBytesSync();
      expect(bytes.length, 44 + pcm.length);
      expect(ByteData.sublistView(bytes).getUint32(40, Endian.little), 0xFFFFFFFF);
      expect(readWav(bytes)!.pcm16, pcm);
      expect(readRecording(j.recordingFile), pcm, reason: 'tool/replay.dart --wav reads it');
      // One sentence's clip, from sample 16000 to 24000, read without the rest of the file.
      final clip = readWavSlice(j.recordingFile, 16000, 24000)!;
      expect([clip.sampleRate, clip.pcm16], [16000, Uint8List.sublistView(pcm, 32000, 48000)]);
      expect(readWavSlice(j.recordingFile, 47000, 99000)!.pcm16.length, 2000, reason: 'a clip ends with the file');
      // A header given 0 as its size (another writer's "not final") reads to the end too.
      ByteData.sublistView(bytes).setUint32(40, 0, Endian.little);
      expect(readWav(bytes)!.pcm16.length, pcm.length);
      j.finish();
      final done = j.recordingFile.readAsBytesSync();
      expect([ByteData.sublistView(done).getUint32(4, Endian.little),
          ByteData.sublistView(done).getUint32(40, Endian.little)],
          [36 + pcm.length, pcm.length]);
      j.recordAudio(Uint8List(2560));
      expect(j.recordingFile.lengthSync(), 44 + pcm.length, reason: 'nothing is recorded after finish');
    });
  });
}
