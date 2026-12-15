/// The recognition service of a random call, behind a fake socket. It reads the sample indexes in
/// the audio it is sent, so it knows which samples of the recording each connection really got.
/// It hears a piece of speech only in the samples that carry it, ends a sentence after the
/// silence the client asked for, and reports times in milliseconds of its own stream, as the real
/// services do. It speaks both protocols the adapters use: the realtime events of
/// qwen3-asr-flash-realtime and the DashScope duplex task, which the recognizers of `tool/` speak
/// since P1b-5 (their calls: `tool_task_calls_test.dart`). What it finished is the test's record
/// of the call.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:live_translator_2/providers/transport.dart';

import 'call_plan.dart';
import 'room.dart';

/// Samples [from, to) of the recording as the service heard them: [piece]'s audio from [src].
class HeardPart {
  HeardPart(this.piece, this.from, this.to, this.src);

  final Piece piece;
  final int from;
  int to;
  final int src;

  Iterable<int> get tokens => piece.tokensIn(src, to - from);
  String get text => tokens.map((i) => piece.tokens[i]).join();

  /// The whole piece, from its first sample to its last.
  bool get whole => src == 0 && to - from == piece.samples;

  /// Words of a person in it (a bare figure is not a word).
  bool get personWords => piece.isPerson && tokens.any((i) => letter.hasMatch(piece.tokens[i]));
}

/// The text of [parts] in order; pieces are a space apart.
String textOf(List<HeardPart> parts) {
  final b = StringBuffer();
  Piece? last;
  for (final p in parts) {
    final t = p.text;
    if (t.isEmpty) continue;
    if (last != null && !identical(last, p.piece) && !b.toString().endsWith(' ')) b.write(' ');
    b.write(t);
    last = p.piece;
  }
  return b.toString().trim();
}

/// One sentence the service finished and sent on an open connection.
class Heard {
  Heard(this.conn, this.parts, this.text, this.label, this.failed, this.atMs);

  final int conn;
  final List<HeardPart> parts;
  final String text;
  final String label;

  /// The service heard it and could not transcribe it.
  final bool failed;

  /// When the service sent it.
  final int atMs;

  /// The samples it was spoken in: from its first voiced sample to the end of its last.
  int get from => parts.first.from;
  int get to => parts.last.to;
  bool get personWords => parts.any((p) => p.personWords);
  bool get onlyTags => parts.every((p) => p.piece.kind == PieceKind.tag || p.tokens.isEmpty);
  bool get anyEcho => parts.any((p) => p.piece.kind == PieceKind.echo && p.tokens.isNotEmpty);
}

/// One connection as the service saw it.
class ConnLog {
  ConnLog(this.id, this.openedMs);

  final int id;
  final int openedMs;

  /// When the opening message was answered, and when the connection ended.
  int? readyMs;
  int? closedMs;

  /// The stretches of the recording it was sent, in order.
  final List<(int, int)> received = [];

  /// Sentences with words that it had heard and not yet sent when it ended.
  final List<(int, int)> unfinished = [];

  /// The speech it was hearing when it ended, if no word of it was whole yet.
  final List<(int, int)> begun = [];

  void got(int first, int count) {
    if (received.isNotEmpty && received.last.$2 == first) {
      received[received.length - 1] = (received.last.$1, first + count);
    } else {
      received.add((first, first + count));
    }
  }

  /// Samples of [from, to) it was not sent.
  int missing(int from, int to) {
    var left = to - from;
    for (final (a, b) in received) {
      left -= math.max(0, math.min(b, to) - math.max(a, from));
    }
    return left;
  }
}

class RoomSocket implements WireSocket {
  final StreamController<Object?> _toClient = StreamController<Object?>();
  void Function(Map<String, Object?> message)? onJson;
  void Function(Uint8List bytes)? onBytes;
  void Function()? onClosed;
  bool closed = false;
  int? _code;
  String? _reason;

  @override
  Stream<Object?> get messages => _toClient.stream;

  @override
  void sendText(String text) {
    if (closed) throw StateError('socket closed (room)');
    onJson?.call(jsonDecode(text) as Map<String, Object?>);
  }

  @override
  void sendBytes(List<int> bytes) {
    if (closed) throw StateError('socket closed (room)');
    onBytes?.call(bytes is Uint8List ? bytes : Uint8List.fromList(bytes));
  }

  @override
  Future<void> close([int? code, String? reason]) async => _end();

  @override
  int? get closeCode => _code;

  @override
  String? get closeReason => _reason;

  void serve(Map<String, Object?> event) {
    if (!closed) _toClient.add(jsonEncode(event));
  }

  /// The server closes the connection.
  void drop({int code = 1006, String reason = ''}) {
    if (closed) return;
    _code = code;
    _reason = reason;
    _end();
  }

