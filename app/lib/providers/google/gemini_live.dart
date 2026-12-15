import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import '../../config/keys.dart';
import '../../pipeline/language.dart';
import '../../pipeline/stages.dart';
import '../paired_live.dart';
import '../speech_to_speech.dart';
import '../transport.dart';

part 'gemini_timeline.dart';
part 'gemini_replies.dart';

const geminiLiveModel = 'gemini-4-live-translate';
const geminiStockVoice = 'Kore';
const geminiHost = 'generativelanguage.googleapis.com';
const locationRefusedMessage = 'Google does not serve the location this connection comes from. '
    'Switch to Qwen 3.8 in Settings > Models.';

/// One BidiGenerateContent connection translates to a single target language.
class GeminiLiveSocket implements LiveDirectionSocket {
  GeminiLiveSocket._(this._socket, this._secrets, this.sourceLang, this.bridge, this._microphone, this._from)
      : _frameStart = _from, _frameEnd = _from;

  final WireSocket _socket;
  final List<String> _secrets;
  final Lang sourceLang;
  final SpeechToSpeechBridge bridge;
  final _ready = Completer<void>();
  final _events = StreamController<RecognizerEvent>();
  StreamSubscription<Object?>? _sub;
  static const _idleTime = Duration(seconds: 2);
  static const _lateInputGrace = Duration(milliseconds: 450);
  static const _replyWait = Duration(seconds: 8);
  Timer? _idle, _inputIdle, _lateVoice, _lateTimer, _suffixIdle;
  late var _inTurn = _Turn(bridge.open());
  _Turn? _lateInput, _targetHearing;
  _SettledInput? _settledInput;
  ({int start, int end})? _unanswered;
  Timer? _dropping;
  final _outTurns = <_Turn>[];
  _Turn get _output => _outTurns.firstOrNull ?? _targetHearing ?? _inTurn;
  bool get _isIdle => _outTurns.isEmpty && _inTurn.heard.isEmpty && !_inTurn.hasOutput &&
      _lateInput == null && _targetHearing?.hasOutput != true &&
      !_microphone._hasUnfinishedSpeech(sourceLang, _from, _frameEnd);
  final GeminiMicTimeline _microphone;
  bool _listening = false;
  void Function()? _drained;
  void Function(GeminiLiveSocket)? _goAway;
  final int _from;
  int _frameStart, _frameEnd;
  @override
  bool closed = false;
  @override
  Stream<RecognizerEvent> get events => _events.stream;

  static Future<GeminiLiveSocket> connect(Keys keys, {required Lang sourceLang, required SpeechToSpeechBridge bridge,
      required int firstSample, required bool copyVoice, GeminiMicTimeline? microphone, SocketOpener? open,
      void Function(GeminiLiveSocket)? onGoAway, required void Function(LiveDirectionSocket) onOpening}) async {
    final apiKey = keys.geminiApiKey.trim();
    if (apiKey.isEmpty) throw const Refusal('Gemini 4 needs a Google AI Studio key.');
    final secrets = keys.secretValues;
    final url = Uri(scheme: 'wss', host: geminiHost,
        path: '/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent',
        queryParameters: {'key': apiKey});
    final WireSocket socket;
    try {
      socket = await openSocket(url, const {}, open: open);
    } catch (e) {
      throw _classify(e, secrets, code: e is WebSocketException ? e.httpStatusCode : null);
    }
    final conn = GeminiLiveSocket._(socket, secrets, sourceLang, bridge,
        microphone ?? GeminiMicTimeline(firstSample), firstSample);
    conn._goAway = onGoAway;
    onOpening(conn); // A stale dial is retired before it can send its old voice configuration.
    if (!conn.closed) {
      try {
        conn._begin(copyVoice);
      } catch (e) {
        conn.lost(_classify(e, secrets));
      }
    }
    await conn._ready.future.timeout(const Duration(seconds: 10), onTimeout: () {
      final error = ProviderError('Gemini did not send setupComplete within 10 seconds.');
      conn.lost(error);
      throw error;
    });
    return conn;
  }

