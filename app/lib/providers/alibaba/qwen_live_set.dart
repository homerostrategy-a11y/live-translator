import 'dart:typed_data';

import '../../config/settings.dart';
import '../../pipeline/fallback.dart';
import '../../pipeline/language.dart';
import '../../pipeline/stages.dart';
import '../../pipeline/usage.dart';
import '../paired_live.dart';
import '../transport.dart';
import 'alibaba.dart';
import 'qwen_asr_flash.dart';
import 'qwen_fallback.dart';
import 'qwen_live.dart';

class QwenLiveSet extends PairedLiveSet implements ReportsRealtimeUsage, AutoRehearer, FallbackRenderer {
  QwenLiveSet(this.endpoint, {Map<String, String> glossary = const {}, this.model = qwenLiveModel,
      String stockVoice = qwenStockVoice,
      VoicePolicy? voicePolicy, DirectionFilter directionFilter = DirectionFilter.both,
      this.silenceMs = 550, WireHttp? http, this._open})
      : _glossary = Map.unmodifiable(glossary), _http = http ?? IoHttp(),
        super(voicePolicy ?? VoicePolicy(stockVoice: stockVoice), directionFilter) {
    secretTexts.add(endpoint.workspaceId);
  }

  final AlibabaEndpoint endpoint;
  Map<String, String> _glossary;
  Map<String, String> get glossary => _glossary;
  final String model;
  String get stockVoice => qwenStockVoiceName(policy.stockVoice);
  QwenVoice _voiceFor(Lang source) => voiceMode(source, policy, direction);
  @override
  bool get supportsRehear => true;

  @override
  QwenVoice voiceMode(Lang source, VoicePolicy policy, DirectionFilter direction) => policy.forQwen(source, direction);

  /// Whose permission this response uses, including both speakers for live Mandarin on the shared mic.
  @override
  Set<Lang> voiceConsents(Lang source) {
    if (!direction.allows(source) || _voiceFor(source).frequency == null) return const {};
    if (source == Lang.en) return const {Lang.en};
    return direction == DirectionFilter.both ? const {Lang.en, Lang.zh} : const {Lang.zh};
  }

  final int silenceMs;
  final SocketOpener? _open;
  final WireHttp _http;
  late final _rehearer = QwenAsrFlash(endpoint, _http);
  late final _fallback = QwenFallbackRenderer(endpoint, _http, open: _open);
  @override
  final deadlines = const Deadlines(translate: Duration(seconds: 6), firstAudio: Duration(seconds: 6),
      rehear: Duration(milliseconds: 3000));

  // As in v1, charge the realtime response once, on its reported input and output tokens.
  late final prices = StagePrices(recognizer: ModelPrice(model), rehear: QwenAsrFlash.price,
      fallbackTranslator: QwenFallbackRenderer.mtPrice, fallbackVoice: QwenFallbackRenderer.voicePrice,
      translator: ModelPrice(model, perMillionInputTokens: 40, perMillionOutputTokens: 140), voice: ModelPrice(model));
  @override
  Map<String, Object?> get setup => {'engine': 'qwen_live', 'model': model,
      'endpoint_host': endpoint.redact(endpoint.hostName), 'stock_voice': endpoint.redact(stockVoice),
      'clone_self': voiceConsents(Lang.en).isNotEmpty, 'clone_other': voiceConsents(Lang.zh).isNotEmpty,
      'has_self_voice_id': policy.selfVoiceId.trim().isNotEmpty};

  void updateGlossary(Map<String, String> next) {
    _glossary = Map<String, String>.unmodifiable(next);
    for (final socket in directionSockets.whereType<QwenLiveSocket>()) {
      socket.updateGlossary(_glossary);
    }
  }

  @override
  Future<void> openDirection(Lang source, int firstSample, void Function(LiveDirectionSocket) attach) =>
      QwenLiveSocket.connect(endpoint, sourceLang: source, bridge: bridge, firstSample: firstSample,
          model: model, voice: _voiceFor(source), silenceMs: silenceMs, glossary: glossary, open: _open,
          onOpening: (socket) {
            attach(socket);
            socket.updateGlossary(_glossary); // A save may have happened during the dial.
          });

  @override
  Future<String> rehear(Uint8List pcm16, {required Lang pinned, Future<void>? cancelled}) =>
      _rehearer.rehear(pcm16, pinned: pinned, cancelled: cancelled);

  @override
  Future<String> rehearAuto(Uint8List pcm16, {Future<void>? cancelled}) =>
      _rehearer.rehearAuto(pcm16, cancelled: cancelled);

  @override
  Stream<TranslationUpdate> translateFallback(TranslationRequest request, {String? sourceLangOverride}) =>
      _fallback.translateFallback(request, sourceLangOverride: sourceLangOverride);

  @override
  Stream<Uint8List> speakFallback(String clause, Lang lang) => _fallback.speakFallback(clause, lang);

  @override
  Future<void> closeFallback() => _fallback.closeFallback();

  @override
  void closeResources() {
    closeFallback().ignore();
    _http.close();
    secretTexts.remove(endpoint.workspaceId);
  }
}
