/// The room of a random call: what is said and when, the microphone that hears it, the output
/// that plays the app's voices (and lets them come back into the microphone), and scripted
/// translator, voice and re-hearing stages. The microphone and the output can go and come back
/// as the plan says. Everything runs on fake time and keeps its own record, so a test can check
/// the call against what really happened in the room.
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:live_translator_2/pipeline/devices.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:local_audio_stream/local_audio_stream.dart';

import 'call_plan.dart';
import 'fake_clock.dart';
import 'memory_journal.dart';

/// The microphone's signal: each sample carries its own index in the recording (two samples hold
/// one index), so whoever is given audio knows which samples it got. Zero is silence that no
/// microphone captured, such as what an adapter sends to end a sentence.
int sampleCode(int i) => i.isEven ? ((i >> 1) % 32000) + 1 : -(((i >> 1) ~/ 32000) + 1);

Uint8List indexedPcm(int first, int count) {
  final out = Int16List(count);
  for (var i = 0; i < count; i++) {
    out[i] = sampleCode(first + i);
  }
  return out.buffer.asUint8List();
}

/// The stretches of [pcm16] in order, each as (index of its first sample, samples); the index is
/// -1 for silence.
List<(int, int)> readIndexes(Uint8List pcm16) {
  final d = ByteData.sublistView(pcm16);
  final n = pcm16.length ~/ 2;
  int at(int i) => d.getInt16(i * 2, Endian.little);
  final runs = <(int, int)>[];
  void add(int first, int count) {
    if (first < 0 && runs.isNotEmpty && runs.last.$1 < 0) {
      runs[runs.length - 1] = (-1, runs.last.$2 + count);
    } else {
      runs.add((first, count));
    }
  }

  var i = 0;
  while (i < n) {
    final v = at(i), w = i + 1 < n ? at(i + 1) : 0;
    var first = -1;
    if (v > 0 && w < 0) {
      first = 2 * ((-w - 1) * 32000 + v - 1);
    } else if (v < 0 && w > 0) {
      first = 2 * ((w == 1 ? -v : -v - 1) * 32000 + w - 1) - 1;
    }
    if (first < 0) {
      add(-1, 1);
      i++;
      continue;
    }
    var j = i + 2;
    while (j < n && at(j) == sampleCode(first + j - i)) {
      j++;
    }
    add(first, j - i);
    i = j;
  }
  return runs;
}

/// The ear a voice plays on: Chinese voice on lane 0, English on lane 1 (as the mixer).
int laneOf(Lang voice) => voice == Lang.zh ? 0 : 1;

final RegExp _hanChar = RegExp(r'[㐀-䶿一-鿿]');
final RegExp _wordChar = RegExp(r'[\p{L}\p{N}]', unicode: true);

/// A letter or a Han character: what makes a token a word and not a bare figure or a mark.
final RegExp letter = RegExp(r'\p{L}', unicode: true);

/// [text] as a recognizer gives it piece by piece: each Han character and each run up to the next
/// space is a token, with the marks and the space after it. Joined again the tokens are [text].
List<String> tokensOf(String text) {
  final out = <String>[];
  final b = StringBuffer();
  var word = false, han = false, spaced = false;
  for (final rune in text.runes) {
    final ch = String.fromCharCode(rune);
    final isSpace = ch.trim().isEmpty, isHan = _hanChar.hasMatch(ch), isWord = isHan || _wordChar.hasMatch(ch);
    if (word && ((spaced && !isSpace) || isHan || (isWord && han))) {
      out.add(b.toString());
      b.clear();
      word = han = spaced = false;
    }
    b.write(ch);
    if (isWord) (word, han) = (true, isHan);
    if (isSpace && word) spaced = true;
  }
  if (b.isNotEmpty) out.add(b.toString());
  return out;
}

/// One source of speech: a scripted utterance, or one request of the app's voice heard back.
class Piece {
  Piece(this.kind, this.text, this.label, this.srcMs, {this.atMs = 0, this.request, this.repeatOf});

  final PieceKind kind;
  final String text;

  /// The language label the service gives it ('' for none).
  final String label;

  /// The length of its whole audio.
  final int srcMs;

  /// When a person begins it (call milliseconds).
  final int atMs;

  /// An echo: the voice request heard back.
  final VoiceRequest? request;

  /// A person repeating the words of that voice, after it has ended.
  final VoiceTurn? repeatOf;

  /// The samples of its whole audio.
  int get samples => srcMs * 16;
  late final List<String> tokens = tokensOf(text);

  /// A person's words (a tag is a sound, an echo is the app).
  bool get isPerson => kind == PieceKind.person || kind == PieceKind.other;

