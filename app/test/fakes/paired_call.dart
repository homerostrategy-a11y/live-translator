import 'dart:async';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:live_translator_2/audio/mixer.dart';
import 'package:live_translator_2/config/keys.dart';
import 'package:live_translator_2/config/settings.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/session.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/providers/alibaba/alibaba.dart';
import 'package:live_translator_2/providers/alibaba/qwen_live_set.dart';
import 'package:live_translator_2/providers/google/gemini_live_set.dart';
import 'package:live_translator_2/providers/paired_live.dart';

import 'fake_wire.dart';
import 'harness.dart' show FakeAudio, FakeClock, FakeMic, MemoryJournal;

class TraceJournal extends MemoryJournal {
  final clips = <String, Uint8List>{};

  @override
  String? saveWav(String name, Uint8List pcm16, int sampleRate) {
    clips[name] = Uint8List.fromList(pcm16);
    return super.saveWav(name, pcm16, sampleRate);
  }
}

/// The shipped pair, bridge, session and mixer. Only the device, transport, storage and clock are fake.
class PairedCall {
  PairedCall(this.time, {bool google = false, MicSource? input}) : mic = input ?? FakeMic() {
    sockets.onOpen = (socket) {
      if (!google) {
        socket.serve('{"type":"session.created","event_id":"ev_0","session":{"id":"session_redacted"}}');
      }
      socket.onJson = (s, m) {
        if (m case {'type': 'session.update', 'session': {'translation': {'language': final String target}}}) {
          bySource[target == 'zh' ? Lang.en : Lang.zh] = s;
          s.serve('{"type":"session.updated","event_id":"ev_1","session":{"voice":"Tina","turn_detection":'
              '{"type":"server_vad","silence_duration_ms":550},"translation":{"language":"$target"}}}');
        } else if (m['type'] == 'session.finish') {
          s.serve('{"type":"session.finished"}');
        } else if (m['setup'] case {'generationConfig': {'translationConfig': {'targetLanguageCode': final target}}}) {
          bySource[target == 'zh-Hans' ? Lang.en : Lang.zh] = s;
          s.serve('{"setupComplete":{"sessionId":"session_redacted"}}'.codeUnits);
        }
      };
    };
    final http = FakeHttp((_) => throw StateError('unexpected HTTP request'));
    stages = google ? GeminiLiveSet(const Keys(geminiApiKey: 'fixture'), open: sockets.open)
        : QwenLiveSet(const AlibabaEndpoint('fixture'), http: http, open: sockets.open);
    final clock = FakeClock(time);
    audio = FakeAudio(clock);
    session = Session(clock: clock, mic: mic, recognizer: stages, translator: stages.translator, voice: stages.voice,
        deadlines: stages.deadlines, speedups: stages.speedups, journal: journal, setup: stages.setup,
        sink: MixerSink(backend: audio)..open(split: EarSplit.zhLeft),
        smoothnessMode: PlaybackSmoothnessMode.instantStream);
    unawaited(session.start());
    tick();
  }

  final FakeAsync time;
  final MicSource mic;
  final journal = TraceJournal();
  final sockets = FakeSockets();
  final bySource = <Lang, FakeSocket>{};
  late final FakeAudio audio;
  late final PairedLiveSet stages;
  late final Session session;

  void tick([int ms = 0]) => time.elapse(Duration(milliseconds: ms));

  void select(DirectionFilter next) {
    final changed = stages.updateVoicePolicy(stages.policy, next);
    if (changed.isNotEmpty) session.link.discardBufferedAudio();
    session.setDirectionFilter(next);
    tick();
  }

  int stop() {
    var done = false;
    unawaited(session.stop().then<void>((_) => done = true));
    tick();
    var ms = 0;
    while (!done && ms < 10000) {
      tick(10);
      ms += 10;
    }
    unawaited(stages.close());
    tick();
    return done ? ms : -1;
  }
}
