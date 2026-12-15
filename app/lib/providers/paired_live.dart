import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';

import '../config/settings.dart';
import '../pipeline/audio_ring.dart';
import '../pipeline/language.dart';
import '../pipeline/stages.dart';
import '../pipeline/translation.dart';
import 'speech_to_speech.dart';
import 'transport.dart';

export '../pipeline/audio_ring.dart' show hasVoicedAudio;

part 'paired_arbitration.dart';

/// One target language on a live socket, including cancellation while its handshake is still pending.
abstract interface class LiveDirectionSocket implements RecognizerConnection {
  bool get closed;
  void detachAndDrain(void Function() drained);
  void sendFinish();
  void lost(Object reason);
}

/// A socket reports what it heard. Its parent pair owns the decision and the reply.
class SocketCandidate extends FinalSentence {
  SocketCandidate(Lang sourceLang, this.channel, super.text, {required super.startSample, required super.endSample,
      super.label, this.inputSettled = false, this.hearingKey, this.repeatsPeerReply = false, this.startsTurn = false})
      : super(socketLang: sourceLang);
  Lang get sourceLang => socketLang!;
  final LiveTurnChannel channel;
  final bool inputSettled;
  final bool startsTurn;
  final Object? hearingKey;
  /// The mic timeline matched this hearing to the peer's translated words on the same recorded speech.
  final bool repeatsPeerReply;
}

abstract class PairedLiveSet implements SpeechToSpeechRecognizer, RetiringConnections {
  PairedLiveSet(this._policy, this._direction);
  VoicePolicy _policy;
  DirectionFilter _direction;
  VoicePolicy get policy => _policy;
  DirectionFilter get direction => _direction;
  Iterable<Lang> get activeDirections => Lang.values.where(direction.allows);
  bool get supportsRehear => false;
  bool get bindsOffPair => false;
  final bridge = SpeechToSpeechBridge();
  _Pair? _pair;
  bool _closed = false;

  Iterable<LiveDirectionSocket> get directionSockets {
    final pair = _pair;
    return pair == null || pair._stopping || pair._closing != null ? const [] :
        pair._active.values.map((d) => d.socket).nonNulls;
  }
  Recognizer get recognizer => this;
  Translator get translator => bridge;
  BoundTurnVoice get voice => bridge;
  @override
  final speedups = const Speedups(earlyTranslation: false, voiceFromFirstClause: true);

  Map<String, Object?> get setup;
  Object voiceMode(Lang source, VoicePolicy policy, DirectionFilter direction);
  Set<Lang> voiceConsents(Lang source);
  void beginPair(int firstSample) {}
  Future<void> openDirection(Lang source, int firstSample, void Function(LiveDirectionSocket) attach);

  Set<Lang> updateVoicePolicy(VoicePolicy next, DirectionFilter direction) {
    final previous = _direction;
    final revoked = {for (final lang in Lang.values) if (_policy.shouldClone(lang) && !next.shouldClone(lang)) lang};
    final changed = {for (final lang in Lang.values)
      if (previous.allows(lang) != direction.allows(lang) || (direction.allows(lang) &&
          voiceMode(lang, _policy, previous) != voiceMode(lang, next, direction))) lang};
    _policy = next;
    _direction = direction;
    final pair = _pair;
    if (pair == null || pair._stopping || pair._ended || pair._closing != null) return changed;
    if (revoked.isNotEmpty) changed.addAll(pair.revoke(revoked));
    for (final lang in Lang.values) {
      final old = pair._active[lang]?.consents, consents = voiceConsents(lang);
      if (old != null && (old.length != consents.length || !old.containsAll(consents))) changed.add(lang);
      if (changed.contains(lang)) pair.replace(lang, previous);
    }
    pair._checkReady();
    return changed;
  }

  void handoverDirection(Lang source, LiveDirectionSocket socket) {
    final pair = _pair;
    if (pair != null && identical(pair._active[source]?.socket, socket)) pair.replace(source, direction);
  }

  @override
  Future<void>? drainRetiring() => _pair?.beginStop();
  @override
  void stopDraining() { _pair?.close().ignore(); }

  @override
  Future<RecognizerConnection> connect({required int firstSample}) async {
    final old = _pair;
    if (old != null) await old.close();
    if (_closed) throw StateError('Live stages closed');
    if (_pair != null) throw StateError('Another live connection is already opening');
    final pair = _pair = _Pair(this);
    await pair.start(firstSample);
    return pair;
  }

  void _retire(_Pair pair, [Object? error]) {
    if (!identical(pair, _pair)) return;
    _pair = null;
    bridge.closeAll(error);
  }

  void closeResources() {}
  Future<void> close() {
    if (!_closed) { _closed = true; closeResources(); }
    return _pair?.close() ?? Future.value();
  }
}

