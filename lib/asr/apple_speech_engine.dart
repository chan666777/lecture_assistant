import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'asr_engine.dart';
import 'windows_live_captions_engine.dart' show normalizeLiveCaption;

/// 针对苹果 SFSpeechRecognizer 的稳定提交器。
///
/// 苹果语音识别每次回调都会返回「本次任务从头到尾的完整文本」，而且会不断根据上下文
/// 回改前面的标点或同音字（例如加减逗号、改写已识别的词）。
/// 本追踪器通过：
/// 1. 忽略标点的模糊前缀对齐，防止苹果回改旧文时把前面整段重复提交；
/// 2. 只有当句子后面已经继续说出后续内容，或文本稳定超过停顿阈值时才提交，
///    避免还在识别/改写中的半句话被提前拆碎上传。
class AppleTranscriptTracker {
  AppleTranscriptTracker({
    this.punctuationIdle = const Duration(milliseconds: 650),
    this.plainIdle = const Duration(milliseconds: 1200),
    this.minCommaClauseLength = 20,
  });

  /// 结尾已有句号/问号/感叹号时，等待多久无变化即提交。
  final Duration punctuationIdle;

  /// 结尾没有句末标点时，等待多久无变化即提交。
  final Duration plainIdle;

  /// 长句中遇到逗号切分前，该分句至少需要达到的字符数。
  final int minCommaClauseLength;

  static final _stripPunct = RegExp(r'[\s。！？!?．.、，,「」『』（）()]+');
  static final _strongEnd = RegExp(r'[。！？!?]');
  static final _comma = RegExp(r'[、，,]');

  String _committedNorm = '';
  String _lastRaw = '';
  String _uncommitted = '';
  DateTime _lastChange = DateTime.now();

  static String _norm(String s) => s.replaceAll(_stripPunct, '');

  /// 在 [raw] 中找到已经提交过的 [_committedNorm] 对应的结束字符下标，
  /// 允许苹果对旧文做标点增删或小幅改写而不触发重发。
  int _findResumeIndex(String raw) {
    if (_committedNorm.isEmpty) return 0;

    // 构造 raw 中每个“非标点字符”在原始字符串中的位置映射
    final normBuf = StringBuffer();
    final rawIndexAfter = <int>[]; // rawIndexAfter[k] = 消耗第 k+1 个规范字符后的 raw 下标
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

    // 2. 模糊锚点匹配：用已提交末尾 4~12 字在预期位置附近定位（覆盖苹果回改前文同音字/补字）
    final expectedEnd = _committedNorm.length;
    for (final anchorLen in const [12, 9, 6, 4]) {
      if (_committedNorm.length < anchorLen) continue;
      final anchor = _committedNorm.substring(_committedNorm.length - anchorLen);
      final searchStart = (expectedEnd - anchorLen - 20).clamp(0, rawNorm.length);
      final searchEnd = (expectedEnd + 25).clamp(0, rawNorm.length);
      if (searchStart >= searchEnd) continue;
      final window = rawNorm.substring(searchStart, searchEnd);
      // 取窗口内最靠近 expectedEnd 的匹配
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

    // 3. 兜底：若苹果大幅改写导致锚点找不到，按已提交长度推进，绝不倒退重发
    if (rawNorm.length <= _committedNorm.length) {
      return raw.length;
    }
    return _skipTrailingPunct(raw, rawIndexAfter[_committedNorm.length - 1]);
  }

  /// 跳过紧跟在已提交文字后面的标点与空格。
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
    _lastRaw = cleaned;
    _lastChange = ts;

    final resumeAt = _findResumeIndex(cleaned);
    var rest = cleaned.substring(resumeAt).trim();
    final committed = <String>[];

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

  /// 只有在切分点之后已经说出足够多新内容时才立即切分，避免切在苹果仍在改写的尾部。
  int _findStableCut(String text) {
    // 1. 强句末标点（。！？）：后面已有 >= 3 个非标点字说明苹果已经说完这句并进入下一句
    for (final m in _strongEnd.allMatches(text)) {
      final after = _norm(text.substring(m.end));
      if (after.length >= 3) {
        return m.end;
      }
    }

    // 2. 长句中的逗号（、，,）：前面已有 >= minCommaClauseLength 字，且后面已有 >= 5 字
    for (final m in _comma.allMatches(text)) {
      final before = _norm(text.substring(0, m.start));
      final after = _norm(text.substring(m.end));
      if (before.length >= minCommaClauseLength && after.length >= 5) {
        return m.end;
      }
    }

    return -1;
  }

  /// 停顿检测：结尾有句号时等待 [punctuationIdle]，否则等待 [plainIdle] 无变化即提交。
  String checkIdle({DateTime? now}) {
    final ts = now ?? DateTime.now();
    if (_uncommitted.isEmpty) return '';
    final endsWithStrong = _strongEnd.hasMatch(_uncommitted[_uncommitted.length - 1]);
    final wait = endsWithStrong ? punctuationIdle : plainIdle;
    if (ts.difference(_lastChange) < wait) return '';
    // 只有一两个无意义虚词且没句号时继续等，除非超过 2 秒
    if (!endsWithStrong &&
        _norm(_uncommitted).length < 3 &&
        ts.difference(_lastChange) < const Duration(seconds: 2)) {
      return '';
    }
    return _commitTail();
  }

  /// 任务分段结束（50 秒轮换或停止听课）时提交剩余内容并重置状态。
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
    _uncommitted = '';
  }

