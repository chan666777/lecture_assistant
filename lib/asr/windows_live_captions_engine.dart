import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'asr_engine.dart';

/// 规范化 Windows 实时字幕文本：合并空白，去掉日语/汉字之间多余空格。
String normalizeLiveCaption(String value) {
  final collapsed = value.replaceAll(RegExp(r'\s+'), ' ').trim();
  return tidyCjk(collapsed);
}

/// 跟踪 Windows 实时字幕滚动窗口，确保每句完整的话只输出一次，
/// 并在老师停顿一段时间后自动提交未带句号的尾部文本。
class CaptionTracker {
  CaptionTracker({this.idleDuration = const Duration(seconds: 1)});

  final Duration idleDuration;

  static final _completeSentence = RegExp(r'[^。！？!?．.、，,]+[。！？!?．.、，,]+');

  String _snapshot = '';
  String _tail = '';
  DateTime _lastChange = DateTime.now();
  List<String> _completeInView = const [];
  String _idleEmitted = '';

  static (List<String>, String) _split(String text) {
    final complete = <String>[];
    var lastEnd = 0;
    for (final m in _completeSentence.allMatches(text)) {
      final s = m.group(0)!.trim();
      if (s.isNotEmpty) complete.add(s);
      lastEnd = m.end;
    }
    final tail = text.substring(lastEnd).trim();
    return (complete, tail);
  }

  /// 忽略课程开始前字幕窗口里已经存在的旧文字。
  void seed(String raw, {DateTime? now}) {
    _snapshot = normalizeLiveCaption(raw);
    final (complete, tail) = _split(_snapshot);
    _completeInView = complete;
    _tail = tail;
    _idleEmitted = _tail;
    _lastChange = now ?? DateTime.now();
  }

  /// 输入最新字幕快照，返回 `(新完成的句子列表, 当前仍在识别中的尾部文本)`。
  (List<String>, String) update(String raw, {DateTime? now}) {
    final ts = now ?? DateTime.now();
    final value = normalizeLiveCaption(raw);
    if (value == _snapshot) {
      return (const [], _visibleTail());
    }
    _snapshot = value;
    _lastChange = ts;

    final (complete, tail) = _split(value);
    _tail = tail;

    var overlap = 0;
    final maxCheck = _completeInView.length < complete.length
        ? _completeInView.length
        : complete.length;
    for (var count = maxCheck; count > 0; count--) {
      if (_listEquals(
        _completeInView.sublist(_completeInView.length - count),
        complete.sublist(0, count),
      )) {
        overlap = count;
        break;
      }
    }

    final fresh = complete.sublist(overlap);
    _completeInView = complete;

    final result = <String>[];
    for (var sentence in fresh) {
      if (_idleEmitted.isNotEmpty && sentence.startsWith(_idleEmitted)) {
        sentence = sentence.substring(_idleEmitted.length).trim();
        _idleEmitted = '';
      }
      if (sentence.isNotEmpty) result.add(sentence);
    }
    if (_idleEmitted.isNotEmpty && !_tail.startsWith(_idleEmitted)) {
      _idleEmitted = '';
    }
    return (result, _visibleTail());
  }

  /// 超过 [idleDuration] 未变化时，将尾部超过 4 字的片段提交为一句。
  String checkIdle({DateTime? now}) {
    final ts = now ?? DateTime.now();
    if (_tail.isNotEmpty &&
        _tail.length >= 4 &&
        _tail != _idleEmitted &&
        ts.difference(_lastChange) >= idleDuration) {
      final fresh = _tail.startsWith(_idleEmitted)
          ? _tail.substring(_idleEmitted.length)
          : _tail;
      _idleEmitted = _tail;
      final trimmed = fresh.trim();
      return trimmed;
    }
    return '';
  }

  String unfinished() => _visibleTail();

  String _visibleTail() {
    if (_idleEmitted.isNotEmpty && _tail.startsWith(_idleEmitted)) {
      return _tail.substring(_idleEmitted.length).trim();
    }
    return _tail;
  }

