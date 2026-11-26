import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../core/app_logger.dart';
import 'asr_engine.dart';
import 'windows_live_captions_engine.dart' show normalizeLiveCaption;

/// 针对苹果 SFSpeechRecognizer 的稳定提交器。
///
/// 苹果语音识别每次回调都会返回「当前任务的累计文本」，同时存在两个特性：
/// 1. 会不断回改前面几秒的标点或同音字（例如加减逗号、改写汉字）；
/// 2. 在本机离线模式下，长时间停顿或内部切句时，有时会**不触发 isFinal/error 就把文本重置为新句子**。
///
/// 本追踪器处理以上两种情况：
/// - 检测到文本突然大幅缩短且开头不再匹配旧文时，立刻识别为苹果内部重置，先提交残余尾句再从头接续；
/// - 正常改写时，通过忽略标点的模糊锚点对齐跳过已提交部分，绝不倒退重发；
/// - 只有当句子后面已有后续文字，或停顿超过阈值时才提交，避免半句被拆碎。
class AppleTranscriptTracker {
  AppleTranscriptTracker({
    this.punctuationIdle = const Duration(milliseconds: 650),
    this.plainIdle = const Duration(milliseconds: 1200),
    this.minCommaClauseLength = 20,
    this.onResetDetected,
  });

  final Duration punctuationIdle;
  final Duration plainIdle;
  final int minCommaClauseLength;
  final void Function(int oldCommittedLen, int newLen)? onResetDetected;

  static final _stripPunct = RegExp(r'[\s。！？!?．.、，,「」『』（）()]+');
  static final _strongEnd = RegExp(r'[。！？!?]');
  static final _comma = RegExp(r'[、，,]');

  String _committedNorm = '';
  String _lastRaw = '';
  String _lastRawNorm = '';
  String _uncommitted = '';
  DateTime _lastChange = DateTime.now();

  static String _norm(String s) => s.replaceAll(_stripPunct, '');

  /// 判断苹果是不是在没有通知 isFinal 的情况下内部清空重置了文本。
  bool _looksLikeInternalReset(String rawNorm) {
    if (_committedNorm.length < 4 || rawNorm.isEmpty) return false;

    // 情况 1：新文本比已提交文本短了至少 4 个字，且开头不像是旧文的前缀
    if (rawNorm.length + 4 <= _committedNorm.length) {
      final probeLen = math.min(4, rawNorm.length);
      final probe = rawNorm.substring(0, probeLen);
      final headWindow = _committedNorm.substring(0, math.min(20, _committedNorm.length));
      if (!headWindow.contains(probe)) return true;
    }

    // 情况 2：相比上一帧突然骤减超过 12 个字，且新开头与上一帧开头完全无关
    if (_lastRawNorm.length >= 16 && rawNorm.length + 12 <= _lastRawNorm.length) {
      final probeLen = math.min(5, rawNorm.length);
      final probe = rawNorm.substring(0, probeLen);
      final prevHead = _lastRawNorm.substring(0, math.min(20, _lastRawNorm.length));
      if (!prevHead.contains(probe)) return true;
    }

    return false;
  }

  /// 在 [raw] 中找到已经提交过的 [_committedNorm] 对应的结束字符下标，
  /// 允许苹果对旧文做标点增删或小幅改写而不触发重发。
  int _findResumeIndex(String raw) {
    if (_committedNorm.isEmpty) return 0;

    final normBuf = StringBuffer();
    final rawIndexAfter = <int>[];
    for (var i = 0; i < raw.length; i++) {
      final ch = raw[i];
      if (!_stripPunct.hasMatch(ch)) {
        normBuf.write(ch);
        rawIndexAfter.add(i + 1);
      }
    }
    final rawNorm = normBuf.toString();
    if (rawNorm.isEmpty) return 0;

    // 1. 精确规范前缀匹配（覆盖仅增删逗号/句号/空格的情况）
    if (rawNorm.startsWith(_committedNorm)) {
      return _skipTrailingPunct(raw, rawIndexAfter[_committedNorm.length - 1]);
    }

    // 2. 模糊锚点匹配：用已提交末尾 4~12 字在预期位置附近定位
    final expectedEnd = _committedNorm.length;
    for (final anchorLen in const [12, 9, 6, 4]) {
      if (_committedNorm.length < anchorLen) continue;
      final anchor = _committedNorm.substring(_committedNorm.length - anchorLen);
      final searchStart = (expectedEnd - anchorLen - 20).clamp(0, rawNorm.length);
      final searchEnd = (expectedEnd + 25).clamp(0, rawNorm.length);
      if (searchStart >= searchEnd) continue;
      final window = rawNorm.substring(searchStart, searchEnd);
      var bestIdx = -1;
      var bestDist = 1 << 30;
      var pos = 0;
      while (true) {
        final found = window.indexOf(anchor, pos);
        if (found < 0) break;
        final absEnd = searchStart + found + anchorLen;
        final dist = (absEnd - expectedEnd).abs();
        if (dist < bestDist) {
          bestDist = dist;
          bestIdx = absEnd;
        }
        pos = found + 1;
      }
      if (bestIdx > 0) {
        return _skipTrailingPunct(raw, rawIndexAfter[bestIdx - 1]);
      }
    }

    // 3. 兜底：若已提交长度仍大于等于新文本长度，说明是同段小幅缩短而非重置，等待新内容
    if (rawNorm.length <= _committedNorm.length) {
      return raw.length;
    }
    return _skipTrailingPunct(raw, rawIndexAfter[_committedNorm.length - 1]);
  }

