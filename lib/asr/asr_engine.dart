import 'dart:async';
import 'dart:typed_data';

import 'package:web_socket_channel/io.dart';

/// ASR 引擎向上层输出的事件。
sealed class AsrEvent {
  const AsrEvent();
}

/// 尚未确定的识别结果，会整体替换上一次的 partial。
class AsrPartial extends AsrEvent {
  const AsrPartial(this.text);
  final String text;
}

/// 已确定的文本片段（追加，不会再改变）。
class AsrFinal extends AsrEvent {
  const AsrFinal(this.text);
  final String text;
}

/// 说话人停顿 / 一句话结束。
class AsrEndpoint extends AsrEvent {
  const AsrEndpoint();
}

class AsrError extends AsrEvent {
  const AsrError(this.message);
  final String message;
}

/// 所有语音识别引擎的统一接口。输入：16-bit 小端单声道 PCM。
abstract class AsrEngine {
  final _events = StreamController<AsrEvent>.broadcast();

  /// 引擎期望的采样率。
  int get sampleRate => 16000;

  /// 是否需要麦克风音频（演示模式不需要）。
  bool get needsAudio => true;

  Stream<AsrEvent> get events => _events.stream;

  void emit(AsrEvent e) {
    if (!_events.isClosed) _events.add(e);
  }

  Future<void> connect();

  void sendAudio(Uint8List pcm);

  /// 结束识别：先让服务端吐出剩余结果，再断开。
  Future<void> close();

  Future<void> disposeEvents() async {
    if (!_events.isClosed) await _events.close();
  }
}

/// 基于 WebSocket 的流式 ASR 公共逻辑。
abstract class WsAsrEngine extends AsrEngine {
  IOWebSocketChannel? _channel;
  StreamSubscription<dynamic>? _sub;
  final _done = Completer<void>();
  bool _closing = false;

  Uri get uri;
  Map<String, dynamic> get headers => const {};

  /// 连接成功后发送的初始化消息。
  void onOpen();

  void onMessage(dynamic message);

  /// 结束前发送给服务端的“收尾”消息。
  void sendFinish();

  bool get isClosing => _closing;

  @override
  Future<void> connect() async {
    final ch = IOWebSocketChannel.connect(
      uri,
      headers: headers,
      pingInterval: const Duration(seconds: 15),
      connectTimeout: const Duration(seconds: 10),
    );
    try {
      await ch.ready;
    } catch (e) {
      throw Exception('无法连接语音识别服务：$e');
    }
    _channel = ch;
    _sub = ch.stream.listen(
      (m) {
        try {
          onMessage(m);
        } catch (e) {
          emit(AsrError('解析识别结果失败：$e'));
        }
      },
      onError: (Object e) {
        if (!_closing) emit(AsrError('连接错误：$e'));
      },
      onDone: () {
        if (!_closing) {
          final reason = ch.closeReason;
          emit(AsrError('识别服务断开连接'
              '（${ch.closeCode ?? ''}${reason == null || reason.isEmpty ? '' : ' $reason'}）'));
        }
        if (!_done.isCompleted) _done.complete();
      },
    );
    onOpen();
  }

  void sendText(String s) => _channel?.sink.add(s);

  void sendBytes(Uint8List b) => _channel?.sink.add(b);

  @override
  Future<void> close() async {
    if (_channel == null) return disposeEvents();
    _closing = true;
    try {
      sendFinish();
    } catch (_) {}
    // 等服务端返回最后的结果并主动断开，最多等 3 秒。
    await _done.future.timeout(const Duration(seconds: 3), onTimeout: () {});
    await _channel?.sink.close();
    await _sub?.cancel();
    _channel = null;
    await disposeEvents();
  }
}

/// 去掉日语/中文字符之间多余的空格（部分引擎会按词加空格）。
String tidyCjk(String s) => s.replaceAll(
    RegExp(r'(?<=[\u3000-\u30ff\u3400-\u9fff\uff00-\uffef])[ \t]+'
        r'(?=[\u3000-\u30ff\u3400-\u9fff\uff00-\uffef])'),
    '');