  static final _denied = RegExp(r'\b(?:UNAUTHENTICATED|PERMISSION_DENIED|API_KEY_INVALID|RESOURCE_EXHAUSTED)\b|'
      r'API key (?:is )?not valid|billing|quota', caseSensitive: false);

  static Exception _classify(Object problem, List<String> secrets,
      {int? code, String status = '', bool close = false}) {
    final raw = '$problem';
    final safe = redactSecrets(raw, keys: secrets);
    if (raw.toLowerCase().contains('location is not supported')) {
      return Refusal(close ? '$locationRefusedMessage $safe' : locationRefusedMessage);
    }
    final error = ProviderError(safe, status: code,
        code: status.isEmpty ? null : redactSecrets(status, keys: secrets));
    if (problem is Refusal || code == 401 || code == 403 || _denied.hasMatch('$status $raw')) {
      return Refusal('$error');
    }
    return error;
  }

  void _begin(bool copyVoice) {
    _sub = _socket.messages.listen(_message, onError: (Object e) => lost(_classify(e, _secrets)), onDone: () {
      final detail = [_socket.closeCode, _socket.closeReason].nonNulls.join(' ');
      lost(_classify('Gemini connection closed $detail'.trim(), _secrets, close: true));
    });
    _send({'setup': {
      'model': 'models/$geminiLiveModel',
      'generationConfig': {
        'responseModalities': ['AUDIO'],
        if (!copyVoice) 'speechConfig': {'voiceConfig': {'prebuiltVoiceConfig': {'voiceName': geminiStockVoice}}},
        'translationConfig': {'targetLanguageCode': sourceLang == Lang.en ? 'zh-Hans' : 'en',
            'echoTargetLanguage': false},
      },
      'inputAudioTranscription': {'languageCodes': ['en', 'zh-Hans']},
      'outputAudioTranscription': {},
    }});
  }

  void _send(Map<String, Object?> packet) {
    if (closed) return;
    try {
      _socket.sendText(jsonEncode(packet));
    } catch (e) {
      lost(_classify(e, _secrets));
    }
  }

  void _sendAudio(Uint8List pcm) => _send({'realtimeInput': {'audio': {
    'mimeType': 'audio/pcm;rate=16000', 'data': base64Encode(pcm),
  }}});

  @override
  void send(MicFrame frame) {
    if (closed || !_listening || frame.pcm16.isEmpty) return;
    _frameStart = frame.firstSample;
    _frameEnd = frame.endSample;
    _microphone._observe(frame);
    if (_lateInput case final turn? when _microphone._lastVoicedEnd > turn.outputAtSample!) _finishLate();
    if (_targetHearing case final turn? when _microphone._lastVoicedEnd > turn.outputAtSample!) _finishTurn();
    _sendAudio(frame.pcm16);
  }

  @override
  void commit() {
    if (_listening) _send({'realtimeInput': {'audioStreamEnd': true}});
  }

  @override
  void sendFinish() => commit();

  @override
  void detachAndDrain(void Function() drained) {
    _microphone._separate(_frameEnd);
    _drained = drained;
    _finishInput(settled: true);
    if (_isIdle) Timer.run(() { if (!closed && _isIdle) drained(); });
    commit();
  }

