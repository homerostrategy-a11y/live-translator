/// P1b-4: the requests of a wire log (`tool/wire_log.dart`) per model, for `tool/measure.dart`. Lines are read in
/// time order (an HTTP body's pieces are written when it ends, with their own times). Per model:
/// - **requests:** HTTP requests by the `model` of their body, a realtime voice's responses by its
///   `input_text_buffer.commit`, a recognizer's connections, each at its attempt (its `connect` line; a task
///   attempt whose socket never opened is the run's task recognizer's); and the busiest 60 s, counted from each;
/// - **bodies cancelled** by the client before their end;
/// - **error events:** every error shape in the repository's fixtures (`test/fixtures/alibaba/`): an SSE `event:error`
///   or `:HTTP_STATUS/` of 400 or more, a bare refusal with a `"code"`, `"type":"error"`, `task-failed`, an `"error"`
///   object, and a `"status":"failed"` (`response.done`); a socket's per message, counted from each connection's
///   start, so a realtime voice with no commit and a task recognizer before its `run-task` are counted too; an HTTP
///   body's over its pieces joined, one per SSE event ([bodyErrors]);
/// - **audio events without audio** (`response.audio.delta` with `"delta":""`);
/// - **connections:** an HTTP request on a local port not seen before opened a new connection; one on the port of a
///   warm-up that gave its port, or seen before, an open one. A warm-up that gave no port (the app's client gives
///   none) or failed leaves the first request sent after it unknown (if it fails before its headers, the next one
///   still waiting): counted apart. The median time to the answer's headers is given for each of the three;
/// - **server lag** (a recognizer): the log's time of each end of speech (`audio_end_ms`) or ended sentence
///   (`end_time`) since its connection became ready (`session.updated`, `task-started`; a connection with none gives
///   no lag), plus the audio the connection replayed then, less the audio the server names without the commits'
///   silence it has passed ([lagOf]); it grows when the audio reaches the server slower than real speed;
/// - **finals out of order:** a final whose end comes before an earlier final's end on the same connection (`qwen3`:
///   the `completed` item's `audio_end_ms`, from its `speech_stopped` by `item_id`; the task recognizers: `end_time`).
/// Socket messages are read as JSON, their fields in any order, and their numbers as the app reads them (`asInt`: a
/// number sent as a string is a number; P1b-5, step 0, point 4).
library;

import 'dart:convert';

import 'package:live_translator_2/providers/transport.dart' show asInt;

import 'measure_choice.dart' show medianOf;
import 'measure_json.dart';

final List<RegExp> _errorShapes = [
  RegExp(r'(^|\s)event:\s*error\b', multiLine: true),
  RegExp(r':HTTP_STATUS/[45]\d\d'),
  RegExp(r'"code"\s*:\s*"[^"]+"'),
  RegExp(r'"type"\s*:\s*"error"'),
  RegExp(r'"event"\s*:\s*"task-failed"'),
  RegExp(r'"error"\s*:\s*\{'),
  RegExp(r'"status"\s*:\s*"failed"'),
];

/// Whether a message from the service has an error in it, in any shape of the fixtures.
bool isErrorMessage(String msg) => _errorShapes.any((p) => p.hasMatch(msg));

/// The connection of one recognizer socket as the journal saw it: the audio it replayed when it became ready and
/// where each hand commit's silence begins in the server's audio.
class LagBasis {
  LagBasis(this.replayMs, this.commitsAtMs, this.silenceMs);

  final int replayMs, silenceMs;

  /// Where each hand commit's silence begins in the server's audio (ms): the audio the connection had been sent when
  /// the commit went (its replay, then the time from its `open` trace to the `commit` trace, both on the call's
  /// clock), plus the silence of the commits before it on the connection.
  final List<int> commitsAtMs;

