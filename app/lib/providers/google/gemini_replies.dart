part of 'gemini_live.dart';

extension _ReplyDeadlines on GeminiLiveSocket {
  // Each hearing owns its deadline. Waiting behind another hearing must never restart those eight seconds.
  void _watchReply(_Turn turn) {
    turn.deadline?.cancel();
    turn.deadline = Timer(GeminiLiveSocket._replyWait, () {
      if (closed || turn.hasOutput || !_outTurns.contains(turn)) return;
      _unanswered = (start: turn.start!, end: turn.end!);
      if (identical(_output, turn)) {
        _finishTurn(idle: true);
      } else {
        // The earlier response is still streaming. Leave its idle deadline and output channel alone.
        _outTurns.remove(turn);
        _publishDeferred(turn);
        turn.channel.close();
      }
    });
  }

  // Hold an off-pair hearing until we know which socket actually has a translation to bind.
  void _publishDeferred(_Turn turn) {
    if (turn.deferred case final candidate?) {
      turn.deferred = null;
      _events.add(candidate);
    }
  }

  bool get _orphanWhileIdle {
    final missed = _unanswered;
    return missed != null && _outTurns.isEmpty && _inTurn.heard.isEmpty && !_inTurn.hasOutput &&
        _targetHearing == null && !_microphone._hasUnfinishedSpeech(sourceLang, missed.end, _frameEnd);
  }

  void _content(Map<String, Object?> content) {
    if (content['interrupted'] == true) _endResponse();
    if (asMap(content['inputTranscription']) case final input?) _transcribe(input);
    if (_dropping != null || _orphanWhileIdle) {
      if (content['outputTranscription'] != null || content['modelTurn'] != null) {
        if (_dropping == null) {
          final missed = _unanswered!;
          _events.add(RecognizerIgnored(startSample: missed.start, endSample: missed.end,
              reason: 'late_reply_dropped', lang: sourceLang));
        }
        // Drop the whole response, including PCM and turnComplete interleaved with a new input.
        _dropping?.cancel();
        _dropping = Timer(GeminiLiveSocket._idleTime, () => _dropping = null);
      }
    } else {
      _readOutput(content);
    }
    if (content['turnComplete'] == true) _endResponse();
  }

  void _endResponse() {
    if (_dropping != null || _orphanWhileIdle) {
      _dropping?.cancel();
      _dropping = null;
      _unanswered = null;
      return;
    }
    if (_outTurns.isEmpty && _targetHearing == null) _finishInput(settled: true);
    _finishTurn();
  }
}

class _Turn {
  _Turn(this.channel);
  final LiveTurnChannel channel;
  final hearingKey = Object();
  Timer? deadline;
  SocketCandidate? deferred;
  final samples = WholeSamples();
  String heard = '', translated = '';
  String? label;
  _VoicedStretch? speech;
  int? start, lastFrameEnd, outputAtSample, previousRevisionEnd;
  int pendingSilence = 0;
  bool hasSpeech = false, startsTurn = false, crossedPause = false;
  bool get hasOutput => translated.isNotEmpty || hasSpeech;
  Lang? get language => decideLanguage(heard, label: label).lang;
  int? get end => speech?.end ?? lastFrameEnd;

  void locate(GeminiMicTimeline microphone, Lang source, int from, int frameStart, int frameEnd,
      {required bool finished}) {
    if (start == null) {
      speech = microphone._claim(from, frameEnd, source, this);
      // With a known reply boundary use the new voiced onset. Otherwise retain the ordinary 160 ms pre-roll.
      start = math.max(from, (startsTurn ? speech?.voicedStart : speech?.start) ?? frameStart);
      // Speech arriving after a finished revision starts a separate card and keeps its own pre-roll.
      if (previousRevisionEnd != null && speech != null && speech!.voicedStart >= previousRevisionEnd!) {
        startsTurn = true;
      }
    } else {
      microphone._extend(this, source, frameEnd, finished: finished);
    }
    lastFrameEnd = frameEnd;
  }

  static final _separators = RegExp(r'[\s\p{P}]+', unicode: true);
  static String fold(String text) => text.toLowerCase().replaceAll(_separators, '');
  static bool cumulative(String prior, String fragment) => fold(fragment).startsWith(fold(prior));
  static String append(String prior, String fragment, bool finished) =>
      finished && cumulative(prior, fragment) ? fragment : prior + fragment;
}
