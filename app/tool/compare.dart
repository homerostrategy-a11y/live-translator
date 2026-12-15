/// Section 7's comparison (PLAN-DETAIL.md): reads the journals of both apps' calls and prints the
/// same table for each call and for each app, the six counts in their units, the chance test, every
/// sentence with a green mark and the lines shown outside the rule. Where a count needs a recording
/// or a second hearing and there is none, it prints "not available", never 0. It reads files only:
/// it calls no provider and plays no sound.
///
/// From `app/`, with Flutter's Dart:
/// - `dart tool/compare.dart --v1 A.jsonl --v1 B.jsonl` counts two calls of Live Translator 1;
/// - `dart tool/compare.dart --v2 CALL.jsonl --replay R1.jsonl --replay R2.jsonl` counts a v2 call
///   with the journals of its silent replays through two other live recognizers (`tool/replay.dart`);
/// - after a `--v2`, also `--rehear HEARD.json` (the second hearings of `tool/rehear.dart`),
///   `--script SCRIPT.txt` (the sentences that were read, one per line), `--echo-person SAMPLE` (an echo drop in
///   the last second of the window, named by its `start_sample`, that the check by ear found to be a person; once
///   per drop; `SAMPLE:END` with its `end_sample` where two drops start on one sample), `--echo-own SAMPLE` (one
///   the check found to be the app's own voice; the same forms) and
///   `--rehear-list OUT.json` (writes the places that need a second hearing, for `tool/rehear.dart --list`; a new
///   file only, never over one that exists). Until every such drop is named by one of the two, the call's lost
///   speech is not available (with `--script` the script counts and needs no check).
///
/// Each `--replay` must name its recognizer (`models.recognizer`), each a different one, and a replay that names its
/// source (`replay_of`) must name the call's recording, or the source the call is itself a replay of; a `--rehear`
/// file must name this journal and its recording, and a recognizer other than the stand-in (`fake`), which hears
/// nothing.
///
/// The options after a `--v2` belong to that call, up to the next `--v1` or `--v2`. With calls of
/// both apps the chance test follows the two apps' tables.
library;

import 'dart:convert';
import 'dart:io';

import 'compare_checks.dart';
import 'compare_lost.dart' show EchoName;
import 'compare_table.dart';
import 'compare_v1.dart';
import 'compare_v2.dart';

/// One v2 call and its other hearings, as the command names them.
class V2Call {
  V2Call(this.journal);

  final File journal;
  final List<File> replays = [];
  final Set<EchoName> echoPeople = {}, echoOwn = {};
  File? rehear, script, rehearList;
}

/// The command's calls, checked: every file named exists.
({List<File> v1, List<V2Call> v2}) parseArgs(List<String> args) {
  final v1 = <File>[], v2 = <V2Call>[];
  for (var i = 0; i < args.length; i++) {
    final a = args[i];
    if (!a.startsWith('--')) throw FormatException('unexpected argument: $a');
    if (i + 1 >= args.length) throw FormatException('$a needs a value');
    final call = v2.isEmpty ? null : v2.last;
    if (a != '--v1' && a != '--v2' && call == null) {
      throw FormatException('$a belongs to a --v2 call; name the call first');
    }
    if (a == '--echo-person' || a == '--echo-own') {
      final parts = args[++i].split(':');
      final (start, end) = (int.tryParse(parts.first), parts.length == 2 ? int.tryParse(parts.last) : null);
      if (start == null || parts.length > 2 || (parts.length == 2 && end == null)) {
        throw FormatException('$a takes a start sample, or a start and an end sample (N:END), not ${args[i]}');
      }
      (a == '--echo-person' ? call!.echoPeople : call!.echoOwn).add((start, end));
      continue;
    }
    final file = File(args[++i]);
    if (a == '--rehear-list') {
      refuseExisting(a, file.path);
    } else if (!file.existsSync()) {
      throw FormatException('$a: no such file: ${file.path}');
    }
    switch (a) {
      case '--v1':
        v1.add(file);
      case '--v2':
        v2.add(V2Call(file));
      case '--replay':
        call!.replays.add(file);
      case '--rehear':
        call!.rehear = file;
      case '--script':
        call!.script = file;
      case '--rehear-list':
        call!.rehearList = file;
      default:
        throw FormatException('unknown option: $a');
    }
  }
  if (v1.isEmpty && v2.isEmpty) throw const FormatException('name at least one call with --v1 or --v2');
  return (v1: v1, v2: v2);
}

/// The whole report for the calls of [args]; a `--rehear-list` file is written on the way.
String compare(List<String> args) {
  final (:v1, :v2) = parseArgs(args);
  final b = StringBuffer();
  final v1Tables = [for (final f in v1) readV1(f)];
  final v2Tables = <CallTable>[];
  for (final c in v2) {
    final need = <Map<String, Object?>>[];
    final inputs = V2Inputs(
        replays: c.replays, rehear: c.rehear, script: c.script, echoPeople: c.echoPeople, echoOwn: c.echoOwn);
    v2Tables.add(readV2(c.journal, inputs: inputs, needHearing: need));
    final list = c.rehearList;
    if (list != null) {
      writeNew(list.path, '${const JsonEncoder.withIndent(' ').convert({
            'call': c.journal.uri.pathSegments.last,
            'sentences': need,
          })}\n');
      b.writeln('Places that need a second hearing (${need.length}) written to ${list.path}');
    }
  }
  for (final t in [...v1Tables, ...v2Tables]) {
    b
      ..write(t.render())
      ..writeln();
  }
  final apps = [
    if (v1Tables.isNotEmpty) CallTable.sum('v1', v1Tables),
    if (v2Tables.isNotEmpty) CallTable.sum('v2', v2Tables),
  ];
  for (final t in apps) {
    b
      ..write(t.render(full: false))
      ..writeln();
  }
  if (apps.length == 2) b.write(chanceTable(apps.first, apps.last));
  return b.toString();
}

void main(List<String> args) {
  if (args.contains('--help') || args.isEmpty) {
    stdout.writeln('Usage: see the top of tool/compare.dart');
    return;
  }
  try {
    stdout.write(compare(args));
  } on FormatException catch (e) {
    stderr.writeln('${e.message}\nUsage: see the top of tool/compare.dart');
    exit(64);
  }
}
