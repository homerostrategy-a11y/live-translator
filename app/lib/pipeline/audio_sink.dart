import 'dart:typed_data';

import 'language.dart';
import 'stages.dart';

/// Where voice audio goes: one lane per voice language, each on its own ear (by default Chinese
/// on the left, English on the right). The native mixer implements this in `lib/audio`.
abstract class AudioSink {
  /// True if the sink accepted this mono PCM16 chunk at [voiceSampleRate] for [lane].
  bool push(Lang lane, Uint8List pcm16);

  /// The current sentence has no more audio: play out what is held, however short.
  void endSentence(Lang lane);

  /// Milliseconds the sink still has to play on [lane].
  int queuedMs(Lang lane);

  /// Drops what the sink holds on [lane], with a short fade.
  void clear(Lang lane);

  /// The output that is open: a number that changes with every output opened, 0 while there is
  /// none. Nothing is handed over while there is none, and what an earlier one held is gone.
  int get output;
}

/// A mixer with a hardware pre-roll and a selectable stereo layout.
abstract interface class SpeakerOutput implements AudioSink {
  /// Audio already playing or ready for the next output callback, excluding a short, held pre-roll.
  int soundingMs(Lang lane);
  void setSpeakerMode(bool enabled);
}

/// Milliseconds of mono PCM16 voice audio in [bytes].
int voiceMs(int bytes) => bytes * 1000 ~/ (voiceSampleRate * 2);
