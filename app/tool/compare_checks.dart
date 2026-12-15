/// Checks of `tool/compare.dart` and `tool/rehear.dart` on their inputs and outputs: an output never writes over a
/// file, the replays of a call stand for different recognizers, and the figures the hearings disagree on are listed.
/// It is not part of the app.
library;

import 'dart:io';

import 'package:live_translator_2/pipeline/figures.dart';
import 'package:live_translator_2/pipeline/language.dart';
import 'package:live_translator_2/store/journal.dart';

import 'compare_hearings.dart';

/// Stops with an error that names [path] when something is there already: neither tool writes over a file, so an
/// output named like an input (a journal, a recording, a list) cannot destroy it.
void refuseExisting(String option, String path) {
  if (FileSystemEntity.typeSync(path) != FileSystemEntityType.notFound) {
    throw FormatException('$option $path: that path exists; the tool writes only a new file');
  }
}

/// Writes [text] to [path] as a new file; an existing one is an error, never overwritten.
void writeNew(String path, String text) {
  try {
    File(path).createSync(exclusive: true);
  } on FileSystemException {
    throw FormatException('$path: that path exists or cannot be made; the tool writes only a new file');
  }
  File(path).writeAsStringSync(text);
}

/// The recognizer a journal names (`models.recognizer` in its `session_start`), or null.
String? recognizerOf(CallRecord call) => switch (call.start['models']) {
      final Map<String, Object?> m when m['recognizer'] is String => m['recognizer'] as String,
      _ => null,
    };

/// The replays of [call] stand for other recognizers, one each: a replay that names no recognizer, names the call's
/// own, or names one another replay names is refused (the same recognizer counts once). A replay whose journal names
/// its source (`replay_of`, `tool/replay.dart`) is refused unless that is the file name of the call's recording, or
/// the source the call's own journal is a replay of (a scripted reading replayed on a new build): it heard another
/// recording. One that names no source is taken as it is.
void checkReplays(CallRecord call, List<CallRecord> replays) {
  final own = recognizerOf(call), seen = <String, String>{};
  final recording = call.start['recording'] is String
      ? (call.start['recording'] as String).split(RegExp(r'[\\/]')).last
      : null;
  for (final r in replays) {
    final source = r.start['replay_of'];
    if (source != null && source != recording && source != call.start['replay_of']) {
      throw FormatException('--replay ${r.id}: its journal is a replay of $source, not of the call\'s recording '
          '${recording ?? '(the call names none)'}');
    }
    final rec = recognizerOf(r);
    if (rec == null) {
      throw FormatException('--replay ${r.id}: its journal names no recognizer (models.recognizer in session_start)');
    }
    if (rec == own) throw FormatException("--replay ${r.id}: names the call's own recognizer, $rec");
    if (seen[rec] case final other?) {
      throw FormatException('--replay ${r.id} and --replay $other name one recognizer, $rec: it counts once');
    }
    seen[rec] = r.id;
  }
}

/// The figures of a text as the app reads them (`readFigures` of `lib/pipeline/figures.dart`), articles left out; a
/// negated figure is shown as the app's figure check shows it ("500 CNY (negated)"), so it differs from a plain one.
String figuresOf(String text) => [
      for (final f in readFigures(text))
        if (!f.soft) f.negated ? '${f.canonical} (negated)' : f.canonical,
    ].join(', ');

/// The call's sentences whose figures two hearings heard differently, shown outside the rule (section 7, "Also
/// shown"). The hearings: the call's own; each replay's, which is all of its sentences over the sentence's samples,
/// their texts joined in order; and each pin of the second hearing ([second], by id), as a hearing of its own. A
/// pin that heard nothing, or only a sound tag (the app's language rule reads it as empty), is no hearing of figures.
List<String> figuresHeardDifferently(CallRecord call, List<CallRecord> replays, Map<String, SecondHearing> second) => [
      for (final s in call.sentences)
        if ([
          ('call', figuresOf('${s['heard_text'] ?? ''}')),
          for (final r in replays)
            if (sentencesAt(r, startOf(s), endOf(s)) case final xs when xs.isNotEmpty)
              (r.id, figuresOf(xs.map((x) => '${x['heard_text'] ?? ''}').join(' '))),
          if (second['${s['id']}'] case final h?) ...[
            if (decideLanguage(h.zh).verdict != Verdict.empty) ('second hearing, Mandarin pin', figuresOf(h.zh)),
            if (decideLanguage(h.en).verdict != Verdict.empty) ('second hearing, English pin', figuresOf(h.en)),
          ],
        ]
            case final heard when heard.map((h) => h.$2).toSet().length > 1)
          'Also: figures heard differently: ${s['id']} '
              '(${[for (final (who, f) in heard) '$who ${f.isEmpty ? 'none' : f}'].join('; ')})',
    ];
