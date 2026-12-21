part of 'stage11f_torture_test.dart';

void _hour(_Call r) {
  r.start(EngineChoice.qwenLive, speakers: true);
  _speakers(r);
  _musicAndOutages(r);
  _languages(r);
  _blockedEar(r);

  // Pass the 128-item Qwen cache on each connection and the 120-card live window.
  const exchangeCount = 264;
  final exchanges = <String>[], voices = [_tone(600, 0), _tone(600, 1)];
  for (var n = 0; n < exchangeCount; n++) {
    final ws = n.isEven ? r.en : r.zh;
    final text = n.isEven ? 'Measure $n' : '节拍$n';
    exchanges.add(text);
    r.feed(11400);
    r.feed(600, pcm: voices[n % 2]);
    r.hear(ws, 'beat$n', text, 600);
    r.reply(ws, 'beat$n', n.isEven ? '节拍$n' : 'Measure $n');
    r.tick();
    expect(r.s.book.turns.last.speakerId, n.isEven ? 'spk_1' : 'spk_2');
    expect(r.s.book.turns.length, lessThanOrEqualTo(120));
    expect(r.s.inFlight, lessThanOrEqualTo(3));
    expect(r.s.ring.bytes, 1920000);
  }
  r.feed(3599700 - r.clock.nowMs);
  r.hear(r.en, 'last', 'Thank you.', 600);
  r.reply(r.en, 'last', '谢谢。');
  r.feed(300, quiet: true, step: 20);
  expect(r.s.sampleClock.samples, 57600000);
  expect(r.s.book.turns, hasLength(120));
  expect(r.s.inFlight, 0);
  r.stop();
  expect(r.http.closes, 1);
  _checkWav(r.journal.recordingFile, 3600000);
  final call = r.record, end = call.end!, rows = call.sentences;
  expect((call.start['build'], end['duration_ms'], end['reconnects']), (appVersion, 3600000, 2));
  expect(end['voices_dropped_for_backlog'], 0);
  expect(end['refused_pushes'], r.c.mixer.refusedPushes);
  expect(end['sentences'], rows.length);
  expect(end['turns'], call.summary.turns);
  expect(rows.map((row) => row['heard_text']).where(exchanges.toSet().contains), exchanges);
  expect(rows.last['translated_text'], '谢谢。');
  expect(rows.where((row) => row['state'] != 'played').map((row) => row['reason']), ['voice_wait_timeout']);
  expect(rows.where((row) => row['speaker_label'] == 'Mei').map((row) => row['lang']), containsAll(['en', 'zh']));
  expect(rows.singleWhere((row) => row['heard_text'] == 'OK')['speaker_label'], isNull);
  final ko = rows.singleWhere((row) => row['detected_lang'] == 'ko');
  expect((ko['heard_text'], ko['translated_text'], figureMark(ko)), (_won, _price, null));
  expect(rows.where((row) => row['heard_text'] == '一起说。').single['overlap'], isTrue);
  final md = r.markdown.readAsStringSync();
  expect(md, renderMarkdown(call));
  expect(md, allOf(contains('60 min 0 s'), contains('Mei (ZH)'), contains('2+ voices'), contains('$_won | $_price')));
  expect(md.split('\n').singleWhere((line) => line.contains(_won)),
      isNot(anyOf(contains('Figures differ'), contains('figures pending'))));

  // Each reconnect precedes the next 500 ms mic frame. Only 15 s and 5 s of missed audio get replayed.
  final usage = end['usage'] as JsonMap;
  const paid = 20 + exchangeCount + 1; // Scripted live answers, alternating exchanges and the farewell.
  const sent = 3600000 - 23000 - 313000 + 15000 + 5000;
  expect(rows.length, paid + 3); // Two split clauses plus the empty Korean response.
  expect(usage, {
    'asr_audio_ms': sent, 'rehear_audio_ms': 4000,
    'mt_requests': paid + 1, 'mt_input_tokens': paid * 10, 'mt_output_tokens': paid * 5,
    'tts_requests': 0, 'tts_chars': 0, 'fallback_mt_requests': 3, 'fallback_mt_input_tokens': 300,
    'fallback_mt_output_tokens': 60, 'fallback_tts_requests': 3, 'fallback_tts_chars': 22,
  });
  // Sentence durations cover the recording through the last word, including outages and excluding the quiet tail.
  for (final key in usage.keys) {
    final sum = rows.fold<int>(0, (n, row) => n + (((row['usage'] as JsonMap)[key] as int?) ?? 0));
    expect(sum, key == 'asr_audio_ms' ? 3599700 : usage[key], reason: key);
  }
  // Each live reply costs 10×40 + 5×140 millionths of a yuan. Add 4 s of ASR, 3 MT requests and 22 stock characters.
  const micros = paid * 1100 + 880 + 3 * 109 + 2200;
  expect(end['cost_cny'], micros / 1000000);
  expect(rows.fold<int>(0, (n, row) => n + ((row['cost_cny'] as num) * 1000000).round()), micros);
}

