import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../../pipeline/fallback.dart';
import '../../pipeline/language.dart';
import '../../pipeline/stages.dart';
import '../../pipeline/usage.dart';
import '../transport.dart';
import 'alibaba.dart';

/// Uses the live set's endpoint and HTTP client. No live voice policy or enrollment reaches this renderer.
class QwenFallbackRenderer implements FallbackRenderer {
  QwenFallbackRenderer(this.endpoint, this.http, {this._open});

  static const mtPrice = ModelPrice('qwen-mt-flash', perMillionInputTokens: 0.7, perMillionOutputTokens: 1.95);
  static const voicePrice = ModelPrice('qwen3-tts-flash-realtime', perTenThousandChars: 1.0);
  final AlibabaEndpoint endpoint;
  final WireHttp http;
  final SocketOpener? _open;
  final _active = <void Function()>{};
  bool _closed = false;

  Exception _safe(Object error) =>
      error is Refusal ? Refusal(endpoint.redact(error)) : ProviderError(endpoint.redact(error));

  @override
  Stream<TranslationUpdate> translateFallback(TranslationRequest request, {String? sourceLangOverride}) {
    if (_closed) return Stream.error(ProviderError('Renderer closed'));
    final terms = termsFor(request);
    return streamChat(http, endpoint, {
      'model': mtPrice.model,
      'messages': [{'role': 'user', 'content': request.text}],
      'stream': true,
      'stream_options': {'include_usage': true},
      'translation_options': {
        'source_lang': sourceLangOverride ?? languageType(request.from),
        'target_lang': languageType(request.to),
        if (terms.isNotEmpty) 'terms': [for (final (s, t) in terms) {'source': s, 'target': t}],
      },
    }).handleError((Object error) => throw _safe(error));
  }

  /// Each exceptional clause owns a short-lived socket. Cancelling a try also isolates all its late audio.
  @override
  Stream<Uint8List> speakFallback(String clause, Lang lang) {
    final out = StreamController<Uint8List>(), samples = WholeSamples();
    WireSocket? socket;
    StreamSubscription<Object?>? sub;
    Timer? stall;
    var seq = 0, sent = false;
    late void Function() abort;

    void send(String type, [Map<String, Object?> fields = const {}]) =>
        socket!.sendText(jsonEncode({'event_id': 'ev_${++seq}', 'type': type, ...fields}));

    void finish([Object? error]) {
      if (out.isClosed) return;
      _active.remove(abort);
      stall?.cancel();
      sub?.cancel().ignore();
      if (error != null) out.addError(_safe(error));
      unawaited(out.close());
      socket?.close().ignore();
    }

    void watch() {
      stall?.cancel();
      stall = Timer(const Duration(seconds: 10), () => finish('Voice stalled'));
    }

    void message(Object? frame) {
      if (out.isClosed || frame is! String) return;
      try {
        final event = decodeObject(frame);
        if (event == null) return;
        switch (event['type'] ?? (event['code'] == null ? null : 'error')) {
          case 'session.updated':
            if (sent) return;
            sent = true;
            send('input_text_buffer.append', {'text': clause});
            send('input_text_buffer.commit');
            out.add(clauseSent);
            watch();
          case 'response.audio.delta':
            if (!sent) return;
            final pcm = samples.take(base64Decode(asText(event['delta'])));
            if (pcm.isNotEmpty) {
              out.add(pcm);
              watch();
            }
          case 'response.done':
            final status = asMap(event['response'])?['status'];
            if (status != null && status != 'completed') return finish('Voice response failed');
            send('session.finish');
            finish();
          case 'error':
            final problem = asMap(event['error']) ?? event;
            final code = asText(problem['code']), detail = asText(problem['message']);
            finish(endpoint.refusal(code, detail) ?? '$code $detail');
        }
      } catch (e) {
        finish(e);
      }
    }

    abort = () => finish('Renderer closed');
    out.onCancel = () => finish();
    out.onListen = () async {
      if (_closed) return abort();
      _active.add(abort);
      try {
        final url = endpoint.wss('/api-ws/v1/realtime', model: voicePrice.model);
        final ws = await openSocket(url, endpoint.headers(), open: _open);
        if (out.isClosed) {
          ws.close().ignore();
          return;
        }
        socket = ws;
        sub = ws.messages.listen(message, onError: finish, onDone: () => finish(socketCloseReason(ws)));
        watch();
        send('session.update', {'session': {
          'voice': voiceFor(lang), 'mode': 'commit', 'language_type': languageType(lang),
          'response_format': 'pcm', 'sample_rate': voiceSampleRate,
        }});
      } catch (e) {
        finish(e);
      }
    };
    return out.stream;
  }

  @override
  Future<void> closeFallback() async {
    _closed = true;
    for (final abort in _active.toList()) { abort(); }
  }
}
