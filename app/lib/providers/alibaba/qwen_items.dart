import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import '../../config/settings.dart';
import '../../pipeline/clock.dart';
import '../../pipeline/language.dart';
import '../../pipeline/stages.dart';
import '../speech_to_speech.dart';
import '../transport.dart';

const qwenResponseTypes = {'response.audio_transcript.delta', 'response.text.delta', 'response.audio.delta',
    'response.audio_transcript.done', 'response.text.done', 'response.audio.done', 'response.done'};

({int? input, int? output})? qwenResponseUsage(Map<String, Object?> e) {
  final u = asMap(asMap(e['response'])?['usage'] ?? e['usage']);
  return u == null ? null : (input: asInt(u['input_tokens']), output: asInt(u['output_tokens']));
}

class QwenTokenCounters {
  final _billed = <String, Usage>{};
  int _lastIn = 0, _lastOut = 0;

  // A positive smaller value starts a new counter. Missing and zero fields carry no information.
  int _delta(int? value, int previous) =>
      value == null || value <= 0 ? 0 : (value >= previous ? value - previous : value);

  Usage? take(Map<String, Object?> e, void Function(RecognizerEvent) emit) {
    final id = asText(asMap(e['response'])?['id'] ?? e['response_id'] ?? e['item_id']);
    if (_billed[id] case final cached?) return cached;
    final u = qwenResponseUsage(e);
    if (u == null) return null;
    final delta = Usage(inputTokens: _delta(u.input, _lastIn), outputTokens: _delta(u.output, _lastOut));
    if (u.input case final value? when value > 0) _lastIn = value;
    if (u.output case final value? when value > 0) _lastOut = value;
    rememberQwenLink(_billed, id, delta);
    emit(RealtimeUsage(delta));
    return delta;
  }
}

enum QwenRejection { duration, content }

QwenRejection? qwenRejection(Object? details) {
  final text = '$details'.toLowerCase().replaceAll(RegExp(r'[_\s-]+'), ' ');
  if (RegExp(r'exceeded 30 ?s').hasMatch(text)) return QwenRejection.duration;
  if (text.contains('data inspection failed') || text.contains('model repeat') ||
      text.contains('response idle timeout')) {
    return QwenRejection.content;
  }
  return null;
}

/// Some rejections arrive in a failed transcript or response rather than a standalone error event.
({String code, String message, String item, String response, QwenRejection? rejection})?
    qwenFailure(String type, Map<String, Object?> event) {
  if (type != 'error' && type != 'response.done' && !type.endsWith('.failed')) return null;
  final response = asMap(event['response']), details = asMap(response?['status_details']);
  final raw = event['error'] ?? details?['error'] ?? response?['error'] ?? details;
  if (type != 'error' && raw == null) return null;
  final err = asMap(raw) ?? event;
  final code = asText(err['code']), message = asText(err['message'] ?? (raw is String ? raw : null));
  final rejection = qwenRejection('$code $message');
  if (type != 'error' && rejection == null) return null;
  final outputs = response?['output'];
  final first = outputs is List<Object?> && outputs.isNotEmpty ? asMap(outputs.first) : null;
  return (code: code, message: message, rejection: rejection,
      item: asText(err['item_id'] ?? event['item_id'] ?? first?['id']),
      response: asText(event['response_id'] ?? err['response_id'] ?? response?['id']));
}

void rememberQwenLink<T>(Map<String, T> links, String key, T value, {int limit = 128}) {
  if (key.isEmpty) return;
  links[key] = value;
  if (links.length > limit) links.remove(links.keys.first);
}

String qwenCompletedText(Map<String, Object?> event) => asText(event['transcript'] ?? event['text']).trim();

/// Keep just the hearing and its recording offsets after response.done releases the reply's text and PCM.
class QwenProvisionalInputs {
  final _items = <String, FinalSentence>{};

  FinalSentence remember(String id, String heard, int start, int end, String? label) {
    final snapshot = FinalSentence(heard, startSample: start, endSample: end, label: label);
    rememberQwenLink(_items, id, snapshot, limit: 16);
    return snapshot;
  }

