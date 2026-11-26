import 'dart:convert';
import 'dart:math' as math;

import 'package:http/http.dart' as http;

import '../core/app_settings.dart';
import '../data/database.dart';

/// 一次 AI 课堂总结 + 自动分小节的结构化结果。
class LectureSummaryResult {
  const LectureSummaryResult({
    required this.overallSummary,
    required this.latestTopic,
    required this.latestActivity,
    required this.sections,
  });

  /// 整节课大致整体内容（约 100 字）
  final String overallSummary;

  /// 最新正在讲的知识点/内容
  final String latestTopic;

  /// 最新正在做的事情（例：讲解例题、翻到下一页、布置作业、答疑等）
  final String latestActivity;

  /// 自动划分的小节列表（每节含小标题、≤100字总结、0-based 句子起止范围）
  final List<({int startIndex, int endIndex, String title, String summary})> sections;
}

/// 解析大模型返回的 JSON（兼容 Markdown ```json 代码块包裹）。
LectureSummaryResult parseSummaryResponse(String raw, int totalSegments) {
  var cleaned = raw.trim();
  final fence = RegExp(r'```(?:json)?\s*([\s\S]*?)```').firstMatch(cleaned);
  if (fence != null) {
    cleaned = fence.group(1)!.trim();
  }
  final firstBrace = cleaned.indexOf('{');
  final lastBrace = cleaned.lastIndexOf('}');
  if (firstBrace >= 0 && lastBrace > firstBrace) {
    cleaned = cleaned.substring(firstBrace, lastBrace + 1);
  }

  final decoded = jsonDecode(cleaned) as Map<String, dynamic>;
  final overall = ((decoded['overall_summary'] as String?) ?? '').trim();
  final latestTopic = ((decoded['latest_topic'] as String?) ?? '').trim();
  final latestActivity = ((decoded['latest_activity'] as String?) ?? '').trim();

  final rawSections = (decoded['sections'] as List?) ?? const [];
  final maxIdx = math.max(0, totalSegments - 1);
  final sections = <({int startIndex, int endIndex, String title, String summary})>[];
  for (final item in rawSections) {
    if (item is! Map) continue;
    final title = ((item['title'] as String?) ?? '').trim();
    if (title.isEmpty) continue;
    final summary = ((item['summary'] as String?) ?? '').trim();
    // 模型输出 1-based 或 0-based 序号，按约定 prompt 要求 1-based，这里转 0-based 并做边界裁剪
    final startRaw = (item['start_sentence'] as num?)?.toInt() ?? 1;
    final endRaw = (item['end_sentence'] as num?)?.toInt() ?? totalSegments;
    final startIdx = (startRaw - 1).clamp(0, maxIdx);
    final endIdx = (endRaw - 1).clamp(startIdx, maxIdx);
    sections.add((
      startIndex: startIdx,
      endIndex: endIdx,
      title: title,
      summary: summary,
    ));
  }
  sections.sort((a, b) => a.startIndex.compareTo(b.startIndex));

  return LectureSummaryResult(
    overallSummary: overall,
    latestTopic: latestTopic,
    latestActivity: latestActivity,
    sections: sections,
  );
}

/// 课堂实时总结 & 自动分小节引擎（支持超长课程增量总结，防止上下文撑爆）。
class LectureSummarizer {
  LectureSummarizer(this.settings, {http.Client? client})
      : _client = client ?? http.Client();

  final AppSettings settings;
  final http.Client _client;

  static const _maxTranscriptCharsPerCall = 12000;

