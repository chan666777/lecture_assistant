import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import 'core/app_logger.dart';
import 'core/app_settings.dart';
import 'data/database.dart';
import 'ui/library_page.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final settings = await AppSettings.load();
  await AppLogger.init(settings);
  final db = await LectureDatabase.open();
  runApp(LectureApp(settings: settings, db: db));
}

/// Windows 上指定中日文字体，避免中文用日文字形（或反过来）显示。
final bool _isWindows = !kIsWeb && Platform.isWindows;

TextStyle jaTextStyle(TextStyle base) => _isWindows
    ? base.copyWith(
        fontFamily: 'Yu Gothic UI',
        fontFamilyFallback: const ['Meiryo UI', 'Microsoft YaHei UI'],
      )
    : base;

TextStyle zhTextStyle(TextStyle base) => _isWindows
    ? base.copyWith(
        fontFamily: 'Microsoft YaHei UI',
        fontFamilyFallback: const ['Microsoft YaHei'],
      )
    : base;

class LectureApp extends StatelessWidget {
  const LectureApp({super.key, required this.settings, required this.db});

  final AppSettings settings;
  final LectureDatabase db;

  @override
  Widget build(BuildContext context) {
    final theme = ThemeData(
      colorSchemeSeed: const Color(0xFF3F51B5),
      useMaterial3: true,
      fontFamily: _isWindows ? 'Microsoft YaHei UI' : null,
    );
    return MaterialApp(
      title: '课堂同传助手',
      debugShowCheckedModeBanner: false,
      theme: theme,
      locale: const Locale('zh', 'CN'),
      home: LibraryPage(settings: settings, db: db),
    );
  }
}
