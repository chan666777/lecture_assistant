import 'dart:convert';
import 'dart:math' as math;

import '../data/database.dart';

/// 课堂上下文快照（供 Agent 大纲注入与工具按需读取全文）。
class LectureContextSnapshot {
  const LectureContextSnapshot({
    required this.courseName,
    required this.segments,
    this.summary,
    this.sections = const [],
  });

  final String courseName;
  final List<({String time, String ja, String zh})> segments;
  final CourseSummaryRecord? summary;
  final List<CourseSectionRecord> sections;
}

/// 粗略估算文本 Token 数（中日文字符约 1.1 token，ASCII 约 0.28 token）。
int estimateTextTokens(String text) {
  if (text.isEmpty) return 0;
  var cjk = 0;
  var other = 0;
  for (final unit in text.codeUnits) {
    if (unit > 0x2E7F) {
      cjk++;
    } else {
      other++;
    }
  }
  return (cjk * 1.1 + other * 0.28).ceil();
}

/// 估算 OpenAI 消息列表总 Token 数。
int estimateMessagesTokens(List<Map<String, dynamic>> messages) {
  var total = 0;
  for (final m in messages) {
    total += 6; // role / framing overhead
    final content = m['content'];
    if (content is String) total += estimateTextTokens(content);
    final toolCalls = m['tool_calls'];
    if (toolCalls != null) total += estimateTextTokens(jsonEncode(toolCalls));
  }
  return total;
}

/// 格式化 Token 显示（如 `4.2k` 或 `700k`）。
String formatTokens(int tokens) {
  if (tokens >= 1000) {
    final k = tokens / 1000.0;
    return k >= 100 ? '${k.round()}k' : '${k.toStringAsFixed(1)}k';
  }
  return '$tokens';
}

/// 提供给大模型的工具定义（OpenAI function calling 标准格式）。
const List<Map<String, dynamic>> agentToolSchemas = [
  {
    'type': 'function',
    'function': {
      'name': 'get_section_transcript',
      'description': '读取指定编号小节的完整课堂日语原文（1-based 小节编号，对应小节大纲里的序号）。当100字小节总结不足以回答细节问题时调用。',
      'parameters': {
        'type': 'object',
        'properties': {
          'section_number': {
            'type': 'integer',
            'description': '小节编号（从 1 开始，对应大纲里的第几个小节）',
          },
        },
        'required': ['section_number'],
      },
    },
  },
  {
    'type': 'function',
    'function': {
      'name': 'get_sentence_range',
      'description': '按句子编号（1-based）读取某一段连续的课堂日语原文，单次最多读取 100 句。适合还没有分节或需要查看指定区间时调用。',
      'parameters': {
        'type': 'object',
        'properties': {
          'start_sentence': {
            'type': 'integer',
            'description': '起始句子编号（从 1 开始）',
          },
          'end_sentence': {
            'type': 'integer',
            'description': '结束句子编号（含）',
          },
        },
        'required': ['start_sentence', 'end_sentence'],
      },
    },
  },
  {
    'type': 'function',
    'function': {
      'name': 'search_transcript',
      'description': '在整节课中按关键词检索相关句子，返回命中的课堂日语原文及前后各 2 句上下文。适合查找作业、截止日期、某个专业术语或具体例子。',
      'parameters': {
        'type': 'object',
        'properties': {
          'keyword': {
            'type': 'string',
            'description': '要搜索的关键词（日语或中文均可）',
          },
        },
        'required': ['keyword'],
      },
    },
  },
  {
    'type': 'function',
    'function': {
      'name': 'get_latest_transcript',
      'description': '读取老师最近刚刚讲完的若干句课堂日语原文。适合回答“老师刚才说了什么”“现在正在讲什么”。',
      'parameters': {
        'type': 'object',
        'properties': {
          'count': {
            'type': 'integer',
            'description': '要读取的最近句数（默认 30，最多 100）',
          },
        },
      },
    },
  },
];

