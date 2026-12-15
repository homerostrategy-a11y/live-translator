/// P1b-4 (7 Dec 2026): the round trip to the service's host on an open connection, for the speed gate's VPN
/// allowance (PLAN-DETAIL, "Speed gate"). One client set up as the app's (`IoHttp`) sends `HEAD /` to the host, with no
/// header of ours (no key, no model: the warm request a call makes at Start), [count] + 1 times, [gap] apart. The
/// first opens the connection (DNS, TCP, TLS); each later one goes over that same connection, which its local port
/// shows, and its time from the request to the answer's headers is one round trip through the route of the moment.
///
/// From `app/`: `dart tool/round_trip.dart --live yes [--host dashscope.aliyuncs.com] [--count 20] [--gap-ms 1000]`.
library;

import 'dart:io';

import 'package:live_translator_2/providers/transport.dart';

import 'replay_engine.dart' show rankSpread;

/// One request: its time to the answer's headers, the answer's status and the local port of its connection.
typedef Trip = ({int ms, int status, int? port});

/// The opening request, then [count] more on the same client, [gap] apart.
Future<List<Trip>> roundTrips(Uri url, {int count = 20, Duration gap = const Duration(seconds: 1)}) async {
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10)
    ..idleTimeout = IoHttp.keepIdle;
  final trips = <Trip>[];
  try {
    for (var i = 0; i <= count; i++) {
      if (i > 0) await Future<void>.delayed(gap);
      final watch = Stopwatch()..start();
      final req = await client.headUrl(url);
      req.followRedirects = false;
      final res = await req.close().timeout(const Duration(seconds: 10));
      final ms = watch.elapsedMilliseconds;
      await res.drain<void>();
      trips.add((ms: ms, status: res.statusCode, port: res.connectionInfo?.localPort));
    }
  } finally {
    client.close(force: true);
  }
  return trips;
}

/// The round trips of [trips]: every request after the first that went over the first one's connection.
List<int> sameConnection(List<Trip> trips) =>
    [for (final t in trips.skip(1)) if (t.port != null && t.port == trips.first.port) t.ms];

Future<void> main(List<String> args) async {
  final o = {for (var i = 0; i + 1 < args.length; i += 2) args[i].replaceFirst('--', ''): args[i + 1]};
  if (o['live'] != 'yes') {
    stderr.writeln(
        'This sends HEAD / (no key) to the host: add --live yes. Usage: see the top of tool/round_trip.dart');
    exit(64);
  }
  final url = Uri.https(o['host'] ?? 'dashscope.aliyuncs.com', '/');
  final trips = await roundTrips(url, count: int.parse(o['count'] ?? '20'),
      gap: Duration(milliseconds: int.parse(o['gap-ms'] ?? '1000')));
  for (final (i, t) in trips.indexed) {
    stdout.writeln('${i == 0 ? 'open' : 'trip $i'}: ${t.ms} ms, HTTP ${t.status}, local port ${t.port}');
  }
  final same = sameConnection(trips), s = rankSpread(same);
  stdout.writeln('${url.host}: opening ${trips.first.ms} ms; ${same.length} of ${trips.length - 1} later requests on '
      'its connection: median ${s?.median} ms, p95 ${s?.p95} ms (nearest rank), min ${same.isEmpty ? '-' :
          (same..sort()).first} ms');
}
