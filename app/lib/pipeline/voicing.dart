import 'dart:async';
import 'dart:typed_data';

import 'clock.dart';
import 'fallback.dart';
import 'language.dart';
import 'playback.dart';
import 'session.dart';
import 'stages.dart';
import 'translation.dart';
import 'turns.dart';
import 'usage.dart';

/// The voice of each sentence (speedup 3): clause by clause as its translation streams, with the
/// first-audio deadline and one retry of [VoiceStage], into the ear of the voice's language. A
/// retry reads the clauses again from the first.
class Voicing {
  Voicing(this.call, this.voice, this.playback, this.meter, this.clock, this.deadline);

  final Session call;
  final Voice voice;
  final PlaybackQueue playback;
  final UsageMeter meter;
  final Clock clock;

  /// From the voice request to its first audio.
  final Duration deadline;
  final Map<String, VoiceStage> _runs = {};
  final _cancelAudio = <String, void Function()>{};

  /// Voice requests in flight.
  int get length => _runs.length;

  void speak(Sentence s, ClauseFeed feed, {bool fallback = false}) {
    if (voice.isSilent || _runs.containsKey(s.id)) return;
    final recognizer = call.recognizer;
    final FallbackRenderer? renderer = fallback && recognizer is FallbackRenderer
        ? recognizer as FallbackRenderer : null;
    final pcm = BytesBuilder(copy: false);
    Stream<Uint8List> open() => renderer != null ? _speakClauses(s, feed, renderer) : _clauseAudio(s, feed);
    final run = _runs[s.id] = VoiceStage(open, deadline, clock, onChunk: (chunk) {
      if (pcm.length < 60 * voiceSampleRate * 2) pcm.add(chunk);
      playback.add(s.id, chunk);
    }, onAttempt: (attempt, outcome, ms, error) {
      if (outcome == 'timeout') _cancelAudio[s.id]?.call();
      if (outcome == 'ok') s.state = SentenceState.speaking;
      call.trace('voice_request', {
        'id': s.id,
        'attempt': attempt,
        'chars': feed.chars,
        'outcome': outcome,
        if (outcome == 'ok') 'first_audio_ms': ms else 'ms': ms,
        if (error != null) 'error': redactSecrets('$error'),
      });
    }, waitLimit: Duration(milliseconds: playback.maxUnplayedMs),
        maxAttempts: renderer == null && (s.boundTurn != null || voice is BoundTurnVoice) ? 1 : 2);
    unawaited(run.result.then((outcome) {
      if (!identical(_runs[s.id], run)) return; // a retired live voice never ends its replacement
      _runs.remove(s.id);
      if (outcome == 'cancelled' || !call.running || s.state.isFinal) return;
      if (outcome == 'ok' || outcome == 'broken') {
        final bytes = pcm.takeBytes();
        call.journal.append({
          'type': 'sentence_update',
          'id': s.id,
          'voice_ms': voiceMs(bytes.length),
          'voice_wav': ?call.journal.saveWav('${s.id}_voice', bytes, voiceSampleRate),
          if (outcome == 'broken') 'voice_broken': true,
        });
        playback.end(s.id);
      } else {
        playback.cancel(s.id);
        call.finish(s, SentenceState.textOnly, 'voice_$outcome');
      }
    }));
  }

  Stream<Uint8List> _clauseAudio(Sentence s, ClauseFeed feed) {
    final v = voice;
    final audio = s.boundTurn?.audio ?? (v is BoundTurnVoice ? v.speakTurn(s.heard, s.lang) : null);
    if (audio == null) return _speakClauses(s, feed);
    var bytes = 0;
    return audio.transform(StreamTransformer.fromHandlers(
      handleData: (chunk, out) { bytes += chunk.length; out.add(chunk); },
      handleError: (error, stack, out) { call.refused(error); out.addError(error, stack); },
      handleDone: (out) {
        if (bytes == 0) out.addError(StateError('no audio for turn'));
        out.close();
      },
    ));
  }

  // Cancelling an async* generator cannot interrupt an await for a silent provider. Release the source
  // on timeout or Stop and wake the loop, even if no more chunks arrive.
  Stream<Uint8List> _interruptible(String id, Stream<Uint8List> source) => Stream.multi((out) {
    final sub = source.listen(out.addSync, onError: out.addErrorSync, onDone: out.closeSync);
    void cancel() {
      if (_cancelAudio[id] != cancel) return;
      _cancelAudio.remove(id);
      sub.cancel().ignore();
      if (out.hasListener) unawaited(out.close());
    }
    _cancelAudio[id] = cancel;
    out.onPause = sub.pause;
    out.onResume = sub.resume;
    out.onCancel = cancel;
  });

  Stream<Uint8List> _speakClauses(Sentence s, ClauseFeed feed, [FallbackRenderer? renderer]) async* {
    await for (final clause in feed.read()) {
      if (!call.running || s.state.isFinal || s.voiceEnded != null) return;
      final Stream<Uint8List> audio;
      if (renderer != null) {
        final stock = renderer.speakFallback(clause, s.lang.other);
        if (stock == null) {
          playback.cancel(s.id);
          call.finish(s, SentenceState.textOnly, 'no_audio');
          return;
        }
        meter.fallbackVoice(s.usage, clause);
        audio = _interruptible(s.id, stock);
      } else {
        meter.voice(s.usage, clause);
        audio = _interruptible(s.id, voice.speak(clause, s.lang.other));
      }
      var bytes = 0; // a clause that gives no audio fails: a retry before the first audio, `broken` after it
      try {
        await for (final chunk in audio) {
          bytes += chunk.length;
          yield chunk;
        }
      } catch (e) {
        call.refused(e);
        rethrow;
      }
      if (bytes == 0) throw StateError('no audio for a clause');
    }
  }

  /// Ends the voice of sentence [id]: it left its ear.
  void cancel(String id) {
    _runs.remove(id)?.cancel();
    _cancelAudio[id]?.call();
  }

  /// Stop: every voice in flight ends.
  void cancelAll() {
    for (final id in _runs.keys.toList()) { cancel(id); }
  }
}