  /// From the journal: each `connection` `open` trace in order (written when the connection is ready, after
  /// `session.updated` or `task-started`, with the audio it then replays), and the `commit` traces until the next one,
  /// each sending [silenceMs] of silence where its trace puts it (fix round 2, point 3).
  static List<LagBasis> ofTraces(List<Map<String, Object?>> traces, int silenceMs) {
    final out = <LagBasis>[];
    int? openAt;
    for (final t in traces) {
      if (t['event'] == 'connection' && t['state'] == 'open') {
        openAt = (t['at_ms'] as num).round();
        out.add(LagBasis((t['replay_ms'] as num?)?.round() ?? 0, [], silenceMs));
      } else if (t['event'] == 'commit' && out.isNotEmpty) {
        final b = out.last;
        b.commitsAtMs.add(b.replayMs + (t['at_ms'] as num).round() - openAt! + silenceMs * b.commitsAtMs.length);
      }
    }
    return out;
  }

  /// The commits' silence the server's audio holds up to [heardTo]: all of a commit's once the server is past it,
  /// the part it has passed while inside it (point 3).
  int silenceBefore(int heardTo) => commitsAtMs.fold(0, (n, c) => n + (heardTo - c).clamp(0, silenceMs));
}

/// The lag of an event [sinceReadyMs] after its connection became ready that names the server's audio time
/// [heardTo]: the microphone's audio by then (the replay and the time since) less the audio the server has heard (its
/// time less the commits' silence in it).
int lagOf(int sinceReadyMs, int heardTo, LagBasis? b) =>
    sinceReadyMs + (b?.replayMs ?? 0) - (heardTo - (b?.silenceBefore(heardTo) ?? 0));

/// A connection the service has made ready: `session.updated` (the realtime protocol) or `task-started` (the task one).
bool _ready(Map<String, Object?>? j) =>
    j != null && (j['type'] == 'session.updated' || (j['header'] as Map<String, Object?>?)?['event'] == 'task-started');

/// The error events of an HTTP body (fix round 2, point 13): its pieces joined, each SSE event (the blocks between
/// blank lines) one event, a body with none one.
int bodyErrors(String body) =>
    body.split(RegExp(r'\r?\n\r?\n')).where((b) => b.trim().isNotEmpty && isErrorMessage(b)).length;

