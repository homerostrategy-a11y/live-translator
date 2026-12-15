/// P1b-2 and P1b-3 (7 Dec 2026): the first contact of the translators and the voices, for `tool/probe.dart`.
/// [LoggedHttp] is the app's HTTP client (`IoHttp`) with a log: each answer's status, headers and local port (the
/// same port is the same connection), each piece of its body with its time, and the end of the body. A voice's
/// audio is counted, and saved as a WAV file only when asked, to be measured; it is never played.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:live_translator_2/config/settings.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/providers/alibaba/alibaba.dart';
import 'package:live_translator_2/providers/transport.dart';
import 'package:live_translator_2/store/files.dart';

typedef ProbeLog = void Function(String dir, String text);

String _cut(String s, int n) => s.length > n ? '${s.substring(0, n)}...' : s;

String _headers(HttpHeaders h) {
  final out = <String>[];
  h.forEach((k, v) => k == 'set-cookie' ? null : out.add('$k: ${v.join(',')}'));
  return out.join('; ');
}

/// The app's client, as `IoHttp` sets it up, with every request and answer logged.
class LoggedHttp implements WireHttp {
  LoggedHttp(this.log);

  final ProbeLog log;
  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10)
    ..idleTimeout = IoHttp.keepIdle;
  int _n = 0;

  @override
  Future<WireResponse> post(Uri url, Map<String, String> headers, String body) async {
    final n = ++_n;
    log('>>', 'POST#$n $url ${body.length > 4000 ? '(${body.length} bytes)' : body}');
    final req = await _client.postUrl(url);
    headers.forEach(req.headers.set);
    req.add(utf8.encode(body));
    final res = await req.close();
    log('<<', 'POST#$n HTTP ${res.statusCode} port ${res.connectionInfo?.localPort} {${_headers(res.headers)}}');
    final all = BytesBuilder(copy: false);
    var pieces = 0;
    final out = res.transform(StreamTransformer<List<int>, List<int>>.fromHandlers(handleData: (d, sink) {
      all.add(d);
      log('<<', 'POST#$n piece ${++pieces} (${d.length} bytes) ${_cut(utf8.decode(d, allowMalformed: true), 300)}');
      sink.add(d);
    }, handleDone: (sink) {
      log('--', 'POST#$n body ended after $pieces pieces: ${utf8.decode(all.takeBytes(), allowMalformed: true)}');
      sink.close();
    }));
    return WireResponse(res.statusCode, out);
  }

  @override
  Future<int> warm(Uri url) async {
    final req = await _client.headUrl(url);
    req.followRedirects = false;
    final res = await req.close().timeout(const Duration(seconds: 10));
    await res.drain<void>();
    log('<<', 'HEAD $url: HTTP ${res.statusCode} port ${res.connectionInfo?.localPort} {${_headers(res.headers)}}');
    return res.statusCode;
  }

  @override
  void close() => _client.close(force: true);
}

/// The sentences to translate: `--manifest FILE --turns 1,2` takes each turn's script and language, with the turns
/// before it (script and reference translation, at most 6) as context; else `--text` in `--lang` (en). The glossary
/// is the file of `--glossary`, or none.
List<TranslationRequest> requestsOf(Map<String, String> o) {
  final glossary = o['glossary'] == null ? <String, String>{} : GlossaryStore(File(o['glossary']!)).load();
  final manifest = o['manifest'];
  if (manifest == null) {
    final text = o['text'] ?? 'Are we meeting at the station tomorrow afternoon?';
    return [TranslationRequest(text: text, from: langFromCode(o['lang']) ?? Lang.en, context: const [],
        glossary: glossary)];
  }
  final corpus = jsonDecode(File(manifest).readAsStringSync()) as Map<String, Object?>;
  final turns = (corpus['turns'] as List<Object?>).cast<Map<String, Object?>>();
  final out = <TranslationRequest>[];
  for (final n in (o['turns'] ?? '1').split(',').map(int.parse)) {
    final at = turns.indexWhere((t) => t['turn'] == n);
    final before = [
      for (final t in turns.sublist(0, at))
        ContextTurn(langFromCode('${t['source_language']}')!, '${t['source']}', '${t['reference']}'),
    ];
    out.add(TranslationRequest(text: '${turns[at]['source']}', from: langFromCode('${turns[at]['source_language']}')!,
        context: before.length > 6 ? before.sublist(before.length - 6) : before, glossary: glossary));
  }
  return out;
}

/// `--say "zh=...|en=..."`: each clause with the language it is spoken in; else `--text` in English.
List<(Lang, String)> clausesOf(Map<String, String> o) => [
      for (final part in (o['say'] ?? 'en=${o['text'] ?? 'Are we meeting at the station tomorrow afternoon?'}')
          .split('|'))
        (langFromCode(part.substring(0, part.indexOf('=')).trim())!, part.substring(part.indexOf('=') + 1).trim()),
    ];

