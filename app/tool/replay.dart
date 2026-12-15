/// Headless replay (README section 6): a 16 kHz recording goes through a chosen set of stages at
/// real speed and never makes a sound. The call's journal goes to the output folder with a timing
/// table: per sentence the final text, the translated text and the first audio, in ms after the
/// end of speech.
///
/// From `app/`, with Flutter's Dart:
/// - `dart tool/replay.dart --manifest CLIPS/manifest.json` replays the benchmark clips, joined;
/// - `dart tool/replay.dart --wav RECORDING.wav` replays one recording.
///
/// The clips of a manifest are joined with `--pause-ms`: one pause (`6000`) or a pattern taken in
/// turn (`6000,30000,120000`), each two minutes at most; the default is 1500. With `--length-s`
/// (`1200` for 20 minutes) the clips repeat until the recording is that long.
///
/// Options: `--recognizer`, `--translator`, `--voice` (`fake`, the default, or a model id; the recognizer also one of
/// `tool/`'s, `fun-asr-realtime` or `qwen-audio-3.1-asr-flash-streaming`: `tool/replay_stages.dart`),
/// `--eos-ms 400`, `--speedups on|off`, `--out sessions/replay`, `--keys FILE`, `--glossary FILE`
/// (the default is the app's own `glossary.json` at the repository root, as in a call),
/// `--host classic|workspace|NAME` (the Alibaba endpoint, NAME a host of Model Studio; the workspace host needs
/// the workspace id in the keys file), `--wire FILE` (the live stages' wire, logged: `tool/wire_log.dart`)
/// and `--live`. A model id is refused without `--live`, which calls
/// Alibaba with the app's key. Agents run it live only with Homer's word naming Alibaba
/// (README section 9).
library;

import 'dart:io';

import 'package:live_translator_2/config/keys.dart';
import 'package:live_translator_2/config/settings.dart';
import 'package:live_translator_2/demo/demo.dart';
import 'package:live_translator_2/pipeline/clock.dart';
import 'package:live_translator_2/pipeline/session.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/pipeline/translation.dart';
import 'package:live_translator_2/pipeline/usage.dart';
import 'package:live_translator_2/providers/alibaba/alibaba.dart';
import 'chain/alibaba_set.dart';
import 'package:live_translator_2/store/files.dart';
import 'package:live_translator_2/store/journal.dart';

import 'replay_engine.dart';
import 'replay_stages.dart';
import 'wire_log.dart';

/// v1's latency names, all in ms after the end of speech: the final text, the translated text,
/// the first audio.
const List<String> timingColumns = [
  'id',
  'lang',
  'heard_final_ms',
  'first_text_ms',
  'first_audio_mixer_ms',
  'state',
  'early',
  'cost_cny',
  'heard_text',
];

List<List<Object?>> timingRows(CallRecord call) => [
      for (final s in call.sentences)
        [for (final c in timingColumns) c == 'early' ? (s['early_translation'] == true ? 'yes' : 'no') : s[c]],
    ];

String timingCsv(CallRecord call) {
  String cell(Object? v) {
    final t = '${v ?? ''}';
    return t.contains(RegExp('[",\n]')) ? '"${t.replaceAll('"', '""')}"' : t;
  }

  return [timingColumns, ...timingRows(call)].map((r) => '${r.map(cell).join(',')}\n').join();
}

/// The median and 95th percentile (nearest rank) of one latency, or null without sentences to count: every
/// sentence counts as [latencyOf] says (README section 6).
({int median, int p95})? spread(CallRecord call, String field) =>
    rankSpread([for (final s in call.sentences) ?latencyOf(s, field)]);

/// The table as text, for the console.
String timingText(CallRecord call) {
  final b = StringBuffer();
  for (final r in [timingColumns, ...timingRows(call)]) {
    b.writeln([
      for (var i = 0; i < r.length; i++) '${r[i] ?? '-'}'.padRight(i == r.length - 1 ? 0 : (i == 0 ? 8 : 6)),
    ].join(' '));
  }
  for (final f in ['heard_final_ms', 'first_text_ms', 'first_audio_mixer_ms']) {
    final s = spread(call, f);
    String show(int? ms) => ms == overLimit ? 'over the limit' : '${ms ?? '-'}';
    b.writeln('$f: median ${show(s?.median)}, p95 ${show(s?.p95)}');
  }
  final end = call.end;
  if (end?['cost_cny'] != null) b.writeln('cost: ${end!['cost_cny']} CNY, ${end['cost_cny_per_min']} CNY per minute');
  return b.toString();
}

