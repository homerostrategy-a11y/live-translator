import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/config/keys.dart';
import 'package:live_translator_2/config/paths.dart';
import 'package:live_translator_2/config/settings.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/ui/controller.dart';
import 'package:live_translator_2/ui/keys_tab.dart';

import 'fakes/scripted_file_ops.dart';

// Fake keys only: no real key is ever read by the tests.
const String fakeOwnKey = 'sk-fake-own-0000000000';
const String fakeV1Key = 'sk-fake-v1-1111111111';

File write(Directory dir, String relative, String text) {
  final f = File(joinPath(dir.path, relative.replaceAll('/', Platform.pathSeparator)));
  f.parent.createSync(recursive: true);
  FileOps().retry(() => f.writeAsStringSync(text));
  return f;
}

/// What [body] printed, or wrote straight to the standard output or error. An import must write nothing: a line
/// could hold the key.
List<String> printed(void Function() body) {
  final lines = <String>[];
  IOOverrides.runZoned(
    () => runZoned(body, zoneSpecification: ZoneSpecification(print: (_, _, _, line) => lines.add(line))),
    stdout: () => _Caught(lines),
    stderr: () => _Caught(lines),
  );
  return lines;
}

class _Caught implements Stdout {
  _Caught(this.lines);
  final List<String> lines;
  @override
  void write(Object? object) => lines.add('$object');
  @override
  void writeln([Object? object = '']) => lines.add('$object');
  @override
  void add(List<int> data) => lines.add(utf8.decode(data, allowMalformed: true));
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A file whose delete fails, or ([noLook]) whose first look fails.
class _FaultyFile implements File {
  _FaultyFile(this._real, {this.noLook = false});
  final File _real;
  bool noLook;
  @override
  String get path => _real.path;
  @override
  Directory get parent => _real.parent;
  @override
  Uint8List readAsBytesSync() => _real.readAsBytesSync();
  @override
  bool existsSync() => noLook ? throw const FileSystemException('no look (fake)') : _real.existsSync();
  @override
  String readAsStringSync({Encoding encoding = utf8}) => _real.readAsStringSync(encoding: encoding);
  @override
  void deleteSync({bool recursive = false}) => throw const FileSystemException('stuck (fake)');
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('lt2_config_'));
  tearDown(() => FileOps().delete(tmp));

  group('Paths', () {
    test('the repository root is found from the release exe folder, past Live Translator 1', () {
      final root = Directory(joinPath(tmp.path, 'live-translator-2'));
      write(root, 'keys.example.json', '{}');
      write(root, 'app/pubspec.yaml', 'name: live_translator_2\n');
      final release = Directory(
          joinPath(root.path, r'app/build/windows/x64/runner/Release'.replaceAll('/', Platform.pathSeparator)))
        ..createSync(recursive: true);
      // A folder that looks like a root but holds another app is passed over.
      write(release, 'keys.example.json', '{}');
      write(release, 'app/pubspec.yaml', 'name: live_translator\n');

      expect(AppPaths.findRepoRoot([release])?.path, root.absolute.path);
      expect(AppPaths.findRepoRoot([Directory(joinPath(root.path, 'app'))])?.path, root.absolute.path);
      expect(AppPaths.findRepoRoot([tmp]), isNull);

      final paths = AppPaths.inRepo(root);
      expect(paths.sessionsDir.path, joinPath(root.path, 'sessions'));
      expect(paths.ownKeys.path, joinPath(root.path, 'keys.local.json'));
      expect(paths.v1Keys!.path, joinPath(joinPath(tmp.path, 'live-translator'), 'keys.local.json'));
    });
  });

