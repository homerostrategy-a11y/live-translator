part of 'paired_live.dart';

typedef _Hearing = ({SocketCandidate finalText, LanguageDecision decision, _Direction slot});

/// For a pinned hearing, the other socket may identify its item after the hearing has already been corrected.
class _Pinned implements BoundTurn {
  _Pinned(this.slot, this.ignore, Duration wait) {
    _deadline = Timer(wait, endWaiting);
  }
  late final Timer _deadline;
  final _Direction slot;
  final void Function(SocketCandidate, String) ignore;
  final _arrived = Completer<LiveTurnChannel?>();
  SocketCandidate? candidate;
  LiveTurnChannel? get channel => candidate?.channel;
  bool retired = false;

  void bind(SocketCandidate hearing) {
    if (retired || _arrived.isCompleted) return ignore(hearing, 'duplicate_pinned_hearing');
    _deadline.cancel();
    candidate = hearing;
    _arrived.complete(hearing.channel);
  }

  void discard(String reason) {
    if (retired) return;
    retired = true;
    if (candidate case final hearing?) ignore(hearing, reason);
    endWaiting();
  }

  void endWaiting() {
    _deadline.cancel();
    if (!_arrived.isCompleted) _arrived.complete(null);
  }

  Stream<T> _read<T>(Stream<T> Function(BoundTurn) stream) => Stream.multi((out) {
    StreamSubscription<T>? sub;
    var listening = true;
    out.onCancel = () { listening = false; unawaited(sub?.cancel()); };
    unawaited(_arrived.future.then((turn) {
      if (!listening) return;
      if (retired || turn == null) { unawaited(out.close()); return; }
      sub = stream(turn).listen(out.add, onError: out.addError, onDone: out.close);
    }));
  });
  @override
  Stream<TranslationUpdate> get text => _read((t) => t.text);
  @override
  Stream<Uint8List> get audio => _read((t) => t.audio);
}

class _Claim {
  _Claim(SocketCandidate first, this.captured, this.peerStart)
      : start = first.startSample, end = first.endSample, heard = first.text, hearingKey = first.hearingKey,
        seen = {first.sourceLang};
  int start, end;
  final int captured;
  String heard;
  Object? hearingKey;
  bool startsTurn = false;
  Lang? decidedLang, emittedSource;
  final int? peerStart;
  final Set<Lang> seen;
  _Hearing? pending;
  _Direction? peerSlot;
  Timer? timer;
  Map<Lang, _Pinned>? pins;

  bool coversPeerFragment(SocketCandidate e, LanguageDecision d) {
    if (pending != null || decidedLang == null || emittedSource == null || emittedSource == e.sourceLang) return false;
    // An outstanding pin still needs its first reply. A different speaker can also talk over the owner.
    if (pins?[e.sourceLang]?._arrived.isCompleted == false || (d.lang == e.sourceLang && d.lang != decidedLang)) {
      return false;
    }
    final length = (e.endSample - e.startSample).clamp(1, 1 << 30);
    final overlap = math.min(end, e.endSample) - math.max(start, e.startSample);
    return overlap * 5 >= length * 3 && (d.lang == decidedLang ||
        (seen.contains(e.sourceLang) && (d.lang != e.sourceLang || d.verdict == Verdict.offPair)));
  }

  // Prefer actual overlap, then the nearest onset. Each socket can report a given utterance only once.
  int? distance(SocketCandidate e, LanguageDecision d) {
    if (seen.contains(e.sourceLang)) return null;
    final delta = (e.startSample - start).abs();
    final overlap = math.min(end, e.endSample) - math.max(start, e.startSample);
    final ownedReply = decidedLang != null && decidedLang != e.sourceLang && d.lang == e.sourceLang;
    if (overlap > 0) {
      if (ownedReply && pending == null && pins == null) {
        final sameReply = e.repeatsPeerReply && e.startSample == start && e.endSample == end;
        final prior = decideLanguage(heard), next = d.reason == 'script' ? d : decideLanguage(e.text);
        final oppositeScript = prior.reason == 'script' && next.reason == 'script' && prior.lang != next.lang;
        if (!sameReply && (oppositeScript || e.startSample >= start + (end - start) ~/ 2)) return null;
      }
      final shorter = math.min(end - start, e.endSample - e.startSample).clamp(1, 1 << 30);
      return overlap >= 2560 || overlap * 4 >= shorter ? delta : null;
    }
    // A published pin can take the peer's reply only for overlapping audio. Nearby VAD offsets are not enough.
    if (pending == null && pins != null) return null;
    // The peer already showed this earlier, disjoint utterance as live speech before this final arrived.
    if (e.endSample <= start && e.startSample == peerStart) return null;
    final gap = e.startSample >= end ? e.startSample - end : start - e.endSample;
    if (ownedReply || e.startSample >= captured || gap >= 4000 || delta > 12800) return null;
    return 0x10000000 + delta;
  }

