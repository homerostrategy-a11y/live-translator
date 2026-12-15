import 'dart:convert';
import 'dart:typed_data';

import '../../pipeline/clock.dart';
import '../../pipeline/fallback.dart';
import '../../pipeline/language.dart';
import '../../pipeline/stages.dart';
import '../../pipeline/usage.dart';
import '../../store/files.dart';
import '../transport.dart';
import 'alibaba.dart';

/// Hears a saved sentence again with an optional language pin using qwen3-asr-flash on the
/// OpenAI-compatible endpoint, with Live Translator 1's request shape. `asr_options` goes at
/// the top level of the body; inverse text normalization writes figures as digits.
class QwenAsrFlash implements AutoRehearer {
  QwenAsrFlash(this.endpoint, this.http);

  static const ModelPrice price = ModelPrice('qwen3-asr-flash', perAudioSecond: 0.00022);

  final AlibabaEndpoint endpoint;
  final WireHttp http;

  static Map<String, Object?> body(Uint8List pcm16, {Lang? pinned}) => {
        'model': price.model,
        'messages': [
          {'role': 'user', 'content': [
            {'type': 'input_audio', 'input_audio': {
              'data': 'data:audio/wav;base64,${base64Encode(wavBytes(pcm16, micSampleRate))}', 'format': 'wav'}},
          ]},
        ],
        'stream': false,
        'asr_options': {'language': ?pinned?.code, 'enable_itn': true},
      };

  @override
  Future<String> rehear(Uint8List pcm16, {required Lang pinned, Future<void>? cancelled}) =>
      _request(pcm16, pinned, cancelled);

  @override
  Future<String> rehearAuto(Uint8List pcm16, {Future<void>? cancelled}) => _request(pcm16, null, cancelled);

  Future<String> _request(Uint8List pcm16, Lang? pinned, Future<void>? cancelled) async {
    try {
      return await _transcript(pcm16, pinned, cancelled);
    } on Refusal catch (e) {
      throw Refusal(endpoint.redact(e));
    } on ProviderError catch (e) {
      throw ProviderError(endpoint.redact(e.message), status: e.status,
          code: e.code == null ? null : endpoint.redact(e.code));
    } catch (e) {
      throw ProviderError(endpoint.redact(e));
    }
  }

  Future<String> _transcript(Uint8List pcm16, Lang? pinned, Future<void>? cancelled) async {
    final url = endpoint.https('/compatible-mode/v1/chat/completions'), headers = endpoint.headers(json: true);
    final data = jsonEncode(body(pcm16, pinned: pinned)), client = http;
    final answer = await (client is CancellableWireHttp
        ? client.post(url, headers, data, cancelled: cancelled) : client.post(url, headers, data));
    final res = cancelled == null ? answer : answer.cancelOn(cancelled);
    if (res.status >= 400) throw await httpError(endpoint, res);
    final m = decodeObject(await res.text());
    final choices = m?['choices'];
    final choice = choices is List<Object?> && choices.isNotEmpty ? asMap(choices.first) : null;
    final content = asMap(choice?['message'])?['content'];
    if (content == null) throw ProviderError('no transcript in the answer'); // a fault of the service: asked again
    final text = content is List<Object?> ? content.map((p) => asText(asMap(p)?['text'])).join() : asText(content);
    return text.trim(); // a blank transcript is no speech: '', not an error (the app does not ask again)
  }
}