  String get preview => _uncommitted;
}

/// 直接调用 iOS 自带苹果语音识别（SFSpeechRecognizer，优先本机离线识别）。
/// 无需下载额外模型、零费用，支持课程术语表提示，并自动无缝轮换突破单次 1 分钟限制。
class AppleSpeechAsrEngine extends AsrEngine {
  AppleSpeechAsrEngine({this.terms = const []});

  final List<String> terms;

  static const _method = MethodChannel('lecture_assistant/apple_speech');
  static const _events = EventChannel('lecture_assistant/apple_speech_events');

  static bool get isSupported => !kIsWeb && Platform.isIOS;

  final _tracker = AppleTranscriptTracker();
  StreamSubscription<dynamic>? _sub;
  Timer? _idleTimer;
  bool _closing = false;

  @override
  bool get needsAudio => false;

  @override
  Future<void> connect() async {
    if (!isSupported) {
      throw Exception('苹果自带语音识别仅支持 iOS 设备');
    }

    _tracker.reset();
    _sub = _events.receiveBroadcastStream().listen(
      (raw) {
        if (raw is! Map) return;
        final type = raw['type'] as String? ?? '';
        final value = raw['value'] as String? ?? '';
        switch (type) {
          case 'text':
            final (sentences, tail) = _tracker.update(value);
            for (final s in sentences) {
              emit(AsrFinal(s));
              emit(const AsrEndpoint());
            }
            emit(AsrPartial(tail));
          case 'segment_end':
            final sentences = _tracker.finishSegment(value);
            for (final s in sentences) {
              emit(AsrFinal(s));
              emit(const AsrEndpoint());
            }
            emit(const AsrPartial(''));
          case 'error':
            if (!_closing) emit(AsrError(value));
        }
      },
      onError: (Object e) {
        if (!_closing) emit(AsrError('苹果语音识别异常：$e'));
      },
    );

    try {
      await _method.invokeMethod('start', {
        'locale': 'ja-JP',
        'terms': terms,
      });
    } on PlatformException catch (e) {
      await _cleanup();
      throw Exception(e.message ?? '无法启动苹果语音识别');
    } catch (e) {
      await _cleanup();
      rethrow;
    }

    _idleTimer = Timer.periodic(const Duration(milliseconds: 250), (_) {
      final committed = _tracker.checkIdle();
      if (committed.isNotEmpty) {
        emit(AsrFinal(committed));
        emit(const AsrEndpoint());
        emit(AsrPartial(_tracker.preview));
      }
    });
  }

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
    final remaining = _tracker.finishSegment();
    for (final s in remaining) {
      emit(AsrFinal(s));
      emit(const AsrEndpoint());
    }
    await _cleanup();
    await disposeEvents();
  }
}
