import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart' as sqf;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

DateTime _ms(Object? v) => DateTime.fromMillisecondsSinceEpoch((v as int?) ?? 0);

int _firstInt(List<Map<String, Object?>> rows) =>
    rows.isEmpty ? 0 : (rows.first.values.first as int?) ?? 0;

/// 文件夹：可以无限嵌套，用来整理课程（例如 2026秋学期 / 経済学）。
class FolderRecord {
  const FolderRecord({
    required this.id,
    required this.parentId,
    required this.name,
    required this.glossary,
    required this.createdAt,
    required this.updatedAt,
    this.itemCount = 0,
  });

  final int id;
  final int? parentId;
  final String name;

  /// 文件夹术语表：对文件夹内所有课程生效。
  final String glossary;
  final DateTime createdAt;
  final DateTime updatedAt;

  /// 直接子项数量（子文件夹 + 课程）。
  final int itemCount;

  factory FolderRecord.fromRow(Map<String, Object?> r) => FolderRecord(
        id: r['id'] as int,
        parentId: r['parent_id'] as int?,
        name: r['name'] as String,
        glossary: (r['glossary'] as String?) ?? '',
        createdAt: _ms(r['created_at']),
        updatedAt: _ms(r['updated_at']),
        itemCount: (r['item_count'] as int?) ?? 0,
      );
}

/// 课程：相当于 V3 的一份「课堂记录」。进入课程后可以多次听课，内容持续追加。
class CourseRecord {
  const CourseRecord({
    required this.id,
    required this.folderId,
    required this.name,
    required this.glossary,
    required this.createdAt,
    required this.updatedAt,
    this.sessionCount = 0,
    this.segmentCount = 0,
    this.totalDuration = Duration.zero,
    this.lastSessionAt,
  });

  final int id;
  final int? folderId;
  final String name;
  final String glossary;
  final DateTime createdAt;
  final DateTime updatedAt;
  final int sessionCount;
  final int segmentCount;
  final Duration totalDuration;
  final DateTime? lastSessionAt;

  factory CourseRecord.fromRow(Map<String, Object?> r) => CourseRecord(
        id: r['id'] as int,
        folderId: r['folder_id'] as int?,
        name: r['name'] as String,
        glossary: (r['glossary'] as String?) ?? '',
        createdAt: _ms(r['created_at']),
        updatedAt: _ms(r['updated_at']),
        sessionCount: (r['session_count'] as int?) ?? 0,
        segmentCount: (r['segment_count'] as int?) ?? 0,
        totalDuration: Duration(milliseconds: (r['total_ms'] as int?) ?? 0),
        lastSessionAt: r['last_session'] == null ? null : _ms(r['last_session']),
      );

  CourseRecord copyWith({String? name, String? glossary, int? folderId, bool clearFolder = false}) =>
      CourseRecord(
        id: id,
        folderId: clearFolder ? null : (folderId ?? this.folderId),
        name: name ?? this.name,
        glossary: glossary ?? this.glossary,
        createdAt: createdAt,
        updatedAt: DateTime.now(),
        sessionCount: sessionCount,
        segmentCount: segmentCount,
        totalDuration: totalDuration,
        lastSessionAt: lastSessionAt,
      );
}

/// 一次听课（点「开始听课」到「结束」）。
class ListenSession {
  const ListenSession({
    required this.id,
    required this.courseId,
    required this.startedAt,
    required this.duration,
    required this.asrProvider,
  });

  final int id;
  final int? courseId;
  final DateTime startedAt;
  final Duration duration;
  final String asrProvider;

  factory ListenSession.fromRow(Map<String, Object?> r) => ListenSession(
        id: r['id'] as int,
        courseId: r['course_id'] as int?,
        startedAt: _ms(r['started_at']),
        duration: Duration(milliseconds: (r['duration_ms'] as int?) ?? 0),
        asrProvider: (r['asr_provider'] as String?) ?? '',
      );
}

/// 单句：日语原文 + 中文译文。
class SegmentRecord {
  const SegmentRecord({
    required this.id,
    required this.sessionId,
    required this.seq,
    required this.time,
    required this.ja,
    required this.zh,
    required this.state,
  });

