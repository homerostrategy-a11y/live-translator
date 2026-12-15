import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/config/keys.dart';
import 'package:live_translator_2/config/paths.dart';
import 'package:live_translator_2/config/settings.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/pipeline/turns.dart';
import 'package:live_translator_2/providers/alibaba/alibaba.dart';
import 'package:live_translator_2/providers/alibaba/qwen_live_set.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/ui/app.dart';
import 'package:live_translator_2/ui/controller.dart';
import 'package:live_translator_2/ui/theme.dart';

import 'app_smoke_test.dart' show wait;
import 'call_state_widget_test.dart' show TesterClock;
import 'fakes/fake_wire.dart';
import 'fakes/harness.dart' show FakeAudio, FakeClock, FakeMic;
import 'part1_ui_skins_test.dart' show keyed;
import 'part3_bubbles_split_test.dart' show screen;

const _profile = {
  'dashscope_api_key': 'ali-fixture', 'dashscope_region': 'ap-southeast-1',
  'dashscope_workspace_id': 'workspace-fixture',
  'dashscope_stock_voice': 'Rose', 'dashscope_self_voice_id': 'enrolled-fixture', 'voice_rights_confirmed_self': false,
  'gemini_api_key': 'google-fixture', 'openrouter_api_key': 'router-fixture',
};
const _secrets = ['ali-fixture', 'workspace-fixture', 'google-fixture', 'router-fixture'];
const _both = DirectionFilter.both, _you = DirectionFilter.you, _them = DirectionFilter.them;

AppPaths _fixtures() {
  final dir = Directory.systemTemp.createTempSync('lt2_voice_fixture_');
  addTearDown(() => dir.deleteSync(recursive: true));
  File file(String name) => File(joinPath(dir.path, name));
  return AppPaths(ownKeys: file('own.json'), v1Keys: file('previous.json'), droppedKeys: file('drop.json'),
      settings: file('prefs.json'), glossary: file('terms.json'), sessionsDir: Directory(joinPath(dir.path, 'output')));
}

void _put(File file, Object value) => file.writeAsStringSync(jsonEncode(value));

Future<void> press(WidgetTester tester, Finder target) async {
  await Scrollable.ensureVisible(tester.element(target), alignment: 0.5);
  await tester.pump();
  expect(target.hitTestable(), findsOneWidget);
  await tester.tap(target);
  await tester.pump();
  await wait(tester, 0.5);
}

class _Server {
  _Server() {
    sockets.onOpen = (s) {
      s.serve({'type': 'session.created'});
      s.onJson = (_, event) {
        if (event['type'] == 'session.update' && acknowledge) {
          s.serve({'type': 'session.updated', if (echo != null) 'session': echo});
        }
        if (event['type'] == 'session.finish') s.serve({'type': 'session.finished'});
      };
    };
  }
  final sockets = FakeSockets();
  final http = FakeHttp((_) => throw StateError('unexpected HTTP'));
  bool acknowledge = true;
  Object? echo;
  FakeSocket to(String target) => sockets.opened.lastWhere((s) =>
      (_config(s)['translation'] as Map<String, Object?>)['language']
      == target);
}

Map<String, Object?> _config(FakeSocket s) => s.sent('session.update').single['session'] as Map<String, Object?>;
void _expectVoice(FakeSocket socket, String voice, String? frequency) {
  final config = _config(socket);
  expect(config['enable_voice_clone'], frequency != null);
  expect(config['voice'], voice);
  expect(config['voice_clone_options'], frequency == null ? null : {'frequency': frequency});
  expect((config['audio'] as Map<String, Object?>)['output'], {'voice': voice});
}

