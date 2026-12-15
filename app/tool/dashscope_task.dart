import 'dart:math' as math;
import 'dart:typed_data';

import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/providers/alibaba/alibaba.dart';
import 'package:live_translator_2/providers/transport.dart';

/// The DashScope duplex task protocol of the streaming recognizers: `run-task` opens the task,
/// the audio goes as binary frames, sentences come as `result-generated` events, and
/// `finish-task` ends it. Each model gives its own parameters.
/// In `tool/` since P1b-5 (8 Dec 2026): the chain the speed gate passed has no task recognizer, so the two that use
/// this protocol left `lib` with their tests; `tool/probe.dart` still runs them.
abstract class TaskRecognizer implements Recognizer {
  TaskRecognizer(this.endpoint, {required this.rehearer, required int silenceMs,
      SocketOpener? open, String Function()? taskId})
      : silenceMs = silenceMs.clamp(200, 6000),
        _open = open ?? openSocket,
        _taskId = taskId ?? randomTaskId;

  final AlibabaEndpoint endpoint;

  /// Hears a sentence again with its language pinned (the non-realtime model).
  final Rehearer rehearer;

  /// The silence that ends a sentence (`max_sentence_silence`).
  final int silenceMs;
  final SocketOpener _open;
  final String Function() _taskId;

  String get model;

  /// The task's `parameters`.
  Map<String, Object?> get parameters;

  /// The model bills by token, so each final carries the tokens used since the one before.
  bool get billsTokens => false;

  Map<String, Object?> get setup => {'recognizer_end_of_sentence_ms': silenceMs};

  @override
  Future<RecognizerConnection> connect({required int firstSample}) async {
    final WireSocket socket;
    try {
      socket = await _open(endpoint.wss('/api-ws/v1/inference'), endpoint.headers());
    } catch (e) {
      throw ProviderError(endpoint.redact(e));
    }
    final conn = _TaskConnection(this, socket, firstSample, _taskId());
    await conn.open();
    return conn;
  }

  @override
  Future<String> rehear(Uint8List pcm16, {required Lang pinned}) => rehearer.rehear(pcm16, pinned: pinned);
}

/// A new task id: 32 hexadecimal digits.
String randomTaskId() {
  final r = math.Random.secure();
  return List.generate(32, (_) => r.nextInt(16).toRadixString(16)).join();
}

class _TaskConnection extends AsrSocketConnection {
  _TaskConnection(this.owner, WireSocket socket, int firstSample, this.taskId)
      : super(socket, owner.endpoint, firstSample);

  final TaskRecognizer owner;
  final String taskId;
  int _lastEnd = 0;
  Usage _reported = Usage.none;

  @override
  int get endSilenceMs => owner.silenceMs + 200;

  Map<String, Object?> _header(String action) => {'action': action, 'task_id': taskId, 'streaming': 'duplex'};

  @override
  void begin() {
    _lastEnd = timeline.first;
    sendJson({
      'header': _header('run-task'),
      'payload': {
        'task_group': 'audio',
        'task': 'asr',
        'function': 'recognition',
        'model': owner.model,
        'parameters': owner.parameters,
        'input': <String, Object?>{},
      },
    });
  }

  @override
  void sendAudio(Uint8List pcm16) {
    if (closed) return;
    try {
      socket.sendBytes(pcm16);
    } catch (e) {
      lost('$e');
    }
  }

  @override
  void sendFinish() => sendJson({
        'header': _header('finish-task'),
        'payload': {'input': <String, Object?>{}},
      });

  @override
  void onEvent(Map<String, Object?> e) {
    final header = asMap(e['header']);
    switch (asText(header?['event'])) {
      case 'task-started':
        ready();
      case 'task-finished':
        finished();
      case 'task-failed':
        final code = asText(header?['error_code']), message = asText(header?['error_message']);
        lost(endpoint.refusal(code, message) ?? 'task failed: $code $message'.trim());
      case 'result-generated':
        _result(asMap(e['payload']));
    }
  }

  void _result(Map<String, Object?>? payload) {
    final s = asMap(asMap(payload?['output'])?['sentence']);
    if (s == null || s['heartbeat'] == true) return;
    final text = asText(s['text']);
    final begin = asInt(s['begin_time']);
    final start = begin == null ? _lastEnd : timeline.at(begin);
    if (s['sentence_end'] != true) {
      if (text.trim().isNotEmpty) emit(PartialText(text, startSample: start));
      return;
    }
    final endMs = asInt(s['end_time']);
    final end = math.max(start, endMs == null ? timeline.end : timeline.at(endMs));
    _lastEnd = end;
    emit(FinalSentence(text, startSample: start, endSample: end, usage: _tokens(payload)));
  }

  /// The tokens since the last final. The docs give the task's usage so far; a smaller number
  /// than before is taken as the sentence's own.
  Usage? _tokens(Map<String, Object?>? payload) {
    final u = asMap(payload?['usage']);
    if (!owner.billsTokens || u == null) return null;
    final now = Usage(inputTokens: asInt(u['input_tokens']) ?? 0, outputTokens: asInt(u['output_tokens']) ?? 0);
    final before = _reported;
    _reported = now;
    if (now.inputTokens < before.inputTokens || now.outputTokens < before.outputTokens) return now;
    return Usage(inputTokens: now.inputTokens - before.inputTokens,
        outputTokens: now.outputTokens - before.outputTokens);
  }
}
