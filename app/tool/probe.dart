/// P1b-1 diagnostic: one clip through one real recognizer connection, every message on the wire logged with its
/// time and redacted (key and workspace id), and the adapter's own events printed with their sample positions.
///
/// From `app/`: `dart tool/probe.dart --live yes --keys FILE --model MODEL --wav CLIP.wav`, and as wanted
/// `--host classic|workspace`, `--ws off` (no workspace header), `--eos-ms 400`, `--lead-ms 1000`, `--tail-ms 3000`,
/// `--cut-ms 0` (drop the clip's start), `--commit yes` (end the sentence by hand after the tail), `--hold-ms 0`
/// (then wait without audio), `--out FILE.jsonl` (the log, for `sessions/`). With `--model qwen3-asr-flash` the clip
/// is heard once by the non-realtime model (`--pin en|zh`) and its answer's body is printed; `--wav silence` sends
/// 3 s of pure silence. With a translator model the sentences of `--manifest FILE --turns 1,2` (or `--text` in
/// `--lang en|zh`) are translated with the glossary of `--glossary FILE`; with a voice model the clauses of
/// `--say "zh=...|en=..."` are voiced, their audio counted and, with `--save DIR`, saved as WAV files, never played
/// (`probe_stages.dart`); with `--cancel yes`, for the realtime voice only, the first clause is cancelled at its first
/// audio and the next ones asked at once after it (protocol item 9), their audio counted only. Calls Alibaba with the
/// app's key: only with Homer's word naming Alibaba (README section 9).
/// Written for P1b-1 (7 Dec 2026), kept for the recognizers the account refused that day, and extended for P1b-2/3.
/// Since P1b-5 the two task recognizers (`fun-asr-realtime`, `qwen-audio-3.1-asr-flash-streaming`) are tool code; the
/// probe still runs them.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:live_translator_2/config/keys.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/pipeline/stages.dart';
import 'package:live_translator_2/providers/alibaba/alibaba.dart';
import 'chain/alibaba_set.dart';
import 'package:live_translator_2/providers/alibaba/qwen_asr_flash.dart';
import 'package:live_translator_2/providers/transport.dart';

import 'fun_asr_realtime.dart';
import 'probe_stages.dart';
import 'qwen_audio_asr_streaming.dart';
import 'replay_engine.dart';

final Stopwatch _clock = Stopwatch()..start();
late AlibabaEndpoint _endpoint;
IOSink? _raw;

void _log(String dir, String text) {
  final safe = _endpoint.redact(text);
  final line = '${_clock.elapsedMilliseconds.toString().padLeft(6)} $dir $safe';
  stdout.writeln(line.length > 600 ? '${line.substring(0, 600)}...' : line);
  _raw?.writeln(jsonEncode({'t_ms': _clock.elapsedMilliseconds, 'dir': dir, 'msg': safe}));
}

/// The real socket, logged both ways; an audio append is logged by its size only.
class _LoggedSocket implements WireSocket {
  _LoggedSocket(this._inner);

  final WireSocket _inner;
  late final Stream<Object?> _messages = _inner.messages.map((m) {
    _log('<<', m is String ? _withoutAudio(m) : 'binary ${(m as List<Object?>).length} bytes');
    return m;
  }).handleError((Object e) {
    _log('!!', 'socket error: $e');
    throw e;
  });
  int _audioBytes = 0;

  @override
  Stream<Object?> get messages => _messages;

  @override
  void sendText(String text) {
    if (text.contains('input_audio_buffer.append')) {
      final audio = (decodeObject(text)?['audio'] as String?) ?? '';
      _audioBytes += audio.length * 3 ~/ 4;
      return _inner.sendText(text);
    }
    _log('>>', '$text (audio so far: $_audioBytes bytes)');
    _inner.sendText(text);
  }

  @override
  void sendBytes(List<int> bytes) {
    _audioBytes += bytes.length;
    _inner.sendBytes(bytes);
  }