/// A host name of Model Studio, Alibaba's model service: the key and the recording go to no other (not to Alibaba's
/// storage or another customer's service under aliyuncs.com).
const String _alibabaHost = r'^(dashscope(-[a-z0-9-]+)?|[a-z0-9-]+\.[a-z0-9-]+\.maas)\.aliyuncs\.com$';

/// The options, checked: one recording, model ids only with `--live`, and a host only of Alibaba's.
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
  if ((o['manifest'] == null) == (o['wav'] == null)) throw const FormatException('give --manifest or --wav');
  final models = [
    for (final stage in ['recognizer', 'translator', 'voice'])
      if ((o[stage] ?? 'fake') != 'fake') o[stage],
  ];
  if (models.isNotEmpty && o['live'] == null) {
    throw FormatException('${models.join(', ')} would call Alibaba; add --live');
  }
  final host = o['host'];
  if (host != null && host != 'classic' && host != 'workspace' && !RegExp(_alibabaHost).hasMatch(host)) {
    throw FormatException('--host takes classic, workspace or a host of Model Studio (dashscope.aliyuncs.com, '
        'dashscope-<region>.aliyuncs.com or <workspace id>.<region>.maas.aliyuncs.com), not "$host"');
  }
  if (o['manifest'] == null && (o['pause-ms'] != null || o['length-s'] != null)) {
    throw const FormatException('--pause-ms and --length-s join the clips of a --manifest');
  }
  pausesOf(o);
  lengthMsOf(o);
  return o;
}

/// The pauses between the clips of a manifest, in ms: `--pause-ms`, one value or a pattern.
List<int> pausesOf(Map<String, String> o) {
  final pauses = [for (final p in (o['pause-ms'] ?? '1500').split(',')) int.tryParse(p.trim()) ?? -1];
  if (pauses.any((p) => p < 0 || p > maxPauseMs)) {
    throw FormatException('--pause-ms takes pauses of 0 to $maxPauseMs ms, as 6000 or 6000,30000,120000');
  }
  return pauses;
}

/// The length the joined clips are repeated to, in ms: `--length-s`, or null for once.
int? lengthMsOf(Map<String, String> o) {
  final value = o['length-s'];
  if (value == null) return null;
  final seconds = int.tryParse(value) ?? 0;
  if (seconds <= 0) throw const FormatException('--length-s takes a whole number of seconds over 0');
  return seconds * 1000;
}

/// The repository root: the first folder at or above the current one with `keys.example.json`.
Directory _root() {
  var root = Directory.current.absolute;
  while (!File(joinPath(root.path, 'keys.example.json')).existsSync() && root.parent.path != root.path) {
    root = root.parent;
  }
  return root;
}

/// The app's key: the file of `--keys`, which must exist and has no fallback; without the option the app's own
/// file at the repository root, else Live Translator 1's, read only.
Keys keysOf(Map<String, String> o, Directory root) {
  final named = o['keys'];
  if (named != null && !File(named).existsSync()) throw FormatException('--keys: no such file: $named');
  final v1 = File(joinPath(joinPath(root.parent.path, 'live-translator'), 'keys.local.json'));
  return KeyStore(File(named ?? joinPath(root.path, 'keys.local.json')), v1File: named == null ? v1 : null).load();
}

/// The glossary of the replay: the file of `--glossary`, else the app's own `glossary.json` in [root], as a call
/// on this PC reads it; without that file there is none.
Map<String, String> glossaryOf(Map<String, String> o, Directory root) {
  final named = o['glossary'];
  if (named != null && !File(named).existsSync()) throw FormatException('--glossary: no such file: $named');
  return GlossaryStore(File(named ?? joinPath(root.path, 'glossary.json'))).load();
}

Future<void> main(List<String> args) async {
  final Map<String, String> o;
  try {
    o = parseArgs(args);
  } on FormatException catch (e) {
    stderr.writeln('${e.message}\nUsage: see the top of tool/replay.dart');
    exit(64);
  }
  if (o.containsKey('help')) {
    stdout.writeln('Usage: see the top of tool/replay.dart');
    return;
  }
  exit(report((await run(o)).journal as FileJournal));
}