  static const systemPrompt = '你是日本大学课堂的学习整理助手，服务对象是中国留学生。\n'
      '你的任务是阅读课堂的实时语音识别（ASR）记录，输出**严格的 JSON**，帮助学生快速把握课程结构、定位内容并辅助实时翻译。\n'
      '要求：\n'
      '1. `overall_summary`：整节课到目前为止的大致整体内容总结，**严格控制在 100 字以内**，简洁提炼主线；\n'
      '2. `latest_topic`：老师**最新正在讲的内容**（40~80字，聚焦最后几分钟的核心知识点）；\n'
      '3. `latest_activity`：老师**最新正在做的事情**（20~50字，例如“举例解释概念”“切换话题到下一节”“布置课后作业”“提醒考试范围”“师生提问互动”等）；\n'
      '4. `sections`：根据主题转换把课堂内容划分成若干小节（每 10~40 句左右可按话题自然分节，不要过于零碎也不要一大坨不分节）。每个小节包含：\n'
      '   - `title`：简洁明了的中文小标题（8~20字，可附关键日语词）；\n'
      '   - `summary`：该小节的大致内容总结，**严格控制在 100 字以内**；\n'
      '   - `start_sentence` / `end_sentence`：对应课堂句子的 1-based 起止编号。\n'
      '5. 如果提供了【已有前序小节】，请保留这些早期小节（可微调最后一个活跃小节的结束编号与总结），并只针对新增句子继续续分小节。\n'
      '6. 原文来自 ASR，可能有同音错字，请结合语境正确理解后用流畅简体中文总结。\n'
      '7. **只输出合法 JSON，不要输出任何额外说明文字**，格式如下：\n'
      '{"overall_summary":"...","latest_topic":"...","latest_activity":"...","sections":[{"title":"...","summary":"...","start_sentence":1,"end_sentence":15}]}';

  Uri get _endpoint {
    var base = settings.llmBaseUrl;
    while (base.endsWith('/')) {
      base = base.substring(0, base.length - 1);
    }
    return Uri.parse('$base/chat/completions');
  }

