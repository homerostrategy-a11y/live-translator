// Rule 7 and the table of parts in README section 3, held by the suite (P2h): lines of `lib` within 120 characters
// (and of `tool` and `test`, P1b-5), files within 600 lines, each part within its limit, the figure reader in one
// file, and `lib` within its limit. Lines are counted as written (no `dart format`), and a line's length in
// characters (runes: a Chinese character is one).
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// The line budget for bringing the first app's controls into v2.
const int libLimit = 18000;

const int maxLineChars = 120;
const int maxFileLines = 600;

/// Parts of the table counted in all.
const Map<String, int> partLimits = {'store/': 800, 'audio/': 400, 'ui/': 5000};

/// Files of the table with a limit of their own; `figure_roles.dart` only once it exists.
const Map<String, int> fileLimits = {
  'pipeline/clock.dart': 100,
  'pipeline/language.dart': 200,
  'pipeline/turns.dart': 400,
  'pipeline/playback.dart': 300,
  'pipeline/speaker_turn_arbiter.dart': 150,
  'pipeline/session.dart': 435,
  'pipeline/figures.dart': 600,
  'pipeline/figure_roles.dart': 250,
  'providers/openrouter/utterance_segmenter.dart': 280,
  'providers/openrouter/openrouter_set.dart': 250,
};

/// Each adapter file, in `providers/<vendor>/`.
const int adapterLimit = 400;

/// Each file of `tool/` (outside `lib`).
const int toolFileLimit = 300;

/// The Dart files under [root], by their path from [root] with `/`, as their lines.
Map<String, List<String>> dartFiles(String root) => {
      for (final f in Directory(root).listSync(recursive: true).whereType<File>())
        if (f.path.endsWith('.dart'))
          f.path.substring(root.length + 1).replaceAll(r'\', '/'): LineSplitter.split(f.readAsStringSync()).toList(),
    };

void main() {
  final lib = dartFiles('lib');

  /// The lines of [files] over 120 characters, as `path:line (length)`.
  List<String> longLines(String root, Map<String, List<String>> files) => [
        for (final MapEntry(key: path, value: lines) in files.entries)
          for (final (i, line) in lines.indexed)
            if (line.runes.length > maxLineChars) '$root/$path:${i + 1} (${line.runes.length})',
      ];

  test('no line of lib is over 120 characters', () {
    expect(longLines('lib', lib), isEmpty);
  });

  // README rule 7 holds for the tools and the tests too (P1b-5, from P1b-4's last check).
  test('no line of tool or test is over 120 characters', () {
    final tool = dartFiles('tool'), tests = dartFiles('test');
    expect([tool, tests].every((f) => f.isNotEmpty), isTrue);
    expect([...longLines('tool', tool), ...longLines('test', tests)], isEmpty);
  });

  test('no file of lib is over 600 lines', () {
    expect([for (final e in lib.entries) if (e.value.length > maxFileLines) '${e.key} (${e.value.length})'], isEmpty);
  });

  test('each part is within its limit in README section 3', () {
    final over = <String>[];
    for (final MapEntry(key: part, value: limit) in partLimits.entries) {
      final n = lib.entries.where((e) => e.key.startsWith(part)).fold(0, (n, e) => n + e.value.length);
      if (n > limit) over.add('$part $n of $limit');
    }
    for (final MapEntry(key: path, value: limit) in fileLimits.entries) {
      final n = lib[path]?.length ?? 0;
      if (n > limit) over.add('$path $n of $limit');
    }
    for (final e in lib.entries) {
      if (RegExp(r'^providers/[^/]+/').hasMatch(e.key) && e.value.length > adapterLimit) {
        over.add('${e.key} ${e.value.length} of $adapterLimit');
      }
    }
    expect(over, isEmpty);
  });

  test('no file of tool is over 300 lines', () {
    final tool = dartFiles('tool');
    expect(tool, isNotEmpty);
    expect([for (final e in tool.entries) if (e.value.length > toolFileLimit) '${e.key} (${e.value.length})'], isEmpty);
  });

  test('the figure reader is the one file pipeline/figures.dart', () {
    expect(lib.keys, contains('pipeline/figures.dart'));
    // Whole text, not line by line: a directive may break before its file name.
    final reader = lib['pipeline/figures.dart']!.join('\n');
    expect(RegExp(r'''(^|[;\n])\s*part\s+['"]''').hasMatch(reader), isFalse, reason: 'figures.dart has parts');
    final partOf = RegExp(r'''\bpart\s+of\s+(['"])([^'"]*/)?figures\.dart\1''');
    final parts = [for (final e in lib.entries) if (partOf.hasMatch(e.value.join('\n'))) e.key];
    expect(parts, isEmpty, reason: 'a file of lib is a part of the figure reader');
    final others = lib.keys.where((p) => RegExp(r'^pipeline/figure[^/]*\.dart$').hasMatch(p));
    const roles = 'pipeline/figure_roles.dart';
    final allowed = {'pipeline/figures.dart', if (lib.containsKey(roles)) roles};
    expect(others.toSet(), allowed, reason: 'only step 2 (figure_roles.dart) has a file of its own');
  });

  test("lib is within rule 7's limit", () {
    final n = lib.values.fold(0, (n, lines) => n + lines.length);
    expect(n, lessThanOrEqualTo(libLimit));
  });
}
