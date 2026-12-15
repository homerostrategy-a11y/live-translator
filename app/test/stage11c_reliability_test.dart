import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/audio/mixer.dart';
import 'package:live_translator_2/config/settings.dart';
import 'package:live_translator_2/pipeline/audio_ring.dart';
import 'package:live_translator_2/pipeline/clock.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/playback.dart';
import 'package:live_translator_2/pipeline/recognition.dart';
import 'package:live_translator_2/pipeline/session.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/pipeline/translation.dart';
import 'package:live_translator_2/pipeline/turns.dart';
import 'package:live_translator_2/store/retention.dart';
import 'package:live_translator_2/ui/live_view.dart';

import 'call_state_widget_test.dart' show TesterClock;
import 'fakes/harness.dart';

class _Line implements SentCursorConnection {
  final input = StreamController<RecognizerEvent>(sync: true);
  final frames = <MicFrame>[];
  int commits = 0;
  @override
  int? lastSentSample;
  @override
  Stream<RecognizerEvent> get events => input.stream;
  @override
  void send(MicFrame frame) => frames.add(frame);
  @override
  void commit() => commits++;
  @override
  Future<void> close() async {
    await Future<void>.value();
    await input.close();
  }
}

class _Dials extends FakeRecognizer implements TimedRecognizer {
  _Dials(this.clock) : super([]);
  final Clock clock;
  final times = <int>[];
  late _Line line;
  @override
  final deadlines = const Deadlines();
  @override
  Speedups get speedups => Speedups.off;

  @override
  Future<RecognizerConnection> connect({required int firstSample}) async {
    times.add(clock.nowMs);
    if (connectDelay > Duration.zero) await Future<void>.delayed(connectDelay);
    if (failConnects > 0) {
      failConnects--;
      throw connectError;
    }
    return line = _Line();
  }
}

class _Link {
  _Link(this.time, {Deadlines deadlines = const Deadlines()}) {
    final clock = FakeClock(time);
    samples = SampleClock(clock);
    dials = _Dials(clock);
    link = RecognizerLink(dials, ring, samples, deadlines, onPartial: (_) {}, onFinal: finals.add,
        onOpen: () {}, onClosed: (_) {}, onRefused: (_) => fail('unexpected refusal'),
        trace: (event, fields) => rows.add({'event': event, 'ms': clock.nowMs, ...fields}));
  }
  final FakeAsync time;
  final ring = AudioRing();
  late final SampleClock samples;
  late final _Dials dials;
  late final RecognizerLink link;
  final rows = <Map<String, Object?>>[];
  final finals = <FinalSentence>[];
  void tick([int ms = 0]) => time.elapse(Duration(milliseconds: ms));
  void start() { link.start(); tick(); }
  void feed(int ms, {int level = 0}) {
    final pcm = Int16List(ms * 16);
    if (level != 0) pcm.fillRange(0, pcm.length, level);
    final f = MicFrame(pcm.buffer.asUint8List(), samples.advance(pcm.length));
    ring.add(f);
    link.send(f);
  }
  void stop() {
    unawaited(link.stop());
    tick();
    expect(time.pendingTimers, isEmpty);
  }
}

class _Mic implements MicSource {
  final data = StreamController<Uint8List>(sync: true);
  Timer? quiet;
  @override
  Future<Stream<Uint8List>> start() async {
    final noise = Uint8List.fromList([0, 3, 0, 253]); // ±768, above the old 0.015 RMS activity threshold.
    quiet = Timer.periodic(const Duration(seconds: 1), (_) => data.add(noise));
    return data.stream;
  }
  @override
  Future<void> stop() async { quiet?.cancel(); unawaited(data.close()); }
}

Session _session(Clock clock, _Dials dials, _Mic mic) => Session(clock: clock, mic: mic, recognizer: dials,
    translator: FakeTranslator(), voice: const SilentVoice(), sink: MixerSink(backend: FakeAudio(clock))..open(),
    journal: MemoryJournal(), saveSourceAudio: false);

