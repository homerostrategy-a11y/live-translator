/// How the provider adapters reach the network: a WebSocket, an HTTP POST whose answer streams,
/// and a reader for server-sent events. Tests stand fakes in for both, so no test touches the
/// network. Nothing here knows a provider.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Cuts PCM16 into whole samples: an odd byte at the end waits for the next piece.
class WholeSamples {
  int? _odd;

  Uint8List take(Uint8List bytes) {
    final odd = _odd;
    final all = odd == null ? bytes : (Uint8List(bytes.length + 1)..[0] = odd..setRange(1, bytes.length + 1, bytes));
    final even = all.length & ~1;
    _odd = even < all.length ? all[even] : null;
    return even == all.length ? all : Uint8List.sublistView(all, 0, even);
  }
}

/// A WebSocket as the adapters see it: text frames arrive as [String], binary ones as `List<int>`.
abstract class WireSocket {
  Stream<Object?> get messages;
  void sendText(String text);
  void sendBytes(List<int> bytes);
  Future<void> close([int? code, String? reason]);
  int? get closeCode;
  String? get closeReason;
}

typedef SocketOpener = Future<WireSocket> Function(Uri url, Map<String, String> headers);

/// dart:io supplies a string (even '') for a received close frame, but null for its own 1001 pong timeout.
String socketCloseReason(WireSocket socket) {
  final code = socket.closeCode, raw = socket.closeReason, reason = raw?.trim() ?? '';
  final timeout = RegExp(r'(ping|pong|keep[ -]?alive).*timed?\s*out', caseSensitive: false);
  final label = switch (code) {
    _ when timeout.hasMatch(reason) => '${code ?? "no close code"} keepalive timeout',
    null => 'transport closed without a close code (possible keepalive timeout)',
    1006 => '1006 abnormal close (transport or keepalive timeout)',
    1001 when raw == null => '1001 local keepalive timeout (no pong)',
    1001 => 'closed by the server: 1001 going away',
    _ => 'closed by the server: $code',
  };
  return reason.isEmpty ? label : '$label $reason';
}

/// Bounds the dial and releases a late connection. Real sockets use a 20 s keepalive between sentences.
Future<WireSocket> openSocket(Uri url, Map<String, String> headers, {SocketOpener? open}) async {
  final connecting = open?.call(url, headers) ?? WebSocket.connect(url.toString(), headers: headers).then((ws) {
    ws.pingInterval = const Duration(seconds: 20);
    return _IoSocket(ws);
  });
  return connecting.timeout(const Duration(seconds: 10), onTimeout: () {
    connecting.then((lateSocket) => lateSocket.close()).ignore();
    throw TimeoutException('WebSocket connection timed out');
  });
}

class _IoSocket implements WireSocket {
  _IoSocket(this._ws);

  final WebSocket _ws;

  @override
  Stream<Object?> get messages => _ws;

  @override
  void sendText(String text) => _ws.add(text);

  @override
  void sendBytes(List<int> bytes) => _ws.add(bytes);

  @override
  Future<void> close([int? code, String? reason]) => _ws.close(code, reason);

  @override
  int? get closeCode => _ws.closeCode;

  @override
  String? get closeReason => _ws.closeReason;
}

/// An HTTP answer whose body streams as it arrives.
class WireResponse {
  WireResponse(this.status, this.body);

  final int status;
  final Stream<List<int>> body;

  Future<String> text() => utf8.decodeStream(body);

  /// Abort a pending read even if headers arrived just after cancellation. Also covers error bodies.
  WireResponse cancelOn(Future<void> cancelled) {
    final out = StreamController<List<int>>(sync: true);
    StreamSubscription<List<int>>? sub;
    Future<void>? cancelBody() {
      final active = sub;
      sub = null;
      return active?.cancel();
    }

    out.onListen = () {
      sub = body.listen(out.add, onError: out.addError, onDone: () {
        sub = null; // Closing out also invokes onCancel. The body has already finished.
        unawaited(out.close());
      });
      unawaited(cancelled.then((_) {
        final cleanup = cancelBody();
        if (cleanup == null) return;
        cleanup.ignore();
        out.addError(StateError('HTTP response cancelled'));
        unawaited(out.close());
      }));
    };
    out.onPause = () => sub?.pause();
    out.onResume = () => sub?.resume();
    out.onCancel = cancelBody;
    return WireResponse(status, out.stream);
  }
}

