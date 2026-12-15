import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import '../../config/settings.dart';
import '../../pipeline/language.dart';
import '../../pipeline/stages.dart';
import '../paired_live.dart';
import '../speech_to_speech.dart';
import '../transport.dart';
import 'alibaba.dart';

const qwenLiveModel = 'qwen3.8-livetranslate-flash-realtime';
const qwenStockVoice = 'Tina';
String qwenStockVoiceName(String voice) => voice.trim().isEmpty ? qwenStockVoice : voice.trim();

/// One target language on Qwen's realtime protocol. The two directions use independent server item IDs,
/// but both timelines refer to the same microphone recording.
class QwenLiveSocket extends AsrSocketConnection implements LiveDirectionSocket, SentCursorConnection {
  QwenLiveSocket._(super.socket, super.endpoint, super.firstSample, this.sourceLang, this.bridge,
      this.voice, this._glossary, this.silenceMs) : _lastEnd = firstSample;

  static Future<QwenLiveSocket> connect(AlibabaEndpoint endpoint, {required Lang sourceLang,
      required SpeechToSpeechBridge bridge, required int firstSample, String model = qwenLiveModel,
      String stockVoice = qwenStockVoice, Map<String, String> glossary = const {}, int silenceMs = 550,
      QwenVoice? voice, SocketOpener? open, void Function(QwenLiveSocket)? onOpening}) async {
    final WireSocket socket;
    try {
      socket = await openSocket(endpoint.wss('/api-ws/v1/realtime', model: model), endpoint.headers(), open: open);
    } catch (e) {
      if (e is Refusal) throw Refusal(endpoint.redact(e));
      throw ProviderError(endpoint.redact(e));
    }
    final conn = QwenLiveSocket._(socket, endpoint, firstSample, sourceLang, bridge,
        voice ?? (name: qwenStockVoiceName(stockVoice), frequency: null), glossary, silenceMs);
    final ready = conn.open();
    onOpening?.call(conn);
    await ready.whenComplete(() { if (conn.closed) conn._clear(); });
    return conn;
  }

  final Lang sourceLang;
  Lang get targetLang => sourceLang.other;
  final SpeechToSpeechBridge bridge;
  final QwenVoice voice;
  Map<String, String> _glossary;
  Map<String, String> get glossary => _glossary;
  Map<String, String>? _sentGlossary;
  final int silenceMs;
  final _items = <String, QwenItem>{};
  final _closedItems = <String>{};
  final _provisional = QwenProvisionalInputs();
  final _tokens = QwenTokenCounters();
  late final _pacer = QwenAudioPacer(timeline.first, _append, _checkDrained);
  @override
  int get lastSentSample => _pacer.sentEnd;
  int? _lastCommit;
  void Function()? _drained;
  final _outputs = <String, String>{}, _responses = <String, String>{};
  int _lastEnd, _lastVoicedEnd = 0, _seq = 0;
  bool get _isDrained => _items.isEmpty && _lastVoicedEnd <= _lastEnd && lastSentSample >= timeline.end;
  void _checkDrained() { if (!closed && _isDrained) _drained?.call(); }
  Timer? _configTimer;
  bool _listening = false;

  @override
  int get endSilenceMs => 1200;

  @override
  void begin() => _configTimer = Timer(const Duration(milliseconds: 1500), _configure);

  void updateGlossary(Map<String, String> next) {
    _glossary = next;
    if (!_listening || closed || identical(_sentGlossary, next)) return;
    _sentGlossary = next;
    final translation = qwenTranslation(next, sourceLang, includeEmpty: true);
    sendJson({'type': 'session.update', 'session': {'translation': translation}});
  }

  void _configure() {
    _configTimer?.cancel();
    if (_sentGlossary != null || closed) return;
    _sentGlossary = glossary;
    sendJson({'type': 'session.update', 'session': qwenSession(voice, silenceMs, glossary, sourceLang)});
  }

