/// P1b-4 (7 Dec 2026): the 30 clips of the measured run. Each sentence of `tool/data/p1b4_script.json` is spoken by
/// the app's voice (`qwen3-tts-flash-realtime`; Cherry for English, Ethan for Chinese, by its source language, as the
/// app picks them; the clips of 7 Dec were made by the HTTP voice `qwen3-tts-flash`, which left the tree in P1b-5),
/// resampled from 24 kHz to 16 kHz, cut and marked by v1's rule ([trimAndMark]) and written as a 16 kHz
/// mono PCM16 WAV with a manifest in v1's format. Then one manifest of all 36 turns: v1's six by absolute path, then
/// the 30. Nothing is played.
///
/// From `app/`: `dart tool/make_clips.dart --live yes --keys FILE --v1 V1_MANIFEST --out DIR` (the script is
/// `--script FILE`, by default the one in `tool/data/`). Calls Alibaba with the app's key: only with Homer's word
/// naming Alibaba (README section 9).
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:live_translator_2/config/keys.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/providers/alibaba/alibaba.dart';
import 'chain/qwen_tts_realtime.dart';
import 'package:live_translator_2/store/files.dart';

/// v1's rule for a clip (`benchmark/prepare_live_six.py`, `trim_and_mark`), for 16 kHz samples: the level of each
/// 10 ms (160 samples; the last may be shorter) is its RMS; speech is a 10 ms whose level is at least
/// max(70, 1.5% of the loudest); the clip keeps 30 ms before the first such 10 ms and 30 ms after the last (less at
/// either end of the audio), and its speech ends at the end of the last one: `speech_end_frame`, counted from the
/// clip's first sample.
({Int16List clip, int speechEnd}) trimAndMark(Int16List s) {
  const step = 160;
  final rms = <double>[];
  for (var i = 0; i < s.length; i += step) {
    final end = math.min(s.length, i + step);
    var sum = 0.0;
    for (var n = i; n < end; n++) {
      sum += s[n] * s[n];
    }
    rms.add(math.sqrt(sum / (end - i)));
  }
  final loudest = rms.fold(0.0, math.max);
  final threshold = math.max(70, loudest * .015);
  final active = [for (var i = 0; i < rms.length; i++) if (rms[i] >= threshold) i];
  if (active.isEmpty) throw const FormatException('no speech energy in the clip');
  final first = math.max(0, (active.first - 3) * step);
  final last = math.min(s.length, (active.last + 1) * step);
  return (clip: Int16List.fromList(s.sublist(first, math.min(s.length, last + 3 * step))), speechEnd: last - first);
}

/// 24 kHz to 16 kHz: each output sample is the input around its place (1.5 input samples apart) under a windowed-sinc
/// low-pass at 7.2 kHz (Blackman window, 16 input samples each side), its taps scaled to a gain of 1.
Int16List resample24to16(Int16List x) {
  const half = 16, fc = 7200 / 24000;
  double tap(double d) => d.abs() > half
      ? 0
      : (d == 0 ? 2 * fc : math.sin(2 * math.pi * fc * d) / (math.pi * d)) *
          (0.42 + 0.5 * math.cos(math.pi * d / half) + 0.08 * math.cos(2 * math.pi * d / half));
  final out = Int16List(x.length * 2 ~/ 3);
  for (var n = 0; n < out.length; n++) {
    final t = n * 1.5;
    var (acc, gain) = (0.0, 0.0);
    for (var k = (t - half).ceil(); k <= (t + half).floor(); k++) {
      final h = tap(t - k);
      gain += h;
      if (k >= 0 && k < x.length) acc += h * x[k];
    }
    out[n] = (acc / gain).round().clamp(-32768, 32767);
  }
  return out;
}

/// The longest stretch inside the speech of [clip] (16 kHz) with no 10 ms over the replay's stand-in recognizer's
/// level (mean absolute value over 100): a stretch of 400 ms or more would end its sentence there.
int longestInnerQuietMs(Int16List clip, {int threshold = 100}) {
  final loud = <int>[];
  for (var w = 0; w + 160 <= clip.length; w += 160) {
    var sum = 0;
    for (var i = w; i < w + 160; i++) {
      sum += clip[i].abs();
    }
    if (sum ~/ 160 > threshold) loud.add(w ~/ 160);
  }
  var longest = 0;
  for (var i = 1; i < loud.length; i++) {
    longest = math.max(longest, (loud[i] - loud[i - 1] - 1) * 10);
  }
  return longest;
}