  int _skipTrailingPunct(String raw, int index) {
    var i = index;
    while (i < raw.length && _stripPunct.hasMatch(raw[i])) {
      i++;
    }
    return i;
  }

  /// 输入苹果实时返回的完整快照，返回 `(稳定可提交的句子列表, 仍在识别中的灰字预览)`。
  (List<String>, String) update(String raw, {DateTime? now}) {
    final ts = now ?? DateTime.now();
    final cleaned = normalizeLiveCaption(raw);
    if (cleaned == _lastRaw) {
      return (const [], _uncommitted);
    }

    final rawNorm = _norm(cleaned);
    final committed = <String>[];

    // 检测苹果内部自动重置：先刷出上一段残余尾句，再重置游标从头接收新文本
    if (_looksLikeInternalReset(rawNorm)) {
      onResetDetected?.call(_committedNorm.length, rawNorm.length);
      final prevTail = _commitTail();
      if (prevTail.isNotEmpty) committed.add(prevTail);
      _committedNorm = '';
    }

    _lastRaw = cleaned;
    _lastRawNorm = rawNorm;
    _lastChange = ts;

    final resumeAt = _findResumeIndex(cleaned);
    var rest = cleaned.substring(resumeAt).trim();

    while (rest.isNotEmpty) {
      final cut = _findStableCut(rest);
      if (cut <= 0) break;
      final sentence = rest.substring(0, cut).trim();
      rest = rest.substring(cut).trim();
      if (sentence.isNotEmpty) {
        committed.add(sentence);
        _committedNorm += _norm(sentence);
      }
    }

    _uncommitted = rest;
    return (committed, _uncommitted);
  }

  int _findStableCut(String text) {
    for (final m in _strongEnd.allMatches(text)) {
      final after = _norm(text.substring(m.end));
      if (after.length >= 3) {
        return m.end;
      }
    }

    for (final m in _comma.allMatches(text)) {
      final before = _norm(text.substring(0, m.start));
      final after = _norm(text.substring(m.end));
      if (before.length >= minCommaClauseLength && after.length >= 5) {
        return m.end;
      }
    }

    return -1;
  }

  String checkIdle({DateTime? now}) {
    final ts = now ?? DateTime.now();
    if (_uncommitted.isEmpty) return '';
    final endsWithStrong = _strongEnd.hasMatch(_uncommitted[_uncommitted.length - 1]);
    final wait = endsWithStrong ? punctuationIdle : plainIdle;
    if (ts.difference(_lastChange) < wait) return '';
    if (!endsWithStrong &&
        _norm(_uncommitted).length < 3 &&
        ts.difference(_lastChange) < const Duration(seconds: 2)) {
      return '';
    }
    return _commitTail();
  }

  List<String> finishSegment([String? finalRaw]) {
    final out = <String>[];
    if (finalRaw != null && finalRaw.isNotEmpty) {
      final (sentences, _) = update(finalRaw);
      out.addAll(sentences);
    }
    final tail = _commitTail();
    if (tail.isNotEmpty) out.add(tail);
    reset();
    return out;
  }

  String _commitTail() {
    final tail = _uncommitted.trim();
    if (tail.isEmpty) return '';
    _committedNorm += _norm(tail);
    _uncommitted = '';
    return tail;
  }

  void reset() {
    _committedNorm = '';
    _lastRaw = '';
    _lastRawNorm = '';
    _uncommitted = '';
  }

  String get preview => _uncommitted;
}

/// 直接调用 iOS 自带苹果语音识别（SFSpeechRecognizer，优先本机离线识别）。
class AppleSpeechAsrEngine extends AsrEngine {
  AppleSpeechAsrEngine({this.terms = const []});

  final List<String> terms;

  static const _method = MethodChannel('lecture_assistant/apple_speech');
  static const _events = EventChannel('lecture_assistant/apple_speech_events');

  static bool get isSupported => !kIsWeb && Platform.isIOS;

  late final _tracker = AppleTranscriptTracker(
    onResetDetected: (oldLen, newLen) =>
        AppLogger.log('APPLE_ASR', '检测到苹果内部重置文本：旧已提交 $oldLen 字 → 新快照 $newLen 字，已自动重置游标'),
  );
  StreamSubscription<dynamic>? _sub;
  Timer? _idleTimer;
  bool _closing = false;
  String _lastModernPartial = '';