  /// The tokens whose middle lies in the [length] samples from [src] of its audio.
  Iterable<int> tokensIn(int src, int length) sync* {
    final n = tokens.length;
    for (var i = 0; i < n; i++) {
      final middle = (2 * i + 1) * samples ~/ (2 * n);
      if (middle >= src && middle < src + length) yield i;
    }
  }
}

/// Samples [from, to) of the recording carry [piece]'s audio from [src] samples into it.
class Stretch {
  Stretch(this.piece, this.from, this.to, this.src);

  final Piece piece;
  final int from;
  int to;
  final int src;

  int get srcEnd => src + to - from;
}

class _Span {
  _Span(this.a, this.b, this.piece, this.src);

  final int a;
  final int b;
  final Piece piece;
  final int src;
}

/// One request to the scripted voice.
class VoiceRequest {
  VoiceRequest(this.id, this.text, this.lang, this.atMs, this.plannedMs);

  final int id;
  final String text;
  final Lang lang;
  final int atMs;
  final int plannedMs;

  /// Audio handed to the output so far.
  int pushedMs = 0;

  /// When the output went from under the voice it sounded in, as far as the app can tell; and how
  /// much of its audio went with an output that was closed.
  int? goneAtMs;
  int lostMs = 0;

  /// The voice it sounded in, once its audio reached the output.
  VoiceTurn? turn;
}

/// The voice of one sentence on one ear: the requests whose audio reached the output, in order.
class VoiceTurn {
  VoiceTurn(this.lane, this.startMs);

  final int lane;
  final int startMs;
  final List<VoiceRequest> requests = [];

  /// When its last audio left the output; null while it sounds.
  int? endMs;

  /// Cleared before it had played out.
  bool cut = false;

  Lang get lang => lane == 0 ? Lang.zh : Lang.en;
  String get text => requests.map((r) => r.text).join(' ');
  bool get whole => !cut && requests.every((r) => r.pushedMs == r.plannedMs);
}

class Room {
  Room(this.async, this.plan) : clock = FakeClock(async) {
    for (final p in plan.speech) {
      people.add(Piece(p.kind, p.text, p.label, p.ms, atMs: p.atMs));
    }
    every(plan.frameMs, _settle);
    mic = RoomMic(this);
    audio = RoomAudio(this);
    voice = RoomVoice(this);
    translator = RoomTranslator(this);
    rehearer = RoomRehearer(this);
    journal = TimedJournal(this);
  }

  final FakeAsync async;
  final CallPlan plan;
  final FakeClock clock;
  late final RoomMic mic;
  late final RoomAudio audio;
  late final RoomVoice voice;
  late final RoomTranslator translator;
  late final RoomRehearer rehearer;
  late final TimedJournal journal;

  /// What people say, by the time they begin; repeats of a voice are added as the call goes.
  final List<Piece> people = [];

  /// What the microphone captured, in the order of the recording.
  final List<Stretch> stretches = [];

  /// For each sentence dropped by the 4 s rule: the most voice its ear can have held unplayed.
  final Map<String, int> backlogUnplayedMs = {};

  /// Each stretch of 5 s or more in which an ear had an output and no voice came out of it:
  /// (ear, from ms, to ms). The stretch going on began at [quietSince].
  final List<(int, int, int)> silences = [];
  final List<int> quietSince = [0, 0];
  final List<int> _playedBefore = [0, 0];
  final Map<int, Piece> _echo = {};
  final Map<String, String> _lang = {};
  final List<(int, int)> _hush = [];
  final List<Timer> _timers = [];
  final List<int> _idleFrames = [0, 0];
  final List<int> _base = [0, 0];
  int _live = 0;

  int get nowMs => clock.nowMs;

  /// The room's own timers, so the test can end them and see what the app left behind.
  Timer after(int ms, void Function() run) {
    final t = Timer(Duration(milliseconds: ms), run);
    _timers.add(t);
    return t;
  }

  Timer every(int ms, void Function() run) {
    final t = Timer.periodic(Duration(milliseconds: ms), (_) => run());
    _timers.add(t);
    return t;
  }

  void shutdown() {
    for (final t in _timers) {
      t.cancel();
    }
    _timers.clear();
  }

