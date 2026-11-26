import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:record/record.dart';

import '../asr/asr_engine.dart';
import '../asr/providers.dart';
import '../audio/system_audio.dart';
import '../data/database.dart';
import '../data/library_files.dart';
import '../llm/summarizer.dart';
import '../llm/translator.dart';
import 'app_logger.dart';
import 'app_settings.dart';
import 'segmenter.dart';

enum SessionStatus { idle, connecting, running, stopping }

enum TranslationState { waiting, translating, done, failed, skipped }

/// 一句课堂发言：日语原文 + 中文译文。
class Segment {
  Segment(this.id, this.ja, this.time, {required this.sessionKey, this.dbId});

  final int id;
  final String ja;

  /// 相对本次听课开始的时间
  final Duration time;

  /// 属于哪一次听课（数据库 session id；无数据库时为负数临时 id）
  final int sessionKey;
  int? dbId;
  String zh = '';
  TranslationState state = TranslationState.waiting;
  String? error;
}

/// 一次听课的元信息（用于在界面和笔记里画分隔线）。
class SessionInfo {
  SessionInfo(this.startedAt, this.duration);
  final DateTime startedAt;
  Duration duration;
}

/// 一门课程的听课流程：
/// 音频采集 → ASR → 分句 → 批量修复式翻译（默认每 10 句，可随时手动提前翻译）
/// → 每 5 分钟自动总结+自动分小节（可随时手动提前总结）→ SQLite + Markdown 保存。
class SessionController extends ChangeNotifier {
  SessionController(
    this.settings, {
    required this.course,
    this.db,
    Translator? translator,
    LectureSummarizer? summarizer,
  })  : translator = translator ?? Translator(settings),
        summarizer = summarizer ?? LectureSummarizer(settings) {
    _segmenter = Segmenter(onSentence: _addSegment);
    unawaited(_load());
  }

  final AppSettings settings;
  final LectureDatabase? db;
  final Translator translator;
  final LectureSummarizer summarizer;
  late final Segmenter _segmenter;

  CourseRecord course;
  List<FolderRecord> folderPath = const [];

  final List<Segment> segments = [];
  final Map<int, SessionInfo> sessions = {};
  CourseSummaryRecord? summary;
  List<CourseSectionRecord> sections = const [];

  bool loading = true;
  bool summarizing = false;
  String? summaryError;
  bool translating = false;

  SessionStatus status = SessionStatus.idle;
  String partial = '';
  String? error;
  double level = 0;
  String? notesDir;
  int? _currentSession;
  int _localSessionSeq = 0;
  bool _usingLoopback = false;

  final _clock = Stopwatch();
  AsrEngine? _engine;
  StreamSubscription<AsrEvent>? _asrSub;
  AudioRecorder? _recorder;
  StreamSubscription<Uint8List>? _audioSub;
  final _audioBuf = BytesBuilder(copy: false);
  Timer? _ticker;
  Timer? _summaryTimer;
  Timer? _saveTimer;

  /// 排队等待批量翻译的批次队列
  final _batchQueue = Queue<List<Segment>>();

  /// 尚未凑满一批（translateBatchSize）的待翻译句子
  final List<Segment> _pendingBatch = [];

  int _nextId = 0;
  bool _disposed = false;

  bool get isIdle => status == SessionStatus.idle;
  bool get isRunning => status == SessionStatus.running;
  bool get usesAudio => _engine?.needsAudio ?? false;
  bool get usingSystemAudio => _usingLoopback;
  Duration get elapsed => _clock.elapsed;

  Duration get totalDuration {
    var total = Duration.zero;
    for (final e in sessions.entries) {
      total += e.key == _currentSession ? _clock.elapsed : e.value.duration;
    }
    return total;
  }

  String get pendingText => _segmenter.pending;

  /// 全局术语表 + 各级文件夹术语表 + 课程术语表
  String get effectiveGlossary => [
        settings.glossary,
        ...folderPath.map((f) => f.glossary),
        course.glossary,
      ].map((g) => g.trim()).where((g) => g.isNotEmpty).join('\n');

