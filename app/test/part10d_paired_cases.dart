part of 'part4_qwen_live_test.dart';

// Inject candidates at sample precision. Qwen's wire timestamps alone only resolve multiples of 16 samples.
class _SampleSocket implements LiveDirectionSocket {
  _SampleSocket(this.lang);
  final Lang lang;
  final input = StreamController<RecognizerEvent>();
  void Function()? drained;
  @override
  bool closed = false;
  @override
  Stream<RecognizerEvent> get events => input.stream;
  @override
  void send(MicFrame frame) {}
  @override
  void commit() {}
  @override
  void sendFinish() {}
  @override
  void detachAndDrain(void Function() done) { drained = done; }
  @override
  void lost(Object reason) { unawaited(close()); }
  @override
  Future<void> close() async {
    if (!closed) { closed = true; unawaited(input.close()); }
  }

  void say(String heard, String translation, int start, int end) {
    final reply = LiveTurnChannel()..addText(translation, whole: true)..close();
    input.add(SocketCandidate(lang, reply, heard, startSample: start, endSample: end));
    drained?.call();
  }
}

class _SampleDirections extends QwenLiveSet {
  _SampleDirections() : super(_endpoint, http: FakeHttp((_) => throw StateError('unexpected re-hearing')));
  final lanes = <Lang, _SampleSocket>{};
  @override
  Future<void> openDirection(Lang source, int firstSample, void Function(LiveDirectionSocket) attach) async {
    attach(lanes[source] = _SampleSocket(source));
  }
}