/// 本地执行 Agent 工具调用，返回 `(返回给模型的工具结果文本, 界面展示的简短操作标签)`。
({String content, String label}) executeAgentTool(
  String name,
  Map<String, dynamic> args,
  LectureContextSnapshot snap,
) {
  String formatSeg(int idx) {
    final seg = snap.segments[idx];
    return '[${idx + 1}][${seg.time}] ${seg.ja}';
  }

  switch (name) {
    case 'get_section_transcript':
      final sectionNum = (args['section_number'] as num?)?.toInt() ?? 1;
      if (snap.sections.isEmpty) {
        return (
          content: '当前课程尚未生成小节划分（共 ${snap.segments.length} 句）。请改用 get_sentence_range 或 get_latest_transcript 读取原文。',
          label: '读取第 $sectionNum 小节（暂无分节）',
        );
      }
      if (sectionNum < 1 || sectionNum > snap.sections.length) {
        return (
          content: '小节编号 $sectionNum 超出范围（当前共有 1~${snap.sections.length} 小节）。',
          label: '读取第 $sectionNum 小节（越界）',
        );
      }
      final sec = snap.sections[sectionNum - 1];
      if (snap.segments.isEmpty) {
        return (content: '当前课程还没有转写句子。', label: '读取第 $sectionNum 小节');
      }
      final start = sec.startIndex.clamp(0, snap.segments.length - 1);
      final end = sec.endIndex.clamp(start, snap.segments.length - 1);
      final b = StringBuffer()
        ..writeln('【第 $sectionNum 小节：${sec.title}（第 ${start + 1}~${end + 1} 句，共 ${end - start + 1} 句）】')
        ..writeln('小节总结：${sec.summary}\n');
      for (var i = start; i <= end; i++) {
        b.writeln(formatSeg(i));
      }
      return (
        content: b.toString(),
        label: '读取第 $sectionNum 小节「${sec.title}」(${end - start + 1}句)',
      );

    case 'get_sentence_range':
      if (snap.segments.isEmpty) {
        return (content: '当前课程还没有转写句子。', label: '读取句子区间');
      }
      final startRaw = (args['start_sentence'] as num?)?.toInt() ?? 1;
      final endRaw = (args['end_sentence'] as num?)?.toInt() ?? (startRaw + 29);
      final start = (startRaw - 1).clamp(0, snap.segments.length - 1);
      final end = math.min((endRaw - 1).clamp(start, snap.segments.length - 1), start + 99);
      final b = StringBuffer()
        ..writeln('【第 ${start + 1}~${end + 1} 句原文（全课共 ${snap.segments.length} 句）】');
      for (var i = start; i <= end; i++) {
        b.writeln(formatSeg(i));
      }
      return (
        content: b.toString(),
        label: '读取第 ${start + 1}~${end + 1} 句原文',
      );

    case 'search_transcript':
      final kw = ((args['keyword'] as String?) ?? '').trim();
      if (kw.isEmpty) {
        return (content: '请提供非空的搜索关键词。', label: '搜索原文');
      }
      if (snap.segments.isEmpty) {
        return (content: '当前课程还没有转写句子。', label: '搜索「$kw」');
      }
      final needle = kw.toLowerCase();
      final matched = <int>{};
      var hitCount = 0;
      for (var i = 0; i < snap.segments.length; i++) {
        final seg = snap.segments[i];
        if (seg.ja.toLowerCase().contains(needle) || seg.zh.toLowerCase().contains(needle)) {
          hitCount++;
          for (var j = math.max(0, i - 2); j <= math.min(snap.segments.length - 1, i + 2); j++) {
            matched.add(j);
          }
          if (matched.length >= 60) break;
        }
      }
      if (matched.isEmpty) {
        return (
          content: '在全课 ${snap.segments.length} 句中未找到包含「$kw」的原文，可以尝试换一个更短的日文或中文关键词。',
          label: '搜索「$kw」(0命中)',
        );
      }
      final sorted = matched.toList()..sort();
      final b = StringBuffer()
        ..writeln('【关键词「$kw」检索结果（命中 $hitCount 处，以下含前后文）】');
      for (var k = 0; k < sorted.length; k++) {
        if (k > 0 && sorted[k] > sorted[k - 1] + 1) b.writeln('---');
        b.writeln(formatSeg(sorted[k]));
      }
      return (
        content: b.toString(),
        label: '搜索「$kw」($hitCount 处命中)',
      );

    case 'get_latest_transcript':
      if (snap.segments.isEmpty) {
        return (content: '当前课程还没有转写句子。', label: '读取最新原文');
      }
      final count = ((args['count'] as num?)?.toInt() ?? 30).clamp(1, 100);
      final start = math.max(0, snap.segments.length - count);
      final b = StringBuffer()
        ..writeln('【最新 ${snap.segments.length - start} 句原文（第 ${start + 1}~${snap.segments.length} 句）】');
      for (var i = start; i < snap.segments.length; i++) {
        b.writeln(formatSeg(i));
      }
      return (
        content: b.toString(),
        label: '读取最新 ${snap.segments.length - start} 句',
      );

    default:
      return (content: '未知工具：$name', label: '未知工具 $name');
  }
}

/// 生成供 Agent 系统提示词使用的精简大纲索引（只放整体总结 + 最新状态 + 全部小节目录）。
String buildAgentOutlinePrompt(LectureContextSnapshot snap) {
  final b = StringBuffer()
    ..writeln('当前课程：《${snap.courseName}》（累计共 ${snap.segments.length} 句转写记录）');

  if (snap.summary != null) {
    final s = snap.summary!;
    if (s.overallSummary.isNotEmpty) {
      b.writeln('\n【课堂整体内容总结】\n${s.overallSummary}');
    }
    if (s.latestTopic.isNotEmpty) {
      b.writeln('\n【最新在讲的内容】\n${s.latestTopic}');
    }
    if (s.latestActivity.isNotEmpty) {
      b.writeln('\n【最新在做的事情】\n${s.latestActivity}');
    }
  }

  if (snap.sections.isNotEmpty) {
    b.writeln('\n【课堂小节目录（共 ${snap.sections.length} 节，可用 get_section_transcript(section_number) 调取任意小节完整原文）】');
    for (var i = 0; i < snap.sections.length; i++) {
      final sec = snap.sections[i];
      b.writeln('${i + 1}. ${sec.title}（第 ${sec.startIndex + 1}~${sec.endIndex + 1} 句）：${sec.summary}');
    }
  } else if (snap.segments.isNotEmpty) {
    b.writeln('\n（当前尚未划分小节，可用 get_latest_transcript / get_sentence_range / search_transcript 按需调取原文。）');
  } else {
    b.writeln('\n（当前课程尚无转写记录。）');
  }

  return b.toString();
}
