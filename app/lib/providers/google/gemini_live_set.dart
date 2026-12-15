import 'dart:typed_data';

import '../../config/keys.dart';
import '../../config/settings.dart';
import '../../pipeline/language.dart';
import '../../pipeline/stages.dart';
import '../../pipeline/usage.dart';
import '../paired_live.dart';
import '../transport.dart';
import 'gemini_live.dart';

class GeminiLiveSet extends PairedLiveSet {
  GeminiLiveSet(this.keys, {VoicePolicy voicePolicy = const VoicePolicy(),
      DirectionFilter directionFilter = DirectionFilter.both, this._open}) : super(voicePolicy, directionFilter);

  final Keys keys;
  final SocketOpener? _open;
  GeminiMicTimeline? _microphone;
  @override
  final deadlines = const Deadlines(translate: Duration(seconds: 8), firstAudio: Duration(seconds: 8));

  // Google has no fixed CNY price in the profile. Record the model without estimating a charge.
  static const _model = ModelPrice(geminiLiveModel);
  final prices = const StagePrices(recognizer: _model, translator: _model, voice: _model);
  @override
  Map<String, Object?> get setup => {'engine': EngineChoice.gemini4Live.id, 'model': geminiLiveModel,
      'endpoint_host': geminiHost, 'stock_voice': geminiStockVoice,
      'clone_self': _copies(Lang.en), 'clone_other': _copies(Lang.zh)};

  @override
  bool voiceMode(Lang source, VoicePolicy policy, DirectionFilter direction) =>
      policy.copiesGeminiVoice(source, direction);
  bool _copies(Lang source) => voiceMode(source, policy, direction);

  @override
  Set<Lang> voiceConsents(Lang source) => _copies(source) ? const {Lang.en, Lang.zh} : const {};

  @override
  void beginPair(int firstSample) => _microphone = GeminiMicTimeline(firstSample);

  @override
  Future<void> openDirection(Lang source, int firstSample, void Function(LiveDirectionSocket) attach) =>
      GeminiLiveSocket.connect(keys, sourceLang: source, bridge: bridge, firstSample: firstSample,
          microphone: _microphone, copyVoice: _copies(source), open: _open, onOpening: attach,
          onGoAway: (s) => handoverDirection(source, s));

  // The source socket fixes the destination even when the input label is outside EN/ZH.
  @override
  bool get bindsOffPair => true;

  @override
  Future<String> rehear(Uint8List pcm16, {required Lang pinned}) async => '';
}
