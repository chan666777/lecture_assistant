import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../core/app_logger.dart';
import '../core/app_settings.dart';
import 'agent_tools.dart';

export 'agent_tools.dart' show LectureContextSnapshot, estimateMessagesTokens, estimateTextTokens, formatTokens;

/// 解析后的一条 Codex JSONL 事件。
sealed class CodexEvent {
  const CodexEvent();
}

class CodexThreadStarted extends CodexEvent {
  const CodexThreadStarted(this.threadId);
  final String threadId;
}

class CodexStatus extends CodexEvent {
  const CodexStatus(this.text);
  final String text;
}

class CodexAssistantMessage extends CodexEvent {
  const CodexAssistantMessage(this.text, {this.isDelta = false});
  final String text;
  final bool isDelta;
}

class CodexErrorEvent extends CodexEvent {
  const CodexErrorEvent(this.message);
  final String message;
}

class CodexTurnCompleted extends CodexEvent {
  const CodexTurnCompleted();
}

/// 解析 `codex exec --json` stdout 的单行输出；非 JSON 行返回 null。
CodexEvent? parseCodexJsonLine(String rawLine) {
  final line = rawLine.trim();
  if (!line.startsWith('{')) return null;
  final dynamic decoded;
  try {
    decoded = jsonDecode(line);
  } catch (_) {
    return null;
  }
  if (decoded is! Map<String, dynamic>) return null;

  final type = decoded['type'] as String? ?? '';
  switch (type) {
    case 'thread.started':
      final tid = decoded['thread_id'] as String?;
      if (tid != null && tid.isNotEmpty) return CodexThreadStarted(tid);
      return null;

    case 'turn.started':
      return const CodexStatus('Codex 正在分析课堂笔记并生成回复…');

    case 'turn.completed':
      return const CodexTurnCompleted();

    case 'turn.failed':
      final err = decoded['error'];
      final msg = err is Map ? (err['message'] as String? ?? '$err') : '$err';
      return CodexErrorEvent(_simplifyError(msg));

    case 'error':
      final msg = decoded['message'] as String? ?? line;
      return CodexErrorEvent(_simplifyError(msg));

    case 'item.started':
    case 'item.updated':
    case 'item.completed':
      final item = decoded['item'];
      if (item is! Map) return null;
      final itemType = item['type'] as String? ?? '';
      if (itemType == 'agent_message') {
        final text = (item['text'] as String?) ?? '';
        if (text.isNotEmpty) {
          return CodexAssistantMessage(text, isDelta: type == 'item.updated');
        }
      } else if (itemType == 'reasoning') {
        final text = (item['text'] as String?) ?? '';
        if (text.isNotEmpty) {
          final firstLine = text.split('\n').first.trim();
          return CodexStatus('思考：${firstLine.length > 48 ? '${firstLine.substring(0, 48)}…' : firstLine}');
        }
      } else if (itemType == 'command_execution') {
        final cmd = (item['command'] as String?) ?? '';
        if (cmd.isNotEmpty) {
          final short = cmd.length > 50 ? '${cmd.substring(0, 50)}…' : cmd;
          return CodexStatus(type == 'item.completed' ? '已完成：$short' : '正在执行：$short');
        }
      } else if (itemType == 'file_change') {
        return const CodexStatus('正在更新课程目录中的文档…');
      } else if (itemType == 'error') {
        final msg = (item['message'] as String?) ?? '';
        if (msg.isNotEmpty && !msg.contains('Model metadata')) {
          return CodexErrorEvent(_simplifyError(msg));
        }
      }
      return null;
  }
  return null;
}

String _simplifyError(String raw) {
  try {
    final j = jsonDecode(raw);
    if (j is Map && j['error'] is Map && j['error']['message'] is String) {
      return j['error']['message'] as String;
    }
  } catch (_) {}
  return raw.length > 300 ? '${raw.substring(0, 300)}…' : raw;
}

