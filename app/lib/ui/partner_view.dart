import 'package:flutter/material.dart';

import '../config/settings.dart';
import '../pipeline/language.dart';
import '../pipeline/turns.dart';
import 'controller.dart';
import 'theme.dart';
import 'turn_presentation.dart';

/// Opens on the chosen card, then follows new turns until the reader pins one.
class PartnerView extends StatefulWidget {
  const PartnerView({super.key, required this.controller, this.turnId});

  final AppController controller;
  final String? turnId;

  @override
  State<PartnerView> createState() => _PartnerViewState();
}

class _PartnerViewState extends State<PartnerView> {
  bool _flipped = false, _locked = false;
  Lang _followLang = Lang.en;
  Turn? _latestWhenOpened, _pinnedTurn;
  Turn? get _latest => widget.controller.session?.book.turns.reversed.where((t) => t.lang == _followLang).firstOrNull;

  void _openCard() {
    _pinnedTurn = widget.controller.session?.book.turns.where((t) => t.id == widget.turnId).lastOrNull;
    _followLang = _pinnedTurn?.lang ?? Lang.en;
    _latestWhenOpened = _latest;
    _locked = false;
  }

  void _followLatest() {
    if (!_locked && !identical(_latestWhenOpened, _latest)) _pinnedTurn = null;
  }

  void _changed() => setState(_followLatest);

  @override
  void initState() {
    super.initState();
    _openCard();
    widget.controller.transcriptUpdates.addListener(_changed);
  }

  @override
  void didUpdateWidget(PartnerView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.transcriptUpdates.removeListener(_changed);
      widget.controller.transcriptUpdates.addListener(_changed);
    }
    if (oldWidget.controller != widget.controller || oldWidget.turnId != widget.turnId) {
      _openCard();
    } else {
      _followLatest();
    }
  }

  @override
  void dispose() {
    widget.controller.transcriptUpdates.removeListener(_changed);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final turn = _pinnedTurn ?? _latest;
    return Scaffold(
      backgroundColor: AppTheme.of(context).paneTranslationBg,
      appBar: AppBar(title: const Text('Show Partner'), actions: [
        IconButton(key: const ValueKey('partner-lock-btn'),
            tooltip: _locked ? 'Unlock to follow latest' : 'Lock on this turn',
            icon: Icon(_locked ? Icons.push_pin : Icons.push_pin_outlined),
            onPressed: turn == null ? null : () => setState(() {
              _locked = !_locked;
              _pinnedTurn = _locked ? turn : null;
            })),
        IconButton(key: const ValueKey('flip'), tooltip: 'Flip',
            icon: Icon(Icons.screen_rotation_alt, color: AppTheme.of(context).accentYou),
            onPressed: () => setState(() => _flipped = !_flipped)),
      ]),
      body: SafeArea(top: false, child: _content(context, turn)),
    );
  }

  Widget _content(BuildContext context, Turn? turn) {
    final working = turn?.awaitingTranslation ?? true;
    final big = '${turn?.translation ?? ''}${working ? '…' : ''}';
    final size = big.runes.length < 16 ? 52.0 : (big.runes.length < 48 ? 40.0 : 30.0);
    final skin = AppTheme.of(context);
    final scale = widget.controller.settings.transcriptFontScale.factor;
    final red = TextStyle(fontSize: 22, fontWeight: FontWeight.w600, color: skin.errorText);
    return RotatedBox(
      key: const ValueKey('partner-text'),
      quarterTurns: _flipped ? 2 : 0,
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(big, textAlign: TextAlign.center, style: TextStyle(fontSize: size * scale, height: 1.3,
                  color: skin.textPrimary, fontWeight: FontWeight.w700,
                  fontFamily: skin.headingFontFamily, fontFamilyFallback: skin.headingFontFallback)),
              if (turn != null) ...[
                for (final mark in turn.marks)
                  if (mark.partnerWarning case final warning?) Text(warning, style: red)
                  else Tag(mark.label),
                const SizedBox(height: 24),
                Text(turn.heard,
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(color: skin.textSecondary)),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