class _Direction {
  _Direction(this.lang, this.from, this.consents, this.onEmpty);
  final Lang lang;
  final int from;
  int? cutoff;
  final Set<Lang> consents;
  final void Function() onEmpty;
  LiveDirectionSocket? socket;
  AudioRing? buffer;
  Timer? deadline;
  bool ready = false;
  bool speechPastCutoff = false;
  int? partialStart;
  DirectionFilter? beforeHandover;

  final _pendingFrames = Queue<MicFrame>();
  final _afterFrames = Queue<({int count, void Function() action})>();
  static const _paceInterval = Duration(milliseconds: 15);
  Timer? _paceTimer;
  int _burstFrames = 0, _dequeued = 0;
  late int _sentEnd = from;

  int get sentEnd {
    if (socket case final SentCursorConnection cursor) return cursor.lastSentSample ?? _sentEnd;
    return _sentEnd;
  }

  void _deliver(MicFrame frame) {
    socket!.send(frame);
    _sentEnd = frame.endSample;
  }

  void send(MicFrame frame) {
    if (_burstFrames == 4) {
      _pendingFrames.addLast(frame);
      return;
    }
    _burstFrames++;
    _paceTimer?.cancel();
    _paceTimer = Timer(_paceInterval, _pace);
    _deliver(frame);
  }

  void _pace() {
    if (_pendingFrames.isEmpty) {
      _paceTimer = null;
      _burstFrames = 0;
      return;
    }
    _paceTimer = Timer(_paceInterval, _pace);
    _deliver(_pendingFrames.removeFirst());
    _dequeued++;
    while (_afterFrames.isNotEmpty && _afterFrames.first.count == _dequeued) {
      _afterFrames.removeFirst().action();
    }
    if (_pendingFrames.isEmpty) onEmpty();
  }

  /// A commit or handover belongs after the audio captured so far, before any newer frames.
  void afterPending(void Function() action) {
    if (_pendingFrames.isEmpty) {
      action();
      return;
    }
    _afterFrames.addLast((count: _dequeued + _pendingFrames.length, action: action));
  }

  void clearAudio() {
    _paceTimer?.cancel();
    _paceTimer = null;
    _pendingFrames.clear();
    _afterFrames.clear();
    buffer = null;
  }
}

class _Pair implements InterleavedRecognizerConnection, SentCursorConnection {
  _Pair(this.owner);
  final PairedLiveSet owner;
  final _active = <Lang, _Direction>{};
  final _draining = <_Direction>{};
  final _claims = <_Claim>[];
  final _events = StreamController<RecognizerEvent>(sync: true);
  final _ready = Completer<void>();
  Completer<void>? _drain;
  Future<void>? _closing;
  bool _ended = false, _stopping = false;
  int _nextSample = 0;

  @override
  int get lastSentSample => _active.values.fold(_nextSample, (end, d) => math.min(end, d.sentEnd));

  @override
  Stream<RecognizerEvent> get events => _events.stream;

  Future<void> start(int firstSample) {
    owner.beginPair(_nextSample = firstSample);
    for (final lang in owner.activeDirections) { _open(lang); }
    return _ready.future;
  }

  void _checkReady() {
    if (!_ready.isCompleted && _active.isNotEmpty && _active.values.every((d) => d.ready)) _ready.complete();
  }

  void _open(Lang lang) {
    final from = _nextSample;
    final slot = _active[lang] = _Direction(lang, from, owner.voiceConsents(lang), _checkDrain);
    bool current() => !_ended && _closing == null && identical(_active[lang], slot);
    unawaited(owner.openDirection(lang, from, (socket) {
      if (!current()) { socket.lost(StateError('Live connection closed during setup')); return; }
      slot.socket = socket;
      socket.events.listen((e) {
        if (_ended || (!identical(_active[lang], slot) && !_draining.contains(slot))) {
          if (e is SocketCandidate) _discard(e, 'retired_direction');
          return;
        }
        if (e is ConnectionClosed) {
          if (_draining.contains(slot)) {
            _retire(slot);
          } else {
            _lost(e.refusal ?? ProviderError(e.reason), skipReplay: e.skipReplay);
          }
        } else if (e is SocketCandidate) {
          _consider(e, slot);
          if (slot.partialStart == e.startSample) slot.partialStart = null;
        } else if (e is TranscriptRevision) {
          _revise(e, slot);
        } else if (e is PartialText) {
          slot.partialStart = e.startSample;
          _events.add(e is SpeechIndicator ? e : PartialText(e.text, startSample: e.startSample,
              label: e.label, socketLang: lang));
        } else {
          if (e is RecognizerIgnored && slot.partialStart == e.startSample) slot.partialStart = null;
          _events.add(e);
        }
      });
    }).then((_) {
      if (!current()) return;
      slot.ready = true;
      for (final frame in slot.buffer?.liveFramesFrom(from) ?? const <MicFrame>[]) { slot.send(frame); }
      slot.buffer = null;
      _checkReady();
    }, onError: (Object error) { if (current()) _lost(error); }));
  }

