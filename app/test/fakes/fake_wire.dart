import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:live_translator_2/providers/transport.dart';

/// A WebSocket that never touches the network: the test plays the server.
class FakeSocket implements WireSocket {
  FakeSocket(this.url, this.headers);

  final Uri url;
  final Map<String, String> headers;
  final StreamController<Object?> _server = StreamController<Object?>();
  final List<Map<String, Object?>> sentJson = [];
  final List<Uint8List> sentBytes = [];

  /// The server's answer to each JSON message the client sends.
  void Function(FakeSocket socket, Map<String, Object?> message)? onJson;
  bool closed = false;
  bool closedByClient = false;
  int? _code;
  String? _reason;

  @override
  Stream<Object?> get messages => _server.stream;

  @override
  void sendText(String text) {
    if (closed) throw StateError('socket closed (fake)');
    final m = jsonDecode(text) as Map<String, Object?>;
    sentJson.add(m);
    onJson?.call(this, m);
  }

  @override
  void sendBytes(List<int> bytes) {
    if (closed) throw StateError('socket closed (fake)');
    sentBytes.add(Uint8List.fromList(bytes));
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    if (closed) return;
    closed = true;
    closedByClient = true;
    unawaited(_server.close()); // not awaited: see FakeMic.stop
  }

  @override
  int? get closeCode => _code;

  @override
  String? get closeReason => _reason;

  /// The server sends a JSON object, a raw text frame, or a binary frame.
  void serve(Object event) {
    if (!closed) _server.add(event is String || event is List<int> ? event : jsonEncode(event));
  }

  /// The server closes the connection.
  void drop({int code = 1006, String reason = ''}) {
    if (closed) return;
    closed = true;
    _code = code;
    _reason = reason;
    unawaited(_server.close());
  }

  Iterable<Map<String, Object?>> sent(String type) => sentJson.where((m) => m['type'] == type);

  /// Every byte of audio sent as JSON appends (base64) or binary frames.
  int get audioBytes =>
      sentBytes.fold(0, (n, b) => n + b.length) +
      sent('input_audio_buffer.append').fold(0, (n, m) => n + base64Decode(m['audio'] as String).length);
}

/// Opens [FakeSocket]s; [onOpen] sets up the server of each.
class FakeSockets {
  final List<FakeSocket> opened = [];
  void Function(FakeSocket socket)? onOpen;
  int failNext = 0;
  String failText = 'connection refused (fake)';

  /// An open whose URL this is true of fails with [failText] too.
  bool Function(Uri url)? failWhere;

  Future<WireSocket> open(Uri url, Map<String, String> headers) async {
    if (failNext > 0) {
      failNext--;
      throw SocketException(failText);
    }
    if (failWhere?.call(url) ?? false) throw SocketException(failText);
    final s = FakeSocket(url, headers);
    opened.add(s);
    onOpen?.call(s);
    return s;
  }

  FakeSocket get last => opened.last;

  Iterable<FakeSocket> forModel(String model) => opened.where((s) => s.url.queryParameters['model'] == model);
}

class FakeRequest {
  FakeRequest(this.url, this.headers, this.body, {this.connection = 0});

  final Uri url;
  final Map<String, String> headers;
  final String body;

  /// Which of the client's connections carried it, counted from 1 as they were opened.
  final int connection;

  Map<String, Object?> get json => jsonDecode(body) as Map<String, Object?>;
}

/// HTTP that never touches the network: [handler] answers each request. The connections are kept
/// as dart:io's client keeps them: a request takes an idle connection to its host or opens one;
/// the connection is idle again once the answer has been read to its end, and an answer whose
/// reading is cancelled before that closes it ([abandoned]); the client closes one that has been
/// idle for [IoHttp.keepIdle]; [close] closes all. [nowMs] tells the time for that: without it no
/// connection idles out. io_http_loopback_test.dart shows the same on the real client. One thing
/// is this fake's own: of several idle connections it takes the one idle longest, where dart:io
/// does not say which, so a test may count connections but not rely on which one a request took.
class FakeHttp implements WireHttp {
  FakeHttp(this.handler, {this.nowMs});

