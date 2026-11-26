import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:record/record.dart';

import '../asr/asr_engine.dart';
import '../asr/providers.dart';
import '../audio/system_audio.dart';
import '../data/database.dart';
import '../data/library_files.dart';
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

/// 一门课程的听课流程：音频采集 → ASR → 分句 → 翻译 → SQLite + 课堂笔记.md 自动保存。
///
/// 和 V3 一样：先建课程，进入课程后点「开始听课」；每次开始都会追加一段新的听课记录。
class SessionController extends ChangeNotifier {
  SessionController(
    this.settings, {
    required this.course,
    this.db,
    Translator? translator,
  }) : translator = translator ?? Translator(settings) {
    _segmenter = Segmenter(onSentence: _addSegment);
    unawaited(_load());
  }

  final AppSettings settings;
  final LectureDatabase? db;
  final Translator translator;
  late final Segmenter _segmenter;

  static const maxParallelTranslations = 2;

  CourseRecord course;

  /// 从根目录到课程所在文件夹的路径
  List<FolderRecord> folderPath = const [];

  final List<Segment> segments = [];
  final Map<int, SessionInfo> sessions = {};
  bool loading = true;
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
  Timer? _saveTimer;
  final _queue = Queue<Segment>();
  int _activeTranslations = 0;
  int _nextId = 0;
  bool _disposed = false;

  bool get isIdle => status == SessionStatus.idle;
  bool get isRunning => status == SessionStatus.running;
  bool get usesAudio => _engine?.needsAudio ?? false;
  bool get usingSystemAudio => _usingLoopback;

  /// 本次听课已进行的时间
  Duration get elapsed => _clock.elapsed;

  /// 课程累计听课时长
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

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void clearError() {
    error = null;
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
          // 上次中途退出时还没翻完的句子，标记为失败以便一键补翻
          if (seg.state == TranslationState.waiting || seg.state == TranslationState.translating) {
            seg.state = seg.zh.isEmpty ? TranslationState.failed : TranslationState.done;
            if (seg.state == TranslationState.failed) seg.error = '上次未完成翻译';
          }
          segments.add(seg);
        }
        notesDir = await LibraryFiles.courseDirPath(settings, database, course);
      } catch (e) {
        error = '读取课程记录失败：$e';
      }
    }
    loading = false;
    _notify();
  }

  /// 课程名 / 术语表 / 所在文件夹修改后刷新。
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

    // 先建好这次听课的记录，保证识别结果一到就能写进数据库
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
    _notify();
  }

  Future<void> _startAudio(AsrEngine engine) async {
    final useLoopback =
        settings.audioSource == AudioSource.systemAudio && SystemAudioCapture.isSupported;
    _usingLoopback = useLoopback;
    final chunkBytes = engine.sampleRate * 2 ~/ 10; // 每 100ms 发一次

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
    _notify();
    await exportNotes();
  }

  /// 这次听课一句都没识别到，就不留空记录。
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

  // ---------------------------------------------------------------- 句子与翻译
  void _addSegment(String ja) {
    final key = _currentSession;
    if (key == null) return;
    final seg = Segment(_nextId++, ja, _clock.elapsed, sessionKey: key);
    segments.add(seg);
    if (settings.llmConfigured) {
      _queue.add(seg);
      _pump();
    } else {
      seg.state = TranslationState.skipped;
    }
    unawaited(_persistNewSegment(seg));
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
      // 插入期间译文可能已经完成，补写一次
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

  void retry(Segment seg) {
    if (!settings.llmConfigured) return;
    seg
      ..zh = ''
      ..error = null
      ..state = TranslationState.waiting;
    _queue.add(seg);
    _pump();
    _notify();
  }

  /// 补翻所有未翻译 / 失败的句子（例如刚配置好翻译模型时）。
  void translateMissing() {
    for (final s in segments) {
      if (s.state == TranslationState.skipped || s.state == TranslationState.failed) retry(s);
    }
  }

  int get missingTranslations => segments
      .where((s) => s.state == TranslationState.skipped || s.state == TranslationState.failed)
      .length;

  void _pump() {
    while (_activeTranslations < maxParallelTranslations && _queue.isNotEmpty) {
      final seg = _queue.removeFirst();
      _activeTranslations++;
      _translate(seg).whenComplete(() {
        _activeTranslations--;
        _pump();
      });
    }
  }

  Future<void> _translate(Segment seg) async {
    final idx = segments.indexOf(seg);
    final context = segments
        .sublist(math.max(0, idx - 3), math.max(0, idx))
        .map((s) => s.ja)
        .toList();
    seg.state = TranslationState.translating;
    _notify();
    try {
      await for (final chunk in translator.translate(
        text: seg.ja,
        context: context,
        glossaryOverride: effectiveGlossary,
      )) {
        if (_disposed) return;
        seg.zh += chunk;
        _notify();
      }
      seg.zh = seg.zh.trim();
      seg.state = TranslationState.done;
    } catch (e) {
      seg.state = TranslationState.failed;
      seg.error = e.toString().replaceFirst('Exception: ', '');
      AppLogger.log('TRANSLATE', '翻译失败：${seg.error}');
    }
    unawaited(_persistSegmentUpdate(seg));
    _scheduleExport();
    _notify();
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

  /// 第几次听课（从 1 开始）
  int sessionOrdinal(int key) {
    final keys = sessions.keys.toList()
      ..sort((a, b) => sessions[a]!.startedAt.compareTo(sessions[b]!.startedAt));
    return keys.indexOf(key) + 1;
  }

  String toMarkdown() {
    final b = StringBuffer('# ${course.name}\n\n');
    if (folderPath.isNotEmpty) b.writeln('> 位置：${folderPath.map((f) => f.name).join(' / ')}');
    b.writeln('> 创建时间：${formatDateTime(course.createdAt)}');
    b.writeln('> 累计听课：${sessions.length} 次，${formatTime(totalDuration)}，${segments.length} 句\n');
    int? lastKey;
    for (final s in segments) {
      if (s.sessionKey != lastKey) {
        lastKey = s.sessionKey;
        final info = sessions[s.sessionKey];
        b.writeln('## 第 ${sessionOrdinal(s.sessionKey)} 次听课'
            '${info == null ? '' : ' · ${formatDateTime(info.startedAt)}'}\n');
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
    _segmenter.dispose();
    unawaited(_teardown().then((_) => _recorder?.dispose()));
    translator.dispose();
    super.dispose();
  }
}