  @override
  void send(MicFrame frame) {
    if (closed || !_listening || frame.pcm16.isEmpty) return;
    if (hasVoicedAudio(frame)) _lastVoicedEnd = frame.endSample;
    super.send(frame);
    var due = false;
    for (final item in _items.values) {
      if (item.capDue(frame.endSample)) {
        item.touch(() => _expire(item));
        due = true;
      }
    }
    if (due) {
      commit();
      emit(const RecognizerWarning('speech_cap_commit'));
    }
  }

  @override
  void commit() {
    if (!_listening || closed || _lastCommit == timeline.end) return;
    _lastCommit = timeline.end;
    super.commit();
  }

  @override
  void sendAudio(Uint8List pcm16) => _pacer.append(pcm16, timeline.end);
  @override
  void sendSilence(Uint8List pcm16) => _pacer.append(pcm16);
  void _append(Uint8List pcm16) =>
      sendJson({'type': 'input_audio_buffer.append', 'event_id': 'ev_${++_seq}', 'audio': base64Encode(pcm16)});

  @override
  void sendFinish() {
    _configTimer?.cancel();
    _pacer.close();
    sendJson({'type': 'session.finish', 'event_id': 'ev_${++_seq}'});
  }

  @override
  void detachAndDrain(void Function() drained) {
    _drained = drained;
    if (_isDrained) Timer.run(_checkDrained);
    commit();
  }

  QwenItem? _input(String id) {
    final item = _item(id);
    if (item != null && !item.input) {
      item.input = true;
      _replayLinked(item);
    }
    return _items[id];
  }

  void _replayLinked(QwenItem item) {
    for (final (e, usage) in item.beforeLink) { _response(asText(e['type']), e, usage); }
    item.beforeLink.clear();
  }

  void _link(String out, String prev) {
    if (out.isEmpty || prev.isEmpty || out == prev) return;
    rememberQwenLink(_outputs, out, prev);
    final orphan = _items[out];
    _input(prev);
    if (orphan != null && !orphan.input) {
      _retire(orphan);
      _replayLinked(orphan);
    }
  }

  QwenItem? _item(String id) {
    if (id.isEmpty || _closedItems.contains(id)) return null;
    final item = _items.putIfAbsent(id, () => QwenItem(id, _lastEnd, bridge.open()));
    if (_items.length > 32) _retire(_items.values.first, StateError('too many open Qwen turns'));
    item.touch(() => _expire(item));
    return item;
  }

  void _expire(QwenItem item, [Object? error]) {
    if (item.partial && !item.published) {
      emit(RecognizerIgnored(startSample: item.start, endSample: item.end ?? timeline.end,
          reason: 'item_failed', lang: sourceLang));
    }
    _retire(item, error ?? StateError('Qwen reply stopped'));
    _checkDrained();
  }

  void _retire(QwenItem item, [Object? error]) {
    item.expiry?.cancel();
    _items.remove(item.id);
    _closedItems.add(item.id);
    if (_closedItems.length > 128) _closedItems.remove(_closedItems.first);
    if (error == null) { item.channel.close(); } else { item.channel.fail(error); }
  }

  void _clear([Object? error]) {
    _configTimer?.cancel();
    _pacer.close();
    for (final item in _items.values.toList()) { _retire(item, error); }
    _outputs.clear();
    _responses.clear();
    _closedItems.clear();
    _provisional.clear();
  }

  @override
  void lost(Object reason, {bool skipReplay = false}) {
    _clear(reason is Refusal || reason is InputDirectionChanged ? reason : ProviderError(endpoint.redact(reason)));
    super.lost(reason, skipReplay: skipReplay || qwenRejection(reason) != null);
  }

  @override
  Future<void> close() async {
    await super.close();
    _clear();
  }

