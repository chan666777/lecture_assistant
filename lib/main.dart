import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import 'core/app_logger.dart';
import 'core/app_settings.dart';
import 'data/database.dart';
import 'ui/library_page.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // 立刻渲染首帧让窗口秒开，避免 Windows 端等待 OneDrive/SQLite 初始化时窗口长期不可见
  runApp(const _BootstrapApp());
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

ThemeData _buildTheme() => ThemeData(
      colorSchemeSeed: const Color(0xFF3F51B5),
      useMaterial3: true,
      fontFamily: _isWindows ? 'Microsoft YaHei UI' : null,
    );

class _BootstrapApp extends StatefulWidget {
  const _BootstrapApp();

  @override
  State<_BootstrapApp> createState() => _BootstrapAppState();
}

class _BootstrapAppState extends State<_BootstrapApp> {
  AppSettings? _settings;
  LectureDatabase? _db;
  String? _error;

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    try {
      final settings = await AppSettings.load();
      unawaited(AppLogger.init(settings));
      final db = await LectureDatabase.open();
      if (!mounted) return;
      setState(() {
        _settings = settings;
        _db = db;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '启动初始化失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_settings != null && _db != null) {
      return LectureApp(settings: _settings!, db: _db!);
    }
    return MaterialApp(
      title: '课堂同传助手',
      debugShowCheckedModeBanner: false,
      theme: _buildTheme(),
      locale: const Locale('zh', 'CN'),
      home: Scaffold(
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: _error != null
                ? Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.error_outline, size: 48, color: Colors.red),
                      const SizedBox(height: 12),
                      SelectableText(_error!, textAlign: TextAlign.center),
                      const SizedBox(height: 16),
                      FilledButton(
                        onPressed: () {
                          setState(() => _error = null);
                          _init();
                        },
                        child: const Text('重试'),
                      ),
                    ],
                  )
                : const Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      CircularProgressIndicator(),
                      SizedBox(height: 16),
                      Text('正在打开课堂同传助手…'),
                    ],
                  ),
          ),
        ),
      ),
    );
  }
}

class LectureApp extends StatelessWidget {
  const LectureApp({super.key, required this.settings, required this.db});

  final AppSettings settings;
  final LectureDatabase db;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '课堂同传助手',
      debugShowCheckedModeBanner: false,
      theme: _buildTheme(),
      locale: const Locale('zh', 'CN'),
      home: LibraryPage(settings: settings, db: db),
    );
  }
}
