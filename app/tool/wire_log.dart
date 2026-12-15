/// P1b-4 (7 Dec 2026): the wire of a replay, for the protocol questions and the request counts of the measured run
/// (README section 6, row P1b-4). `tool/replay.dart --wire FILE` hands the call's stages a client and a socket opener
/// that log, as JSON lines with the ms since the log opened: each HTTP request (its path and body), its status and
/// local port (the same port is the same connection), each piece of its body with its time, and the body's end or the
/// client's cancel; the warm-up's status, its local port when the client gives it ([WarmPort]) and its error; each
/// WebSocket connect, each message both ways and the close. Every line is whole (fix round 1: no cut). Audio is
/// logged by its size only (microphone appends are counted, not logged), and every line goes through the endpoint's
/// redaction (key and workspace id; fix round 2: also a tail that begins one, when a body ends early). An HTTP body's
/// pieces are redacted together, so a key split between two pieces is caught: they are held and written, each with
/// its own arrival time, when the body ends, errs or is cancelled (or the log closes), so the file is in time order
/// except for them (`tool/measure.dart` reads the lines by time). The stages themselves are the app's, unchanged.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:live_translator_2/providers/transport.dart';

import 'wire_audio.dart';

export 'wire_audio.dart' show withoutAudio;

/// A client that tells the local port its last warm-up went over. The app's [IoHttp] does not, so a replay's
/// warm-up is logged with port `-` and the first new connection after it is counted apart as unknown.
abstract class WarmPort {
  int? get warmPort;
}

class WireLog {
  WireLog(this._sink, this.redact, {WireHttp? http, SocketOpener? open, Iterable<String> secrets = const []})
      : _inner = http ?? IoHttp(),
        _opener = open ?? openSocket,
        _secrets = [for (final s in secrets) if (s.trim().length >= 4) s.trim()];

  final IOSink _sink;

  /// Takes the key and the workspace id out of a line.
  final String Function(Object? text) redact;

  /// The key and the workspace id themselves, for a body that ends early (fix round 2, point 8): a tail that is the
  /// start of one of them, 4 characters or more, is taken out too, since [redact] knows only whole ones.
  final List<String> _secrets;

  /// [text] without a tail that begins one of [_secrets].
  String cutSecretTail(String text) {
    for (final s in _secrets) {
      for (var n = s.length - 1; n >= 4; n--) {
        if (text.endsWith(s.substring(0, n))) return '${text.substring(0, text.length - n)}[REDACTED, cut]';
      }
    }
    return text;
  }
  final WireHttp _inner;
  final SocketOpener _opener;
  final Stopwatch _clock = Stopwatch()..start();
  int _posts = 0, _sockets = 0;

  /// The bodies whose pieces are held, by request number.
  final Map<int, _Body> _held = {};

  /// One line, whole: audio out, then the key and the workspace id out. [at] is the ms of a piece held back.
  void log(String dir, String msg, {int? at}) =>
      _sink.writeln(jsonEncode({'t_ms': at ?? _clock.elapsedMilliseconds, 'dir': dir, 'msg': _clean(msg)}));

  String _clean(String msg) => redact(withoutAudio(msg));

  /// The call's HTTP client: [IoHttp] (or the one given), logged.
  late final WireHttp http = _LoggedHttp(this);

  /// Opens a logged WebSocket.
  Future<WireSocket> open(Uri url, Map<String, String> headers) async {
    final n = ++_sockets;
    log('--', 'S$n connect ${url.path}?model=${url.queryParameters['model'] ?? ''}');
    try {
      final s = await _opener(url, headers);
      log('--', 'S$n open');
      return _LoggedSocket(this, s, n);
    } catch (e) {
      log('!!', 'S$n connect failed: $e');
      rethrow;
    }
  }

  Future<void> close() async {
    for (final b in [..._held.values]) {
      b.write(early: true);
    }
    _inner.close();
    await _sink.flush();
    await _sink.close();
  }
}

class _LoggedHttp implements WireHttp {
  _LoggedHttp(this.w);

  final WireLog w;

  @override
  Future<WireResponse> post(Uri url, Map<String, String> headers, String body) async {
    final n = ++w._posts;
    w.log('>>', 'POST#$n ${url.path} $body');
    final WireResponse res;
    try {
      res = await w._inner.post(url, headers, body);
    } catch (e) {
      w.log('!!', 'POST#$n failed: $e');
      rethrow;
    }
    final inner = res.body;
    w.log('<<',
        'POST#$n HTTP ${res.status} port ${inner is HttpClientResponse ? inner.connectionInfo?.localPort : '-'}');
    StreamSubscription<List<int>>? sub;
    final held = w._held[n] = _Body(w, n);
    var ended = false;
    late final StreamController<List<int>> out;
    out = StreamController<List<int>>(
      sync: true,
      onListen: () => sub = inner.listen((d) {
        held.add(d);
        out.add(d);
      }, onError: (Object e) {
        held.write(early: true);
        w.log('!!', 'POST#$n body error: $e');
        out.addError(e);
      }, onDone: () {
        ended = true;
        held.write();
        w.log('--', 'POST#$n body ended after ${held.count} pieces');
        unawaited(out.close());
      }),
      onPause: () => sub?.pause(),
      onResume: () => sub?.resume(),
      onCancel: () {
        if (ended) return null;
        held.write(early: true);
        w.log('--', 'POST#$n body cancelled by the client after ${held.count} pieces');
        return sub?.cancel();
      },
    );
    return WireResponse(res.status, out.stream);
  }