// Use real recording paths and deletion, but vary their reported sizes without allocating gigabytes.
class _Size extends Fake implements FileStat {
  _Size(this.size, this.modified);
  @override
  final int size;
  @override
  final DateTime modified;
  @override
  FileSystemEntityType get type => FileSystemEntityType.file;
}

class _Recording extends Fake implements File {
  _Recording(this.file, this.mb, this.date);
  final File file;
  int mb;
  final DateTime date;
  @override
  Uri get uri => file.uri;
  @override
  String get path => file.path;
  @override
  FileStat statSync() => _Size(mb * 1024 * 1024, date);
  @override
  bool existsSync() => file.existsSync();
  @override
  void deleteSync({bool recursive = false}) => file.deleteSync();
}

class _Recordings extends Fake implements Directory {
  _Recordings(this.absolute, this.wavs);
  @override
  final Directory absolute;
  final List<_Recording> wavs;
  @override
  bool existsSync() => true;
  @override
  List<FileSystemEntity> listSync({bool recursive = false, bool followLinks = true}) =>
      wavs.where((f) => f.existsSync()).toList();
}

Future<void> _history(WidgetTester tester, Directory dir) async {
  final r = _Rig(TesterClock(tester), dir), c = r.c;
  final old = FileJournal(dir, 'session_0000');
  old.append({'type': 'session_start', 'recording': old.startRecording(16000)});
  old.recordAudio(_tone(300, 0));
  old.append({'type': 'sentence', 'id': 's1', 'turn_id': 't1', 'heard_text': 'Yesterday',
      'start_sample': 0, 'end_sample': 4800});
  old.append({'type': 'session_end', 'duration_ms': 300});
  old.finish();
  final saved = c.loadCall(old.callId)!;
  final replay = c.heardReplay(saved, saved.sentences.single)!;
  final before = c.history.file.readAsBytesSync();
  r.sockets.failText = 'HandshakeException: certificate rejected';
  r.sockets.failWhere = (_) => r.clock.nowMs < 1200;
  final started = c.startLive();
  await tester.pump();
  await tester.pumpWidget(MaterialApp(home: ListenableBuilder(listenable: c,
      builder: (context, _) => callStateLine(context, r.s))));
  await tester.pump(const Duration(seconds: 1));
  await started;
  expect(find.textContaining('Network certificate blocked'), findsOneWidget);
  await tester.pump(const Duration(milliseconds: 500));
  expect(find.textContaining('Network certificate blocked'), findsNothing);
  expect(r.s.link.connected && c.mixer.isOpen, isTrue);
  final closes = r.audio.closes, id = r.journal.callId;

  Future<void> say(FakeSocket ws, int who, String words, String reply) async {
    r.mic.input.add(_tone(1300, who));
    await tester.pump();
    r.hear(ws, 'line$who', words, 1300);
    r.reply(ws, 'line$who', reply);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
  }

  await say(r.en, 0, 'At the studio', '在舞室');
  await tester.pumpWidget(MaterialApp(home: HistoryView(controller: c)));
  await tester.pump();
  expect(find.text('Live call active — History is read-only'), findsOneWidget);
  expect(find.text('Yesterday'), findsOneWidget);
  expect(find.text('At the studio'), findsNothing);
  expect(HistoryIndex(dir).list().map((item) => item.id), [old.callId]);
  expect(c.loadCall(id), isNull);
  expect(c.history.file.readAsBytesSync(), before);
  for (var i = 0; i < 5; i++) {
    c.stopReplay();
    const blocked = 'Stop the live call before replaying or deleting.';
    expect([replay(), c.replay('$id.wav', Lang.zh)], [blocked, blocked]);
    for (final target in [old.callId, id]) {
      expect(() => c.deleteCall(target), throwsStateError);
      expect(() => c.exportCall(target), throwsStateError);
    }
    expect((c.running, c.mixer.isOpen, r.audio.closes), (true, true, closes));
  }
  expect(old.file.existsSync(), isTrue);
  expect(r.markdown.existsSync(), isFalse);
  await tester.pump(const Duration(milliseconds: 1100));
  await say(r.zh, 1, '请打开窗户。', 'Open the window.');
  expect(r.s.book.turns.map((t) => t.speakerId), ['spk_1', 'spk_2']);
  r.s.renameSpeaker('spk_2', 'Linnea');
  expect((r.s.book.turns.last.speakerLabel, c.otherSpeakerConsent), ('Linnea', false));
  expect(r.audio.pushedMs, [100, 100]);
  final stopped = c.stop();
  c.stopReplay();
  expect(() => c.deleteCall(id), throwsStateError);
  await tester.pump(Duration.zero);
  await tester.pump(const Duration(seconds: 4));
  await stopped;
  await tester.pump();
  r.checkStopped();
  expect(find.textContaining('read-only'), findsNothing);
  expect(find.text('At the studio'), findsOneWidget);
  final search = find.byKey(const ValueKey('history-search'));
  for (final q in ['窗', '打开窗户', 'WINDOW', 'linnea']) {
    await tester.enterText(search, q);
    await tester.pump();
    expect(find.text('At the studio'), findsOneWidget, reason: q);
    expect(find.text('Yesterday'), findsNothing);
    await tester.enterText(search, 'absent phrase');
    await tester.pump();
    expect(find.text('At the studio'), findsNothing);
  }
  final now = r.clock.wallNow, newest = _Recording(r.journal.recordingFile, 500, now);
  final older = _Recording(old.recordingFile, 1000, now.subtract(const Duration(days: 1)));
  final files = _Recordings(dir, [newest, older]);
  for (final mb in [500, 501, 1800]) {
    newest.mb = mb;
    pruneRecordings(files, now: now, keepNewest: true);
    expect(older.existsSync(), mb == 500);
    expect(newest.existsSync(), isTrue);
    _checkWav(newest.file, 2600);
    expect(c.loadCall(id)!.sentences.last['speaker_label'], 'Linnea');
  }
  expect(c.exportCall(id)!.readAsStringSync(), contains('Linnea (ZH)'));
  expect(c.listCalls().map((item) => item.id), [id, old.callId]);
  await tester.pumpWidget(const SizedBox.shrink());
}

