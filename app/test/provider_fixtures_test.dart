import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/pipeline/turns.dart';

import 'fakes/fake_wire.dart';
import 'fakes/paired_call.dart';

// Synthetic redacted JSON frames, one WebSocket message per line. The handshake is replayed by PairedCall.
void _replay(FakeSocket socket, String frames) {
  for (final frame in LineSplitter.split(frames.trim())) {
    socket.serve(frame);
  }
}

const _first = '''
{"event_id":"ev_2","type":"input_audio_buffer.speech_started","audio_start_ms":100,"item_id":"a"}
{"event_id":"ev_3","type":"input_audio_buffer.speech_stopped","audio_end_ms":800,"item_id":"a"}
{"type":"conversation.item.created","item":{"id":"a","role":"user","content":[{"type":"input_audio"}]}}
{"type":"conversation.item.input_audio_transcription.text","item_id":"a","text":"fifteen","language":"en"}
{"type":"conversation.item.created","previous_item_id":"a","item":{"id":"oa","role":"assistant"}}
{"type":"response.created","response":{"id":"ra","status":"in_progress","output":[]}}
{"type":"response.text.delta","response_id":"ra","item_id":"oa","content_index":0,"delta":"十"}
{"type":"response.text.delta","response_id":"ra","item_id":"oa","content_index":0,"delta":"五"}
{"type":"response.text.done","response_id":"ra","item_id":"oa","text":"十五"}
{"type":"response.audio.delta","response_id":"ra","item_id":"oa","delta":"AQACAAMA"}
{"type":"response.audio.done","response_id":"ra","item_id":"oa"}
{"type":"response.done","response":{"id":"ra","status":"completed","usage":{"input_tokens":80,"output_tokens":24}}}
''';

const _followUp = '''
{"type":"input_audio_buffer.speech_started","item_id":"b","audio_start_ms":1100}
{"type":"input_audio_buffer.speech_stopped","item_id":"b","audio_end_ms":1450}
{"type":"conversation.item.input_audio_transcription.text","item_id":"b","text":"Wait"}
{"type":"error","error":{"type":"invalid_request_error","code":"data_inspection_failed","item_id":"b"}}
{"type":"input_audio_buffer.speech_started","item_id":"c","audio_start_ms":1600}
{"type":"input_audio_buffer.speech_stopped","item_id":"c","audio_end_ms":2300}
{"type":"conversation.item.created","item":{"id":"c","role":"user","type":"message"}}
{"type":"conversation.item.input_audio_transcription.completed","item_id":"c","transcript":"No change."}
{"type":"conversation.item.created","previous_item_id":"c","item":{"id":"oc","role":"assistant"}}
{"type":"response.created","response":{"id":"rc","status":"in_progress"}}
{"type":"response.text.delta","item_id":"oc","response_id":"rc","delta":"没变"}
{"type":"response.text.done","item_id":"oc","response_id":"rc","text":"没变。"}
{"type":"response.audio.delta","item_id":"oc","response_id":"rc","delta":"BQAGAA=="}
{"type":"response.done","response":{"id":"rc","status":"completed","usage":{"input_tokens":137,"output_tokens":42}}}
''';

class _Mic implements MicSource {
  late StreamController<Uint8List> frames;
  @override
  Future<Stream<Uint8List>> start() async => (frames = StreamController<Uint8List>()).stream;
  @override
  Future<void> stop() async => unawaited(frames.close());

  void speak(PairedCall c, {int count = 4}) {
    for (var i = 0; i < count; i++) {
      c.tick(80);
      frames.add((Int16List(1280)..fillRange(0, 1280, 3072)).buffer.asUint8List());
      c.time.flushMicrotasks();
    }
  }
}

const _firstGemini = '''
{"serverContent":{"inputTranscription":{"text":"Good","languageCode":"en","finished":false}}}
{"serverContent":{"inputTranscription":{"text":" morning","languageCode":"en","finished":true}}}
{"serverContent":{"outputTranscription":{"text":"早上","finished":false}}}
{"serverContent":{"modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm;rate=24000","data":"AQACAA=="}}]}}}
{"serverContent":{"outputTranscription":{"text":"好","finished":true}}}
{"serverContent":{"modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm;rate=24000","data":"AwAEAA=="}}]}}}
{"serverContent":{"turnComplete":true}}
''';

