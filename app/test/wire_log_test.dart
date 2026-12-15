// P1b-4: the wire log of a replay (`tool/wire_log.dart`) and the round-trip tool (`tool/round_trip.dart`), on fakes and
// on a server on this PC's loopback address: no provider is called.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/pipeline/stages.dart' show redactSecrets;
import 'package:live_translator_2/providers/transport.dart';
import 'package:live_translator_2/store/files.dart';

import '../tool/round_trip.dart';
import '../tool/wire_log.dart';
import 'fakes/fake_wire.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('lt2_wire_'));
  tearDown(() => dir.deleteSync(recursive: true));

  List<String> lines(File f) =>
      [for (final l in const LineSplitter().convert(f.readAsStringSync()))
        (jsonDecode(l) as Map<String, Object?>)['msg'] as String];

  test('HTTP: each request, its status, its pieces and the end of its body or the client cancel; audio by size, '
      'the key taken out', () async {
    final file = File(joinPath(dir.path, 'wire.jsonl'));
    final audio = 'QUJD' * 100; // 400 base64 characters
    final http = FakeHttp((r) => r.body.contains('first')
        ? answer(200, ['data: {"text":"one"}\n\n', 'data: {"audio":"$audio"}\n\n'])
        : answer(200, ['data: a\n\n', 'data: b\n\n'], gap: const Duration(milliseconds: 50)));
    final w = WireLog(file.openWrite(), (t) => '$t'.replaceAll('sk-secret', '[REDACTED]'), http: http);
    final first = await w.http.post(Uri.parse('https://h/x'), const {}, '{"q":"first","key":"sk-secret"}');
    await first.body.drain<void>();
    final second = await w.http.post(Uri.parse('https://h/y'), const {}, '{"q":"second"}');
    await second.body.first; // the client leaves after the first piece
    await w.close();
    final l = lines(file);
    expect(l, [
      'POST#1 /x {"q":"first","key":"[REDACTED]"}',
      'POST#1 HTTP 200 port -',
      'POST#1 piece 1 (22 bytes) data: {"text":"one"}\n\n',
      'POST#1 piece 2 (420 bytes) data: {"audio":"<400 base64 chars>"}\n\n',
      'POST#1 body ended after 2 pieces',
      'POST#2 /y {"q":"second"}',
      'POST#2 HTTP 200 port -',
      'POST#2 piece 1 (9 bytes) data: a\n\n',
      'POST#2 body cancelled by the client after 1 pieces',
    ]);
    expect(http.abandoned, 1, reason: "the client's cancel reaches the connection, as without the log");
  });

  test('WebSocket: connect, messages both ways, microphone audio counted and not logged, the close', () async {
    final file = File(joinPath(dir.path, 'wire.jsonl'));
    final sockets = FakeSockets();
    final w = WireLog(file.openWrite(), (t) => '$t', http: FakeHttp((_) => answer(200, const [])), open: sockets.open);
    final s = await w.open(Uri.parse('wss://h/api-ws/v1/realtime?model=m1'), const {});
    final seen = <Object?>[];
    final done = s.messages.listen(seen.add).asFuture<void>();
    s.sendText(jsonEncode({'type': 'session.update'}));
    s.sendText(jsonEncode({'type': 'input_audio_buffer.append', 'audio': base64Encode(List.filled(300, 1))}));
    s.sendBytes(List.filled(100, 2));
    s.sendText(jsonEncode({'type': 'input_audio_buffer.commit'}));
    sockets.last.serve({'type': 'response.audio.delta', 'delta': ''});
    sockets.last.drop(code: 1000, reason: 'bye');
    await done;
    await w.close();
    expect(seen, hasLength(1), reason: 'the adapter gets every message, as without the log');
    expect(sockets.last.audioBytes, 400);
    expect(lines(file), [
      'S1 connect /api-ws/v1/realtime?model=m1',
      'S1 open',
      'S1 {"type":"session.update"} (audio sent so far: 0 bytes)',
      'S1 {"type":"input_audio_buffer.commit"} (audio sent so far: 400 bytes)',
      'S1 {"type":"response.audio.delta","delta":""}',
      'S1 closed: code 1000 bye',
    ]);
  });

  // Fix round 1, points 1 and 17: every line whole, redacted as a whole; a body's pieces redacted together.
  String redactKey(Object? t) => redactSecrets('$t', keys: ['ws-0123456789']);

  test('a line is written whole, so a key past character 600 is still taken out', () async {
    final file = File(joinPath(dir.path, 'wire.jsonl'));
    final w = WireLog(file.openWrite(), redactKey, http: FakeHttp((_) => answer(200, const [])));
    final body = '${'{"k":"v"} ' * 59} sk-1234567890abcdef';
    await (await w.http.post(Uri.parse('https://h/x'), const {}, body)).body.drain<void>();
    await w.close();
    expect(lines(file).first, 'POST#1 /x ${'{"k":"v"} ' * 59} [REDACTED]');
    expect(file.readAsStringSync(), isNot(contains('sk-123')));
  });

  test("a key split between two pieces of a body is taken out; held pieces are written when the body errs", () async {
    final file = File(joinPath(dir.path, 'wire.jsonl'));
    final http = FakeHttp((r) => r.body == 'split'
        ? answer(200, ['data: {"x":"sk-x12', '34abcd5678ef"}\n\n'])
        : WireResponse(200, () async* {
            yield utf8.encode('data: one\n\n');
            yield utf8.encode('data: ws-0123');
            throw const SocketException('reset (fake)');
          }()));
    final w = WireLog(file.openWrite(), redactKey, http: http, secrets: ['ws-0123456789']);
    await (await w.http.post(Uri.parse('https://h/x'), const {}, 'split')).body.drain<void>();
    final erring = await w.http.post(Uri.parse('https://h/x'), const {}, 'errs');
    await expectLater(erring.body.drain<void>(), throwsA(isA<SocketException>()));
    await w.close();
    final l = lines(file);
    expect(l.where((m) => m.startsWith('POST#1 piece ')), isEmpty, reason: 'the two pieces are one line');
    // Fix round 2, point 21: the merged line keeps each piece's bytes with its time (18 and 16 bytes).
    expect(l, contains(matches(RegExp(
    r'^POST#1 pieces 1 to 2 \(18 bytes at \d+ ms, 16 bytes at \d+ ms\) data: \{"x":"\[REDACTED\]"\}\n\n$'))));
    expect(file.readAsStringSync(), isNot(contains('34abcd5678ef')));
    expect(file.readAsStringSync(), isNot(contains('ws-0')), reason: 'no part of the workspace id');
    expect(l.where((m) => m.startsWith('POST#2')).toList(), [
      'POST#2 /x errs',
      'POST#2 HTTP 200 port -',
      'POST#2 piece 1 (11 bytes) data: one\n\n',
      // Fix round 2, point 8: the body erred inside the workspace id: no part of it is logged.
      'POST#2 piece 2 (13 bytes) data: [REDACTED, cut]',
      'POST#2 body error: SocketException: reset (fake)',
      'POST#2 body cancelled by the client after 2 pieces', // the reader leaves on the error
    ]);
  });

  // Point 12: the audio fields by name, whatever their length; an empty one stays.
  test("short audio is logged by its size: the HTTP voice's data, an audio delta", () async {
    final file = File(joinPath(dir.path, 'wire.jsonl'));
    final sockets = FakeSockets();
    final w = WireLog(file.openWrite(), (t) => '$t',
        http: FakeHttp((_) => answer(200, [fixture('qwen_tts_http.sse')])), open: sockets.open);
    await (await w.http.post(Uri.parse('https://h/v'), const {}, '{}')).body.drain<void>();
    final s = await w.open(Uri.parse('wss://h/r?model=m'), const {});
    final done = s.messages.drain<void>();
    sockets.last.serve({'type': 'response.audio.delta', 'delta': 'AAAA'});
    sockets.last.drop(code: 1000);
    await done;
    await w.close();
    final all = lines(file).join('\n');
    expect(all, contains('"data":"<8 base64 chars>"'), reason: 'the fixture\'s BAUGBwg=');
    expect(all, isNot(contains('BAUGBwg=')));
    expect(all, contains('"data":""'), reason: 'an empty audio field stays');
    expect(all, contains('"delta":"<4 base64 chars>"'));
  });

  // Fix round 2, points 14 and 16: the audio fields by name wherever they sit; a cut-off one by its size; nothing
  // replaced by the look of its characters.
  test('audio by name, nested or cut off; a long run of letters that is not audio stays', () async {
    expect(withoutAudio('{"audio":{"meta":{},"data":"BAUGBwg="}}'), '{"audio":{"meta":{},"data":"<8 base64 chars>"}}');
    // Re-hearing's clip (`qwen_asr_flash.dart`): "data:audio/wav;base64," and 8 characters, 30 in all.
    expect(withoutAudio('{"content":[{"type":"input_audio","input_audio":{"data":"data:audio/wav;base64,UklGRg==",'
        '"format":"wav"}}]}'),
            '{"content":[{"type":"input_audio","input_audio":{"data":"<30 base64 chars>","format":"wav"}}]}');
    final letters = '{"text":"${'a' * 201}"}';
    expect(withoutAudio(letters), letters);
    expect(withoutAudio('{"data":"BAUGBwg="}'), '{"data":"BAUGBwg="}',
        reason: 'a data field outside audio is not audio');
    final file = File(joinPath(dir.path, 'wire.jsonl'));
    final open = StreamController<List<int>>()..add(utf8.encode('data:{"output":{"audio":{"data":"BAUGBwg='));
    final w = WireLog(file.openWrite(), (t) => '$t', http: FakeHttp((_) => WireResponse(200, open.stream)));
    await (await w.http.post(Uri.parse('https://h/v'), const {}, '{}')).body.first; // cancels after the first piece
    await w.close();
    final all = lines(file).join('\n');
    expect(all, contains('"data":"<8 base64 chars, cut>'));
    expect(all, isNot(contains('BAUGBwg=')));
  });

  // Fix round 2, point 21: a character split between two pieces: one line, each piece's bytes with its time.
  test('a character split between pieces: the merged line keeps each piece\'s byte count with its time', () async {
    final file = File(joinPath(dir.path, 'wire.jsonl'));
    final bytes = utf8.encode('你好'); // 6 bytes: 3 and 3
    final w = WireLog(file.openWrite(), (t) => '$t', http: FakeHttp((_) => WireResponse(200, () async* {
          yield bytes.sublist(0, 4);
          yield bytes.sublist(4);
        }())));
    await (await w.http.post(Uri.parse('https://h/x'), const {}, '{}')).body.drain<void>();
    await w.close();
    expect(lines(file),
        contains(matches(RegExp(r'^POST#1 pieces 1 to 2 \(4 bytes at \d+ ms, 2 bytes at \d+ ms\) 你好$'))));
  });

  // Point 13: the warm-up's port when the client gives it, and its error.
  test("the warm-up: its status and its local port when the client gives it, '-' when not, and its error", () async {
    final file = File(joinPath(dir.path, 'wire.jsonl'));
    final ported = _PortedHttp((_) => answer(200, const []));
    var w = WireLog(file.openWrite(), (t) => '$t', http: ported);
    await w.http.warm(Uri.parse('https://h/'));
    await w.close();
    expect(lines(file), ['HEAD /: HTTP 404 port 4000']);
    final plain = FakeHttp((_) => answer(200, const []));
    w = WireLog(file.openWrite(), (t) => '$t', http: plain);
    await w.http.warm(Uri.parse('https://h/'));
    plain.warmError = const SocketException('refused (fake)');
    await expectLater(w.http.warm(Uri.parse('https://h/')), throwsA(isA<SocketException>()));
    await w.close();
    expect(lines(file), ['HEAD /: HTTP 404 port -', 'HEAD / failed: SocketException: refused (fake)']);
  });

  test('round trips: the opening request, then each later one over the same connection', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((r) {
      r.response.statusCode = 404;
      unawaited(r.response.close());
    });
    final trips = await roundTrips(Uri.parse('http://127.0.0.1:${server.port}/'), count: 4,
        gap: const Duration(milliseconds: 10));
    expect(trips.map((t) => t.status), List.filled(5, 404));
    expect(trips.map((t) => t.port).toSet(), hasLength(1), reason: 'one connection, kept open');
    expect(sameConnection(trips), hasLength(4));
    // A request on another connection is not a round trip on the open one.
    expect(sameConnection(
        [(ms: 300, status: 404, port: 1), (ms: 90, status: 404, port: 1), (ms: 400, status: 404, port: 2)]),
        [90]);
  });
}

/// A client that gives its warm-up's local port.
class _PortedHttp extends FakeHttp implements WarmPort {
  _PortedHttp(super.handler);

  @override
  int? get warmPort => 4000;
}