void _geminiInput(FakeSocket ws, String words, {bool finished = true}) => ws.serve({
  'serverContent': {'inputTranscription': {'text': words, 'finished': finished}},
});

void _geminiReply(FakeSocket ws, String first, [String rest = '']) {
  for (final part in [first, if (rest.isNotEmpty) rest]) {
    ws.serve({'serverContent': {'outputTranscription': {'text': part}}});
  }
  ws.serve({'serverContent': {'turnComplete': true}});
}

typedef _Line = (String, String?);

void _compareOrder(_Call r, List<_Line> expected) {
  final cards = r.s.book.turns, rows = r.record.sentences;
  expect(r.live.map((s) => (s.heard, s.translation)), expected);
  expect(rows.map((row) => (row['heard_text'], row['translated_text'])), expected);
  expect(cards.map((t) => t.sentences.single.id), rows.map((row) => row['id']));
  expect(rows.map((row) => row['turn_id']), cards.map((t) => t.id));
  expect(cards.map((t) => t.id).toSet(), hasLength(expected.length));
  for (var i = 1; i < rows.length; i++) {
    expect(rows[i]['start_sample'] as int, greaterThan(rows[i - 1]['start_sample'] as int));
  }
}

void _race(_Call r, EngineChoice engine) {
  r.start(engine);
  final qwen = engine == EngineChoice.qwenLive, expected = <_Line>[];
  void switchTo(DirectionFilter filter) {
    r.c.setDirectionFilter(filter);
    r.tick();
    expect((r.s.recognizer as PairedLiveSet).directionSockets.length, filter == DirectionFilter.both ? 2 : 1);
  }

  void exchange(Lang lang, String heard, String answer, {int gap = 0, bool peer = false}) {
    final en = lang == Lang.en, owner = en ? r.en : r.zh, other = en ? r.zh : r.en;
    final id = 'turn${expected.length}';
    if (gap > 0) r.feed(gap, quiet: true);
    r.feed(600);
    if (qwen) {
      r.hear(owner, id, heard, 600);
      r.reply(owner, id, answer);
    } else {
      _geminiInput(owner, heard);
      _geminiReply(owner, answer);
    }
    r.tick();
    if (peer) {
      if (qwen) {
        r.hear(other, 'peer$id', heard, 600);
        r.reply(other, 'peer$id', 'Wrong lane', audio: [], bill: false);
      } else {
        _geminiInput(other, heard);
      }
      r.tick();
    }
    expected.add((heard, answer));
  }

  r.feed(600);
  if (qwen) {
    r.hear(r.en, 'amount', 'fifteen', 600, partial: true);
    r.tick();
    expect(r.s.book.partial?.text, 'fifteen');
    exchange(Lang.zh, '哪里？', 'Where?');
    expect(r.live.single.heard, '哪里？');
    r.reply(r.en, 'amount', '十五');
    r.tick();
    expect(r.live.first.figures?.differ, isFalse);
    expected.insert(0, ('fifty', '十五'));
  } else {
    _geminiInput(r.en, 'Meet me', finished: false);
    _geminiReply(r.en, '在车站', '见我');
    r.tick();
    expect(r.live.single.heard, 'Meet me');
    _geminiInput(r.en, ' at the station.');
    r.tick();
    expected.add(('Meet me at the station.', '在车站见我'));
    _geminiInput(r.zh, 'Meet me at the station.');
    r.tick();
    exchange(Lang.zh, '哪一站？', 'Which station?', peer: true);
  }
  exchange(Lang.en, 'Central park.', '中央公园。', gap: 50, peer: true);
  exchange(Lang.zh, '明天吗？', 'Tomorrow?', gap: 150, peer: true);
  if (qwen) {
    for (var i = 0; i < 2; i++) {
      _event(r.en, '$_asr.completed', 'amount', {'transcript': 'fifty'});
    }
    r.tick();
    expect(r.live.first.figures?.differ, isTrue);
    expect((r.record.sentences.first['figures'] as JsonMap)['verdict'], 'differ');
  }
  expect(r.record.sentences.where((s) => s['heard_revised'] == true), hasLength(1));
  _compareOrder(r, expected);

  for (var i = 0; i < 8; i++) {
    exchange(Lang.en, 'Is room $i available?', '$i号房有空吗？', gap: i.isEven ? 0 : 150, peer: true);
    exchange(Lang.zh, '请走$i号门。', 'Please take gate $i.', gap: i * 20, peer: true);
  }
  switchTo(DirectionFilter.you);
  if (qwen) {
    final old = r.en;
    r.feed(600);
    r.hear(old, 'rejected', 'One moment', 600, partial: true);
    r.tick();
    expect(r.s.book.partial?.text, 'One moment');
    switchTo(DirectionFilter.them);
    old.serve({'type': 'error', 'error': {'item_id': 'rejected', 'code': 'data_inspection_failed'}});
    r.tick();
    expect(r.s.book.partial, isNull);
    expect(r.live.last.state, SentenceState.notTranslated);
    expected.add(('One moment', null));
  } else {
    exchange(Lang.en, 'Are you ready?', '准备好了吗？');
    switchTo(DirectionFilter.them);
  }
  exchange(Lang.zh, '开始吧。', 'Begin.');
  switchTo(DirectionFilter.you);
  exchange(Lang.en, 'Slow down.', '慢一点。');
  switchTo(DirectionFilter.both);
  exchange(Lang.zh, '再来。', 'Again.');
  _compareOrder(r, expected);
  if (!qwen) {
    r.feed(600);
    _geminiInput(r.en, 'We will', finished: false);
    r.tick();
    expect(r.s.book.partial?.text, 'We will');
    unawaited(r.c.stop());
    r.tick();
    expect((r.s.stopped, r.live.last.heard), (false, 'We will'));
    r.tick(300);
    _geminiInput(r.en, ' meet tomorrow.');
    _geminiReply(r.en, '明天', '见。');
    expected.add(('We will meet tomorrow.', '明天见。'));
  }
  r.stop();
  _compareOrder(r, expected);
  final saved = r.record;
  expect(saved.end!['sentences'], expected.length);
  expect(saved.end!['turns'], expected.length);
  expect(saved.traces.where((t) => t['event'] == 'direction_filter').map((t) => t['filter']),
      ['you', 'them', 'you', 'both']);
  expect(saved.sentences.where((s) => s['state'] == 'not_translated').map((s) => s['heard_text']),
      qwen ? ['One moment'] : isEmpty);
  expect(saved.reconnects, 0);
}

