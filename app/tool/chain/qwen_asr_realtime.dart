import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:live_translator_2/pipeline/clock.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/pipeline/usage.dart';
import 'package:live_translator_2/providers/transport.dart';
import 'package:live_translator_2/providers/alibaba/alibaba.dart';

/// Live recognizer: qwen3-asr-flash-realtime on the OpenAI-realtime-style WebSocket, both
/// languages on one stream. The server finds the end of each sentence (server VAD) after
/// [silenceMs] of silence: 400 ms by default, 200 to 6000 allowed.
class QwenAsrRealtime implements Recognizer {
  QwenAsrRealtime(this.endpoint, {required this.rehearer, int silenceMs = 400,
      this.language, this.threshold, SocketOpener? open})
      : silenceMs = silenceMs.clamp(200, 6000),
        _open = open ?? openSocket;

  static const ModelPrice price = ModelPrice('qwen3-asr-flash-realtime', perAudioSecond: 0.00033);

  final AlibabaEndpoint endpoint;

  /// Hears a sentence again with its language pinned (the non-realtime model).
  final Rehearer rehearer;
  final int silenceMs;

  /// Pins the language ('zh' or 'en'); null lets the model find it, as a call in two languages
  /// needs.
  final String? language;

  /// The VAD threshold; null keeps the server's (0.2 in the docs, which recommend 0.0).
  final double? threshold;
  final SocketOpener _open;

  Map<String, Object?> get setup => {'recognizer_end_of_sentence_ms': silenceMs};

  @override
  Future<RecognizerConnection> connect({required int firstSample}) async {
    final WireSocket socket;
    try {
      socket = await _open(
          endpoint.wss('/api-ws/v1/realtime', model: price.model),
          {...endpoint.headers(), 'OpenAI-Beta': 'realtime=v1'});
    } catch (e) {
      throw ProviderError(endpoint.redact(e));
    }
    final conn = _QwenAsrConnection(this, socket, firstSample);
    await conn.open();
    return conn;
  }

  @override
  Future<String> rehear(Uint8List pcm16, {required Lang pinned}) => rehearer.rehear(pcm16, pinned: pinned);
}

/// One connection. Each sentence is a conversation item: its start and end come with the
/// speech_started and speech_stopped events, its live text with the transcription text events
/// (text fixed so far plus the provisional stash) and its final with transcription.completed.
class _QwenAsrConnection extends AsrSocketConnection {
  _QwenAsrConnection(this.owner, WireSocket socket, int firstSample) : super(socket, owner.endpoint, firstSample);

  final QwenAsrRealtime owner;
  final Map<String, int> _starts = {};
  final Map<String, int> _ends = {};
  int _seq = 0;
  int _lastEnd = 0;
  Timer? _configTimer;
  bool _configured = false;

  @override
  int get endSilenceMs => owner.silenceMs + 200;

  Map<String, Object?> _event(String type, [Map<String, Object?> fields = const {}]) =>
      {'event_id': 'ev_${++_seq}', 'type': type, ...fields};

  /// The settings go after the server's session.created, or after 1.5 s without it (as in Live
  /// Translator 1); the connection is ready at session.updated.
  @override
  void begin() {
    _lastEnd = timeline.first;
    _configTimer = Timer(const Duration(milliseconds: 1500), _configure);
  }

  void _configure() {
    _configTimer?.cancel();
    if (_configured || closed) return;
    _configured = true;
    sendJson(_event('session.update', {
      'session': {
        'modalities': ['text'],
        'input_audio_format': 'pcm',
        'sample_rate': micSampleRate,
        if (owner.language != null) 'input_audio_transcription': {'language': owner.language},
        'turn_detection': {
          'type': 'server_vad',
          if (owner.threshold != null) 'threshold': owner.threshold,
          'silence_duration_ms': owner.silenceMs,
        },
      },
    }));
  }

  @override
  void sendAudio(Uint8List pcm16) => sendJson(_event('input_audio_buffer.append', {'audio': base64Encode(pcm16)}));

  @override
  void sendFinish() {
    _configTimer?.cancel();
    sendJson(_event('session.finish'));
  }

  @override
  void lost(Object reason, {bool skipReplay = false}) {
    _configTimer?.cancel();
    super.lost(reason, skipReplay: skipReplay);
  }

  @override
  void onEvent(Map<String, Object?> e) {
    final item = asText(e['item_id']);
    switch (asText(e['type'] ?? (e['code'] != null ? 'error' : null))) { // a refusal comes bare: code, message
      case 'session.created':
        _configure();
      case 'session.updated':
        ready();
      case 'session.finished':
        finished();
      case 'error':
        final err = asMap(e['error']) ?? e, code = asText(err['code']), message = asText(err['message']);
        lost(endpoint.refusal(code, message) ?? 'error $code: $message');
      case 'input_audio_buffer.speech_started':
        _starts[item] = timeline.at(asInt(e['audio_start_ms']) ?? 0);
      case 'input_audio_buffer.speech_stopped':
        final ms = asInt(e['audio_end_ms']);
        _ends[item] = ms == null ? timeline.end : timeline.at(ms);
      case 'conversation.item.input_audio_transcription.text':
        final text = asText(e['text']) + asText(e['stash']);
        if (text.trim().isNotEmpty) {
          emit(PartialText(text, startSample: _starts[item] ?? _lastEnd, label: _label(e)));
        }
      case 'conversation.item.input_audio_transcription.completed':
        final (start, end) = _span(item);
        emit(FinalSentence(asText(e['transcript']), startSample: start, endSample: end, label: _label(e)));
      case 'conversation.item.input_audio_transcription.failed':
        final (start, end) = _span(item);
        final err = asMap(e['error']);
        final why = [asText(err?['code']), asText(err?['message'])].where((s) => s.isNotEmpty).join(': ');
        emit(FinalSentence('', startSample: start, endSample: end,
            failure: endpoint.redact(why.isEmpty ? 'failed' : why)));
    }
  }

  (int, int) _span(String item) {
    final start = _starts.remove(item) ?? _lastEnd;
    final end = math.max(start, _ends.remove(item) ?? timeline.end);
    _lastEnd = end;
    return (start, end);
  }

  String? _label(Map<String, Object?> e) {
    final l = asText(e['language']);
    return l.isEmpty ? null : l;
  }
}