/// 供 Codex CLI 模式（无 function calling 时）使用的预算截断上下文构造器。
String buildBudgetedLectureContext(
  LectureContextSnapshot snap, {
  required String query,
  int maxChars = 12000,
}) {
  final headerStr = '${buildAgentOutlinePrompt(snap)}\n\n';
  if (snap.segments.isEmpty) return headerStr.trim();

  String formatSeg(int idx) {
    final seg = snap.segments[idx];
    return '[${idx + 1}][${seg.time}] ${seg.ja}';
  }

  final remainingBudget = math.max(2000, maxChars - headerStr.length);
  var totalSegChars = 0;
  for (var i = 0; i < snap.segments.length; i++) {
    totalSegChars += formatSeg(i).length + 1;
  }
  if (totalSegChars <= remainingBudget) {
    final out = StringBuffer(headerStr)..writeln('【完整课堂记录（共 ${snap.segments.length} 句）】');
    for (var i = 0; i < snap.segments.length; i++) {
      out.writeln(formatSeg(i));
    }
    return out.toString();
  }

  final out = StringBuffer(headerStr);
  final selectedIndices = <int>{};
  final tokens = _extractSearchTokens(query);
  if (tokens.isNotEmpty) {
    final scored = <({int idx, int score})>[];
    for (var i = 0; i < snap.segments.length; i++) {
      final seg = snap.segments[i];
      final hay = '${seg.ja} ${seg.zh}'.toLowerCase();
      var score = 0;
      for (final tok in tokens) {
        if (hay.contains(tok)) score += tok.length >= 2 ? 2 : 1;
      }
      if (score > 0) scored.add((idx: i, score: score));
    }
    scored.sort((a, b) => b.score.compareTo(a.score));

    final retrievalBudget = (remainingBudget * 0.55).round();
    var used = 0;
    for (final hit in scored.take(24)) {
      for (var j = math.max(0, hit.idx - 1); j <= math.min(snap.segments.length - 1, hit.idx + 1); j++) {
        if (selectedIndices.contains(j)) continue;
        final line = formatSeg(j);
        if (used + line.length + 1 > retrievalBudget) break;
        selectedIndices.add(j);
        used += line.length + 1;
      }
      if (used >= retrievalBudget) break;
    }
    if (selectedIndices.isNotEmpty) {
      final sorted = selectedIndices.toList()..sort();
      out.writeln('【与你提问最相关的课堂原文片段】');
      for (final idx in sorted) {
        out.writeln(formatSeg(idx));
      }
      out.writeln();
    }
  }

  final tailBudget = math.max(1200, maxChars - out.length - 80);
  final tailLines = <String>[];
  var tailUsed = 0;
  for (var i = snap.segments.length - 1; i >= 0; i--) {
    if (selectedIndices.contains(i)) continue;
    final line = formatSeg(i);
    if (tailUsed + line.length + 1 > tailBudget) break;
    tailLines.add(line);
    tailUsed += line.length + 1;
  }
  if (tailLines.isNotEmpty) {
    out.writeln('【最新课堂原文（共 ${snap.segments.length} 句）】');
    for (final line in tailLines.reversed) {
      out.writeln(line);
    }
  }
  final s = out.toString();
  return s.length <= maxChars ? s : s.substring(0, maxChars);
}

Set<String> _extractSearchTokens(String query) {
  final tokens = <String>{};
  final cleaned = query.toLowerCase().trim();
  for (final m in RegExp(r'[a-z0-9]{2,}').allMatches(cleaned)) {
    tokens.add(m.group(0)!);
  }
  const stop = {'什么', '怎么', '请问', '刚才', '老师', '总结', '一下', '帮我', '关于', '这个', '那个', '内容', '课堂', '笔记'};
  for (final m in RegExp(r'[\u3040-\u30ff\u3400-\u9fff]{2,}').allMatches(cleaned)) {
    final run = m.group(0)!;
    if (run.length <= 4 && !stop.contains(run)) tokens.add(run);
    for (var i = 0; i + 2 <= run.length; i++) {
      final bi = run.substring(i, i + 2);
      if (!stop.contains(bi)) tokens.add(bi);
    }
  }
  return tokens;
}

enum ChatRole { user, assistant, systemNote }

class AgentChatMessage {
  AgentChatMessage({
    required this.role,
    required this.text,
    required this.createdAt,
    this.reasoning = '',
    this.isError = false,
    this.savedFileName,
    List<String>? toolLogs,
  }) : toolLogs = toolLogs ?? [];

  final ChatRole role;
  String text;
  String reasoning;
  final DateTime createdAt;
  bool isError;
  String? savedFileName;

  /// 本条回复中 Agent 自主调用过的工具记录（例如「读取第 2 小节全文」）。
  final List<String> toolLogs;
}