const _clef = 'fixture-clef+/=44', _account = 'fixture-cloud-account';
final _secrets = [
  for (final value in [..._profile.values, _clef, _account]) ...[value, Uri.encodeQueryComponent(value)],
];
final _fault = 'provider failure ${_profile.values.join(' ')} '
    '${_profile.values.map(Uri.encodeQueryComponent).join(' ')} Authorization: Bearer $_clef';

void _clean(String text) {
  for (final value in _secrets) {
    expect(text.toLowerCase(), isNot(contains(value.toLowerCase())));
  }
}

void _checkPrivacy(_Call r) {
  final call = r.record;
  expect(call.start['type'], 'session_start');
  expect(call.end!['type'], 'session_end');
  expect(call.start['clone_other'], isNot(true));
  expect(r.c.otherSpeakerConsent, isFalse);
  expect(r.c.voicePolicy.shouldClone(Lang.zh), isFalse);
  final errors = [r.c.error, r.s.link.lastConnectError, r.s.refusal?.text, r.c.redact(_fault)];
  _clean(jsonEncode([call.start, call.traces, call.sentences, call.end, errors]));
  _clean(r.journal.file.readAsStringSync()); // Includes obsolete patches absent from the fold.
  _clean(r.markdown.readAsStringSync());
  expect(r.c.redact(_fault), contains('[REDACTED]'));
}