  void revoke(bool Function(_Direction) affected) {
    if (peerSlot case final slot? when affected(slot)) peerSlot = null;
    for (final p in pins?.values ?? const <_Pinned>[]) { if (affected(p.slot)) p.discard('voice_consent_revoked'); }
  }
}

extension _Arbitration on _Pair {
  void _revise(TranscriptRevision revision, _Direction slot) {
    for (final claim in _claims.reversed) {
      final pending = claim.pending;
      if (pending == null || pending.slot != slot || slot.lang != revision.lang) continue;
      final e = pending.finalText;
      final matches = revision.hearingKey != null ? identical(claim.hearingKey, revision.hearingKey) :
          claim.start == revision.startSample && claim.end == revision.endSample;
      if (!matches) continue;
      final filter = slot.beforeHandover ?? owner.direction;
      final d = decideLanguage(revision.text, label: revision.label, fallback: filter.pinnedLang);
      if (d.verdict == Verdict.empty) return;
      final revised = SocketCandidate(e.sourceLang, e.channel, revision.text, label: revision.label,
          startSample: e.startSample, endSample: revision.extendedEndSample ?? e.endSample,
          hearingKey: e.hearingKey, inputSettled: e.inputSettled, repeatsPeerReply: e.repeatsPeerReply,
          startsTurn: e.startsTurn);
      claim
        ..heard = revised.text
        ..end = revised.endSample
        ..pending = (finalText: revised, decision: d, slot: slot);
      // Rescue cancels the timer and publishes an owned hearing on its original channel without re-hearing.
      if (d.lang == e.sourceLang) _rescue(claim);
      return;
    }
    if (revision.hearingKey != null) {
      final claim = _claims.where((c) => identical(c.hearingKey, revision.hearingKey)).firstOrNull;
      if (claim != null) {
        claim.heard = revision.text;
        claim.end = revision.extendedEndSample ?? claim.end;
      }
    }
    _events.add(revision);
  }

  void _discard(SocketCandidate e, String reason) {
    e.channel.close();
    _ignoreHearing(e, reason);
  }

  void _ignoreHearing(SocketCandidate e, String reason) {
    if (!_events.isClosed) {
      _events.add(RecognizerIgnored(startSample: e.startSample, endSample: e.endSample, reason: reason,
          lang: e.sourceLang));
    }
  }

  void _release(_Claim claim, String reason) {
    claim.timer?.cancel();
    if (claim.pending case final p?) _discard(p.finalText, reason);
    claim.pending = null;
    claim.peerSlot = null;
    for (final p in claim.pins?.values ?? const <_Pinned>[]) { p.endWaiting(); }
  }

  _Direction? _peerFor(SocketCandidate e) {
    final lang = e.sourceLang.other, active = _active[lang];
    if (active != null && active.from <= e.startSample) return active;
    final old = _draining.where((s) => s.lang == lang && s.from < e.endSample && e.startSample < s.cutoff!);
    return old.lastOrNull ?? (active != null && active.from < e.endSample ? active : null);
  }

  void _consider(SocketCandidate e, _Direction slot) {
    final filter = slot.beforeHandover ?? owner.direction;
    final d = decideLanguage(e.text, label: e.label, fallback: filter.pinnedLang);
    if (d.verdict == Verdict.empty) return _discard(e, 'no_speech');
    final hearing = (finalText: e, decision: d, slot: slot);
    final peerSlot = _peerFor(e), solo = filter != DirectionFilter.both && peerSlot == null;
    _Claim? match;
    int? nearest;
    var startsTurn = e.startsTurn;
    for (final c in _claims.reversed) {
      if (c.coversPeerFragment(e, d)) {
        c.seen.add(e.sourceLang);
        return _discard(e, 'duplicate_hearing_covered');
      }
      final pin = c.pins?[e.sourceLang];
      if (pin != null && pin.slot == slot && !pin._arrived.isCompleted && e.startSample >= c.end) {
        pin.endWaiting();
        startsTurn = true;
      }
      final distance = c.distance(e, d);
      if (distance != null && (nearest == null || distance < nearest ||
          (distance == nearest && c.heard == e.text && match?.heard != e.text))) {
        match = c;
        nearest = distance;
      }
    }
    if (match != null) {
      match.seen.add(e.sourceLang);
      if (match.pending == null) {
        final pin = match.pins?[e.sourceLang];
        if (pin != null && identical(pin.slot, slot) && !pin.retired && !pin._arrived.isCompleted) {
          pin.bind(e);
          _ignoreHearing(e, 'peer_supplied_reply');
        } else {
          _discard(e, 'duplicate_hearing');
        }
        return;
      }
    } else {
      final allowOther = d.verdict == Verdict.offPair && (owner.bindsOffPair || e.sourceLang == Lang.zh);
      if (solo && d.lang != e.sourceLang && !allowOther) {
        return _discard(e, 'direction_filter');
      }
      if (_claims.length == 16) {
        final oldest = _claims.removeAt(0);
        if (oldest.pending != null) _rescue(oldest);
        _release(oldest, 'claim_expired');
      }
      match = _Claim(e, _nextSample, peerSlot?.partialStart);
      _claims.add(match);
    }
    if (startsTurn) match.startsTurn = true;
    final cut = slot.speechPastCutoff && e.endSample == slot.cutoff && peerSlot != null;
    if (d.lang == e.sourceLang && !cut) {
      _release(match, 'peer_owns_hearing');
      _emit(match, hearing, e.channel, d);
    } else if (match.pending != null) {
      _rescue(match, hearing);
    } else {
      match.pending = hearing;
      match.peerSlot = peerSlot;
      if (solo || _closing != null) {
        _rescue(match);
      } else {
        final other = d.verdict == Verdict.offPair;
        final waitingForText = other && owner.bindsOffPair && peerSlot != null && !e.channel.hasText;
        final wait = waitingForText ? owner.deadlines.translate : Duration(milliseconds: other ? 350 : 1200);
        final claim = match;
        claim.timer = Timer(wait, () => _rescue(claim));
      }
    }
    _checkDrain();
  }

