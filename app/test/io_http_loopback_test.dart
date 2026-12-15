/// The app's real HTTP client ([IoHttp], which is dart:io's `HttpClient`) against a server on this
/// PC's loopback address. The other tests stand [FakeHttp] in for it, a model of how dart:io keeps
/// connections; here the same adapters run on the real client, and the server says which
/// connection carried each request. No provider and no outside address: every request goes to
/// 127.0.0.1, on a port the system picked. This is the one test on real time and a real socket; it
/// takes about two and a half seconds.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/providers/alibaba/alibaba.dart';
import '../tool/chain/qwen_mt.dart';
import 'package:live_translator_2/providers/transport.dart';

import 'fakes/fake_wire.dart';

const String key = 'k3y-fake-0123456789abcdef';
const String chatPath = '/compatible-mode/v1/chat/completions';
const String firstWords = '我们明天下午，';
const String translation = '我们明天下午，在车站见面吗？';

/// The adapters' host is the loopback address too, so even a URL used as they build it stays here.
final AlibabaEndpoint endpoint = AlibabaEndpoint(key, host: InternetAddress.loopbackIPv4.address);

/// dart:io's own client, whatever a test binding may have put in its place (the Flutter test
/// binding puts a mock there when it is initialised), and never through a proxy named in the
/// environment.
class RealClient extends HttpOverrides {
  @override
  String findProxyFromEnvironment(Uri url, Map<String, String>? environment) => 'DIRECT';
}

/// One request as the server got it. [port] is the client's port: it names the connection.
typedef Seen = ({String method, String path, int port, String text, bool hasKey});

/// The services of a call on the loopback address. A chat request is answered with the
/// qwen-mt-lite fixture, in the way its text asks for:
/// - `late end`: the whole answer with its `[DONE]`; the body ends when the test calls [release].
/// - `slow`: the first words; the rest and the end of the body come [slowMs] later.
/// - `held`: the first words; the rest and the end of the body come when the test calls [release].
/// - `never`: the first words, and the body never ends.
/// - `broken`: the first words and then an error event; the body never ends.
/// - any other text: the whole answer, then the end of its body in a write of its own.
/// A body that never ends carries a comment line every [aliveMs], as a service that keeps a stream
/// alive sends: while an answer is open this side reads nothing, so writing is how it learns that
/// the client has closed the connection. The warm request (HEAD) gets a 404.
class LoopbackServer {
  static const int slowMs = 120;
  static const int aliveMs = 20;

  late final HttpServer _server;
  final List<Seen> seen = [];
  final List<Completer<void>> _held = [];
  bool _closed = false;

  int get port => _server.port;

  /// The connections that carried a request so far.
  Set<int> get connections => {for (final s in seen) s.port};

  /// The connections on which an answer is still open, and all that the server holds.
  int get answering => _server.connectionsInfo().active;
  int get open => _server.connectionsInfo().total;

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen((q) => _answer(q).ignore()); // a client that left: nothing to say
  }

  /// Ends the body of the oldest `late end` or `held` answer still held.
  void release() => _held.removeAt(0).complete();

  Future<void> close() {
    _closed = true;
    return _server.close(force: true);
  }

  String _chatText(String body) {
    final messages = (jsonDecode(body) as Map<String, Object?>)['messages'] as List<Object?>;
    return (messages.single as Map<String, Object?>)['content'] as String;
  }

  Future<void> _answer(HttpRequest q) async {
    final body = await utf8.decoder.bind(q).join();
    final chat = q.uri.path == chatPath;
    final text = chat ? _chatText(body) : '';
    seen.add((
      method: q.method,
      path: q.uri.path,
      port: q.connectionInfo!.remotePort,
      text: text,
      hasKey: q.headers.value('authorization') != null,
    ));
    final r = q.response;
    if (q.method == 'HEAD') {
      r.statusCode = HttpStatus.notFound;
      await r.close();
      return;
    }
    r.headers.contentType = ContentType('text', 'event-stream', charset: 'utf-8');
    r.bufferOutput = false; // each piece leaves when it is written, as a streamed answer does
    final events = sseEvents('qwen_mt_clauses.sse');
    Future<void> send(Iterable<String> part) {
      r.write(part.join());
      return r.flush();
    }

    switch (text) {
      case 'late end':
        final hold = Completer<void>();
        _held.add(hold);
        await send(events);
        await hold.future;
      case 'slow':
        await send(events.take(2));
        await pause(slowMs);
        await send(events.skip(2));
      case 'held':
        final hold = Completer<void>();
        _held.add(hold);
        await send(events.take(2));
        await hold.future;
        await send(events.skip(2));
      case 'never' || 'broken':
        const error = 'data: {"error":{"code":"internal_error","message":"failed"}}\n\n';
        await send([...events.take(2), if (text == 'broken') error]);
        var open = true;
        r.done.whenComplete(() => open = false).ignore();
        while (open && !_closed) {
          await pause(aliveMs);
          r.write(': still here\n\n');
        }
        return;
      default:
        await send(events);
    }
    await r.close();
  }
}

