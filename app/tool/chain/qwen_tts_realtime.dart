import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/pipeline/usage.dart';
import 'package:live_translator_2/providers/transport.dart';
import 'package:live_translator_2/providers/alibaba/alibaba.dart';

/// Voice: qwen3-tts-flash-realtime on warm WebSockets, one line per output language (Ethan speaks
/// Chinese, Cherry English), opened at Start and kept between sentences (speedup 4). A line is in
/// commit mode: each clause is appended and committed, and its 24 kHz PCM streams back until
/// `response.done`. A line speaks one clause at a time, in order. A clause cancelled while it is
/// being answered closes its line; a line that closed opens again for the next clause. A clause
/// cancelled before it was sent leaves its line, opening or open, to the next. Every clause that waits on a line
/// that is opening is told so ([lineOpening]), and each is told when it is sent ([clauseSent]).
class QwenTtsRealtime implements Voice, WarmStage {
  QwenTtsRealtime(this.endpoint, {SocketOpener? open}) : _open = open ?? openSocket;

  static const ModelPrice price = ModelPrice('qwen3-tts-flash-realtime', perTenThousandChars: 1);

  final AlibabaEndpoint endpoint;
  final SocketOpener _open;

  /// A clause with no audio event for this long has failed, and its line is closed.
  static const Duration stallAfter = Duration(seconds: 10);
  final Map<Lang, _Line> _lines = {};

  /// Lines opened so far.
  int opens = 0;

  _Line _line(Lang lang) => _lines.putIfAbsent(lang, () => _Line(this, lang));

  @override
  Future<void> warmUp() async {
    await Future.wait([for (final lang in Lang.values) _line(lang).socket()]);
  }

  @override
  Future<void> close() async {
    for (final line in _lines.values) {
      line.shut();
    }
    _lines.clear();
  }

  @override
  Stream<Uint8List> speak(String text, Lang lang) => _line(lang).speak(text);
}

class _Clause {
  _Clause(this.text);

  final String text;
  late final StreamController<Uint8List> out;
  final WholeSamples samples = WholeSamples();
  Timer? stall;
  bool started = false;
  bool ended = false;
}

/// The clauses of one output language and the socket that speaks them.
class _Line {
  _Line(this.owner, this.lang);

  final QwenTtsRealtime owner;
  final Lang lang;
  final List<_Clause> _queue = [];
  Future<_Socket>? _socket;
  _Socket? _live;
  _Clause? _active;
  bool _closed = false;
  bool _opening = false; // a line is being opened and set up

  Future<_Socket> socket() {
    final f = _socket ??= _connect();
    unawaited(f.then((_) {}, onError: (Object _) {
      if (identical(_socket, f)) _socket = null;
    }));
    return f;
  }

  Future<_Socket> _connect() {
    _opening = true; // those queued behind the clause that opens the line wait on the opening too
    for (final c in _queue) {
      c.out.add(lineOpening);
    }
    return _setUp().whenComplete(() => _opening = false);
  }

  Future<_Socket> _setUp() async {
    owner.opens++;
    final WireSocket ws;
    try {
      ws = await owner._open(owner.endpoint.wss('/api-ws/v1/realtime', model: QwenTtsRealtime.price.model),
          owner.endpoint.headers());
    } catch (e) {
      throw ProviderError(owner.endpoint.redact(e));
    }
    if (_closed) ws.close().ignore();
    if (_closed) throw ProviderError('the voice was closed');
    final s = _live = _Socket(this, ws); // so that shut() reaches it while it is set up
    await s.configure();
    return s;
  }

  Stream<Uint8List> speak(String text) {
    final clause = _Clause(text);
    clause.out = StreamController<Uint8List>(onListen: () {
      _queue.add(clause);
      if (_opening) clause.out.add(lineOpening); // it joins while its line opens: it waits on the opening too
      _pump();
    }, onCancel: () => finish(clause, cancelled: true));
    return clause.out.stream;
  }

  void _pump() {
    if (_active != null || _queue.isEmpty) return;
    final clause = _active = _queue.removeAt(0);
    clause.out.add(lineOpening); // its try waits for the line, then has its 2 s from the send ([start])
    unawaited(socket().then((s) {
      if (clause.ended) return;
      if (s.dead) {
        finish(clause, error: ProviderError('the voice line closed'));
      } else {
        s.start(clause);
      }
    }, onError: (Object e) {
      finish(clause, error: e);
    }));
  }

  /// [clause] is over: answered, failed or cancelled. The next one starts.
  void finish(_Clause clause, {Object? error, bool cancelled = false}) {
    if (clause.ended) return;
    clause.ended = true;
    clause.stall?.cancel();
    if (!cancelled) {
      if (error != null) clause.out.addError(error);
      unawaited(clause.out.close());
    }
    _queue.remove(clause);
    if (!identical(_active, clause)) return;
    _active = null;
    if (cancelled && clause.started) _drop(); // the server is still answering it
    _pump();
  }