  /// The microphone captured the call from [from] to [to] ms as the samples from [first]: what
  /// was audible then becomes stretches of the recording. Where people speak at once the one who
  /// began first is heard, and a person is heard over the app's voice coming back.
  void capture(int from, int to, int first) {
    audio.advance();
    final spans = <_Span>[];
    void claim(int a, int b, Piece piece, int src) {
      final taken = spans.toList()..sort((x, y) => x.a.compareTo(y.a));
      for (final s in taken) {
        if (s.b <= a || s.a >= b) continue;
        if (s.a > a) spans.add(_Span(a, s.a, piece, src));
        if (s.b >= b) return;
        src += s.b - a;
        a = s.b;
      }
      if (a < b) spans.add(_Span(a, b, piece, src));
    }

    while (_live < people.length && people[_live].atMs + people[_live].srcMs <= from) {
      _live++;
    }
    for (var i = _live; i < people.length && people[i].atMs < to; i++) {
      final p = people[i];
      final a = math.max(p.atMs, from), b = math.min(p.atMs + p.srcMs, to);
      if (a < b) claim(a, b, p, a - p.atMs);
    }
    // The app's voices come back, except around a person who repeats a voice's words: that person
    // speaks close to the microphone, and what is heard then is the person alone.
    final d = plan.echoDelayMs;
    _hush.removeWhere((q) => q.$2 < from - 1000);
    for (final e in audio.echoIn(from - d, to - d)) {
      final piece = _echo[e.$3.id] ??= Piece(PieceKind.echo, e.$3.text, e.$3.lang.code, e.$3.plannedMs, request: e.$3);
      var a = e.$1 + d, src = e.$4;
      final b = e.$2 + d;
      for (final q in _hush) {
        if (q.$2 <= a || q.$1 >= b) continue;
        if (q.$1 > a) claim(a, q.$1, piece, src);
        src += q.$2 - a;
        a = q.$2;
      }
      if (a < b) claim(a, b, piece, src);
    }
    spans.sort((x, y) => x.a.compareTo(y.a));
    for (final s in spans) {
      final at = first + (s.a - from) * 16, src = s.src * 16;
      final last = stretches.isEmpty ? null : stretches.last;
      if (last != null && identical(last.piece, s.piece) && last.to == at && last.srcEnd == src) {
        last.to = at + (s.b - s.a) * 16;
      } else {
        stretches.add(Stretch(s.piece, at, at + (s.b - s.a) * 16, src));
      }
    }
  }

  /// Once every frame's length, with or without a microphone: an ear whose output plays and has
  /// nothing queued, with no voice arriving and no stage in flight for 300 ms, holds no unplayed
  /// voice. The count for the 4 s rule starts again from there.
  void _settle() {
    audio.advance();
    for (var lane = 0; lane < 2; lane++) {
      final stages = voice.active[lane] + translator.active + rehearer.active;
      final busy = !audio.ready || audio.lanes[lane].queued > 0 || stages > 0;
      _idleFrames[lane] = busy ? 0 : _idleFrames[lane] + 1;
      if (_idleFrames[lane] * plan.frameMs >= 300) _base[lane] = _handedOver(lane);
      final played = audio.lanes[lane].playedMs;
      if (!audio.ready || played != _playedBefore[lane]) {
        if (nowMs - quietSince[lane] >= 5000) silences.add((lane, quietSince[lane], nowMs));
        quietSince[lane] = nowMs;
      }
      _playedBefore[lane] = played;
    }
  }

  int _handedOver(int lane) => voice.yieldedMs[lane] - audio.lanes[lane].playedMs - audio.lanes[lane].clearedMs;

  /// No more voice than this can wait unplayed on [lane] now, counting what a clear at this very
  /// moment has just thrown away.
  int unplayedAtMostMs(int lane) {
    final l = audio.lanes[lane];
    return _handedOver(lane) - _base[lane] + (l.lastClearAt == nowMs ? l.lastClearMs : 0);
  }

  /// A journal row was written: a sentence dropped by the 4 s rule gets the count of its ear.
  void onRow(Map<String, Object?> row) {
    final id = row['id']?.toString() ?? '';
    if (row['lang'] != null) _lang[id] = row['lang'].toString();
    if (row['type'] == 'sentence_update' && row['reason'] == 'backlog') {
      backlogUnplayedMs[id] = unplayedAtMostMs(_lang[id] == 'en' ? 0 : 1);
    }
  }

  /// A voice has ended: a person may repeat its words, once it has been over for more than 1 s
  /// and nobody else is speaking then.
  void voiceEnded(VoiceTurn turn) {
    final wait = plan.repeatAfterMs(turn.text);
    if (wait == null || !turn.whole || turn.requests.isEmpty) return;
    final at = turn.endMs! + wait, ms = plan.speechMs(turn.text);
    if (at <= nowMs || people.any((p) => p.atMs < at + ms + 700 && p.atMs + p.srcMs > at - 700)) return;
    final piece = Piece(PieceKind.person, turn.text, turn.lang.code, ms, atMs: at, repeatOf: turn);
    final index = people.indexWhere((p) => p.atMs > at);
    people.insert(index < 0 ? people.length : index, piece);
    _hush.add((at - 1200, at + ms + 300));
  }