void _clefFailures(_Call r) {
  for (final cloud in [true, false]) {
    final http = FakeHttp((_) => throw StateError('$_fault $_account $_clef'));
    final clef = cloud ? ClefOmniDecision.cloudflare(_clef, http, accountId: _account) :
        ClefOmniDecision(_clef, http);
    for (final status in [0, 503, 200]) {
      if (status != 0) http.handler = (_) => answer(status, ['{"error":"$_fault $_clef $_account"}']);
      Object? outcome = 'waiting';
      final hint = '$_fault $_clef ${Uri.encodeQueryComponent(_clef)}${cloud ? ' $_account' : ''}';
      unawaited(clef.classify(_tone(400, 0), transcriptHint: hint).then((value) { outcome = value; }));
      r.tick();
      expect(outcome, isNull);
      _clean(http.requests.last.body);
      expect(http.requests.last.body, contains('[REDACTED]'));
    }
    expect(http.requests, hasLength(3));
    http.close();
  }
}

void _privatePair(_Call r, EngineChoice engine) {
  final qwen = engine == EngineChoice.qwenLive;
  r.sockets..failNext = 2..failText = _fault;
  r.start(engine, copy: true);
  r.tick(200);
  final pair = r.s.recognizer as PairedLiveSet;
  expect(r.s.link.connected, isTrue);
  expect(r.record.traces.singleWhere((t) => t['state'] == 'failed')['reason'], contains('[REDACTED]'));
  expect(pair.voiceConsents(Lang.zh), isEmpty);
  r.c.setOtherSpeakerConsent(true);
  r.tick();
  final copying = r.zh;
  expect(pair.voiceConsents(Lang.zh), contains(Lang.zh));
  r.feed(600);
  if (qwen) {
    r.hear(copying, 'granted', '欢迎', 600);
    r.reply(copying, 'granted', 'Welcome');
  } else {
    _geminiInput(copying, '欢迎');
    copying.serve({'serverContent': {'modelTurn': {'parts': [
      {'inlineData': {'data': base64Encode(_voice(400)), 'mimeType': 'audio/pcm;rate=24000'}},
    ]}}});
    _geminiReply(copying, 'Welcome');
  }
  r.tick();
  expect(r.s.playback.length(Lang.en), 1);
  expect(r.audio.queuedMs(1), 100);
  r.c.setOtherSpeakerConsent(false);
  expect(r.c.otherSpeakerConsent || pair.policy.otherSpeakerConsent, isFalse);
  expect(copying.closed, isTrue);
  expect((r.s.playback.length(Lang.en), r.audio.queuedMs(1)), (0, 0));
  expect(r.live.single.reason, 'voice_consent_revoked');
  r.tick();
  expect(r.zh, isNot(same(copying)));
  expect(pair.voiceConsents(Lang.zh), isEmpty);
  r.en.drop(reason: _fault);
  r.tick();
  expect(r.s.reconnects, 1);
  expect(r.s.link.connected, isTrue);
  if (qwen) {
    r.feed(600);
    r.hear(r.en, 'bad', 'Still heard', 600, partial: true);
    r.en.serve({'type': 'error', 'error': {'code': 'data_inspection_failed', 'item_id': 'bad', 'message': _fault}});
    r.tick();
    expect(r.live.last.state, SentenceState.notTranslated);
    r.http.handler = (q) => (q.json['asr_options'] as JsonMap)['language'] == 'zh'
        ? throw StateError(_fault) : answer(500, [jsonEncode({'message': _fault})]);
    r.feed(1000);
    r.hear(r.zh, 'foreign', _won, 1000);
    r.reply(r.zh, 'foreign', '', audio: [], bill: false);
    r.feed(500);
    final failures = r.record.traces.where((t) => ['rehear_request', 'rehear_auto_request'].contains(t['event']));
    expect(failures.map((t) => t['error']), [contains('[REDACTED]'), contains('[REDACTED]')]);
    r.http.handler = (request) {
      final source = (request.json['translation_options'] as JsonMap)['source_lang'];
      return source == 'Chinese' ? _translated('Hello') : answer(502, [jsonEncode({'message': _fault})]);
    };
    r.sockets.failWhere = (url) => url.queryParameters['model'] == 'qwen3-tts-flash-realtime';
    r.feed(2000);
    r.hear(r.zh, 'mixed', '我觉得这个方案不错。 What do you think about the price?', 2000);
    r.reply(r.zh, 'mixed', '', audio: [], bill: false);
    r.tick();
    r.sockets.failWhere = null;
    expect(r.live.last.state, SentenceState.notTranslated);
    expect(r.record.traces.where((t) => t['event'] == 'voice_request' && t['error'] != null)
        .any((t) => '${t['error']}'.contains('[REDACTED]')), isTrue);
    _clefFailures(r);
  } else {
    r.en.serve('invalid frame $_fault');
    r.tick(500);
    expect(r.s.reconnects, 2);
    expect(r.s.link.connected, isTrue);
  }
  // End the conversation with permission still granted. The next engine must ask again.
  r.c.setOtherSpeakerConsent(true);
  r.tick();
  expect(r.c.otherSpeakerConsent, isTrue);
  r.zh.serve({'type': 'error', 'error': {
    if (qwen) 'code': 'InvalidApiKey' else 'status': 'PERMISSION_DENIED',
    'message': _fault, 'details': [_fault],
  }});
  r.tick();
  expect(r.s.refusal?.text, contains('[REDACTED]'));
  r.stop();
  expect(r.record.end!['refusal'], contains('[REDACTED]'));
  expect(r.record.traces.where((t) => t['event'] == 'consent').map((t) => t['other_speaker_consent']),
      [true, false, true]);
  _checkPrivacy(r);
}