const _otherLanguage = '''
{"serverContent":{"inputTranscription":{"text":"열두 개 12","languageCode":"ko","finished":true}}}
{"serverContent":{"outputTranscription":{"text":"三十个","finished":true}}}
{"serverContent":{"modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm;rate=24000","data":"BQAAAA=="}}]}}}
{"serverContent":{"turnComplete":true}}
''';

const _orphan = '''
{"serverContent":{"outputTranscription":{"text":"准备好了吗","finished":true}}}
{"serverContent":{"modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm;rate=24000","data":"YwA="}}]}}}
{"serverContent":{"turnComplete":true}}
''';

const _next = '''
{"serverContent":{"inputTranscription":{"text":"Let's go","finished":true}}}
{"serverContent":{"outputTranscription":{"text":"走吧","finished":true}}}
{"serverContent":{"modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm;rate=24000","data":"BAA="}}]}}}
{"serverContent":{"turnComplete":true}}
''';

void main() {
  test('Qwen 3.8 revises a number, isolates rejection and bills only the cumulative increase', () => fakeAsync((a) {
    final c = PairedCall(a)..tick(1000);
    final socket = c.bySource[Lang.en]!;
    _replay(socket, _first);
    c.tick(200);
    expect(c.journal.record.sentences.single['heard_text'], 'fifteen');
    socket.serve('{"type":"conversation.item.input_audio_transcription.completed","item_id":"a","transcript":"fifty"}');
    c.tick(1400);
    _replay(socket, _followUp);
    c.tick(500);
    expect(c.session.reconnects, 0);
    expect(socket.closed, isFalse);
    expect(c.stop(), inInclusiveRange(0, 3100));
    final rows = c.journal.record.sentences;
    expect(rows.map((s) => (s['heard_text'], s['translated_text'])), [
      ('fifty', '十五'), ('Wait', null), ('No change.', '没变。'),
    ]);
    expect(figureMark(rows.first), 'Figures differ');
    expect(rows[1]['state'], 'not_translated');
    expect(c.journal.clips['s1_voice'], [1, 0, 2, 0, 3, 0]);
    expect(c.journal.clips['s3_voice'], [5, 0, 6, 0]);
    final usage = c.session.meter.totals.translate;
    expect((usage.inputTokens, usage.outputTokens), (137, 42));
    final last = c.session.book.turns.last.sentences.last.usage.translate;
    expect((last.inputTokens, last.outputTokens), (57, 18));
  }));

  test('Gemini 4 hands over one socket, preserves off-pair text and drops an orphan after 8 s', () => fakeAsync((a) {
    final mic = _Mic(), c = PairedCall(a, google: true, input: mic);
    final first = c.bySource[Lang.en]!, peer = c.bySource[Lang.zh]!;
    mic.speak(c);
    _replay(first, _firstGemini);
    c.tick(500);
    expect(c.journal.clips['s1_voice'], [1, 0, 2, 0, 3, 0, 4, 0]);
    first.serve('{"goAway":{"timeLeft":"5s"}}');
    c.tick(200);
    final next = c.bySource[Lang.en]!;
    expect(next, isNot(same(first)));
    expect(c.bySource[Lang.zh], same(peer));
    expect(c.session.reconnects, 0);
    mic.speak(c);
    _replay(next, _otherLanguage);
    c.tick(600);
    expect(c.journal.record.sentences.last['detected_lang'], 'off_pair');
    mic.speak(c, count: 1);
    next.serve('{"serverContent":{"inputTranscription":{"text":"Ready?","finished":true}}}');
    c.tick(9000);
    expect(c.journal.record.sentences.last['state'], 'not_translated');
    _replay(next, _orphan);
    c.tick(420);
    mic.speak(c, count: 1);
    _replay(next, _next);
    c.tick(500);
    expect(c.stop(), inInclusiveRange(0, 3100));
    final rows = c.journal.record.sentences;
    expect(rows.map((s) => (s['heard_text'], s['translated_text'])), [
      ('Good morning', '早上好'), ('열두 개 12', '三十个'), ('Ready?', null), ("Let's go", '走吧'),
    ]);
    expect(figureMark(rows[1]), isNull);
    expect(c.journal.traces('ignored').where((r) => r['reason'] == 'late_reply_dropped'), hasLength(1));
    expect(c.journal.clips['s3_voice'], isNull);
    expect(c.journal.clips['s4_voice'], [4, 0]);
  }));
}
