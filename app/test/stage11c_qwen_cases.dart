part of 'part4_qwen_live_test.dart';

class _PongTimeout extends FakeSocket {
  _PongTimeout() : super(Uri(), {});
  @override
  int get closeCode => 1001;
}

class _HangingHttp extends FakeHttp implements CancellableWireHttp {
  _HangingHttp(this.status) : super((_) => throw StateError('unexpected request'));
  final int? status;
  final bodies = <StreamController<List<int>>>[];
  final cancelledBodies = <int>[];
  int starts = 0, cancelledRequests = 0;

  @override
  Future<WireResponse> post(Uri url, Map<String, String> headers, String body, {Future<void>? cancelled}) async {
    final attempt = ++starts;
    final token = cancelled!;
    unawaited(token.then((_) => cancelledRequests++));
    if (status == null) {
      await token;
      throw StateError('request aborted');
    }
    final stream = StreamController<List<int>>();
    stream.onCancel = () { if (!stream.isClosed) cancelledBodies.add(attempt); };
    bodies.add(stream);
    return WireResponse(status!, stream.stream);
  }
}

void _reliabilityCases() {
  test('Stop commits voiced Qwen input before the first partial and saves its late translation', () {
    fakeAsync((a) {
      final c = _Call(a, mic: FakeMic(gain: 2)), en = c.english;
      expect(c.session.book.partial, isNull);
      unawaited(c.session.stop());
      c.tick();
      expect(en.audioBytes, 32000 + 3200);
      c.tick(1400);
      expect(c.session.stopped, isFalse);
      _heard(en, 'tail', 'See you', 0, 1000);
      c.tick(50);
      _reply(en, 'tail', 'text.done', '再见');
      _done(en, 'tail');
      c.tick();
      expect(c.session.stopped, isTrue);
      expect(c.journal.record.sentences.single['translated_text'], '再见');
      unawaited(c.stages.close());
      c.tick();
      expect(a.pendingTimers, isEmpty);
    });
  });

  test('a textless speech start is committed at 15 s exactly once with paced, contiguous silence', () {
    fakeAsync((a) {
      final c = _Call(a), en = c.english;
      _event(en, 'input_audio_buffer.speech_started', {'item_id': 'music', 'audio_start_ms': 1000});
      c.tick(14999);
      expect(en.audioBytes, 15900 * 32);
      c.tick(1);
      expect(en.audioBytes, 16100 * 32);
      c.tick(14);
      expect(en.audioBytes, 16100 * 32);
      c.tick(1);
      expect(en.audioBytes, 16200 * 32);
      c.tick(285);
      final packets = en.sent('input_audio_buffer.append').map((m) => base64Decode(m['audio'] as String));
      expect(packets.skip(160).take(12).every((b) => b.length == 3200 && b.every((v) => v == 0)), isTrue);
      expect(packets.elementAt(172).any((v) => v != 0), isTrue);
      _event(en, 'input_audio_buffer.speech_stopped', {'item_id': 'music', 'audio_end_ms': 17200});
      c.tick(1000);
      expect(c.journal.traces('connection').where((e) => e['reason'] == 'speech_cap_commit'), hasLength(1));
      expect(en.audioBytes - c.mandarin.audioBytes, 38400);
      expect(c.session.reconnects, 0);
      c.stop();
      expect(a.pendingTimers, isEmpty);
    });
  });

  test('speech stopped before the cap cancels the textless commit', () => fakeAsync((a) {
    final c = _Call(a), en = c.english;
    _event(en, 'input_audio_buffer.speech_started', {'item_id': 'quiet', 'audio_start_ms': 800});
    c.tick(500);
    _event(en, 'input_audio_buffer.speech_stopped', {'item_id': 'quiet', 'audio_end_ms': 1400});
    c.tick(15000);
    expect(en.audioBytes, c.mandarin.audioBytes);
    c.stop();
  }));

  const rejections = ['data_inspection_failed', 'model repeat output happened', 'response_idle_timeout'];
  for (final (why, failedDone) in [
    for (final reason in rejections) ...[(reason, false), (reason, true)],
    ('failed transcription', false),
  ]) {
    test('$why (failed response.done $failedDone) preserves the peer and the next turn', () => fakeAsync((a) {
      final c = _Call(a), en = c.english, zh = c.mandarin;
      _heard(en, 'bad', '', 0, 700, completed: false);
      _event(en, '$_asr.text', {'item_id': 'bad', 'text': 'Unfinished'});
      c.tick();
      expect(c.session.book.partial, isNotNull);
      if (why == 'failed transcription') {
        _event(en, '$_asr.failed', {'item_id': 'bad', 'error': {'code': 'data_inspection_failed'}});
      } else if (failedDone) {
        _event(en, 'response.done', {'response': {
          'status': 'failed', 'output': [{'id': 'out-bad'}],
          'status_details': {'error': {'message': why}},
        }});
      } else {
        _error(en, why, item: 'out-bad');
      }
      c.tick();
      expect(c.session.book.partial, isNull);
      final s = c.sentences.single;
      expect((s.heard, s.state), ('Unfinished', SentenceState.notTranslated));
      _event(en, '$_asr.completed', {'item_id': 'bad', 'transcript': 'Unfinished sentence'});
      _heard(zh, 'peer', '你好', 0, 600);
      _reply(zh, 'peer', 'text.done', 'Hello');
      _done(zh, 'peer');
      c.tick(500);
      _event(en, '$_asr.completed', {'item_id': 'next', 'transcript': 'Yes'});
      _event(en, 'response.text.done', {'item_id': 'next', 'text': '是的'});
      _event(en, 'response.done', {'item_id': 'next'});
      c.tick();
      expect(c.sentences.map((s) => (s.translation, s.startSample)), [
        (null, 0), ('Hello', 0), ('是的', 16000),
      ]);
      expect(c.session.reconnects, 0);
      expect(en.closed || zh.closed, isFalse);
      c.stop();
      final row = c.journal.record.sentences.first;
      expect((row['heard_text'], row['state']), ('Unfinished sentence', 'not_translated'));
    }));
  }

  for (final why in ['Your speech duration exceeded 30s', ...rejections]) {
    test('socket rejection "$why" never replays the same input into its replacement', () => fakeAsync((a) {
      final c = _Call(a), old = c.english;
      _event(old, 'input_audio_buffer.speech_started', {'item_id': 'bad', 'audio_start_ms': 0});
      _event(old, 'error', {'error': {'message': why, if (why.contains('30s')) 'item_id': 'bad'}});
      c.tick();
      expect(old.closed, isTrue);
      expect(c.session.reconnects, 1);
      expect(c.journal.traces('connection').last['replay_ms'], 0);
      expect([c.english.audioBytes, c.mandarin.audioBytes], [0, 0]);
      c.tick(100);
      expect([c.english.audioBytes, c.mandarin.audioBytes], [3200, 3200]);
      c.stop();
    }));
  }

  test('a dropped pair reports only the four replay packets already on the wire', () => fakeAsync((a) {
    final w = _Wire(), set = w.stages();
    late RecognizerConnection pair;
    unawaited(set.connect(firstSample: 3200).then((p) => pair = p));
    a.flushMicrotasks();
    final cursor = pair as SentCursorConnection;
    int? atDrop;
    pair.events.listen((e) { if (e is ConnectionClosed) atDrop = cursor.lastSentSample; });
    for (var i = 0; i < 12; i++) { pair.send(MicFrame(Uint8List(2560), 3200 + 1280 * i)); }
    expect(cursor.lastSentSample, 8320);
    w.to('zh').drop();
    a.flushMicrotasks();
    expect(atDrop, 8320);
    unawaited(set.close());
    expect(a.pendingTimers, isEmpty);
  }));

  test('transport close hints distinguish a local timeout from peer departure with or without a reason', () {
    expect(socketCloseReason(_PongTimeout()), contains('local keepalive timeout'));
    final socket = FakeSocket(Uri(), {});
    expect(socketCloseReason(socket), contains('without a close code'));
    socket.drop(code: 1001, reason: 'pong timeout');
    expect(socketCloseReason(socket), contains('keepalive timeout'));
    final remote = FakeSocket(Uri(), {})..drop(code: 1001, reason: 'service restart');
    expect(socketCloseReason(remote), contains('closed by the server: 1001 going away'));
    final blank = FakeSocket(Uri(), {})..drop(code: 1001);
    expect(socketCloseReason(blank), contains('closed by the server: 1001 going away'));
  });

  for (final (code, description) in [(1001, 'going away'), (1006, 'abnormal')]) {
    test('the close trace identifies $code as $description', () => fakeAsync((a) {
      final c = _Call(a);
      c.english.drop(code: code);
      c.tick();
      final reason = c.journal.traces('connection').singleWhere((e) => e['state'] == 'closed')['reason'];
      expect(reason, allOf(contains('$code'), contains(description)));
      c.stop();
    }));
  }

  test('omitted or zero counters never rewind the independent token watermarks', () => fakeAsync((a) {
    final c = _Call(a);
    for (final (i, input, output, inDelta, outDelta) in [
      (0, 100, 30, 100, 30), (1, null, 40, 0, 10), (2, 130, null, 30, 0),
      (3, 0, 42, 0, 2), (4, 150, 0, 20, 0), (5, 170, 49, 20, 7),
    ]) {
      _heard(c.english, '$i', 'Hello', i * 150, i * 150 + 100);
      _reply(c.english, '$i', 'text.done', '你好');
      _event(c.english, 'response.done', {'response': {
        'id': 'r-$i', 'usage': {'input_tokens': ?input, 'output_tokens': ?output},
      }});
      c.tick();
      final u = c.sentences.last.usage.translate;
      expect((u.inputTokens, u.outputTokens), (inDelta, outDelta), reason: 'turn $i');
    }
    final total = c.session.meter.totals.translate;
    expect((total.inputTokens, total.outputTokens), (170, 49));
    c.stop();
  }));

  test('covered peer fragments stop at 60 percent, while a simultaneous Mandarin reply is heard', () {
    fakeAsync((a) {
      final set = _SampleDirections(), c = _Call(a, directions: set);
      final peer = set.lanes[Lang.zh]!;
      set.lanes[Lang.en]!.say('Which station?', '哪个车站？', 1000, 10000);
      c.tick();
      peer.say('Train station', '', 7000, 12000); // Exactly 3,000 of 5,000 samples.
      peer.say('안녕하세요', '', 5000, 11500);
      peer.say('在北站。', 'North Station.', 6500, 10000);
      c.tick(1300);
      expect(c.sentences.map((s) => s.translation), ['哪个车站？', 'North Station.']);
      expect(c.journal.traces('ignored').map((e) => e['reason']), List.filled(2, 'duplicate_hearing_covered'));
      expect(c.journal.traces('rehear_request'), isEmpty);
      c.stop();
      expect(a.pendingTimers, isEmpty);
    });
  });

  test('a new peer fragment one sample below 60 percent still gets a hearing', () => fakeAsync((a) {
    final set = _SampleDirections(), events = <RecognizerEvent>[];
    unawaited(set.connect(firstSample: 0).then((pair) => pair.events.listen(events.add)));
    a.flushMicrotasks();
    set.lanes[Lang.en]!.say('Take the train', '坐火车', 1000, 10000);
    a.flushMicrotasks();
    final peer = set.lanes[Lang.zh]!;
    peer.say('the train', '', 7000, 12000);
    peer.say('안녕하세요', '', 7001, 12001);
    a.elapse(const Duration(milliseconds: 350));
    expect(events.whereType<RecognizerIgnored>().single.reason, 'duplicate_hearing_covered');
    expect(events.whereType<LiveFinal>().map((f) => f.text), ['Take the train', '안녕하세요']);
    unawaited(set.close());
    a.flushMicrotasks();
    expect(a.pendingTimers, isEmpty);
  }));

  test('an unbound Qwen peer reply closes both streams one second beyond its 6 s deadline', () {
    fakeAsync((a) {
      final set = _SampleDirections();
      late LiveFinal hearing;
      unawaited(set.connect(firstSample: 0).then((p) => p.events.listen((e) { if (e is LiveFinal) hearing = e; })));
      a.flushMicrotasks();
      set.lanes[Lang.zh]!.say('안녕', 'unused', 0, 6400);
      a.elapse(const Duration(milliseconds: 350));
      final turn = hearing.resolveRehear!(Lang.en)!;
      var done = 0;
      turn.text.listen((_) => fail('unexpected text'), onDone: () => done++);
      turn.audio.listen((_) => fail('unexpected audio'), onDone: () => done++);
      a.elapse(const Duration(milliseconds: 6999));
      expect(done, 0);
      a.elapse(const Duration(milliseconds: 1));
      expect(done, 2);
      expect(a.pendingTimers, isEmpty);
      unawaited(set.close());
      a.flushMicrotasks();
      expect(a.pendingTimers, isEmpty);
    });
  });

  test('a cancellable response delivers the whole text within the last body tick', () => fakeAsync((a) {
    final body = StreamController<List<int>>(sync: true), cancel = Completer<void>();
    final response = WireResponse(200, body.stream).cancelOn(cancel.future);
    String? text;
    unawaited(response.text().then((value) => text = value));
    final bytes = utf8.encode('你好');
    body..add(bytes.sublist(0, 2))..add(bytes.sublist(2));
    unawaited(body.close());
    a.flushMicrotasks();
    expect(text, '你好');
    cancel.complete();
    a.flushMicrotasks();
    expect(a.pendingTimers, isEmpty);
  }));

  test('a cancellable response forwards pause, resume and early cancellation to its body', () => fakeAsync((a) {
    final body = StreamController<List<int>>(sync: true), cancel = Completer<void>();
    final sub = WireResponse(200, body.stream).cancelOn(cancel.future).body.listen(null);
    sub.pause();
    expect(body.isPaused, isTrue);
    sub.resume();
    expect(body.isPaused, isFalse);
    unawaited(sub.cancel());
    expect(body.hasListener, isFalse);
    cancel.complete();
    a.flushMicrotasks();
    expect(a.pendingTimers, isEmpty);
  }));

  test('Qwen flash try one can win at 3.5 s and immediately release the second HTTP body', () => fakeAsync((a) {
    final http = _HangingHttp(200), c = _Call(a, http: http);
    _heard(c.mandarin, 'a', 'ภาษาไทย', 0, 700); // ordinary pinned retry, outside parallel Korean recovery
    _reply(c.mandarin, 'a', 'text.done', 'Hello');
    _done(c.mandarin, 'a');
    c.tick(350);
    expect(http.starts, 1);
    c.tick(3000);
    expect((http.starts, http.cancelledRequests), (2, 0));
    c.tick(500);
    expect(http.bodies.every((body) => body.hasListener), isTrue);
    http.bodies.first.add(utf8.encode('{"choices":[{"message":{"content":"你好"}}]}'));
    unawaited(http.bodies.first.close());
    c.tick();
    final s = c.sentences.single, trace = c.journal.traces('rehear_request').single;
    expect((s.heard, s.translation, s.reheard), ('你好', 'Hello', true));
    expect((trace['outcome'], trace['attempts'], trace['ms']), ('ok', 2, 3500));
    expect(http.cancelledBodies, [2]);
    expect(http.bodies.last.hasListener, isFalse);
    c.stop();
    expect(a.pendingTimers, isEmpty);
  }));

  for (final status in [null, 200, 503]) {
    for (final stop in [true, false]) {
      test('Qwen re-hearing cancels both pending requests ($status, Stop $stop)', () {
        fakeAsync((a) {
          final http = _HangingHttp(status), c = _Call(a, http: http);
          _heard(c.mandarin, 'bad', 'ภาษาไทย', 0, 700);
          _done(c.mandarin, 'bad');
          c.tick(350);
          expect(c.session.deadlines.rehear, const Duration(seconds: 3));
          expect(http.starts, 1);
          c.tick(2999);
          expect((http.starts, http.cancelledRequests), (1, 0));
          c.tick(1);
          expect((http.starts, http.cancelledRequests), (2, 0));
          if (stop) unawaited(c.session.stop());
          c.tick(stop ? 1499 : 2999);
          expect(http.cancelledRequests, 0);
          c.tick(1);
          expect((http.starts, http.cancelledRequests), (2, 2));
          expect(http.cancelledBodies, status == null ? isEmpty : unorderedEquals([1, 2]));
          expect(c.journal.traces('rehear_request').single['outcome'], stop ? 'cancelled' : 'timeout');
          c.stop();
          expect(a.pendingTimers, isEmpty);
        });
      });
    }
  }
}
