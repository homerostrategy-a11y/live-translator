/// Section 7's second hearing of single sentences (PLAN-DETAIL.md): each sentence on a list is cut
/// from the call's recording and heard by the non-realtime recognizer twice, once with the Mandarin
/// pin and once with the English pin. The result is a file that `tool/compare.dart --rehear` reads.
/// It never plays a sound.
///
/// From `app/`, with Flutter's Dart:
/// `dart tool/rehear.dart --wav RECORDING.wav --list LIST.json --out HEARD.json`
///
/// The list is the one `tool/compare.dart --rehear-list` writes: the `call` it was made from and
/// `sentences`, each with its `id`, `start_sample` and `end_sample` in the recording; a list that names
/// no call is refused. The output names that call, the recording and the recognizer, and is a new file:
/// the tool never writes over one. `tool/compare.dart` refuses the stand-in's output as evidence. A place that is not
/// wholly inside the recording is written as an error, not heard. Options: `--recognizer fake` (the
/// default: a stand-in that hears nothing, so the file says which places were asked) or `qwen3-asr-flash`,
/// which calls Alibaba with the app's key and is refused without `--live`; `--keys FILE` and
/// `--host classic|workspace` as in `tool/replay.dart`. Agents run it live only with Homer's word
/// naming Alibaba (README section 9).
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/providers/alibaba/alibaba.dart';
import 'package:live_translator_2/providers/alibaba/qwen_asr_flash.dart';
import 'package:live_translator_2/providers/transport.dart';
import 'package:live_translator_2/store/files.dart';

import 'compare_checks.dart' show refuseExisting, writeNew;
import 'replay.dart' show keysOf;
import 'replay_engine.dart' show readRecording;

/// The one non-realtime recognizer this tool can call.
const String liveRecognizer = 'qwen3-asr-flash';

/// The stand-in: it hears nothing with either pin.
class SilentRehearer implements Rehearer {
  @override
  Future<String> rehear(Uint8List pcm16, {required Lang pinned}) async => '';
}

/// The options, checked: a recording, a list and an output file; the real recognizer only with `--live`.
Map<String, String> parseArgs(List<String> args) {
  final o = <String, String>{};
  for (var i = 0; i < args.length; i++) {
    final a = args[i];
    if (!a.startsWith('--')) throw FormatException('unexpected argument: $a');
    final flag = a == '--live' || a == '--help';
    if (!flag && i + 1 >= args.length) throw FormatException('$a needs a value');
    o[a.substring(2)] = flag ? 'yes' : args[++i];
  }
  if (o.containsKey('help')) return o;
  for (final need in ['wav', 'list', 'out']) {
    if (o[need] == null) throw FormatException('give --$need');
  }
  refuseExisting('--out', o['out']!);
  final rec = o['recognizer'] ?? 'fake';
  if (rec != 'fake' && rec != liveRecognizer) throw FormatException('--recognizer takes fake or $liveRecognizer');
  if (rec != 'fake' && o['live'] == null) throw FormatException('$rec would call Alibaba; add --live');
  final host = o['host'] ?? 'classic';
  if (host != 'classic' && host != 'workspace') throw const FormatException('--host takes classic or workspace');
  return o;
}

/// The samples of one place of [pcm], from [start] to [end] (sample indices), within the recording.
Uint8List cut(Uint8List pcm, int start, int end) {
  final n = pcm.length ~/ 2;
  final (a, b) = (start.clamp(0, n), end.clamp(0, n));
  return Uint8List.sublistView(pcm, a * 2, (b < a ? a : b) * 2);
}