abstract class WireHttp {
  /// POSTs [body]. A body read to its end leaves its connection open for the next request to
  /// that host; cancelling the body's subscription abandons the request and closes it.
  Future<WireResponse> post(Uri url, Map<String, String> headers, String body);

  /// Opens a connection to [url]'s host and leaves it open for the next request there: a HEAD
  /// with no header of ours, so it carries no key and calls no model. Gives the answer's status.
  Future<int> warm(Uri url);
  void close();
}

/// A POST can also be abandoned while waiting for headers, before its response body exists to cancel.
abstract interface class CancellableWireHttp implements WireHttp {
  @override
  Future<WireResponse> post(Uri url, Map<String, String> headers, String body, {Future<void>? cancelled});
}

/// One HTTP client for the whole call, so its connections stay open between requests
/// (speedup 4). It does not close an idle connection while the call runs ([keepIdle]); [close]
/// ends them all after it. How long the service keeps an idle one is open for P1b.
class IoHttp implements CancellableWireHttp {
  /// dart:io has no setting for "never": a day stands for it.
  static const Duration keepIdle = Duration(hours: 24);

  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10)
    ..idleTimeout = keepIdle;

  @override
  Future<WireResponse> post(Uri url, Map<String, String> headers, String body, {Future<void>? cancelled}) async {
    HttpClientRequest? waiting;
    var aborted = false;
    unawaited(cancelled?.then((_) { aborted = true; waiting?.abort(); }));
    final req = await _client.postUrl(url);
    if (aborted) {
      req.done.ignore();
      req.abort();
      throw StateError('HTTP request cancelled');
    }
    waiting = req;
    try {
      headers.forEach(req.headers.set);
      req.add(utf8.encode(body));
      final res = await req.close();
      return WireResponse(res.statusCode, res);
    } finally {
      waiting = null;
    }
  }

  @override
  Future<int> warm(Uri url) async {
    final req = await _client.headUrl(url);
    req.followRedirects = false;
    final res = await req.close().timeout(const Duration(seconds: 10));
    await res.drain<void>();
    return res.statusCode;
  }

  @override
  void close() => _client.close(force: true);
}

/// One server-sent event: its `event:` name ('' if none), its `data:` lines joined, and the
/// status of a DashScope `:HTTP_STATUS/<code>` comment line, if one came with it.
class SseEvent {
  const SseEvent(this.event, this.data, {this.status});

  final String event;
  final String data;
  final int? status;
}

final RegExp _httpStatus = RegExp(r'HTTP_STATUS/(\d+)');

/// The events of a body as they come. Not a generator: cancelling this stream's subscription
/// cancels the body's at once, which is what closes the connection of an answer given up.
Stream<SseEvent> readSse(Stream<List<int>> bytes) {
  var event = '';
  int? status;
  final data = <String>[];
  void onLine(String line, EventSink<SseEvent> out) {
    if (line.isEmpty) {
      if (data.isNotEmpty) out.add(SseEvent(event, data.join('\n'), status: status));
      event = '';
      status = null;
      data.clear();
    } else if (line.startsWith(':')) {
      final m = _httpStatus.firstMatch(line);
      if (m != null) status = int.parse(m.group(1)!);
    } else {
      final colon = line.indexOf(':');
      final field = colon < 0 ? line : line.substring(0, colon);
      var value = colon < 0 ? '' : line.substring(colon + 1);
      if (value.startsWith(' ')) value = value.substring(1);
      if (field == 'event') event = value.trim();
      if (field == 'data') data.add(value);
    }
  }

  final lines = bytes.transform(utf8.decoder).transform(const LineSplitter());
  return lines.transform(StreamTransformer.fromHandlers(handleData: onLine, handleDone: (out) {
    onLine('', out);
    out.close();
  }));
}

/// A provider's refusal or failure; its text is already free of keys.
class ProviderError implements Exception {
  ProviderError(this.message, {this.code, this.status});

  final String message;
  final String? code;
  final int? status;

  @override
  String toString() => [if (status != null) 'HTTP $status', ?code, message].where((s) => s.isNotEmpty).join(': ');
}

Map<String, Object?>? asMap(Object? v) => v is Map<String, Object?> ? v : null;

int? asInt(Object? v) => v is int ? v : (v is num ? v.round() : (v is String ? int.tryParse(v) : null));

String asText(Object? v) => v is String ? v : (v == null ? '' : '$v');

/// Parses one JSON object; null for anything else.
Map<String, Object?>? decodeObject(String text) {
  try {
    return asMap(jsonDecode(text));
  } catch (_) {
    return null;
  }
}
