import 'package:flutter/widgets.dart';

import 'config/paths.dart';
import 'ui/app.dart';
import 'ui/controller.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final paths = await AppPaths.resolve();
  runApp(LiveTranslatorApp(controller: AppController(paths: paths)));
}
