import 'package:flutter/material.dart';

import 'theme.dart';

class DeviceCheckSummary extends StatelessWidget {
  const DeviceCheckSummary({super.key, required this.result, required this.details});
  final Map<String, Object?> result;
  final String details;

  @override
  Widget build(BuildContext context) {
    final skin = AppTheme.of(context);
    final mic = result['microphone'] as Map<String, Object?>, output = result['output'] as Map<String, Object?>;
    Widget row(String label, Map<String, Object?> check, String success) {
      final passed = check['passed'] == true;
      return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(passed ? Icons.check_circle_outline : Icons.error_outline, size: 19,
            color: passed ? (skin.isLight ? Colors.green.shade800 : Colors.greenAccent) : skin.accentDanger),
        const SizedBox(width: 6),
        Expanded(child: Text('$label: ${passed ? success : check['error'] ?? 'Failed'}')),
      ]);
    }
    final khz = (mic['rate_hz'] as int) ~/ 1000;
    final seconds = ((mic['read_ms'] as int) / 1000).toStringAsFixed(1);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Column(key: const ValueKey('device-check-summary'), children: [
        row('Microphone', mic, 'OK ($khz kHz, $seconds s)'), const SizedBox(height: 4),
        row('Audio Output', output, 'OK'),
      ]),
      ExpansionTile(key: const PageStorageKey('device-check-details'),
          title: const Text('Technical details (JSON)'), tilePadding: EdgeInsets.zero,
          children: [Text(details, style: TextStyle(fontSize: 12, color: skin.textPrimary))]),
    ]);
  }
}
