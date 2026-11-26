import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/app_settings.dart';
import 'database.dart';

/// 把「文件夹 → 课程」镜像成磁盘上的真实目录，每门课程一个文件夹，里面是 课堂笔记.md。
///
/// 例如：文档/课堂同传记录/2026秋学期/経済学/第8回 価格弾力性/课堂笔记.md
class LibraryFiles {
  static const notesFileName = '课堂笔记.md';

  static bool get canOpenInExplorer => !kIsWeb && Platform.isWindows;

  static Future<String> rootPath(AppSettings s) async {
    if (s.exportRoot.isNotEmpty) return s.exportRoot;
    final docs = await getApplicationDocumentsDirectory();
    return p.join(docs.path, '课堂同传记录');
  }

  /// 把名称变成合法的 Windows/Android/iOS 目录名。
  static String safeName(String name) {
    var s = name.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '-').trim();
    s = s.replaceAll(RegExp(r'^[ .]+|[ .]+$'), '');
    if (s.length > 60) s = s.substring(0, 60).trim();
    return s.isEmpty ? '未命名' : s;
  }

  static Future<String> folderDirPath(AppSettings s, LectureDatabase db, int? folderId) async {
    final root = await rootPath(s);
    final path = await db.folderPath(folderId);
    return p.joinAll([root, ...path.map((f) => safeName(f.name))]);
  }

  static Future<String> courseDirPath(AppSettings s, LectureDatabase db, CourseRecord course) async {
    final parent = await folderDirPath(s, db, course.folderId);
    return p.join(parent, safeName(course.name));
  }

  /// 重命名 / 移动后，把旧目录搬到新位置（目标已存在时不覆盖）。
  static Future<void> relocate(String oldPath, String newPath) async {
    if (p.equals(oldPath, newPath)) return;
    try {
      final old = Directory(oldPath);
      if (!await old.exists()) return;
      if (await Directory(newPath).exists()) return;
      await Directory(p.dirname(newPath)).create(recursive: true);
      await old.rename(newPath);
    } catch (e) {
      debugPrint('移动目录失败：$oldPath → $newPath：$e');
    }
  }

  static Future<void> ensureDir(String dirPath) async {
    await Directory(dirPath).create(recursive: true);
  }

  static Future<void> writeNotes(String courseDir, String markdown) async {
    final dir = Directory(courseDir);
    await dir.create(recursive: true);
    await File(p.join(dir.path, notesFileName)).writeAsString(markdown);
  }

  static Future<void> openInExplorer(String path) async {
    await Directory(path).create(recursive: true);
    if (canOpenInExplorer) {
      await Process.run('explorer.exe', [path]);
    }
  }
}
