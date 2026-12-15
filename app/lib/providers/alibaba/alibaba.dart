/// What the Alibaba Cloud Model Studio (DashScope) adapters share: regional endpoints and their
/// headers, errors, the streamed chat completion, and the live recognizer connection over one
/// WebSocket with its audio timeline.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import '../../pipeline/clock.dart';
import '../../pipeline/language.dart';
import '../../pipeline/stages.dart';
import '../transport.dart';

export '../transport.dart' show WholeSamples;
export 'qwen_items.dart';

/// Where the adapters connect and how they sign requests. The default region is Beijing.
class AlibabaEndpoint {
  const AlibabaEndpoint(this.apiKey, {this.workspaceId = '', this.workspaceHost = false, this.host = '',
      this.region = 'cn-beijing', this.profileSecrets = const []});

  final String apiKey;
  final String workspaceId;
  final String region;
  final List<String> profileSecrets;

  /// Use the workspace's regional host when an ID is available.
  /// The classic endpoints use separate hosts for mainland China and Singapore.
  final bool workspaceHost;

  /// A host given by hand; it overrides both.
  final String host;

  String get hostName {
    if (host.isNotEmpty) return host;
    final ws = workspaceId.trim();
    final r = region.trim().isEmpty ? 'cn-beijing' : region.trim();
    if (workspaceHost && ws.isNotEmpty) return '$ws.$r.maas.aliyuncs.com';
    return r.toLowerCase() == 'ap-southeast-1' ? 'dashscope-intl.aliyuncs.com' : 'dashscope.aliyuncs.com';
  }

  Uri https(String path) => Uri(scheme: 'https', host: hostName, path: path);

  Uri wss(String path, {String? model}) =>
      Uri(scheme: 'wss', host: hostName, path: path, queryParameters: model == null ? null : {'model': model});

  /// [stream]: the answer streams, so it must not be compressed (as in Live Translator 1).
  Map<String, String> headers({bool json = false, bool stream = false, bool dashscopeSse = false}) => {
        'Authorization': 'Bearer ${apiKey.trim()}',
        if (json) 'Content-Type': 'application/json; charset=utf-8',
        if (stream) 'Accept-Encoding': 'identity',
        if (dashscopeSse) 'X-DashScope-SSE': 'enable',
        if (workspaceId.trim().isNotEmpty) 'X-DashScope-WorkSpace': workspaceId.trim(),
      };

  /// [e] as text without the key and without the workspace id (the workspace host's name begins with it).
  String redact(Object? e) {
    final safe = redactSecrets('$e', keys: [apiKey, workspaceId, ...profileSecrets]), ws = workspaceId.trim();
    return ws.isEmpty ? safe : safe.replaceAll(RegExp(RegExp.escape(ws), caseSensitive: false), '[REDACTED]');
  }

  /// The vendor's [code] and [message] (after an HTTP [status]) as a [Refusal] when the code is one that Alibaba's
  /// error-code page (help.aliyun.com/zh/model-studio/error-code, read 7 Dec 2026) gives for a refused account or key.
  Refusal? refusal(String code, String message, {int? status}) => const {'Arrearage', 'InvalidApiKey',
        'invalid_api_key', 'NOT AUTHORIZED', 'AccessDenied', 'access_denied', 'AccessDenied.Unpurchased',
        'Model.AccessDenied', 'Workspace.AccessDenied', 'PrepaidBillOverdue', 'PostpaidBillOverdue',
        'CommodityNotPurchased', 'BudgetLimitExceeded', 'AllocationQuota.FreeTierOnly'}.contains(code)
      ? Refusal(redact('${status == null ? '' : 'HTTP $status: '}$code: $message'))
      : null;
}