// Simulate the file metadata without writing gigabytes on the host.
class _Stat extends Fake implements FileStat {
  _Stat(this.size, this.modified);
  @override
  final int size;
  @override
  final DateTime modified;
  @override
  FileSystemEntityType get type => FileSystemEntityType.file;
}

class _Recording extends Fake implements File {
  _Recording(String id, int age, {int mb = 1}) : path = 'session_$id.wav',
      _stat = _Stat(mb * 1024 * 1024, DateTime(2026, 12, 13).subtract(Duration(days: age)));
  @override
  final String path;
  final _Stat _stat;
  bool present = true;
  @override
  Uri get uri => Uri.file(path);
  @override
  FileStat statSync() => _stat;
  @override
  bool existsSync() => present;
  @override
  void deleteSync({bool recursive = false}) { present = false; }
}

class _Files extends Fake implements Directory {
  _Files(this.files);
  final List<_Recording> files;
  @override
  Directory get absolute => this;
  @override
  String get path => 'fixture';
  @override
  bool existsSync() => true;
  @override
  List<FileSystemEntity> listSync({bool recursive = false, bool followLinks = true}) =>
      files.where((f) => f.present).toList();
}

class _Busy extends FakeAudio {
  _Busy(super.clock);
  final firstSamples = <double>[];
  @override
  int pushLane(int handle, int lane, Float32List monoSamples) {
    if (queuedMs(lane) > 0) return -1;
    firstSamples.add(monoSamples.first);
    return super.pushLane(handle, lane, monoSamples);
  }
}

