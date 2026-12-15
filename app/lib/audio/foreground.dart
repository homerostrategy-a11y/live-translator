import 'dart:io';

import 'package:flutter/services.dart';

/// Android's microphone foreground service and screen wake lock for one capture owner.
class ForegroundService {
  static const MethodChannel _channel = MethodChannel('com.homer.livetranslator2/foreground');

  Future<bool?> readAudioRoute() async {
    if (!Platform.isAndroid) return null;
    try { return await _channel.invokeMethod<bool>('hasHeadset'); } catch (_) { return null; }
  }

  void watchAudioRoute(void Function(bool hasHeadset) onChanged) {
    if (!Platform.isAndroid) return;
    var receivedEvent = false; // A device change can arrive before the initial query returns.
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'audioRoute' && call.arguments is bool) {
        receivedEvent = true;
        onChanged(call.arguments as bool);
      }
    });
    readAudioRoute().then<void>((has) {
      if (!receivedEvent && has != null) onChanged(has);
    }).ignore();
  }

  Future<bool> start({String title = 'Live Translator 2 active', String text = 'Listening for EN ↔ ZH speech',
      int owner = 0}) async {
    if (!Platform.isAndroid) return true;
    try {
      return await _channel.invokeMethod<bool>('start', {'title': title, 'text': text, 'owner': owner}) == true;
    } catch (_) {
      return false;
    }
  }

  Future<void> stop({int owner = 0}) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('stop', {'owner': owner});
    } catch (_) {}
  }
}
