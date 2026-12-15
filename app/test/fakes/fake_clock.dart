import 'package:fake_async/fake_async.dart';
import 'package:live_translator_2/pipeline/clock.dart';

/// The pipeline clock on fake_async time: milliseconds since the fake zone started.
class FakeClock implements Clock {
  FakeClock(this.async, {DateTime? wallStart}) : wallStart = wallStart ?? DateTime(2026, 12, 5, 10, 30);

  final FakeAsync async;
  final DateTime wallStart;

  @override
  int get nowMs => async.elapsed.inMilliseconds;

  @override
  DateTime get wallNow => wallStart.add(async.elapsed);
}
