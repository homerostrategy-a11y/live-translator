import 'dart:async';

import 'package:flutter/material.dart';

import 'controller.dart';

/// Refresh storage on the Models tab without walking the audio directories on every transcript update.
class RecordingUsage extends StatefulWidget {
  const RecordingUsage({super.key, required this.controller});
  final AppController controller;

  @override
  State<RecordingUsage> createState() => _RecordingUsageState();
}

class _RecordingUsageState extends State<RecordingUsage> {
  int? _bytes;
  bool _reading = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
    _timer = Timer.periodic(const Duration(seconds: 5), (_) => unawaited(_refresh()));
  }

  Future<void> _refresh() async {
    if (_reading) return;
    _reading = true;
    try {
      final bytes = await widget.controller.readRecordingStorageBytes();
      if (mounted && bytes != _bytes) setState(() => _bytes = bytes);
    } catch (_) {
      // Keep the last measurement and retry on the next tick.
    } finally {
      _reading = false;
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = _bytes == null ? '…' : '${(_bytes! / (1024 * 1024)).toStringAsFixed(1)} MB';
    return Text('Recordings on device: $size. '
        'Keeps up to 1.5 GB for up to 14 days (latest call kept). Text history is kept forever.');
  }
}
