import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../../pipeline/audio_decision.dart';
import '../../pipeline/clock.dart';
import '../../pipeline/stages.dart';
import '../../store/files.dart';
import '../transport.dart';

/// Opt-in only. The caller owns the HTTP client and supplies a credential for the Decisions API.
class ClefOmniDecision implements AudioDecision {
  ClefOmniDecision(String apiKey, this._http) : _key = apiKey.trim(), _account = null;

  ClefOmniDecision.cloudflare(String apiKey, this._http, {required String accountId})
      : _key = apiKey.trim(), _account = accountId.trim();

  static const timeout = Duration(milliseconds: 600);
  static const _languages = {'en': 'English', 'zh': 'Mandarin Chinese', 'ko': 'Korean', 'other': 'Other or unclear'};
  final String _key;
  final String? _account;
  final WireHttp _http;

  @override
  Future<AudioJudgment?> classify(Uint8List pcm16k, {String? transcriptHint, Future<void>? cancelled}) async {
    if (_key.isEmpty || pcm16k.isEmpty || _account == '') return null;
    final abort = Completer<void>();
    try {
      return await Future.any<AudioJudgment?>([
        _request(pcm16k, transcriptHint, abort.future),
        if (cancelled != null) cancelled.then<AudioJudgment?>((_) => null),
      ]).timeout(timeout, onTimeout: () => null);
    } catch (_) {
      // Never expose a response body, credential or transport error to the conversation.
      return null;
    } finally {
      abort.complete();
    }
  }

  Future<AudioJudgment?> _request(Uint8List pcm, String? hint, Future<void> abort) async {
    final account = _account, client = _http;
    final url = account == null ? Uri.https('openrouter.ai', '/api/alpha/decisions') :
        Uri.https('api.cloudflare.com', '/client/v4/accounts/$account/ai/run/@cf/cloudflare/clef-omni');
    final audio = base64Encode(wavBytes(pcm, micSampleRate));
    final state = {
      'task': 'Classify the audio. The tentative transcript may be wrong.',
      if (hint != null) 'transcriptHint': redactSecrets(hint, keys: [_key, ?account]),
    };
    // Workers AI takes a data URL. OpenRouter lifts a WAV part out of the state array.
    final payload = jsonEncode({
      if (account == null) ...{
        'model': 'cloudflare/clef-omni',
        'state': [state, {'type': 'input_audio', 'input_audio': {'data': audio, 'format': 'wav'}}],
      } else ...{
        'model': 'clef-omni',
        'audio': ['data:audio/wav;base64,$audio'],
        'state': state,
      },
      'questions': {
        'is_music_only': {'type': 'noul', 'instructions': 'Is this music with no spoken conversation?'},
        'has_overlapping_speakers': {'type': 'noul', 'instructions': 'Are multiple people speaking simultaneously?'},
        'spoken_language': {'type': 'choice', 'instructions': 'Which language is spoken?', 'criteria': _languages},
      },
    });
    final headers = {'Authorization': 'Bearer $_key', 'Content-Type': 'application/json; charset=utf-8'};
    final response = await (client is CancellableWireHttp
        ? client.post(url, headers, payload, cancelled: abort) : client.post(url, headers, payload));
    if (response.status < 200 || response.status >= 300) {
      response.body.listen(null).cancel().ignore();
      return null;
    }
    final json = decodeObject(await response.cancelOn(abort).text());
    if (json == null || json['error'] != null || json['success'] == false) return null;
    final answers = asMap((asMap(json['result']) ?? json)['answers']);
    double? probability(String id) {
      final p = asMap(answers?[id])?['noul'];
      return p is num && p >= 0 && p <= 1 ? p.toDouble() : null;
    }

    final music = probability('is_music_only'), overlap = probability('has_overlapping_speakers');
    final language = asMap(answers?['spoken_language'])?['choice'];
    if (music == null || overlap == null || language is! String || !_languages.containsKey(language)) return null;
    // With only a music-only question, its complement is the speech estimate used for suppression.
    return AudioJudgment(speechProb: 1 - music, musicProb: music, overlapProb: overlap, languageHint: language);
  }
}