  group('Keys', () {
    late File own;
    late File v1;
    setUp(() {
      own = File(joinPath(tmp.path, 'keys.local.json'));
      v1 = File(joinPath(joinPath(tmp.path, 'live-translator'), 'keys.local.json'));
    });

    test('the app reads its own key first, then Live Translator 1\'s', () {
      write(tmp, 'live-translator/keys.local.json', jsonEncode({'dashscope_api_key': fakeV1Key}));
      final store = KeyStore(own, v1File: v1);
      expect([store.load().apiKey, store.load().source, store.load().region],
          [fakeV1Key, KeySource.liveTranslator1, 'cn-beijing']);
      own.writeAsStringSync(jsonEncode({'dashscope_api_key': fakeOwnKey, 'dashscope_region': 'cn-beijing'}));
      expect([store.load().apiKey, store.load().source], [fakeOwnKey, KeySource.own]);
      expect(KeyStore(File(joinPath(tmp.path, 'none.json'))).load().hasKey, isFalse);
    });

    test('saving a key writes only the app\'s own file; Live Translator 1\'s is never written', () {
      final v1File = write(tmp, 'live-translator/keys.local.json',
          jsonEncode({'dashscope_api_key': fakeV1Key, 'dashscope_workspace_id': 'ws-fake'}));
      final before = v1File.readAsBytesSync();
      final changed = v1File.lastModifiedSync();
      final store = KeyStore(own, v1File: v1);
      store.save(fakeOwnKey);
      expect(jsonDecode(own.readAsStringSync()), {'dashscope_api_key': fakeOwnKey, 'dashscope_region': 'cn-beijing'});
      expect(v1File.readAsBytesSync(), before);
      expect(v1File.lastModifiedSync(), changed);
      expect(store.load().source, KeySource.own);
    });

    test('clearing one provider overrides typed text and preserves the other keys and voice settings', () {
      final store = KeyStore(own);
      store.saveProfile(apiKey: fakeOwnKey, geminiApiKey: 'fake-google', openrouterApiKey: 'fake-router',
          workspaceId: 'workspace', stockVoice: 'Rose');
      expect(store.load().secretValues, unorderedEquals([fakeOwnKey, 'workspace', 'fake-google', 'fake-router']));
      store.saveProfile(clearGemini: true, geminiApiKey: 'discard', openrouterApiKey: ' ');
      final first = KeyStore(own).load();
      expect((first.hasGeminiKey, first.geminiApiKey, first.openrouterApiKey), (false, '', 'fake-router'));
      store.saveProfile(clearOpenRouter: true, openrouterApiKey: 'discard');
      final last = KeyStore(own).load();
      expect((last.hasOpenRouterKey, last.openrouterApiKey, last.hasGeminiKey), (false, '', false));
      expect((last.apiKey, last.workspaceId, last.stockVoice), (fakeOwnKey, 'workspace', 'Rose'));
      final saved = jsonDecode(own.readAsStringSync()) as Map<String, Object?>;
      expect([saved['gemini_api_key'], saved['openrouter_api_key']], ['', '']);
    });

    test('a local Gemini clear leaves the read-only v1 Alibaba key available across profile edits', () {
      final original = jsonEncode({'dashscope_api_key': fakeV1Key, 'gemini_api_key': 'fake-google'});
      v1.parent.createSync(recursive: true);
      v1.writeAsStringSync(original);
      own.writeAsStringSync('{"gemini_api_key":""}');
      final store = KeyStore(own, v1File: v1);
      final inherited = store.load();
      expect((inherited.source, inherited.apiKey, inherited.hasGeminiKey),
          (KeySource.liveTranslator1, fakeV1Key, false));
      store.saveProfile(stockVoice: 'Rose');
      final saved = store.load();
      expect((saved.source, saved.apiKey, saved.hasGeminiKey, saved.stockVoice),
          (KeySource.own, fakeV1Key, false, 'Rose'));
      store.saveProfile(clearAlibaba: true);
      final again = KeyStore(own, v1File: v1).load();
      expect((again.source, again.apiKey, again.hasGeminiKey), (KeySource.liveTranslator1, fakeV1Key, false));
      expect(v1.readAsStringSync(), original);
    });

    test('clearing inherited Gemini then local Alibaba falls back only to v1 Alibaba', () {
      v1.parent.createSync(recursive: true);
      v1.writeAsStringSync(jsonEncode({'dashscope_api_key': fakeV1Key, 'gemini_api_key': 'fake-google'}));
      final store = KeyStore(own, v1File: v1);
      expect(store.load().hasGeminiKey, isTrue);
      store.saveProfile(clearGemini: true);
      expect(store.load().source, KeySource.own);
      store.saveProfile(clearAlibaba: true);
      final keys = store.load();
      expect((keys.source, keys.apiKey, keys.hasKey, keys.hasGeminiKey),
          (KeySource.liveTranslator1, fakeV1Key, true, false));
    });

    test('revoked voice rights survive clearing both keys, falling back to v1 and editing the profile', () {
      v1.parent.createSync(recursive: true);
      v1.writeAsStringSync(jsonEncode({
        'dashscope_api_key': fakeV1Key,
        'gemini_api_key': 'fake-google',
        'dashscope_self_voice_id': 'enrolled',
        'voice_rights_confirmed_self': true,
      }));
      final store = KeyStore(own, v1File: v1);
      expect(store.load().voiceRightsConfirmedSelf, isTrue);
      store.saveProfile(clearAlibaba: true, voiceRightsConfirmedSelf: false);
      store.saveProfile(clearGemini: true);
      final fallback = store.load();
      expect((fallback.source, fallback.hasKey, fallback.hasGeminiKey), (KeySource.liveTranslator1, true, false));
      expect(fallback.selfVoiceId, 'enrolled');
      expect(fallback.voiceRightsConfirmedSelf, isFalse);
      store.saveProfile(stockVoice: 'Rose');
      final saved = KeyStore(own, v1File: v1).load();
      expect((saved.source, saved.hasGeminiKey, saved.voiceRightsConfirmedSelf), (KeySource.own, false, false));
    });

    test('an OpenRouter clear survives adopting Gemini from v1 and then clearing it', () {
      v1.parent.createSync(recursive: true);
      v1.writeAsStringSync('{"gemini_api_key":"fake-google","openrouter_api_key":"fake-router"}');
      own.writeAsStringSync('{"openrouter_api_key":""}');
      final store = KeyStore(own, v1File: v1);
      final keys = store.load();
      expect((keys.source, keys.geminiApiKey, keys.hasOpenRouterKey),
          (KeySource.liveTranslator1, 'fake-google', false));
      store.saveProfile(stockVoice: 'Rose');
      expect(store.load().source, KeySource.own);
      store.saveProfile(clearGemini: true);
      expect(KeyStore(own, v1File: v1).load().hasAnyKey, isFalse);
    });

    test('clearing the last keys keeps them cleared across reloads and edits with a read-only v1 profile', () {
      const original = '{"gemini_api_key":"fake-google","openrouter_api_key":"fake-router"}';
      v1.parent.createSync(recursive: true);
      v1.writeAsStringSync(original);
      final store = KeyStore(own, v1File: v1);
      expect(store.load().source, KeySource.liveTranslator1);
      store.saveProfile(clearGemini: true, clearOpenRouter: true);
      expect(store.load().hasAnyKey, isFalse);
      store.saveProfile(stockVoice: 'Rose');
      expect(KeyStore(own, v1File: v1).load().hasAnyKey, isFalse);
      expect(v1.readAsStringSync(), original);
    });

    for (final (name, key) in [('Gemini', 'gemini-key-field'), ('OpenRouter', 'openrouter-key-field')]) {
      testWidgets('Clear $name key disables and resets its field and persists only on Save', (tester) async {
        final paths = AppPaths.inFolder(tmp, Directory(joinPath(tmp.path, 'history')));
        final c = AppController(paths: paths, ops: FileOps());
        addTearDown(c.dispose);
        var dirty = false;
        await tester.pumpWidget(MaterialApp(home: Scaffold(body: SingleChildScrollView(
            child: KeysProfileForm(controller: c, onDirtyChanged: (value) => dirty = value)))));
        final field = find.byKey(ValueKey(key)), clear = find.text('Clear $name key');
        Future<void> tap(Finder target) async {
          await tester.ensureVisible(target);
          await tester.tap(target);
          await tester.pumpAndSettle();
        }
        final save = find.widgetWithText(FilledButton, 'Save');
        expect(clear, findsNothing);
        await tester.enterText(field, 'fake-key');
        await tap(save);
        expect(c.keys.hasAnyKey, isTrue);
        expect(dirty, isFalse);
        await tester.enterText(field, 'discard');
        await tap(clear);
        final disabled = tester.widget<TextField>(field);
        expect((disabled.enabled, disabled.controller!.text, dirty), (false, '', true));
        expect(c.keyStore.load().hasAnyKey, isTrue);
        await tap(clear);
        expect(dirty, isFalse);
        await tap(clear);
        expect(dirty, isTrue);
        await tap(save);
        expect((c.keys.hasGeminiKey, c.keys.hasOpenRouterKey, c.keyStore.load().hasAnyKey), (false, false, false));
        expect(clear, findsNothing);
        expect((tester.widget<TextField>(field).enabled, dirty), (true, false));
      });
    }

    test('a Token Plan key is refused', () {
      final store = KeyStore(own);
      expect(() => store.save('sk-sp-fake-token-plan'), throwsFormatException);
      expect(own.existsSync(), isFalse);
    });

    test('a Token Plan key in a keys file is refused as in Settings: not loaded, and said without the key', () {
      const tokenPlan = 'sk-sp-fake-token-plan';
      own.writeAsStringSync(jsonEncode({'dashscope_api_key': tokenPlan}));
      final store = KeyStore(own, v1File: v1);
      expect(store.load().hasKey, isFalse);
      expect(store.lastError,
          allOf(contains('Token Plan keys (sk-sp-...) are not allowed'), isNot(contains(tokenPlan))));
      // The same in Live Translator 1's file, which is only read.
      FileOps().delete(own);
      write(tmp, 'live-translator/keys.local.json', jsonEncode({'dashscope_api_key': tokenPlan}));
      expect([store.load().hasKey, store.lastError], [false, contains('Token Plan')]);
      // A Model Studio key in the app's own file is used, and nothing is left to say.
      store.save(fakeOwnKey);
      expect([store.load().apiKey, store.load().source, store.lastError], [fakeOwnKey, KeySource.own, null]);
    });

    test('a damaged keys file is left as it is and its text never shows in the error', () {
      own.writeAsStringSync('{"dashscope_api_key": "$fakeOwnKey"');
      final store = KeyStore(own, v1File: v1);
      expect(store.load().hasKey, isFalse);
      expect(store.lastError, isNot(contains(fakeOwnKey)));
      expect(() => store.save('sk-fake-new-2222222222'), throwsFormatException);
      expect(own.readAsStringSync(), '{"dashscope_api_key": "$fakeOwnKey"');
    });

    test('a damaged or unreadable local profile blocks v1 fallback without exposing either key', () {
      v1.parent.createSync(recursive: true);
      v1.writeAsStringSync(jsonEncode({'dashscope_api_key': fakeV1Key}));
      own.writeAsStringSync('{"dashscope_api_key": "$fakeOwnKey"');
      for (final local in [own, _FaultyFile(own, noLook: true)]) {
        final store = KeyStore(local, v1File: v1);
        expect(store.load().hasAnyKey, isFalse);
        expect(store.lastError, isNotNull);
        expect(store.lastError, isNot(anyOf(contains(fakeOwnKey), contains(fakeV1Key))));
      }
    });

    test('USB takes only the eight v1 profile fields and deletes the dropped copy', () {
      final drop = write(tmp, 'external/keys.local.json', jsonEncode({
        'dashscope_api_key': ' $fakeV1Key ',
        'dashscope_workspace_id': 'ws-fake-3333',
        'dashscope_stock_voice': ' Rose ',
        'dashscope_self_voice_id': ' enrolled-fixture ',
        'voice_rights_confirmed_self': false,
        'gemini_api_key': 'fake-google',
        'openrouter_api_key': 'fake-router',
        'unknown': 'never-import',
      }));
      final store = KeyStore(own, dropFile: drop);
      expect(printed(() => expect(store.importDropped(), isTrue)), isEmpty);
      expect([drop.existsSync(), store.lastError], [false, null]);
      expect([store.load().hasKey, store.lastError], [true, null], reason: 'a taken file leaves no note');
      expect(jsonDecode(own.readAsStringSync()), {
        'dashscope_region': 'cn-beijing', 'dashscope_api_key': fakeV1Key, 'dashscope_workspace_id': 'ws-fake-3333',
        'dashscope_stock_voice': 'Rose', 'dashscope_self_voice_id': 'enrolled-fixture',
        'voice_rights_confirmed_self': false, 'gemini_api_key': 'fake-google', 'openrouter_api_key': 'fake-router',
      });
      final keys = store.load();
      expect([keys.apiKey, keys.workspaceId, keys.source], [fakeV1Key, 'ws-fake-3333', KeySource.own]);
      // Nothing is dropped now: nothing happens and the key stays. The same with no drop folder at all.
      expect([store.importDropped(), KeyStore(own).importDropped(), store.load().apiKey], [false, false, fakeV1Key]);
    });

    test('a dropped file replaces all known fields as one set and keeps the own file\'s other fields', () {
      own.writeAsStringSync(jsonEncode({
        'dashscope_api_key': fakeOwnKey,
        'dashscope_region': 'old-region',
        'dashscope_workspace_id': 'ws-old',
        'gemini_api_key': 'old-google', 'openrouter_api_key': 'old-router', 'dashscope_self_voice_id': 'old-enrolled',
        'dashscope_stock_voice': 'old-stock', 'voice_rights_confirmed_self': false,
        'n': 1,
      }));
      final drop = write(tmp, 'external/keys.local.json', jsonEncode({'dashscope_api_key': fakeV1Key}));
      expect(KeyStore(own, dropFile: drop).importDropped(), isTrue);
      // The old workspace id belonged to the old key: it does not stay beside the new one.
      expect(jsonDecode(own.readAsStringSync()),
          {'n': 1, 'dashscope_region': 'cn-beijing', 'dashscope_api_key': fakeV1Key});
    });

    test('a dropped file that is unreadable, has no key or has a Token Plan key is deleted and changes nothing', () {
      for (final text in [
        'not json',
        '[]',
        jsonEncode({'dashscope_api_key': ' '}),
        jsonEncode({'gemini_api_key': true, 'openrouter_api_key': 27}),
        jsonEncode({'dashscope_api_key': 'sk-sp-fake-token-plan', 'gemini_api_key': 'fake-google'}),
        jsonEncode({'dashscope_api_key': 'sk-sp-fake-token-plan'}),
        jsonEncode({'dashscope_api_key': false}),
        jsonEncode({'dashscope_api_key': 7, 'dashscope_workspace_id': 'ws-fake-3333'}),
        jsonEncode({'dashscope_api_key': <String, Object?>{}}),
        '{"dashscope_api_key": "$fakeV1Key", "dashscope_workspace_id": "ws-fake-3333"',
      ]) {
        own.writeAsStringSync(jsonEncode({'dashscope_api_key': fakeOwnKey}));
        final drop = write(tmp, 'external/keys.local.json', text);
        final store = KeyStore(own, dropFile: drop);
        final lines = printed(() => expect([store.importDropped(), drop.existsSync()], [false, false], reason: text));
        expect([lines, store.lastError], [<String>[], null], reason: text);
        expect(jsonDecode(own.readAsStringSync()), {'dashscope_api_key': fakeOwnKey}, reason: text);
        // Settings is told, with the fixed text, until a key is pasted.
        expect([store.load().apiKey, store.lastError], [fakeOwnKey, KeyStore.dropNotTaken], reason: text);
        store.save(fakeOwnKey);
        expect([store.load().apiKey, store.lastError], [fakeOwnKey, null], reason: text);
      }
    });

    test('a dropped file is deleted, not taken, while the own file is damaged or cannot be written', () {
      own.writeAsStringSync('{"dashscope_api_key": "$fakeOwnKey"');
      var drop = write(tmp, 'external/keys.local.json', jsonEncode({'dashscope_api_key': fakeV1Key}));
      final store = KeyStore(own, dropFile: drop);
      expect(printed(() => expect(store.importDropped(), isFalse)), isEmpty);
      expect(store.lastError, isNot(anyOf(contains(fakeOwnKey), contains(fakeV1Key))));
      expect([drop.existsSync(), own.readAsStringSync()], [false, '{"dashscope_api_key": "$fakeOwnKey"']);
      // A busy file on every attempt: nothing is taken, nothing is thrown at the start, and the copy still goes.
      FileOps().delete(own);
      drop = write(tmp, 'external/keys.local.json', jsonEncode({'dashscope_api_key': fakeV1Key}));
      var full = true;
      final busy = ScriptedFileOps(pause: (_) {}, beforeAttempt: (_) {
        if (full) throw const FileSystemException('busy (fake)');
      });
      final refused = KeyStore(own, dropFile: drop, ops: busy);
      expect(printed(() => expect(refused.importDropped(), isFalse)), isEmpty);
      expect([drop.existsSync(), own.existsSync(), refused.lastError], [false, false, null]);
      expect([refused.load().hasKey, refused.lastError], [false, KeyStore.dropNotTaken]);
      // A save that fails keeps the note; a later file that is taken ends it.
      expect(() => refused.save(fakeOwnKey), throwsA(isA<FileSystemException>()));
      expect([refused.load().hasKey, refused.lastError], [false, KeyStore.dropNotTaken]);
      full = false;
      write(tmp, 'external/keys.local.json', jsonEncode({'dashscope_api_key': fakeV1Key}));
      expect([refused.importDropped(), refused.load().apiKey, refused.lastError], [true, fakeV1Key, null]);
    });

    test('a key pasted after a USB import does not keep the imported workspace id; the same key again does', () {
      final drop = write(tmp, 'external/keys.local.json',
          jsonEncode({'dashscope_api_key': fakeV1Key, 'dashscope_workspace_id': 'ws-fake-3333'}));
      final store = KeyStore(own, dropFile: drop);
      expect(store.importDropped(), isTrue);
      store.save(' $fakeV1Key ');
      expect(store.load().workspaceId, 'ws-fake-3333');
      store.save(fakeOwnKey);
      expect([store.load().apiKey, store.load().workspaceId], [fakeOwnKey, '']);
      expect(jsonDecode(own.readAsStringSync()), {'dashscope_region': 'cn-beijing', 'dashscope_api_key': fakeOwnKey});
    });

    test('a dropped region is taken, trimmed; a workspace id that is not a string is not taken', () {
      final drop = write(tmp, 'external/keys.local.json', jsonEncode(
          {'dashscope_api_key': fakeV1Key, 'dashscope_region': ' fake-region ', 'dashscope_workspace_id': 7}));
      expect(KeyStore(own, dropFile: drop).importDropped(), isTrue);
      expect(jsonDecode(own.readAsStringSync()), {'dashscope_region': 'fake-region', 'dashscope_api_key': fakeV1Key});
      write(tmp, 'external/keys.local.json', jsonEncode({'dashscope_api_key': fakeV1Key, 'dashscope_region': 7}));
      expect(KeyStore(own, dropFile: drop).importDropped(), isTrue);
      expect(jsonDecode(own.readAsStringSync()), {'dashscope_region': 'cn-beijing', 'dashscope_api_key': fakeV1Key});
    });

    test('a dropped copy that cannot be deleted, or looked at, does not stop the start; Settings gets fixed text', () {
      final real = write(tmp, 'external/keys.local.json',
          jsonEncode({'dashscope_api_key': fakeV1Key, 'dashscope_workspace_id': 'ws-fake-3333'}));
      final store = KeyStore(own, dropFile: _FaultyFile(real));
      expect(printed(() => expect(store.importDropped(), isTrue)), isEmpty);
      expect([store.load().apiKey, store.lastError, real.existsSync()], [fakeV1Key, KeyStore.dropNotDeleted, true]);
      for (final fixed in [KeyStore.dropNotDeleted, KeyStore.dropNotTaken]) {
        expect(fixed, allOf(contains('keys file put in over USB'), isNot(anyOf(contains('sk-'), contains('ws-')))));
      }
      // A copy left behind is said beside the own file's own message, not instead of it.
      own.writeAsStringSync('{"dashscope_api_key": "$fakeOwnKey"');
      final both = KeyStore(own, dropFile: _FaultyFile(real));
      expect([both.importDropped(), both.load().hasKey], [false, false]);
      expect(both.lastError, allOf(contains('is not a JSON object'), endsWith(KeyStore.dropNotDeleted)));
      expect(both.lastError, isNot(anyOf(contains(fakeOwnKey), contains(fakeV1Key), contains('ws-fake'))));
      // A first look that throws: nothing is taken and nothing is thrown at the start.
      FileOps().delete(own);
      final blind = KeyStore(own, dropFile: _FaultyFile(real, noLook: true));
      expect(printed(() => expect(blind.importDropped(), isFalse)), isEmpty);
      expect([blind.load().hasKey, blind.lastError, own.existsSync()], [false, null, false]);
    });

    test('outside the repository the drop file is in the external folder; without one there is none', () {
      final private = Directory(joinPath(tmp.path, 'private')), external = Directory(joinPath(tmp.path, 'external'));
      final phone = AppPaths.outsideRepo(private, external);
      expect([phone.droppedKeys!.path, phone.sessionsDir.path, phone.ownKeys.path], [
        joinPath(external.path, 'keys.local.json'),
        joinPath(external.path, 'sessions'),
        joinPath(private.path, 'keys.local.json'),
      ]);
      final none = AppPaths.outsideRepo(private, null);
      expect([none.droppedKeys, none.sessionsDir.path], [null, joinPath(private.path, 'sessions')]);
      expect(AppPaths.inRepo(tmp).droppedKeys, isNull);
    });
  });