  TranscriptRevision? complete(String id, Map<String, Object?> event, Lang lang) {
    final p = _items.remove(id), text = qwenCompletedText(event);
    final label = event['language']?.toString() ?? langFromCode(normalizeLabel(p?.label))?.code;
    if (p == null || text.isEmpty || (p.text == text && (event['language'] == null || label == p.label))) return null;
    return TranscriptRevision(text, startSample: p.startSample, endSample: p.endSample, lang: lang,
        label: label, hearingKey: p);
  }

  void clear() => _items.clear();
}

Map<String, Object?> qwenTranslation(Map<String, String> glossary, Lang source, {bool includeEmpty = false}) {
  final phrases = directionalGlossary(glossary, source);
  return {'language': source.other.code, if (includeEmpty || phrases.isNotEmpty) 'corpus': {'phrases': phrases}};
}

Map<String, Object?> qwenSession(QwenVoice voice, int silenceMs, Map<String, String> glossary, Lang source) => {
  'output_modalities': ['text', 'audio'],
  'audio': {
    'input': {
      'format': {'type': 'pcm', 'sample_rate': micSampleRate},
      'turn_detection': {'type': 'speaker_detection', 'threshold': 0.35, 'silence_duration_ms': silenceMs},
    },
    'output': {'voice': voice.name},
  },
  'translation': qwenTranslation(glossary, source),
  'enable_voice_clone': voice.frequency != null, 'voice': voice.name,
  if (voice.frequency != null) 'voice_clone_options': {'frequency': voice.frequency},
};

Refusal? checkQwenVoice(QwenVoice voice, Map<String, Object?>? session, void Function(RecognizerEvent) emit) {
  final output = asMap(asMap(session?['audio'])?['output']);
  final echoed = [session?['voice'], output?['voice']].whereType<String>().where((s) => s.isNotEmpty);
  final frequency = asMap(session?['voice_clone_options'])?['frequency'];
  final locked = voice.frequency == 'never';
  if ((voice.frequency == null && session?['enable_voice_clone'] == true) ||
      (locked && (echoed.contains('default') || (frequency != null && frequency != 'never')))) {
    return const Refusal('Qwen did not confirm the requested voice privacy settings.');
  }
  if (voice.name != 'default' && echoed.any((name) => name != voice.name)) {
    emit(const RecognizerWarning('Qwen acknowledged a different output voice.'));
  }
  return null;
}

class QwenItem {
  QwenItem(this.id, this.start, this.channel);
  final String id;
  int start;
  int? end;
  String confirmed = '', stash = '', translated = '';
  String? label;
  String get heard => (confirmed + stash).trim();
  bool published = false, textFinal = false, responseDone = false;
  bool input = false, partial = false;
  final beforeLink = <(Map<String, Object?>, Usage?)>[];
  final LiveTurnChannel channel;
  final samples = WholeSamples();
  Timer? expiry;
  int? speechStart, _capped;

  bool capDue(int now) {
    final from = speechStart;
    if (from == null || _capped == from || now - from < 15 * micSampleRate) return false;
    _capped = from;
    return true;
  }

  void touch(void Function() expire) {
    expiry?.cancel();
    const wait = Duration(seconds: 15);
    expiry = Timer(wait, () {
      // The 15 s wall timer can fire just before the microphone supplies sample 240000.
      if (speechStart != null && _capped != speechStart) {
        expiry = Timer(wait, expire);
      } else {
        expire();
      }
    });
  }
}

/// The timeline reserves silence immediately. Later mic packets must follow it on the wire in the same order.
class QwenAudioPacer {
  QwenAudioPacer(this.sentEnd, this._write, this._empty);
  int sentEnd;
  final void Function(Uint8List) _write;
  final void Function() _empty;
  final _pending = Queue<(Uint8List, int?)>();
  Timer? _timer;
  bool _closed = false;

  void append(Uint8List pcm, [int? end]) {
    if (_closed) return;
    if (_timer == null && end != null) {
      _write(pcm);
      if (!_closed) sentEnd = end;
      return;
    }
    _pending.addLast((pcm, end));
    if (_timer == null) _tick();
  }

  void _tick() {
    if (_pending.isEmpty) {
      _timer = null;
      _empty();
      return;
    }
    _timer = Timer(const Duration(milliseconds: 15), _tick);
    final (pcm, end) = _pending.removeFirst();
    _write(pcm);
    if (!_closed && end != null) sentEnd = end;
  }

  void close() {
    _closed = true;
    _timer?.cancel();
    _pending.clear();
  }
}
