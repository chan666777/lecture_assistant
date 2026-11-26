import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import 'asr_engine.dart';
import 'model_manager.dart';

/// 基于 sherpa-onnx（Silero VAD + SenseVoice int8）的本地离线日语识别引擎。
/// 推理运行在独立 Isolate 中，不会阻塞 UI 线程。
class LocalSherpaAsrEngine extends AsrEngine {
  LocalSherpaAsrEngine({this.customModelDir = ''});

  final String customModelDir;

  Isolate? _isolate;
  ReceivePort? _rxPort;
  SendPort? _txPort;
  Completer<void>? _closed;

  @override
  int get sampleRate => 16000;

  @override
  Future<void> connect() async {
    final files = await LocalModelManager.resolve(customDir: customModelDir);
    if (files == null) {
      throw Exception('尚未下载本地离线语音模型，请先到「设置 → 语音识别」中点击下载模型（约 158 MB）。');
    }

    final rx = ReceivePort();
    _rxPort = rx;
    final ready = Completer<SendPort>();
    _closed = Completer<void>();

    rx.listen((msg) {
      if (msg is SendPort) {
        if (!ready.isCompleted) ready.complete(msg);
        return;
      }
      if (msg is! Map) return;
      switch (msg['type']) {
        case 'ready':
          if (!ready.isCompleted) ready.complete(msg['port'] as SendPort);
        case 'init_error':
          if (!ready.isCompleted) ready.completeError(Exception(msg['message']));
        case 'partial':
          emit(AsrPartial(msg['text'] as String));
        case 'final':
          final text = tidyCjk((msg['text'] as String).trim());
          if (text.isNotEmpty) {
            emit(AsrFinal(text));
            emit(const AsrEndpoint());
          }
          emit(const AsrPartial(''));
        case 'error':
          emit(AsrError(msg['message'] as String));
        case 'closed':
          if (!(_closed?.isCompleted ?? true)) _closed?.complete();
      }
    });

    final threads = Platform.numberOfProcessors >= 6 ? 4 : 2;
    _isolate = await Isolate.spawn(_workerMain, {
      'reply': rx.sendPort,
      'vad': files.vadModel,
      'asr': files.asrModel,
      'tokens': files.tokens,
      'threads': threads,
    });

    _txPort = await ready.future.timeout(
      const Duration(seconds: 30),
      onTimeout: () => throw Exception('本地模型加载超时'),
    );
  }

  @override
  void sendAudio(Uint8List pcm) {
    _txPort?.send(TransferableTypedData.fromList([pcm]));
  }

  @override
  Future<void> close() async {
    if (_txPort != null) {
      _txPort!.send('close');
      await (_closed?.future ?? Future.value())
          .timeout(const Duration(seconds: 5), onTimeout: () {});
    }
    _rxPort?.close();
    _rxPort = null;
    _txPort = null;
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    await disposeEvents();
  }
}

/// 后台 Isolate：运行 Silero VAD 切分语音段 + SenseVoice 离线解码。
void _workerMain(Map<String, Object> args) {
  final reply = args['reply'] as SendPort;
  final vadPath = args['vad'] as String;
  final asrPath = args['asr'] as String;
  final tokensPath = args['tokens'] as String;
  final threads = args['threads'] as int;

  sherpa.VoiceActivityDetector? vad;
  sherpa.OfflineRecognizer? recognizer;

  try {
    sherpa.initBindings();

    final vadConfig = sherpa.VadModelConfig(
      sileroVad: sherpa.SileroVadModelConfig(
        model: vadPath,
        threshold: 0.45,
        minSilenceDuration: 0.45,
        minSpeechDuration: 0.25,
        windowSize: 512,
        maxSpeechDuration: 10.0,
      ),
      sampleRate: 16000,
      numThreads: 1,
      provider: 'cpu',
      debug: false,
    );
    vad = sherpa.VoiceActivityDetector(config: vadConfig, bufferSizeInSeconds: 30.0);

    final recConfig = sherpa.OfflineRecognizerConfig(
      model: sherpa.OfflineModelConfig(
        senseVoice: sherpa.OfflineSenseVoiceModelConfig(
          model: asrPath,
          language: 'ja',
          useInverseTextNormalization: true,
        ),
        tokens: tokensPath,
        numThreads: threads,
        provider: 'cpu',
        debug: false,
      ),
    );
    recognizer = sherpa.OfflineRecognizer(recConfig);
  } catch (e) {
    reply.send({'type': 'init_error', 'message': '加载本地离线模型失败：$e'});
    return;
  }

  final cmdPort = ReceivePort();
  reply.send({'type': 'ready', 'port': cmdPort.sendPort});

  final pendingSamples = <double>[];
  var speakingNotified = false;

  void decodeAvailable() {
    while (!vad!.isEmpty()) {
      final seg = vad.front();
      vad.pop();
      if (seg.samples.isEmpty) continue;
      final stream = recognizer!.createStream();
      try {
        stream.acceptWaveform(samples: seg.samples, sampleRate: 16000);
        recognizer.decode(stream);
        final text = recognizer.getResult(stream).text.trim();
        if (text.isNotEmpty) {
          reply.send({'type': 'final', 'text': text});
        }
      } finally {
        stream.free();
      }
      speakingNotified = false;
    }
  }

  cmdPort.listen((msg) {
    if (msg == 'close') {
      try {
        if (pendingSamples.isNotEmpty) {
          vad!.acceptWaveform(Float32List.fromList(pendingSamples));
          pendingSamples.clear();
        }
        vad!.flush();
        decodeAvailable();
      } catch (_) {}
      vad?.free();
      recognizer?.free();
      cmdPort.close();
      reply.send({'type': 'closed'});
      return;
    }

    if (msg is TransferableTypedData) {
      final bytes = msg.materialize().asUint8List();
      final bd = ByteData.sublistView(bytes);
      final count = bytes.length ~/ 2;
      for (var i = 0; i < count; i++) {
        pendingSamples.add(bd.getInt16(i * 2, Endian.little) / 32768.0);
      }

      // Silero VAD 按 512 采样点（32ms）为窗口喂入
      while (pendingSamples.length >= 512) {
        final chunk = Float32List(512);
        for (var i = 0; i < 512; i++) {
          chunk[i] = pendingSamples[i];
        }
        pendingSamples.removeRange(0, 512);
        vad!.acceptWaveform(chunk);
        if (vad.isDetected() && !speakingNotified) {
          speakingNotified = true;
          reply.send({'type': 'partial', 'text': '（正在听取日语语音…）'});
        }
      }

      decodeAvailable();
    }
  });
}