/// The warm-up a call makes at Start, then each sentence in turn: what streamed, when, and the usage it reported. The
/// answer is whole at its stop chunk (the update that says `whole`), which the app voices and shows; the stream ends at
/// `[DONE]`, later: the two are logged apart.
Future<void> probeTranslator(Translator t, List<TranslationRequest> requests, ProbeLog log, int Function() now) async {
  if (t case final WarmStage w) {
    final at = now();
    await w.warmUp();
    log('==', 'warm-up done after ${now() - at} ms');
  }
  for (final r in requests) {
    log('==', 'translate ${r.from.code}>${r.to.code} "${r.text}": ${r.context.length} turns of context, '
        'terms ${termsFor(r)}');
    final at = now();
    int? first, whole;
    var text = '';
    Usage? usage;
    try {
      await for (final u in t.translate(r)) {
        if (u.text.isNotEmpty) first ??= now() - at;
        if (u.whole) whole ??= now() - at;
        (text, usage) = (u.text, u.usage ?? usage);
        final tokens = u.usage == null ? '' : ' usage ${u.usage!.inputTokens}/${u.usage!.outputTokens}';
        log('==', 'update "${u.text}"$tokens${u.whole ? ' (stop chunk: whole)' : ''}');
      }
      log('==', 'TRANSLATION "$text": first text after $first ms, whole (stop chunk) after '
          '${whole == null ? 'none came' : '$whole ms'}, [DONE] after ${now() - at} ms, '
          'usage ${usage?.inputTokens}/${usage?.outputTokens}');
    } catch (e) {
      log('==', 'translation failed (${e.runtimeType}): $e');
    }
    await Future<void>.delayed(const Duration(seconds: 2)); // the body's end after [DONE] is logged before the next
  }
  if (t case final WarmStage w) await w.close();
}

/// The warm-up a call makes at Start, then each clause in turn: its audio counted (and saved to [saveDir] as a WAV
/// at the voices' 24 kHz, when given), never played.
Future<void> probeVoice(Voice v, List<(Lang, String)> clauses, ProbeLog log, int Function() now, String? saveDir,
    String model) async {
  if (v case final WarmStage w) {
    final at = now();
    try {
      await w.warmUp();
      log('==', 'warm-up done after ${now() - at} ms');
    } catch (e) {
      log('==', 'warm-up failed (${e.runtimeType}): $e');
    }
  }
  var i = 0;
  for (final (lang, text) in clauses) {
    final at = now();
    int? first;
    final pcm = BytesBuilder(copy: false);
    try {
      await for (final p in v.speak(text, lang)) {
        if (p.isNotEmpty) first ??= now() - at;
        pcm.add(p);
      }
      final bytes = pcm.takeBytes();
      final seconds = (bytes.length / 2 / voiceSampleRate).toStringAsFixed(3);
      log('==', 'VOICE ${lang.code} "$text": ${bytes.length} bytes, $seconds s at 24 kHz; first audio after $first ms, '
          'whole after ${now() - at} ms (not played)');
      if (saveDir != null) {
        final file = File('$saveDir/$model-${++i}-${lang.code}.wav');
        file.writeAsBytesSync(wavBytes(Uint8List.fromList(bytes), voiceSampleRate));
        log('==', 'saved ${file.path}');
      }
    } catch (e) {
      log('==', 'voice failed (${e.runtimeType}): $e');
    }
  }
  if (v case final WarmStage w) await w.close();
}

/// Protocol item 9 of the voice stage (P1b-2/3 fix round 1): the first clause is cancelled while its answer comes, as
/// the app cancels a voice (its listener leaves, here at the clause's first audio; the realtime adapter then closes
/// the line), and each next clause is asked at once after it, on the line opened again. Audio is counted, never kept
/// or played.
Future<void> probeCancel(Voice v, List<(Lang, String)> clauses, ProbeLog log, int Function() now) async {
  for (final (i, (lang, text)) in clauses.indexed) {
    final at = now(), done = Completer<void>();
    var (bytes, chunks) = (0, 0);
    int? first;
    late final StreamSubscription<Uint8List> sub;
    log('==', 'clause ${i + 1} (${lang.code}) asked: "$text"');
    sub = v.speak(text, lang).listen((p) {
      if (p.isEmpty) return;
      first ??= now() - at;
      (bytes, chunks) = (bytes + p.length, chunks + 1);
      if (i > 0 || done.isCompleted) return;
      log('==', 'CANCEL clause 1 at its first audio, $first ms after it was asked ($bytes bytes had come)');
      unawaited(sub.cancel());
      done.complete();
    }, onError: (Object e) {
      log('==', 'clause ${i + 1} failed after ${now() - at} ms (${e.runtimeType}): $e');
      if (!done.isCompleted) done.complete();
    }, onDone: () {
      log('==', 'VOICE clause ${i + 1}: $chunks chunks, $bytes bytes, '
          '${(bytes / 2 / voiceSampleRate).toStringAsFixed(3)} s at 24 kHz; first audio after $first ms, whole after '
          '${now() - at} ms (not kept, not played)');
      if (!done.isCompleted) done.complete();
    });
    await done.future;
  }
  await Future<void>.delayed(const Duration(seconds: 1)); // the last line's own end is logged before it closes
  if (v case final WarmStage w) await w.close();
}