/// Hears each place of [list] in [pcm] with the Mandarin pin, then with the English pin. A hearing that fails, or a
/// blank answer of either pin, is written as an `error` with no text: it is not "nothing heard", and
/// `tool/compare.dart` leaves it unsettled. So is a place that is not wholly inside the recording (a short
/// recording): it is not heard at all.
Future<List<Map<String, Object?>>> rehearAll(
    Uint8List pcm, List<Map<String, Object?>> list, Rehearer recognizer, {List<String> secrets = const []}) async {
  final out = <Map<String, Object?>>[];
  final samples = pcm.length ~/ 2;
  for (final s in list) {
    final (start, end) = ((s['start_sample'] as num).toInt(), (s['end_sample'] as num).toInt());
    final entry = <String, Object?>{'id': '${s['id']}', 'start_sample': start, 'end_sample': end};
    if (start < 0 || end <= start || end > samples) {
      out.add(entry..['error'] = 'the place is not inside the recording ($samples samples)');
      continue;
    }
    final clip = cut(pcm, start, end);
    try {
      final (zh, en) = (await recognizer.rehear(clip, pinned: Lang.zh), await recognizer.rehear(clip, pinned: Lang.en));
      // The adapter gives a blank transcript as '' (no speech, for the app): here it is no hearing, as it was.
      if (zh.trim().isEmpty || en.trim().isEmpty) throw StateError('a blank transcript is no hearing');
      entry
        ..['zh'] = zh
        ..['en'] = en;
    } catch (e) {
      entry['error'] = redactSecrets('$e', keys: secrets);
    }
    out.add(entry);
  }
  return out;
}

/// The repository root: the first folder at or above the current one with `keys.example.json`.
Directory _root() {
  var root = Directory.current.absolute;
  while (!File(joinPath(root.path, 'keys.example.json')).existsSync() && root.parent.path != root.path) {
    root = root.parent;
  }
  return root;
}

/// The command's own run from its checked options, with [recognizer] in place of the one they name (tests).
Future<int> run(Map<String, String> o, {Rehearer? recognizer}) async {
  final pcm = readRecording(File(o['wav']!));
  final listed = jsonDecode(File(o['list']!).readAsStringSync()) as Map<String, Object?>;
  if (listed['call'] is! String || (listed['call'] as String).isEmpty) {
    throw FormatException('--list ${o['list']} names no call (`call`); make it with tool/compare.dart --rehear-list');
  }
  final list = (listed['sentences'] as List<Object?>).cast<Map<String, Object?>>();
  WireHttp? http;
  List<String> secrets = const [];
  if (recognizer == null && (o['recognizer'] ?? 'fake') == liveRecognizer) {
    final keys = keysOf(o, _root());
    if (!keys.hasKey) {
      stderr.writeln('No Alibaba key was found.');
      return 78;
    }
    http = IoHttp();
    secrets = keys.secretValues;
    recognizer = QwenAsrFlash(AlibabaEndpoint(keys.apiKey, workspaceId: keys.workspaceId,
        workspaceHost: o['host'] == 'workspace', profileSecrets: secrets), http);
  }
  try {
    final heard = await rehearAll(pcm, list, recognizer ?? SilentRehearer(), secrets: secrets);
    writeNew(o['out']!, '${const JsonEncoder.withIndent(' ').convert({
          'call': listed['call'],
          'recording': File(o['wav']!).uri.pathSegments.last,
          'recognizer': o['recognizer'] ?? 'fake',
          'pins': ['zh', 'en'],
          'sentences': heard,
        })}\n');
    stdout.writeln('${heard.length} places heard with both pins; ${heard.where((h) => h['error'] != null).length} '
        'failed. Written to ${o['out']}');
    return 0;
  } finally {
    http?.close();
  }
}

Future<void> main(List<String> args) async {
  final Map<String, String> o;
  try {
    o = parseArgs(args);
  } on FormatException catch (e) {
    stderr.writeln('${e.message}\nUsage: see the top of tool/rehear.dart');
    exit(64);
  }
  if (o.containsKey('help')) {
    stdout.writeln('Usage: see the top of tool/rehear.dart');
    return;
  }
  try {
    exit(await run(o));
  } on FormatException catch (e) {
    stderr.writeln('${e.message}\nUsage: see the top of tool/rehear.dart');
    exit(64);
  }
}
