import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Windows 平台系统音频直录（WASAPI Loopback）。
/// 直接抓取电脑播放的网课声音（Zoom / Teams / 网页视频），无需手动安装虚拟声卡。
class SystemAudioCapture {
  static const _method = MethodChannel('lecture_assistant/loopback');
  static const _events = EventChannel('lecture_assistant/loopback_audio');

  static bool get isSupported => !kIsWeb && Platform.isWindows;

  /// 开始采集系统音频，输出 16-bit 小端单声道 PCM 数据流。
  static Future<Stream<Uint8List>> startStream({int sampleRate = 16000}) async {
    if (!isSupported) {
      throw UnsupportedError('当前平台不支持直接采集系统音频，请使用麦克风模式');
    }
    final stream = _events.receiveBroadcastStream().map((event) {
      if (event is Uint8List) return event;
      if (event is List<int>) return Uint8List.fromList(event);
      throw StateError('未知音频数据类型：${event.runtimeType}');
    });
    await _method.invokeMethod('start', {'sampleRate': sampleRate});
    return stream;
  }

  static Future<void> stop() async {
    if (!isSupported) return;
    try {
      await _method.invokeMethod('stop');
    } catch (_) {}
  }
}