  void _message(Object? raw) {
    if (closed) return;
    try {
      final text = raw is List<int> ? utf8.decode(raw) : raw;
      if (text is! String) return;
      final event = decodeObject(text);
      if (event == null) throw const FormatException();
      if (event.containsKey('error')) {
        final error = asMap(event['error']);
        final details = [asText(error?['message'] ?? event['error']), if (error?['details'] != null) error!['details']];
        final rawCode = error?['code'], code = asInt(rawCode);
        final status = asText(error?['status'] ?? (code == null ? rawCode : null));
        lost(_classify(details.join(' '), _secrets, code: code, status: status));
      } else if (event.containsKey('setupComplete')) {
        if (_listening) return;
        _listening = true;
        _sendAudio(Uint8List(32000)); // The primer has no position in the microphone recording.
        if (!_ready.isCompleted) _ready.complete();
      } else if (event.containsKey('goAway')) {
        _goAway?.call(this);
      } else if (asMap(event['serverContent']) case final content? when _listening) {
        _content(content);
      }
    } on FormatException {
      lost(ProviderError('Invalid Gemini response frame.'));
    }
  }

  static final _tag = RegExp(r'\[[A-Za-z][A-Za-z -]{0,40}>\s?');

  void _activity() {
    _idle?.cancel();
    if (_outTurns.isEmpty || _output.hasOutput) _idle = Timer(_idleTime, () => _finishTurn(idle: true));
  }

  void _locate(_Turn turn, {bool finished = false}) =>
      turn.locate(_microphone, sourceLang, _from, _frameStart, _frameEnd, finished: finished);

  void _waitForInput({bool hasWords = false}) {
    _lateTimer?.cancel();
    _lateTimer = Timer(hasWords ? _lateInputGrace : _idleTime, () => _finishLate(settled: true));
  }

  void _finishLate({bool settled = false}) {
    _lateTimer?.cancel();
    final turn = _lateInput;
    _lateInput = null;
    if (turn == null) return;
    if (turn.heard.trim().isNotEmpty) _publish(turn, settled: settled);
    _publishDeferred(turn);
    if (_isIdle) _drained?.call();
  }

  // On a slow connection a text-only turn's voice can still arrive in v1's 25-second window.
  // That channel is final. Keep orphan PCM (including half samples) out of the next reply.
  void _setLateVoiceWindow(Duration? window) {
    _lateVoice?.cancel();
    _lateVoice = window == null ? null : Timer(window, () => _lateVoice = null);
  }

  void _readOutput(Map<String, Object?> content) {
    if (asMap(content['outputTranscription']) case final output?) {
      _addText(asText(output['text']), finished: output['finished'] == true);
    }
    final parts = asMap(content['modelTurn'])?['parts'];
    if (parts is List<Object?>) {
      for (final part in parts.whereType<Map<String, Object?>>()) {
        final text = asText(part['text']);
        if (text.isNotEmpty) _addText(text);
        final data = asMap(part['inlineData'])?['data'];
        if (data is String && data.isNotEmpty) _addAudio(base64Decode(data));
      }
    }
  }

  void _addText(String fragment, {bool finished = false}) {
    if (fragment.isEmpty) return;
    _setLateVoiceWindow(null);
    final turn = _output;
    _replyStarting(turn);
    turn.translated = _Turn.append(turn.translated, fragment, finished);
    turn.channel.addText(turn.translated);
    _publishDeferred(turn);
    _activity();
  }

  void _addAudio(Uint8List bytes) {
    if (_lateVoice != null) {
      if (bytes.any((b) => b != 0)) _setLateVoiceWindow(_idleTime);
      return;
    }
    final turn = _output, pcm = turn.samples.take(bytes);
    if (!pcm.any((b) => b != 0)) {
      // Speech may begin in the half sample retained for the next packet.
      if (turn.hasOutput && ((!turn.hasSpeech && _outTurns.isNotEmpty) || (bytes.isNotEmpty && bytes.last != 0))) {
        _activity();
      }
      if (turn.hasSpeech) turn.pendingSilence = math.min(240000, turn.pendingSilence + pcm.length);
      return;
    }
    _replyStarting(turn);
    if (turn.pendingSilence > 0) turn.channel.addAudio(Uint8List(turn.pendingSilence));
    turn.pendingSilence = 0;
    turn.hasSpeech = true;
    turn.channel.addAudio(pcm);
    _activity();
  }