  /// The stretches of the recording that overlap samples [a, b).
  Iterable<Stretch> stretchesIn(int a, int b) sync* {
    var lo = 0, hi = stretches.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (stretches[mid].to <= a) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    for (var i = lo; i < stretches.length && stretches[i].from < b; i++) {
      yield stretches[i];
    }
  }
}

/// An open capture gives no samples from [fromMs] (its last frame, or its opening) until [untilMs]
/// (its next frame, or the app stops it).
class Quiet {
  Quiet(this.fromMs);

  final int fromMs;
  int? untilMs;
}

/// The microphone: frames of the plan's length, each sample carrying its index in the recording.
/// The plan can take it away for a while (a phone call: no samples then, and none made up
/// afterwards) and can end its capture, after which the app has to open one again.
class RoomMic implements ReportingMic {
  RoomMic(this.room) {
    for (final (from, to) in room.plan.micGaps) {
      room.after(from, () => _taken(true));
      room.after(to, () => _taken(false));
    }
    for (final e in room.plan.micEnds) {
      room.after(e.atMs, () => _end(e.withError, e.failStarts, e.againMs));
    }
  }

  final Room room;
  final StreamController<String> _reports = StreamController<String>.broadcast();
  StreamController<Uint8List>? _out;
  Timer? _timer;

  /// A capture is open and has not ended; the system has the microphone; frames of this capture.
  bool _live = false, _away = false;
  int _frames = 0, _openedMs = 0, _failStarts = 0, _againMs = -1;
  int starts = 0;
  int stops = 0;

  /// Samples delivered so far, and when the last frame came.
  int delivered = 0;
  int lastFrameMs = 0;

  /// Each unbroken stretch of capture: its first sample and the call millisecond of that sample.
  final List<(int, int)> runs = [];

  /// What the room did to the capture and what the app asked of it, for the check of the journal:
  /// each silence of an open capture, each capture that ended by itself, each start the app asked
  /// for (and whether it opened), and each thing the capture said.
  final List<Quiet> quiet = [];
  Quiet? _quiet;
  final List<({int atMs, bool error, bool hadAudio, int failStarts})> ended = [];
  final List<(int, bool)> startCalls = [];
  final List<(int, String)> said = [];

  @override
  Stream<String> get reports => _reports.stream;

  void _say(String what) {
    if (!room.plan.micReports) return;
    said.add((room.nowMs, what));
    _reports.add(what);
  }

  @override
  Future<Stream<Uint8List>> start() async {
    starts++;
    final fails = _failStarts > 0;
    startCalls.add((room.nowMs, !fails));
    if (fails) {
      _failStarts--;
      throw StateError('microphone busy (room)');
    }
    final out = _out = StreamController<Uint8List>();
    _live = true;
    _frames = 0;
    _openedMs = room.nowMs;
    if (_away) {
      if (_quiet == null) quiet.add(_quiet = Quiet(room.nowMs));
    } else {
      _run();
    }
    if (_againMs >= 0) room.after(_againMs, () => _end(false, 0, -1));
    _againMs = -1;
    return out.stream;
  }

  void _run() {
    runs.add((delivered, room.nowMs));
    final ms = room.plan.frameMs;
    _timer = room.every(ms, () {
      room.capture(room.nowMs - ms, room.nowMs, delivered);
      final frame = indexedPcm(delivered, ms * 16);
      delivered += ms * 16;
      _frames++;
      lastFrameMs = room.nowMs;
      _quiet?.untilMs = room.nowMs;
      _quiet = null;
      _out!.add(frame);
    });
  }

  /// The system takes the microphone, or gives it back: the frame in progress is lost, and the
  /// capture goes on from the moment it is back.
  void _taken(bool away) {
    if (away == _away) return;
    _away = away;
    if (!_live) return;
    if (away) {
      _timer?.cancel();
      quiet.add(_quiet = Quiet(_frames == 0 ? _openedMs : lastFrameMs));
    } else {
      _run();
    }
    _say(away ? 'pause' : 'record');
  }

  /// The capture ends by itself: its stream closes, or gives an error and stays silent.
  void _end(bool error, int failStarts, int againMs) {
    if (!_live || _away) return;
    _live = false;
    _timer?.cancel();
    ended.add((atMs: room.nowMs, error: error, hadAudio: _frames > 0, failStarts: failStarts));
    _failStarts = failStarts;
    _againMs = againMs;
    _say('stop');
    error ? _out!.addError(StateError('capture failed (room)')) : unawaited(_out!.close()); // not awaited: see stop
  }

  /// Where the recording goes on after a time without samples: the first sample after it, and how
  /// long that time was.
  List<(int, int)> get breaks => [
        for (var k = 1; k < runs.length; k++)
          if ((k + 1 < runs.length ? runs[k + 1].$1 : delivered) > runs[k].$1)
            (runs[k].$1, runs[k].$2 - wallOf(runs[k].$1, end: true)),
      ];

