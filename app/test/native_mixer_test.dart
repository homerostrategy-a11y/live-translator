import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _source = 'packages/local_audio_stream';
const _build = '.dart_tool/native_mixer_test_build';

Iterable<Directory> _directories(String path) sync* {
  try {
    yield* Directory(path).listSync(followLinks: false).whereType<Directory>();
  } on FileSystemException {
    // Optional SDK or Visual Studio installation is absent or unreadable.
  }
}

Iterable<String> _candidates() sync* {
  final env = Platform.environment;
  final name = Platform.isWindows ? 'cmake.exe' : 'cmake';
  for (final entry in (env['PATH'] ?? '').split(Platform.isWindows ? ';' : ':')) {
    if (entry.trim().isNotEmpty) yield '${entry.trim().replaceAll('"', '')}/$name';
  }
  if (!Platform.isWindows) return;
  for (final root in {
    env['ProgramFiles(x86)'] ?? r'C:\Program Files (x86)',
    env['ProgramW6432'] ?? r'C:\Program Files',
    ?env['ProgramFiles'],
  }) {
    for (final version in _directories('$root/Microsoft Visual Studio')) {
      for (final edition in _directories(version.path)) {
        yield '${edition.path}/Common7/IDE/CommonExtensions/Microsoft/CMake/CMake/bin/$name';
      }
    }
  }
  if (env['LOCALAPPDATA'] case final local?) {
    for (final sdk in _directories('$local/Android/Sdk/cmake')) {
      yield '${sdk.path}/bin/$name';
    }
  }
}

Future<String> _run(String program, List<String> args) async {
  final result = await Process.run(program, args);
  expect(result.exitCode, 0, reason: '$program ${args.join(' ')}\n${result.stdout}\n${result.stderr}');
  return result.stdout as String;
}

File? _executable() {
  final name = Platform.isWindows ? 'mixer_prop_test.exe' : 'mixer_prop_test';
  return [File('$_build/Release/$name'), File('$_build/$name')].where((f) => f.existsSync()).firstOrNull;
}

bool _current(File? binary) {
  if (binary == null || !File('$_build/CMakeCache.txt').existsSync()) return false;
  final built = binary.lastModifiedSync();
  return const [
    'test/CMakeLists.txt', 'test/mixer_prop_test.cc', 'src/local_audio_stream.cc', 'src/local_audio_stream.h',
    'src/miniaudio/miniaudio.h',
  ].every((name) => !File('$_source/$name').lastModifiedSync().isAfter(built));
}

void main() {
  test('native mixer properties and queued AAudio reroutes', () async {
    final cmake = _candidates().where((path) => File(path).existsSync()).firstOrNull;
    if (cmake == null) return;
    if (!_current(_executable())) {
      await _run(cmake, ['-S', '$_source/test', '-B', _build, '-DCMAKE_BUILD_TYPE=Release']);
      await _run(cmake, ['--build', _build, '--config', 'Release', '--target', 'mixer_prop_test']);
    }
    final binary = _executable();
    expect(binary, isNotNull, reason: 'CMake did not produce mixer_prop_test in $_build');
    expect(await _run(binary!.absolute.path, const []), contains('PASS: mixer_prop_test'));
  }, timeout: const Timeout(Duration(minutes: 5)));
}