  void _acknowledge(Map<String, Object?>? session) {
    if (_sentGlossary == null) return;
    if (checkQwenVoice(voice, session, emit) case final refusal?) return lost(refusal);
    _listening = true;
    updateGlossary(glossary); // Send any edit made while the initial configuration awaited its acknowledgment.
    ready();
  }

  @override
  void onEvent(Map<String, Object?> e) {
    final type = asText(e['type'] ?? (e.containsKey('code') ? 'error' : null));
    final id = asText(e['item_id']);
    if (qwenFailure(type, e) case final f?) {
      if (type == 'response.done') _tokens.take(e, emit);
      final refusal = endpoint.refusal(f.code, f.message);
      final error = refusal ?? ProviderError(endpoint.redact('${f.code}: ${f.message}'));
      final linked = _responses[f.response];
      final source = _outputs[f.item] ?? _outputs[linked] ?? linked ?? f.item;
      if (!_listening || refusal != null || source.isEmpty || f.rejection == QwenRejection.duration) {
        lost(error, skipReplay: f.rejection != null);
      } else if (_items[source] case final item?) {
        if (f.rejection != null) _lastEnd = math.max(_lastEnd, timeline.end);
        if (type == 'response.done' || (f.rejection != null && item.heard.isNotEmpty)) {
          _publish(item, provisional: true);
        }
        _expire(item, error);
      } else if (f.rejection != null && !_closedItems.contains(source)) {
        lost(error, skipReplay: true);
      }
      return;
    }
    switch (type) {
      case 'session.created':
        _configure();
      case 'session.updated':
        _acknowledge(asMap(e['session']));
      case 'session.finished':
        finished();
      case 'input_audio_buffer.speech_started':
        final ms = asInt(e['audio_start_ms']);
        if (_input(id) case final item?) {
          final start = ms == null ? _lastEnd : timeline.at(ms);
          if (item.partial && item.start != start) {
            emit(RecognizerIgnored(startSample: item.start, endSample: item.start,
                reason: 'partial_start_changed', lang: sourceLang));
            item.partial = false;
          }
          item.start = start;
          if (!item.published && item.end == null) item.speechStart = start;
        }
      case 'input_audio_buffer.speech_stopped':
        final ms = asInt(e['audio_end_ms']);
        if (_input(id) case final item?) {
          item.speechStart = null;
          item.end = ms == null ? timeline.end : timeline.at(ms, endBoundary: true);
        }
      case 'conversation.item.created':
        final obj = asMap(e['item']), prev = asText(e['previous_item_id']), out = asText(obj?['id'] ?? id);
        if (obj?['role'] == 'user') {
          _input(out);
        } else if (obj?['role'] == 'assistant' || ((_items[prev]?.input == true || _closedItems.contains(prev)) &&
            _items[out]?.input != true)) {
          _link(out, prev);
        }
      default:
        const prefix = 'conversation.item.input_audio_transcription.';
        if (type.startsWith(prefix)) {
          final item = _input(id);
          if (item != null) {
            _transcript(item, type.substring(prefix.length), e);
          } else if (type == '${prefix}completed') {
            if (_provisional.complete(id, e, sourceLang) case final revision?) emit(revision);
          }
        } else if (type.startsWith('response.')) {
          _response(type, e, type == 'response.done' ? _tokens.take(e, emit) : null);
          if (type == 'response.done') _checkDrained();
        }
    }
  }