  /// The call millisecond at which [sample] was captured. With [end] it is where speech ends (its
  /// last sample is the one before): at a break it belongs to the audio before the break.
  int wallOf(int sample, {bool end = false}) {
    final run = runs.lastWhere((r) => end ? r.$1 < sample : r.$1 <= sample, orElse: () => runs.first);
    return run.$2 + (sample - run.$1) ~/ 16;
  }

  /// The call millisecond at which the frame that holds [sample] was delivered.
  int deliveredMs(int sample) {
    final run = runs.lastWhere((r) => r.$1 <= sample, orElse: () => runs.first);
    final ms = room.plan.frameMs;
    return run.$2 + ((sample - run.$1) ~/ (ms * 16) + 1) * ms;
  }

  @override
  Future<void> stop() async {
    stops++;
    _live = false;
    _timer?.cancel();
    if (!_away) {
      _quiet?.untilMs = room.nowMs;
      _quiet = null;
    }
    unawaited(_out?.close()); // not awaited: a cancelled controller's close future lives outside fake time
  }
}

class _Queued {
  _Queued(this.request, this.ms, this.offset);

  final VoiceRequest? request;
  int ms;
  int offset;
}

class RoomLane {
  final List<_Queued> _fifo = [];

  /// What has come out of the ear: (from ms, to ms, the request, ms into its audio at `from`).
  final List<(int, int, VoiceRequest, int)> played = [];
  bool playing = false;
  int _asOf = 0;
  int _echoRead = 0;
  VoiceTurn? turn;
  VoiceTurn? lastTurn;

  /// Voice audio played out, and voice audio thrown away by a clear.
  int playedMs = 0;
  int clearedMs = 0;
  int lastClearAt = -1;
  int lastClearMs = 0;

  /// When it last played out all it held.
  int dryAt = -1000;

  int get queued => _fifo.fold(0, (n, q) => n + q.ms);
  int get _voiceQueued => _fifo.fold(0, (n, q) => n + (q.request == null ? 0 : q.ms));
}

/// The native mixer as its source describes it, without a sound card: a lane starts once it holds
/// the pre-roll (or its turn ends), plays what it was given in real (fake) time and stops when it
/// runs dry. It records what came out of each ear and when. The plan can stop the device behind
/// the output (nothing plays then, and what the ears hold stays until the output is closed), keep
/// an output from opening for a while, and move the system default to another device.
class RoomAudio implements AudioStreamBackend {
  RoomAudio(this.room) {
    for (final f in room.plan.outputFaults) {
      if (f.atMs == 0) {
        _backAt = f.awayMs;
      } else {
        room.after(f.atMs, () => _fault(f));
      }
    }
  }

  final Room room;
  final List<RoomLane> lanes = [RoomLane(), RoomLane()];
  final List<VoiceTurn> turns = [];

  /// The gain the mixer wrapper applies, to read a request's number back from its audio.
  double gain = 1.5;
  int prerollMs = 240;
  int bufferMs = 8000;
  int handle = 0;
  bool open = false;
  int opens = 0;
  int closes = 0;
  int refused = 0;

  /// Each output asked for: its device ('' for the system default) and how its ears are set.
  final List<String> asked = [];

  /// The device behind the open output has stopped; no output opens before [_backAt].
  bool stopped = false;
  int _backAt = 0;
  String _default = 'dev-room';

  /// An output is open and plays.
  bool get ready => open && !stopped;

  void _fault(OutputFault f) {
    if (f.moved) {
      _default = _default == 'dev-room' ? 'dev-other' : 'dev-room';
    } else if (ready) {
      advance();
      _gone();
      stopped = true;
      _backAt = room.nowMs + f.awayMs;
    }
  }

  /// The output goes from under the voices: the one sounding on each ear ends here. The app looks
  /// at its ears every 100 ms, so to it a voice that played out less than that ago sounds still.
  void _gone() {
    final now = room.nowMs;
    for (final l in lanes) {
      final turn = l.turn ?? (l.queued > 0 || now - l.dryAt <= 100 ? l.lastTurn : null);
      if (turn == null) continue;
      for (final r in turn.requests) {
        r.goneAtMs = now;
      }
      if (turn.endMs == null || turn.endMs! > now) {
        turn
          ..endMs = now
          ..cut = true;
      }
    }
  }