  @override
  Future<void> close([int? code, String? reason]) {
    _log('--', 'client closes (audio sent: $_audioBytes bytes)');
    return _inner.close(code, reason);
  }

  @override
  int? get closeCode => _inner.closeCode;

  @override
  String? get closeReason => _inner.closeReason;
}

/// A voice's audio event is logged by its size only: its audio is neither logged nor kept.
String _withoutAudio(String m) {
  final delta = m.contains('"response.audio.delta"') ? (decodeObject(m)?['delta']) : null;
  return delta is String ? 'response.audio.delta: ${base64Decode(delta).length} bytes of audio' : m;
}

Future<WireSocket> _open(Uri url, Map<String, String> headers) async {
  _log('--', 'connect $url headers ${headers.keys.join(', ')}');
  try {
    final s = await openSocket(url, headers);
    _log('--', 'upgraded (HTTP 101)');
    return _LoggedSocket(s);
  } catch (e) {
    _log('!!', 'connect failed: $e');
    rethrow;
  }
}

/// Why the options [o] cannot run, or null. `--cancel yes` is for the realtime voice only: the HTTP voice's answer
/// would be logged whole, its audio with it.
String? optionError(Map<String, String> o) => o['cancel'] == 'yes' && o['model'] != 'qwen3-tts-flash-realtime'
    ? '--cancel yes is for the realtime voice only: --model qwen3-tts-flash-realtime'
    : null;

Map<String, String> _args(List<String> args) {
  final o = <String, String>{};
  for (var i = 0; i + 1 < args.length; i += 2) {
    o[args[i].replaceFirst('--', '')] = args[i + 1];
  }
  return o;
}

Future<void> main(List<String> args) async {
  final o = _args(args);
  if (o['live'] != 'yes') {
    stderr.writeln('This calls Alibaba with the key of the app: add --live yes. Usage: see the top of tool/probe.dart');
    exit(64);
  }
  if (optionError(o) case final e?) {
    stderr.writeln(e);
    exit(64);
  }
  final keys = KeyStore(File(o['keys']!)).load();
  final host = o['host'] ?? 'classic';
  _endpoint = AlibabaEndpoint(keys.apiKey,
      workspaceId: o['ws'] == 'off' ? '' : keys.workspaceId,
      workspaceHost: host == 'workspace', profileSecrets: keys.secretValues,
      host: host == 'classic' || host == 'workspace' ? '' : host);
  if (o['out'] != null) _raw = File(o['out']!).openWrite();
  final model = o['model']!;
  final http = LoggedHttp(_log);
  try {
    final voice = AlibabaSet.voices.contains(model);
    if (voice || AlibabaSet.translators.contains(model)) {
      final set = AlibabaSet(_endpoint, translator: voice ? 'qwen-mt-lite' : model,
          voice: voice ? model : AlibabaSet.voices.first, http: http, open: _open);
      int now() => _clock.elapsedMilliseconds;
      if (voice && o['cancel'] == 'yes') {
        await probeCancel(set.voice, clausesOf(o), _log, now);
      } else {
        voice
            ? await probeVoice(set.voice, clausesOf(o), _log, now, o['save'], model)
            : await probeTranslator(set.translator, requestsOf(o), _log, now);
      }
      set.close();
      return;
    }
    final wav = o['wav']!;
    final pcm = wav == 'silence' ? Uint8List(3 * 32000) : readRecording(File(wav));
    if (model == 'qwen3-asr-flash') {
      final set = AlibabaSet(_endpoint, http: http); // registers the workspace id for redaction
      final pin = o['pin'] == 'zh' ? Lang.zh : Lang.en;
      try {
        final text = await QwenAsrFlash(_endpoint, http).rehear(pcm, pinned: pin);
        _log('==', 'rehear (${pin.code}): "$text"');
      } catch (e) {
        _log('==', 'rehear (${pin.code}) failed: $e');
      }
      set.close();
      return;
    }
    int ms(String name, int otherwise) => int.parse(o[name] ?? '$otherwise');
    final task = model == 'fun-asr-realtime' || model == 'qwen-audio-3.1-asr-flash-streaming';
    final eos = ms('eos-ms', 400), rehearer = QwenAsrFlash(_endpoint, http);
    final set = AlibabaSet(_endpoint,
        recognizer: task ? AlibabaSet.recognizers.first : model, http: http, open: _open, endOfSentenceMs: eos);
    final recognizer = switch (model) {
      'fun-asr-realtime' => FunAsrRealtime(_endpoint, rehearer: rehearer, silenceMs: eos, open: _open),
      'qwen-audio-3.1-asr-flash-streaming' =>
        QwenAudioAsrStreaming(_endpoint, rehearer: rehearer, silenceMs: eos, open: _open),
      _ => set.recognizer,
    };
    await _listen(recognizer, Uint8List.sublistView(pcm, ms('cut-ms', 0) * 32), ms('lead-ms', 1000),
        ms('tail-ms', 3000), commit: o['commit'] == 'yes', holdMs: ms('hold-ms', 0));
    set.close();
  } finally {
    await _raw?.flush();
    await _raw?.close();
  }
}