/// The error of an HTTP answer of 400 or more: its body's first 64 KiB as read until it ends or fails, 5 s at most.
/// A body of server-sent events is read by its first `data:` line. A refusal comes as a [Refusal].
Future<Exception> httpError(AlibabaEndpoint endpoint, WireResponse res) async {
  final bytes = BytesBuilder(copy: false), read = Completer<void>();
  void end([Object? _]) => read.isCompleted ? null : read.complete();
  final reading = res.body.listen((b) => bytes.add(b.take(65536 - bytes.length).toList()), onError: end, onDone: end);
  await read.future.timeout(const Duration(seconds: 5), onTimeout: () {});
  reading.cancel().ignore(); // not waited for: a body may never take its cancel
  final body = utf8.decode(bytes.takeBytes(), allowMalformed: true);
  final m = decodeObject(body) ?? decodeObject(RegExp('^data:(.*)', multiLine: true).firstMatch(body)?[1] ?? '');
  final err = asMap(m?['error']) ?? m;
  final code = asText(err?['code']);
  final message = asText(err?['message']);
  final text = message.isNotEmpty ? message : (body.length > 200 ? body.substring(0, 200) : body);
  return endpoint.refusal(code, text, status: res.status) ??
      ProviderError(endpoint.redact(text), code: code.isEmpty ? null : endpoint.redact(code), status: res.status);
}

/// A stage that sends its requests over the call's HTTP client. Start opens its connection to
/// the host with a request that carries no key and calls no model, so the first sentence does not
/// pay for the set-up (speedup 4). The client keeps the connection and its owner closes it after
/// the call, so there is nothing to close here.
abstract class WarmHttp implements WarmStage {
  WarmHttp(this.endpoint, this.http);

  final AlibabaEndpoint endpoint;
  final WireHttp http;

  @override
  Future<void> warmUp() => http.warm(endpoint.https('/'));

  @override
  Future<void> close() async {}
}

/// An OpenAI-compatible chat completion, streamed: each update holds the text so far, and the update of the chunk that
/// reports the tokens carries them, once. The answer is whole at its stop chunk, whose update says so (`whole`); the
/// stream ends at `[DONE]`, and the rest of the body is then read to its end without holding the answer up, as the
/// client keeps a connection for the next sentence only if its answer was read out; no timer ends that reading. An
/// answer whose consumer leaves before its end (an early translation dropped, the losing try of a run) is read out
/// behind it too, for [readOut] at most; then its connection is closed. An answer that fails is closed at once.
Stream<TranslationUpdate> streamChat(WireHttp http, AlibabaEndpoint endpoint, Map<String, Object?> body,
    {Duration readOut = const Duration(seconds: 3)}) {
  final out = StreamController<TranslationUpdate>();
  final text = StringBuffer();
  StreamSubscription<SseEvent>? sub;
  Timer? bound;

  // The body is over or has failed: a consumer still waiting gets [error], the connection is given up.
  void end(Object error) {
    bound?.cancel();
    sub?.cancel().ignore();
    if (!out.isClosed) {
      out.addError(error);
      unawaited(out.close());
    }
  }

  void onEvent(SseEvent e) {
    if (out.isClosed || !out.hasListener) return; // whole, or abandoned: the rest is only read out
    if (e.data.trim() == '[DONE]') return unawaited(out.close());
    final chunk = decodeObject(e.data);
    if (chunk == null) return;
    if (asMap(chunk['error']) case final err?) {
      final (code, text) = (asText(err['code']), endpoint.redact(asText(err['message'])));
      return end(endpoint.refusal(code, text) ?? ProviderError(text, code: endpoint.redact(code)));
    }
    final choices = chunk['choices'], u = asMap(chunk['usage']);
    final choice = choices is List<Object?> && choices.isNotEmpty ? asMap(choices.first) : null;
    final usage = u == null ? null : Usage(inputTokens: asInt(u['prompt_tokens']) ?? 0,
        outputTokens: asInt(u['completion_tokens']) ?? 0); // given to the run at its own chunk, not held to `[DONE]`
    final delta = asText(asMap(choice?['delta'])?['content']);
    final stop = asText(choice?['finish_reason']); // "stop": the answer is whole, before `[DONE]`
    if (delta.isNotEmpty || stop == 'stop' || usage != null) {
      out.add(TranslationUpdate((text..write(delta)).toString(), usage: usage, whole: stop == 'stop'));
    }
    if (stop == 'length') return end(ProviderError('answer cut short'));
  }

  out.onListen = () async {
    try {
      final url = endpoint.https('/compatible-mode/v1/chat/completions');
      final res = await http.post(url, endpoint.headers(json: true, stream: true), jsonEncode(body));
      if (bound?.isActive == false) return res.body.listen(null).cancel().ignore(); // abandoned over [readOut] ago
      if (res.status >= 400) return end(await httpError(endpoint, res));
      sub = readSse(res.body)
          .listen(onEvent, onError: end, onDone: () => end(ProviderError('the answer stopped before its end')));
    } catch (e) {
      end(e);
    }
  };
  out.onCancel = () {
    if (!out.isClosed) bound = Timer(readOut, () => sub?.cancel().ignore());
  };
  return out.stream;
}

