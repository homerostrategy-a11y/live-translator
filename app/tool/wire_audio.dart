/// P1b-4 (7 Dec 2026): the audio scanner of the wire log (`tool/wire_log.dart`), in a file of its own since P1b-5 (the
/// wire log was at the 300-line limit of a tool file).
library;

/// [m] with its audio replaced by its size, whatever its length, by the fields' names wherever they sit (fix round 2,
/// points 14 and 16): a string `audio` or `input_audio`, a `data` string anywhere inside an `audio` or `input_audio`
/// object (the HTTP voice's audio, re-hearing's clip), and an audio event's `delta`. An empty `""` stays as it is (the
/// count of audio events without audio reads it); a named string that the text ends inside (a body cut off) is
/// replaced by the size it has, marked cut. Nothing else is replaced: no rule by the look of the characters. The
/// text is read as JSON as far as it goes (strings, keys and nesting), so the text around it (SSE lines) is kept.
String withoutAudio(String m) {
  const holders = {'audio', 'input_audio'};
  final delta = m.contains('response.audio.delta');
  final out = StringBuffer();
  final keys = <String?>[]; // the key of each open object or array
  String? key; // the key just read, waiting for its value
  var i = 0;
  while (i < m.length) {
    final c = m[i];
    if (c == '"') {
      var j = i + 1;
      while (j < m.length && m[j] != '"') {
        j += m[j] == r'\' ? 2 : 1;
      }
      final closed = j < m.length;
      final text = m.substring(i + 1, closed ? j : m.length);
      var k = closed ? j + 1 : m.length;
      while (k < m.length && ' \t\r\n'.contains(m[k])) {
        k++;
      }
      if (closed && k < m.length && m[k] == ':') {
        key = text;
        out.write(m.substring(i, k + 1));
        i = k + 1;
        continue;
      }
      final named = holders.contains(key) || (key == 'data' && keys.any(holders.contains)) || (delta && key == 'delta');
      out.write(named && text.isNotEmpty
          ? '"<${text.length} base64 chars${closed ? '>"' : ', cut>'}'
          : m.substring(i, closed ? j + 1 : m.length));
      key = null;
      i = closed ? j + 1 : m.length;
      continue;
    }
    if (c == '{' || c == '[') {
      keys.add(key);
    } else if ((c == '}' || c == ']') && keys.isNotEmpty) {
      keys.removeLast();
    }
    if (c == '{' || c == '[' || c == '}' || c == ']' || c == ',') key = null;
    out.write(c);
    i++;
  }
  return out.toString();
}
