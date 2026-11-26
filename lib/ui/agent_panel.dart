import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../agent/codex_agent.dart';
import '../data/library_files.dart';
import 'markdown_view.dart';

/// 课程页内置的本机 Codex Agent 侧边面板。
class AgentPanel extends StatefulWidget {
  const AgentPanel({
    super.key,
    required this.agent,
    required this.onClose,
  });

  final CodexAgentController agent;
  final VoidCallback onClose;

  @override
  State<AgentPanel> createState() => _AgentPanelState();
}

class _AgentPanelState extends State<AgentPanel> {
  final _input = TextEditingController();
  final _scroll = ScrollController();

  CodexAgentController get a => widget.agent;

  @override
  void initState() {
    super.initState();
    a.addListener(_scrollToBottom);
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  @override
  void dispose() {
    a.removeListener(_scrollToBottom);
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _submit() {
    final text = _input.text.trim();
    if (text.isEmpty || a.busy) return;
    _input.clear();
    a.send(text);
  }

  Future<void> _previewFile(File file) async {
    String content = '';
    try {
      content = await file.readAsString();
    } catch (e) {
      content = '读取文件失败：$e';
    }
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(p.basename(file.path)),
        content: SizedBox(
          width: 680,
          height: 480,
          child: SingleChildScrollView(
            child: MarkdownView(data: content, fontSize: 14),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: content));
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text('已复制 ${p.basename(file.path)}')),
              );
            },
            child: const Text('复制'),
          ),
          FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('关闭')),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: a,
      builder: (context, _) => Container(
        decoration: BoxDecoration(
          color: cs.surface,
          border: Border(left: BorderSide(color: cs.outlineVariant)),
        ),
        child: Column(
          children: [
            // 顶部标题栏
            Container(
              padding: const EdgeInsets.fromLTRB(14, 10, 6, 10),
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
                border: Border(bottom: BorderSide(color: cs.outlineVariant)),
              ),
              child: Row(
                children: [
                  Icon(Icons.smart_toy_outlined, color: cs.primary, size: 20),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('AI 课堂助教', style: TextStyle(fontWeight: FontWeight.w600)),
                        Text(
                          a.backendSubtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.labelSmall?.copyWith(color: cs.outline),
                        ),
                      ],
                    ),
                  ),
                  if (LibraryFiles.canOpenInExplorer && a.workingDir != null)
                    IconButton(
                      tooltip: '打开课程目录',
                      icon: const Icon(Icons.folder_open_outlined, size: 18),
                      onPressed: () => LibraryFiles.openInExplorer(a.workingDir!),
                    ),
                  IconButton(
                    tooltip: '手动压缩历史上下文',
                    icon: const Icon(Icons.compress, size: 18),
                    onPressed: a.canCompact ? a.compactContextNow : null,
                  ),
                  IconButton(
                    tooltip: '新对话',
                    icon: const Icon(Icons.refresh, size: 18),
                    onPressed: a.busy || a.messages.isEmpty ? null : a.resetConversation,
                  ),
                  IconButton(
                    tooltip: '收起面板',
                    icon: const Icon(Icons.close, size: 18),
                    onPressed: widget.onClose,
                  ),
                ],
              ),
            ),

            // 快捷指令栏
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  _QuickChip(
                    label: '📝 生成课堂总结',
                    enabled: !a.busy,
                    onTap: () => a.send(
                      '请根据上面的课堂笔记，整理一份结构清晰的中文 Markdown 课堂总结（包含：1. 核心主题；2. 知识框架与脉络；3. 关键结论与例子；4. 课后需要复盘的要点）。直接输出总结正文即可。',
                      displayLabel: '生成课堂总结（自动保存为 课堂总结.md）',
                      saveAsFileName: '课堂总结.md',
                    ),
                  ),
                  _QuickChip(
                    label: '📌 作业与考点',
                    enabled: !a.busy,
                    onTap: () => a.send(
                      '请仔细查阅上面的课堂笔记，提取老师提到的所有作业、报告、截止日期、参考页码、考试重点或下周预告；如果笔记里没有提到相关内容请直接说明。',
                      displayLabel: '提取老师布置的作业与考试重点',
                    ),
                  ),
                  _QuickChip(
                    label: '📖 整理术语',
                    enabled: !a.busy,
                    onTap: () => a.send(
                      '请从上面的课堂笔记中提取本节课出现的重要日语专业术语：第一部分按「日语=中文」逐行给出（方便直接粘贴进术语表），第二部分对每个术语给出简明中文解释和课堂语境。',
                      displayLabel: '整理专业术语（自动保存为 术语整理.md）',
                      saveAsFileName: '术语整理.md',
                    ),
                  ),
                  _QuickChip(
                    label: '✍️ 出复习题',
                    enabled: !a.busy,
                    onTap: () => a.send(
                      '请根据上面的课堂笔记，出 5 道检验理解的复习自测题（包含题干、参考答案解析和关键日语表达），直接输出 Markdown 正文即可。',
                      displayLabel: '生成 5 道复习自测题（自动保存为 复习题.md）',
                      saveAsFileName: '复习题.md',
                    ),
                  ),
                ],
              ),
            ),

            // 已生成的课程文档快捷预览
            if (a.courseFiles.isNotEmpty)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
                child: Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text('目录文档：', style: Theme.of(context).textTheme.labelSmall?.copyWith(color: cs.outline)),
                    for (final f in a.courseFiles)
                      ActionChip(
                        visualDensity: VisualDensity.compact,
                        avatar: const Icon(Icons.description_outlined, size: 14),
                        label: Text(p.basename(f.path), style: const TextStyle(fontSize: 12)),
                        onPressed: () => _previewFile(f),
                      ),
                  ],
                ),
              ),

            Divider(height: 1, color: cs.outlineVariant),

            // 对话列表
            Expanded(
              child: a.messages.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(
                          '点上方快捷按钮，或直接向 AI 助教提问。\n\n'
                          '助教会自动读取本课程最新「课堂笔记.md」，'
                          '生成的「课堂总结.md / 术语整理.md / 复习题.md」也会自动保存在同一目录。',
                          textAlign: TextAlign.center,
                          style: Theme.of(context).textTheme.bodySmall?.copyWith(color: cs.outline, height: 1.6),
                        ),
                      ),
                    )
                  : ListView.builder(
                      controller: _scroll,
                      padding: const EdgeInsets.all(12),
                      itemCount: a.messages.length,
                      itemBuilder: (context, i) => _MessageBubble(
                        message: a.messages[i],
                        isLastStreaming: a.busy && i == a.messages.length - 1,
                      ),
                    ),
            ),

            // 运行状态提示条
            if (a.busy && a.statusText != null)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                color: cs.primaryContainer.withValues(alpha: 0.35),
                child: Row(
                  children: [
                    const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        a.statusText!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                  ],
                ),
              ),

            // 底部输入框
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                border: Border(top: BorderSide(color: cs.outlineVariant)),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(
                    child: TextField(
                      controller: _input,
                      enabled: !a.busy,
                      minLines: 1,
                      maxLines: 4,
                      textInputAction: TextInputAction.send,
                      onSubmitted: (_) => _submit(),
                      decoration: const InputDecoration(
                        isDense: true,
                        hintText: '向助教提问，例如：刚才老师讲的价格弹性怎么算？',
                        border: OutlineInputBorder(),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (a.busy)
                    IconButton.filled(
                      tooltip: '停止',
                      style: IconButton.styleFrom(backgroundColor: cs.error),
                      onPressed: a.cancel,
                      icon: const Icon(Icons.stop_rounded),
                    )
                  else
                    IconButton.filled(
                      tooltip: '发送',
                      onPressed: _submit,
                      icon: const Icon(Icons.send_rounded),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _QuickChip extends StatelessWidget {
  const _QuickChip({required this.label, required this.enabled, required this.onTap});

  final String label;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => ActionChip(
        visualDensity: VisualDensity.compact,
        label: Text(label, style: const TextStyle(fontSize: 12)),
        onPressed: enabled ? onTap : null,
      );
}

class _MessageBubble extends StatelessWidget {
  const _MessageBubble({required this.message, required this.isLastStreaming});

  final AgentChatMessage message;
  final bool isLastStreaming;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (message.role == ChatRole.systemNote) {
      return Center(
        child: Container(
          margin: const EdgeInsets.symmetric(vertical: 6),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(
            color: message.isError
                ? cs.errorContainer.withValues(alpha: 0.6)
                : cs.secondaryContainer.withValues(alpha: 0.5),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Text(
            message.text,
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: message.isError ? cs.onErrorContainer : cs.onSecondaryContainer,
                ),
          ),
        ),
      );
    }

    final isUser = message.role == ChatRole.user;
    final bg = isUser
        ? cs.primaryContainer
        : message.isError
            ? cs.errorContainer
            : cs.surfaceContainerHighest.withValues(alpha: 0.55);
    final fg = isUser
        ? cs.onPrimaryContainer
        : message.isError
            ? cs.onErrorContainer
            : cs.onSurface;

    return Align(
      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 400),
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (!isUser && message.toolLogs.isNotEmpty) ...[
              Wrap(
                spacing: 4,
                runSpacing: 4,
                children: [
                  for (final log in message.toolLogs)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: cs.surface.withValues(alpha: 0.75),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(color: cs.outlineVariant),
                      ),
                      child: Text(
                        '🔧 $log',
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(color: cs.primary),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 6),
            ],
            if (message.text.isEmpty && isLastStreaming)
              Text('正在思考并生成回复…', style: TextStyle(color: cs.outline, fontStyle: FontStyle.italic))
            else if (isUser)
              SelectableText(message.text, style: TextStyle(color: fg, height: 1.5))
            else
              MarkdownView(data: message.text, textColor: fg, fontSize: 14),
            if (!isUser && message.text.isNotEmpty && !isLastStreaming)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    if (message.savedFileName != null)
                      Text(
                        '✓ 已保存到 ${message.savedFileName}',
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(color: Colors.green),
                      )
                    else
                      const SizedBox.shrink(),
                    IconButton(
                      tooltip: '复制回复',
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(),
                      icon: Icon(Icons.copy, size: 14, color: cs.outline),
                      onPressed: () {
                        Clipboard.setData(ClipboardData(text: message.text));
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('已复制助教回复')),
                        );
                      },
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}
