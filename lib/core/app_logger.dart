import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'app_settings.dart';
import '../data/library_files.dart';

/// 轻量持久化运行日志：同时保存在内存和 `<笔记根目录>/app.log`，
/// iPhone 上既可在「设置 → 查看运行日志」里直接查看复制，也可在「文件」App 里找到 app.log。
class AppLogger {
  AppLogger._();

  static const _maxMemoryLines = 600;
  static const _maxFileBytes = 512 * 1024; // 512 KB 自动轮转

  static final _memory = ListQueue<String>();
  static File? _file;
  static Future<void> _writeChain = Future.value();

  static String? get logFilePath => _file?.path;

  static Future<void> init(AppSettings settings) async {
    try {
      final root = await LibraryFiles.rootPath(settings);
      await Directory(root).create(recursive: true);
      _file = File(p.join(root, 'app.log'));
      if (await _file!.exists() && await _file!.length() > _maxFileBytes) {
        final backup = File(p.join(root, 'app.log.old'));
        if (await backup.exists()) await backup.delete();
        await _file!.rename(backup.path);
      }
      log('APP', '启动完成 (${Platform.operatingSystem})，日志路径：${_file!.path}');
    } catch (e) {
      debugPrint('初始化日志失败：$e');
    }
  }

  static void log(String tag, String message) {
    final now = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    String three(int n) => n.toString().padLeft(3, '0');
    final ts = '${two(now.hour)}:${two(now.minute)}:${two(now.second)}.${three(now.millisecond)}';
    final line = '[$ts][$tag] $message';

    _memory.addLast(line);
    while (_memory.length > _maxMemoryLines) {
      _memory.removeFirst();
    }
    debugPrint(line);

    final f = _file;
    if (f != null) {
      _writeChain = _writeChain.then((_) async {
        try {
          await f.writeAsString('$line\n', mode: FileMode.append, flush: true);
        } catch (_) {}
      });
    }
  }

  static String dump() => _memory.join('\n');

  static Future<void> clear() async {
    _memory.clear();
    final f = _file;
    if (f != null) {
      try {
        if (await f.exists()) await f.writeAsString('');
      } catch (_) {}
    }
  }
}