/// 绑定到某一门课程的 AI 课堂助教控制器：
/// - 支持 Function Calling 工具（按需调取任意小节全文、句号范围、关键词检索、最新原文）；
/// - 自动监控上下文 Token，达到阈值（默认 700k，可在设置中调整）时自动总结压缩历史上下文。
class CodexAgentController extends ChangeNotifier {
  CodexAgentController({
    required this.settings,
    required this.courseName,
    required this.ensureNotesSynced,
    required this.readContextSnapshot,
  });

  final AppSettings settings;
  final String courseName;
  final Future<String?> Function() ensureNotesSynced;
  final LectureContextSnapshot Function() readContextSnapshot;

  static const _maxToolRounds = 6;

  static bool get isCodexSupported =>
      !kIsWeb && (Platform.isWindows || Platform.isMacOS || Platform.isLinux);

  static bool get isSupported => isCodexSupported;

  final List<AgentChatMessage> messages = [];
  List<File> courseFiles = const [];
  String? threadId;
  bool busy = false;
  String? statusText;
  String? workingDir;

  /// 最近一次服务端返回的 prompt_tokens（若模型不返回则回退为本地估算）
  int? _reportedPromptTokens;

  Process? _process;
  http.Client? _httpClient;
  bool _cancelled = false;

  /// 完整 OpenAI 消息历史（含 assistant tool_calls 与 tool 结果），超过阈值时自动压缩
  final List<Map<String, dynamic>> _apiHistory = [];
  bool _disposed = false;

  AgentBackend get activeBackend =>
      settings.agentBackend == AgentBackend.localCodex && isCodexSupported
          ? AgentBackend.localCodex
          : AgentBackend.llmApi;

  /// 当前上下文估算 Token 数（系统大纲 + 历史消息）。
  int get currentContextTokens {
    final est = estimateTextTokens(_buildApiSystemPrompt(readContextSnapshot())) +
        estimateMessagesTokens(_apiHistory);
    final reported = _reportedPromptTokens;
    if (reported != null && reported > est) return reported;
    return est;
  }

  int get compactThresholdTokens => settings.agentCompactThresholdK * 1000;

  bool get canCompact => !busy && _apiHistory.length >= 2 && settings.llmConfigured;

