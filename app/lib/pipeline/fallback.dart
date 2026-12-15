import 'dart:typed_data';

import 'language.dart';
import 'stages.dart';

abstract interface class AutoRehearer implements CancellableRehearer {
  Future<String> rehearAuto(Uint8List pcm16, {Future<void>? cancelled});
}

/// A live recognizer can render corrected or split input which has no usable live reply.
abstract interface class FallbackRenderer {
  Stream<TranslationUpdate> translateFallback(TranslationRequest request, {String? sourceLangOverride});

  /// Stock voice only, 24 kHz mono PCM16. A text-only renderer returns null.
  Stream<Uint8List>? speakFallback(String clause, Lang lang);
  Future<void> closeFallback();
}