Map<String, Map<String, Object?>> wireSummary(List<String> lines, {List<LagBasis> basis = const []}) {
  final rows = [
    for (final l in lines)
      if (l.trim().isNotEmpty) jsonDecode(l) as Map<String, Object?>,
  ];
  mergeSort(rows, (a, b) => (a['t_ms'] as int) - (b['t_ms'] as int));
  final model = <String, String>{}, times = <String, List<int>>{}, sent = <String, int>{}, asked = <String, int>{};
  final opened = <String, int>{}, readyAt = <String, int>{}, bodies = <String, StringBuffer>{};
  final cancelled = <String, int>{}, errors = <String, int>{}, empty = <String, int>{}, lags = <String, List<int>>{};
  final heads = <String, List<int>>{'new': [], 'open': [], 'unknown': []}, headsOf = <String, String>{};
  final headMs = <String, int>{}, ports = <String>{}, stopped = <String, int>{}, ends = <String, List<int>>{};
  final basisOf = <String, LagBasis?>{}, unknownFor = <String>{}, failed = <String>{}, taskModels = <String>{};
  var (unknownWarm, recognizers) = (0, 0);
  void add(Map<String, int> m, String k) => m[k] = (m[k] ?? 0) + 1;
  // A warm-up that gave no port: its connection is the first POST sent after it, or, when that one fails before its
  // headers, the next one still waiting for them (fix round 2, point 15).
  void passUnknown() {
    final waiting = [
      for (final id in sent.keys)
        if (!headsOf.containsKey(id) && !failed.contains(id) && !unknownFor.contains(id)) id,
    ];
    if (waiting.isEmpty) {
      unknownWarm++;
    } else {
      unknownFor.add(waiting.reduce((a, b) => sent[a]! <= sent[b]! ? a : b));
    }
  }

  for (final row in rows) {
    final (t, dir, msg) = (row['t_ms'] as int, row['dir'] as String, row['msg'] as String);
    final head = RegExp(r'^HEAD \S+(?:: HTTP \d+(?: port (\S+))?$| failed: )').firstMatch(msg);
    if (head != null) {
      if (head[1] case final p? when p != '-') {
        ports.add(p);
      } else {
        unknownWarm++;
      }
    }
    final id = RegExp(r'^(POST#\d+|S\d+) ').firstMatch(msg)?[1];
    if (id == null) continue;
    final piece = RegExp(r'^POST#\d+ (?:piece \d+ \(\d+ bytes\)|pieces \d+ to \d+ \([^)]*\)) ').firstMatch(msg);
    if (dir == '>>' && id.startsWith('POST') && !model.containsKey(id)) {
      model[id] = RegExp(r'"model"\s*:\s*"([^"]+)"').firstMatch(msg)?[1] ?? '?';
      sent[id] = t;
      (times[model[id]!] ??= []).add(t);
      if (unknownWarm > 0) {
        unknownWarm--;
        unknownFor.add(id);
      }
    } else if (dir == '!!' && msg.startsWith('$id failed: ') && id.startsWith('POST')) {
      failed.add(id);
      if (unknownFor.remove(id)) passUnknown();
    } else if (dir == '<<' && msg.startsWith('$id HTTP ')) {
      final port = RegExp(r'port (\S+)').firstMatch(msg)?[1] ?? '-';
      final isNew = port != '-' && ports.add(port);
      headsOf[id] = port == '-' ? 'unknown' : !isNew ? 'open' : unknownFor.contains(id) ? 'unknown' : 'new';
      headMs[id] = t - sent[id]!;
    } else if (piece != null) {
      (bodies[id] ??= StringBuffer()).write(msg.substring(piece.end));
    } else if (RegExp(r'^S\d+ connect /\S*$').hasMatch(msg)) { // the attempt line only, not `connect failed:`
      // Counted at the attempt (fix round 2, point 20): the realtime protocol names its model here, the task one in
      // its run-task.
      final m = model[id] = RegExp(r'model=([^\s&]*)').firstMatch(msg)?[1] ?? '';
      asked[id] = opened[id] = t;
      if (m.isNotEmpty && !m.contains('tts')) (times[m] ??= []).add(t);
    } else if (msg == '$id open') {
      opened[id] = t;
    } else if (dir == '>>' && model[id] == '') { // the task protocol names its model in run-task
      final m = RegExp(r'"model"\s*:\s*"([^"]+)"').firstMatch(msg)?[1];
      if (m != null) {
        (times[model[id] = m] ??= []).add(asked[id] ?? t);
        taskModels.add(m);
      }
    } else if (dir == '>>' && msg.contains('"input_text_buffer.commit"')) {
      (times[model[id] ?? '?'] ??= []).add(t);
    }
    if (msg.contains('body cancelled by the client')) add(cancelled, id);
    if (dir != '<<' || !id.startsWith('S')) continue;
    if (isErrorMessage(msg)) add(errors, id);
    if (RegExp(r'"response\.audio\.delta"[^}]*"delta"\s*:\s*""').hasMatch(msg)) add(empty, id);
    final j = jsonAfter(msg, id);
    // The lag's origin is the moment the connection is ready, and each journal basis goes to the connection that
    // reached it, in order (fix round 2, point 2): a socket that opens and fails its handshake takes none.
    if (_ready(j) && !readyAt.containsKey(id)) {
      readyAt[id] = t;
      if (!(model[id] ?? '').contains('tts')) basisOf[id] = recognizers < basis.length ? basis[recognizers++] : null;
    }
    final item = j?['item_id'] as String?;
    final audioEnd = asInt(j?['audio_end_ms']);
    if (audioEnd != null && item != null) stopped['$id $item'] = audioEnd;
    // An ended sentence of the task protocol, its fields in any order (point 17).
    final sentence = findMap(j, (m) => m['sentence_end'] == true && asInt(m['end_time']) != null);
    final endTime = asInt(sentence?['end_time']);
    final heardTo = audioEnd ?? endTime;
    // No ready event, no lag (P1b-5, step 0, point 4): the lag counts from it.
    final ready = readyAt[id];
    if (heardTo != null && ready != null) (lags[id] ??= []).add(lagOf(t - ready, heardTo, basisOf[id]));
    final completed = j?['type'] == 'conversation.item.input_audio_transcription.completed';
    final finalEnd = endTime ?? (completed && item != null ? stopped['$id $item'] : null);
    if (finalEnd != null) (ends[id] ??= []).add(finalEnd);
  }
  for (final MapEntry(key: id, value: b) in bodies.entries) {
    final n = bodyErrors(b.toString());
    if (n > 0) errors[id] = (errors[id] ?? 0) + n;
  }
  // A task attempt that never named its model (its socket did not open) is the run's task recognizer's when the log
  // has one only.
  final unnamed = [for (final e in model.entries) if (e.value == '' && asked.containsKey(e.key)) e.key];
  if (unnamed.isNotEmpty && taskModels.length == 1) {
    for (final id in unnamed) {
      (times[model[id] = taskModels.single] ??= []).add(asked[id]!);
    }
  }
  final models = {...model.values.where((m) => m.isNotEmpty), ...times.keys};
  List<String> ids(String m) => [for (final e in model.entries) if (e.value == m) e.key];
  int sum(Map<String, int> per, String m) => ids(m).fold(0, (n, id) => n + (per[id] ?? 0));
  int outOfOrder(List<int> e)
      => [for (var i = 1; i < e.length; i++) if (e[i] < e.take(i).reduce((a, b) => a > b ? a : b)) i].length;
  return {
    for (final m in models)
      m: () {
        final ts = times[m] ?? const <int>[];
        final lag = [for (final id in ids(m)) ...?lags[id]];
        final h = {for (final k in heads.keys) k: [for (final id in ids(m)) if (headsOf[id] == k) headMs[id]!]};
        return {
          'requests': ts.length,
          'busiest_minute': ts.isEmpty ? 0 : [for (final a in ts) ts.where((b) => b >= a && b < a + 60000).length]
              .reduce((x, y) => x > y ? x : y),
          'bodies_cancelled': sum(cancelled, m),
          'error_events': sum(errors, m),
          'audio_events_without_audio': sum(empty, m),
          if (lag.isNotEmpty) 'server_lag_ms': {'median': medianOf(lag), 'max': lag.reduce((a, b) => a > b ? a : b)},
          if (ids(m).any(ends.containsKey))
            'finals_out_of_order': ids(m).fold<int>(0, (n, id) => n + outOfOrder(ends[id] ?? const [])),
          if (h.values.any((v) => v.isNotEmpty)) ...{
            'on_a_new_connection': h['new']!.length,
            'on_an_unknown_connection': h['unknown']!.length,
            'to_headers_ms_new': h['new']!.isEmpty ? null : medianOf(h['new']!),
            'to_headers_ms_open': h['open']!.isEmpty ? null : medianOf(h['open']!),
            'to_headers_ms_unknown': h['unknown']!.isEmpty ? null : medianOf(h['unknown']!),
          },
        };
      }(),
  };
}

/// A stable sort (insertion of runs), so lines of the same ms keep their order in the file.
void mergeSort<T>(List<T> list, int Function(T a, T b) compare) {
  final sorted = [...list.indexed]..sort((a, b) {
      final c = compare(a.$2, b.$2);
      return c != 0 ? c : a.$1 - b.$1;
    });
  list.setAll(0, sorted.map((e) => e.$2));
}