/// The glossary entries whose term is in the sentence, as (source, target) in its direction.
List<(String, String)> termsFor(TranslationRequest r) {
  final lower = r.text.toLowerCase();
  return [
    for (final MapEntry(key: en, value: zh) in r.glossary.entries)
      if (en.trim().isNotEmpty && zh.trim().isNotEmpty)
        if (r.from == Lang.en ? lower.contains(en.trim().toLowerCase()) : r.text.contains(zh.trim()))
          r.from == Lang.en ? (en.trim(), zh.trim()) : (zh.trim(), en.trim()),
  ];
}

/// The voice to speak each output language, and the language type the voice models take: Ethan
/// for Chinese, Cherry for English (as in Live Translator 1).
String voiceFor(Lang output) => output == Lang.zh ? 'Ethan' : 'Cherry';

String languageType(Lang output) => output == Lang.zh ? 'Chinese' : 'English';

/// Server times of one recognizer connection as session samples. Every frame sent says where it
/// lies in the session, so audio that begins later than the connection was opened for (the ring
/// had moved on) keeps its place. Silence the adapter added to end a sentence by hand is not
/// session audio: it takes time on the server's clock and no session samples.
class AudioTimeline {
  AudioTimeline(this.first) : _end = first;

  /// The session sample the connection was opened for: the place of its events before any audio.
  final int first;
  int _sent = 0;
  int _end;

  /// Where each unbroken stretch began: samples sent before it, its session sample, audio or not.
  final List<(int, int, bool)> _runs = [];

  /// A frame of [samples] that starts at session sample [firstSample].
  void audio(int firstSample, int samples) {
    if (_runs.isEmpty || !_runs.last.$3 || firstSample != _end) _runs.add((_sent, firstSample, true));
    _sent += samples;
    _end = firstSample + samples;
  }

  void silence(int samples) {
    _runs.add((_sent, _end, false));
    _sent += samples;
  }

  /// The session sample at the end of the audio sent so far.
  int get end => _end;

  /// The session sample at [ms] on the server clock. At a skipped interval an exclusive end belongs
  /// to the preceding stretch, while the next start belongs to the following stretch.
  int at(int ms, {bool endBoundary = false}) {
    final p = math.min(math.max(0, ms) * micSampleRate ~/ 1000, _sent);
    if (p == _sent) return _end;
    final inside = endBoundary && p > 0 ? p - 1 : p;
    for (var i = _runs.length - 1; i >= 0; i--) {
      final (sent, sample, isAudio) = _runs[i];
      if (sent <= inside) return isAudio ? sample + p - sent : sample;
    }
    return first;
  }
}

/// A live recognizer connection over one WebSocket. The subclass speaks the protocol: the opening
/// message, the audio framing, the events, and the finish. A sentence is ended by hand with
/// silence, since the documented commit does not work while the server detects sentence ends.
abstract class AsrSocketConnection implements RecognizerConnection {
  AsrSocketConnection(this.socket, this.endpoint, int firstSample) : timeline = AudioTimeline(firstSample);