/// The app's real client. The adapters ask for the provider's paths; each request is sent to the
/// test server instead, to the loopback address and nowhere else.
class LoopbackHttp implements WireHttp {
  LoopbackHttp(this.port);

  final int port;
  final IoHttp io = IoHttp();

  /// Answers whose body this side has read to its end. dart:io has given their connection back to
  /// its idle ones by then, so a test can wait for this instead of a pause of a guessed length.
  int bodiesEnded = 0;

  Uri _here(Uri url) =>
      Uri(scheme: 'http', host: InternetAddress.loopbackIPv4.address, port: port, path: url.path);

  @override
  Future<WireResponse> post(Uri url, Map<String, String> headers, String body) async {
    final res = await io.post(_here(url), headers, body);
    return WireResponse(res.status, res.body.transform(StreamTransformer.fromHandlers(handleDone: (sink) {
      bodiesEnded++;
      sink.close();
    })));
  }

  @override
  Future<int> warm(Uri url) => io.warm(_here(url));

  @override
  void close() => io.close();
}

TranslationRequest request(String text) =>
    TranslationRequest(text: text, from: Lang.en, context: const [], glossary: const {});

Future<void> pause(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

/// Checks [done] up to 301 times, with a 10 ms timer between checks. A busy host may wake later.
Future<bool> until(bool Function() done) async {
  for (var i = 0; i < 300; i++) {
    if (done()) return true;
    await pause(10);
  }
  return done();
}

void main() {
  final before = HttpOverrides.current;
  late LoopbackServer server;
  late LoopbackHttp http;
  late QwenMt mt;

  setUpAll(() => HttpOverrides.global = RealClient());
  tearDownAll(() => HttpOverrides.global = before);

  setUp(() async {
    server = LoopbackServer();
    await server.start();
    http = LoopbackHttp(server.port);
    mt = QwenMt(endpoint, http);
  });

  tearDown(() async {
    http.close();
    await server.close();
  });

  Future<String> translate(String text) async => (await mt.translate(request(text)).last).text;

  /// Listens to [answer] and leaves at its first words, as a dropped early translation does.
  Future<void> abandon(Stream<TranslationUpdate> answer) async {
    final first = Completer<String>();
    final sub = answer.listen((u) => first.isCompleted ? null : first.complete(u.text));
    expect(await first.future, firstWords);
    await sub.cancel();
  }

  test('the client is dart:io\'s own, and its requests arrive on the loopback address', () async {
    expect('${HttpClient().runtimeType}', '_HttpClient');
    expect(await translate('One'), translation);
    final got = server.seen.single;
    expect((got.method, got.path, got.text, got.hasKey), ('POST', chatPath, 'One', true));
    expect(got.port, isNot(server.port), reason: 'the client\'s own port, which names its connection');
  });

  test('the warm request leaves its connection to the first translation, with no key and no model call', () async {
    await mt.warmUp();
    expect(server.seen.map((s) => (s.method, s.path, s.hasKey)), [('HEAD', '/', false)]);
    expect(await translate('One'), translation);
    expect(server.seen.map((s) => s.method), ['HEAD', 'POST']);
    expect(server.connections, hasLength(1), reason: 'the translation went over the warm connection');
  });

  test('an answer read to its end leaves its connection to the next sentence', () async {
    for (final text in ['One', 'Two', 'Three']) {
      expect(await translate(text), translation);
      expect(await until(() => http.bodiesEnded == server.seen.length), isTrue, reason: 'body ended for $text');
    }
    expect(server.seen.map((s) => s.text), ['One', 'Two', 'Three']);
    expect(server.connections, hasLength(1));
  });

  test('an answer whole at [DONE] whose body ends later: its connection is busy until then, and kept after', () async {
    expect(await translate('late end'), translation, reason: 'not held up by the end of the body');
    expect(await translate('late end'), translation);
    expect(server.connections, hasLength(2), reason: 'the first connection is not free before its body has ended');
    server.release(); // the first body ends; the second answer still holds the other connection
    expect(await until(() => http.bodiesEnded == 1), isTrue, reason: 'first held body released');
    expect(await translate('Three'), translation);
    expect(server.seen.last.port, server.seen.first.port, reason: 'free again once the body was read to its end');
    expect(server.connections, hasLength(2));
  });

  test('an abandoned answer is read out, and its connection carries the next request', () async {
    await abandon(mt.translate(request('slow')));
    expect(await until(() => http.bodiesEnded == 1), isTrue, reason: 'the rest of the answer has come and been read');
    expect(await translate('Two'), translation);
    expect(server.seen.map((s) => s.text), ['slow', 'Two']);
    expect(server.connections, hasLength(1));
  });

  test('the request sent at once after an abandoned answer opens a second connection; later ones open none', () async {
    await mt.warmUp();
    // The consumer leaves at the first words. The rest has not come yet: the answer is being read out.
    await abandon(mt.translate(request('held')));
    expect(await translate('Two'), translation, reason: 'sent at once, as the translation of the sentence is');
    expect(server.seen.map((s) => s.text), ['', 'held', 'Two']);
    expect(server.seen[1].port, server.seen[0].port, reason: 'the abandoned request went over the warm connection');
    expect(server.seen[2].port, isNot(server.seen[1].port), reason: 'that one is busy: a second was opened');
    expect(server.connections, hasLength(2));
    server.release(); // the rest of the abandoned answer comes and its body ends, and with it the read-out
    expect(await until(() => http.bodiesEnded == 2), isTrue, reason: 'both bodies read to their end');
    // Both connections are free now: two requests at once find one each.
    expect(await Future.wait([translate('Three'), translate('Four')]), [translation, translation]);
    expect({server.seen[3].port, server.seen[4].port}, {server.seen[1].port, server.seen[2].port});
    expect(server.connections, hasLength(2), reason: 'the read-out saves the requests after it, not the one at once');
  });

  test('an abandoned answer that never ends is closed after the time given, not before', () async {
    const readOut = Duration(milliseconds: 600);
    final elapsed = Stopwatch()..start();
    await abandon(streamChat(http, endpoint, mt.body(request('never')), readOut: readOut));
    expect(server.answering, 1, reason: 'the client is still reading the abandoned body');
    expect(await until(() => server.open == 0), isTrue, reason: 'the client has closed the connection');
    expect(elapsed.elapsed, greaterThanOrEqualTo(readOut ~/ 2), reason: 'the client must not close early');
    expect(await translate('Two'), translation);
    expect(server.connections, hasLength(2), reason: 'the closed one is not used again');
  });

  test('an answer that fails in its stream is closed at once', () async {
    Object? error;
    try {
      await translate('broken');
    } catch (e) {
      error = e;
    }
    expect('$error', contains('internal_error'));
    expect(await until(() => server.open == 0), isTrue, reason: 'the client has closed the connection');
  });
}
