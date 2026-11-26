import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../core/app_settings.dart';
import '../core/segmenter.dart';

/// 使用 OpenAI 兼容的 /chat/completions 接口做流式翻译。
/// OpenAI、Gemini、DeepSeek、通义千问等都支持这个格式。
class Translator {
  Translator(this.settings, {http.Client? client}) : _client = client ?? http.Client();

  final AppSettings settings;
  final http.Client _client;

  static const systemPrompt = '你是日本大学课堂的同声传译员，听众是中国留学生。'
      '请把【待翻译】中的日语课堂发言翻译成简体中文。要求：\n'
      '1. 忠实、准确、通顺，保留老师的语气，口语化但不随意；\n'
      '2. 专业术语严格按照术语表翻译；术语表没有的专业词，第一次出现时可在中文后用括号保留日文原词；\n'
      '3. 原文来自语音识别，可能有同音错字或断句不完整，请结合上文推断正确含义，不要翻译出明显的识别错误；\n'
      '4. 作业、考试、截止日期、页码等关键信息必须准确翻译；\n'
      '5. 只输出译文本身，不要解释，不要加引号，不要重复原文。';

  Uri get _endpoint {
    var base = settings.llmBaseUrl;
    while (base.endsWith('/')) {
      base = base.substring(0, base.length - 1);
    }
    return Uri.parse('$base/chat/completions');
  }

  String buildUserPrompt(String text, List<String> context, String glossaryRaw) {
    final glossary = parseGlossary(glossaryRaw);
    final b = StringBuffer();
    if (context.isNotEmpty) {
      b.writeln('【上文（仅供理解，不要翻译）】');
      for (final c in context) {
        b.writeln(c);
      }
      b.writeln();
    }
    if (glossary.isNotEmpty) {
      b.writeln('【术语表】');
      glossary.forEach((ja, zh) => b.writeln(zh.isEmpty ? ja : '$ja = $zh'));
      b.writeln();
    }
    b.writeln('【待翻译】');
    b.write(text);
    return b.toString();
  }

  /// 流式返回译文片段。
  Stream<String> translate({
    required String text,
    List<String> context = const [],
    String? glossaryOverride,
  }) async* {
    final req = http.Request('POST', _endpoint)
      ..headers.addAll({
        'Authorization': 'Bearer ${settings.llmKey}',
        'Content-Type': 'application/json; charset=utf-8',
      })
      ..body = jsonEncode({
        'model': settings.llmModel,
        'stream': true,
        'temperature': 0.2,
        'messages': [
          {'role': 'system', 'content': systemPrompt},
          {
            'role': 'user',
            'content': buildUserPrompt(text, context, glossaryOverride ?? settings.glossary),
          },
        ],
      });

    final resp = await _client.send(req).timeout(const Duration(seconds: 30));
    if (resp.statusCode != 200) {
      final body = await resp.stream.bytesToString();
      throw Exception('翻译接口返回 ${resp.statusCode}：'
          '${body.length > 300 ? body.substring(0, 300) : body}');
    }

    final lines = resp.stream
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .timeout(const Duration(seconds: 30));
    await for (final line in lines) {
      if (!line.startsWith('data:')) continue;
      final data = line.substring(5).trim();
      if (data.isEmpty) continue;
      if (data == '[DONE]') break;
      final j = jsonDecode(data);
      if (j is! Map) continue;
      if (j['error'] != null) throw Exception('翻译接口错误：${j['error']}');
      final choices = j['choices'];
      if (choices is! List || choices.isEmpty) continue;
      final delta = choices.first['delta']?['content'];
      if (delta is String && delta.isNotEmpty) yield delta;
    }
  }

  void dispose() => _client.close();
}