  final WireSocket socket;
  final AlibabaEndpoint endpoint;
  final AudioTimeline timeline;
  final StreamController<RecognizerEvent> _events = StreamController<RecognizerEvent>();
  final Completer<void> _ready = Completer<void>();
  final Completer<void> _gone = Completer<void>();
  StreamSubscription<Object?>? _sub;
  bool closed = false;
  bool _finishing = false;

  /// Silence that makes the server end the sentence: its end-of-sentence wait and a margin.
  int get endSilenceMs;

  @override
  Stream<RecognizerEvent> get events => _events.stream;

  /// Sends the opening message.
  void begin();
  void onEvent(Map<String, Object?> e);
  void sendAudio(Uint8List pcm16);
  void sendSilence(Uint8List pcm16) => sendAudio(pcm16);

  /// Asks the server to finish; it answers what is pending and closes.
  void sendFinish();

  /// Listens, opens, and waits until the server has taken the opening message.
  Future<void> open({Duration timeout = const Duration(seconds: 10)}) async {
    _sub = socket.messages.listen(_onMessage, onError: (Object e) => _onGone('$e'),
        onDone: () => _onGone(socketCloseReason(socket)));
    begin();
    try {
      await _ready.future.timeout(timeout);
    } catch (e) {
      _shut();
      if (e is ProviderError || e is Refusal) rethrow;
      throw ProviderError(e is TimeoutException ? 'no answer to the opening message' : endpoint.redact(e));
    }
  }

  void ready() {
    if (!_ready.isCompleted) _ready.complete();
  }

  /// The server has ended the session: after the finish, Stop need not wait for it to close.
  void finished() => _onGone('finished by the server');

  void sendJson(Map<String, Object?> event) {
    if (closed) return;
    try {
      socket.sendText(jsonEncode(event));
    } catch (e) {
      lost('$e');
    }
  }

  void emit(RecognizerEvent e) {
    if (!closed) _events.add(e);
  }

  /// The connection failed: before it was ready, [open] fails; after, the session reconnects and
  /// replays the audio not yet confirmed, unless [reason] is a [Refusal].
  void lost(Object reason, {bool skipReplay = false}) {
    if (closed) return;
    if (_finishing) return _onGone('$reason'); // the finish failed or was refused: closed as asked, not lost
    final error = reason is Refusal ? reason : ProviderError(endpoint.redact(reason));
    if (!_ready.isCompleted) {
      _ready.completeError(error);
    } else {
      _events.add(ConnectionClosed('$error', refusal: reason is Refusal ? reason : null, skipReplay: skipReplay));
    }
    _shut();
  }

  void _onMessage(Object? message) {
    if (closed || message is! String) return;
    final e = decodeObject(message);
    if (e != null) onEvent(e);
  }

  void _onGone(String reason) {
    if (!_gone.isCompleted) _gone.complete();
    if (_finishing) {
      _shut();
    } else {
      lost(reason);
    }
  }

  @override
  void send(MicFrame frame) {
    if (closed) return;
    timeline.audio(frame.firstSample, frame.sampleCount);
    sendAudio(frame.pcm16);
  }

  @override
  void commit() {
    if (closed) return;
    final ms = endSilenceMs;
    timeline.silence(ms * micSampleRate ~/ 1000);
    for (var left = ms; left > 0; left -= 100) {
      sendSilence(Uint8List(math.min(100, left) * micSampleRate ~/ 1000 * 2));
    }
  }

  /// Sends the finish and closes once the server has, or after 2 s.
  @override
  Future<void> close() async {
    if (closed || _finishing) return;
    _finishing = true;
    sendFinish();
    await _gone.future.timeout(const Duration(seconds: 2), onTimeout: () {});
    _shut();
  }

  void _shut() {
    if (closed) return;
    closed = true;
    unawaited(_sub?.cancel());
    unawaited(_events.close());
    socket.close().ignore();
  }
}