  /// 执行一次总结与分小节（自动防止上下文超长：只传旧总结 + 已有小节目录 + 最近的原文窗口）。
  Future<LectureSummaryResult> summarize({
    required String courseName,
    required List<({String ja, String zh})> segments,
    CourseSummaryRecord? previousSummary,
    List<CourseSectionRecord> previousSections = const [],
  }) async {
    if (!settings.llmConfigured) {
      throw Exception('请先在「设置」里配置大模型 API Key');
    }
    if (segments.isEmpty) {
      throw Exception('当前课程还没有转写内容');
    }

    // 决定保留哪些已经稳定的早期小节，只把后面的原文塞给大模型（防止长课爆上下文）
    final frozenSections = <CourseSectionRecord>[];
    var windowStart = 0;

    // 估算尾部 12000 字覆盖的起始句下标
    var charBudget = 0;
    var tailStart = segments.length - 1;
    while (tailStart > 0 && charBudget < _maxTranscriptCharsPerCall) {
      final seg = segments[tailStart];
      charBudget += seg.ja.length + (seg.zh.isNotEmpty ? seg.zh.length : 0) + 12;
      if (charBudget >= _maxTranscriptCharsPerCall) break;
      tailStart--;
    }

    if (tailStart > 0 && previousSections.isNotEmpty) {
      for (final s in previousSections) {
        if (s.endIndex < tailStart) {
          frozenSections.add(s);
          windowStart = s.endIndex + 1;
        }
      }
      if (windowStart < tailStart) windowStart = tailStart;
    } else {
      windowStart = tailStart;
    }

    final activePrevSections = previousSections
        .where((s) => s.endIndex >= windowStart)
        .toList();

    final b = StringBuffer()
      ..writeln('课程名称：《$courseName》（当前共 ${segments.length} 句）');

    if (previousSummary != null && previousSummary.overallSummary.isNotEmpty) {
      b.writeln('\n【上次整体总结】');
      b.writeln(previousSummary.overallSummary);
    }

    if (frozenSections.isNotEmpty) {
      b.writeln('\n【已归档的前序小节（仅供把握整体主线，无需重复输出这些旧小节，输出里只需涵盖第 ${windowStart + 1}~${segments.length} 句的新/活跃小节）】');
      for (final s in frozenSections) {
        b.writeln('- 第 ${s.startIndex + 1}~${s.endIndex + 1} 句「${s.title}」：${s.summary}');
      }
    }

    if (activePrevSections.isNotEmpty) {
      b.writeln('\n【当前活跃小节草稿（可更新边界或合并）】');
      for (final s in activePrevSections) {
        b.writeln('- 第 ${s.startIndex + 1}~${s.endIndex + 1} 句「${s.title}」：${s.summary}');
      }
    }

    b.writeln('\n【课堂转写内容（第 ${windowStart + 1} ~ ${segments.length} 句）】');
    for (var i = windowStart; i < segments.length; i++) {
      final seg = segments[i];
      if (seg.zh.isNotEmpty) {
        b.writeln('[${i + 1}] ${seg.ja} => ${seg.zh}');
      } else {
        b.writeln('[${i + 1}] ${seg.ja}');
      }
    }

    final resp = await _client
        .post(
          _endpoint,
          headers: {
            'Authorization': 'Bearer ${settings.llmKey}',
            'Content-Type': 'application/json; charset=utf-8',
          },
          body: jsonEncode({
            'model': settings.llmModel,
            'temperature': 0.2,
            'messages': [
              {'role': 'system', 'content': systemPrompt},
              {'role': 'user', 'content': b.toString()},
            ],
          }),
        )
        .timeout(const Duration(seconds: 60));

    if (resp.statusCode != 200) {
      throw Exception('总结接口返回 ${resp.statusCode}：'
          '${resp.body.length > 260 ? resp.body.substring(0, 260) : resp.body}');
    }

    final j = jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>;
    final content = (j['choices']?[0]?['message']?['content'] as String?) ?? '';
    final parsed = parseSummaryResponse(content, segments.length);

    // 合并早期已冻结小节 + 本次新划分的小节，去重重叠区间
    final merged = <({int startIndex, int endIndex, String title, String summary})>[
      for (final f in frozenSections)
        (
          startIndex: f.startIndex,
          endIndex: f.endIndex,
          title: f.title,
          summary: f.summary,
        ),
      for (final s in parsed.sections)
        if (frozenSections.isEmpty || s.endIndex >= windowStart) s,
    ];
    merged.sort((a, b) => a.startIndex.compareTo(b.startIndex));

    return LectureSummaryResult(
      overallSummary: parsed.overallSummary,
      latestTopic: parsed.latestTopic,
      latestActivity: parsed.latestActivity,
      sections: merged,
    );
  }

  /// 将结构化总结与小节格式化为美观的 `课堂总结.md`。
  static String toSummaryMarkdown({
    required String courseName,
    required CourseSummaryRecord? summary,
    required List<CourseSectionRecord> sections,
  }) {
    final b = StringBuffer('# $courseName · 课堂实时总结与大纲\n\n');
    if (summary != null) {
      b.writeln('> 更新时间：${summary.updatedAt.toLocal().toString().substring(0, 16)}（已覆盖 ${summary.summarizedSegmentCount} 句）\n');
      if (summary.overallSummary.isNotEmpty) {
        b.writeln('## 课堂整体内容（100字版）\n\n${summary.overallSummary}\n');
      }
      if (summary.latestTopic.isNotEmpty) {
        b.writeln('## 最新在讲的内容\n\n${summary.latestTopic}\n');
      }
      if (summary.latestActivity.isNotEmpty) {
        b.writeln('## 最新在做的事情\n\n${summary.latestActivity}\n');
      }
    }
    if (sections.isNotEmpty) {
      b.writeln('## 课堂小节大纲\n');
      for (var i = 0; i < sections.length; i++) {
        final s = sections[i];
        b.writeln('### ${i + 1}. ${s.title}（第 ${s.startIndex + 1}~${s.endIndex + 1} 句）\n');
        b.writeln('${s.summary}\n');
      }
    }
    return b.toString();
  }

  void dispose() => _client.close();
}