void _privateRouter(_Call r) {
  r.http.warmError = StateError(_fault);
  r.start(EngineChoice.openrouterText);
  r.c.setOtherSpeakerConsent(true);
  expect(r.c.otherSpeakerConsent, isFalse);
  void speak() {
    r.feed(800);
    r.feed(800, quiet: true);
  }

  r.http.handler = (_) => throw StateError(_fault);
  speak();
  expect(r.live.single.reason, 'stt_failed');
  expect(r.record.sentences.single['error'], contains('[REDACTED]'));
  r.http.handler = (q) {
    if (q.url.path.endsWith('transcriptions')) {
      return answer(200, [jsonEncode({'text': 'Open the door. $_fault', 'language': 'en'})]);
    }
    return answer(200, ['data: ${jsonEncode({'error': {'code': 500, 'message': _fault}})}\n\n']);
  };
  speak();
  expect(r.live.last.heard, contains('[REDACTED]'));
  expect(r.live.last.state, SentenceState.notTranslated);
  final traces = r.record.traces;
  for (final event in ['warm_up', 'translate_request']) {
    expect(traces.any((t) => t['event'] == event && '${t['error']}'.contains('[REDACTED]')), isTrue);
  }
  r.http.handler = (_) => answer(401, [_fault]);
  speak();
  expect(r.s.refusal?.text, contains('401'));
  r.stop();
  _checkPrivacy(r);
}