  void _end() {
    if (closed) return;
    closed = true;
    unawaited(_toClient.close()); // not awaited: a cancelled controller's close future lives outside fake time
    onClosed?.call();
  }
}

class _Segment {
  _Segment(this.item, this.startPos);

  final String item;
  final int startPos;
  int endPos = 0;
  final List<HeardPart> parts = [];
  String shown = '';
  int shownAt = -1;

  bool get words => parts.any((p) => p.tokens.isNotEmpty);
}

class RoomAsr {
  RoomAsr(this.room) {
    for (final f in plan.faults) {
      room.after(f.atMs, () => _fault(f));
    }
  }

  final Room room;
  final List<ConnLog> conns = [];

  /// Every sentence the service finished and sent, in the order it sent them.
  final List<Heard> heard = [];
  int failedOpens = 0;
  int _failNext = 0;
  int _again = -1;
  _Conn? _last;

  CallPlan get plan => room.plan;

  /// The adapters' way to the network.
  Future<WireSocket> open(Uri url, Map<String, String> headers) {
    final done = Completer<WireSocket>();
    void answer() {
      if (_failNext > 0) {
        _failNext--;
        failedOpens++;
        done.completeError(const SocketException('connection refused (room)'));
        return;
      }
      final conn = _last = _Conn(this, ConnLog(conns.length + 1, room.nowMs), task: url.path.endsWith('/inference'));
      conns.add(conn.log);
      done.complete(conn.socket);
    }

    if (plan.connectMs == 0) {
      answer();
    } else {
      room.after(plan.connectMs, answer);
    }
    return done.future;
  }

  void _ready(_Conn conn) {
    conn.log.readyMs = room.nowMs;
    if (_again < 0) return;
    room.after(_again, conn.socket.drop);
    _again = -1;
  }

  void _fault(Fault f) {
    _failNext = f.failConnects;
    _again = f.againAfterMs;
    final conn = _last;
    if (conn == null || conn.socket.closed) return;
    if (f.withError) conn.error();
    conn.socket.drop();
  }
}

class _Conn {
  _Conn(this.asr, this.log, {required this.task}) {
    socket
      ..onJson = _onJson
      ..onBytes = _audio
      ..onClosed = _gone;
    if (!task) _send('session.created', {'session': <String, Object?>{'id': 'sess_${log.id}'}});
  }

  final RoomAsr asr;
  final ConnLog log;

  /// The DashScope task protocol; otherwise the realtime events.
  final bool task;
  final RoomSocket socket = RoomSocket();
  final List<_Segment> _closing = [];
  String _taskId = '';
  _Segment? _seg;
  int _pos = 0;
  int _eos = 400 * 16;
  int _items = 0;
  int _events = 0;

  void _send(String type, [Map<String, Object?> fields = const {}]) =>
      socket.serve({'event_id': 'event_${++_events}', 'type': type, ...fields});

  void _sendTask(String event, [Map<String, Object?> more = const {}]) => socket.serve({
        'header': {'event': event, 'task_id': _taskId, ...more},
        'payload': <String, Object?>{},
      });

  void _sentence(_Segment s, String text, {required bool end}) => socket.serve({
        'header': {'event': 'result-generated', 'task_id': _taskId},
        'payload': {
          'output': {
            'sentence': {
              'begin_time': s.startPos ~/ 16,
              'end_time': end ? (s.endPos + 15) ~/ 16 : null,
              'text': text,
              'sentence_end': end,
            },
          },
        },
      });

  void _onJson(Map<String, Object?> m) {
    if (task) {
      final header = m['header'] as Map<String, Object?>;
      _taskId = '${header['task_id']}';
      switch (header['action']) {
        case 'run-task':
          final parameters = (m['payload'] as Map<String, Object?>)['parameters'] as Map<String, Object?>;
          _eos = (parameters['max_sentence_silence'] as int) * 16;
          _sendTask('task-started');
          asr._ready(this);
        case 'finish-task':
          _flush();
          _sendTask('task-finished');
          socket.drop(code: 1000);
      }
      return;
    }
    switch (m['type']) {
      case 'session.update':
        final session = m['session'] as Map<String, Object?>;
        _eos = ((session['turn_detection'] as Map<String, Object?>)['silence_duration_ms'] as int) * 16;
        _send('session.updated', {'session': session});
        asr._ready(this);
      case 'input_audio_buffer.append':
        _audio(base64Decode(m['audio'] as String));
      case 'session.finish':
        _flush();
        _send('session.finished');
        socket.drop(code: 1000);
    }
  }

  void error() {
    if (task) {
      _sendTask('task-failed', {'error_code': 'InternalError', 'error_message': 'server error (room)'});
    } else {
      _send('error', {
        'error': {'code': 'InternalError', 'message': 'server error (room)'},
      });
    }
  }

