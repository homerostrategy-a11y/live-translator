import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/audio/mixer.dart';
import 'package:live_translator_2/config/settings.dart';
import 'package:live_translator_2/pipeline/session.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/providers/alibaba/alibaba.dart';
import '../tool/chain/alibaba_set.dart';
import '../tool/chain/qwen_tts_realtime.dart';

import 'fakes/fake_wire.dart';
import 'fakes/harness.dart';
import 'fakes/json_map.dart';

const String key = 'k3y-fake-0123456789abcdef';

/// One line of the call: spoken from [startMs] to [endMs] of the call's audio, and the
/// translation the fake translation service gives for it.
class CallLine {
  const CallLine(this.text, this.lang, this.startMs, this.endMs, this.translation);

  final String text;
  final String lang;
  final int startMs;
  final int endMs;
  final String translation;
}

/// The clauses of each translation as the voice gets them, trimmed.
const List<List<String>> clauses = [
  ['我们明天下午，', '在车站见面吗？'],
  ['Yes, at three in the afternoon,', 'at the north gate.'],
  ['到时候见。'],
];

const List<CallLine> call = [
  CallLine('Are we meeting at the station tomorrow afternoon?', 'en', 1000, 3000, '我们明天下午，在车站见面吗？'),
  CallLine('是的，下午三点在北门见。', 'zh', 6000, 7500, 'Yes, at three in the afternoon, at the north gate.'),
  CallLine('See you then.', 'en', 11000, 12000, '到时候见。'),
];

/// qwen3-asr-flash-realtime as its docs describe it, hearing [call]: it counts the audio
/// appended, reports each line's speech and its live text (text plus stash) on every append, and
/// its transcript once the configured silence has passed.
void recognitionServer(FakeSocket s, List<CallLine> call) {
  var seq = 0;
  void send(String type, [Map<String, Object?> fields = const {}]) =>
      s.serve({'event_id': 'event_${++seq}', 'type': type, ...fields});
  var heardMs = 0;
  var silenceMs = 800;
  var next = 0;
  var speaking = false;
  send('session.created', {
    'session': {'id': 'sess_1', 'model': 'qwen3-asr-flash-realtime', 'input_audio_format': 'pcm', 'sample_rate': 16000},
  });
  s.onJson = (s, m) {
    switch (m['type']) {
      case 'session.update':
        final session = m['session'] as Map<String, Object?>;
        silenceMs = (session['turn_detection'] as JsonMap)['silence_duration_ms'] as int;
        send('session.updated', {'session': session});
      case 'input_audio_buffer.append':
        heardMs += base64Decode(m['audio'] as String).length ~/ 32;
        if (next >= call.length) return;
        final line = call[next];
        final item = 'item_${next + 1}';
        final fields = {'item_id': item, 'content_index': 0, 'language': line.lang, 'emotion': 'neutral'};
        if (!speaking && heardMs > line.startMs) {
          speaking = true;
          send('input_audio_buffer.speech_started', {'audio_start_ms': line.startMs, 'item_id': item});
        }
        if (!speaking) return;
        if (heardMs >= line.endMs + silenceMs) {
          send('input_audio_buffer.speech_stopped', {'audio_end_ms': line.endMs, 'item_id': item});
          send('input_audio_buffer.committed', {'previous_item_id': '', 'item_id': item});
          send('conversation.item.input_audio_transcription.completed', {...fields, 'transcript': line.text});
          speaking = false;
          next++;
          return;
        }
        final share = (math.min(heardMs, line.endMs) - line.startMs) / (line.endMs - line.startMs);
        final heard = line.text.substring(0, (line.text.length * share).ceil().clamp(1, line.text.length));
        final sure = heard.length * 2 ~/ 3;
        send('conversation.item.input_audio_transcription.text',
            {...fields, 'text': heard.substring(0, sure), 'stash': heard.substring(sure)});
      case 'session.finish':
        send('session.finished');
        s.drop(code: 1000);
    }
  };
}

