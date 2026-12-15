import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import '../../pipeline/clock.dart';
import '../../pipeline/fallback.dart';
import '../../pipeline/language.dart';
import '../../pipeline/stages.dart';
import '../../pipeline/translation.dart';
import '../../store/files.dart';
import '../transport.dart';
import 'openrouter_http.dart';
import 'openrouter_models.dart';
import 'utterance_segmenter.dart';

typedef _Transcript = ({String text, String? language});

class _Job {
  _Job(this.pcm, this.language);
  final Uint8List pcm;
  final String? language;
  final done = Completer<_Transcript>();
  StreamSubscription<String>? body;
}

/// One microphone feeds one local segmenter. Live clips and pinned re-hearings share two recognition slots.
class OpenRouterStt implements TimedRecognizer, ModelFallbackStage, ReportingStage, AutoRehearer {
  OpenRouterStt(this._api, String model, this.deadlines) : model = OpenRouterTextModels.sttOrDefault(model);
  final OpenRouterHttp _api;
  final String model;
  @override
  set onTrace(TraceEvent trace) => _api.onTrace = trace;
  @override
  final Deadlines deadlines;
  @override
  Speedups get speedups => Speedups.off;
  static const maxConcurrent = 2, _maxQueued = 4;
  static const _busy = 'Too many sentences are waiting for OpenRouter transcription.';
  final _waiting = Queue<_Job>();
  final _active = <_Job>{};
  Refusal? _refusal;
  _Connection? _connection;

  @override
  Future<RecognizerConnection> connect({required int firstSample}) async {
    if (_refusal case final refusal?) throw refusal;
    if (_api.closed) throw _api.error('OpenRouter recognition closed');
    unawaited(_connection?.close());
    return _connection = _Connection(this, firstSample);
  }

  @override
  Future<String> rehear(Uint8List pcm16, {required Lang pinned, Future<void>? cancelled}) =>
      _again(pcm16, pinned.code, cancelled);

  @override
  Future<String> rehearAuto(Uint8List pcm16, {Future<void>? cancelled}) => _again(pcm16, null, cancelled);

  Future<String> _again(Uint8List pcm, String? language, Future<void>? cancelled) async {
    final job = _submit(pcm, language);
    unawaited(cancelled?.then((_) => _cancel(job, 'Re-hearing cancelled')));
    return (await job.done.future).text;
  }

  _Job _submit(Uint8List pcm, [String? language]) {
    final job = _Job(pcm, language);
    if (_refusal case final refusal?) {
      job.done.completeError(refusal);
    } else if (_active.length + _waiting.length >= maxConcurrent + _maxQueued) {
      job.done.completeError(_api.error(_busy));
    } else {
      _waiting.add(job);
      _pump();
    }
    return job;
  }

  void _pump() {
    while (_active.length < maxConcurrent && _waiting.isNotEmpty) {
      final job = _waiting.removeFirst();
      _active.add(job);
      final wav = base64Encode(wavBytes(job.pcm, micSampleRate));
      _attempt(job, wav, model);
    }
  }

  void _attempt(_Job job, String wav, String chosen) {
    final json = {'model': chosen, 'input_audio': {'data': wav, 'format': 'wav'}, 'language': ?job.language};
    final raw = StringBuffer();
    void failed(Object error) {
      if (job.done.isCompleted) return;
      job.body?.cancel().ignore();
      if (error is Refusal) {
        _refusal = error;
        _cancelAll(error);
        _connection?.refused(error);
      } else if (chosen == model && !_api.closed) {
        _attempt(job, wav, OpenRouterTextModels.sttFallbackFor(model));
      } else {
        _cancel(job, error);
      }
    }
    job.body = _api.post('audio/transcriptions', json, timeout: deadlines.rehear)
        .transform(utf8.decoder).listen(raw.write, onError: failed, onDone: () {
      if (job.done.isCompleted) return;
      final result = decodeObject(raw.toString());
      final text = result?['text'];
      if (text is! String) return failed(_api.error('OpenRouter returned no transcription field.'));
      final lang = _api.clean(asText(result?['language']).trim());
      if (chosen != model) _api.fallback('stt', model, chosen);
      job.done.complete((text: _api.clean(text.trim()), language: lang.isEmpty ? null : lang));
      _active.remove(job);
      _pump();
    }, cancelOnError: true);
  }