  final int id;
  final int sessionId;
  final int seq;
  final Duration time;
  final String ja;
  final String zh;
  final String state;

  factory SegmentRecord.fromRow(Map<String, Object?> r) => SegmentRecord(
        id: r['id'] as int,
        sessionId: r['session_id'] as int,
        seq: r['seq'] as int,
        time: Duration(milliseconds: r['time_ms'] as int),
        ja: r['ja'] as String,
        zh: (r['zh'] as String?) ?? '',
        state: (r['state'] as String?) ?? 'done',
      );
}

/// 搜索结果：命中的课程 + 命中片段。
class SearchHit {
  const SearchHit(this.course, this.snippet);
  final CourseRecord course;
  final String snippet;
}

/// 课程的实时整体总结（每 5 分钟自动更新或手动刷新）。
class CourseSummaryRecord {
  const CourseSummaryRecord({
    required this.courseId,
    required this.overallSummary,
    required this.latestTopic,
    required this.latestActivity,
    required this.summarizedSegmentCount,
    required this.updatedAt,
  });

  final int courseId;
  final String overallSummary;
  final String latestTopic;
  final String latestActivity;
  final int summarizedSegmentCount;
  final DateTime updatedAt;

  factory CourseSummaryRecord.fromRow(Map<String, Object?> r) => CourseSummaryRecord(
        courseId: r['course_id'] as int,
        overallSummary: (r['overall_summary'] as String?) ?? '',
        latestTopic: (r['latest_topic'] as String?) ?? '',
        latestActivity: (r['latest_activity'] as String?) ?? '',
        summarizedSegmentCount: (r['summarized_count'] as int?) ?? 0,
        updatedAt: _ms(r['updated_at']),
      );
}

/// 课程内容自动划分的小节（小标题 + ≤100字总结 + 对应句子范围）。
class CourseSectionRecord {
  const CourseSectionRecord({
    required this.id,
    required this.courseId,
    required this.seqOrder,
    required this.startIndex,
    required this.endIndex,
    required this.title,
    required this.summary,
    required this.updatedAt,
  });

  final int id;
  final int courseId;
  final int seqOrder;

  /// 在课程 segments 列表中的 0-based 起止下标（闭区间）
  final int startIndex;
  final int endIndex;
  final String title;
  final String summary;
  final DateTime updatedAt;

  factory CourseSectionRecord.fromRow(Map<String, Object?> r) => CourseSectionRecord(
        id: r['id'] as int,
        courseId: r['course_id'] as int,
        seqOrder: r['seq_order'] as int,
        startIndex: r['start_idx'] as int,
        endIndex: r['end_idx'] as int,
        title: (r['title'] as String?) ?? '',
        summary: (r['summary'] as String?) ?? '',
        updatedAt: _ms(r['updated_at']),
      );
}

/// 本地 SQLite 数据库：文件夹 → 课程 → 听课记录 → 逐句原文/译文 + 总结/小节。
class LectureDatabase {
  LectureDatabase._(this._db);

  final Database _db;
  static bool _ffiInitialized = false;
  static const schemaVersion = 3;

  static void ensureInitialized() {
    if (_ffiInitialized) return;
    if (!kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    } else if (!kIsWeb && (Platform.isIOS || Platform.isAndroid)) {
      databaseFactory = sqf.databaseFactorySqflitePlugin;
    }
    _ffiInitialized = true;
  }

  static Future<LectureDatabase> open() async {
    final dir = await getApplicationDocumentsDirectory();
    final dbDir = Directory(p.join(dir.path, 'lecture_assistant_data'));
    await dbDir.create(recursive: true);
    return openAt(p.join(dbDir.path, 'lectures.db'));
  }