void main() {
  test('live replay keeps a 10 s sentence through a 1006 drop at 8 s and a 1 s handshake', () => fakeAsync((a) {
    final r = _Link(a)..start()..feed(8000)..tick(8000);
    r.dials.line.input.add(const PartialText('Still speaking', startSample: 0));
    r.dials.connectDelay = const Duration(seconds: 1);
    r.dials.line.input.add(const ConnectionClosed('1006'));
    r..tick()..feed(1000)..tick(1000);
    expect(r.dials.times, [0, 8000]);
    expect((r.rows.last['first_sample'], r.rows.last['replay_ms']), (0, 9000));
    expect(r.rows.where((e) => e['event'] == 'gap'), isEmpty);
    r.feed(1000);
    var next = 0;
    for (final frame in r.dials.line.frames) {
      expect(frame.firstSample, next);
      next = frame.endSample;
    }
    expect(next, 160000);
    r.dials.line.input.add(const FinalSentence('Still speaking at ten seconds', startSample: 0, endSample: 160000));
    expect(r.finals.single.startSample, 0);
    r.stop();
  }));

  test('a second drop before a new partial keeps the live sentence pending', () => fakeAsync((a) {
    final r = _Link(a)..start()..feed(8000);
    r.dials.line.input.add(const PartialText('Still speaking', startSample: 0));
    r.dials.line.input.add(const ConnectionClosed('network'));
    r.tick();
    r.dials.line.input.add(const ConnectionClosed('closed before hearing the replay'));
    r..feed(500)..tick(500);
    expect(r.dials.times, [0, 0, 500]);
    expect((r.rows.last['first_sample'], r.rows.last['replay_ms']), (0, 8500));
    expect(r.rows.where((e) => e['event'] == 'gap'), isEmpty);
    r.stop();
  }));

  for (final kind in ['idle', 'partial', 'paced']) {
    test('a 40 s reconnect measures the $kind replay at open, including failed dial time', () => fakeAsync((a) {
      final r = _Link(a)..start()..feed(6000);
      if (kind == 'partial') r.dials.line.input.add(const PartialText('unfinished', startSample: 32000));
      if (kind == 'paced') r.dials.line.lastSentSample = 50000;
      r.dials..connectDelay = const Duration(milliseconds: 19750)..failConnects = 1;
      r.dials.line.input.add(const ConnectionClosed('network'));
      r.tick();
      r.feed(40000);
      r.tick(40000);
      final cap = kind == 'partial' ? 15000 : 5000;
      final first = (46000 - cap) * 16, frames = r.dials.line.frames;
      expect(r.dials.times, [0, 0, 20250]);
      expect((frames.first.firstSample, frames.last.endSample), (first, 736000));
      expect(frames.fold<int>(0, (n, f) => n + f.sampleCount), cap * 16);
      final gap = r.rows.singleWhere((e) => e['event'] == 'gap');
      final from = kind == 'partial' ? 32000 : kind == 'idle' ? 16000 : 0;
      expect((gap['from_sample'], gap['to_sample'], gap['reason']), (from, first, 'outage_cap'));
      expect(gap['missed_ms'], (first - from) ~/ 16);
      expect(r.link.lastMissedGapMs, gap['missed_ms']);
      r.stop();
    }));
  }

  test('the first handshake cap survives a short connection, then skipReplay protects the bad span', () {
    fakeAsync((a) {
      final r = _Link(a);
      r.dials.connectDelay = const Duration(seconds: 2);
      r.start();
      r.feed(6400);
      r.tick(2000);
      final gap = r.rows.singleWhere((e) => e['event'] == 'gap');
      expect((gap['reason'], gap['missed_ms']), ('handshake_cap', 4900));
      r.dials.line.input.add(const ConnectionClosed('network'));
      r.feed(2000);
      r.tick(2000);
      expect(r.dials.line.frames.first.firstSample, 78400);
      r.dials.line.input.add(const ConnectionClosed('content', skipReplay: true));
      r.feed(100);
      r.tick(2500);
      expect(r.dials.line.frames.first.firstSample, 134400);
      expect(r.rows.last['replay_ms'], 100);
      r.stop();
    });
  });

  test('the first dial after a 31 s outage is within 5 s of service returning', () => fakeAsync((a) {
    final r = _Link(a)..start();
    r.dials.failConnects = 100;
    r.dials.line.input.add(const ConnectionClosed('network'));
    r.tick(31000);
    expect(r.link.connected, isFalse);
    r.dials.failConnects = 0;
    r.tick(5000);
    expect(r.link.connected, isTrue);
    expect(r.dials.times, [0, 0, 500, 1500, 3500, 8500, 13500, 18500, 23500, 28500, 33500]);
    r.stop();
  }));

  test('a prolonged outage steps up to 10 then 15 s with one summary per minute until open', () => fakeAsync((a) {
    final r = _Link(a);
    r.dials..failConnects = 50..connectError = 'DNS failure';
    r.start();
    r.tick(433500);
    final times = r.dials.times;
    expect(times, hasLength(51));
    expect(times.take(5), [0, 0, 500, 1500, 3500]);
    final waits = [for (var i = 5; i < times.length; i++) times[i] - times[i - 1]];
    expect(waits, [...List.filled(20, 5000), ...List.filled(12, 10000), ...List.filled(14, 15000)]);
    expect(r.rows.where((e) => e['state'] == 'failed'), hasLength(3));
    final summaries = r.rows.where((e) => e['state'] == 'failed_repeated').toList();
    expect(summaries.length, inInclusiveRange(6, 8));
    expect(summaries.fold<int>(0, (n, e) => n + (e['count'] as int)), 47);
    expect(summaries.every((e) => e['reason'] == 'DNS failure'), isTrue);
    for (var i = 1; i < summaries.length - 1; i++) {
      expect((summaries[i]['ms'] as int) - (summaries[i - 1]['ms'] as int), greaterThanOrEqualTo(60000));
    }
    expect(r.rows.last['state'], 'open');
    expect(r.link.lastConnectError, isNull);
    r.dials.line.input.add(const ConnectionClosed('new outage'));
    r.tick();
    expect(times, hasLength(52));
    expect(times.last, 433500);
    expect(r.link.connected, isTrue);
    r.stop();
  }));

  test('short custom reconnect pauses stay short even after 36 failed dials', () => fakeAsync((a) {
    final r = _Link(a, deadlines: const Deadlines(reconnectPauses: [Duration(seconds: 1)]));
    r.dials.failConnects = 40;
    r.start();
    r.tick(40000);
    expect(r.dials.times.last, 40000);
    expect(r.link.connected, isTrue);
    r.stop();
  }));

  test('brief connections do not count as failed dials toward the offline throttle', () => fakeAsync((a) {
    final r = _Link(a)..start();
    for (var i = 0; i < 24; i++) {
      r.dials.line.input.add(const ConnectionClosed('closed at open'));
      r.tick(5000);
      expect(r.link.connected, isTrue);
    }
    r.dials.failConnects = 1;
    r.dials.line.input.add(const ConnectionClosed('network'));
    r.tick(10000); // At most 5 s until the failed dial and 5 s more to recover.
    expect(r.link.connected, isTrue);
    r.stop();
  }));

  for (final end in ['change', 'open', 'stop']) {
    test('suppressed reasons flush immediately at $end', () => fakeAsync((a) {
      final r = _Link(a, deadlines: const Deadlines(reconnectPauses: [Duration(seconds: 1)]));
      r.dials..failConnects = 5..connectError = 'offline';
      r.start();
      r.tick(4000);
      expect(r.rows, hasLength(3));
      if (end == 'change') r.dials..failConnects = 1..connectError = 'certificate';
      if (end != 'stop') r.tick(1000);
      r.stop();
      expect((r.rows[3]['state'], r.rows[3]['reason'], r.rows[3]['count']), ('failed_repeated', 'offline', 2));
      if (end == 'change') expect(r.rows.last['reason'], 'certificate');
      if (end == 'open') expect(r.rows.last['state'], 'open');
    }));
  }

  testWidgets('a TLS failure gives Wi-Fi guidance until the next successful open', (tester) async {
    final clock = TesterClock(tester), dials = _Dials(clock);
    dials..failConnects = 3..connectError = 'HandshakeException: CERTIFICATE_VERIFY_FAILED';
    final s = _session(clock, dials, _Mic());
    Widget screen() => MaterialApp(home: Builder(builder: (context) => callStateLine(context, s)));
    await s.start();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpWidget(screen());
    expect(s.recognizerTlsError, isTrue);
    expect(find.text('Network certificate blocked (check Wi-Fi sign-in or firewall) — retrying…'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpWidget(screen());
    expect(s.recognizerTlsError, isFalse);
    expect(find.textContaining('certificate'), findsNothing);
    await tester.pump(const Duration(minutes: 30));
    await tester.pumpWidget(screen());
    expect(find.text('No speech for 30+ min — tap Stop when finished'), findsOneWidget);
    unawaited(s.stop());
    await tester.pump(Duration.zero);
    expect(s.stopped, isTrue);
  });

  test('steady room noise leaves the 30 minute reminder up until a recognized partial or final', () {
    fakeAsync((a) {
      a.elapse(const Duration(minutes: 10));
      final clock = FakeClock(a), dials = _Dials(clock), mic = _Mic();
      final s = _session(clock, dials, mic);
      var shown = false;
      s.onChange = () => shown = s.idleReminder;
      unawaited(s.start());
      a.flushMicrotasks();
      a.elapse(const Duration(milliseconds: 1799999));
      expect(s.idleReminder, isFalse);
      a.elapse(const Duration(milliseconds: 1));
      expect((s.idleReminder, shown), (true, true));
      a.elapse(const Duration(seconds: 2));
      final input = dials.line.input, start = s.sampleClock.samples - 2;
      input.add(SpeechIndicator(startSample: start));
      input.add(const FinalSentence('[noise]', startSample: 0, endSample: 2));
      expect((s.idleReminder, shown), (true, true));
      input.add(PartialText('Hi', startSample: start));
      expect((s.idleReminder, shown), (false, false));
      a.elapse(const Duration(minutes: 30));
      expect((s.idleReminder, shown), (true, true));
      input.add(FinalSentence('Hi', startSample: start, endSample: s.sampleClock.samples));
      expect((s.idleReminder, shown), (false, false));
      a.elapse(const Duration(minutes: 1));
      expect(s.idleReminder, isFalse);
      unawaited(s.stop());
      a.elapse(Duration.zero);
      expect(a.pendingTimers, isEmpty);
    });
  });

  test('Stop before any words commits only voiced input and waits for the final covering the tail', () {
    fakeAsync((a) {
      final silent = _Link(a)..start()..feed(300);
      silent.stop();
      expect(silent.dials.line.commits, 0);
      final r = _Link(a)..start()..feed(300, level: 3000)..feed(100);
      var stopped = false;
      unawaited(r.link.stop().then((_) => stopped = true));
      final line = r.dials.line;
      expect(line.commits, 1);
      line.input.add(const FinalSentence('One', startSample: 0, endSample: 1600));
      r.tick(1499);
      expect(stopped, isFalse);
      line.input.add(const FinalSentence('Two', startSample: 1600, endSample: 4800));
      r.tick();
      expect(stopped, isTrue);
      expect(r.finals.map((f) => f.text), ['One', 'Two']);
      expect(a.pendingTimers, isEmpty);
    });
  });

  test('isolated 80 ms clicks after a confirmed sentence do not hold Stop', () => fakeAsync((a) {
    final r = _Link(a)..start()..feed(240, level: 3000);
    r.dials.line.input.add(const FinalSentence('Done', startSample: 0, endSample: 3840));
    r..feed(80, level: 9000)..feed(40, level: 819)..feed(80, level: 9000);
    r.stop();
    expect(r.dials.line.commits, 0);
  }));

  test('a click during the wait for a final cannot extend the speech that final covers', () => fakeAsync((a) {
    final r = _Link(a)..start()..feed(240, level: 3000)..feed(200)..feed(80, level: 9000);
    r.dials.line.input.add(const FinalSentence('Done', startSample: 0, endSample: 3840));
    r.stop();
    expect(r.dials.line.commits, 0);
  }));

  test('159 ms of speech or sustained noise below 0.025 RMS does not arm Stop', () => fakeAsync((a) {
    final r = _Link(a)..start()..feed(159, level: 3000)..feed(300, level: 819);
    r.stop();
    expect(r.dials.line.commits, 0);
  }));

  test('160 ms before the first partial drains at Stop through 1500 ms of quiet, not 1501', () => fakeAsync((a) {
    final recent = _Link(a)..start()..feed(80, level: 820)..feed(80, level: 820)..feed(1500);
    var stopped = false;
    unawaited(recent.link.stop().then((_) => stopped = true));
    expect(recent.dials.line.commits, 1);
    recent.tick(500);
    expect(stopped, isFalse);
    recent.dials.line.input.add(const FinalSentence('Hi', startSample: 0, endSample: 2560));
    recent.tick();
    expect(stopped, isTrue);
    expect(recent.finals.single.text, 'Hi');
    expect(a.pendingTimers, isEmpty);

    final stale = _Link(a)..start()..feed(160, level: 3000)..feed(1501);
    stale.stop();
    expect(stale.dials.line.commits, 0);
  }));

  test('an open partial still commits after quiet and its final releases Stop immediately', () => fakeAsync((a) {
    final r = _Link(a)..start()..feed(300, level: 3000)..feed(1501);
    final line = r.dials.line;
    line.input.add(const PartialText('One', startSample: 0));
    var stopped = false;
    unawaited(r.link.stop().then((_) => stopped = true));
    expect(line.commits, 1);
    line.input.add(const FinalSentence('One', startSample: 0, endSample: 1600));
    r.tick();
    expect(stopped, isTrue);
    expect(a.pendingTimers, isEmpty);
  }));

  test('re-hearing uses the same PCM16 energy threshold as live voice detection', () {
    expect(hasVoicedPcm(Uint8List(0)), isFalse);
    for (final level in [0, -491, 491, -492, 492]) {
      final pcm = (Int16List(160)..fillRange(0, 160, level)).buffer.asUint8List();
      expect(hasVoicedPcm(pcm), level.abs() >= 492);
      expect(hasVoicedAudio(MicFrame(pcm, 0)), level.abs() >= 492);
    }
  });

  test('a silent off-pair clip never starts a re-hearing or reserves an ear', () => fakeAsync((a) {
    final h = Harness(a, [Utterance('안녕', at: 0, seconds: 1, label: 'ko')]);
    h.mic.silenced = true;
    h.start();
    h.run(2);
    expect(h.recognizer.rehears, isEmpty);
    expect(h.sentences.single.reason, 'off_pair');
    expect(h.session.playback.length(Lang.en), 0);
    h.stop();
    h.drain();
  }));

  test('a re-hearing can speak in Mandarin after its English ear reservation expires', () => fakeAsync((a) {
    final h = Harness(a, [
      Utterance('안녕', at: 0, seconds: 0.5, label: 'ko'),
      Utterance('请稍等。', at: 1, seconds: 0.5),
    ]);
    h.recognizer..rehearAnswer = 'Wait here.'..rehearDelay = const Duration(seconds: 4);
    h.start();
    h.run(4.5);
    final first = h.sentence('안녕');
    expect(first.voiceEnded?.$2, 'voice_wait_timeout');
    expect(h.voicesIn(Lang.zh), isEmpty);
    h.run(3);
    expect((first.heard, first.lang, first.state), ('Wait here.', Lang.en, SentenceState.played));
    expect(h.voicesIn(Lang.zh), ['【中】Wait here.']);
    expect(h.sentence('请稍等。').state, SentenceState.played);
    h.stop();
    h.drain();
  }));

  test('a blocked ear gives up its oldest reservation at 3500 ms, keeping the delayed text', () {
    fakeAsync((a) {
      final h = Harness(a, [Utterance('Slow', at: 0, seconds: 0.5), Utterance('Ready', at: 1, seconds: 0.5)],
          deadlines: const Deadlines(translate: Duration(seconds: 6)));
      h.translator.slow['Slow'] = const Duration(seconds: 5);
      h.start();
      h.run(4.499);
      expect(h.audio.pushes, 0);
      h.run(0.001);
      expect(h.audio.pushes, greaterThan(0));
      expect(h.sentence('Slow').state.isFinal, isFalse);
      h.run(1.6);
      final first = h.sentence('Slow');
      expect((first.translation, first.state, first.reason),
          ('【中】Slow', SentenceState.textOnly, 'voice_wait_timeout'));
      expect(h.sentence('Ready').state, SentenceState.played);
      expect(h.session.playback.droppedForBacklog, 0);
      expect(h.voice.requests, hasLength(1));
      h.stop();
      h.drain();
    });
  });

  test('only a ready same-ear follower can expire a reservation, even between mixer ticks', () => fakeAsync((a) {
    final clock = FakeClock(a), audio = FakeAudio(clock), drops = <String>[];
    final q = PlaybackQueue(MixerSink(backend: audio)..open(), clock: clock, onDropped: (id, why) => drops.add(id));
    q..open('alone', Lang.en)..open('a', Lang.zh)..open('b', Lang.zh);
    a.elapse(const Duration(milliseconds: 153));
    q.add('b', voicePcm(100));
    a.elapse(const Duration(milliseconds: 3346));
    expect(drops, isEmpty);
    a.elapse(const Duration(milliseconds: 1));
    expect(drops, ['a']);
    expect(audio.pushedMs, [100, 0]);
    expect(q.clear(), contains('alone'));
    expect(a.pendingTimers, isEmpty);
  }));

  test('a slow Chinese stream never paces English or the next Chinese turn', () => fakeAsync((a) {
    final clock = FakeClock(a), audio = FakeAudio(clock);
    final q = PlaybackQueue(MixerSink(backend: audio)..open(), clock: clock,
        smoothnessMode: PlaybackSmoothnessMode.paceBuffered);
    q..open('slow', Lang.zh)..add('slow', voicePcm(60));
    a.elapse(const Duration(milliseconds: 600));
    q..add('slow', voicePcm(60))..open('fast', Lang.en)..add('fast', voicePcm(120));
    expect(audio.pushedMs, [60, 120]);
    q..cancel('slow')..open('next', Lang.zh)..add('next', voicePcm(120));
    expect(audio.pushedMs, [180, 120]);
    q.clear();
  }));

  test('a backlog drop immediately releases an expired empty reservation behind it', () => fakeAsync((a) {
    final clock = FakeClock(a), audio = FakeAudio(clock), drops = <(String, String)>[];
    final q = PlaybackQueue(MixerSink(backend: audio)..open(), clock: clock,
        onDropped: (id, reason) => drops.add((id, reason)));
    q..open('long', Lang.zh)..add('long', voicePcm(9000))..end('long')..open('empty', Lang.zh);
    a.elapse(const Duration(milliseconds: 3501));
    q..open('ready', Lang.zh)..add('ready', voicePcm(200));
    expect(drops, [('long', 'backlog'), ('empty', 'voice_wait_timeout')]);
    expect(audio.pushedMs.first, 9200);
    expect(q.droppedForBacklog, 1);
    q.clear();
  }));

  for (final history in [true, false]) {
    test('temporary backpressure preserves all three chunks in order (history $history)', () => fakeAsync((a) {
      final clock = FakeClock(a), audio = _Busy(clock), sink = MixerSink(backend: audio)..open();
      final q = PlaybackQueue(sink, clock: clock);
      final pcm = Int16List(36000);
      for (var i = 0; i < 3; i++) { pcm.fillRange(i * 12000, (i + 1) * 12000, 1000 * (i + 1)); }
      if (history) {
        sink.playPcm(pcm.buffer.asUint8List(), 24000, Lang.en);
      } else {
        q.open('s', Lang.en);
        for (var i = 0; i < 3; i++) { q.add('s', pcm.buffer.asUint8List(i * 24000, 24000)); }
        q.end('s');
      }
      expect(sink.refusedPushes, greaterThan(0));
      a.elapse(const Duration(seconds: 2));
      expect(audio.pushedMs, [0, 1500]);
      expect(audio.firstSamples, hasLength(3));
      expect(audio.firstSamples[0], lessThan(audio.firstSamples[1]));
      expect(audio.firstSamples[1], lessThan(audio.firstSamples[2]));
      expect(audio.endTurns, [0, 1]);
      expect(a.pendingTimers, isEmpty);
    }));
  }

  test('an empty refusing sink finishes without voice or a recurring replay timer', () => fakeAsync((a) {
    final clock = FakeClock(a), audio = FakeAudio(clock)..refusePushes = true;
    final sink = MixerSink(backend: audio)..open();
    final played = <bool>[];
    final q = PlaybackQueue(sink, clock: clock, onPlayed: (_, voiced) => played.add(voiced));
    q..open('s', Lang.en)..add('s', voicePcm(300))..end('s');
    expect(played, [false]);
    sink.playPcm(voicePcm(1500), 24000, Lang.en);
    a.elapse(const Duration(seconds: 1));
    expect(sink.refusedPushes, 2);
    expect(a.pendingTimers, isEmpty);
  }));

  test('retention protects the latest completed 1800 MiB recording until expiration or explicit zero cap', () {
    final now = DateTime(2026, 12, 13);
    for (final expire in [true, false]) {
      final expired = _Recording('expired', 15), old = _Recording('old', 5);
      final latest = _Recording('latest', 1, mb: 1800), active = _Recording('active', 0);
      final dir = _Files([active, latest, expired, old]);
      pruneRecordings(dir, now: now, keepNewest: true, activeSessionId: 'session_active');
      expect([expired.present, old.present, latest.present, active.present], [false, false, true, true]);
      pruneRecordings(dir, now: expire ? now.add(const Duration(days: 14)) : now,
          maxBytes: expire ? 1500 * 1024 * 1024 : 0, keepNewest: true, activeSessionId: 'session_active');
      expect([latest.present, active.present], [false, true]);
    }
    final small = _Recording('smaller', 0, mb: 1400);
    pruneRecordings(_Files([small]), now: now);
    expect(small.present, isTrue);
  });
}