void main() {
  test('You can use an enrolled Qwen voice while Gemini uses Kore on the same shared mic', () {
    const policy = VoicePolicy(cloneSelfEnToZh: true, selfVoiceId: 'enrolled-fixture');
    expect(policy.forQwen(Lang.en, _you), (name: 'enrolled-fixture', frequency: 'never'));
    expect(policy.copiesGeminiVoice(Lang.en, _you), isFalse);
  });

  test('defaults, source precedence, non-string keys, Token Plan refusal and all redaction values', () {
    final p = _fixtures(), store = KeyStore(p.ownKeys, v1File: p.v1Keys);
    final empty = store.load();
    expect([empty.region, empty.stockVoice, empty.selfVoiceId, empty.voiceRightsConfirmedSelf, empty.hasAnyKey,
        empty.hasGeminiKey, empty.hasOpenRouterKey, empty.secretValues], ['cn-beijing', 'Tina', '', false,
        false, false, false, isEmpty]);
    _put(p.v1Keys!, _profile);
    _put(p.ownKeys, {'dashscope_api_key': 7, 'gemini_api_key': {}, 'openrouter_api_key': ' '});
    final v1 = store.load();
    expect([v1.source, v1.path, v1.region, v1.stockVoice, v1.selfVoiceId, v1.voiceRightsConfirmedSelf],
        [KeySource.liveTranslator1, p.v1Keys!.path, 'ap-southeast-1', 'Rose', 'enrolled-fixture', false]);
    expect(v1.secretValues, unorderedEquals(_secrets));
    for (final provider in ['gemini_api_key', 'openrouter_api_key']) {
      _put(p.ownKeys, {'dashscope_api_key': ' sk-sp-denied ', provider: ' only-key '});
      final own = store.load();
      expect([own.source, own.path, own.hasAnyKey, own.apiKey, own.hasGeminiKey, own.hasOpenRouterKey],
          [KeySource.own, p.ownKeys.path, true, '', provider == 'gemini_api_key', provider == 'openrouter_api_key']);
      expect(store.lastError, KeyStore.tokenPlanRefused);
      expect(own.secretValues, ['only-key']);
    }
    _put(p.ownKeys, {'dashscope_api_key': 'sk-sp-denied'});
    expect([store.load().source, store.lastError], [KeySource.liveTranslator1, KeyStore.tokenPlanRefused]);
  });

  test('USB swaps the known profile atomically, deletes on every outcome, and never prints credentials', () {
    final p = _fixtures(), drop = p.droppedKeys!;
    var fail = false;
    final store = KeyStore(p.ownKeys, dropFile: drop, ops: FileOps(pause: (_) {}, beforeAttempt: (_) {
      if (fail) throw FileSystemException(_secrets.join(' '));
    }));
    _put(p.ownKeys, {..._profile, 'keep': 17});
    final printed = <String>[];
    runZoned(() {
      for (final provider in ['gemini_api_key', 'openrouter_api_key']) {
        _put(drop, {provider: ' new-fixture ', 'keep': 'drop must not overwrite', 'unknown': 'drop must not add'});
        expect(store.importDropped(), isTrue);
        expect(drop.existsSync(), isFalse);
        expect(jsonDecode(p.ownKeys.readAsStringSync()), {'keep': 17, 'dashscope_region': 'cn-beijing',
            provider: 'new-fixture'});
      }
      final original = p.ownKeys.readAsBytesSync();
      for (final bad in ['{"broken": "google-fixture"', '[]', '{}', '{"gemini_api_key":7}',
          jsonEncode({..._profile, 'dashscope_api_key': 'sk-sp-denied'})]) {
        drop.writeAsStringSync(bad);
        expect(store.importDropped(), isFalse);
        expect(drop.existsSync(), isFalse);
        expect(p.ownKeys.readAsBytesSync(), original);
        store.load();
        expect(store.lastError, KeyStore.dropNotTaken);
      }
      _put(drop, _profile);
      fail = true;
      expect(store.importDropped(), isFalse);
      expect(drop.existsSync(), isFalse);
      expect(p.ownKeys.readAsBytesSync(), original);
      p.ownKeys.writeAsStringSync('router-fixture');
      _put(drop, _profile);
      expect(store.importDropped(), isFalse);
      expect(drop.existsSync(), isFalse);
      expect(p.ownKeys.readAsStringSync(), 'router-fixture');
      store.load();
      for (final secret in _secrets) { expect(store.lastError, isNot(contains(secret))); }
    }, zoneSpecification: ZoneSpecification(print: (_, _, _, line) => printed.add(line)));
    expect(printed, isEmpty);
  });

  test('editing an inherited profile keeps blank keys, drops stale workspace and protects the original', () {
    final p = _fixtures(), store = KeyStore(p.ownKeys, v1File: p.v1Keys);
    _put(p.v1Keys!, {..._profile, 'v1_only': 123});
    _put(p.ownKeys, {'keep': 17});
    final original = p.v1Keys!.readAsBytesSync();
    store.saveProfile(apiKey: ' ', geminiApiKey: '', openrouterApiKey: ' ', stockVoice: ' New ',
        region: 'cn-beijing', selfVoiceId: '', voiceRightsConfirmedSelf: true);
    final k = store.load();
    expect(k.secretValues, unorderedEquals(_secrets));
    expect([k.source, k.stockVoice, k.region, k.selfVoiceId, k.voiceRightsConfirmedSelf],
        [KeySource.own, 'New', 'cn-beijing', '', true]);
    expect(jsonDecode(p.ownKeys.readAsStringSync()), containsPair('keep', 17));
    expect(jsonDecode(p.ownKeys.readAsStringSync()), isNot(contains('v1_only')));
    final before = p.ownKeys.readAsBytesSync();
    expect(() => store.saveProfile(apiKey: ' sk-sp-private ', geminiApiKey: 'replacement'),
        throwsA(isA<FormatException>().having((e) => e.message, 'message', KeyStore.tokenPlanRefused)));
    expect(p.ownKeys.readAsBytesSync(), before);
    store.saveProfile(apiKey: 'replacement', openrouterApiKey: 'new-router');
    expect([store.load().workspaceId, store.load().geminiApiKey, store.load().openrouterApiKey],
        ['', 'google-fixture', 'new-router']);
    store.saveProfile(apiKey: 'replacement2', workspaceId: ' new-space ', geminiApiKey: 'new-google');
    expect(store.load().workspaceId, 'new-space');
    store.saveProfile(clearAlibaba: true);
    expect([store.load().hasKey, store.load().workspaceId, store.load().geminiApiKey], [false, '', 'new-google']);
    expect(p.v1Keys!.readAsBytesSync(), original);
  });

  test('voice preferences can be saved before a key; a failed edit leaves its values out of exceptions', () {
    final p = _fixtures();
    final store = KeyStore(p.ownKeys);
    store.saveProfile(stockVoice: 'Rose', selfVoiceId: 'locked-name', voiceRightsConfirmedSelf: false);
    final k = store.load();
    expect([k.hasAnyKey, k.stockVoice, k.selfVoiceId, k.voiceRightsConfirmedSelf],
        [false, 'Rose', 'locked-name', false]);
    final before = p.ownKeys.readAsBytesSync();
    final failing = KeyStore(p.ownKeys, ops: FileOps(pause: (_) {},
        beforeAttempt: (_) => throw FileSystemException(_secrets.join(' '))));
    expect(() => failing.saveProfile(geminiApiKey: 'google-fixture'), throwsA(isA<FileSystemException>()
        .having((e) => e.message, 'message', 'The keys file could not be written.')));
    expect(p.ownKeys.readAsBytesSync(), before);
  });

  test('only self preferences round-trip; bad frequency and absent flags use the v2 defaults', () {
    final s = AppSettings.fromJson({'clone_frequency': 7, 'other_speaker_consent': true});
    expect((s.cloneSelfEnToZh, s.cloneFrequency), (false, 'once'));
    final saved = s.copyWith(cloneSelfEnToZh: true, cloneFrequency: 'always').toJson();
    expect(saved, containsPair('clone_self_en_to_zh', true));
    expect(saved, containsPair('clone_frequency', 'always'));
    expect(saved.keys.where((k) => k.contains('consent')), isEmpty);
    final back = AppSettings.fromJson(saved);
    expect((back.cloneSelfEnToZh, back.cloneFrequency), (true, 'always'));
  });

  for (final dir in DirectionFilter.values) {
    for (final locked in [false, true]) {
      test('Qwen wire and N26 consent matrix, ${dir.name}, enrolled=$locked', () {
        fakeAsync((a) {
          for (final self in [false, true]) {
            for (final rights in [false, true]) {
              for (final other in [false, true]) {
                for (final frequency in ['once', 'always']) {
                  final w = _Server();
                  final policy = VoicePolicy(cloneSelfEnToZh: self, selfRightsConfirmed: rights,
                      otherSpeakerConsent: other, selfVoiceId: locked ? ' locked-name ' : ' ',
                      stockVoice: locked ? ' Rose ' : ' ', cloneFrequency: frequency);
                  expect([policy.shouldClone(Lang.en), policy.shouldClone(Lang.zh)], [self && rights, other]);
                  final set = QwenLiveSet(const AlibabaEndpoint('ali-fixture', workspaceId: 'workspace-fixture'),
                      voicePolicy: policy, directionFilter: dir, open: w.sockets.open, http: w.http);
                  unawaited(set.connect(firstSample: 0));
                  a.flushMicrotasks();
                  final en = dir != _them && self && rights && (locked || dir == _you);
                  final zh = dir != _you && other && (dir == _them || self && rights);
                  final stock = locked ? 'Rose' : 'Tina';
                  expect(w.sockets.opened, hasLength(dir == _both ? 2 : 1));
                  if (dir != _them) {
                    _expectVoice(w.to('zh'), en ? (locked ? 'locked-name' : 'default') : stock,
                        en ? (locked ? 'never' : frequency) : null);
                  }
                  if (dir != _you) _expectVoice(w.to('en'), zh ? 'default' : stock, zh ? frequency : null);
                  expect(set.setup, containsPair('has_self_voice_id', locked));
                  expect(set.setup, containsPair('clone_self', en));
                  expect(set.setup, containsPair('clone_other', zh));
                  for (final secret in [..._secrets, 'locked-name']) {
                    expect(jsonEncode(set.setup), isNot(contains(secret)));
                  }
                  unawaited(set.close());
                  a.flushMicrotasks();
                }
              }
            }
          }
        });
      });
    }
  }

  test('Qwen accepts missing or matching voice echoes and rejects explicit unauthorized live cloning', () async {
    for (final echo in [null, 'omitted', {}, {'audio': {'output': {'voice': 'Tina'}}},
        {'voice': 'Tina', 'enable_voice_clone': false}]) {
      final w = _Server()..echo = echo;
      final set = QwenLiveSet(const AlibabaEndpoint('test'), open: w.sockets.open, http: w.http);
      await set.connect(firstSample: 0);
      expect(w.sockets.opened.every((s) => !s.closed), isTrue);
      await set.close();
    }
    final mismatch = _Server()..echo = {'audio': {'output': {'voice': 'google-fixture'}}};
    final warned = QwenLiveSet(const AlibabaEndpoint('test'), open: mismatch.sockets.open, http: mismatch.http);
    final connected = await warned.connect(firstSample: 0);
    final warning = await connected.events.first as RecognizerWarning;
    expect(warning.message, 'Qwen acknowledged a different output voice.');
    await warned.close();
    final w = _Server()..echo = {'enable_voice_clone': true, 'voice': 'default'};
    final set = QwenLiveSet(const AlibabaEndpoint('test'), open: w.sockets.open, http: w.http);
    await expectLater(set.connect(firstSample: 0), throwsA(isA<Refusal>()));
    expect(w.sockets.opened.every((s) => s.closed && s.audioBytes == 0), isTrue);
    await set.close();
  });

  test('revocation cuts off all dependent sockets, including in-flight opens, and fences later retries', () {
    final p = _fixtures();
    fakeAsync((a) {
      final w = _Server(), clock = FakeClock(a), mic = FakeMic();
      final c = AppController(paths: p, clock: clock, backend: FakeAudio(clock), mic: (_) => mic, windows: true,
          stages: (k, s) => liveStages(k, s, open: w.sockets.open, http: w.http));
      expect(c.saveKey('fixture'), isNull);
      c..setEngine(EngineChoice.qwenLive)..setOtherSpeakerConsent(true);
      unawaited(c.startLive());
      a.elapse(const Duration(seconds: 1));
      expect(c.otherSpeakerConsent, isFalse);
      c..setDirectionFilter(_them)..setDirectionFilter(_you)..setDirectionFilter(_them);
      a.elapse(const Duration(milliseconds: 150));
      expect(c.session!.reconnects, 0, reason: 'direction handovers do not report a network outage');
      expect(w.to('en').audioBytes, greaterThan(0));
      mic.away = true;
      c.setOtherSpeakerConsent(true);
      a.elapse(const Duration(milliseconds: 200));
      _expectVoice(w.to('en'), 'default', 'once');
      expect(w.to('en').audioBytes, 0, reason: 'no pre-consent speech is sent on grant');
      c.setCloneFrequency('always');
      a.elapse(const Duration(milliseconds: 200));
      _expectVoice(w.to('en'), 'default', 'always');
      mic.away = false;
      a.elapse(const Duration(milliseconds: 300));
      final old = w.sockets.opened.sublist(w.sockets.opened.length - 2);
      expect(old.last.audioBytes, greaterThan(0));
      mic.away = true;
      final playback = c.session!.playback;
      playback..open('partner-reply', Lang.en)..add('partner-reply', Uint8List(48000));
      c.setOtherSpeakerConsent(false);
      expect(old.every((s) => s.closedByClient), isTrue);
      expect(playback.unplayedMs(Lang.en), 0);
      a.elapse(const Duration(seconds: 1));
      _expectVoice(w.to('en'), 'Tina', null);
      expect(w.to('en').audioBytes, 0, reason: 'no pre-revocation audio is replayed');
      w.to('en').drop();
      a.elapse(const Duration(seconds: 2));
      expect(w.to('en').audioBytes, 0, reason: 'an ordinary retry must respect the same boundary');
      mic.away = false;
      w.acknowledge = false;
      c.setOtherSpeakerConsent(true);
      a.elapse(const Duration(seconds: 1));
      final opening = w.to('en');
      _expectVoice(opening, 'default', 'always');
      c.setOtherSpeakerConsent(false);
      expect(opening.closedByClient, isTrue);
      w.acknowledge = true;
      a.elapse(const Duration(seconds: 3));
      final stock = w.to('en');
      _expectVoice(stock, 'Tina', null);
      final before = stock.audioBytes;
      a.elapse(const Duration(milliseconds: 300));
      expect(stock.audioBytes, greaterThan(before), reason: 'fresh microphone audio reaches the stock voice');
      expect(opening.audioBytes, 0, reason: 'the revoked in-flight socket never received microphone audio');
      expect(c.session!.mode, 'live');
      expect(mic.starts, 1, reason: 'consent changes reuse the same capture');
      unawaited(c.stop());
      a.elapse(const Duration(seconds: 3));
      c.setOtherSpeakerConsent(true);
      unawaited(c.startDemo());
      a.flushMicrotasks();
      expect(c.otherSpeakerConsent, isFalse);
      unawaited(c.stop());
      a.elapse(const Duration(seconds: 3));
      c.dispose();
    });
  });

  test('provider and controller errors redact every saved credential', () {
    final p = _fixtures();
    _put(p.ownKeys, _profile);
    fakeAsync((a) {
      final c = AppController(paths: p, clock: FakeClock(a),
          stages: (_, _) => throw StateError(_secrets.join(' ')));
      unawaited(c.startLive());
      a.flushMicrotasks();
      expect(c.error, contains('[REDACTED]'));
      for (final secret in _secrets) { expect(c.error, isNot(contains(secret))); }
      final w = _Server();
      w.sockets.failWhere = (_) => true;
      w.sockets.failText = _secrets.join(' ');
      final stages = liveStages(c.keys, const AppSettings(engine: EngineChoice.qwenLive),
          open: w.sockets.open, http: w.http);
      Object? problem;
      unawaited(stages.recognizer.connect(firstSample: 0).then<void>((_) {}, onError: (Object e) { problem = e; }));
      a.flushMicrotasks();
      expect('$problem', contains('[REDACTED]'));
      for (final secret in _secrets) { expect('$problem', isNot(contains(secret))); }
      stages.close();
      c.dispose();
    });
  });

  test('related provider credentials are redacted in full, including a longer key that starts with another', () {
    const keys = Keys(apiKey: 'fixture-key', geminiApiKey: 'fixture-key-google',
        openrouterApiKey: 'fixture-key-router');
    expect(redactSecrets('fixture-key-google fixture-key-router fixture-key', keys: keys.secretValues),
        '[REDACTED] [REDACTED] [REDACTED]');
  });

  test('mid-session self and direction changes use fresh audio; revoked cloned playback is discarded', () {
    final p = _fixtures();
    fakeAsync((a) {
      final w = _Server(), clock = FakeClock(a), mic = FakeMic();
      final c = AppController(paths: p, clock: clock, backend: FakeAudio(clock), mic: (_) => mic, windows: true,
          stages: (k, s) => liveStages(k, s, open: w.sockets.open, http: w.http));
      expect(c.saveKeys((k) => k.saveProfile(
          apiKey: 'test', selfVoiceId: 'enrolled', voiceRightsConfirmedSelf: true)), isNull);
      c.setEngine(EngineChoice.qwenLive);
      unawaited(c.start());
      a.elapse(const Duration(seconds: 1));
      _expectVoice(w.to('zh'), 'Tina', null);
      mic.away = true;
      expect(w.sockets.opened, hasLength(2));
      c.setCloneSelfEnToZh(true);
      c.setDirectionFilter(_you);
      a.elapse(const Duration(milliseconds: 100));
      _expectVoice(w.to('zh'), 'enrolled', 'never');
      expect(w.to('zh').audioBytes, 0);
      final s = c.session!;
      s.playback.open('old-voice', Lang.zh);
      s.playback.add('old-voice', Uint8List(48000));
      expect(s.playback.unplayedMs(Lang.zh), greaterThan(0));
      c.setCloneSelfEnToZh(false);
      expect(s.playback.length(Lang.zh), 0);
      a.elapse(const Duration(milliseconds: 100));
      _expectVoice(w.to('zh'), 'Tina', null);
      c.setDirectionFilter(_both);
      a.elapse(const Duration(milliseconds: 100));
      expect(w.sockets.opened, hasLength(5)); // Two initially, two changes to self voice, then restoring Mandarin.
      unawaited(c.stop());
      a.elapse(const Duration(seconds: 3));
      c.dispose();
    });
  });

  for (final (locked, next, hasText) in [
    (true, _them, true), (false, _them, true), (false, _both, true), (false, _both, false),
  ]) {
    test('Chinese audio finishes when switching You to ${next.name}, locked=$locked, transcript=$hasText', () {
      final paths = _fixtures();
      _put(paths.ownKeys, {'dashscope_api_key': 'fixture', 'voice_rights_confirmed_self': true,
        if (locked) 'dashscope_self_voice_id': ' enrolled '});
      fakeAsync((a) {
        final clock = FakeClock(a), mic = FakeMic(), w = _Server();
        final audio = FakeAudio(clock);
        final c = AppController(paths: paths, clock: clock, backend: audio, mic: (_) => mic, windows: true,
            stages: (k, s) => liveStages(k, s, open: w.sockets.open, http: w.http));
        c..setEngine(EngineChoice.qwenLive)..setCloneSelfEnToZh(true)..setDirectionFilter(_you);
        unawaited(c.start());
        a.elapse(const Duration(seconds: 1));
        final session = c.session!, original = w.sockets.opened.toList(), en = w.to('zh');
        _expectVoice(en, locked ? 'enrolled' : 'Tina', locked ? 'never' : null);
        en.serve({'type': 'input_audio_buffer.speech_started', 'item_id': 'in', 'audio_start_ms': 100});
        en.serve({'type': 'input_audio_buffer.speech_stopped', 'item_id': 'in', 'audio_end_ms': 800});
        en.serve({'type': 'conversation.item.input_audio_transcription.completed',
            'item_id': 'in', 'transcript': 'Good morning.'});
        en.serve({'type': 'conversation.item.created', 'previous_item_id': 'in',
            'item': {'id': 'out', 'role': 'assistant'}});
        void sendText() => en.serve({'type': 'response.audio_transcript.done', 'item_id': 'out', 'transcript': '早上好。'});
        if (!locked && hasText) sendText();
        final chunk = base64Encode(Uint8List(48000)); // one second at 24 kHz, mono PCM16
        void sendAudio() => en.serve({'type': 'response.audio.delta', 'item_id': 'out', 'delta': chunk});
        void finishResponse() => en.serve({'type': 'response.done', 'item_id': 'out',
            'response': {'status': 'completed'}});
        sendAudio();
        if (!locked) {
          sendAudio(); // both seconds have arrived, but the second has not gone to the output
          if (next == _them) finishResponse();
        }
        a.elapse(const Duration(milliseconds: 50));
        final sentence = session.book.turns.single.sentences.single;
        expect(sentence.state, SentenceState.speaking);
        expect(audio.queuedMs(0), greaterThan(0));
        mic.away = true;
        if (next == _them) {
          c.toggleSingleMicDirection(); // F8
        } else {
          c.setDirectionFilter(next);
        }
        expect(session.directionFilter, next);
        expect(audio.clears[0], 0, reason: 'switching direction must not flush the sounding reply');
        if (locked) {
          c..setDirectionFilter(_both)..setDirectionFilter(_you);
          expect(original.every((s) => !s.closed), isTrue);
          sendText();
          sendAudio(); // the original response continues streaming after F8
          finishResponse();
        } else {
          if (next != _them) {
            expect(en.closedByClient, isFalse);
            if (!hasText) sendText();
            finishResponse();
          }
        }
        a.elapse(const Duration(milliseconds: 200));
        final current = w.to(!locked && next == _them ? 'en' : 'zh');
        _expectVoice(current, locked ? 'enrolled' : 'Tina', locked ? 'never' : null);
        if (!locked && next == _them) expect(current.audioBytes, 0, reason: 'a replacement receives fresh speech');
        if (!locked && next == _both) expect(current, same(en), reason: 'the enabled stock direction stays open');
        mic.away = false;
        a.elapse(const Duration(seconds: 2));
        expect(current.audioBytes, greaterThan(0));
        expect(w.sockets.opened, hasLength(locked ? 3 : 2));
        expect(session.reconnects, 0);
        expect(session.link.reconnects, 0);
        expect(audio.pushedMs, [2000, 0]);
        expect(audio.clears, [0, 0]);
        expect(audio.endTurns, [1, 0]);
        expect((sentence.state, sentence.reason, sentence.translation), (SentenceState.played, null, '早上好。'));
        unawaited(c.stop());
        a.elapse(const Duration(seconds: 3));
        c.dispose();
      });
    });
  }

  test('revoking consent after a direction change stops the retained clone and lets subsequent stock speech play', () {
    final paths = _fixtures();
    fakeAsync((a) {
      final w = _Server(), clock = FakeClock(a);
      final audio = FakeAudio(clock);
      final c = AppController(paths: paths, clock: clock, backend: audio, mic: (_) => FakeMic(), windows: true,
          stages: (k, s) => liveStages(k, s, open: w.sockets.open, http: w.http));
      expect(c.saveKey('fixture'), isNull);
      c..setEngine(EngineChoice.qwenLive)..setDirectionFilter(_them);
      unawaited(c.start());
      a.elapse(const Duration(seconds: 1));
      c.setOtherSpeakerConsent(true);
      a.elapse(const Duration(milliseconds: 100));
      final playback = c.session!.playback;
      playback..open('cloned', Lang.en)..add('cloned', Uint8List(48000))..end('cloned');
      c.setDirectionFilter(_both);
      a.elapse(const Duration(milliseconds: 100));
      playback..open('stock', Lang.en)..add('stock', Uint8List(24000))..end('stock');
      expect(playback.length(Lang.en), 2);
      c.setOtherSpeakerConsent(false);
      expect(playback.length(Lang.en), 1);
      expect(audio.clears, [0, 1]);
      a.elapse(const Duration(seconds: 1));
      expect(playback.length(Lang.en), 0);
      expect(audio.pushedMs, [0, 1500]);
      unawaited(c.stop());
      a.elapse(const Duration(seconds: 3));
      c.dispose();
    });
  });

  testWidgets('self rights, editable key fields and revocation after selecting another engine', (tester) async {
    screen(tester, const Size(1280, 800), scale: 1);
    final p = _fixtures(), clock = TesterClock(tester);
    _put(p.ownKeys, _profile);
    _put(p.settings, {'engine': 'qwen_live', 'clone_self_en_to_zh': true});
    final c = AppController(paths: p, clock: clock, backend: FakeAudio(clock), windows: true);
    addTearDown(c.dispose);
    await tester.pumpWidget(LiveTranslatorApp(controller: c));
    await press(tester, find.byTooltip('Settings'));
    expect(keyed('clone-self-switch'), findsNothing);
    expect(tester.widget<RadioListTile<bool>>(keyed('qwen-voice-enrolled')).enabled, isFalse);
    expect(find.text('Your voice to them: Stock voice (Rose)'), findsOneWidget);
    expect(tester.widget<SwitchListTile>(keyed('other-speaker-consent-switch')).onChanged, isNull);
    await press(tester, find.text('Keys'));
    expect(find.text('Key saved'), findsNWidgets(3));
    final save = find.widgetWithText(FilledButton, 'Save');
    await tester.ensureVisible(keyed('key-field'));
    await tester.enterText(keyed('key-field'), 'sk-sp-refused-fixture');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await wait(tester, 0.4);
    await press(tester, save);
    final refusal = find.text(KeyStore.tokenPlanRefused);
    final errorColor = AppTheme.of(tester.element(refusal)).errorText;
    expect(tester.widget<Text>(refusal).style?.color, errorColor);
    await press(tester, keyed('self-rights-checkbox'));
    await press(tester, keyed('keys-advanced-tile'));
    await press(tester, keyed('alibaba-region'));
    await press(tester, find.text('China (Beijing · No VPN)').last);
    for (final (name, value) in [('key-field', 'next-ali'), ('gemini-key-field', 'next-google'),
        ('openrouter-key-field', 'next-router'), ('stock-voice-field', 'Lily')]) {
      await tester.ensureVisible(keyed(name));
      await tester.enterText(keyed(name), value);
    }
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await wait(tester, 0.4);
    await press(tester, save);
    expect(tester.widget<Text>(find.text('Profile saved.')).style?.color, isNot(errorColor));
    expect(c.keys.secretValues, unorderedEquals(['next-ali', 'next-google', 'next-router']));
    expect([c.keys.workspaceId, c.keys.region, c.keys.stockVoice], ['', 'cn-beijing', 'Lily']);
    for (final name in ['key-field', 'gemini-key-field', 'openrouter-key-field', 'workspace-id-field']) {
      expect(tester.widget<TextField>(keyed(name)).controller!.text, '');
    }
    await press(tester, find.text('Models'));
    expect(find.text('Your voice to them: Enrolled voice (enrolled-fixture)'), findsOneWidget);
    await press(tester, keyed('qwen-voice-stock'));
    expect(find.text('Your voice to them: Stock voice (Lily)'), findsOneWidget);
    c.setEngine(EngineChoice.offlineDemo);
    await tester.pump();
    expect(keyed('qwen-voice-stock'), findsNothing);
    expect(c.otherSpeakerConsent, isFalse);
    expect(keyed('other-speaker-consent-switch'), findsNothing);
  });

  for (final (size, scale) in [(const Size(360, 640), 1.0), (const Size(320, 568), 2.0),
      (const Size(1280, 800), 1.0)]) {
    testWidgets('live consent explains a paused voice and updates as soon as it can clone at $size × $scale',
        (tester) async {
      screen(tester, size, scale: scale);
      final paths = _fixtures(), w = _Server(), clock = TesterClock(tester);
      final c = AppController(paths: paths, clock: clock, backend: FakeAudio(clock), mic: (_) => FakeMic(),
          windows: true, stages: (k, s) => liveStages(k, s, open: w.sockets.open, http: w.http));
      addTearDown(c.dispose);
      c..saveKeys((k) => k.saveProfile(apiKey: 'fixture', selfVoiceId: 'enrolled', voiceRightsConfirmedSelf: true))
        ..setEngine(EngineChoice.qwenLive);
      await tester.pumpWidget(LiveTranslatorApp(controller: c));
      await press(tester, keyed('start-stop'));
      await press(tester, find.byTooltip('Settings'));
      final consent = keyed('other-speaker-consent-switch'), note = keyed('other-consent-inactive-note');
      expect(note, findsNothing);
      await press(tester, consent);
      await press(tester, find.text('Yes, They Consented'));
      expect(tester.widget<SwitchListTile>(consent).value, isTrue);
      expect(find.text('Their voice to you: Stock voice (Tina)'), findsOneWidget);
      expect(note, findsOneWidget);
      final text = tester.widget<Text>(note), skin = AppTheme.of(tester.element(note));
      expect(text.data, 'In Both mode, select your enrolled voice or switch to Them to copy only their voice.');
      expect([skin.accentWarn, skin.errorText], contains(text.style?.color));
      await tester.ensureVisible(note);
      await tester.pump();
      expect(tester.getRect(note).left, greaterThanOrEqualTo(0));
      expect(tester.getRect(note).right, lessThanOrEqualTo(size.width));
      expect(w.sockets.opened, hasLength(2));
      await press(tester, keyed('qwen-voice-enrolled'));
      expect(note, findsNothing);
      expect(find.text('Their voice to you: Live voice clone (once)'), findsOneWidget);
      expect(w.sockets.opened, hasLength(4));
      _expectVoice(w.to('en'), 'default', 'once');
      _expectVoice(w.to('zh'), 'enrolled', 'never');
      c.setDirectionFilter(_you);
      await wait(tester, 0.3);
      expect(tester.widget<Text>(note).data,
          'Paused while direction is set to You only — switch to Them or Both to hear their voice.');
      await press(tester, keyed('qwen-voice-stock'));
      c.setDirectionFilter(_them);
      await wait(tester, 0.3);
      expect(note, findsNothing);
      expect(find.text('Their voice to you: Live voice clone (once)'), findsOneWidget);
      _expectVoice(w.to('en'), 'default', 'once');
      await press(tester, keyed('close-settings-sheet'));
      await press(tester, keyed('start-stop'));
      await wait(tester, 3);
      expect(tester.takeException(), isNull);
    });

    testWidgets('voice choices, live consent, and extended Keys at $size × $scale', (tester) async {
      screen(tester, size, scale: scale);
      final p = _fixtures(), w = _Server(), clock = TesterClock(tester);
      _put(p.ownKeys, {..._profile, 'dashscope_self_voice_id': '', 'voice_rights_confirmed_self': true});
      _put(p.settings, {'engine': 'qwen_live', 'other_speaker_consent': true});
      final c = AppController(paths: p, clock: clock, backend: FakeAudio(clock), mic: (_) => FakeMic(), windows: true,
          stages: (k, s) => liveStages(k, s, open: w.sockets.open, http: w.http));
      expect(c.otherSpeakerConsent, isFalse);
      await tester.pumpWidget(LiveTranslatorApp(controller: c));
      await press(tester, find.byTooltip('Settings'));
      expect(tester.widget<RadioListTile<bool>>(keyed('qwen-voice-enrolled')).enabled, isFalse);
      expect(find.text('Your voice to them: Stock voice (Rose)'), findsOneWidget);
      Future<void> choose(String dropdown, String option) async {
        final button = keyed(dropdown);
        expect(tester.widget<DropdownButton<String>>(button).menuWidth, size.width < 400 ? size.width - 16 : null);
        await press(tester, button);
        final item = find.text(option).last;
        final menu = tester.getRect(find.ancestor(of: item, matching: find.byType(ListView)));
        expect(menu.left, greaterThanOrEqualTo(0));
        expect(menu.right, lessThanOrEqualTo(size.width));
        await press(tester, item);
      }
      await choose('clone-frequency', 'always — adapt every turn');
      await press(tester, find.text('Set enrolled Voice ID in Keys'));
      await press(tester, keyed('keys-advanced-tile'));
      await choose('alibaba-region', 'China (Beijing · No VPN)');
      for (final name in ['key-field', 'gemini-key-field', 'openrouter-key-field']) {
        final field = tester.widget<TextField>(keyed(name));
        expect([field.obscureText, field.enableSuggestions, field.autocorrect, field.controller!.text],
            [true, false, false, '']);
      }
      expect(tester.widget<TextField>(keyed('workspace-id-field')).controller!.text, 'workspace-fixture');
      expect(tester.widget<TextField>(keyed('stock-voice-field')).controller!.text, 'Rose');
      expect(tester.widget<CheckboxListTile>(keyed('self-rights-checkbox')).value, isTrue);
      for (final label in ['Copy AI Notice', 'AI Disclosure', 'Mic Boost', 'Offline test mode', 'Reachability Check']) {
        expect(find.textContaining(label, skipOffstage: false), findsNothing);
      }
      await tester.ensureVisible(keyed('self-voice-id-field'));
      await tester.enterText(keyed('self-voice-id-field'), 'locked-test');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await wait(tester, 0.4);
      await press(tester, find.widgetWithText(FilledButton, 'Save'));
      expect(c.keys.secretValues, unorderedEquals(_secrets));
      expect(c.keys.region, 'cn-beijing');
      await press(tester, find.text('Models'));
      await press(tester, keyed('qwen-voice-enrolled'));
      expect(c.settingsStore.load().useEnrolledQwenVoice, isTrue);
      expect(find.text('Your voice to them: Enrolled voice (locked-test)'), findsOneWidget);
      await press(tester, keyed('close-settings-sheet'));
      c.setOtherSpeakerConsent(true);
      await press(tester, keyed('start-stop'));
      expect(c.otherSpeakerConsent, isFalse);
      final liveSession = c.session;
      await press(tester, size.width > 800 ? find.textContaining('Settings, Models & Glossary') :
          keyed('strip-engine-pill'));
      final consent = keyed('other-speaker-consent-switch');
      await press(tester, consent);
      expect(find.text('Clone Other Speaker Voice?'), findsOneWidget);
      await press(tester, find.text('Keep OFF'));
      expect(c.otherSpeakerConsent, isFalse);
      await press(tester, consent);
      await press(tester, find.text('Yes, They Consented'));
      expect(c.otherSpeakerConsent, isTrue);
      _expectVoice(w.to('zh'), 'locked-test', 'never');
      _expectVoice(w.to('en'), 'default', 'always');
      expect(p.settings.readAsStringSync(), isNot(contains('consent')));
      c.setEngine(EngineChoice.offlineDemo);
      await tester.pump();
      expect(keyed('qwen-voice-stock'), findsOneWidget, reason: 'running Qwen still controls the session');
      await press(tester, consent);
      expect(find.text('Clone Other Speaker Voice?'), findsNothing);
      _expectVoice(w.to('en'), 'Rose', null);
      expect(c.session, same(liveSession));
      await press(tester, find.text('Keys'));
      expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Save')).onPressed, isNull);
      await press(tester, find.text('Audio'));
      expect(tester.widget<OutlinedButton>(keyed('device-check')).onPressed, isNull);
      await press(tester, keyed('close-settings-sheet'));
      await press(tester, keyed('start-stop'));
      await wait(tester, 3);
      expect(tester.takeException(), isNull);
      c.dispose();
    });
  }
}