  /// Moves both lanes to now.
  void advance() {
    final now = room.nowMs;
    for (final l in lanes) {
      while (!stopped && l.playing && l._asOf < now && l._fifo.isNotEmpty) {
        final q = l._fifo.first;
        final take = math.min(q.ms, now - l._asOf);
        final r = q.request;
        if (r != null) {
          final last = l.played.isEmpty ? null : l.played.last;
          if (last != null && identical(last.$3, r) && last.$2 == l._asOf && last.$4 + last.$2 - last.$1 == q.offset) {
            l.played[l.played.length - 1] = (last.$1, l._asOf + take, r, last.$4);
          } else {
            l.played.add((l._asOf, l._asOf + take, r, q.offset));
          }
          l.playedMs += take;
        }
        q
          ..ms -= take
          ..offset += take;
        l._asOf += take;
        if (q.ms == 0) l._fifo.removeAt(0);
        if (l._fifo.isEmpty) l.dryAt = l._asOf;
      }
      if (l._fifo.isEmpty) l.playing = false;
      l._asOf = now;
    }
  }

  /// What came out of the ears between [from] and [to] ms that the room lets come back into the
  /// microphone: (from, to, the request, ms into its audio).
  List<(int, int, VoiceRequest, int)> echoIn(int from, int to) {
    final out = <(int, int, VoiceRequest, int)>[];
    for (final l in lanes) {
      while (l._echoRead < l.played.length && l.played[l._echoRead].$2 <= from) {
        l._echoRead++;
      }
      for (var i = l._echoRead; i < l.played.length && l.played[i].$1 < to; i++) {
        final (a, b, r, offset) = l.played[i];
        if (!room.plan.echoes(r.text)) continue;
        final start = math.max(a, from);
        out.add((start, math.min(b, to), r, offset + start - a));
      }
    }
    return out..sort((x, y) => x.$1.compareTo(y.$1));
  }

  @override
  List<PlaybackDeviceInfo> listPlaybackDevices() => [
        for (final id in const ['dev-room', 'dev-other'])
          PlaybackDeviceInfo(id: id, name: 'Headset $id', isDefault: id == _default),
      ];

  @override
  int openOutput(
      {String? deviceId, int sampleRate = 24000, int bufferMs = 30000, int prerollMs = 320, int stereoMode = 0}) {
    opens++;
    asked.add('"${deviceId ?? ''}", ears $stereoMode');
    if (room.nowMs < _backAt) return -3;
    open = true;
    stopped = false;
    this.prerollMs = prerollMs;
    this.bufferMs = bufferMs;
    for (final l in lanes) {
      l
        .._fifo.clear()
        ..playing = false
        ..turn = null;
    }
    return ++handle;
  }

  @override
  void setStereoMode(int handle, int stereoMode) {}

  @override
  int pushLane(int handle, int lane, Float32List monoSamples) {
    if (!open || handle != this.handle) return -1;
    advance();
    final l = lanes[lane];
    final ms = monoSamples.length * 1000 ~/ voiceSampleRate;
    if (l.queued + ms > bufferMs) {
      refused++;
      return -2;
    }
    final r = room.voice.byId((monoSamples[0] * 32768 / gain).round());
    if (r != null) {
      final turn = l.turn ??= _newTurn(lane);
      if (turn.requests.isEmpty || !identical(turn.requests.last, r)) turn.requests.add(r);
      r.turn = turn;
      l._fifo.add(_Queued(r, ms, r.pushedMs));
      r.pushedMs += ms;
    } else {
      l._fifo.add(_Queued(null, ms, 0));
    }
    if (!l.playing && l.queued >= prerollMs) l.playing = true;
    return 0;
  }

  VoiceTurn _newTurn(int lane) {
    final turn = VoiceTurn(lane, room.nowMs);
    turns.add(turn);
    return turn;
  }

  /// The turn's audio is complete: a rest shorter than the pre-roll is padded with silence so that
  /// it plays, and the voice ends when its own audio has run out.
  @override
  void endTurn(int handle, int lane) {
    if (!open || handle != this.handle) return;
    advance();
    final l = lanes[lane];
    final rest = l.queued;
    var ahead = 0, voiceEnd = 0;
    for (final q in l._fifo) {
      ahead += q.ms;
      if (q.request != null) voiceEnd = ahead;
    }
    if (rest > 0 && rest < prerollMs) l._fifo.add(_Queued(null, prerollMs - rest + 40, 0));
    if (l.queued > 0) l.playing = true;
    final turn = l.turn;
    l
      ..turn = null
      ..lastTurn = turn;
    if (turn == null) return;
    turn.endMs = voiceEnd > 0 || l.played.isEmpty ? room.nowMs + voiceEnd : l.played.last.$2;
    if (stopped) turn.cut = true; // it will never play out
    room.voiceEnded(turn);
  }

