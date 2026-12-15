import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../store/files.dart';

/// Where the app keeps its files.
///
/// Windows, in the repository: keys, settings and glossary at the repository root (all
/// gitignored), journals in `sessions/`, and Live Translator 1's keys next to it as a read-only
/// fallback. Android, or an exe outside the repository: the app's private folder; journals go to
/// the app's own external folder on Android so they can be copied off over USB. A keys file put
/// into that external folder over USB is taken in at the next start (`KeyStore.importDropped`).
class AppPaths {
  const AppPaths({
    required this.sessionsDir,
    required this.ownKeys,
    required this.settings,
    required this.glossary,
    this.v1Keys,
    this.droppedKeys,
  });

  factory AppPaths.inRepo(Directory root) {
    String at(String name) => joinPath(root.path, name);
    return AppPaths(
      sessionsDir: Directory(at('sessions')),
      ownKeys: File(at('keys.local.json')),
      v1Keys: File(joinPath(joinPath(root.parent.path, 'live-translator'), 'keys.local.json')),
      settings: File(at('settings.local.json')),
      glossary: File(at('glossary.json')),
    );
  }

  factory AppPaths.inFolder(Directory private, Directory sessions, {File? droppedKeys}) => AppPaths(
        sessionsDir: sessions,
        ownKeys: File(joinPath(private.path, 'keys.local.json')),
        settings: File(joinPath(private.path, 'settings.local.json')),
        glossary: File(joinPath(private.path, 'glossary.json')),
        droppedKeys: droppedKeys,
      );

  final Directory sessionsDir;
  final File ownKeys;

  /// Live Translator 1's `keys.local.json`; only ever read.
  final File? v1Keys;

  /// Android: where a keys file is put over USB for the first set-up. Taken in and deleted at the start.
  final File? droppedKeys;
  final File settings;
  final File glossary;

  /// The first folder at or above one of [starts] that holds `keys.example.json` and this app's
  /// `app/pubspec.yaml`. From the release exe (`app/build/windows/x64/runner/Release`) it is six
  /// folders up; from `flutter run` in `app/` it is one.
  static Directory? findRepoRoot(Iterable<Directory> starts, {int maxDepth = 10}) {
    for (final start in starts) {
      var dir = start.absolute;
      for (var i = 0; i <= maxDepth; i++) {
        final pubspec = File(joinPath(joinPath(dir.path, 'app'), 'pubspec.yaml'));
        if (File(joinPath(dir.path, 'keys.example.json')).existsSync() &&
            pubspec.existsSync() &&
            pubspec.readAsStringSync().contains('name: live_translator_2')) {
          return dir;
        }
        if (dir.parent.path == dir.path) break;
        dir = dir.parent;
      }
    }
    return null;
  }

  static Future<AppPaths> resolve() async {
    if (Platform.isWindows) {
      final root = findRepoRoot([File(Platform.resolvedExecutable).parent, Directory.current]);
      if (root != null) return AppPaths.inRepo(root);
    }
    final private = await getApplicationSupportDirectory();
    Directory? external;
    if (Platform.isAndroid) {
      try {
        external = await getExternalStorageDirectory();
      } catch (_) {}
    }
    return AppPaths.outsideRepo(private, external);
  }

  /// The folders outside the repository: the calls in [external] (on Android the app's own external folder, which
  /// USB reaches) and the USB drop file there too; with no such folder the calls in [private] and no drop file.
  /// The drop file is never in [private]: the import deletes what it reads, and the app's own keys file is there.
  factory AppPaths.outsideRepo(Directory private, Directory? external) =>
      AppPaths.inFolder(private, Directory(joinPath((external ?? private).path, 'sessions')),
          droppedKeys: external == null ? null : File(joinPath(external.path, 'keys.local.json')));
}