  FutureOr<WireResponse> Function(FakeRequest request) handler;
  final int Function()? nowMs;
  final List<FakeRequest> requests = [];

  /// The warm requests: each URL, and the connection it went over.
  final List<(Uri, int)> warms = [];

  /// What the service answers to a warm request, or the error the request ends with.
  int warmStatus = 404;
  Object? warmError;

  /// Connections opened so far, and those closed because the reading of an answer was cancelled.
  int opened = 0;
  int abandoned = 0;
  int closes = 0;
  final List<({int id, String origin, int sinceMs})> _idle = [];

  int _take(Uri url) {
    final now = nowMs?.call() ?? 0;
    _idle.removeWhere((c) => now - c.sinceMs >= IoHttp.keepIdle.inMilliseconds);
    final i = _idle.indexWhere((c) => c.origin == url.origin);
    return i < 0 ? ++opened : _idle.removeAt(i).id;
  }

  void _free(int id, Uri url) => _idle.add((id: id, origin: url.origin, sinceMs: nowMs?.call() ?? 0));

  @override
  Future<WireResponse> post(Uri url, Map<String, String> headers, String body) async {
    final id = _take(url);
    final r = FakeRequest(url, headers, body, connection: id);
    requests.add(r);
    final answered = handler(r);
    final res = answered is Future<WireResponse> ? await answered : answered;
    // The body as the adapter reads it: read to the end, its connection is idle again.
    late final StreamController<List<int>> out;
    StreamSubscription<List<int>>? sub;
    var ended = false;
    out = StreamController<List<int>>(
      sync: true,
      onListen: () => sub = res.body.listen(out.add, onError: out.addError, onDone: () {
        ended = true;
        _free(id, url);
        unawaited(out.close());
      }),
      onPause: () => sub?.pause(),
      onResume: () => sub?.resume(),
      // After the end there is nothing to cancel: a finished subscription's cancel future lives outside fake time.
      onCancel: () {
        if (ended) return null;
        abandoned++;
        return sub?.cancel();
      },
    );
    return WireResponse(res.status, out.stream);
  }

  /// The request holds its connection until it is answered, so one sent meanwhile opens another.
  @override
  Future<int> warm(Uri url) async {
    final id = _take(url);
    warms.add((url, id));
    await null;
    if (warmError case final e?) throw e;
    _free(id, url);
    return warmStatus;
  }

  @override
  void close() {
    closes++;
    _idle.clear();
  }
}

/// An answer whose body comes in [pieces]: the first after [first], the others [gap] apart.
WireResponse answer(int status, List<String> pieces, {Duration first = Duration.zero, Duration gap = Duration.zero}) {
  Stream<List<int>> body() async* {
    if (first > Duration.zero) await Future<void>.delayed(first);
    for (var i = 0; i < pieces.length; i++) {
      if (i > 0 && gap > Duration.zero) await Future<void>.delayed(gap);
      yield utf8.encode(pieces[i]);
    }
  }

  return WireResponse(status, body());
}

/// A fixture under test/fixtures/alibaba.
String fixture(String name) => File('test/fixtures/alibaba/$name').readAsStringSync();

/// The JSON lines of a fixture.
List<Map<String, Object?>> fixtureLines(String name) => [
      for (final line in const LineSplitter().convert(fixture(name)))
        if (line.trim().isNotEmpty) jsonDecode(line) as Map<String, Object?>,
    ];

/// The events of an SSE fixture, each with its blank line, so a test can cut it anywhere.
List<String> sseEvents(String name) => [
      for (final e in fixture(name).replaceAll('\r\n', '\n').split('\n\n'))
        if (e.trim().isNotEmpty) '$e\n\n',
    ];