  @override
  Future<int> warm(Uri url) async {
    final int status;
    try {
      status = await w._inner.warm(url);
    } catch (e) {
      w.log('!!', 'HEAD ${url.path} failed: $e');
      rethrow;
    }
    final Object inner = w._inner;
    w.log('<<', 'HEAD ${url.path}: HTTP $status port ${(inner is WarmPort ? inner.warmPort : null) ?? '-'}');
    return status;
  }

  @override
  void close() => w._inner.close();
}

/// The pieces of one HTTP body, held until its end, its error or its cancel. They are written one line each, with
/// each one's arrival time, when the redaction of each alone gives the same text as that of all of them joined;
/// otherwise (a key, an audio field or a character split between two of them) as one line that keeps each piece's
/// byte count with its arrival time (fix round 2, point 21). A body that ends early (error, cancel, the log's close)
/// loses a tail that begins the key or the workspace id (point 8).
class _Body {
  _Body(this.w, this.n);

  final WireLog w;
  final int n;
  final List<(int, List<int>)> _pieces = [];
  int count = 0;

  void add(List<int> d) {
    count++;
    _pieces.add((w._clock.elapsedMilliseconds, List.of(d)));
  }

  void write({bool early = false}) {
    w._held.remove(n);
    if (_pieces.isEmpty) return;
    final first = count - _pieces.length + 1;
    String text(List<int> d) => utf8.decode(d, allowMalformed: true);
    final each = [for (final (_, d) in _pieces) w._clean(text(d))];
    var all = w._clean(text([for (final (_, d) in _pieces) ...d]));
    if (early) {
      each.last = w.cutSecretTail(each.last);
      all = w.cutSecretTail(all);
    }
    if (each.join() == all) {
      for (final (i, (t, d)) in _pieces.indexed) {
        w._sink.writeln(
            jsonEncode({'t_ms': t, 'dir': '<<', 'msg': 'POST#$n piece ${first + i} (${d.length} bytes) ${each[i]}'}));
      }
    } else {
      final each = [for (final (t, d) in _pieces) '${d.length} bytes at $t ms'].join(', ');
      w._sink.writeln(
          jsonEncode({'t_ms': _pieces.first.$1, 'dir': '<<', 'msg': 'POST#$n pieces $first to $count ($each) $all'}));
    }
    _pieces.clear();
  }
}

class _LoggedSocket implements WireSocket {
  _LoggedSocket(this.w, this._inner, this.n);

  final WireLog w;
  final WireSocket _inner;
  final int n;
  int _audioBytes = 0;
  late final Stream<Object?> _messages =
      _inner.messages.transform(StreamTransformer<Object?, Object?>.fromHandlers(handleData: (m, sink) {
    w.log('<<', 'S$n ${m is String ? m : 'binary ${(m as List<Object?>).length} bytes'}');
    sink.add(m);
  }, handleError: (e, st, sink) {
    w.log('!!', 'S$n error: $e');
    sink.addError(e, st);
  }, handleDone: (sink) {
    w.log('--', 'S$n closed: code ${_inner.closeCode} ${_inner.closeReason ?? ''}');
    sink.close();
  }));

  @override
  Stream<Object?> get messages => _messages;

  @override
  void sendText(String text) {
    if (text.contains('"input_audio_buffer.append"')) {
      _audioBytes += (RegExp(r'"audio"\s*:\s*"([^"]*)"').firstMatch(text)?[1]?.length ?? 0) * 3 ~/ 4;
    } else {
      w.log('>>', 'S$n $text (audio sent so far: $_audioBytes bytes)');
    }
    _inner.sendText(text);
  }

  @override
  void sendBytes(List<int> bytes) {
    _audioBytes += bytes.length;
    _inner.sendBytes(bytes);
  }

  @override
  Future<void> close([int? code, String? reason]) {
    w.log('--', 'S$n client closes (audio sent: $_audioBytes bytes)');
    return _inner.close(code, reason);
  }

  @override
  int? get closeCode => _inner.closeCode;

  @override
  String? get closeReason => _inner.closeReason;
}
