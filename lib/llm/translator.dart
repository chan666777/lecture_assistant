import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../core/app_settings.dart';
import '../core/segmenter.dart';

/// 批量翻译流式解析器：按 `[1] 译文` 逐行提取对应编号（0-based）的译文。
/// 也兼容模型偶尔输出 `1. 译文`、`1) 译文`、`（1）译文`、`【1】译文` 的格式。
Map<int, String> parseBatchTranslations(String raw, int expectedCount) {
  final result = <int, String>{};
  final linePattern = RegExp(r'^\s*(?:[\[\【\(（](\d+)[\]\】\)）]|(\d+)[.、)）:：])\s*(.*)$');
  int? currentIdx;

  for (final rawLine in raw.split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (line.isEmpty || line.startsWith('```')) continue;
    final m = linePattern.firstMatch(line);
    if (m != null) {
      final numStr = m.group(1) ?? m.group(2);
      final idx = int.tryParse(numStr ?? '');
      if (idx != null && idx >= 1 && idx <= expectedCount) {
        currentIdx = idx - 1;
        result[currentIdx] = (m.group(3) ?? '').trim();
        continue;
      }
    }
    if (currentIdx != null) {
      final prev = result[currentIdx] ?? '';
      result[currentIdx] = prev.isEmpty ? line : '$prev $line';
    }
  }

  // 兜底：如果只翻 1 句且模型没带编号，直接当第 0 句的译文
  if (result.isEmpty && expectedCount == 1) {
    final cleaned = raw.trim();
    if (cleaned.isNotEmpty) result[0] = cleaned;
  }

  return result;
}

/// 使用 OpenAI 兼容的 /chat/completions 接口做批量/单句流式翻译。
/// 支持结合课堂 100 字整体总结 + 小节总结 + 前文语境，自动修复 ASR 转写错误后再翻译。
class Translator {
  Translator(this.settings, {http.Client? client}) : _client = client ?? http.Client();

  final AppSettings settings;
  final http.Client _client;

  static const systemPrompt = '你是日本大学课堂的专业同声传译兼听写校对员，听众是中国留学生。\n'
      '你收到的日文【待翻译句子】来自实时语音识别（ASR），**必然存在同音错字、假名/汉字误识别、漏词或断句不完整**。\n'
      '请严格遵守以下规则：\n'
      '1. **不要机械 1:1 逐字直译！** 必须先结合【课堂整体总结】【当前小节总结】【术语表】和【前文语境】，在脑中修复明显的 ASR 转写错误（例如同音错词、被拆断的词），再翻译成自然、准确、通顺的简体中文；\n'
      '2. 如果某一句因 ASR 断句显得支离破碎，请结合前后相邻句子的语义顺畅衔接翻译；\n'
      '3. 专业术语严格遵循术语表；重要日语专业词首次出现可在中文后用括号注明准确日文原词；\n'
      '4. 作业、报告、截止日期、页码、考试重点等关键信息必须准确还原；\n'
      '5. **严格按编号逐行输出译文**：每行以 `[1] `、`[2] `… 开头，与【待翻译句子】的编号一一对应；只输出编号与译文本身，不要额外解释、不要重复日文原文、不要用代码块包裹。';

  Uri get _endpoint {
    var base = settings.llmBaseUrl;
    while (base.endsWith('/')) {
      base = base.substring(0, base.length - 1);
    }
    return Uri.parse('$base/chat/completions');
  }

  String buildBatchUserPrompt({
    required List<String> sentences,
    List<String> context = const [],
    String overallSummary = '',
    String sectionSummary = '',
    String glossaryRaw = '',
  }) {
    final glossary = parseGlossary(glossaryRaw);
    final b = StringBuffer();
    if (overallSummary.trim().isNotEmpty) {
      b.writeln('【课堂整体内容总结（100字版）】');
      b.writeln(overallSummary.trim());
      b.writeln();
    }
    if (sectionSummary.trim().isNotEmpty) {
      b.writeln('【当前小节标题与总结】');
      b.writeln(sectionSummary.trim());
      b.writeln();
    }
    if (glossary.isNotEmpty) {
      b.writeln('【课程术语表】');
      glossary.forEach((ja, zh) => b.writeln(zh.isEmpty ? ja : '$ja = $zh'));
      b.writeln();
    }
    if (context.isNotEmpty) {
      b.writeln('【前文（前 ${context.length} 句，仅供结合上下文修复 ASR 错字，不要翻译）】');
      for (final c in context) {
        b.writeln('- $c');
      }
      b.writeln();
    }
    b.writeln('【待翻译句子（共 ${sentences.length} 句，请严格按 [1]~[${sentences.length}] 逐行输出修复后的中文翻译）】');
    for (var i = 0; i < sentences.length; i++) {
      b.writeln('[${i + 1}] ${sentences[i]}');
    }
    return b.toString();
  }

  /// 兼容单句测试翻译（如设置页的「测试翻译」按钮）。
  Stream<String> translate({
    required String text,
    List<String> context = const [],
    String? glossaryOverride,
    String overallSummary = '',
    String sectionSummary = '',
  }) async* {
    await for (final map in translateBatch(
      sentences: [text],
      context: context,
      glossaryOverride: glossaryOverride,
      overallSummary: overallSummary,
      sectionSummary: sectionSummary,
    )) {
      final zh = map[0];
      if (zh != null) yield zh;
    }
  }

  /// 批量流式翻译：每次收到模型增量后，yield 当前已解析出的 `{0-based索引: 中文译文}` 快照。
  Stream<Map<int, String>> translateBatch({
    required List<String> sentences,
    List<String> context = const [],
    String? glossaryOverride,
    String overallSummary = '',
    String sectionSummary = '',
  }) async* {
    if (sentences.isEmpty) return;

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
            'content': buildBatchUserPrompt(
              sentences: sentences,
              context: context,
              overallSummary: overallSummary,
              sectionSummary: sectionSummary,
              glossaryRaw: glossaryOverride ?? settings.glossary,
            ),
          },
        ],
      });

    final resp = await _client.send(req).timeout(const Duration(seconds: 60));
    if (resp.statusCode != 200) {
      final body = await resp.stream.bytesToString();
      throw Exception('翻译接口返回 ${resp.statusCode}：'
          '${body.length > 300 ? body.substring(0, 300) : body}');
    }

    final rawBuf = StringBuffer();
    final lines = resp.stream
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .timeout(const Duration(seconds: 90));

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
      if (delta is String && delta.isNotEmpty) {
        rawBuf.write(delta);
        final parsed = parseBatchTranslations(rawBuf.toString(), sentences.length);
        if (parsed.isNotEmpty) yield parsed;
      }
    }

    final finalMap = parseBatchTranslations(rawBuf.toString(), sentences.length);
    if (finalMap.isNotEmpty) yield finalMap;
  }

  void dispose() => _client.close();
}