/// SHA-256 of [data] as 64 hex digits (FIPS 180-4), for the manifest's `sha256` (the app has no crypto package).
String sha256Hex(List<int> data) {
  final k = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5, 0xd807aa98, //
    0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
    0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8,
    0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
    0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819,
    0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
    0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
    0xc67178f2,
  ];
  final h = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19];
  int rot(int x, int n) => ((x >> n) | (x << (32 - n))) & 0xffffffff;
  final bits = data.length * 8;
  final msg = [
    ...data, 0x80, ...List.filled((55 - data.length) % 64, 0), // padded to 56 bytes of 64, then the length in bits
    for (var i = 7; i >= 0; i--) (bits >> (8 * i)) & 0xff,
  ];
  final w = List.filled(64, 0);
  for (var c = 0; c < msg.length; c += 64) {
    for (var i = 0; i < 64; i++) {
      w[i] = i < 16
          ? (msg[c + 4 * i] << 24) | (msg[c + 4 * i + 1] << 16) | (msg[c + 4 * i + 2] << 8) | msg[c + 4 * i + 3]
          : (w[i - 16] + (rot(w[i - 15], 7) ^ rot(w[i - 15], 18) ^ (w[i - 15] >> 3)) + w[i - 7] +
                  (rot(w[i - 2], 17) ^ rot(w[i - 2], 19) ^ (w[i - 2] >> 10))) & 0xffffffff;
    }
    var [a, b, cc, d, e, f, g, hh] = h;
    for (var i = 0; i < 64; i++) {
      final t1 = (hh + (rot(e, 6) ^ rot(e, 11) ^ rot(e, 25)) + ((e & f) ^ (~e & 0xffffffff & g)) + k[i] + w[i]) &
          0xffffffff;
      final t2 = ((rot(a, 2) ^ rot(a, 13) ^ rot(a, 22)) + ((a & b) ^ (a & cc) ^ (b & cc))) & 0xffffffff;
      (hh, g, f, e, d, cc, b, a) = (g, f, e, (d + t1) & 0xffffffff, cc, b, a, (t1 + t2) & 0xffffffff);
    }
    for (final (i, v) in [a, b, cc, d, e, f, g, hh].indexed) {
      h[i] = (h[i] + v) & 0xffffffff;
    }
  }
  return h.map((v) => v.toRadixString(16).padLeft(8, '0')).join();
}

Int16List _samples(Uint8List pcm) => Int16List.view(Uint8List.fromList(pcm).buffer, 0, pcm.length ~/ 2);

Map<String, String> _args(List<String> args) => {
      for (var i = 0; i + 1 < args.length; i += 2) args[i].replaceFirst('--', ''): args[i + 1],
    };

Future<void> main(List<String> args) async {
  final o = _args(args);
  if (o['live'] != 'yes' || o['keys'] == null || o['v1'] == null || o['out'] == null) {
    stderr.writeln(
        'Usage: dart tool/make_clips.dart --live yes --keys FILE --v1 V1_MANIFEST --out DIR (calls Alibaba)');
    exit(64);
  }
  final endpoint = AlibabaEndpoint(KeyStore(File(o['keys']!)).load().apiKey);
  final voice = QwenTtsRealtime(endpoint);
  final out = Directory(o['out']!)..createSync(recursive: true);
  final raw = Directory(joinPath(out.path, 'raw-24k'))..createSync();
  final script =
      jsonDecode(File(o['script'] ?? 'tool/data/p1b4_script.json').readAsStringSync()) as Map<String, Object?>;
  final rows = <Map<String, Object?>>[];
  var characters = 0;
  for (final t in (script['turns'] as List<Object?>).cast<Map<String, Object?>>()) {
    final lang = langFromCode(t['source_language'] as String)!, text = t['source'] as String;
    final pcm = BytesBuilder(copy: false);
    try {
      await for (final chunk in voice.speak(text, lang)) {
        pcm.add(chunk);
      }
    } catch (e) {
      stderr.writeln('turn ${t['turn']}: the voice failed: ${endpoint.redact(e)}');
      await voice.close();
      exit(70);
    }
    characters += text.runes.fold(0, (n, r) => n + (isHan(r) ? 2 : 1));
    final speech = pcm.takeBytes();
    final name = 'turn-${t['turn']}-${lang.code}.wav';
    File(joinPath(raw.path, name)).writeAsBytesSync(wavBytes(speech, 24000));
    final (:clip, :speechEnd) = trimAndMark(resample24to16(_samples(speech)));
    final wav = File(joinPath(out.path, name))..writeAsBytesSync(wavBytes(clip.buffer.asUint8List(), 16000));
    rows.add({
      'turn': t['turn'],
      'kind': t['kind'],
      'source_language': lang.code,
      'source': text,
      'reference': t['reference'],
      'voice': '${QwenTtsRealtime.price.model} ${voiceFor(lang)}, 24 kHz resampled to 16 kHz',
      'file': name,
      'frames': clip.length,
      'speech_end_frame': speechEnd,
      'sha256': sha256Hex(wav.readAsBytesSync()),
    });
    stdout.writeln('turn ${t['turn']} ${lang.code}: ${speech.length ~/ 2} samples at 24 kHz, ${clip.length} at 16 kHz, '
        'speech ends at $speechEnd, longest inner quiet ${longestInnerQuietMs(clip)} ms');
  }
  await voice.close();
  const encoder = JsonEncoder.withIndent('  ');
  File(joinPath(out.path, 'manifest.json'))
      .writeAsStringSync('${encoder.convert({'corpus': script['corpus'], 'sample_rate': 16000, 'turns': rows})}\n');
  final v1 = File(o['v1']!);
  final six = [
    for (final t in (jsonDecode(v1.readAsStringSync())['turns'] as List<Object?>).cast<Map<String, Object?>>())
      {...t, 'file': joinPath(v1.parent.absolute.path, t['file'] as String)},
  ];
  File(joinPath(out.path, 'all36.json')).writeAsStringSync('${encoder.convert({
    'corpus': 'p1b-4-measured-36',
    'sample_rate': 16000,
    'turns': [...six, ...rows],
  })}\n');
  stdout.writeln('${rows.length} clips; the voice read $characters characters as the service bills them '
      '(${(characters / 1e4 * QwenTtsRealtime.price.perTenThousandChars).toStringAsFixed(4)} CNY at its list price)');
}