  @override
  void clearLane(int handle, int lane, {int fadeMs = 15}) {
    if (!open || handle != this.handle) return;
    advance();
    final l = lanes[lane];
    final thrown = l._voiceQueued;
    l
      ..clearedMs += thrown
      ..lastClearAt = room.nowMs
      ..lastClearMs = (l.lastClearAt == room.nowMs ? l.lastClearMs : 0) + thrown
      .._fifo.clear()
      ..playing = false;
    final turn = l.turn ?? l.lastTurn;
    l.turn = null;
    if (turn != null && (turn.endMs == null || turn.endMs! > room.nowMs)) {
      turn
        ..endMs = room.nowMs
        ..cut = true;
    }
  }

  @override
  NativeLaneStats laneStats(int handle, int lane) {
    if (!open || handle != this.handle) return const NativeLaneStats(queuedMs: 0, isPlaying: false);
    advance();
    return NativeLaneStats(queuedMs: lanes[lane].queued, isPlaying: lanes[lane].playing);
  }

  @override
  bool isOutputHealthy(int handle) => ready && handle == this.handle;

  /// What the output still held goes with it.
  @override
  void closeOutput(int handle) {
    closes++;
    if (handle != this.handle || !open) return;
    advance();
    if (!stopped) _gone();
    for (final l in lanes) {
      for (final q in l._fifo) {
        q.request?.lostMs += q.ms;
        q.request?.goneAtMs ??= room.nowMs;
      }
      l
        ..clearedMs += l._voiceQueued
        .._fifo.clear()
        ..playing = false
        ..lastTurn = l.turn ?? l.lastTurn
        ..turn = null;
    }
    open = stopped = false;
  }
}

/// What a scripted stream's cancel returns: a future of the test's zone. Without it the stream
/// library answers a cancel with a future of the root zone, which fake time never completes, and
/// an error read through `yield*` (as the session reads a voice) would arrive only after the test.
Future<void> _cancelled() => Future<void>.value();

/// The scripted voice: its audio carries the number of its request in every sample, so the output
/// knows whose audio it plays. All its timers end when its stream is cancelled.
class RoomVoice implements Voice {
  RoomVoice(this.room);

  /// As both voice adapters do: a clause that gives no audio for this long has failed.
  static const int stallMs = 10000;

  final Room room;
  final List<VoiceRequest> requests = [];

  /// Answers the app listens to and has not let go: cancelled, or done.
  int listened = 0;

  /// Per ear: requests being answered now, and audio given to the app so far.
  final List<int> active = [0, 0];
  final List<int> yieldedMs = [0, 0];

  VoiceRequest? byId(int id) => id >= 1 && id <= requests.length ? requests[id - 1] : null;

  @override
  Stream<Uint8List> speak(String text, Lang lang) {
    final plan = room.plan, lane = laneOf(lang);
    final nth = requests.where((r) => r.text == text).length;
    final r = VoiceRequest(requests.length + 1, text, lang, room.nowMs, plan.voiceMs(text));
    requests.add(r);
    final kind = plan.voiceKind(text);
    final timers = <Timer>[];
    late final StreamController<Uint8List> out;
    var live = false;
    void end() {
      if (live) active[lane]--;
      live = false;
      if (!out.isClosed) unawaited(out.close());
    }

    void chunk(int at) {
      if (out.isClosed) return;
      final ms = math.min(200, r.plannedMs - at), samples = ms * voiceSampleRate ~/ 1000;
      out.add((Int16List(samples)..fillRange(0, samples, r.id)).buffer.asUint8List());
      yieldedMs[lane] += ms;
      if (kind == VoiceKind.breaks) {
        out.addError(StateError('voice stream broke (room)'));
        end();
      } else if (at + ms >= r.plannedMs) {
        end();
      } else {
        timers.add(room.after(plan.voiceChunkGapMs, () => chunk(at + ms)));
      }
    }

    out = StreamController<Uint8List>(onListen: () {
      live = true;
      active[lane]++;
      listened++;
      if (kind == VoiceKind.silentAll || (kind == VoiceKind.silentOnce && nth == 0)) {
        timers.add(room.after(stallMs, () {
          out.addError(StateError('the voice stalled (room)'));
          end();
        }));
        return;
      }
      final first = kind == VoiceKind.slowFirst ? plan.slowVoiceMs(text) : plan.voiceFirstMs;
      timers.add(room.after(first, () {
        if (kind == VoiceKind.failAll || (kind == VoiceKind.failOnce && nth == 0)) {
          out.addError(StateError('voice failed (room)'));
          end();
        } else if (kind == VoiceKind.empty) {
          end();
        } else {
          chunk(0);
        }
      }));
    }, onCancel: () {
      for (final t in timers) {
        t.cancel();
      }
      if (live) active[lane]--;
      live = false;
      listened--;
      return _cancelled();
    });
    return out.stream;
  }
}