  void _transcript(QwenItem item, String type, Map<String, Object?> e) {
    if (item.published && type != 'failed') return;
    if (e['language'] != null) item.label = asText(e['language']);
    switch (type) {
      case 'delta':
        item.confirmed += asText(e['delta']);
        item.stash = asText(e['stash']);
      case 'text':
        item.confirmed = asText(e['text']);
        item.stash = asText(e['stash']);
      case 'completed':
        final finalText = qwenCompletedText(e);
        if (finalText.isNotEmpty) { item.confirmed = finalText; item.stash = ''; }
        _publish(item);
        return;
      case 'failed':
        final error = ProviderError(endpoint.redact(e['error'] ?? 'input transcription failed'));
        if (!item.published && _owns(decideLanguage(item.heard, label: item.label))) {
          emit(FinalSentence('', startSample: item.start, endSample: item.end ?? timeline.end,
              failure: '$error', socketLang: sourceLang));
        }
        _retire(item, error);
        return;
      default:
        return;
    }
    final d = decideLanguage(item.heard, label: item.label);
    if (_owns(d)) {
      item.partial = true;
      final label = d.reason == 'fallback' ? sourceLang.code : item.label;
      emit(PartialText(item.heard, startSample: item.start, label: label));
    }
  }

  bool _owns(LanguageDecision d) =>
      d.verdict == Verdict.offPair ? sourceLang == Lang.zh : d.lang == sourceLang;

  void _publish(QwenItem item, {bool provisional = false}) {
    item.speechStart = null;
    if (item.published || item.heard.isEmpty) return;
    final end = math.max(item.start, item.end ?? timeline.end);
    _lastEnd = math.max(_lastEnd, end);
    item.published = true;
    final key = provisional ? _provisional.remember(item.id, item.heard, item.start, end, item.label) : null;
    emit(SocketCandidate(sourceLang, item.channel, item.heard, startSample: item.start, endSample: end,
        label: item.label, hearingKey: key));
    if (item.responseDone) _retire(item);
  }

  void _response(String type, Map<String, Object?> e, Usage? usage) {
    if (!qwenResponseTypes.contains(type)) return;
    final response = asMap(e['response']), outputs = response?['output'];
    final outputItem = outputs is List<Object?> && outputs.isNotEmpty ? asMap(outputs.first) : null;
    final out = outputItem?['id'];
    final id = asText(out ?? e['item_id']), rid = asText(response?['id'] ?? e['response_id']);
    final linked = _responses[rid];
    final source = _outputs[id] ?? _outputs[linked] ?? linked ??
        (id.isNotEmpty ? id : _items.values.where((i) => i.input && !i.responseDone).firstOrNull?.id);
    if (source == null || source.isEmpty) return;
    rememberQwenLink(_responses, rid, source);
    final item = _item(source);
    if (item == null || item.responseDone) return;
    if (!item.input) {
      // A frame with an explicit but unlinked output ID must never be assigned to another speaker.
      if (item.beforeLink.length < 2048) {
        item.beforeLink.add((e, usage));
      } else {
        _retire(item, ProviderError('Qwen output item link missing'));
      }
      return;
    }
    switch (type) {
      case 'response.audio_transcript.delta' || 'response.text.delta':
        final delta = asText(e['delta']);
        if (!item.textFinal && delta.isNotEmpty) item.channel.addText(item.translated += delta);
      case 'response.audio_transcript.done' || 'response.text.done':
        if (item.textFinal) return;
        final text = asText(e['transcript'] ?? e['text']);
        if (text.isNotEmpty) item.translated = text;
        if (item.translated.isNotEmpty) {
          item.textFinal = true; // both transcript.done and text.done can report this same response
          item.channel.addText(item.translated, whole: true);
        }
      case 'response.audio.delta':
        try {
          final pcm = item.samples.take(base64Decode(asText(e['delta'])));
          if (pcm.isNotEmpty) item.channel.addAudio(pcm);
        } on FormatException {
          _retire(item, ProviderError('invalid Qwen audio'));
        }
      case 'response.audio.done':
        item.channel.completeAudio();
      case 'response.done':
        _publish(item, provisional: true);
        final status = asText(response?['status']);
        if (status.isNotEmpty && status != 'completed') {
          _retire(item, ProviderError(endpoint.redact('Qwen response $status')));
          return;
        }
        item.responseDone = true;
        item.channel..addText(item.translated, usage: usage, whole: true)
            ..completeText()..completeAudio();
        if (item.published) _retire(item);
    }
  }
}