void _pairedCases() {
  const both = DirectionFilter.both, you = DirectionFilter.you, them = DirectionFilter.them;
  const locked = VoicePolicy(cloneSelfEnToZh: true, selfVoiceId: 'fixture-enrolled');
  const shared = VoicePolicy(cloneSelfEnToZh: true, selfVoiceId: 'fixture-enrolled', otherSpeakerConsent: true);

  for (final (firstEnd, replyStart, replyEnd) in [(24000, 16000, 24000), (24000, 17500, 34000),
      (24000, 23984, 34000), (24000, 25600, 34000), (48000, 44800, 54400)]) {
    test('a separately owned reply at $replyStart survives a missed peer final ending at $firstEnd', () {
      fakeAsync((a) {
        final set = _SampleDirections(), c = _Call(a, directions: set);
        c.tick(firstEnd == 24000 ? 1500 : 2500);
        expect(c.session.sampleClock.samples, firstEnd == 24000 ? 40000 : 56000);
        set.lanes[Lang.en]!.say('Which city?', '哪个城市？', 16000, firstEnd);
        c.tick();
        set.lanes[Lang.zh]!.say('在波士顿见我。', 'Meet me in Boston.', replyStart, replyEnd);
        c.tick();
        expect(c.sentences.map((s) => (s.lang, s.translation)), [(Lang.en, '哪个城市？'), (Lang.zh, 'Meet me in Boston.')]);
        expect(c.journal.traces('ignored'), isEmpty);
        c.stop();
      });
    });
  }

  test('ignoring a peer at the same start keeps the other live partial visible and open through Stop', () {
    fakeAsync((a) {
      final set = _SampleDirections(), c = _Call(a, directions: set, mic: FakeMic()..silenced = true);
      final en = set.lanes[Lang.en]!, zh = set.lanes[Lang.zh]!;
      zh.input.add(const PartialText('你好', startSample: 4000));
      c.tick();
      en.input.add(const PartialText('Ready', startSample: 4000));
      c.tick();
      zh.say('[noise]', '', 4000, 8000);
      c.tick();
      expect(c.journal.traces('ignored').single['reason'], 'no_speech');
      expect(c.session.book.partial?.text, 'Ready');
      unawaited(c.session.stop());
      c.tick(300);
      expect(c.session.stopped, isFalse);
      en.say('Ready?', '准备好了吗', 4000, 8000);
      c.tick();
      expect(c.session.stopped, isTrue);
      expect(c.journal.record.sentences.single['translated_text'], '准备好了吗');
      unawaited(set.close());
    });
  });

  test('same-speaker overlapping starts join the live card and the recorded card in capture order', () {
    fakeAsync((a) {
      final set = _SampleDirections(), c = _Call(a, directions: set);
      final en = set.lanes[Lang.en]!, book = c.session.book;
      en.say('First', '第一', 4000, 9000);
      c.tick();
      en.input.add(const PartialText('Next', startSample: 8800));
      c.tick();
      expect(book.partialJoinsLast(), isTrue);
      en.say('Next', '下一个', 8800, 12000);
      c.tick();
      expect(book.turns.single.heard, 'First Next');
      en.input.add(const PartialText('Earlier', startSample: 3000));
      c.tick();
      expect(book.partialJoinsLast(), isFalse);
      en.say('Earlier', '更早', 3000, 4500);
      c.tick();
      expect(book.turns.map((t) => t.heard), ['Earlier', 'First Next']);
      c.stop();
      expect(_readHistory(c).sentences.map((s) => s['turn_id']), ['t2', 't1', 't1']);
    });
  });

  test('40 alternating speakers retain every reply across peer skips, jitter and mid-utterance handovers', () {
    fakeAsync((a) {
      final random = math.Random(1102), set = _SampleDirections(), mic = FakeMic();
      final c = _Call(a, directions: set, mic: mic);
      final expected = <(int, Lang, String, String)>[];
      var end = 16000, duplicates = 0, handovers = 0;
      for (var i = 0; i < 40; i++) {
        if (i == 39) mic.silenced = true; // No unconfirmed microphone speech beyond the last scripted final.
        final lang = i.isEven ? Lang.en : Lang.zh;
        final start = end + (i.isEven ? 1600 : -1);
        end = start + 5000 + random.nextInt(4000);
        final heard = i.isEven ? 'Question $i' : '回答$i', answer = i.isEven ? '问题$i' : 'Answer $i';
        expected.add((start, lang, heard, answer));
        final owner = set.lanes[lang]!, peer = set.lanes[lang.other]!;
        c.tick(math.max(0, (end + 1599) ~/ 1600 * 100 - a.elapsed.inMilliseconds));
        owner.input.add(PartialText(heard, startSample: start));
        c.tick();
        if (i % 9 == 8) {
          set.handoverDirection(lang, owner);
          handovers++;
        }
        final peerReports = random.nextBool(), peerFirst = random.nextBool();
        void secondHearing() {
          duplicates++;
          peer.input.add(PartialText(heard, startSample: start - 16));
          peer.say(heard, 'unused', start - 16, end - 16);
        }
        if (peerReports && peerFirst) secondHearing();
        c.tick(random.nextInt(220));
        owner.say(heard, answer, start, end);
        c.tick(random.nextInt(80));
        if (peerReports && !peerFirst) secondHearing();
        c.tick();
      }
      expect(handovers, greaterThan(0));
      expect(duplicates, inExclusiveRange(0, 40));
      expect(c.sentences.map((s) => (s.startSample, s.lang, s.heard, s.translation)), expected);
      expect(c.session.book.totalTurns, 40);
      final ignored = c.journal.traces('ignored');
      expect(ignored, hasLength(duplicates));
      expect(ignored.every((row) => (row['reason'] as String).isNotEmpty), isTrue);
      expect(c.session.book.partial, isNull);
      c.tick(16000);
      expect(c.journal.traces('commit'), isEmpty);
      unawaited(c.session.stop());
      c.tick();
      expect(c.session.stopped, isTrue);
      unawaited(set.close());
      c.tick();
      expect(a.pendingTimers, isEmpty);
    });
  });

  for (final live in [false, true]) {
    test('the recognition link accepts both languages at identical offsets, live=$live', () {
      fakeAsync((a) {
        final set = _SampleDirections(), c = _Call(a, directions: set);
        for (final lang in [Lang.en, Lang.zh, Lang.en]) {
          final text = live ? '12' : (lang == Lang.en ? 'Hello' : '你好');
          final f = FinalSentence(text, startSample: 4000, endSample: 8000);
          final decision = LanguageDecision(Verdict.decided, lang: lang, reason: 'label');
          set.lanes[lang]!.input.add(live ? LiveFinal(f, {}, null, decision: decision) : f);
        }
        c.tick();
        expect(c.sentences.map((s) => s.lang), [Lang.en, Lang.zh]);
        expect(c.journal.traces('duplicate_final'), hasLength(1));
        expect(c.session.book.contextFor(c.sentences.last), isEmpty);
        c.stop();
      });
    });
  }

  test('a 0..8000 final after 64000..72000 keeps the live cards, context and folded journal in capture order', () {
    fakeAsync((a) {
      final set = _SampleDirections(), c = _Call(a, directions: set);
      c.tick(4000);
      set.lanes[Lang.en]!.say('Later words', '后面', 64000, 72000);
      c.tick();
      set.lanes[Lang.zh]!.say('早上好', 'Good morning', 0, 8000);
      c.tick();
      expect(c.sentences.map((s) => (s.startSample, s.endSample)), [(0, 8000), (64000, 72000)]);
      final book = c.session.book;
      expect(book.contextFor(c.sentences.first), isEmpty);
      expect(book.contextFor(c.sentences.last).single.heard, '早上好');
      expect(book.lastLang, Lang.en);
      c.stop();
      expect(_readHistory(c).sentences.map((r) => r['heard_text']), ['早上好', 'Later words']);
    });
  });

  test('a late interjection splits a joined card, including its already journaled suffix', () {
    fakeAsync((a) {
      final set = _SampleDirections(), c = _Call(a, directions: set);
      final en = set.lanes[Lang.en]!;
      en.say('First', '第一', 0, 4000);
      en.say('Last', '最后', 9000, 12000);
      c.tick();
      expect(c.session.book.turns.single.sentences, hasLength(2));
      set.lanes[Lang.zh]!.say('插话', 'Interjection', 4500, 6500);
      c.tick();
      final turns = c.session.book.turns;
      expect(turns.map((t) => t.heard), ['First', '插话', 'Last']);
      expect(c.session.book.contextFor(c.sentences[1]).single.heard, 'First');
      c.stop();
      expect(_readHistory(c).sentences.map((r) => r['turn_id']), turns.map((t) => t.id));
    });
  });

  test('a 6.4 s handshake replays the last 1.5 s on both sockets; a later outage retains the full gap', () {
    fakeAsync((a) {
      final mic = FakeMic(frameMs: 80, gain: 2);
      final c = _Call(a, mic: mic, onUpdate: (_) {});
      c.tick(5400); // _Call has already advanced the first second.
      mic.away = true;
      void ready() {
        for (final socket in [c.english, c.mandarin]) { _event(socket, 'session.updated'); }
        c.tick();
      }
      List<int> packetCounts() =>
          [for (final socket in [c.english, c.mandarin]) socket.sent('input_audio_buffer.append').length];
      expect(packetCounts(), [0, 0]);
      ready();
      final opened = c.journal.traces('connection').where((t) => t['state'] == 'open');
      expect((opened.single['first_sample'], opened.single['replay_ms']), (78400, 1500));
      expect(packetCounts(), [4, 4]);
      for (var packets = 5; packets <= 19; packets++) {
        c.tick(14);
        expect(packetCounts(), [packets - 1, packets - 1]);
        c.tick(1);
        expect(packetCounts(), [packets, packets]);
      }
      void checkAudio(FakeSocket socket, int bytes) {
        final pcm = BytesBuilder();
        for (final m in socket.sent('input_audio_buffer.append')) { pcm.add(base64Decode(m['audio'] as String)); }
        expect(pcm.length, bytes);
        expect(badSamples(MicFrame(pcm.takeBytes(), 78400), gain: 2), 0);
      }
      for (final s in [c.english, c.mandarin]) { checkAudio(s, 48000); }

      c.english.drop();
      c.tick();
      mic.away = false;
      c.tick(2000);
      mic.away = true;
      ready();
      expect((opened.last['first_sample'], opened.last['replay_ms']), (78400, 3500));
      expect(packetCounts(), [4, 4]);
      unawaited(c.session.stop());
      c.tick(600); // The remaining 40 frames drain at 15 ms each within Stop's grace.
      expect(c.session.stopped, isFalse, reason: 'the voiced tail still awaits its first final');
      for (final s in [c.english, c.mandarin]) {
        expect(s.audioBytes, 112000 + 3200);
        final micBytes = BytesBuilder();
        for (final m in s.sent('input_audio_buffer.append').take(44)) {
          micBytes.add(base64Decode(m['audio'] as String));
        }
        expect(badSamples(MicFrame(micBytes.takeBytes(), 78400), gain: 2), 0);
      }
      c.tick(900);
      expect(c.session.stopped, isTrue);
      unawaited(c.stages.close());
      a.flushMicrotasks();
      expect(a.pendingTimers, isEmpty);
    });
  });

  test('live frames go immediately while a new direction paces its backlog, commit and handover in order', () {
    fakeAsync((a) {
      var ack = true;
      final w = _Wire(onUpdate: (s) { if (ack) _event(s, 'session.updated'); });
      final set = QwenLiveSet(_endpoint, open: w.sockets.open, http: w.http, directionFilter: you);
      late RecognizerConnection pair;
      unawaited(set.connect(firstSample: 0).then((p) => pair = p));
      a.flushMicrotasks();
      final live = w.to('zh');
      ack = false;
      set.updateVoicePolicy(const VoicePolicy(), both);
      void send(int n) => pair.send(MicFrame(Uint8List(2560)..[0] = n, (n - 1) * 1280));
      for (var n = 1; n <= 8; n++) {
        a.elapse(const Duration(milliseconds: 80));
        send(n);
        expect(live.audioBytes, n * 2560);
      }
      final lateSocket = w.to('en');
      List<int> tags() => [for (final m in lateSocket.sent('input_audio_buffer.append'))
        base64Decode(m['audio'] as String).first];
      expect(tags(), isEmpty);
      _event(lateSocket, 'session.updated');
      a.flushMicrotasks();
      expect(tags(), [1, 2, 3, 4]);
      pair.commit();
      send(9);
      set.updateVoicePolicy(const VoicePolicy(), you);
      a.elapse(const Duration(milliseconds: 59));
      expect(tags(), [1, 2, 3, 4, 5, 6, 7]);
      final silence = List.filled(12, 0); // Each Qwen commit adds 1.2 s of silence.
      a.elapse(const Duration(milliseconds: 1));
      expect(tags(), [1, 2, 3, 4, 5, 6, 7, 8, 0]);
      a.elapse(const Duration(milliseconds: 165));
      expect(tags(), [1, 2, 3, 4, 5, 6, 7, 8, ...silence]);
      a.elapse(const Duration(milliseconds: 210));
      expect(tags(), [1, 2, 3, 4, 5, 6, 7, 8, ...silence, 9, ...silence]);
      expect(lateSocket.closed, isTrue);
      unawaited(set.close());
      a.flushMicrotasks();
      expect(a.pendingTimers, isEmpty);
    });
  });

  for (final action in ['revoke', 'loss', 'close']) {
    test('a paced socket discards queued microphone frames and timers on $action', () {
      fakeAsync((a) {
        final w = _Wire(), set = QwenLiveSet(_endpoint, http: w.http, open: w.sockets.open,
            directionFilter: them, voicePolicy: shared);
        late RecognizerConnection pair;
        unawaited(set.connect(firstSample: 0).then((p) => pair = p));
        a.flushMicrotasks();
        final socket = w.to('en');
        for (var n = 0; n < 9; n++) { pair.send(MicFrame(Uint8List(2560), n * 1280)); }
        expect(socket.audioBytes, 4 * 2560);
        switch (action) {
          case 'revoke': set.updateVoicePolicy(locked, them);
          case 'loss': socket.drop();
          case 'close': unawaited(set.close());
        }
        a.flushMicrotasks();
        expect(socket.closed, isTrue);
        expect(socket.audioBytes, 4 * 2560);
        expect(a.pendingTimers, isEmpty);
        unawaited(set.close());
      });
    });
  }

  for (final (dir, target, phrase) in [(you, 'zh', 'OK'), (them, 'en', '好的')]) {
    test('${dir.name} sends microphone frames on precisely one socket and discards the opposite hearing', () {
      fakeAsync((a) {
        final w = _Wire(), set = QwenLiveSet(_endpoint, http: w.http, open: w.sockets.open,
            voicePolicy: shared, directionFilter: dir);
        late RecognizerConnection pair;
        final finals = <LiveFinal>[];
        unawaited(set.connect(firstSample: 4000).then((p) {
          pair = p;
          p.events.where((e) => e is LiveFinal).cast<LiveFinal>().listen(finals.add);
        }));
        a.flushMicrotasks();
        expect(w.sockets.opened, [w.to(target)]);
        final only = w.sockets.opened.single;
        pair.send(MicFrame(Uint8List(16000), 4000));
        expect(only.audioBytes, 16000);
        _heard(only, 'no', dir == you ? '你好' : 'Hello', 0, 200);
        _heard(only, 'yes', phrase, 240, 490);
        a.flushMicrotasks();
        expect(finals.single.text, phrase);
        expect(finals.single.turn, isA<LiveTurnChannel>());
        expect(set.setup['clone_self'], dir == you);
        expect(set.setup['clone_other'], dir == them);
        unawaited(set.close());
        a.elapse(const Duration(seconds: 7));
        expect(a.pendingTimers, isEmpty);
      });
    });
  }

  test('Stop finishes at the same clock time after an idle Qwen Both to You switch', () {
    fakeAsync((a) {
      final c = _Call(a), old = c.mandarin;
      _heard(old, 'prior', '你好', 0, 1000); // The retiring socket has finished all recorded speech.
      _reply(old, 'prior', 'text.done', 'Hello');
      _done(old, 'prior');
      c.tick();
      expect(c.sentences.single.translation, 'Hello');
      c.stages.updateVoicePolicy(const VoicePolicy(), you);
      c.session.setDirectionFilter(you);
      unawaited(c.session.stop());
      c.tick();
      expect(old.closed, isTrue);
      expect(c.session.stopped, isTrue);
      expect(c.journal.finished, isTrue);
      unawaited(c.stages.close());
    });
  });

  test('Both to You to Both keeps enrolled English alive, drains Mandarin and resumes at fresh samples', () {
    fakeAsync((a) {
      final w = _Wire(), set = QwenLiveSet(_endpoint, http: w.http, open: w.sockets.open, voicePolicy: locked);
      late RecognizerConnection pair;
      final finals = <LiveFinal>[];
      unawaited(set.connect(firstSample: 0).then((p) {
        pair = p;
        p.events.where((e) => e is LiveFinal).cast<LiveFinal>().listen(finals.add);
      }));
      a.flushMicrotasks();
      final en = w.to('zh'), zh = w.to('en');
      final voiced = Int16List(8000)..fillRange(0, 8000, 3072);
      pair.send(MicFrame(voiced.buffer.asUint8List(), 0));
      set.updateVoicePolicy(locked, you);
      final committed = zh.audioBytes;
      expect(committed, greaterThan(16000));
      pair.send(MicFrame(Uint8List(8000), 8000));
      a.elapse(Duration.zero); // No speech_started has arrived for the pre-switch voice yet.
      expect((en.audioBytes, zh.audioBytes, zh.closed), (24000, committed, false));
      _heard(zh, 'old', '你好', 20, 500);
      _done(zh, 'old');
      a.elapse(Duration.zero);
      expect((finals.single.text, finals.single.allowedBeforeHandover), ('你好', true));
      expect(zh.closed, isTrue);
      set.updateVoicePolicy(locked, both);
      a.flushMicrotasks();
      expect(w.sockets.opened, hasLength(3));
      expect(w.to('zh'), same(en));
      expect(w.to('en').audioBytes, 0);
      pair.send(MicFrame(Uint8List(4000), 12000));
      _heard(w.to('en'), 'fresh', '再见', 0, 100);
      a.flushMicrotasks();
      expect(finals.last.startSample, 12000);
      expect(en.audioBytes, 28000);
      unawaited(set.close());
      a.flushMicrotasks();
    });
  });

  for (final first in [Lang.en, Lang.zh]) {
    test('both owned acknowledgments publish without delay and a peer hearing of the first is ignored ($first)', () {
      fakeAsync((a) {
        final c = _Call(a), time = a.elapsed;
        final expected = <(Lang, String)>[];
        for (final lang in [first, first.other]) {
          final socket = lang == Lang.en ? c.english : c.mandarin;
          _heard(socket, 'a', lang == Lang.en ? 'Okay' : '好的', lang == first ? 100 : 170, 700);
          final answer = lang == Lang.en ? '好' : 'OK';
          _reply(socket, 'a', 'text.done', answer);
          _done(socket, 'a');
          a.flushMicrotasks();
          expected.add((lang, answer));
          expect(c.sentences.map((s) => (s.lang, s.translation)), expected);
          expect(a.elapsed, time);
        }
        final peer = first == Lang.en ? c.mandarin : c.english;
        _heard(peer, 'repeat', first == Lang.en ? 'All right' : '好啊', 110, 690);
        a.flushMicrotasks();
        expect(c.sentences.map((s) => (s.lang, s.translation)), expected);
        expect(c.journal.traces('ignored').single['reason'], 'duplicate_hearing_covered');
        c.stop();
        expect(a.pendingTimers, isEmpty);
      });
    });
  }

  test('two disagreements trigger one pinned hearing with the corrected language’s exact streams', () {
    fakeAsync((a) {
      final http = FakeHttp((_) => answer(200, ['{"choices":[{"message":{"content":"你好"}}]}']));
      final c = _Call(a, http: http);
      _heard(c.english, 'left', '你好啊', 30, 620);
      _reply(c.english, 'left', 'text.done', '不要用这个');
      _done(c.english, 'left');
      c.tick(300);
      expect(c.sentences, isEmpty);
      _heard(c.mandarin, 'right', 'Hello there', 90, 670);
      _reply(c.mandarin, 'right', 'text.done', 'Hello');
      _reply(c.mandarin, 'right', 'audio.delta', base64Encode([42, 0]));
      _done(c.mandarin, 'right');
      c.tick(50);
      expect(http.requests, hasLength(1));
      final s = c.sentences.single;
      expect((s.lang, s.heard, s.translation, s.reheard), (Lang.zh, '你好', 'Hello', true));
      expect(c.journal.clips['${s.id}_voice']?.$2, [42, 0]);
      c.stop();
    });
  });

  test('two fragments inside the owning socket’s whole sentence make one card and two explained discards', () {
    fakeAsync((a) {
      final set = _SampleDirections(), c = _Call(a, directions: set);
      set.lanes[Lang.en]!.say('See you tomorrow', '明天见', 1000, 14000);
      c.tick();
      set.lanes[Lang.zh]!.say('See you', 'unused', 1000, 6400);
      set.lanes[Lang.zh]!.say('tomorrow', 'unused', 6500, 14000);
      c.tick(1300);
      expect(c.sentences.single.translation, '明天见');
      expect(c.journal.traces('ignored'), hasLength(2));
      c.stop();
    });
  });

  test('a cut retiring candidate yields to the full active hearing of speech continuing past the cutoff', () {
    fakeAsync((a) {
      final set = _SampleDirections(), c = _Call(a, directions: set), old = set.lanes[Lang.zh]!;
      set.updateVoicePolicy(const VoicePolicy(), you);
      c.session.setDirectionFilter(you);
      c.tick(100); // The same voiced stretch continues beyond the 16000-sample handover.
      old.say('请', 'Wrong cut reply', 8000, 16000);
      c.tick();
      set.lanes[Lang.en]!.say('Please take a seat', '请坐', 8000, 17600);
      c.tick();
      expect(c.sentences.single.translation, '请坐');
      c.stop();
    });
  });

  for (final offPair in [false, true]) {
    test('a parked candidate expires exactly once and a late pinned peer can supply the voice ($offPair)', () {
      fakeAsync((a) {
        final http = FakeHttp((_) => answer(200, ['{"choices":[{"message":{"content":"Hello"}}]}']));
        final c = _Call(a, http: http);
        _heard(c.mandarin, 'a', offPair ? 'ภาษาไทย' : 'Wrong side', 100, 700);
        c.tick((offPair ? 350 : 1200) - 1);
        expect(c.sentences, isEmpty);
        c.tick(1);
        expect(c.sentences.single.heard, 'Hello');
        _heard(c.english, 'b', 'Hello', 110, 690);
        _reply(c.english, 'b', 'text.done', '你好');
        _reply(c.english, 'b', 'audio.delta', base64Encode([1, 8]));
        _done(c.english, 'b');
        c.tick(50);
        expect(c.sentences.single.translation, '你好');
        expect(c.journal.clips['s1_voice']?.$2, [1, 8]);
        expect(http.requests, hasLength(1));
        c.stop();
        expect(a.pendingTimers, isEmpty);
      });
    });
  }

  test('a disjoint Mandarin final ends an unresolved pin without giving Turn right to Turn left', () {
    fakeAsync((a) {
      final http = FakeHttp((r) => r.json['model'] == 'qwen3-asr-flash'
          ? answer(200, ['{"choices":[{"message":{"content":"左转"}}]}'])
          : answer(200, ['data: {"choices":[{"delta":{"content":"Turn left"}}]}\n\ndata: [DONE]\n\n']));
      final c = _Call(a, http: http);
      c.wire.sockets.onOpen = (s) {
        s.onJson = (s, m) {
          if (m['type'] == 'session.update') _event(s, 'session.updated');
          if (m['type'] == 'input_text_buffer.commit') {
            _event(s, 'response.audio.delta', {'delta': base64Encode([23, 0])});
            _event(s, 'response.done');
          }
        };
      };
      _heard(c.english, 'left', '左转', 100, 350);
      _done(c.english, 'left');
      c.tick(1200);
      final first = c.sentences.single;
      expect((first.heard, first.reheard, first.startSample, first.endSample), ('左转', true, 1600, 5600));
      expect(first.state.isFinal, isFalse);

      _heard(c.mandarin, 'right', '右转', 450, 750);
      _reply(c.mandarin, 'right', 'text.done', 'Turn right');
      _reply(c.mandarin, 'right', 'audio.delta', base64Encode([42, 0]));
      _done(c.mandarin, 'right');
      c.tick(100);
      expect((first.translation, first.state), ('Turn left', SentenceState.played));
      expect(c.session.book.turns.map((t) => t.heard), ['左转', '右转']);
      final second = c.sentences.last;
      expect((second.startSample, second.endSample, second.translation), (7200, 12000, 'Turn right'));
      expect(c.journal.clips['s1_voice']?.$2, [23, 0]);
      expect(c.journal.clips['s2_voice']?.$2, [42, 0]);
      expect(c.session.inFlight, 0);
      expect(http.requests.map((r) => r.json['model']), ['qwen3-asr-flash', 'qwen-mt-flash']);
      c.stop();
      expect(c.journal.record.sentences.map((r) => r['translated_text']), ['Turn left', 'Turn right']);
      expect(a.pendingTimers, isEmpty);
    });
  });

  test('a keyless correction matches only the pending socket and its original sample bounds', () {
    fakeAsync((a) {
      final set = _SampleDirections(), c = _Call(a, directions: set);
      final zh = set.lanes[Lang.zh]!;
      zh.say('안녕', 'Hello', 1600, 5600);
      c.tick(100);
      set.lanes[Lang.en]!.input.add(const TranscriptRevision('Hi', startSample: 1600, endSample: 5600, lang: Lang.en));
      zh.input.add(const TranscriptRevision('晚安', startSample: 1600, endSample: 5601, lang: Lang.zh));
      c.tick();
      expect(c.sentences, isEmpty);
      zh.input.add(const TranscriptRevision('你好', startSample: 1600, endSample: 5600, lang: Lang.zh));
      c.tick();
      expect((c.sentences.single.heard, c.sentences.single.translation), ('你好', 'Hello'));
      c.tick(350);
      expect(c.journal.traces('rehear_request'), isEmpty);
      c.stop();
    });
  });

  test('Mandarin reported on the opposite socket waits for its translating peer at 900 ms', () {
    fakeAsync((a) {
      final c = _Call(a);
      _heard(c.english, 'early', '你好', 100, 700);
      c.tick(900);
      expect(c.sentences, isEmpty);
      expect(c.wire.http.requests, isEmpty);
      _heard(c.mandarin, 'peer', '你好', 130, 720);
      _reply(c.mandarin, 'peer', 'text.done', 'Hello');
      _reply(c.mandarin, 'peer', 'audio.delta', base64Encode([33, 0]));
      _done(c.mandarin, 'peer');
      c.tick();
      final s = c.sentences.single;
      expect((s.lang, s.translation, s.reheard), (Lang.zh, 'Hello', false));
      c.tick(350);
      expect(c.journal.clips['${s.id}_voice']?.$2, [33, 0]);
      expect(c.wire.http.requests, isEmpty);
      c.stop();
    });
  });

  test('a clear peer wins over a parked off-pair hearing with no pinned request', () {
    fakeAsync((a) {
      final c = _Call(a);
      _heard(c.mandarin, 'a', 'ภาษาไทย', 100, 700);
      c.tick(250);
      _heard(c.english, 'b', 'Hello', 150, 720);
      _reply(c.english, 'b', 'text.done', '你好');
      _done(c.english, 'b');
      c.tick(700);
      expect(c.sentences.single.translation, '你好');
      expect(c.wire.http.requests, isEmpty);
      c.stop();
    });
  });

  test('a pinned hearing uses the peer that captured the audio across a voice handover', () {
    fakeAsync((a) {
      final http = FakeHttp((_) => answer(200, ['{"choices":[{"message":{"content":"Hello"}}]}']));
      final c = _Call(a, http: http), old = c.english;
      _heard(c.mandarin, 'a', 'ภาษาไทย', 100, 750);
      c.tick(150);
      c.stages.updateVoicePolicy(locked, both);
      c.tick(200);
      expect(c.sentences.single.reheard, isTrue);
      _heard(old, 'peer', 'Hello', 120, 740);
      _reply(old, 'peer', 'text.done', '你好');
      _reply(old, 'peer', 'audio.delta', base64Encode([27, 0]));
      _done(old, 'peer');
      c.tick(100);
      expect(c.sentences.single.translation, '你好');
      expect(c.journal.clips['s1_voice']?.$2, [27, 0]);
      c.stop();
    });
  });

  test('nearby VAD boundaries match across sockets, while a 250 ms gap separates new speech', () {
    fakeAsync((a) {
      final c = _Call(a);
      _heard(c.english, 'first', 'First', 40, 220);
      _heard(c.mandarin, 'same', 'First', 240, 320); // A near, disjoint non-owner hearing of the first words.
      _heard(c.mandarin, 'later', '开始', 570, 800);
      c.tick();
      expect(c.sentences.map((s) => s.heard), ['First', '开始']);
      c.stop();
    });
  });

  for (final action in ['revoke', 'loss', 'close']) {
    test('a parked hearing from a retired consent slot cannot fire after $action', () {
      fakeAsync((a) {
        final c = _Call(a);
        c.stages.updateVoicePolicy(shared, both);
        c.tick(1000);
        _heard(c.mandarin, 'parked', 'Hello', 50, 600);
        c.tick(150);
        switch (action) {
          case 'revoke':
            final en = c.english;
            c.stages.updateVoicePolicy(locked, both);
            _heard(en, 'peer', 'Hello', 60, 640);
            _reply(en, 'peer', 'text.done', '你好');
            _done(en, 'peer');
          case 'loss':
            c.mandarin.drop();
          case 'close':
            unawaited(c.stages.close());
        }
        c.tick(1200);
        expect(c.wire.http.requests, isEmpty);
        expect(c.sentences.map((s) => s.translation), action == 'revoke' ? ['你好'] : isEmpty);
        c.stop();
        c.tick(7000);
        expect(a.pendingTimers, isEmpty);
      });
    });
  }

  test('revoking Mandarin consent preserves an already speaking enrolled English socket', () {
    fakeAsync((a) {
      final c = _Call(a);
      c.stages.updateVoicePolicy(shared, both);
      c.tick(1000);
      final en = c.english, zh = c.mandarin, opened = c.wire.sockets.opened.length;
      _heard(en, 'self', 'First phrase', 0, 300);
      _reply(en, 'self', 'audio.delta', base64Encode([7, 0]));
      _heard(zh, 'other', '晚安', 650, 940);
      c.tick();
      c.stages.updateVoicePolicy(locked, both);
      c.tick();
      expect((en.closed, zh.closed, c.wire.sockets.opened.length), (false, true, opened + 1));
      expect(c.english, same(en));
      _reply(en, 'self', 'text.done', '第一句');
      _reply(en, 'self', 'audio.delta', base64Encode([9, 0]));
      _done(en, 'self');
      c.tick(200);
      expect((c.sentences.first.translation, c.sentences.first.state), ('第一句', SentenceState.played));
      expect(c.journal.clips['s1_voice']?.$2, [7, 0, 9, 0]);
      expect(c.sentences.last.state, SentenceState.notTranslated);
      c.stop();
    });
  });

  test('Stop receives a retiring final even after its live partial was cleared at the cutoff', () {
    fakeAsync((a) {
      final c = _Call(a), old = c.mandarin;
      _heard(old, 'last', '', 120, 1000, completed: false);
      _event(old, '$_asr.delta', {'item_id': 'last', 'delta': '再'});
      c.tick();
      c.stages.updateVoicePolicy(const VoicePolicy(), you);
      c.session..setDirectionFilter(you)..link.discardBufferedAudio();
      unawaited(c.session.stop());
      c.tick(900);
      expect((old.closed, c.session.stopped), (false, false));
      _event(old, '$_asr.completed', {'item_id': 'last', 'transcript': '再见'});
      _reply(old, 'last', 'text.done', 'Goodbye');
      _done(old, 'last');
      c.tick(50);
      expect(c.journal.record.sentences.single['translated_text'], 'Goodbye');
      expect(c.session.stopped, isTrue);
      unawaited(c.stages.close());
      c.tick(6000);
      expect(a.pendingTimers, isEmpty);
    });
  });
}