  String get backendSubtitle {
    if (activeBackend == AgentBackend.localCodex) {
      return '本机 Codex · 阈值 ${settings.agentCompactThresholdK}k';
    }
    if (!settings.llmConfigured) {
      return '未配置大模型 API（请在设置里填写 Key）';
    }
    return '${settings.effectiveAgentModel} · ${settings.agentThinkingLevel.label} · ${formatTokens(currentContextTokens)}/${settings.agentCompactThresholdK}k';
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  static Future<String?> detectVersion({String executable = 'codex'}) async {
    if (!isCodexSupported) return null;
    try {
      final res = await Process.run(
        executable.trim().isEmpty ? 'codex' : executable.trim(),
        ['--version'],
        runInShell: true,
      ).timeout(const Duration(seconds: 6));
      if (res.exitCode == 0) return (res.stdout as String).trim();
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<void> refreshFiles([String? dirPath]) async {
    final dir = dirPath ?? workingDir;
    if (dir == null || dir.isEmpty) return;
    try {
      final d = Directory(dir);
      if (!await d.exists()) return;
      final files = d
          .listSync()
          .whereType<File>()
          .where((f) => f.path.toLowerCase().endsWith('.md'))
          .toList()
        ..sort((a, b) => p.basename(a.path).compareTo(p.basename(b.path)));
      courseFiles = files;
      _notify();
    } catch (_) {}
  }

  Future<File?> saveMarkdownFile(String fileName, String content) async {
    final dir = workingDir ?? await ensureNotesSynced();
    if (dir == null || dir.isEmpty) return null;
    workingDir = dir;
    await Directory(dir).create(recursive: true);
    final file = File(p.join(dir, fileName));
    await file.writeAsString(content);
    await refreshFiles(dir);
    AppLogger.log('AGENT', '已保存文档：${file.path}');
    return file;
  }

  void resetConversation() {
    if (busy) return;
    threadId = null;
    _reportedPromptTokens = null;
    _apiHistory.clear();
    messages.clear();
    statusText = null;
    _notify();
  }

  Future<void> cancel() async {
    _cancelled = true;
    final proc = _process;
    _process = null;
    if (proc != null) proc.kill();
    _httpClient?.close();
    _httpClient = null;
    AppLogger.log('AGENT', '用户手动终止了助教生成');
    busy = false;
    statusText = null;
    _notify();
  }

  Uri get _llmEndpoint {
    var base = settings.llmBaseUrl;
    while (base.endsWith('/')) {
      base = base.substring(0, base.length - 1);
    }
    return Uri.parse('$base/chat/completions');
  }

  /// 手动立即压缩历史对话上下文。
  Future<void> compactContextNow() async {
    if (busy || _apiHistory.length < 2 || !settings.llmConfigured) return;
    busy = true;
    _cancelled = false;
    try {
      await _compactHistory(reason: '手动触发');
    } catch (e) {
      messages.add(AgentChatMessage(
        role: ChatRole.systemNote,
        text: '压缩上下文失败：${e.toString().replaceFirst('Exception: ', '')}',
        createdAt: DateTime.now(),
        isError: true,
      ));
    } finally {
      _httpClient?.close();
      _httpClient = null;
      busy = false;
      statusText = null;
      _notify();
    }
  }

  /// 执行上下文自动/手动总结压缩：将早期对话与工具输出提炼为结构化记忆摘要，释放 Token。
  Future<void> _compactHistory({required String reason}) async {
    if (_apiHistory.length < 2) return;
    final beforeTokens = currentContextTokens;
    statusText = '上下文达到 ${formatTokens(beforeTokens)}（$reason），正在自动总结压缩历史对话…';
    _notify();
    AppLogger.log('AGENT', '开始压缩上下文：before=$beforeTokens tokens, reason=$reason');

    // 把旧历史序列化为可读文本（避免发太大给压缩模型本身，单次最多取最后 60,000 字）
    final rawBuf = StringBuffer();
    for (final m in _apiHistory) {
      final role = m['role'] as String? ?? '';
      final content = (m['content'] as String?) ?? '';
      if (role == 'tool') {
        final trimmed = content.length > 800 ? '${content.substring(0, 800)}…(工具输出已省略)' : content;
        rawBuf.writeln('[工具返回] $trimmed');
      } else if (content.isNotEmpty) {
        rawBuf.writeln('[$role] $content');
      }
    }
    var transcript = rawBuf.toString();
    if (transcript.length > 60000) {
      transcript = '…（更早对话已省略）\n${transcript.substring(transcript.length - 60000)}';
    }

    final client = http.Client();
    _httpClient = client;
    final resp = await client
        .post(
          _llmEndpoint,
          headers: {
            'Authorization': 'Bearer ${settings.llmKey}',
            'Content-Type': 'application/json; charset=utf-8',
          },
          body: jsonEncode({
            'model': settings.llmModel,
            'temperature': 0.2,
            'messages': [
              {
                'role': 'system',
                'content': '你是对话上下文压缩器。请把下面学生与课堂助教的历史对话提炼成精简但信息无损的简体中文工作记忆（控制在 600~1200 字以内）：\n'
                    '1. 学生关心的问题、背景与偏好；\n'
                    '2. 已经查证过的关键课堂结论、作业/考点、重要日语术语和涉及的小节编号；\n'
                    '3. 尚未完成或待跟进的事项。\n'
                    '只输出压缩后的记忆正文，不要客套。',
              },
              {'role': 'user', 'content': transcript},
            ],
          }),
        )
        .timeout(const Duration(seconds: 60));

    if (resp.statusCode != 200) {
      throw Exception('压缩请求返回 ${resp.statusCode}');
    }
    final j = jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>;
    final compacted = ((j['choices']?[0]?['message']?['content'] as String?) ?? '').trim();
    if (compacted.isEmpty) throw Exception('模型未返回压缩摘要');

    _apiHistory
      ..clear()
      ..add({
        'role': 'user',
        'content': '以下是我们此前关于课程《$courseName》的历史对话压缩摘要，请记住这些上下文继续后续对话：\n\n$compacted',
      })
      ..add({
        'role': 'assistant',
        'content': '好的，我已掌握此前对话的压缩记忆，可以继续为你解答本课程问题，需要细节时我会调用工具读取对应小节原文。',
      });
    _reportedPromptTokens = null;

    final afterTokens = currentContextTokens;
    AppLogger.log('AGENT', '上下文压缩完成：$beforeTokens → $afterTokens tokens');
    messages.add(AgentChatMessage(
      role: ChatRole.systemNote,
      text: '✨ 已自动压缩历史上下文（$reason）：${formatTokens(beforeTokens)} → ${formatTokens(afterTokens)} tokens',
      createdAt: DateTime.now(),
    ));
    _notify();
  }

  Future<void> send(
    String userPrompt, {
    String? displayLabel,
    String? saveAsFileName,
  }) async {
    final prompt = userPrompt.trim();
    if (prompt.isEmpty || busy) return;

    busy = true;
    _cancelled = false;
    statusText = '正在同步课堂大纲…';
    messages.add(AgentChatMessage(
      role: ChatRole.user,
      text: displayLabel ?? prompt,
      createdAt: DateTime.now(),
    ));
    final reply = AgentChatMessage(
      role: ChatRole.assistant,
      text: '',
      createdAt: DateTime.now(),
    );
    messages.add(reply);
    _notify();

    try {
      final dir = await ensureNotesSynced();
      if (dir != null && dir.isNotEmpty) {
        workingDir = dir;
        await Directory(dir).create(recursive: true);
      }

      final snapshot = readContextSnapshot();

      if (activeBackend == AgentBackend.localCodex) {
        final ctx = buildBudgetedLectureContext(snapshot, query: prompt, maxChars: 12000);
        await _runViaCodex(prompt, ctx, reply);
      } else {
        // 发送前检查上下文是否已达用户设定的阈值（默认 700k tokens），达到则先自动总结压缩！
        if (_apiHistory.length >= 2 && currentContextTokens >= compactThresholdTokens) {
          await _compactHistory(reason: '超过 ${settings.agentCompactThresholdK}k 阈值');
        }
        await _runViaLlmApiWithTools(prompt, snapshot, reply);
      }

      if (!reply.isError &&
          reply.text.trim().isNotEmpty &&
          saveAsFileName != null &&
          saveAsFileName.isNotEmpty) {
        final saved = await saveMarkdownFile(saveAsFileName, reply.text.trim());
        if (saved != null) reply.savedFileName = saveAsFileName;
      }

      await refreshFiles(workingDir);
    } catch (e) {
      if (!_cancelled) {
        reply.isError = true;
        reply.text = e.toString().replaceFirst('Exception: ', '');
        AppLogger.log('AGENT', '失败：${reply.text}');
      }
    } finally {
      _process = null;
      _httpClient?.close();
      _httpClient = null;
      busy = false;
      statusText = null;
      _notify();
    }
  }

  // ---------------------------------------------------------------- 大模型 API + Tool Calling 循环
  Future<void> _runViaLlmApiWithTools(
    String prompt,
    LectureContextSnapshot snapshot,
    AgentChatMessage reply,
  ) async {
    if (!settings.llmConfigured) {
      throw Exception('请先在右上角「设置 → 翻译模型」里填写 DeepSeek 或其他大模型的 API Key');
    }

    // 把用户本轮消息先加入历史副本，成功后正式落入 _apiHistory
    final turnMessages = <Map<String, dynamic>>[
      {'role': 'user', 'content': prompt},
    ];

    final systemPrompt = _buildApiSystemPrompt(snapshot);

    for (var round = 0; round < _maxToolRounds; round++) {
      if (_disposed || _cancelled) break;

      final requestMessages = <Map<String, dynamic>>[
        {'role': 'system', 'content': systemPrompt},
        ..._apiHistory,
        ...turnMessages,
      ];

      // 轮次进行中若因为拉取了大量小节原文瞬间撞线，提前压缩旧历史
      if (_apiHistory.length >= 2 &&
          estimateMessagesTokens(requestMessages) >= compactThresholdTokens) {
        await _compactHistory(reason: '工具调用后超过 ${settings.agentCompactThresholdK}k 阈值');
      }

      statusText = round == 0
          ? '正在连接 ${settings.effectiveAgentModel}（${settings.agentThinkingLevel.label}）…'
          : '正在结合原文深度分析…';
      _notify();

      final stepResult = await _callLlmStep(
        messages: [
          {'role': 'system', 'content': systemPrompt},
          ..._apiHistory,
          ...turnMessages,
        ],
        allowTools: round < _maxToolRounds - 1,
        onTextDelta: (delta) {
          reply.text += delta;
          statusText = null;
          _notify();
        },
        onReasoningDelta: (delta) {
          reply.reasoning += delta;
          if (reply.text.isEmpty) {
            statusText = '正在深度思考（${reply.reasoning.length} 字）…';
          }
          _notify();
        },
      );

      if (stepResult.promptTokens != null) {
        _reportedPromptTokens = stepResult.promptTokens;
      }

      if (_disposed || _cancelled) break;

      // 若模型请求调用工具，则在本地执行所有工具并进入下一轮
      if (stepResult.toolCalls.isNotEmpty) {
        turnMessages.add({
          'role': 'assistant',
          if (stepResult.text.isNotEmpty) 'content': stepResult.text,
          // DeepSeek 等思考模型要求在同轮多步 tool_calls 中回传 reasoning_content
          if (stepResult.reasoning.isNotEmpty) 'reasoning_content': stepResult.reasoning,
          'tool_calls': [
            for (final tc in stepResult.toolCalls)
              {
                'id': tc.id,
                'type': 'function',
                'function': {'name': tc.name, 'arguments': tc.arguments},
              },
          ],
        });

        for (final tc in stepResult.toolCalls) {
          Map<String, dynamic> parsedArgs = const {};
          try {
            final d = jsonDecode(tc.arguments);
            if (d is Map<String, dynamic>) parsedArgs = d;
          } catch (_) {}

          final exec = executeAgentTool(tc.name, parsedArgs, snapshot);
          statusText = '🔧 正在${exec.label}…';
          reply.toolLogs.add(exec.label);
          AppLogger.log('AGENT', '工具调用：${tc.name}(${tc.arguments}) → ${exec.content.length}字');
          _notify();

          turnMessages.add({
            'role': 'tool',
            'tool_call_id': tc.id,
            'content': exec.content,
          });
        }
        continue;
      }

      // 最终回复完成，把本轮消息落入 _apiHistory（跨轮对话去掉 reasoning_content 以符合 DeepSeek 规范并省 Token）
      if (stepResult.text.trim().isNotEmpty) {
        turnMessages.add({'role': 'assistant', 'content': stepResult.text.trim()});
        for (final m in turnMessages) {
          final cleaned = Map<String, dynamic>.from(m)..remove('reasoning_content');
          _apiHistory.add(cleaned);
        }
        // 回复完成后再次检查是否达到压缩阈值，方便下一轮轻装上阵
        if (_apiHistory.length >= 2 && currentContextTokens >= compactThresholdTokens) {
          await _compactHistory(reason: '超过 ${settings.agentCompactThresholdK}k 阈值');
        }
        return;
      }

      throw Exception('模型未返回任何内容');
    }
  }

  static bool _isStrictReasoningModel(String model) {
    final m = model.toLowerCase();
    return m.contains('reasoner') ||
        m.startsWith('o1') ||
        m.startsWith('o3') ||
        m.startsWith('o4') ||
        m.startsWith('gpt-5');
  }

  Map<String, dynamic> _buildLlmRequestBody({
    required List<Map<String, dynamic>> messages,
    required bool allowTools,
    required bool includeThinkingParams,
  }) {
    final model = settings.effectiveAgentModel;
    final base = settings.llmBaseUrl.toLowerCase();
    final level = settings.agentThinkingLevel;
    final strictReasoning = _isStrictReasoningModel(model);

    final body = <String, dynamic>{
      'model': model,
      'stream': true,
      if (!strictReasoning) 'temperature': 0.3,
      'messages': messages,
      if (allowTools) ...{
        'tools': agentToolSchemas,
        'tool_choice': 'auto',
      },
    };

    if (includeThinkingParams && level.enabled) {
      if (base.contains('deepseek')) {
        // deepseek-reasoner 原生开启思考；若用户手动指定 deepseek-chat 但开启思考，传 thinking 开关
        if (!model.toLowerCase().contains('reasoner')) {
          body['thinking'] = {'type': 'enabled'};
        }
      } else if (base.contains('dashscope')) {
        body['enable_thinking'] = true;
        body['thinking_budget'] = switch (level) {
          AgentThinkingLevel.high => 16384,
          AgentThinkingLevel.medium => 8192,
          AgentThinkingLevel.low => 2048,
          AgentThinkingLevel.off => 0,
        };
      } else if (strictReasoning ||
          base.contains('generativelanguage.googleapis.com') ||
          base.contains('openrouter') ||
          model.toLowerCase().contains('gemini-2.5') ||
          model.toLowerCase().contains('gemini-3') ||
          model.toLowerCase().contains('claude')) {
        body['reasoning_effort'] = level.name;
      }
    }

    return body;
  }

  Future<({String text, String reasoning, List<_AccumulatedToolCall> toolCalls, int? promptTokens})>
      _callLlmStep({
    required List<Map<String, dynamic>> messages,
    required bool allowTools,
    required void Function(String delta) onTextDelta,
    required void Function(String delta) onReasoningDelta,
    bool includeThinkingParams = true,
  }) async {
    final client = http.Client();
    _httpClient = client;

    final body = _buildLlmRequestBody(
      messages: messages,
      allowTools: allowTools,
      includeThinkingParams: includeThinkingParams,
    );

    final req = http.Request('POST', _llmEndpoint)
      ..headers.addAll({
        'Authorization': 'Bearer ${settings.llmKey}',
        'Content-Type': 'application/json; charset=utf-8',
      })
      ..body = jsonEncode(body);

    final resp = await client.send(req).timeout(const Duration(seconds: 60));
    if (resp.statusCode != 200) {
      final errBody = await resp.stream.bytesToString();
      // 若第三方兼容接口不支持 reasoning_effort / thinking 等扩展字段而返回 400，自动降级重试一次
      final hasThinkingExtras = body.containsKey('reasoning_effort') ||
          body.containsKey('thinking') ||
          body.containsKey('enable_thinking');
      if (resp.statusCode == 400 && includeThinkingParams && hasThinkingExtras) {
        AppLogger.log('AGENT', '接口不支持思考扩展参数(400)，自动去掉扩展参数重试');
        client.close();
        return _callLlmStep(
          messages: messages,
          allowTools: allowTools,
          onTextDelta: onTextDelta,
          onReasoningDelta: onReasoningDelta,
          includeThinkingParams: false,
        );
      }
      throw Exception('大模型接口返回 ${resp.statusCode}：'
          '${errBody.length > 260 ? errBody.substring(0, 260) : errBody}');
    }

    final textBuf = StringBuffer();
    final reasoningBuf = StringBuffer();
    final toolCallsByIndex = <int, _AccumulatedToolCall>{};
    int? promptTokens;

    final lines = resp.stream
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .timeout(const Duration(seconds: 90));

    await for (final line in lines) {
      if (_disposed || _cancelled) break;
      if (!line.startsWith('data:')) continue;
      final data = line.substring(5).trim();
      if (data.isEmpty) continue;
      if (data == '[DONE]') break;
      final j = jsonDecode(data);
      if (j is! Map) continue;
      if (j['error'] != null) throw Exception('接口错误：${j['error']}');

      final usage = j['usage'];
      if (usage is Map && usage['prompt_tokens'] is num) {
        promptTokens = (usage['prompt_tokens'] as num).toInt();
      }

      final choices = j['choices'];
      if (choices is! List || choices.isEmpty) continue;
      final delta = choices.first['delta'];
      if (delta is! Map) continue;

      final reasoning = delta['reasoning_content'] ?? delta['reasoning'];
      if (reasoning is String && reasoning.isNotEmpty) {
        reasoningBuf.write(reasoning);
        onReasoningDelta(reasoning);
      }

      final content = delta['content'];
      if (content is String && content.isNotEmpty) {
        textBuf.write(content);
        onTextDelta(content);
      }

      final tcDeltas = delta['tool_calls'];
      if (tcDeltas is List) {
        for (final item in tcDeltas) {
          if (item is! Map) continue;
          final idx = (item['index'] as num?)?.toInt() ?? 0;
          final acc = toolCallsByIndex.putIfAbsent(idx, () => _AccumulatedToolCall('call_$idx'));
          final id = item['id'] as String?;
          if (id != null && id.isNotEmpty) acc.id = id;
          final fn = item['function'];
          if (fn is Map) {
            final name = fn['name'] as String?;
            if (name != null && name.isNotEmpty) acc.name += name;
            final args = fn['arguments'] as String?;
            if (args != null && args.isNotEmpty) acc.arguments += args;
          }
        }
      }
    }

    final sortedKeys = toolCallsByIndex.keys.toList()..sort();
    final calls = [
      for (final k in sortedKeys)
        if (toolCallsByIndex[k]!.name.isNotEmpty) toolCallsByIndex[k]!,
    ];

    return (
      text: textBuf.toString(),
      reasoning: reasoningBuf.toString(),
      toolCalls: calls,
      promptTokens: promptTokens,
    );
  }

  // ---------------------------------------------------------------- 本机 Codex CLI
  Future<void> _runViaCodex(
    String prompt,
    String budgetedContext,
    AgentChatMessage reply,
  ) async {
    final fullPrompt = '$_baseRolePrompt\n\n$budgetedContext\n\n【用户请求】\n$prompt';
    final exe = settings.codexExecutable.isEmpty ? 'codex' : settings.codexExecutable;
    final model = settings.codexModel;
    final args = <String>[
      'exec',
      '--json',
      '--skip-git-repo-check',
      '--ephemeral',
      if (settings.codexIgnoreUserConfig) '--ignore-user-config',
      if (model.isNotEmpty) ...['-m', model],
      '-s',
      'read-only',
      '-',
    ];

    statusText = '正在请求本机 Codex…';
    _notify();
    AppLogger.log('CODEX', '执行：$exe (context=${budgetedContext.length}字)');

    final proc = await Process.start(
      exe,
      args,
      workingDirectory: workingDir,
      runInShell: true,
    );
    _process = proc;

    proc.stdin.add(utf8.encode(fullPrompt));
    await proc.stdin.flush();
    await proc.stdin.close();

    final stderrTail = <String>[];
    final errSub = proc.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen((line) {
      if (line.trim().isNotEmpty) {
        stderrTail.add(line);
        if (stderrTail.length > 8) stderrTail.removeAt(0);
      }
    });

    String? lastError;
    final outLines = proc.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter());

    await for (final line in outLines) {
      if (_disposed || _cancelled) break;
      final ev = parseCodexJsonLine(line);
      if (ev == null) continue;
      switch (ev) {
        case CodexThreadStarted(:final threadId):
          this.threadId = threadId;
        case CodexStatus(:final text):
          statusText = text;
        case CodexAssistantMessage(:final text, :final isDelta):
          if (isDelta) {
            reply.text = text;
          } else {
            reply.text = reply.text.isEmpty ? text : '${reply.text}\n\n$text';
          }
        case CodexErrorEvent(:final message):
          lastError = message;
        case CodexTurnCompleted():
          statusText = null;
      }
      _notify();
    }

    final code = await proc.exitCode;
    await errSub.cancel();
    _process = null;

    if (!_cancelled && reply.text.trim().isEmpty) {
      throw Exception(lastError ??
          (code != 0
              ? 'Codex 退出码 $code${stderrTail.isNotEmpty ? '\n${stderrTail.last}' : ''}'
              : 'Codex 未返回回复内容。'));
    } else if (lastError != null && code != 0) {
      reply.text = '${reply.text}\n\n⚠ $lastError';
    }
  }

  String get _baseRolePrompt => '''
你是「课堂同传助手」内置的中国留学生日语课程助教，当前课程为《$courseName》。
要求：
1. 始终使用清晰、结构化的简体中文 Markdown 回复（善用标题、列表、加粗、表格），保留关键日语原词和专业术语。
2. 课堂原文来自语音识别（ASR），可能存在少量日语同音错字或口语省略，请结合前后文准确理解后再整理。
''';

  String _buildApiSystemPrompt(LectureContextSnapshot snap) => '''
$_baseRolePrompt
3. 下方仅提供本课程的「整体总结」「最新在讲/在做」以及「全部小节目录（每节≤100字总结）」。
4. **你可以主动调用以下工具按需调取原文**（不要猜测细节，也不要让用户手动粘贴）：
   - `get_section_transcript(section_number)`：调取指定编号小节的完整日语原文；
   - `search_transcript(keyword)`：全课按关键词检索（如查作业、截止日期、公式、特定概念）；
   - `get_latest_transcript(count)`：调取老师刚刚讲完的最新若干句；
   - `get_sentence_range(start_sentence, end_sentence)`：调取指定起止编号的句子原文。

${buildAgentOutlinePrompt(snap)}
''';

  @override
  void dispose() {
    _disposed = true;
    _process?.kill();
    _process = null;
    _httpClient?.close();
    _httpClient = null;
    super.dispose();
  }
}

class _AccumulatedToolCall {
  _AccumulatedToolCall(this.id);
  String id;
  String name = '';
  String arguments = '';
}