  static bool _listEquals(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

/// 直接读取 Windows 11 自带「实时字幕（Live Captions）」的 ASR 引擎。
/// 无需下载额外模型、完全离线免费，且支持电脑音频与麦克风（在 Windows 实时字幕设置中切换）。
class WindowsLiveCaptionsAsrEngine extends AsrEngine {
  static const _method = MethodChannel('lecture_assistant/live_captions');
  static const _events = EventChannel('lecture_assistant/live_captions_events');

  static bool get isSupported => !kIsWeb && Platform.isWindows;

  final _tracker = CaptionTracker();
  StreamSubscription<dynamic>? _sub;
  Timer? _idleTimer;
  bool _closing = false;

  @override
  bool get needsAudio => false;

  @override
  Future<void> connect() async {
    if (!isSupported) {
      throw Exception('Windows 自带实时字幕仅支持 Windows 11 桌面端');
    }

    final ready = Completer<void>();
    _sub = _events.receiveBroadcastStream().listen(
      (raw) {
        if (raw is! Map) return;
        final type = raw['type'] as String? ?? '';
        final value = raw['value'] as String? ?? '';
        switch (type) {
          case 'STATUS':
            if (value == 'LAUNCHING') {
              emit(const AsrPartial('正在打开 Windows 实时字幕，请确认字幕语言已设为日语…'));
            }
          case 'READY':
            final label = value.trim();
            final isJa = label.contains('日本語') ||
                label.contains('日语') ||
                label.toLowerCase().contains('japanese');
            if (label.isNotEmpty && !isJa) {
              emit(AsrPartial('⚠ 当前实时字幕语言可能不是日语（$label），请在 Windows 实时字幕窗口右上角齿轮中切换为日语'));
            } else {
              emit(const AsrPartial(''));
            }
            if (!ready.isCompleted) ready.complete();
          case 'BASELINE':
            _tracker.seed(value);
          case 'CAPTION':
            final (sentences, tail) = _tracker.update(value);
            for (final s in sentences) {
              emit(AsrFinal(s));
              emit(const AsrEndpoint());
            }
            emit(AsrPartial(tail));
          case 'ERROR':
            final msg = _friendlyError(value);
            if (!ready.isCompleted) {
              ready.completeError(Exception(msg));
            } else if (!_closing) {
              emit(AsrError(msg));
            }
        }
      },
      onError: (Object e) {
        if (!ready.isCompleted) {
          ready.completeError(Exception('连接 Windows 实时字幕失败：$e'));
        } else if (!_closing) {
          emit(AsrError('Windows 实时字幕异常：$e'));
        }
      },
    );

    await _method.invokeMethod('start');

    try {
      await ready.future.timeout(
        const Duration(seconds: 65),
        onTimeout: () => throw Exception('等待 Windows 实时字幕启动超时，请先按 Win+Ctrl+L 打开实时字幕并完成日语语音包设置'),
      );
    } catch (_) {
      await _cleanupChannel();
      rethrow;
    }

    _idleTimer = Timer.periodic(const Duration(milliseconds: 250), (_) {
      final committed = _tracker.checkIdle();
      if (committed.isNotEmpty) {
        emit(AsrFinal(committed));
        emit(const AsrEndpoint());
        emit(AsrPartial(_tracker.unfinished()));
      }
    });
  }

  String _friendlyError(String code) => switch (code) {
        'WINDOW_NOT_FOUND' =>
          '找不到 Windows 实时字幕窗口。请按 Win+Ctrl+L 开启实时字幕，并确认已完成首次日语语言包下载。',
        'WINDOW_CLOSED' => 'Windows 实时字幕窗口已关闭，请重新点击「开始听课」。',
        _ => 'Windows 实时字幕错误：$code',
      };

  @override
  void sendAudio(Uint8List pcm) {}

  Future<void> _cleanupChannel() async {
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
    final tail = _tracker.unfinished();
    if (tail.length >= 2) {
      emit(AsrFinal(tail));
      emit(const AsrEndpoint());
    }
    await _cleanupChannel();
    await disposeEvents();
  }
}