/// qwen3-tts-flash-realtime in commit mode: each committed text is answered after 200 ms with
/// 100 ms of 24 kHz audio per character, in deltas of 200 ms. [spoken] gets each text, by voice.
void voiceServer(FakeSocket s, Map<String, List<String>> spoken) {
  var seq = 0;
  void send(String type, [Map<String, Object?> fields = const {}]) =>
      s.serve({'event_id': 'event_${++seq}', 'type': type, ...fields});
  var voice = '';
  final text = StringBuffer();
  send('session.created', {
    'session': {'id': 'sess_tts', 'mode': 'server_commit', 'voice': 'Cherry', 'response_format': 'pcm',
        'sample_rate': 24000},
  });
  s.onJson = (s, m) {
    switch (m['type']) {
      case 'session.update':
        voice = (m['session'] as JsonMap)['voice'] as String;
        send('session.updated', {'session': m['session']});
      case 'input_text_buffer.append':
        text.write(m['text']);
      case 'input_text_buffer.commit':
        final said = text.toString();
        text.clear();
        (spoken[voice] ??= []).add(said);
        send('input_text_buffer.committed', {'item_id': 'item_tts'});
        Timer(const Duration(milliseconds: 200), () {
          if (s.closed) return;
          send('response.created', {
            'response': {'id': 'resp', 'status': 'in_progress'},
          });
          final bytes = said.runes.length * 4800;
          for (var at = 0; at < bytes; at += 9600) {
            send('response.audio.delta',
                {'response_id': 'resp', 'delta': base64Encode(Uint8List(math.min(9600, bytes - at)))});
          }
          send('response.audio.done', {'response_id': 'resp'});
          send('response.done', {
            'response': {
              'id': 'resp',
              'status': 'completed',
              'usage': {'characters': said.length},
            },
          });
        });
      case 'session.finish':
        send('session.finished');
        s.drop(code: 1000);
    }
  };
}

/// qwen-mt-lite through the compatible mode: the line's translation in three pieces, then the
/// tokens, then [DONE]. A text that is not a whole line is translated too (marked), so an early
/// translation of a partial text would show up in the requests.
FakeHttp translationServer(List<CallLine> call, FakeClock clock) => FakeHttp(nowMs: () => clock.nowMs, (r) {
      final text = ((r.json['messages'] as List<Object?>).single as JsonMap)['content'] as String;
      final t = call.where((l) => l.text == text).firstOrNull?.translation ?? '（$text）';
      final cuts = [0, t.length ~/ 3, t.length * 2 ~/ 3, t.length];
      String chunk(Map<String, Object?> m) => 'data: ${jsonEncode(m)}\n\n';
      return answer(200, [
        for (var i = 0; i < 3; i++)
          chunk({
            'choices': [
              {
                'delta': {'content': t.substring(cuts[i], cuts[i + 1])},
                'index': 0,
                'finish_reason': null,
              },
            ],
            'model': 'qwen-mt-lite',
          }),
        chunk({
          'choices': [
            {
              'delta': {'content': ''},
              'index': 0,
              'finish_reason': 'stop',
            },
          ],
        }),
        chunk({
          'choices': [],
          'usage': {'prompt_tokens': 40, 'completion_tokens': t.length, 'total_tokens': 40 + t.length},
        }),
        'data: [DONE]\n\n',
      ], first: const Duration(milliseconds: 250), gap: const Duration(milliseconds: 80));
    });

/// A session on the Alibaba adapters, over fake services that hear and translate [lines].
class FakeCall {
  FakeCall(this.async,
      [List<CallLine> lines = call,
      String voice = 'qwen3-tts-flash-realtime',
      AlibabaEndpoint endpoint = const AlibabaEndpoint(key)])
      : clock = FakeClock(async) {
    sockets.onOpen = (s) {
      if (s.url.queryParameters['model'] == 'qwen3-asr-flash-realtime') {
        recognitionServer(s, lines);
      } else {
        voiceServer(s, spoken);
      }
    };
    http = translationServer(lines, clock);
    set = AlibabaSet(endpoint, voice: voice, http: http, open: sockets.open);
    session = Session(
      clock: clock,
      mic: FakeMic(),
      recognizer: set.recognizer,
      translator: set.translator,
      voice: set.voice,
      sink: MixerSink(backend: FakeAudio(clock))..open(split: EarSplit.zhLeft),
      journal: journal,
      prices: set.prices,
      setup: set.setup,
      mode: 'test',
      build: 'test',
    );
  }