  void _publish(_Turn turn, {bool settled = false}) {
    final end = math.min(turn.end!, _frameEnd);
    final start = turn.start!.clamp(_from, end), heard = turn.heard.trim();
    _microphone._finish(turn, sourceLang);
    if (settled) {
      _clearSettled();
      _settledInput = _SettledInput(turn, turn.outputAtSample ?? _frameEnd, end);
    }
    final candidate = SocketCandidate(sourceLang, turn.channel, heard, startSample: start, endSample: end,
        label: turn.label, inputSettled: settled, hearingKey: settled ? turn.hearingKey : null,
        startsTurn: turn.startsTurn,
        repeatsPeerReply: turn.speech?.replyWords[sourceLang.other] == _Turn.fold(heard));
    if (!turn.channel.hasText && decideLanguage(heard, label: turn.label).verdict == Verdict.offPair) {
      turn.deferred = candidate;
    } else {
      _events.add(candidate);
    }
  }

  void _finishTurn({bool idle = false}) {
    _idle?.cancel();
    final turn = _output;
    if (_outTurns.isNotEmpty) {
      _outTurns.removeAt(0);
    } else if (_targetHearing != null) {
      _targetHearing = null;
    } else {
      _inputIdle?.cancel();
      _inputIdle = null;
      _inTurn = _Turn(bridge.open());
      if (turn.heard.trim().isNotEmpty) {
        _publish(turn, settled: true);
      } else if (!idle && turn.hasOutput) {
        _finishLate();
        _locate(turn);
        _microphone._finish(turn, sourceLang);
        _lateInput = turn..outputAtSample = _frameEnd;
        _waitForInput();
      }
    }
    _replyEnded(turn, idle: idle);
    turn.deadline?.cancel();
    _publishDeferred(turn);
    if (turn.translated.isNotEmpty) {
      _microphone._recordReply(turn, sourceLang);
      turn.channel.addText(turn.translated, whole: true);
    }
    turn.channel.close();
    if (_outTurns.isNotEmpty) {
      _activity();
    } else if (_inTurn.heard.isEmpty) {
      _setLateVoiceWindow(turn.hasOutput && !turn.hasSpeech ? const Duration(seconds: 25) : null);
      if (_drained != null && _isIdle) _drained?.call();
    }
  }

  @override
  void lost(Object reason) {
    if (closed) return;
    final Object error = switch (reason) {
      InputDirectionChanged() => reason,
      Refusal() => Refusal(redactSecrets(reason.text, keys: _secrets)),
      ProviderError() => ProviderError(redactSecrets(reason.message, keys: _secrets), status: reason.status,
          code: reason.code == null ? null : redactSecrets(reason.code!, keys: _secrets)),
      _ => ProviderError(redactSecrets('$reason', keys: _secrets)),
    };
    for (final turn in [_inTurn, ?_targetHearing, ..._outTurns]) { turn.channel.fail(error); }
    if (!_ready.isCompleted) {
      _ready.completeError(error);
    } else {
      _events.add(ConnectionClosed('$error', refusal: error is Refusal ? error : null));
    }
    _shut();
  }

  void _shut() {
    closed = true;
    _dropping?.cancel();
    for (final t in [_inTurn, ?_targetHearing, ..._outTurns]) { t.deadline?.cancel(); }
    _inputIdle?.cancel();
    _idle?.cancel();
    _lateVoice?.cancel();
    _lateTimer?.cancel();
    _clearSettled();
    _sub?.cancel().ignore();
    unawaited(_events.close());
    Future.sync(_socket.close).ignore();
  }

  @override
  Future<void> close() async {
    if (closed) return;
    _finishLate();
    while (_outTurns.isNotEmpty) { _finishTurn(idle: true); }
    _finishTurn(idle: true);
    _inTurn.channel.close();
    _shut();
  }
}