  void _emit(_Claim claim, _Hearing heard, BoundTurn? turn, LanguageDecision decision,
      {Set<Lang>? consents, BoundTurn? Function(Lang)? resolve, _Direction? voiceSlot}) {
    final e = heard.finalText;
    claim
      ..decidedLang = decision.lang
      ..emittedSource = e.sourceLang
      ..heard = e.text
      ..hearingKey = e.hearingKey
      ..start = e.startSample
      ..end = e.endSample;
    _events.add(LiveFinal(e, consents ?? (voiceSlot ?? heard.slot).consents,
        heard.slot.beforeHandover?.allows(e.sourceLang), turn: turn, decision: decision, resolveRehear: resolve,
        inputSettled: e.inputSettled, hearingKey: e.hearingKey, startsTurn: claim.startsTurn));
  }

  _Pinned _pin(_Direction slot) => _Pinned(slot, _discard, owner.deadlines.translate + const Duration(seconds: 1));

  void _rescue(_Claim claim, [_Hearing? peer]) {
    final first = claim.pending!;
    claim.timer?.cancel();
    claim.pending = null;
    final hearings = [first, ?peer];
    final decided = hearings.where((h) => h.decision.lang != null);
    if (first.decision.lang == first.finalText.sourceLang) {
      if (peer != null) _discard(peer.finalText, 'peer_owns_hearing');
      _emit(claim, first, first.finalText.channel, first.decision);
    } else if (!owner.supportsRehear && decided.isEmpty) {
      final translated = owner.bindsOffPair ? hearings.where((h) => h.finalText.channel.hasText).firstOrNull : null;
      final chosen = translated ?? first;
      for (final h in hearings) { if (h != chosen) _discard(h.finalText, 'off_pair'); }
      if (translated == null) chosen.finalText.channel.close();
      _emit(claim, chosen, translated?.finalText.channel, chosen.decision,
          consents: translated == null ? const {} : chosen.slot.consents);
    } else if (!owner.supportsRehear) {
      final heard = decided.firstWhere((h) => normalizeLabel(h.finalText.label) == h.decision.lang?.code,
          orElse: () => decided.first);
      final voice = hearings.where((h) => h.finalText.sourceLang == heard.decision.lang).firstOrNull;
      final slot = claim.peerSlot;
      if (voice == null && slot != null && slot.lang == heard.decision.lang) {
        final pin = _pin(slot);
        claim.pins = {slot.lang: pin};
        _discard(heard.finalText, 'awaiting_owner_reply');
        _emit(claim, heard, pin, heard.decision, voiceSlot: slot);
      } else {
        final chosen = voice ?? heard;
        for (final h in hearings) { if (h != chosen) _discard(h.finalText, 'peer_owns_reply'); }
        if (chosen != heard) _ignoreHearing(chosen.finalText, 'peer_supplied_reply');
        _emit(claim, heard, chosen.finalText.channel, heard.decision, voiceSlot: chosen.slot);
      }
    } else {
      final pins = claim.pins = {for (final h in hearings) h.finalText.sourceLang: _pin(h.slot)};
      for (final h in hearings) { pins[h.finalText.sourceLang]!.bind(h.finalText); }
      if (peer != null) _ignoreHearing(peer.finalText, 'pinned_hearing');
      final other = first.finalText.sourceLang.other;
      if (claim.peerSlot case final slot?) pins.putIfAbsent(other, () => _pin(slot));
      final consents = <Lang>{};
      BoundTurn? resolve(Lang lang) {
        claim.decidedLang = lang;
        pins.remove(lang.other)?.discard('pinned_language_selected');
        final p = pins[lang];
        if (p == null || p.retired) return null;
        consents.addAll(p.slot.consents);
        return p.channel ?? p;
      }
      final d = first.decision.verdict == Verdict.offPair ? first.decision :
          const LanguageDecision(Verdict.offPair, reason: 'live directions disagree');
      _emit(claim, first, null, d, consents: consents, resolve: resolve);
    }
    claim.peerSlot = null;
    _checkDrain();
  }
}
