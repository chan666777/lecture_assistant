import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// 本地离线语音模型路径集合。
class LocalModelFiles {
  const LocalModelFiles({
    required this.dir,
    required this.vadModel,
    required this.asrModel,
    required this.tokens,
  });

  final String dir;
  final String vadModel;
  final String asrModel;
  final String tokens;
}

/// 下载进度回调。
class ModelDownloadProgress {
  const ModelDownloadProgress(this.stage, this.progress);

  /// 当前阶段文字说明（如“正在下载语音模型…”、“正在解压…”）
  final String stage;

  /// 0.0 ~ 1.0，null 表示不确定进度
  final double? progress;
}

/// 管理本地离线语音识别模型（Silero VAD + SenseVoice int8 日语模型）。
class LocalModelManager {
  static const vadUrl =
      'https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/silero_vad.onnx';
  static const senseVoiceUrl =
      'https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17.tar.bz2';

  static Future<Directory> defaultModelDir() async {
    final docs = await getApplicationDocumentsDirectory();
    return Directory(p.join(docs.path, 'lecture_assistant_models', 'sense-voice-int8'));
  }

  /// 检查指定目录（或默认目录）是否已有完整的模型文件。
  static Future<LocalModelFiles?> resolve({String customDir = ''}) async {
    final dir = customDir.trim().isNotEmpty
        ? Directory(customDir.trim())
        : await defaultModelDir();
    if (!await dir.exists()) return null;

    final vad = _findFile(dir, const ['silero_vad.onnx']);
    final asr = _findFile(dir, const ['model.int8.onnx', 'model.onnx']);
    final tokens = _findFile(dir, const ['tokens.txt']);
    if (vad == null || asr == null || tokens == null) return null;

    return LocalModelFiles(
      dir: dir.path,
      vadModel: vad.path,
      asrModel: asr.path,
      tokens: tokens.path,
    );
  }

  static File? _findFile(Directory root, List<String> names) {
    for (final name in names) {
      final direct = File(p.join(root.path, name));
      if (direct.existsSync() && direct.lengthSync() > 0) return direct;
    }
    // 兼容解压后带子目录的情况
    for (final entity in root.listSync(recursive: true)) {
      if (entity is! File) continue;
      final base = p.basename(entity.path);
      if (names.contains(base) && entity.lengthSync() > 0) return entity;
    }
    return null;
  }

  /// 下载并解压 Silero VAD + SenseVoice int8 模型到默认目录。
  static Future<LocalModelFiles> download({
    required void Function(ModelDownloadProgress) onProgress,
    http.Client? client,
  }) async {
    final dir = await defaultModelDir();
    await dir.create(recursive: true);

    final httpClient = client ?? http.Client();
    try {
      // 1. 下载 Silero VAD (~2 MB)
      final vadFile = File(p.join(dir.path, 'silero_vad.onnx'));
      if (!vadFile.existsSync() || vadFile.lengthSync() < 100 * 1024) {
        onProgress(const ModelDownloadProgress('正在下载语音检测模型（Silero VAD，约 2 MB）…', 0));
        await _downloadFile(httpClient, vadUrl, vadFile, (ratio) {
          onProgress(ModelDownloadProgress('正在下载语音检测模型（Silero VAD）…', ratio * 0.05));
        });
      }

      // 2. 下载 SenseVoice int8 压缩包 (~156 MB)
      final existingAsr = _findFile(dir, const ['model.int8.onnx', 'model.onnx']);
      final existingTokens = _findFile(dir, const ['tokens.txt']);
      if (existingAsr == null || existingTokens == null) {
        final tarFile = File(p.join(dir.path, 'sensevoice.tar.bz2'));
        onProgress(const ModelDownloadProgress('正在下载日语识别模型（SenseVoice int8，约 156 MB）…', 0.05));
        await _downloadFile(httpClient, senseVoiceUrl, tarFile, (ratio) {
          onProgress(ModelDownloadProgress(
            '正在下载日语识别模型（${(ratio * 100).toStringAsFixed(0)}%）…',
            0.05 + ratio * 0.80,
          ));
        });

        onProgress(const ModelDownloadProgress('正在解压模型文件（可能需要 10~20 秒）…', 0.88));
        await _extractTarBz2(tarFile.path, dir.path);
        try {
          if (tarFile.existsSync()) await tarFile.delete();
        } catch (_) {}
      }

      final resolved = await resolve();
      if (resolved == null) {
        throw Exception('模型解压完成，但未找到 model.int8.onnx 或 tokens.txt');
      }
      onProgress(const ModelDownloadProgress('模型已就绪', 1.0));
      return resolved;
    } finally {
      if (client == null) httpClient.close();
    }
  }

  static Future<void> _downloadFile(
    http.Client client,
    String url,
    File target,
    void Function(double ratio) onRatio,
  ) async {
    final tmp = File('${target.path}.part');
    final req = http.Request('GET', Uri.parse(url));
    final resp = await client.send(req);
    if (resp.statusCode != 200) {
      throw Exception('下载失败（HTTP ${resp.statusCode}）：$url');
    }
    final total = resp.contentLength ?? 0;
    var received = 0;
    final sink = tmp.openWrite();
    try {
      await for (final chunk in resp.stream) {
        sink.add(chunk);
        received += chunk.length;
        if (total > 0) onRatio((received / total).clamp(0.0, 1.0));
      }
      await sink.flush();
      await sink.close();
      if (await target.exists()) await target.delete();
      await tmp.rename(target.path);
    } catch (e) {
      await sink.close();
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
      rethrow;
    }
  }

  /// 在后台 Isolate 解压 .tar.bz2，避免卡住界面。
  static Future<void> _extractTarBz2(String archivePath, String outDir) {
    return Isolate.run(() {
      final bytes = File(archivePath).readAsBytesSync();
      final tarBytes = BZip2Decoder().decodeBytes(bytes);
      final archive = TarDecoder().decodeBytes(tarBytes);
      for (final file in archive) {
        if (!file.isFile) continue;
        final base = p.basename(file.name);
        if (base == 'model.int8.onnx' || base == 'model.onnx' || base == 'tokens.txt') {
          final outFile = File(p.join(outDir, base));
          outFile.writeAsBytesSync(file.content as List<int>);
        }
      }
    });
  }

  static Future<void> deleteDefault() async {
    final dir = await defaultModelDir();
    if (await dir.exists()) await dir.delete(recursive: true);
  }
}