  static Future<LectureDatabase> openAt(String path) async {
    ensureInitialized();
    final db = await databaseFactory.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: schemaVersion,
        onConfigure: (db) async => db.execute('PRAGMA foreign_keys = ON'),
        onCreate: _onCreate,
        onUpgrade: _onUpgrade,
      ),
    );
    return LectureDatabase._(db);
  }

  /// 供测试使用的内存数据库。
  static Future<LectureDatabase> openInMemory() => openAt(inMemoryDatabasePath);

  static Future<void> _createFolders(DatabaseExecutor db) => db.execute('''
      CREATE TABLE folders (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        parent_id INTEGER REFERENCES folders(id),
        name TEXT NOT NULL,
        glossary TEXT NOT NULL DEFAULT '',
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      )
    ''');

  static Future<void> _createSummaryTables(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS course_summaries (
        course_id INTEGER PRIMARY KEY REFERENCES courses(id) ON DELETE CASCADE,
        overall_summary TEXT NOT NULL DEFAULT '',
        latest_topic TEXT NOT NULL DEFAULT '',
        latest_activity TEXT NOT NULL DEFAULT '',
        summarized_count INTEGER NOT NULL DEFAULT 0,
        updated_at INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS course_sections (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        course_id INTEGER NOT NULL REFERENCES courses(id) ON DELETE CASCADE,
        seq_order INTEGER NOT NULL,
        start_idx INTEGER NOT NULL,
        end_idx INTEGER NOT NULL,
        title TEXT NOT NULL,
        summary TEXT NOT NULL DEFAULT '',
        updated_at INTEGER NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_sections_course ON course_sections(course_id, seq_order)',
    );
  }

  static Future<void> _onCreate(Database db, int version) async {
    await _createFolders(db);
    await db.execute('''
      CREATE TABLE courses (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        glossary TEXT NOT NULL DEFAULT '',
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL,
        folder_id INTEGER REFERENCES folders(id)
      )
    ''');
    await db.execute('''
      CREATE TABLE sessions (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        course_id INTEGER REFERENCES courses(id) ON DELETE SET NULL,
        title TEXT NOT NULL,
        started_at INTEGER NOT NULL,
        duration_ms INTEGER NOT NULL DEFAULT 0,
        asr_provider TEXT NOT NULL DEFAULT '',
        updated_at INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE segments (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        session_id INTEGER NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
        seq INTEGER NOT NULL,
        time_ms INTEGER NOT NULL,
        ja TEXT NOT NULL,
        zh TEXT NOT NULL DEFAULT '',
        state TEXT NOT NULL DEFAULT 'done'
      )
    ''');
    await _createSummaryTables(db);
    await _createIndexes(db);
  }

  static Future<void> _createIndexes(DatabaseExecutor db) async {
    await db.execute('CREATE INDEX IF NOT EXISTS idx_segments_session ON segments(session_id, seq)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_sessions_course ON sessions(course_id, started_at)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_courses_folder ON courses(folder_id)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_folders_parent ON folders(parent_id)');
  }

  /// v1 → v2：新增文件夹；以前没有归属课程的听课记录统一放进「未归类的历史记录」课程。
  static Future<void> _onUpgrade(Database db, int oldVersion, int newVersion) async {
    if (oldVersion < 2) {
      await _createFolders(db);
      await db.execute('ALTER TABLE courses ADD COLUMN folder_id INTEGER REFERENCES folders(id)');
      final orphan = _firstInt(
          await db.rawQuery('SELECT COUNT(*) FROM sessions WHERE course_id IS NULL'));
      if (orphan > 0) {
        final now = DateTime.now().millisecondsSinceEpoch;
        final id = await db.insert('courses', {
          'name': '未归类的历史记录',
          'glossary': '',
          'created_at': now,
          'updated_at': now,
        });
        await db.update('sessions', {'course_id': id}, where: 'course_id IS NULL');
      }
      await _createIndexes(db);
    }
    if (oldVersion < 3) {
      await _createSummaryTables(db);
    }
  }

  // ------------------------------------------------------------------ 命名检查

  /// 同一个文件夹里，文件夹和课程不能重名（磁盘上会对应同名目录）。
  Future<bool> isNameTaken(
    int? parentFolderId,
    String name, {
    int? excludeFolderId,
    int? excludeCourseId,
  }) async {
    final n = name.trim().toLowerCase();
    final f = await _db.rawQuery(
      'SELECT id FROM folders WHERE parent_id IS ? AND lower(trim(name)) = ? AND id IS NOT ?',
      [parentFolderId, n, excludeFolderId],
    );
    if (f.isNotEmpty) return true;
    final c = await _db.rawQuery(
      'SELECT id FROM courses WHERE folder_id IS ? AND lower(trim(name)) = ? AND id IS NOT ?',
      [parentFolderId, n, excludeCourseId],
    );
    return c.isNotEmpty;
  }

  // ------------------------------------------------------------------ 文件夹

  static const _folderSelect = '''
    SELECT f.*,
      (SELECT COUNT(*) FROM folders x WHERE x.parent_id = f.id) +
      (SELECT COUNT(*) FROM courses c WHERE c.folder_id = f.id) AS item_count
    FROM folders f
  ''';

  Future<List<FolderRecord>> listFolders(int? parentId) async {
    final rows = await _db.rawQuery(
      '$_folderSelect WHERE f.parent_id IS ? ORDER BY f.name COLLATE NOCASE',
      [parentId],
    );
    return rows.map(FolderRecord.fromRow).toList();
  }

  Future<List<FolderRecord>> listAllFolders() async {
    final rows = await _db.rawQuery('$_folderSelect ORDER BY f.name COLLATE NOCASE');
    return rows.map(FolderRecord.fromRow).toList();
  }

  Future<FolderRecord?> getFolder(int id) async {
    final rows = await _db.rawQuery('$_folderSelect WHERE f.id = ? LIMIT 1', [id]);
    return rows.isEmpty ? null : FolderRecord.fromRow(rows.first);
  }

  /// 从根到 [folderId] 的路径（含自身）。
  Future<List<FolderRecord>> folderPath(int? folderId) async {
    final path = <FolderRecord>[];
    var id = folderId;
    var guard = 0;
    while (id != null && guard++ < 64) {
      final f = await getFolder(id);
      if (f == null) break;
      path.insert(0, f);
      id = f.parentId;
    }
    return path;
  }

  /// [folderId] 自身及所有子孙文件夹 id。
  Future<List<int>> descendantFolderIds(int folderId) async {
    final rows = await _db.rawQuery('''
      WITH RECURSIVE sub(id) AS (
        SELECT ?
        UNION ALL
        SELECT f.id FROM folders f JOIN sub ON f.parent_id = sub.id
      )
      SELECT id FROM sub
    ''', [folderId]);
    return rows.map((r) => r['id'] as int).toList();
  }

  Future<FolderRecord> createFolder({required String name, int? parentId, String glossary = ''}) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final id = await _db.insert('folders', {
      'parent_id': parentId,
      'name': name.trim(),
      'glossary': glossary,
      'created_at': now,
      'updated_at': now,
    });
    return (await getFolder(id))!;
  }

  Future<void> updateFolder({required int id, String? name, String? glossary}) async {
    await _db.update(
      'folders',
      {
        'name': ?name?.trim(),
        'glossary': ?glossary,
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// 移动文件夹；不能移动到自己或自己的子文件夹里。
  Future<void> moveFolder(int id, int? newParentId) async {
    if (newParentId != null) {
      final blocked = await descendantFolderIds(id);
      if (blocked.contains(newParentId)) {
        throw ArgumentError('不能把文件夹移动到它自己或它的子文件夹里');
      }
    }
    await _db.update(
      'folders',
      {'parent_id': newParentId, 'updated_at': DateTime.now().millisecondsSinceEpoch},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// 文件夹内（含子文件夹）的文件夹数和课程数，用于删除确认。
  Future<(int folders, int courses)> countFolderContents(int id) async {
    final ids = await descendantFolderIds(id);
    final marks = List.filled(ids.length, '?').join(',');
    final courses = _firstInt(
        await _db.rawQuery('SELECT COUNT(*) FROM courses WHERE folder_id IN ($marks)', ids));
    return (ids.length - 1, courses);
  }

  /// 删除文件夹及其中所有子文件夹、课程和听课记录。
  Future<void> deleteFolder(int id) async {
    final ids = await descendantFolderIds(id);
    final marks = List.filled(ids.length, '?').join(',');
    await _db.transaction((txn) async {
      await txn.rawDelete('''
        DELETE FROM segments WHERE session_id IN (
          SELECT s.id FROM sessions s JOIN courses c ON c.id = s.course_id
          WHERE c.folder_id IN ($marks)
        )
      ''', ids);
      await txn.rawDelete('''
        DELETE FROM sessions WHERE course_id IN (
          SELECT id FROM courses WHERE folder_id IN ($marks)
        )
      ''', ids);
      await txn.rawDelete('DELETE FROM courses WHERE folder_id IN ($marks)', ids);
      // 先删最深的文件夹，避免外键冲突
      for (final fid in ids.reversed) {
        await txn.delete('folders', where: 'id = ?', whereArgs: [fid]);
      }
    });
  }

  // ------------------------------------------------------------------ 课程

  static const _courseSelect = '''
    SELECT c.*,
      (SELECT COUNT(*) FROM sessions s WHERE s.course_id = c.id) AS session_count,
      (SELECT COUNT(*) FROM segments g JOIN sessions s ON s.id = g.session_id
        WHERE s.course_id = c.id) AS segment_count,
      (SELECT COALESCE(SUM(s.duration_ms), 0) FROM sessions s WHERE s.course_id = c.id) AS total_ms,
      (SELECT MAX(s.started_at) FROM sessions s WHERE s.course_id = c.id) AS last_session
    FROM courses c
  ''';

  Future<List<CourseRecord>> listCourses(int? folderId) async {
    final rows = await _db.rawQuery(
      '$_courseSelect WHERE c.folder_id IS ? '
      'ORDER BY COALESCE(last_session, c.updated_at) DESC, c.id DESC',
      [folderId],
    );
    return rows.map(CourseRecord.fromRow).toList();
  }

  Future<CourseRecord?> getCourse(int id) async {
    final rows = await _db.rawQuery('$_courseSelect WHERE c.id = ? LIMIT 1', [id]);
    return rows.isEmpty ? null : CourseRecord.fromRow(rows.first);
  }

  Future<CourseRecord> createCourse({required String name, int? folderId, String glossary = ''}) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final id = await _db.insert('courses', {
      'name': name.trim(),
      'glossary': glossary,
      'folder_id': folderId,
      'created_at': now,
      'updated_at': now,
    });
    return (await getCourse(id))!;
  }

  Future<void> updateCourse({required int id, String? name, String? glossary}) async {
    await _db.update(
      'courses',
      {
        'name': ?name?.trim(),
        'glossary': ?glossary,
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  Future<void> moveCourse(int id, int? folderId) async {
    await _db.update(
      'courses',
      {'folder_id': folderId, 'updated_at': DateTime.now().millisecondsSinceEpoch},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  Future<void> touchCourse(int id) async {
    await _db.update(
      'courses',
      {'updated_at': DateTime.now().millisecondsSinceEpoch},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// 删除课程及其全部听课记录。
  Future<void> deleteCourse(int id) async {
    await _db.transaction((txn) async {
      await txn.rawDelete(
        'DELETE FROM segments WHERE session_id IN (SELECT id FROM sessions WHERE course_id = ?)',
        [id],
      );
      await txn.delete('sessions', where: 'course_id = ?', whereArgs: [id]);
      await txn.delete('courses', where: 'id = ?', whereArgs: [id]);
    });
  }

  /// 按课程名、日语原文、中文译文搜索课程。
  Future<List<SearchHit>> search(String query) async {
    final q = query.trim();
    if (q.isEmpty) return const [];
    final like = '%$q%';
    final rows = await _db.rawQuery('''
      SELECT c.id AS cid,
        (SELECT g.ja || ' / ' || g.zh FROM segments g JOIN sessions s ON s.id = g.session_id
          WHERE s.course_id = c.id AND (g.ja LIKE ? OR g.zh LIKE ?) LIMIT 1) AS snippet
      FROM courses c
      WHERE c.name LIKE ? OR EXISTS (
        SELECT 1 FROM segments g JOIN sessions s ON s.id = g.session_id
        WHERE s.course_id = c.id AND (g.ja LIKE ? OR g.zh LIKE ?)
      )
      ORDER BY c.updated_at DESC
      LIMIT 100
    ''', [like, like, like, like, like]);
    final hits = <SearchHit>[];
    for (final r in rows) {
      final course = await getCourse(r['cid'] as int);
      if (course != null) hits.add(SearchHit(course, (r['snippet'] as String?) ?? ''));
    }
    return hits;
  }

  // ------------------------------------------------------------------ 听课记录

  Future<int> createSession({
    required int courseId,
    required DateTime startedAt,
    String asrProvider = '',
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final id = await _db.insert('sessions', {
      'course_id': courseId,
      'title': '',
      'started_at': startedAt.millisecondsSinceEpoch,
      'duration_ms': 0,
      'asr_provider': asrProvider,
      'updated_at': now,
    });
    await touchCourse(courseId);
    return id;
  }

  Future<void> updateSessionDuration(int id, Duration duration) async {
    await _db.update(
      'sessions',
      {
        'duration_ms': duration.inMilliseconds,
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  Future<void> deleteSession(int id) async {
    await _db.delete('sessions', where: 'id = ?', whereArgs: [id]);
  }

  Future<List<ListenSession>> listCourseSessions(int courseId) async {
    final rows = await _db.query(
      'sessions',
      where: 'course_id = ?',
      whereArgs: [courseId],
      orderBy: 'started_at ASC, id ASC',
    );
    return rows.map(ListenSession.fromRow).toList();
  }

  // ------------------------------------------------------------------ 句子

  Future<int> insertSegment({
    required int sessionId,
    required int seq,
    required Duration time,
    required String ja,
    String zh = '',
    String state = 'waiting',
  }) {
    return _db.insert('segments', {
      'session_id': sessionId,
      'seq': seq,
      'time_ms': time.inMilliseconds,
      'ja': ja,
      'zh': zh,
      'state': state,
    });
  }

  Future<void> updateSegment({required int id, required String zh, required String state}) async {
    await _db.update('segments', {'zh': zh, 'state': state}, where: 'id = ?', whereArgs: [id]);
  }

  Future<List<SegmentRecord>> listSegments(int sessionId) async {
    final rows = await _db.query(
      'segments',
      where: 'session_id = ?',
      whereArgs: [sessionId],
      orderBy: 'seq ASC, id ASC',
    );
    return rows.map(SegmentRecord.fromRow).toList();
  }

  /// 课程内全部句子（按听课时间顺序）。
  Future<List<SegmentRecord>> listCourseSegments(int courseId) async {
    final rows = await _db.rawQuery('''
      SELECT g.* FROM segments g JOIN sessions s ON s.id = g.session_id
      WHERE s.course_id = ?
      ORDER BY s.started_at ASC, s.id ASC, g.seq ASC, g.id ASC
    ''', [courseId]);
    return rows.map(SegmentRecord.fromRow).toList();
  }

  // ------------------------------------------------------------------ 课程总结与小节

  Future<CourseSummaryRecord?> getCourseSummary(int courseId) async {
    final rows = await _db.query(
      'course_summaries',
      where: 'course_id = ?',
      whereArgs: [courseId],
      limit: 1,
    );
    return rows.isEmpty ? null : CourseSummaryRecord.fromRow(rows.first);
  }

  Future<void> upsertCourseSummary({
    required int courseId,
    required String overallSummary,
    required String latestTopic,
    required String latestActivity,
    required int summarizedSegmentCount,
  }) async {
    await _db.insert(
      'course_summaries',
      {
        'course_id': courseId,
        'overall_summary': overallSummary,
        'latest_topic': latestTopic,
        'latest_activity': latestActivity,
        'summarized_count': summarizedSegmentCount,
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      conflictAlgorithm: sqf.ConflictAlgorithm.replace,
    );
  }

  Future<List<CourseSectionRecord>> listCourseSections(int courseId) async {
    final rows = await _db.query(
      'course_sections',
      where: 'course_id = ?',
      whereArgs: [courseId],
      orderBy: 'seq_order ASC, id ASC',
    );
    return rows.map(CourseSectionRecord.fromRow).toList();
  }

  Future<void> replaceCourseSections(
    int courseId,
    List<({int startIndex, int endIndex, String title, String summary})> sections,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await _db.transaction((txn) async {
      await txn.delete('course_sections', where: 'course_id = ?', whereArgs: [courseId]);
      for (var i = 0; i < sections.length; i++) {
        final s = sections[i];
        await txn.insert('course_sections', {
          'course_id': courseId,
          'seq_order': i,
          'start_idx': s.startIndex,
          'end_idx': s.endIndex,
          'title': s.title,
          'summary': s.summary,
          'updated_at': now,
        });
      }
    });
  }

  Future<void> close() => _db.close();
}