  @override
  bool get needsAudio => false;

  @override
  Future<void> connect() async {
    if (!isSupported) {
      throw Exception('苹果自带语音识别仅支持 iOS 设备');
    }

    _tracker.reset();
    _lastModernPartial = '';
    AppLogger.log('APPLE_ASR', '准备启动苹果自带语音识别，术语提示 ${terms.length} 条');
    _sub = _events.receiveBroadcastStream().listen(
      (raw) {
        if (raw is! Map) return;
        final type = raw['type'] as String? ?? '';
        final value = raw['value'] as String? ?? '';
        switch (type) {
          case 'ready':
            AppLogger.log('APPLE_ASR', '就绪，模式：$value');
          case 'log':
            AppLogger.log('APPLE_NATIVE', value);
          // iOS 26+ SpeechAnalyzer 原生流式事件（直接区分 volatile 预览与 isFinal 确定句）
          case 'partial':
            final cleanedPartial = normalizeLiveCaption(value);
            _lastModernPartial = cleanedPartial;
            emit(AsrPartial(cleanedPartial));
          case 'final':
            final cleaned = normalizeLiveCaption(value);
            _lastModernPartial = '';
            if (cleaned.isNotEmpty) {
              AppLogger.log('APPLE_ASR', '确定句(${cleaned.length}字)：${_preview(cleaned)}');
              emit(AsrFinal(cleaned));
              emit(const AsrEndpoint());
            }
            emit(const AsrPartial(''));
          // iOS < 26 旧版 SFSpeechRecognizer 回退事件
          case 'text':
            final (sentences, tail) = _tracker.update(value);
            for (final s in sentences) {
              AppLogger.log('APPLE_ASR', '提交句子(${s.length}字)：${_preview(s)}');
              emit(AsrFinal(s));
              emit(const AsrEndpoint());
            }
            emit(AsrPartial(tail));
          case 'segment_end':
            AppLogger.log('APPLE_ASR', '分段结束(原始长度 ${value.length})');
            final sentences = _tracker.finishSegment(value);
            for (final s in sentences) {
              AppLogger.log('APPLE_ASR', '分段刷出(${s.length}字)：${_preview(s)}');
              emit(AsrFinal(s));
              emit(const AsrEndpoint());
            }
            emit(const AsrPartial(''));
          case 'error':
            AppLogger.log('APPLE_ASR', '错误：$value');
            if (!_closing) emit(AsrError(value));
        }
      },
      onError: (Object e) {
        AppLogger.log('APPLE_ASR', '事件流异常：$e');
        if (!_closing) emit(AsrError('苹果语音识别异常：$e'));
      },
    );

    try {
      await _method.invokeMethod('start', {
        'locale': 'ja-JP',
        'terms': terms,
      });
    } on PlatformException catch (e) {
      AppLogger.log('APPLE_ASR', '启动失败：${e.code} ${e.message}');
      await _cleanup();
      throw Exception(e.message ?? '无法启动苹果语音识别');
    } catch (e) {
      AppLogger.log('APPLE_ASR', '启动异常：$e');
      await _cleanup();
      rethrow;
    }

    _idleTimer = Timer.periodic(const Duration(milliseconds: 250), (_) {
      final committed = _tracker.checkIdle();
      if (committed.isNotEmpty) {
        AppLogger.log('APPLE_ASR', '停顿提交(${committed.length}字)：${_preview(committed)}');
        emit(AsrFinal(committed));
        emit(const AsrEndpoint());
        emit(AsrPartial(_tracker.preview));
      }
    });
  }

  static String _preview(String s) => s.length <= 28 ? s : '${s.substring(0, 28)}…';

  @override
  void sendAudio(Uint8List pcm) {}

  Future<void> _cleanup() async {
    _idleTimer?.cancel();
    _idleTimer = null;
    try {
      await _method.invokeMethod('stop');
    } catch (_) {}
    await _sub?.cancel();
    _sub = null;
  }

  @override
  Future<void> close() async {
    _closing = true;
    AppLogger.log('APPLE_ASR', '停止苹果语音识别');
    if (_lastModernPartial.isNotEmpty && !_lastModernPartial.startsWith('正在准备')) {
      AppLogger.log('APPLE_ASR', '停止时刷出未定稿(${_lastModernPartial.length}字)：${_preview(_lastModernPartial)}');
      emit(AsrFinal(_lastModernPartial));
      emit(const AsrEndpoint());
      _lastModernPartial = '';
    }
    final remaining = _tracker.finishSegment();
    for (final s in remaining) {
      emit(AsrFinal(s));
      emit(const AsrEndpoint());
    }
    await _cleanup();
    await disposeEvents();
  }
}