  void _drop() {
    final s = _live;
    _live = null;
    _socket = null;
    s?.shut();
  }

  /// The service is answering the clause ahead: those waiting behind it are told (an empty chunk),
  /// so that their wait for the line is not taken for the service's silence.
  void working() {
    for (final c in _queue) {
      c.out.add(Uint8List(0));
    }
  }

  /// The socket closed or failed; the clause it was answering fails with it.
  void died(_Socket s, Exception error) {
    if (identical(_live, s)) {
      _live = null;
      _socket = null;
    }
    final c = s.clause;
    if (c != null) finish(c, error: error);
  }

  void shut() {
    _closed = true;
    for (final c in [..._queue, ?_active]) {
      finish(c, error: ProviderError('the voice was closed'));
    }
    _live?.shut(finish: true);
    _live = null;
    _socket = null;
  }
}

class _Socket {
  _Socket(this.line, this.ws);

  final _Line line;
  final WireSocket ws;
  final Completer<void> _ready = Completer<void>();
  StreamSubscription<Object?>? _sub;
  _Clause? clause;
  int _seq = 0;
  bool dead = false;

  AlibabaEndpoint get _endpoint => line.owner.endpoint;

  void _send(String type, [Map<String, Object?> fields = const {}]) {
    if (dead) return;
    try {
      ws.sendText(jsonEncode({'event_id': 'ev_${++_seq}', 'type': type, ...fields}));
    } catch (e) {
      _gone('$e');
    }
  }

  Future<void> configure() async {
    _sub = ws.messages.listen(_onMessage, onError: (Object e) => _gone('$e'), onDone: () {
      final why = [ws.closeCode, ws.closeReason].whereType<Object>().join(' ').trim();
      _gone(why.isEmpty ? 'closed by the server' : 'closed by the server: $why');
    });
    _send('session.update', {
      'session': {
        'voice': voiceFor(line.lang),
        'mode': 'commit',
        'language_type': languageType(line.lang),
        'response_format': 'pcm',
        'sample_rate': voiceSampleRate,
      },
    });
    try {
      await _ready.future.timeout(const Duration(seconds: 10));
    } catch (e) {
      shut();
      throw e is ProviderError || e is Refusal ? e : ProviderError('no answer to the voice settings');
    }
  }

  void start(_Clause c) {
    clause = c;
    c.started = true;
    _watch(c);
    _send('input_text_buffer.append', {'text': c.text});
    _send('input_text_buffer.commit');
    if (!c.out.isClosed) c.out.add(clauseSent); // sent: the wait for its first audio starts now
  }

  void _watch(_Clause c) {
    c.stall?.cancel();
    c.stall = Timer(QwenTtsRealtime.stallAfter, () => _gone('the voice stalled'));
  }

  void _onMessage(Object? message) {
    if (dead || message is! String) return;
    final e = decodeObject(message);
    if (e == null) return;
    final c = clause;
    if (c != null) line.working();
    switch (asText(e['type'] ?? (e['code'] != null ? 'error' : null))) { // a refusal comes bare: code, message
      case 'session.updated':
        if (!_ready.isCompleted) _ready.complete();
      case 'error':
        final err = asMap(e['error']) ?? e, code = asText(err['code']), message = asText(err['message']);
        _gone(_endpoint.refusal(code, message) ?? 'error $code: $message');
      case 'response.audio.delta':
        if (c == null || c.ended) return;
        _watch(c);
        final pcm = c.samples.take(base64Decode(asText(e['delta'])));
        if (pcm.isNotEmpty) c.out.add(pcm);
      case 'response.done':
        clause = null;
        final r = asMap(e['response']); // its ids stay here (rule 2): only the status details go out
        final why = asText(r?['status']) == 'failed' ? 'the voice failed: ${r?['status_details'] ?? ''}' : null;
        if (c != null) line.finish(c, error: why == null ? null : ProviderError(_endpoint.redact(why)));
    }
  }

  void _gone(Object reason) {
    if (dead) return;
    final error = reason is Refusal ? reason : ProviderError(_endpoint.redact(reason));
    if (!_ready.isCompleted) _ready.completeError(error);
    shut();
    line.died(this, error);
  }

  /// [finish]: asks the server to end the session first (it answers what is pending and closes).
  void shut({bool finish = false}) {
    if (dead) return;
    if (finish) _send('session.finish');
    dead = true;
    if (!_ready.isCompleted) _ready.completeError(ProviderError('the voice was closed'));
    clause?.stall?.cancel();
    unawaited(_sub?.cancel());
    ws.close().ignore();
  }
}