  /// 当前所有尚未翻译完成（waiting / skipped / failed 且不在翻译中）的句子数。
  int get untranslatedCount => segments
      .where((s) =>
          s.state == TranslationState.waiting ||
          s.state == TranslationState.skipped ||
          s.state == TranslationState.failed)
      .length;

  /// 当前最新小节（供翻译提示词使用）。
  String get latestSectionBrief {
    if (sections.isEmpty) return '';
    final last = sections.last;
    return '「${last.title}」：${last.summary}';
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void clearError() {
    error = null;
    _notify();
  }

  void clearSummaryError() {
    summaryError = null;
    _notify();
  }

  // ---------------------------------------------------------------- 载入课程
  Future<void> _load() async {
    final database = db;
    if (database != null) {
      try {
        folderPath = await database.folderPath(course.folderId);
        for (final s in await database.listCourseSessions(course.id)) {
          sessions[s.id] = SessionInfo(s.startedAt, s.duration);
        }
        for (final r in await database.listCourseSegments(course.id)) {
          final seg = Segment(_nextId++, r.ja, r.time, sessionKey: r.sessionId, dbId: r.id)
            ..zh = r.zh
            ..state = TranslationState.values.firstWhere(
              (e) => e.name == r.state,
              orElse: () => r.zh.isNotEmpty ? TranslationState.done : TranslationState.skipped,
            );
          if (seg.state == TranslationState.translating) {
            seg.state = seg.zh.isEmpty ? TranslationState.waiting : TranslationState.done;
          }
          segments.add(seg);
        }
        summary = await database.getCourseSummary(course.id);
        sections = await database.listCourseSections(course.id);
        notesDir = await LibraryFiles.courseDirPath(settings, database, course);
      } catch (e) {
        error = '读取课程记录失败：$e';
      }
    }
    loading = false;
    _notify();
  }

  Future<void> reloadCourseInfo() async {
    final database = db;
    if (database == null) return;
    final fresh = await database.getCourse(course.id);
    if (fresh != null) course = fresh;
    folderPath = await database.folderPath(course.folderId);
    notesDir = await LibraryFiles.courseDirPath(settings, database, course);
    _notify();
  }

  Future<void> updateCourseGlossary(String glossary) async {
    course = course.copyWith(glossary: glossary);
    await db?.updateCourse(id: course.id, glossary: glossary);
    _notify();
  }

  // ---------------------------------------------------------------- 开始 / 结束
  Future<void> start() async {
    if (!isIdle || loading) return;
    error = null;
    final provider = settings.asrProvider;
    if (provider.needsKey && settings.asrKey(provider).isEmpty) {
      error = '请先在「设置」里填写 ${provider.label} 的 API Key';
      _notify();
      return;
    }
    status = SessionStatus.connecting;
    _notify();

    final startedAt = DateTime.now();
    int sessionKey;
    try {
      sessionKey = db != null
          ? await db!.createSession(
              courseId: course.id,
              startedAt: startedAt,
              asrProvider: provider.label,
            )
          : -(++_localSessionSeq);
    } catch (e) {
      error = '创建听课记录失败：$e';
      status = SessionStatus.idle;
      _notify();
      return;
    }
    _currentSession = sessionKey;
    sessions[sessionKey] = SessionInfo(startedAt, Duration.zero);
    _clock
      ..reset()
      ..start();

    final terms = parseGlossary(effectiveGlossary).keys.toList();
    final engine = createAsrEngine(settings, hintTerms: terms);
    _engine = engine;
    _asrSub = engine.events.listen(_onAsrEvent);
    try {
      await engine.connect();
      if (engine.needsAudio) await _startAudio(engine);
    } catch (e) {
      error = e.toString().replaceFirst('Exception: ', '');
      await _teardown();
      await _discardEmptySession();
      status = SessionStatus.idle;
      _notify();
      return;
    }
    status = SessionStatus.running;
    AppLogger.log('SESSION', '开始听课：${course.name}，识别=${provider.label}');
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) => _notify());
    _startSummaryTimer();
    _notify();
  }

  void _startSummaryTimer() {
    _summaryTimer?.cancel();
    final mins = settings.autoSummaryMinutes;
    if (mins <= 0) return;
    _summaryTimer = Timer.periodic(Duration(minutes: mins), (_) {
      if (_disposed || !isRunning || summarizing || !settings.llmConfigured) return;
      final lastCount = summary?.summarizedSegmentCount ?? 0;
      if (segments.length > lastCount) {
        AppLogger.log('SUMMARY', '触发定时自动总结（每 $mins 分钟，当前 ${segments.length} 句）');
        unawaited(summarizeNow());
      }
    });
  }

  Future<void> _startAudio(AsrEngine engine) async {
    final useLoopback =
        settings.audioSource == AudioSource.systemAudio && SystemAudioCapture.isSupported;
    _usingLoopback = useLoopback;
    final chunkBytes = engine.sampleRate * 2 ~/ 10;

    void onData(Uint8List data) {
      _updateLevel(data);
      _audioBuf.add(data);
      if (_audioBuf.length >= chunkBytes) engine.sendAudio(_audioBuf.takeBytes());
    }

    if (useLoopback) {
      final stream = await SystemAudioCapture.startStream(sampleRate: engine.sampleRate);
      _audioSub = stream.listen(onData, onError: (Object e) {
        error = '系统音频采集失败：$e';
        if (status == SessionStatus.running) unawaited(stop());
      });
      return;
    }

    final rec = _recorder ??= AudioRecorder();
    if (!await rec.hasPermission()) {
      throw Exception('没有麦克风权限，请在系统设置中允许本应用使用麦克风');
    }
    InputDevice? device;
    final id = settings.inputDeviceId;
    if (id.isNotEmpty) {
      for (final d in await rec.listInputDevices()) {
        if (d.id == id) device = d;
      }
    }
    final stream = await rec.startStream(RecordConfig(
      encoder: AudioEncoder.pcm16bits,
      sampleRate: engine.sampleRate,
      numChannels: 1,
      device: device,
      autoGain: true,
      noiseSuppress: true,
    ));
    _audioSub = stream.listen(onData);
  }

  void _updateLevel(Uint8List data) {
    final bd = ByteData.sublistView(data);
    final n = data.length ~/ 2;
    if (n == 0) return;
    var sum = 0.0;
    for (var i = 0; i < n; i++) {
      final v = bd.getInt16(i * 2, Endian.little) / 32768.0;
      sum += v * v;
    }
    final rms = math.sqrt(sum / n);
    final db = 20 * math.log(rms + 1e-9) / math.ln10;
    final target = ((db + 60) / 60).clamp(0.0, 1.0);
    level = level * 0.6 + target * 0.4;
  }

  Future<void> stop() async {
    if (status != SessionStatus.running && status != SessionStatus.connecting) return;
    status = SessionStatus.stopping;
    _notify();
    await _teardown();
    _segmenter.flush();
    partial = '';
    level = 0;
    final key = _currentSession;
    if (key != null) {
      sessions[key]?.duration = _clock.elapsed;
      if (key > 0) {
        try {
          await db?.updateSessionDuration(key, _clock.elapsed);
          await db?.touchCourse(course.id);
        } catch (e) {
          debugPrint('保存听课时长失败：$e');
        }
      }
    }
    await _discardEmptySession();
    _currentSession = null;
    status = SessionStatus.idle;
    // 停止听课时，若有凑不够一整批的尾句，自动发一次翻译收尾
    if (settings.llmConfigured && _pendingBatch.isNotEmpty) {
      _enqueuePendingBatch();
    }
    _notify();
    await exportNotes();
  }

  Future<void> _discardEmptySession() async {
    final key = _currentSession;
    if (key == null || segments.any((s) => s.sessionKey == key)) return;
    sessions.remove(key);
    _currentSession = null;
    if (key > 0) {
      try {
        await db?.deleteSession(key);
      } catch (_) {}
    }
  }

  Future<void> _teardown() async {
    _ticker?.cancel();
    _summaryTimer?.cancel();
    _clock.stop();
    final audioSub = _audioSub;
    _audioSub = null;
    if (audioSub != null) await audioSub.cancel();
    if (_usingLoopback) {
      await SystemAudioCapture.stop();
      _usingLoopback = false;
    }
    if (_recorder != null) {
      try {
        await _recorder!.stop();
      } catch (_) {}
    }
    final engine = _engine;
    _engine = null;
    if (engine != null) {
      if (_audioBuf.isNotEmpty) engine.sendAudio(_audioBuf.takeBytes());
      try {
        await engine.close();
      } catch (_) {}
    }
    final asrSub = _asrSub;
    _asrSub = null;
    if (asrSub != null) unawaited(asrSub.cancel());
  }

  void _onAsrEvent(AsrEvent e) {
    switch (e) {
      case AsrPartial(:final text):
        partial = text;
      case AsrFinal(:final text):
        _segmenter.addFinal(text);
      case AsrEndpoint():
        _segmenter.endpoint();
      case AsrError(:final message):
        error = message;
        if (status == SessionStatus.running) unawaited(stop());
    }
    _notify();
  }

  // ---------------------------------------------------------------- 句子与批量翻译
  void _addSegment(String ja) {
    final key = _currentSession;
    if (key == null) return;
    final seg = Segment(_nextId++, ja, _clock.elapsed, sessionKey: key);
    segments.add(seg);
    if (settings.llmConfigured) {
      seg.state = TranslationState.waiting;
      _pendingBatch.add(seg);
      if (_pendingBatch.length >= settings.translateBatchSize) {
        _enqueuePendingBatch();
      }
    } else {
      seg.state = TranslationState.skipped;
    }
    unawaited(_persistNewSegment(seg));
    _scheduleExport();
    _notify();
  }

  void _enqueuePendingBatch() {
    if (_pendingBatch.isEmpty) return;
    final batch = List<Segment>.from(_pendingBatch);
    _pendingBatch.clear();
    _batchQueue.add(batch);
    _pumpBatches();
  }

  /// 手动立即翻译所有尚未翻译 / 攒批中 / 失败的句子。
  void translatePendingNow() {
    if (!settings.llmConfigured) {
      error = '请先在「设置」里填写翻译大模型 API Key';
      _notify();
      return;
    }
    _pendingBatch.clear();
    final queued = _batchQueue.expand((b) => b).toSet();
    final todo = segments
        .where((s) =>
            !queued.contains(s) &&
            (s.state == TranslationState.waiting ||
                s.state == TranslationState.skipped ||
                s.state == TranslationState.failed))
        .toList();
    if (todo.isEmpty) return;

    final batchSize = settings.translateBatchSize;
    for (var i = 0; i < todo.length; i += batchSize) {
      final chunk = todo.sublist(i, math.min(i + batchSize, todo.length));
      for (final s in chunk) {
        s
          ..zh = ''
          ..error = null
          ..state = TranslationState.waiting;
      }
      _batchQueue.add(chunk);
    }
    _pumpBatches();
    _notify();
  }

  void retry(Segment seg) {
    if (!settings.llmConfigured) return;
    _pendingBatch.remove(seg);
    seg
      ..zh = ''
      ..error = null
      ..state = TranslationState.waiting;
    _batchQueue.add([seg]);
    _pumpBatches();
    _notify();
  }

  void _pumpBatches() {
    if (translating || _batchQueue.isEmpty) return;
    final batch = _batchQueue.removeFirst();
    translating = true;
    _translateBatch(batch).whenComplete(() {
      translating = false;
      _notify();
      _pumpBatches();
    });
  }

  Future<void> _translateBatch(List<Segment> batch) async {
    if (batch.isEmpty) return;
    final firstIdx = segments.indexOf(batch.first);
    final ctxCount = settings.translateContextCount;
    final context = (firstIdx > 0 && ctxCount > 0)
        ? segments
            .sublist(math.max(0, firstIdx - ctxCount), firstIdx)
            .map((s) => s.ja)
            .toList()
        : const <String>[];

    for (final s in batch) {
      s.state = TranslationState.translating;
      s.error = null;
    }
    _notify();

    AppLogger.log(
      'TRANSLATE',
      '开始批量翻译 ${batch.length} 句（前文 ${context.length} 句，有总结=${summary != null}）',
    );

    try {
      Map<int, String> lastMap = const {};
      await for (final map in translator.translateBatch(
        sentences: batch.map((s) => s.ja).toList(),
        context: context,
        glossaryOverride: effectiveGlossary,
        overallSummary: summary?.overallSummary ?? '',
        sectionSummary: latestSectionBrief,
      )) {
        if (_disposed) return;
        lastMap = map;
        map.forEach((idx, zh) {
          if (idx >= 0 && idx < batch.length) {
            batch[idx].zh = zh;
          }
        });
        _notify();
      }

      for (var i = 0; i < batch.length; i++) {
        final s = batch[i];
        final zh = (lastMap[i] ?? s.zh).trim();
        if (zh.isNotEmpty) {
          s.zh = zh;
          s.state = TranslationState.done;
        } else {
          s.state = TranslationState.failed;
          s.error = '模型未返回该句译文';
        }
        unawaited(_persistSegmentUpdate(s));
      }
    } catch (e) {
      final msg = e.toString().replaceFirst('Exception: ', '');
      AppLogger.log('TRANSLATE', '批量翻译失败：$msg');
      for (final s in batch) {
        s.state = TranslationState.failed;
        s.error = msg;
        unawaited(_persistSegmentUpdate(s));
      }
    }
    _scheduleExport();
    _notify();
  }

  Future<void> _persistNewSegment(Segment seg) async {
    final database = db;
    if (database == null || seg.sessionKey <= 0) return;
    try {
      seg.dbId = await database.insertSegment(
        sessionId: seg.sessionKey,
        seq: seg.id,
        time: seg.time,
        ja: seg.ja,
        zh: seg.zh,
        state: seg.state.name,
      );
      await database.updateSessionDuration(seg.sessionKey, _clock.elapsed);
      if (seg.state != TranslationState.waiting) await _persistSegmentUpdate(seg);
    } catch (e) {
      debugPrint('写入句子失败：$e');
    }
  }

  Future<void> _persistSegmentUpdate(Segment seg) async {
    final database = db;
    if (database == null || seg.dbId == null) return;
    try {
      await database.updateSegment(id: seg.dbId!, zh: seg.zh, state: seg.state.name);
    } catch (e) {
      debugPrint('更新译文失败：$e');
    }
  }

  // ---------------------------------------------------------------- 自动 / 手动课堂总结 & 分小节
  Future<void> summarizeNow() async {
    if (summarizing) return;
    if (!settings.llmConfigured) {
      summaryError = '请先在「设置」里填写大模型 API Key';
      _notify();
      return;
    }
    if (segments.isEmpty) {
      summaryError = '当前还没有课堂转写内容，无法总结';
      _notify();
      return;
    }

    summarizing = true;
    summaryError = null;
    _notify();

    try {
      final snapshot = segments.map((s) => (ja: s.ja, zh: s.zh)).toList();
      final result = await summarizer.summarize(
        courseName: course.name,
        segments: snapshot,
        previousSummary: summary,
        previousSections: sections,
      );

      final now = DateTime.now();
      final newSummary = CourseSummaryRecord(
        courseId: course.id,
        overallSummary: result.overallSummary,
        latestTopic: result.latestTopic,
        latestActivity: result.latestActivity,
        summarizedSegmentCount: snapshot.length,
        updatedAt: now,
      );
      final newSections = [
        for (var i = 0; i < result.sections.length; i++)
          CourseSectionRecord(
            id: i + 1,
            courseId: course.id,
            seqOrder: i,
            startIndex: result.sections[i].startIndex,
            endIndex: result.sections[i].endIndex,
            title: result.sections[i].title,
            summary: result.sections[i].summary,
            updatedAt: now,
          ),
      ];

      summary = newSummary;
      sections = newSections;

      if (db != null) {
        await db!.upsertCourseSummary(
          courseId: course.id,
          overallSummary: newSummary.overallSummary,
          latestTopic: newSummary.latestTopic,
          latestActivity: newSummary.latestActivity,
          summarizedSegmentCount: newSummary.summarizedSegmentCount,
        );
        await db!.replaceCourseSections(course.id, result.sections);
      }

      AppLogger.log(
        'SUMMARY',
        '总结完成：覆盖 ${snapshot.length} 句，划分 ${newSections.length} 个小节',
      );
      await _exportSummaryFile();
      await exportNotes();
    } catch (e) {
      summaryError = e.toString().replaceFirst('Exception: ', '');
      AppLogger.log('SUMMARY', '总结失败：$summaryError');
    } finally {
      summarizing = false;
      _notify();
    }
  }

  Future<void> _exportSummaryFile() async {
    final database = db;
    if (database == null) return;
    try {
      notesDir ??= await LibraryFiles.courseDirPath(settings, database, course);
      await Directory(notesDir!).create(recursive: true);
      final md = LectureSummarizer.toSummaryMarkdown(
        courseName: course.name,
        summary: summary,
        sections: sections,
      );
      await File(p.join(notesDir!, '课堂总结.md')).writeAsString(md);
    } catch (e) {
      debugPrint('写入课堂总结.md失败：$e');
    }
  }

  // ---------------------------------------------------------------- 导出 课堂笔记.md
  static String formatTime(Duration d) {
    String two(int n) => n.toString().padLeft(2, '0');
    final h = d.inHours;
    final m = two(d.inMinutes.remainder(60));
    final s = two(d.inSeconds.remainder(60));
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }

  static String formatDateTime(DateTime t) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
  }

  int sessionOrdinal(int key) {
    final keys = sessions.keys.toList()
      ..sort((a, b) => sessions[a]!.startedAt.compareTo(sessions[b]!.startedAt));
    return keys.indexOf(key) + 1;
  }

  /// 查找从某个句子下标开始的小节（用于在列表和导出中展示小标题）。
  CourseSectionRecord? sectionStartingAt(int index) {
    for (final sec in sections) {
      if (sec.startIndex == index) return sec;
    }
    return null;
  }

  String toMarkdown() {
    final b = StringBuffer('# ${course.name}\n\n');
    if (folderPath.isNotEmpty) b.writeln('> 位置：${folderPath.map((f) => f.name).join(' / ')}');
    b.writeln('> 创建时间：${formatDateTime(course.createdAt)}');
    b.writeln('> 累计听课：${sessions.length} 次，${formatTime(totalDuration)}，${segments.length} 句\n');
    if (summary != null && summary!.overallSummary.isNotEmpty) {
      b.writeln('## 课堂整体总结\n\n${summary!.overallSummary}\n');
    }
    int? lastKey;
    for (var i = 0; i < segments.length; i++) {
      final s = segments[i];
      if (s.sessionKey != lastKey) {
        lastKey = s.sessionKey;
        final info = sessions[s.sessionKey];
        b.writeln('## 第 ${sessionOrdinal(s.sessionKey)} 次听课'
            '${info == null ? '' : ' · ${formatDateTime(info.startedAt)}'}\n');
      }
      final sec = sectionStartingAt(i);
      if (sec != null) {
        b.writeln('### ${sec.title}\n');
        if (sec.summary.isNotEmpty) b.writeln('> 小节总结：${sec.summary}\n');
      }
      b.writeln('**[${formatTime(s.time)}]** ${s.ja}  ');
      if (s.zh.isNotEmpty) b.writeln(s.zh);
      b.writeln();
    }
    return b.toString();
  }

  void _scheduleExport() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(seconds: 3), exportNotes);
  }

  Future<void> exportNotes() async {
    final database = db;
    if (segments.isEmpty || database == null) return;
    try {
      notesDir ??= await LibraryFiles.courseDirPath(settings, database, course);
      await LibraryFiles.writeNotes(notesDir!, toMarkdown());
    } catch (e) {
      debugPrint('导出课堂笔记失败：$e');
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _saveTimer?.cancel();
    _summaryTimer?.cancel();
    _segmenter.dispose();
    unawaited(_teardown().then((_) => _recorder?.dispose()));
    translator.dispose();
    summarizer.dispose();
    super.dispose();
  }
}