  void _cancel(_Job job, Object reason) {
    if (job.done.isCompleted) return;
    _waiting.remove(job);
    _active.remove(job);
    job.body?.cancel().ignore();
    job.done.completeError(_api.error(reason));
    scheduleMicrotask(_pump);
  }

  Future<void> warmUp() => _api.warmUp();

  void _cancelAll(Object reason) {
    for (final job in [..._active, ..._waiting]) { _cancel(job, reason); }
  }

  void close() {
    unawaited(_connection?.close());
    _cancelAll('OpenRouter recognition closed');
  }
}

class _Delivery {
  _Delivery(this.job);
  final _Job? job;
  FinalSentence? result;
}

class _Connection implements DrainingRecognizerConnection, InterleavedRecognizerConnection {
  _Connection(this.stt, int firstSample) {
    _segmenter = UtteranceSegmenter(firstSample: firstSample, onUtterance: _submit,
        onSpeechStart: () => _events.add(SpeechIndicator(startSample: _segmenter.startSample)),
        onSpeechDiscarded: (start) => _events.add(SpeechIndicator(startSample: start, listening: false)));
  }
  final OpenRouterStt stt;
  late final UtteranceSegmenter _segmenter;
  final _events = StreamController<RecognizerEvent>();
  final _order = Queue<_Delivery>();
  Timer? _orderGrace;
  bool _draining = false, _closed = false;

  @override
  Stream<RecognizerEvent> get events => _events.stream;

  @override
  void send(MicFrame frame) {
    if (!_closed && !_draining) _segmenter.add(frame.pcm16, firstSample: frame.firstSample);
  }

  @override
  void commit() { if (!_closed) _segmenter.flush(); }

  void _submit(Utterance u) {
    if (_order.length >= OpenRouterStt.maxConcurrent + OpenRouterStt._maxQueued) {
      // Keep a single lost span behind the older finals, without retaining the overflow audio.
      if (_order.last.job != null) _order.add(_Delivery(null));
      final skipped = _order.last;
      skipped.result = TranscriptionFailure(OpenRouterStt._busy,
          startSample: skipped.result?.startSample ?? u.startSample, endSample: u.endSample);
      _publish();
      return;
    }
    final job = stt._submit(u.pcm16k), slot = _Delivery(job);
    _order.add(slot);
    unawaited(job.done.future.then((t) {
      if (_closed) return;
      slot.result = FinalSentence(t.text, startSample: u.startSample, endSample: u.endSample, label: t.language);
      _publish();
    }, onError: (Object e) {
      if (_closed) return;
      slot.result = TranscriptionFailure(stt._api.clean(e), startSample: u.startSample, endSample: u.endSample);
      _publish();
    }));
  }

  void _publish() {
    while (_order.isNotEmpty && _order.first.result != null) {
      _events.add(_order.removeFirst().result!);
    }
    if (_order.any((slot) => slot.result != null)) {
      _orderGrace ??= Timer(const Duration(milliseconds: 1500), () {
        _orderGrace = null;
        for (final slot in _order.where((slot) => slot.result != null).toList()) {
          _order.remove(slot);
          _events.add(slot.result!);
        }
        _publish();
      });
    } else {
      _orderGrace?.cancel();
      _orderGrace = null;
    }
    if (_draining && _order.isEmpty) unawaited(close());
  }

  @override
  Future<void> commitAndDrain() {
    _draining = true;
    commit();
    if (_order.isEmpty) unawaited(close());
    return _events.done; // Stop can unsubscribe after the last queued final was delivered to the session.
  }

  void refused(Refusal reason) {
    _events.add(ConnectionClosed(stt._api.clean(reason), refusal: reason));
    unawaited(close());
  }

  @override
  Future<void> close() {
    if (!_closed) {
      _closed = true;
      _orderGrace?.cancel();
      stt._connection = null;
      _segmenter.reset();
      for (final slot in _order) {
        final ready = slot.result;
        if (ready != null && stt._refusal == null) _events.add(ready);
        if (slot.job case final job?) stt._cancel(job, 'OpenRouter recognition closed');
      }
      _order.clear();
      unawaited(_events.close());
    }
    return _events.hasListener ? _events.done : Future<void>.value();
  }
}
