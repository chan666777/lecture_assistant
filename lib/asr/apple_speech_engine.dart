import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'asr_engine.dart';
import 'windows_live_captions_engine.dart' show CaptionTracker;

/// 直接调用 iOS 自带苹果语音识别（SFSpeechRecognizer，优先本机离线识别）。
/// 无需下载额外模型、零费用，支持课程术语表提示，并自动无缝轮换突破单次 1 分钟限制。
class AppleSpeechAsrEngine extends AsrEngine {
  AppleSpeechAsrEngine({this.terms = const []});

  final List<String> terms;

  static const _method = MethodChannel('lecture_assistant/apple_speech');
  static const _events = EventChannel('lecture_assistant/apple_speech_events');

  static bool get isSupported => !kIsWeb && Platform.isIOS;

  CaptionTracker _tracker = CaptionTracker(idleDuration: const Duration(seconds: 1));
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

    _tracker = CaptionTracker(idleDuration: const Duration(seconds: 1));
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
            if (value.isNotEmpty) {
              final (sentences, _) = _tracker.update(value);
              for (final s in sentences) {
                emit(AsrFinal(s));
                emit(const AsrEndpoint());
              }
            }
            final tail = _tracker.unfinished();
            if (tail.isNotEmpty) {
              emit(AsrFinal(tail));
              emit(const AsrEndpoint());
            }
            _tracker = CaptionTracker(idleDuration: const Duration(seconds: 1));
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
        emit(AsrPartial(_tracker.unfinished()));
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
    final tail = _tracker.unfinished();
    if (tail.isNotEmpty) {
      emit(AsrFinal(tail));
      emit(const AsrEndpoint());
    }
    await _cleanup();
    await disposeEvents();
  }
}