  void replace(Lang lang, DirectionFilter previous) {
    if (_ended || _stopping || _closing != null) return;
    final old = _active.remove(lang);
    if (old != null) {
      final socket = old.socket;
      if (socket != null && old.ready) {
        _draining.add(old);
        old.beforeHandover = previous;
        old.cutoff = _nextSample;
        old.deadline = Timer(const Duration(seconds: 6), () => _retire(old));
        old.afterPending(() => socket.detachAndDrain(() {
          // Let queued candidate events reach the pair. A hearing on the other socket can still need this peer.
          Timer.run(() {
            final needed = _claims.any((c) {
              final pin = c.pins?[lang];
              return c.peerSlot == old || (pin != null && pin.slot == old && !pin._arrived.isCompleted);
            });
            if (!needed) _retire(old);
          });
        }));
      } else {
        old.clearAudio();
        socket?.lost(StateError('Voice settings changed during setup'));
      }
    }
    if (owner.direction.allows(lang)) _open(lang);
  }

  void _retire(_Direction old, [Object? error]) {
    if (!_draining.remove(old)) return;
    old.deadline?.cancel();
    old.clearAudio();
    old.socket?.lost(error ?? StateError('Live handover ended'));
    _checkDrain();
  }

  bool get _hasPendingDrain => _draining.isNotEmpty || _claims.any((c) => c.pending != null) ||
      _active.values.any((d) => d._pendingFrames.isNotEmpty);

  Future<void>? beginStop() {
    _stopping = true;
    if (!_hasPendingDrain) return null;
    return (_drain ??= Completer<void>()).future;
  }

  void _checkDrain() {
    if (_drain?.isCompleted == false && !_hasPendingDrain) {
      _drain!.complete();
    }
  }

  Set<Lang> revoke(Set<Lang> revoked) {
    bool affected(_Direction slot) => slot.consents.any(revoked.contains);
    final error = StateError('Voice permission revoked');
    final cut = {for (final e in _active.entries) if (affected(e.value)) e.key};
    for (final lang in cut) {
      final slot = _active.remove(lang)!;
      slot.clearAudio();
      slot.socket?.lost(error);
    }
    for (final old in _draining.where(affected).toList()) { _retire(old, error); }
    for (final claim in _claims.toList()) {
      claim.revoke(affected);
      if (claim.pending case final p?) {
        if (affected(p.slot)) {
          _release(claim, 'voice_consent_revoked');
          _claims.remove(claim);
        }
      }
    }
    _checkDrain();
    return cut;
  }

  void _clearClaims() {
    for (final c in _claims) { _release(c, 'connection_closed'); }
    _claims.clear();
    _checkDrain();
  }

  void _lost(Object error, {bool skipReplay = false}) {
    if (_ended) return;
    _ended = true;
    for (final d in _active.values) { d.clearAudio(); }
    _clearClaims();
    if (!_ready.isCompleted) {
      _ready.completeError(error);
    } else if (_closing == null) {
      _events.add(ConnectionClosed('$error', refusal: error is Refusal ? error : null, skipReplay: skipReplay));
    }
    for (final old in _draining.toList()) { _retire(old, error); }
    for (final d in _active.values) {
      final socket = d.socket;
      if (socket != null && !socket.closed) { socket.sendFinish(); socket.lost(error); }
    }
    owner._retire(this, error);
    unawaited(_events.close());
  }

  @override
  void send(MicFrame frame) {
    if (_ended || _closing != null) return;
    _nextSample = frame.endSample;
    for (final old in _draining) {
      if (old.cutoff == frame.firstSample && !owner.direction.allows(old.lang)) {
        old.speechPastCutoff = hasVoicedAudio(frame);
      }
    }
    for (final d in _active.values) {
      if (d.ready) { d.send(frame); } else { (d.buffer ??= AudioRing(seconds: 10)).add(frame); }
    }
  }

  @override
  void commit() {
    if (_ended || _closing != null) return;
    for (final d in _active.values) {
      if (!d.ready) continue;
      final socket = d.socket!;
      d.afterPending(_stopping ? () => socket.detachAndDrain(_checkDrain) : socket.commit);
    }
  }

  @override
  Future<void> close() => _closing ??= _finish();

  Future<void> _finish() async {
    if (_ended) return;
    for (final d in _active.values) { d.clearAudio(); }
    _clearClaims();
    for (final old in _draining.toList()) { _retire(old); }
    if (!_ready.isCompleted) { _lost(StateError('Live connection closed during setup')); return; }
    for (final d in _active.values.where((d) => !d.ready)) { d.socket?.lost(StateError('Session stopped')); }
    await Future.wait([for (final d in _active.values) if (d.ready) d.socket!.close()]);
    if (_ended) return;
    _ended = true;
    _clearClaims();
    owner._retire(this);
    unawaited(_events.close());
  }
}
