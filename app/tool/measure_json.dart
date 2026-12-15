/// P1b-4: a wire log message's JSON, for `tool/measure_wire.dart` (in a file of its own since P1b-5: the summary was
/// at the 300-line limit of a tool file). Moved unchanged but for the names (`_json`, `_find`).
library;

import 'dart:convert';

/// [msg]'s JSON after its id, or null. A message cut short (the wire logs of runs A, B and C were written by
/// `a7d3415`'s log, which cut each line at 600 characters) is read as far as it closes: from the last place where a
/// value ends, the brackets still open are closed, trying further back until it parses.
Map<String, Object?>? jsonAfter(String msg, String id) {
  final at = msg.indexOf('{', id.length);
  if (at < 0) return null;
  final s = msg.substring(at);
  Map<String, Object?>? parse(String t) {
    try {
      return jsonDecode(t) as Map<String, Object?>;
    } on Object {
      return null;
    }
  }

  if (parse(s) case final j?) return j;
  final open = <String>[], ends = <(int, String)>[];
  var inString = false;
  for (var i = 0; i < s.length; i++) {
    final c = s[i];
    if (inString) {
      if (c == r'\') {
        i++;
      } else if (c == '"') {
        inString = false;
        ends.add((i + 1, open.reversed.join()));
      }
    } else if (c == '"') {
      inString = true;
    } else if (c == '{' || c == '[') {
      open.add(c == '{' ? '}' : ']');
    } else if ((c == '}' || c == ']') && open.isNotEmpty) {
      open.removeLast();
      ends.add((i + 1, open.reversed.join()));
    } else if (RegExp(r'[0-9el]').hasMatch(c) && (i + 1 < s.length && RegExp(r'[,}\]\s]').hasMatch(s[i + 1]))) {
      ends.add((i + 1, open.reversed.join()));
    }
  }
  for (final (end, close) in ends.reversed.take(64)) {
    if (parse(s.substring(0, end) + close) case final j?) return j;
  }
  return null;
}

/// The first map in [j] (itself or nested at any depth) that [test] accepts.
Map<String, Object?>? findMap(Object? j, bool Function(Map<String, Object?> m) test) {
  if (j is Map<String, Object?> && test(j)) return j;
  for (final v in j is Map<String, Object?> ? j.values : (j is List<Object?> ? j : const [])) {
    if (findMap(v, test) case final m?) return m;
  }
  return null;
}