  void _gone() {
    log.closedMs = asr.room.nowMs;
    for (final s in [..._closing, ?_seg]) {
      final span = (s.parts.first.from, s.parts.last.to);
      if (s.words) {
        log.unfinished.add(span);
      } else if (identical(s, _seg)) {
        log.begun.add(span);
      }
    }
    _closing.clear();
    _seg = null;
  }

  void _audio(Uint8List pcm) {
    for (final (first, count) in readIndexes(pcm)) {
      if (first < 0) {
        _quiet(count);
        continue;
      }
      log.got(first, count);
      var at = first;
      for (final s in asr.room.stretchesIn(first, first + count)) {
        final a = math.max(s.from, at), b = math.min(s.to, first + count);
        if (b <= a) continue;
        _quiet(a - at);
        _voiced(s, a, b);
        at = b;
      }
      _quiet(first + count - at);
    }
    _partial();
  }

  /// Samples without speech: after the end-of-sentence wait the sentence is over.
  void _quiet(int samples) {
    if (samples <= 0) return;
    _pos += samples;
    final s = _seg;
    if (s != null && _pos - s.endPos >= _eos) _close(s);
  }

  void _voiced(Stretch stretch, int a, int b) {
    var s = _seg;
    if (s == null) {
      s = _seg = _Segment('item_${++_items}', _pos);
      if (!task) _send('input_audio_buffer.speech_started', {'audio_start_ms': _pos ~/ 16, 'item_id': s.item});
    }
    final src = stretch.src + a - stretch.from;
    final last = s.parts.isEmpty ? null : s.parts.last;
    if (last != null && identical(last.piece, stretch.piece) && last.to == a && last.src + last.to - last.from == src) {
      last.to = b;
    } else {
      s.parts.add(HeardPart(stretch.piece, a, b, src));
    }
    _pos += b - a;
    s.endPos = _pos;
  }

  /// The live text: when it first has words, then every 300 ms of audio while it changes, and
  /// once more when the speaker has been quiet for 100 ms.
  void _partial() {
    final s = _seg;
    if (s == null) return;
    final text = textOf(s.parts);
    if (text.isEmpty || text == s.shown) return;
    if (s.shownAt >= 0 && _pos - s.shownAt < 4800 && _pos - s.endPos < 1600) return;
    s
      ..shown = text
      ..shownAt = _pos;
    if (task) {
      _sentence(s, text, end: false);
    } else {
      final sure = text.length * 2 ~/ 3;
      _send('conversation.item.input_audio_transcription.text',
          {'item_id': s.item, 'text': text.substring(0, sure), 'stash': text.substring(sure), ..._language(s)});
    }
  }

  Map<String, Object?> _language(_Segment s) {
    final label = _label(s);
    return label.isEmpty ? const {} : {'language': label};
  }

  /// The label of the piece most of the words belong to.
  String _label(_Segment s) {
    var best = 0, label = '';
    for (final p in s.parts) {
      final n = p.tokens.length;
      if (n > best) (best, label) = (n, p.piece.label);
    }
    return label;
  }

  void _close(_Segment s) {
    _seg = null;
    if (!task) _send('input_audio_buffer.speech_stopped', {'audio_end_ms': (s.endPos + 15) ~/ 16, 'item_id': s.item});
    _closing.add(s);
    final wait = asr.plan.finalLatencyMs;
    if (wait == 0) {
      _final(s);
    } else {
      asr.room.after(wait, () => _final(s));
    }
  }

  void _final(_Segment s) {
    if (socket.closed || !_closing.remove(s)) return;
    final text = textOf(s.parts);
    final failed = !task && asr.plan.unheard.contains(text);
    asr.heard.add(Heard(log.id, s.parts, failed ? '' : text, _label(s), failed, asr.room.nowMs));
    if (task) {
      _sentence(s, text, end: true);
    } else if (failed) {
      _send('conversation.item.input_audio_transcription.failed', {
        'item_id': s.item,
        'error': {'code': 'InternalError', 'message': 'transcription failed (room)'},
      });
    } else {
      _send('conversation.item.input_audio_transcription.completed',
          {'item_id': s.item, 'transcript': text, ..._language(s)});
    }
  }

  /// The client asked to finish: what is pending is answered at once.
  void _flush() {
    for (final s in _closing.toList()) {
      _final(s);
    }
    final s = _seg;
    if (s == null) return;
    _seg = null;
    if (!task) _send('input_audio_buffer.speech_stopped', {'audio_end_ms': (s.endPos + 15) ~/ 16, 'item_id': s.item});
    _closing.add(s);
    _final(s);
  }
}