  final FakeAsync async;
  final FakeClock clock;
  final Map<String, List<String>> spoken = {};
  final FakeSockets sockets = FakeSockets();
  final MemoryJournal journal = MemoryJournal();
  late final FakeHttp http;
  late final AlibabaSet set;
  late final Session session;

  void start() {
    unawaited(session.start());
    async.flushMicrotasks();
  }

  void stop() {
    var stopped = false;
    unawaited(session.stop().then((_) => stopped = true));
    for (var i = 0; i < 50 && !stopped; i++) {
      async.elapse(const Duration(milliseconds: 100));
    }
    expect(stopped, isTrue);
  }
}

void main() {
  test('a call through the Alibaba adapters on fake services: sentences, speedups, usage, cost, no key', () {
    fakeAsync((async) {
      final c = FakeCall(async);
      final (session, http, sockets, set, journal, spoken) = (c.session, c.http, c.sockets, c.set, c.journal, c.spoken);
      c.start();
      expect(sockets.forModel('qwen3-tts-flash-realtime'), hasLength(2), reason: 'both voice lines warm at Start');
      async.elapse(const Duration(seconds: 12));
      (session.mic as FakeMic).silenced = true; // The last scripted word ends at 12 s.
      async.elapse(const Duration(seconds: 3));
      c.stop();
      expect(http.closes, 0, reason: 'one HTTP client for the whole call');
      set.close();
      expect(http.closes, 1);

      // The journal: three sentences, each translated early, voiced clause by clause, priced.
      final start = journal.rows.first;
      expect(start['models'], {
        'recognizer': 'qwen3-asr-flash-realtime',
        'rehear': 'qwen3-asr-flash',
        'translator': 'qwen-mt-lite',
        'voice': 'qwen3-tts-flash-realtime',
      });
      expect(start['speedups'], {'early_translation': true, 'stable_ms': 300, 'voice_from_first_clause': true});
      expect((start['recognizer_end_of_sentence_ms'], start['endpoint_host']), (400, 'dashscope.aliyuncs.com'));
      final records = journal.record.sentences;
      expect(records.map((r) => (r['heard_text'], r['lang'], r['translated_text'], r['state'])), [
        for (final l in call) (l.text, l.lang, l.translation, 'played'),
      ]);
      expect(records.every((r) => r['early_translation'] == true), isTrue);
      expect(http.requests.map((r) => ((r.json['messages'] as List<Object?>).single as JsonMap)['content']),
          [for (final l in call) l.text],
          reason: 'one request per sentence: no early translation of a changing text');
      expect(records.map((r) => r['heard_final_ms']), [400, 400, 400], reason: 'the 400 ms end of sentence');
      final usages = [for (final r in records) r['usage'] as JsonMap];
      expect(usages.map((u) => u['asr_audio_ms']), [3000, 4500, 4500]);
      expect(usages.map((u) => (u['mt_requests'], u['mt_input_tokens'], u['mt_output_tokens'])),
          [for (final l in call) (1, 40, l.translation.length)]);
      expect(usages.map((u) => (u['tts_requests'], u['tts_chars'])), [for (final c in clauses)
          (c.length, billedChars(c.join()))]); // a Han character billed as 2 (P1b-2/3 fix round)
      for (var i = 0; i < call.length; i++) {
        final u = usages[i];
        final t = call[i].translation.length;
        final chars = billedChars(clauses[i].join());
        final cost = (u['asr_audio_ms'] as int) / 1000 * 0.00033 + 40 / 1e6 * 0.6 + t / 1e6 * 1.6 + chars / 1e4 * 1.0;
        expect(records[i]['cost_cny'], closeTo(cost, 1e-6));
      }
      final end = journal.rows.last;
      final total = end['usage'] as JsonMap;
      expect(total['asr_audio_ms'], session.link.sentSamples ~/ 16);
      expect((total['mt_requests'], total['tts_requests']), (3, 5));
      expect(end['cost_cny'], greaterThan(0));

      // The wire: one recognizer line set to 400 ms, two warm voice lines kept for the call.
      final asr = sockets.forModel('qwen3-asr-flash-realtime').single;
      expect(asr.url.toString(), 'wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=qwen3-asr-flash-realtime');
      expect(asr.headers['Authorization'], 'Bearer $key');
      final update = asr.sent('session.update').single['session'] as JsonMap;
      expect((update['turn_detection'] as JsonMap)['silence_duration_ms'], 400);
      expect(asr.audioBytes, session.link.sentSamples * 2);
      expect(asr.sent('session.finish'), hasLength(1));
      expect((set.voice as QwenTtsRealtime).opens, 2);
      expect(spoken['Ethan'], [...clauses[0], ...clauses[2]], reason: 'Chinese voice');
      expect(spoken['Cherry'], clauses[1], reason: 'English voice');
      expect(sockets.opened.every((s) => s.closed), isTrue, reason: 'every line closed at Stop');
      expect(jsonEncode(journal.rows), isNot(contains(key)));
      async.elapse(const Duration(seconds: 15));
      expect(async.pendingTimers, isEmpty);
    });
  });

  test("Start opens the translator's connection with no key and no model call; the call's translations go over it", () {
    fakeAsync((async) {
      // A fourth line after five silent minutes: the client has kept the connection.
      const late = CallLine('Thank you for today.', 'en', 320000, 321000, '谢谢你今天过来。');
      final c = FakeCall(async, [...call, late]);
      final http = c.http;
      c.start();
      expect(http.warms, [(Uri.parse('https://dashscope.aliyuncs.com/'), 1)], reason: 'one request to the host');
      expect(http.requests, isEmpty, reason: 'no model call before the first sentence');
      async.elapse(const Duration(seconds: 4));
      expect(http.requests.single.connection, 1, reason: 'the first translation finds the connection open');
      async.elapse(const Duration(seconds: 326));
      c.stop();
      expect(c.journal.record.sentences.map((r) => (r['translated_text'], r['state'])), [
        for (final l in [...call, late]) (l.translation, 'played'),
      ]);
      expect(http.requests.map((r) => r.connection), [1, 1, 1, 1], reason: 'every translation over the one connection');
      expect((http.opened, http.warms.length), (1, 1), reason: 'no second connection, and no ping while the call runs');
      expect(http.closes, 0, reason: 'the stage leaves the client open at Stop: its owner closes it after the call');
      expect('${http.warms}', isNot(contains(key)));
      expect(c.journal.traces('warm_up'), isEmpty);
      c.set.close();
      async.elapse(const Duration(seconds: 15));
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('on the workspace host a failed connection that names the host keeps the workspace id out of the journal',
      () async {
    const ws = 'ws-made-up-4567';
    const host = '$ws.cn-beijing.maas.aliyuncs.com';
    final time = FakeAsync();
    late final FakeCall c;
    time.run((async) {
      c = FakeCall(async, call, 'qwen3-tts-flash-realtime',
          const AlibabaEndpoint(key, workspaceId: ws, workspaceHost: true));
      Never refused(Uri url) => throw SocketException("Failed host lookup: '${url.host}'");
      final translate = c.http.handler;
      c.http
        ..warmError = SocketException("Failed host lookup: '$host'")
        ..handler = (r) => (r.json['messages'] as List<Object?>).toString().contains('station')
            ? refused(r.url) : translate(r);
      // The recognizer's first connection fails, and every line of the voice (P1b-5: the realtime voice, the one
      // voice left; before, the HTTP voice's requests were refused).
      var recognizerFails = 1;
      c.sockets
        ..failWhere = ((url) => switch (url.queryParameters['model']) {
              'qwen3-tts-flash-realtime' => true,
              _ => recognizerFails-- > 0,
            })
        ..failText = 'Connection failed: wss://$host/api-ws/v1/realtime';
      c.start();
    });
    for (var i = 0; i < 150; i++) {
      time.elapse(const Duration(milliseconds: 100));
      await Future<void>.delayed(Duration.zero);
    }
    time.run((_) => c.stop());
    final rows = c.journal.rows;
    const hidden = '[REDACTED].cn-beijing.maas.aliyuncs.com';
    String errorOf(String event) => '${rows.firstWhere((r) => r['event'] == event)}';
    // Each path failed with the host in its error, and wrote it without the id.
    for (final event in ['warm_up', 'connection', 'translate_request', 'voice_request']) {
      expect(errorOf(event), contains(hidden), reason: event);
    }
    expect(jsonEncode(rows), isNot(contains(ws)));
    // What the screen shows of an error (the main screen's red line) is redacted by the same function.
    expect(redactSecrets("Failed host lookup: '$host'"), "Failed host lookup: '$hidden'");
    expect(redactSecrets('Failed host lookup: dashscope.aliyuncs.com'), 'Failed host lookup: dashscope.aliyuncs.com',
        reason: 'the classic host is unchanged');
    c.set.close();
  });
  test('the workspace id is taken out whatever its case, and a later set of stages without it takes nothing out', () {
    final http = FakeHttp((r) => answer(200, const []));
    // A host name in an error is lower case (Uri lowers it), the id as given is not.
    final first = AlibabaSet(const AlibabaEndpoint(key, workspaceId: 'Ws-Ab12', workspaceHost: true), http: http);
    const hidden = "Failed host lookup: '[REDACTED].cn-beijing.maas.aliyuncs.com'";
    expect(redactSecrets("Failed host lookup: 'ws-ab12.cn-beijing.maas.aliyuncs.com'"), hidden);
    const endpoint = AlibabaEndpoint(key, workspaceId: 'Ws-Ab12');
    expect(endpoint.redact("Failed host lookup: 'WS-AB12.cn-beijing.maas.aliyuncs.com'"), hidden);
    first.close();
    // An id that is part of the classic host's name is not taken out of a later call's errors.
    AlibabaSet(const AlibabaEndpoint(key, workspaceId: 'scope', workspaceHost: true), http: http).close();
    final classic = AlibabaSet(const AlibabaEndpoint(key), http: http);
    expect(redactSecrets('Failed host lookup: dashscope.aliyuncs.com'), 'Failed host lookup: dashscope.aliyuncs.com');
    classic.close();
  });

  // Last corrections, Q-B: one test for each sentence of what should hold.
  group('The workspace ids taken out of error texts', () {
    final http = FakeHttp((r) => answer(200, const []));
    AlibabaSet make(String id, {String translator = 'qwen-mt-lite'}) => AlibabaSet(
        AlibabaEndpoint(key, workspaceId: id, workspaceHost: true), translator: translator, http: http);
    String hide(String id) => redactSecrets("Failed host lookup: '$id.cn-beijing.maas.aliyuncs.com'");

    test('making a set adds its id and takes nothing away: a second set made during a call keeps the first id', () {
      final running = make('ws-running');
      final second = make('ws-second');
      expect([hide('ws-running'), hide('ws-second')], everyElement(contains('[REDACTED]')));
      second.close();
      running.close();
    });

    test('closing a set removes its id: a demo after a live call keeps its text; a set of the same id stays', () {
      final one = make('ws-same'), two = make('ws-same');
      two.close();
      expect(hide('ws-same'), contains('[REDACTED]'), reason: 'the other set of that id still runs');
      one.close();
      expect(hide('ws-same'), "Failed host lookup: 'ws-same.cn-beijing.maas.aliyuncs.com'");
    });

    test('a set whose model names are refused adds no id', () {
      expect(() => make('ws-refused', translator: 'no-such-model'), throwsArgumentError);
      expect(hide('ws-refused'), "Failed host lookup: 'ws-refused.cn-beijing.maas.aliyuncs.com'");
    });

    test('only the ids are matched whatever their case; the keys passed in are matched exactly, as before 5a8cd82', () {
      final set = make('Ws-Case');
      expect(hide('WS-CASE'), "Failed host lookup: '[REDACTED].cn-beijing.maas.aliyuncs.com'");
      expect(redactSecrets('token Abc-Key-123 and abc-key-123', keys: ['abc-key-123']),
          'token Abc-Key-123 and [REDACTED]');
      set.close();
    });
  });
}
