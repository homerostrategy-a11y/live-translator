// P1b-4: the clip maker's rules (`tool/make_clips.dart`). Expected values come from v1's manifest of its six clips
// (a worked example of the rule), the SHA-256 standard's own vectors, and arithmetic on made-up signals.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:live_translator_2/store/files.dart';

import '../tool/make_clips.dart';

/// v1's manifest, found in a folder at or above this one (a worktree lies deeper than the main checkout).
final File v1Manifest = () {
  for (var d = Directory.current.absolute; ; d = d.parent) {
    final f = File(joinPath(d.path, 'live-translator/benchmark/audio/_generated/live-six-v27/manifest.json'));
    if (f.existsSync() || d.parent.path == d.path) return f;
  }
}();

Int16List tone(int n, double amp, double hz, {int rate = 16000}) =>
    Int16List.fromList([for (var i = 0; i < n; i++) (amp * math.sin(2 * math.pi * hz * i / rate)).round()]);

double rms(Int16List s, int from, int to) =>
    math.sqrt([for (var i = from; i < to; i++) s[i] * s[i]].fold(0.0, (a, b) => a + b) / (to - from));

void main() {
  test("v1's rule marks v1's six clips as v1's manifest does: every frame kept, speech to speech_end_frame", () {
    final turns = (jsonDecode(v1Manifest.readAsStringSync())['turns'] as List<Object?>).cast<Map<String, Object?>>();
    for (final t in turns) {
      final wav = readWav(File(joinPath(v1Manifest.parent.path, t['file'] as String)).readAsBytesSync())!;
      final samples = Int16List.view(Uint8List.fromList(wav.pcm16).buffer);
      final (:clip, :speechEnd) = trimAndMark(samples);
      expect((clip.length, speechEnd), (t['frames'], t['speech_end_frame']), reason: 'turn ${t['turn']}');
    }
  }, skip: v1Manifest.existsSync() ? false : 'the benchmark clips of Live Translator 1 are not on this computer');

  test('the rule on a made-up clip: 30 ms kept each side, a hum under 70 and a sound under 1.5% are not speech', () {
    // 960 samples of hum (amplitude 50, RMS 35), 3,200 of tone (RMS 14,142: the threshold is 212), 1,600 of a
    // quiet tone (RMS 141: over 70, under 212), then 1,600 of silence.
    final s = Int16List.fromList(
        [...tone(960, 50, 440), ...tone(3200, 20000, 440), ...tone(1600, 200, 440), ...Int16List(1600)]);
    final (:clip, :speechEnd) = trimAndMark(s);
    // Speech is the 10 ms from 6 to 25; the clip runs from 3 x 160 = 480 to 26 x 160 + 480 = 4,640.
    expect((clip.length, speechEnd), (4160, 3680));
    expect(clip.first, s[480]);
    // In a quiet clip the floor of 70 holds: a hum at RMS 60 before a tone at RMS 2,121 (1.5% of it is 32) is not
    // speech.
    final quiet =
        trimAndMark(Int16List.fromList([...tone(960, 85, 440), ...tone(3200, 3000, 440), ...Int16List(1600)]));
    expect((quiet.clip.length, quiet.speechEnd), (4160, 3680));
    expect(() => trimAndMark(Int16List(1600)), throwsFormatException, reason: 'no speech at all');
    // Speech up to the end of the audio: nothing is added after it.
    expect(trimAndMark(Int16List.fromList([...Int16List(800), ...tone(1000, 5000, 300)])).speechEnd, 1480);
  });

  test('24 kHz to 16 kHz: 2 output samples for 3, a 1 kHz tone kept, a 10 kHz tone taken out, level kept', () {
    final low = resample24to16(tone(2400, 10000, 1000, rate: 24000));
    expect(low.length, 1600);
    for (var n = 400; n < 1200; n += 37) {
      expect(low[n], closeTo(10000 * math.sin(2 * math.pi * 1000 * n / 16000), 100), reason: 'sample $n');
    }
    final high = resample24to16(tone(2400, 10000, 10000, rate: 24000));
    expect(rms(high, 400, 1200), lessThan(10000 / math.sqrt2 * 0.03), reason: 'above the new 8 kHz limit: -30 dB');
    final flat = resample24to16(Int16List.fromList(List.filled(300, 1000)));
    expect(flat.sublist(20, 180), everyElement(1000));
  });

  test("the longest quiet inside the speech, by the replay's stand-in recognizer's level", () {
    final s = Int16List.fromList(
        [...Int16List(1600), ...tone(1600, 3000, 300), ...Int16List(7200), ...tone(1600, 3000, 300),
            ...Int16List(800)]);
    expect(longestInnerQuietMs(s), 450);
    expect(longestInnerQuietMs(tone(1600, 3000, 300)), 0);
    // A soft stretch (mean level 191, over 100) is speech: the quiet each side of it is 200 ms, not 500.
    expect(longestInnerQuietMs(
        Int16List.fromList([...tone(1600, 3000, 300), ...Int16List(3200), ...tone(1600, 300, 300),
        ...Int16List(3200), ...tone(1600, 3000, 300)])), 200);
  });

  test('SHA-256: the standard vectors, and the sha256 of a clip in v1 manifest', () {
    expect(sha256Hex(const []), 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855');
    expect(sha256Hex(utf8.encode('abc')), 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');
    expect(sha256Hex(utf8.encode('abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq')),
        '248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1', reason: 'two blocks');
    if (!v1Manifest.existsSync()) return;
    final t = (jsonDecode(v1Manifest.readAsStringSync())['turns'] as List<Object?>).first as Map<String, Object?>;
    expect(sha256Hex(File(joinPath(v1Manifest.parent.path, t['file'] as String)).readAsBytesSync()), t['sha256']);
  });
}