/// The scripted translator: the plan's translation of each text, streamed in pieces, with the
/// plan's failures. All its timers end when its stream is cancelled.
class RoomTranslator implements Translator {
  RoomTranslator(this.room);

  final Room room;
  /// Each request, with [firstMs]: when the first try of its run (the same request object) was made.
  final List<({String text, Lang from, int atMs, int firstMs})> requests = [];
  final Expando<int> _firstMs = Expando();
  final List<int> _open = [];

  /// The tokens each request reported with its last piece, by its place in [requests]: one per character of the
  /// text asked, and one per character of the answer.
  final Map<int, Usage> reported = {};

  /// Answers the app listens to and has not let go: cancelled, or done.
  int listened = 0;

  /// Requests a sentence may still be waiting for: unanswered and younger than both deadlines.
  int get active {
    _open.removeWhere((at) => room.nowMs - at > 5500);
    return _open.length;
  }

  @override
  Stream<TranslationUpdate> translate(TranslationRequest request) {
    final plan = room.plan, text = request.text, at = room.nowMs;
    final nth = requests.where((q) => q.text == text).length, index = requests.length;
    requests.add((text: text, from: request.from, atMs: at, firstMs: _firstMs[request] ??= at));
    final kind = plan.mtKind(text);
    final pieces = plan.cut(plan.translationOf(text, request.to));
    final timers = <Timer>[];
    late final StreamController<TranslationUpdate> out;
    void end() {
      _open.remove(at);
      if (!out.isClosed) unawaited(out.close());
    }

    void piece(int i) {
      if (out.isClosed) return;
      if (kind == MtKind.breaks && i == pieces.length - 1) {
        out.addError(StateError('translator stream broke (room)'));
        return end();
      }
      final last = i == pieces.length - 1;
      if (last) reported[index] = Usage(inputTokens: text.length, outputTokens: pieces.join().length);
      out.add(TranslationUpdate(pieces.take(i + 1).join(), usage: last ? reported[index] : null));
      if (last) return end();
      timers.add(room.after(plan.mtGapMs(text), () => piece(i + 1)));
    }

    out = StreamController<TranslationUpdate>(onListen: () {
      _open.add(at);
      listened++;
      if (kind == MtKind.never) return;
      final delay = switch (kind) {
        MtKind.late => 5600 + plan.hash(text, 24) % 1200,
        MtKind.slowOnce when nth == 0 => 2900 + plan.hash(text, 24) % 900,
        MtKind.slow => 1200 + plan.hash(text, 24) % 1100,
        _ => plan.mtDelayMs(text),
      };
      timers.add(room.after(delay, () {
        if (kind == MtKind.failAll || (kind == MtKind.failOnce && nth == 0)) {
          out.addError(StateError('translator failed (room)'));
          end();
        } else {
          piece(0);
        }
      }));
    }, onCancel: () {
      for (final t in timers) {
        t.cancel();
      }
      _open.remove(at);
      listened--;
      return _cancelled();
    });
    return out.stream;
  }
}

/// The Mandarin-pinned re-hearing: it reads which samples it was given and answers what the plan
/// says a Mandarin recognizer hears in them.
class RoomRehearer implements Rehearer {
  RoomRehearer(this.room);

  final Room room;
  int active = 0;

  /// Each call: when it came, the samples it was given and its answer (null: it failed).
  final List<({int atMs, int from, int to, String? answer})> calls = [];

  @override
  Future<String> rehear(Uint8List pcm16, {required Lang pinned}) {
    var from = -1, to = -1;
    final heard = <String>[];
    var fails = false;
    for (final (first, count) in readIndexes(pcm16)) {
      if (first < 0) continue;
      if (from < 0) from = first;
      to = first + count;
      for (final s in room.stretchesIn(first, first + count)) {
        final p = s.piece;
        final said = p.kind == PieceKind.other ? room.plan.rehear[p.text] : (_hanChar.hasMatch(p.text) ? p.text : '');
        if (said == null) fails = true;
        if (said != null && said.isNotEmpty && !heard.contains(said)) heard.add(said);
      }
    }
    final answer = fails ? null : heard.join();
    calls.add((atMs: room.nowMs, from: from, to: to, answer: answer));
    final done = Completer<String>();
    active++;
    room.after(300 + room.plan.hash('$from', 41) % 500, () {
      active--;
      answer == null ? done.completeError(StateError('re-hearing failed (room)')) : done.complete(answer);
    });
    return done.future;
  }
}

/// The journal in memory, with the call millisecond of every row.
class TimedJournal extends MemoryJournal {
  TimedJournal(this.room);

  final Room room;
  final List<int> atMs = [];

  @override
  void append(Map<String, Object?> event) {
    super.append(event);
    atMs.add(room.nowMs);
    room.onRow(rows.last);
  }
}
