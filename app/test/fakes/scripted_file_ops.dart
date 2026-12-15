import 'dart:io';

import 'package:live_translator_2/store/files.dart';

/// Keep real Windows sharing violations inside the physical operation. Scripted failures still hit
/// the production retry policy, with exactly the pauses and attempt counts observed by the test.
class ScriptedFileOps extends FileOps {
  ScriptedFileOps({required super.pause, required super.beforeAttempt});

  @override
  T retry<T>(T Function() op, {bool once = false}) {
    T write() {
      for (var i = 0; ; i++) {
        try {
          return op();
        } on FileSystemException catch (e) {
          const retryable = {5, 32, 33};
          if (!Platform.isWindows || !retryable.contains(e.osError?.errorCode) || i == 3) rethrow;
          sleep(Duration(milliseconds: 20 << i));
        }
      }
    }
    return super.retry(write, once: once);
  }
}