  group('Glossary', () {
    test('reload and save share a byte-identical backup, then only the fifth slot rotates', () {
      final file = write(tmp, 'glossary.json', '{1'), store = GlossaryStore(file);
      File backup(int n) => File('${file.path}.corrupt${n == 1 ? '' : '.$n'}');
      store.load();
      store.load();
      store.save({'tea': '茶'});
      expect(backup(1).readAsStringSync(), '{1');
      expect(backup(2).existsSync(), isFalse);
      for (final n in [2, 3, 4, 5, 6, 2]) {
        file.writeAsStringSync('{$n');
        expect(store.load(), isEmpty);
        store.save({'tea': '茶'});
        expect(backup(n > 5 ? 5 : n).readAsStringSync(), '{$n');
      }
      expect([for (var n = 1; n <= 5; n++) backup(n).readAsStringSync()], ['{1', '{2', '{3', '{4', '{6']);
      expect(backup(6).existsSync(), isFalse);
      expect(store.load(), {'tea': '茶'});
    });

    test('an inaccessible glossary at startup is preserved even when readable again at save', () {
      const original = '{"description":"Keep","phrases":{"invoice":"发票"}}';
      final file = _FaultyFile(write(tmp, 'glossary.json', original), noLook: true);
      final store = GlossaryStore(file);
      expect(store.load(), isEmpty);
      expect(store.lastError, contains('left in place'));
      file.noLook = false;
      store.save({'deposit': '定金'});
      expect(File('${file.path}.corrupt').readAsStringSync(), original);
      expect(store.lastError, isNull);
      store.save({'cake': '蛋糕'});
      expect(File('${file.path}.corrupt.2').existsSync(), isFalse);
      expect(store.load(), {'cake': '蛋糕'});
    });

    test('a second damaged glossary gets a numbered backup without replacing the first', () {
      final file = write(tmp, 'glossary.json', '{"first":');
      final store = GlossaryStore(file);
      expect(store.load(), isEmpty);
      file.writeAsStringSync('{"second":');
      store.save({'invoice': '发票'});
      expect(File('${file.path}.corrupt').readAsStringSync(), '{"first":');
      expect(File('${file.path}.corrupt.2').readAsStringSync(), '{"second":');
      expect(store.load(), {'invoice': '发票'});
    });

    test('reads and writes Live Translator 1\'s format and keeps its description', () {
      final f = write(tmp, 'glossary.json',
          jsonEncode({'description': 'My terms.', 'phrases': {'invoice': '发票', ' deposit ': ' 定金 ', 'empty': ''}}));
      final store = GlossaryStore(f);
      expect(store.load(), {'invoice': '发票', 'deposit': '定金'});
      store.save({'invoice': '发票', 'trade fair': '展会'});
      expect(jsonDecode(f.readAsStringSync()), {
        'description': 'My terms.',
        'phrases': {'invoice': '发票', 'trade fair': '展会'},
      });
    });

    test('a flat object of pairs is read too, without its description', () {
      final f = write(tmp, 'glossary.json', jsonEncode({'description': 'Flat file.', 'invoice': '发票'}));
      expect(GlossaryStore(f).load(), {'invoice': '发票'});
    });

    test('the repository\'s glossary.example.json is in that format', () {
      final example = File(joinPath('..', 'glossary.example.json'));
      expect(example.existsSync(), isTrue);
      expect(GlossaryStore(example).load(), isNotEmpty);
    });
  });