/// Writes the timing table of the replayed call next to its journal and prints it; returns the command's exit code:
/// 74 when lines of the journal are not on disk, so the table and its figures are incomplete.
int report(FileJournal journal) {
  final call = CallRecord.read(journal.file);
  final table = File(joinPath(journal.dir.path, '${journal.callId}_timing.csv'))..writeAsStringSync(timingCsv(call));
  stdout.write(timingText(call));
  stdout.writeln('Journal: ${journal.file.path}\nTiming table: ${table.path}');
  final missing = journal.pendingLines + journal.droppedLines;
  if (missing == 0) return 0;
  final why = journal.lastError ?? '${journal.droppedLines} lines given up';
  stderr.writeln('$missing lines of the journal are not on disk ($why): the timings are incomplete.');
  return 74;
}

/// The command's own wiring, from its checked options to the replayed call: all that [main] does before it prints.
/// A test gives [root] and [clock].
Future<Session> run(Map<String, String> o, {Directory? root, Clock? clock}) async {
  root ??= _root();
  clock ??= SystemClock();
  final eosMs = int.parse(o['eos-ms'] ?? '400');
  final Map<String, String> glossary;
  try {
    glossary = glossaryOf(o, root);
  } on FormatException catch (e) {
    stderr.writeln(e.message);
    exit(66);
  }
  final source = o['manifest'] ?? o['wav']!;
  final (:pcm, :script) = o['manifest'] != null
      ? readManifest(File(source), pausesMs: pausesOf(o), lengthMs: lengthMsOf(o))
      : (pcm: readRecording(File(source)), script: const <ScriptLine>[]);
  Recognizer recognizer = ScriptedRecognizer(script, eosMs: eosMs);
  Translator translator = DemoTranslator([for (final l in script) DemoLine(l.lang, l.text, l.translation)]);
  Voice voice = DemoVoice();
  var prices = const StagePrices();
  final setup = <String, Object?>{
    'replay_of': File(source).uri.pathSegments.last,
    if (o['manifest'] != null) 'replay_pauses_ms': pausesOf(o),
    if (lengthMsOf(o) != null) 'replay_length_ms': lengthMsOf(o),
    'recognizer_end_of_sentence_ms': eosMs,
    'replay_glossary_terms': glossary.length,
  };
  AlibabaSet? set;
  WireLog? wire;
  if (o['live'] != null) {
    final Keys keys;
    try {
      keys = keysOf(o, root);
    } on FormatException catch (e) {
      stderr.writeln(e.message);
      exit(66);
    }
    if (!keys.hasKey) {
      stderr.writeln('No Alibaba key was found.');
      exit(78);
    }
    final host = o['host'] ?? 'classic';
    if (host == 'workspace' && keys.workspaceId.isEmpty) {
      stderr.writeln('The workspace host needs dashscope_workspace_id in the keys file.');
      exit(78);
    }
    final endpoint = AlibabaEndpoint(keys.apiKey,
        workspaceId: keys.workspaceId,
        workspaceHost: host == 'workspace', profileSecrets: keys.secretValues,
        host: host == 'classic' || host == 'workspace' ? '' : host);
    if (o['wire'] != null) {
      wire = WireLog(File(o['wire']!).openWrite(), endpoint.redact, secrets: keys.secretValues);
    }
    final LiveStages live;
    try {
      live = liveStages(endpoint, o, eosMs, http: wire?.http, open: wire?.open);
    } on ArgumentError catch (e) {
      stderr.writeln(e.message);
      exit(64);
    }
    set = live.set;
    recognizer = live.recognizer ?? recognizer;
    translator = live.translator ?? translator;
    voice = live.voice ?? voice;
    prices = live.prices;
    setup.addAll(live.setup);
  }
  final journal = FileJournal.create(Directory(o['out'] ?? joinPath('sessions', 'replay')), clock.wallNow);
  stdout.writeln('Replaying ${pcm.length ~/ 32000} s of audio at real speed, without sound...');
  try {
    return await replay(pcm,
        clock: clock,
        journal: journal,
        recognizer: recognizer,
        translator: translator,
        voice: voice,
        prices: prices,
        setup: setup,
        glossary: glossary,
        eosMs: eosMs,
        speedups: o['speedups'] == 'off' ? Speedups.off : const Speedups());
  } finally {
    set?.close();
    if (wire != null) await Future<void>.delayed(const Duration(seconds: 3)); // the recognizer's finish: 2 s at most
    await wire?.close();
  }
}
