part of 'stage11e_history_speaker_test.dart';

class _Cues implements SpeakerEmbedder {
  final requests = <int>[];
  final pending = Completer<SpeakerCue?>();
  final cues = <SpeakerCue>[];
  @override
  Future<SpeakerCue?> extract(Uint8List pcm16k) {
    requests.add(pcm16k.length);
    return cues.isEmpty ? pending.future : Future.value(cues.removeAt(0));
  }
}

void _speakerSessionCases() {
  Session start(FakeAsync a, _Cues cues, MemoryJournal log) {
    final clock = FakeClock(a);
    final s = Session(clock: clock, mic: FakeMic(), recognizer: FakeRecognizer([]), translator: FakeTranslator(),
        voice: FakeVoice(), journal: log, sink: MixerSink(backend: FakeAudio(clock))..open(), speakerEmbedder: cues);
    unawaited(s.start());
    a.flushMicrotasks();
    s.ring.add(MicFrame(Uint8List(32000 * 8), 0));
    return s;
  }

  void hear(Session s, int i, String text) =>
      s.link.onFinal(FinalSentence(text, label: i == 0 ? 'en' : 'zh',
          startSample: i * 16000, endSample: (i + 1) * 16000));

  test('a 300 ms 好的 just after English never inherits Speaker A in Live, History or Markdown', () {
    fakeAsync((a) {
      final log = MemoryJournal(), cues = _Cues()..cues.addAll([_cue([1, 0], ms: 1000), _cue([0, 1], ms: 300)]);
      final s = start(a, cues, log);
      hear(s, 0, 'Shall we go?');
      a.flushMicrotasks();
      expect(s.book.turns.single.speakerLabel, 'Speaker A');
      // The partner starts 200 ms after the English sentence ends.
      s.link.onFinal(FinalSentence('好的', label: 'zh', startSample: 19200, endSample: 24000));
      a.flushMicrotasks();
      expect(cues.requests, [32000, 9600]);
      final reply = s.book.turns.last;
      expect((reply.lang, reply.heard, reply.speakerId, reply.speakerLabel), (Lang.zh, '好的', null, null));
      expect(reply.sentences.single.speakerId, isNull);
      unawaited(s.stop());
      a.elapse(const Duration(seconds: 5));
      expect(log.finished, isTrue);
      final record = log.record;
      expect(record.sentences.first['speaker_id'], 'spk_1');
      final saved = record.sentences.last;
      expect(saved['heard_text'], '好的');
      expect(log.rows.where((r) => r['id'] == saved['id'] &&
          (r.containsKey('speaker_id') || r.containsKey('speaker_label'))), isEmpty);
      expect(sentenceSearchText(saved), isNot(contains('spk_1')));
      final markdown = renderMarkdown(record);
      expect(markdown, contains('| Speaker A (EN) | Shall we go? |'));
      expect(markdown, contains('| Speaker 2 (ZH) | 好的 |'));
      expect(markdown, isNot(contains('Speaker A (ZH)')));
    });
  });

  for (final (ms, reverse) in [(300, false), (700, false), (300, true)]) {
    test('unknown English OK has its own card at ${ms}ms, reply first $reverse', () => fakeAsync((a) {
      final log = MemoryJournal(), cues = _Cues();
      final known = _cue([1, 0], ms: 2000), unknown = _cue([0, 1], ms: ms == 700 ? 250 : ms);
      cues.cues.addAll(reverse ? [unknown, known] : [known, unknown]);
      final s = start(a, cues, log);
      const question = 'Are we ready to go?';
      final firstEnd = reverse ? ms * 16 : 32000;
      s.link.onFinal(FinalSentence(reverse ? 'OK' : question, label: 'en', startSample: 0, endSample: firstEnd));
      a.flushMicrotasks();
      expect(s.book.turns.single.speakerLabel, reverse ? null : 'Speaker A');
      final next = firstEnd + 3200;
      s.link.onFinal(FinalSentence(reverse ? question : 'OK', label: 'en', startSample: next,
          endSample: next + (reverse ? 32000 : ms * 16)));
      if (!reverse && ms < 400) {
        expect(s.book.turns.last.heard, 'OK', reason: 'isolated even before extraction completes');
        expect(s.book.turns.last.speakerLabel, isNull);
      }
      a.flushMicrotasks();
      final turns = s.book.turns;
      expect(cues.requests, reverse ? [ms * 32, 64000] : [64000, ms * 32]);
      expect(turns, hasLength(2));
      final reply = turns[reverse ? 0 : 1], speaker = turns[reverse ? 1 : 0];
      expect((reply.heard, reply.speakerId, reply.speakerLabel), ('OK', null, null));
      expect(reply.sentences.single.speakerChecked, isTrue);
      expect((speaker.heard, speaker.speakerLabel), (question, 'Speaker A'));
      unawaited(s.stop());
      a.elapse(const Duration(seconds: 5));
      final record = log.record, markdown = renderMarkdown(record);
      expect(record.end!['turns'], 2);
      expect(record.sentences.map((r) => r['turn_id']), turns.map((t) => t.id));
      expect(record.sentences.singleWhere((r) => r['heard_text'] == 'OK')['speaker_id'], isNull);
      expect(markdown, contains('Sentences: 2 in 2 cards'));
      final rows = markdown.split('\n');
      expect(rows.singleWhere((r) => r.startsWith('| ${reply.id} |')), contains('| Speaker 1 (EN) | OK |'));
      expect(rows.singleWhere((r) => r.startsWith('| ${speaker.id} |')), contains('| Speaker A (EN) | $question |'));
    }));
  }

  test('Stop isolates a pending reply before session_end without waiting for speaker detection', () => fakeAsync((a) {
    final log = MemoryJournal(), cues = _Cues()..cues.add(_cue([1, 0]));
    final s = start(a, cues, log);
    hear(s, 0, 'Hello.');
    s.link.onFinal(const FinalSentence('OK', startSample: 16000, endSample: 27200));
    a.elapse(const Duration(seconds: 1));
    expect(cues.requests, [32000, 22400]);
    final reply = s.book.turns.single.sentences.last;
    expect(reply.speakerChecked, isFalse);
    var stopped = false;
    unawaited(s.stop().then((_) { stopped = true; }));
    a.elapse(Duration.zero);
    expect(stopped, isTrue);
    expect(reply.speakerChecked, isTrue);
    expect(s.book.turns.map((t) => t.speakerLabel), ['Speaker A', null]);
    expect(log.finished, isTrue);
    expect(log.rows.last['type'], 'session_end');
    expect(log.record.end!['turns'], 2);
    expect(log.record.sentences.last['turn_id'], 't2');
    cues.pending.complete(_cue([0, 1]));
    a.flushMicrotasks();
    expect(reply.speakerId, isNull);
    expect(s.speakers.speakerCount, 1);
  }));

  test('failed extraction and missing PCM isolate unknown speech from a named voice', () => fakeAsync((a) {
    final log = MemoryJournal(), cues = _Cues()..cues.add(_cue([1, 0]));
    final s = start(a, cues, log);
    hear(s, 6, '行吗？');
    hear(s, 7, '好。');
    a.flushMicrotasks();
    cues.pending.completeError(StateError('unavailable'));
    a.flushMicrotasks();
    hear(s, 8, '可以。'); // Beyond the eight seconds in the ring.
    expect(cues.requests, hasLength(2));
    expect(s.book.turns.map((t) => t.speakerLabel), ['Speaker A', null]);
    expect(s.book.turns.last.sentences.map((x) => x.speakerChecked), [true, true]);
    unawaited(s.stop());
    a.elapse(const Duration(seconds: 5));
  }));

  test('mixed voices get an unlabelled Mandarin card without creating Speaker C', () {
    fakeAsync((a) {
      final log = MemoryJournal(), cues = _Cues()..cues.addAll([_cue([1, 0], ms: 1000), _cue([0, 1], ms: 1000)]);
      final s = start(a, cues, log);
      hear(s, 0, 'Good morning.');
      hear(s, 1, '早上好。');
      s.link.onFinal(FinalSentence('一起说。', label: 'zh', startSample: 32000, endSample: 51200));
      a.flushMicrotasks();
      expect(s.book.turns.map((t) => t.speakerLabel), ['Speaker A', 'Speaker B']);
      final mixed = s.book.turns.last.sentences.last;
      var notified = false;
      s.onChange = () => notified = mixed.overlapFlag && log.rows.last['overlap'] == true;
      cues.pending.complete(_cue([1, 1], overlap: .65));
      a.flushMicrotasks();
      expect(notified, isTrue);
      expect(s.speakers.speakerCount, 2);
      expect(s.book.turns.map((t) => t.speakerLabel), ['Speaker A', 'Speaker B', null]);
      expect(log.record.sentences.last['turn_id'], s.book.turns.last.id);
      expect(s.book.turns.last.hasOverlap, isTrue);
      expect((mixed.speakerId, mixed.speakerLabel, mixed.overlapFlag), (null, null, true));
      expect(log.rows.where((r) => r['overlap'] == true).single,
          {'type': 'sentence_update', 'id': mixed.id, 'overlap': true});
      expect(log.record.sentences.last['overlap'], isTrue);
      expect(renderMarkdown(log.record), allOf(contains('2+ voices'), isNot(contains('Speaker C'))));
      expect(s.speakers.assign(_cue([1, 0], ms: 400))!.confidence, closeTo(1, .00001));
      expect(s.speakers.assign(_cue([0, 1], ms: 400))!.confidence, closeTo(1, .00001));
      unawaited(s.stop());
      a.elapse(const Duration(seconds: 5));
    });
  });

  test('one bilingual voice, another Mandarin speaker, regroup, rename, fold, export and privacy', () {
    fakeAsync((a) {
      final log = MemoryJournal(), cues = _Cues()..cues.addAll([
        _cue([1, 0]), _cue([1, 0], overlap: .85), _cue([0, 1]),
      ]);
      final s = start(a, cues, log);
      Set<Lang> policy(Lang _) => const {Lang.en};
      s.playback.voiceConsents = policy;
      hear(s, 0, 'Good morning.');
      hear(s, 1, '谢谢你。');
      hear(s, 2, '没问题。');
      a.elapse(Duration.zero);
      expect(cues.requests, [32000, 32000, 32000]);
      expect(s.book.turns.map((t) => t.speakerId), ['spk_1', 'spk_1', 'spk_2']);
      s.renameSpeaker('spk_1', '  Morgan  ');
      expect(s.book.turns.map((t) => t.speakerLabel), ['Morgan', 'Morgan', 'Speaker B']);
      expect(s.book.turns.expand((t) => t.sentences).every((x) => x.voiceConsents == null), isTrue);
      expect(s.playback.voiceConsents, same(policy));
      expect(log.rows.where((r) => r['type'] == 'speaker_rename').single['speaker_label'], 'Morgan');
      expect(log.record.sentences.map((r) => r['speaker_label']), ['Morgan', 'Morgan', 'Speaker B']);
      expect(log.record.sentences.map((r) => r['turn_id']), s.book.turns.map((t) => t.id));
      expect(renderMarkdown(log.record),
          allOf(contains('Morgan (EN)'), contains('Morgan (ZH)'), contains('2+ voices')));
      expect(jsonEncode(log.rows), isNot(contains('embedding')));
      unawaited(s.stop());
      a.elapse(const Duration(seconds: 5));
      expect(log.record.end!['turns'], 3);
    });
  });

  test('a stalled embedder accepts at most four clips and cannot update a stopped journal', () => fakeAsync((a) {
    final log = MemoryJournal(), cues = _Cues();
    final s = start(a, cues, log);
    for (var i = 0; i < 7; i++) {
      hear(s, i, i == 0 ? 'Hello.' : '你好。');
    }
    a.elapse(Duration.zero);
    expect(s.book.totalSentences, 7);
    expect(s.book.turns.expand((t) => t.sentences).skip(4).every((x) => x.speakerChecked), isTrue);
    expect(cues.requests.length, inInclusiveRange(1, 4));
    a.elapse(const Duration(seconds: 1)); // Let translations finish before timing the stalled speaker job.
    unawaited(s.stop());
    a.elapse(Duration.zero);
    expect(log.finished, isTrue);
    expect(s.book.turns.expand((t) => t.sentences).every((x) => x.speakerChecked), isTrue);
    final count = log.rows.length;
    cues.pending.complete(_cue([1, 0]));
    a.flushMicrotasks();
    expect(cues.requests, hasLength(1));
    expect(log.rows.length, count);
    expect(log.record.sentences.every((r) => !r.containsKey('speaker_id')), isTrue);
  }));

  test('exactly four finals fit behind a delayed extraction and the next batch can run', () => fakeAsync((a) {
    final log = MemoryJournal(), cues = _Cues();
    final s = start(a, cues, log);
    for (var i = 0; i < 6; i++) {
      hear(s, i, i == 0 ? 'Morning.' : '下午好。');
    }
    a.flushMicrotasks();
    cues.pending.complete(_cue([1, 0]));
    a.flushMicrotasks();
    expect(cues.requests, hasLength(4));
    expect(log.record.sentences.where((r) => r['speaker_id'] != null), hasLength(4));
    hear(s, 6, '可以。');
    a.flushMicrotasks();
    expect(cues.requests, hasLength(5));
    unawaited(s.stop());
    a.elapse(const Duration(seconds: 5));
    expect(log.finished, isTrue);
  }));

  test('legacy labels and notes remain unchanged and malformed renames cannot relabel unknown voices', () {
    final legacy = CallRecord.fold('session_legacy', [
      '{"type":"sentence","id":"s","speaker":2,"turn_id":"t1","heard_text":"你好"}',
      '{"type":"speaker_rename","speaker_label":"Stray"}',
    ]);
    expect(legacy.sentences.single.containsKey('speaker_label'), isFalse);
    expect(renderMarkdown(legacy), contains('| t1 |  | Speaker 2 (ZH) | 你好 |  | unfinished |  |  |'));
  });

  test('speaker guard transitions record the corresponding sample boundaries', () => fakeAsync((a) {
    final h = Harness(a, []);
    h.start();
    h.session.setAudioMode(AudioRoutingMode.speakerEchoGuard);
    h.run(.2);
    h.session.playback..open('probe', Lang.en)..add('probe', Uint8List(4800))..end('probe');
    expect(h.session.isMicPausedBySpeaker, isTrue);
    h.run(.2);
    h.session.setAudioMode(AudioRoutingMode.headsetFullDuplex);
    expect(h.memory.traces('speaker_guard').map((r) => (r['muted'], r['sample'])), [(true, 3200), (false, 6400)]);
    h.stop();
    h.drain();
  }));
}