/// Connects at sample 0, sends lead silence, the clip and tail silence in 100 ms frames at real speed, then closes.
Future<void> _listen(Recognizer recognizer, Uint8List clip, int leadMs, int tailMs,
    {bool commit = false, int holdMs = 0}) async {
  final RecognizerConnection conn;
  try {
    conn = await recognizer.connect(firstSample: 0);
  } catch (e) {
    _log('==', 'connect failed: $e');
    return;
  }
  _log('==', 'ready');
  final done = Completer<void>();
  conn.events.listen((e) {
    switch (e) {
      case PartialText(:final text, :final startSample, :final label):
        _log('==', 'partial start=$startSample (${startSample / 16}ms) label=$label "$text"');
      case FinalSentence(:final text, :final startSample, :final endSample, :final label, :final failure):
        _log('==', 'FINAL start=$startSample (${startSample / 16}ms) end=$endSample (${endSample / 16}ms) '
            'label=$label failure=$failure usage=${e.usage?.inputTokens}/${e.usage?.outputTokens} "$text"');
      case ConnectionClosed(:final reason):
        _log('==', 'closed: $reason');
      case RealtimeUsage():
        break;
      case RecognizerWarning(:final message):
        _log('==', 'warning: $message');
      case RecognizerIgnored(:final startSample, :final endSample, :final reason):
        _log('==', 'ignored $startSample..$endSample: $reason');
      case TranscriptRevision(:final startSample, :final endSample, :final text):
        _log('==', 'revised $startSample..$endSample: "$text"');
    }
  }, onDone: () => done.isCompleted ? null : done.complete());
  final pcm = BytesBuilder()
    ..add(Uint8List(leadMs * 32))
    ..add(clip)
    ..add(Uint8List(tailMs * 32));
  final all = pcm.takeBytes();
  _log('==', 'clip at sample ${leadMs * 16}, ${clip.length ~/ 2} samples; total ${all.length ~/ 2} samples');
  final start = _clock.elapsedMilliseconds;
  for (var at = 0; at < all.length; at += 3200) {
    final end = at + 3200 > all.length ? all.length : at + 3200;
    conn.send(MicFrame(Uint8List.sublistView(all, at, end), at ~/ 2));
    final due = start + (at ~/ 3200 + 1) * 100;
    final wait = due - _clock.elapsedMilliseconds;
    if (wait > 0) await Future<void>.delayed(Duration(milliseconds: wait));
  }
  if (commit) {
    _log('==', 'commit (end-of-sentence silence)');
    conn.commit();
  }
  if (holdMs > 0) {
    _log('==', 'holding ${holdMs}ms without audio');
    await Future<void>.delayed(Duration(milliseconds: holdMs));
  }
  _log('==', 'all audio sent; closing');
  await conn.close();
  await done.future.timeout(const Duration(seconds: 3), onTimeout: () {});
  _log('==', 'done');
}