  group('Settings', () {
    test('only an explicit opt-in records microphone audio, including on existing profiles', () {
      final paths = AppPaths.inFolder(tmp, Directory(joinPath(tmp.path, 'history')));
      final f = paths.settings;
      final store = SettingsStore(f);
      final fresh = store.load();
      expect([fresh.engine, fresh.saveSourceAudio, fresh.earSplit, store.lastError],
          [EngineChoice.qwenLive, false, EarSplit.zhLeft, null]);
      expect(AppSettings.fromJson({}).saveSourceAudio, isFalse);
      expect(AppSettings.fromJson({'save_source_audio': 'true'}).saveSourceAudio, isFalse);
      store.save(const AppSettings(earSplit: EarSplit.enLeft, outputDeviceId: 'dev-headset', saveSourceAudio: true));
      final back = store.load();
      expect([back.earSplit, back.outputDeviceId, back.saveSourceAudio], [EarSplit.enLeft, 'dev-headset', true]);
      f.writeAsStringSync('not json');
      const warning = 'Settings file could not be read; using Offline Demo with recording off. '
          'Review Settings before starting.';
      final safe = store.load();
      expect([safe.engine, safe.saveSourceAudio, store.lastError], [EngineChoice.offlineDemo, false, warning]);
      final c = AppController(paths: paths);
      expect([c.error, c.demoSelected, c.settings.saveSourceAudio], [warning, true, false]);
      expect(f.readAsStringSync(), 'not json');
      expect(c.saveSettings(safe), isNull);
      final saved = store.load();
      expect([c.settingsStore.lastError, c.error, saved.engine, saved.saveSourceAudio, store.lastError],
          [null, null, EngineChoice.offlineDemo, false, null]);
      c.dispose();
    });

    test('legacy speakers uses the responsive default, explicit speakers and other saved layouts survive', () {
      final old = AppSettings.fromJson({'transcript_view_mode': 'speakers'});
      expect([old.transcriptViewMode, old.transcriptViewModeFor(wide: false), old.transcriptViewModeFor(wide: true)],
          [null, TranscriptViewMode.bubbles, TranscriptViewMode.speakers]);
      expect(old.toJson().containsKey('transcript_view_mode_explicit'), isFalse);
      for (final mode in TranscriptViewMode.values) {
        final saved = AppSettings(transcriptViewMode: mode).toJson();
        expect([saved['transcript_view_mode'], saved['transcript_view_mode_explicit']], [mode.id, true]);
        expect(AppSettings.fromJson(saved).transcriptViewMode, mode);
        if (mode != TranscriptViewMode.speakers) {
          expect(AppSettings.fromJson({'transcript_view_mode': mode.id}).transcriptViewMode, mode);
        }
      }
    });

    test('the ear split maps to the native stereo modes', () {
      expect(EarSplit.values.map((e) => e.nativeMode), [1, 2, 0]);
    });
  });
}
