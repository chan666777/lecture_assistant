import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../agent/codex_agent.dart';
import '../audio/system_audio.dart';
import '../core/app_settings.dart';
import '../core/session_controller.dart';
import '../data/database.dart';
import '../data/library_files.dart';
import '../main.dart' show jaTextStyle, zhTextStyle;
import 'agent_panel.dart';
import 'markdown_view.dart';
import 'settings_page.dart';

enum ViewMode { both, ja, zh, outline }

/// 进入某门课程后的听课工作区：
/// - 实时转写 + 批量修复式翻译（支持随时手动提前翻译）
/// - 自动每 5 分钟 & 手动实时总结 + 自动分小节（小标题 + ≤100字总结，点击定位）
/// - 内置防爆上下文 AI 助教（Markdown 渲染）
class CoursePage extends StatefulWidget {
  const CoursePage({
    super.key,
    required this.settings,
    required this.course,
    this.db,
    this.controller,
  });

  final AppSettings settings;
  final CourseRecord course;
  final LectureDatabase? db;
  final SessionController? controller;

  @override
  State<CoursePage> createState() => _CoursePageState();
}

class _CoursePageState extends State<CoursePage> {
  late final SessionController c = widget.controller ??
      SessionController(widget.settings, course: widget.course, db: widget.db);
  late final CodexAgentController _agent = CodexAgentController(
    settings: widget.settings,
    courseName: widget.course.name,
    ensureNotesSynced: _ensureNotesForAgent,
    readContextSnapshot: () => LectureContextSnapshot(
      courseName: c.course.name,
      summary: c.summary,
      sections: c.sections,
      segments: c.segments
          .map((s) => (time: SessionController.formatTime(s.time), ja: s.ja, zh: s.zh))
          .toList(),
    ),
  );
  final _scroll = ScrollController();
  final Map<int, GlobalKey> _segmentKeys = {};
  ViewMode _mode = ViewMode.both;
  bool _follow = true;
  bool _showAgent = false;
  int? _highlightSegment;

  AppSettings get s => widget.settings;

  Future<String?> _ensureNotesForAgent() async {
    await c.exportNotes();
    if (c.notesDir != null) return c.notesDir;
    if (widget.db != null) {
      final dir = await LibraryFiles.courseDirPath(s, widget.db!, c.course);
      c.notesDir = dir;
      await LibraryFiles.ensureDir(dir);
      return dir;
    }
    return null;
  }

  @override
  void initState() {
    super.initState();
    c.addListener(_autoScroll);
    _scroll.addListener(() {
      if (!_scroll.hasClients) return;
      final p = _scroll.position;
      _follow = p.pixels >= p.maxScrollExtent - 80;
    });
  }

  void _autoScroll() {
    if (!_follow || _mode == ViewMode.outline) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  void _jumpToSegment(int index) {
    setState(() {
      if (_mode == ViewMode.outline) _mode = ViewMode.both;
      _follow = false;
      _highlightSegment = index;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final key = _segmentKeys[index];
      if (key?.currentContext != null) {
        Scrollable.ensureVisible(
          key!.currentContext!,
          duration: const Duration(milliseconds: 300),
          alignment: 0.1,
        );
      } else if (_scroll.hasClients && c.segments.isNotEmpty) {
        final ratio = (index / c.segments.length).clamp(0.0, 1.0);
        _scroll.animateTo(
          _scroll.position.maxScrollExtent * ratio,
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOut,
        );
      }
    });
  }

  @override
  void dispose() {
    c.removeListener(_autoScroll);
    _agent.dispose();
    if (widget.controller == null) c.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _openSettings() async {
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => SettingsPage(settings: s)));
    await c.reloadCourseInfo();
  }

  Future<void> _editCourseGlossary() async {
    final ctrl = TextEditingController(text: c.course.glossary);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('「${c.course.name}」术语表'),
        content: SizedBox(
          width: 460,
          child: TextField(
            controller: ctrl,
            autofocus: true,
            minLines: 6,
            maxLines: 14,
            decoration: const InputDecoration(
              hintText: '每行一条，格式：日语=中文\n価格弾力性=价格弹性\n需要曲線=需求曲线',
              border: OutlineInputBorder(),
            ),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('保存')),
        ],
      ),
    );
    if (ok == true) await c.updateCourseGlossary(ctrl.text);
    ctrl.dispose();
  }

  void _copyAll() {
    Clipboard.setData(ClipboardData(text: c.toMarkdown()));
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已复制本课程全部笔记（Markdown 格式）')),
    );
  }

  Future<void> _openNotesDir() async {
    await c.exportNotes();
    final dir = c.notesDir;
    if (dir != null) await LibraryFiles.openInExplorer(dir);
  }

  void _toggleAgent(BuildContext context) {
    final wide = MediaQuery.sizeOf(context).width >= 860;
    _agent.refreshFiles(c.notesDir);
    if (wide) {
      setState(() => _showAgent = !_showAgent);
      return;
    }
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => SizedBox(
        height: MediaQuery.sizeOf(ctx).height * 0.85,
        child: AgentPanel(
          agent: _agent,
          onClose: () => Navigator.pop(ctx),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([c, s]),
      builder: (context, _) {
        final folderSubtitle =
            c.folderPath.isEmpty ? null : c.folderPath.map((f) => f.name).join(' / ');
        final pending = c.untranslatedCount;
        return PopScope(
          canPop: c.isIdle,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('请先点击「结束」停止听课，再返回课程列表')),
              );
            }
          },
          child: Scaffold(
            appBar: AppBar(
              title: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(c.course.name, overflow: TextOverflow.ellipsis),
                  if (folderSubtitle != null)
                    Text(
                      folderSubtitle,
                      style: Theme.of(context)
                          .textTheme
                          .labelSmall
                          ?.copyWith(color: Theme.of(context).colorScheme.outline),
                    ),
                ],
              ),
              actions: [
                // 手动提前翻译所有未翻译句子
                if (pending > 0 && s.llmConfigured)
                  Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: OutlinedButton.icon(
                      onPressed: c.translating ? null : c.translatePendingNow,
                      icon: c.translating
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.translate, size: 16),
                      label: Text('立即翻译 ($pending)'),
                    ),
                  ),
                // 手动提前总结 & 分小节
                if (c.segments.isNotEmpty && s.llmConfigured)
                  Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: OutlinedButton.icon(
                      onPressed: c.summarizing ? null : c.summarizeNow,
                      icon: c.summarizing
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.auto_awesome_outlined, size: 16),
                      label: const Text('立即总结'),
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.only(right: 4),
                  child: FilledButton.tonalIcon(
                    onPressed: () => _toggleAgent(context),
                    icon: const Icon(Icons.smart_toy_outlined, size: 18),
                    label: Text(_showAgent ? '收起助教' : 'AI 助教'),
                  ),
                ),
                PopupMenuButton<String>(
                  tooltip: '更多操作',
                  onSelected: (v) async {
                    switch (v) {
                      case 'glossary':
                        await _editCourseGlossary();
                      case 'explorer':
                        await _openNotesDir();
                      case 'copy':
                        _copyAll();
                      case 'font_dec':
                        s.fontScale = s.fontScale - 0.1;
                      case 'font_inc':
                        s.fontScale = s.fontScale + 0.1;
                      case 'settings':
                        if (c.isIdle) await _openSettings();
                    }
                  },
                  itemBuilder: (_) => [
                    const PopupMenuItem(value: 'glossary', child: Text('本课程术语表')),
                    if (LibraryFiles.canOpenInExplorer && c.notesDir != null)
                      const PopupMenuItem(value: 'explorer', child: Text('打开笔记目录')),
                    if (c.segments.isNotEmpty)
                      const PopupMenuItem(value: 'copy', child: Text('复制全部笔记 (Markdown)')),
                    const PopupMenuItem(value: 'font_inc', child: Text('放大字体')),
                    const PopupMenuItem(value: 'font_dec', child: Text('缩小字体')),
                    PopupMenuItem(
                      value: 'settings',
                      enabled: c.isIdle,
                      child: const Text('设置'),
                    ),
                  ],
                ),
                const SizedBox(width: 4),
              ],
            ),
            body: Row(
              children: [
                Expanded(
                  child: Column(
                    children: [
                      _StatusBar(controller: c, settings: s),
                      if (c.error != null) _ErrorBanner(message: c.error!, onClose: c.clearError),
                      if (c.summaryError != null)
                        _ErrorBanner(message: '总结失败：${c.summaryError!}', onClose: c.clearSummaryError),
                      if (c.summary != null && _mode != ViewMode.outline)
                        _LiveSummaryRibbon(
                          summary: c.summary!,
                          sectionCount: c.sections.length,
                          summarizing: c.summarizing,
                          onOpenOutline: () => setState(() => _mode = ViewMode.outline),
                          onSummarizeNow: s.llmConfigured && !c.summarizing ? c.summarizeNow : null,
                        ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                        child: SizedBox(
                          width: double.infinity,
                          child: SegmentedButton<ViewMode>(
                            segments: [
                              const ButtonSegment(
                                value: ViewMode.both,
                                label: Text('中日对照'),
                                icon: Icon(Icons.view_column_outlined, size: 18),
                              ),
                              const ButtonSegment(
                                value: ViewMode.ja,
                                label: Text('日语原文'),
                                icon: Icon(Icons.subject, size: 18),
                              ),
                              const ButtonSegment(
                                value: ViewMode.zh,
                                label: Text('中文翻译'),
                                icon: Icon(Icons.translate, size: 18),
                              ),
                              ButtonSegment(
                                value: ViewMode.outline,
                                label: Text(
                                  c.sections.isEmpty ? '大纲总结' : '大纲 (${c.sections.length})',
                                ),
                                icon: const Icon(Icons.toc, size: 18),
                              ),
                            ],
                            selected: {_mode},
                            onSelectionChanged: (v) => setState(() => _mode = v.first),
                          ),
                        ),
                      ),
                      Expanded(
                        child: _mode == ViewMode.outline
                            ? _OutlineSummaryView(
                                controller: c,
                                settings: s,
                                onJumpToSegment: _jumpToSegment,
                              )
                            : _buildTranscript(context),
                      ),
                    ],
                  ),
                ),
                if (_showAgent && MediaQuery.sizeOf(context).width >= 860)
                  SizedBox(
                    width: MediaQuery.sizeOf(context).width >= 1100 ? 440 : 360,
                    child: AgentPanel(
                      agent: _agent,
                      onClose: () => setState(() => _showAgent = false),
                    ),
                  ),
              ],
            ),
            bottomNavigationBar: _BottomBar(controller: c, settings: s),
          ),
        );
      },
    );
  }

  Widget _buildTranscript(BuildContext context) {
    if (c.loading) return const Center(child: CircularProgressIndicator());
    final live = c.pendingText + c.partial;
    if (c.segments.isEmpty && live.isEmpty) {
      return _EmptyHint(provider: s.asrProvider, running: !c.isIdle);
    }
    final wide = MediaQuery.sizeOf(context).width >= 720;
    final count = c.segments.length + (live.isEmpty ? 0 : 1);
    return SelectionArea(
      child: ListView.builder(
        controller: _scroll,
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        itemCount: count,
        itemBuilder: (context, i) {
          if (i == c.segments.length) {
            return _LiveTile(
              pending: c.pendingText,
              partial: c.partial,
              mode: _mode,
              fontScale: s.fontScale,
            );
          }
          final seg = c.segments[i];
          final segKey = _segmentKeys.putIfAbsent(i, () => GlobalKey());
          final showDivider =
              c.sessions.length > 1 && (i == 0 || c.segments[i - 1].sessionKey != seg.sessionKey);
          final section = c.sectionStartingAt(i);
          final highlighted = _highlightSegment == i;

          return Container(
            key: segKey,
            decoration: highlighted
                ? BoxDecoration(
                    color: Theme.of(context).colorScheme.primaryContainer.withValues(alpha: 0.3),
                    borderRadius: BorderRadius.circular(8),
                  )
                : null,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (showDivider)
                  _SessionDivider(
                    ordinal: c.sessionOrdinal(seg.sessionKey),
                    startedAt: c.sessions[seg.sessionKey]?.startedAt,
                  ),
                if (section != null) _SectionBanner(section: section),
                _SegmentTile(
                  index: i,
                  segment: seg,
                  mode: _mode,
                  wide: wide,
                  fontScale: s.fontScale,
                  onRetry: () => c.retry(seg),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

// ============================================================================
// 顶部实时总结条 + 大纲总结视图 + 正文小节标题卡片
// ============================================================================

class _LiveSummaryRibbon extends StatelessWidget {
  const _LiveSummaryRibbon({
    required this.summary,
    required this.sectionCount,
    required this.summarizing,
    required this.onOpenOutline,
    required this.onSummarizeNow,
  });

  final CourseSummaryRecord summary;
  final int sectionCount;
  final bool summarizing;
  final VoidCallback onOpenOutline;
  final VoidCallback? onSummarizeNow;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final small = Theme.of(context).textTheme.bodySmall;
    final latestLine = [
      if (summary.latestTopic.isNotEmpty) '最新在讲：${summary.latestTopic}',
      if (summary.latestActivity.isNotEmpty) '正在做：${summary.latestActivity}',
    ].join('  ·  ');

    return InkWell(
      onTap: onOpenOutline,
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.fromLTRB(16, 8, 12, 8),
        decoration: BoxDecoration(
          color: cs.primaryContainer.withValues(alpha: 0.28),
          border: Border(bottom: BorderSide(color: cs.outlineVariant)),
        ),
        child: Row(
          children: [
            Icon(Icons.auto_awesome, size: 16, color: cs.primary),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (summary.overallSummary.isNotEmpty)
                    Text(
                      summary.overallSummary,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: small?.copyWith(fontWeight: FontWeight.w600),
                    ),
                  if (latestLine.isNotEmpty)
                    Text(
                      latestLine,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: small?.copyWith(color: cs.onSurfaceVariant),
                    ),
                ],
              ),
            ),
            Text('共 $sectionCount 节', style: small?.copyWith(color: cs.primary)),
            const Icon(Icons.chevron_right, size: 18),
          ],
        ),
      ),
    );
  }
}

class _SectionBanner extends StatelessWidget {
  const _SectionBanner({required this.section});
  final CourseSectionRecord section;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.only(top: 12, bottom: 4),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: cs.secondaryContainer.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(10),
        border: Border(left: BorderSide(color: cs.primary, width: 4)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '${section.seqOrder + 1}. ${section.title}',
                  style: Theme.of(context).textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.bold,
                        color: cs.primary,
                      ),
                ),
              ),
              Text(
                '第 ${section.startIndex + 1}~${section.endIndex + 1} 句',
                style: Theme.of(context).textTheme.labelSmall?.copyWith(color: cs.outline),
              ),
            ],
          ),
          if (section.summary.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              section.summary,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(height: 1.45),
            ),
          ],
        ],
      ),
    );
  }
}

class _OutlineSummaryView extends StatelessWidget {
  const _OutlineSummaryView({
    required this.controller,
    required this.settings,
    required this.onJumpToSegment,
  });

  final SessionController controller;
  final AppSettings settings;
  final ValueChanged<int> onJumpToSegment;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final cs = Theme.of(context).colorScheme;
    final sum = c.summary;

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
      children: [
        // 顶部实时总结卡片
        Card(
          elevation: 0,
          color: cs.surfaceContainerHighest.withValues(alpha: 0.4),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: BorderSide(color: cs.outlineVariant),
          ),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.auto_awesome, color: cs.primary, size: 20),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text('课堂整体实时总结', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                          Text(
                            sum != null
                                ? '更新于 ${SessionController.formatDateTime(sum.updatedAt)} · 已覆盖 ${sum.summarizedSegmentCount}/${c.segments.length} 句'
                                    '${settings.autoSummaryMinutes > 0 ? ' · 听课时每 ${settings.autoSummaryMinutes} 分钟自动更新' : ''}'
                                : settings.autoSummaryMinutes > 0
                                    ? '听课时每 ${settings.autoSummaryMinutes} 分钟自动更新，也可随时点右侧按钮提前总结'
                                    : '点击右侧按钮生成课堂总结与小节大纲',
                            style: Theme.of(context).textTheme.bodySmall?.copyWith(color: cs.outline),
                          ),
                        ],
                      ),
                    ),
                    FilledButton.tonalIcon(
                      onPressed: c.summarizing || c.segments.isEmpty || !settings.llmConfigured
                          ? null
                          : c.summarizeNow,
                      icon: c.summarizing
                          ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                          : const Icon(Icons.refresh, size: 18),
                      label: Text(sum == null ? '立即总结' : '重新总结'),
                    ),
                  ],
                ),
                if (sum != null) ...[
                  const SizedBox(height: 12),
                  if (sum.overallSummary.isNotEmpty) ...[
                    Text('整体内容（100字版）',
                        style: Theme.of(context).textTheme.labelMedium?.copyWith(color: cs.primary)),
                    const SizedBox(height: 4),
                    MarkdownView(data: sum.overallSummary, fontSize: 14),
                    const SizedBox(height: 12),
                  ],
                  if (sum.latestTopic.isNotEmpty) ...[
                    _StatusTagBlock(
                      icon: Icons.record_voice_over_outlined,
                      title: '最新在讲的内容',
                      content: sum.latestTopic,
                    ),
                    const SizedBox(height: 8),
                  ],
                  if (sum.latestActivity.isNotEmpty)
                    _StatusTagBlock(
                      icon: Icons.bolt_outlined,
                      title: '最新在做的事情',
                      content: sum.latestActivity,
                    ),
                ] else ...[
                  const SizedBox(height: 12),
                  Text(
                    c.segments.isEmpty
                        ? '开始听课并产生转写句子后，AI 会自动帮你划分小节并生成整体总结。'
                        : !settings.llmConfigured
                            ? '请先在「设置」中配置大模型 API Key（如 DeepSeek），即可使用自动总结与分小节功能。'
                            : '点击右上角「立即总结」，AI 会立刻把已转写的 ${c.segments.length} 句划分成清晰小节并总结要点。',
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: cs.outline),
                  ),
                ],
              ],
            ),
          ),
        ),

        const SizedBox(height: 16),
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 8),
          child: Text(
            '自动分节大纲（点击任意小节跳转对应原文）',
            style: Theme.of(context).textTheme.titleSmall?.copyWith(
                  color: cs.primary,
                  fontWeight: FontWeight.w600,
                ),
          ),
        ),

        if (c.sections.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 24),
            child: Center(
              child: Text(
                '暂无小节划分，点击上方「立即总结」生成。',
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: cs.outline),
              ),
            ),
          )
        else
          for (var i = 0; i < c.sections.length; i++)
            Card(
              elevation: 0,
              margin: const EdgeInsets.only(bottom: 10),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: BorderSide(color: cs.outlineVariant),
              ),
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () => onJumpToSegment(c.sections[i].startIndex),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          CircleAvatar(
                            radius: 12,
                            backgroundColor: cs.primaryContainer,
                            child: Text(
                              '${i + 1}',
                              style: TextStyle(fontSize: 12, color: cs.onPrimaryContainer),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              c.sections[i].title,
                              style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 15),
                            ),
                          ),
                          Text(
                            '第 ${c.sections[i].startIndex + 1}~${c.sections[i].endIndex + 1} 句',
                            style: Theme.of(context).textTheme.labelSmall?.copyWith(color: cs.outline),
                          ),
                          const SizedBox(width: 4),
                          Icon(Icons.arrow_forward_ios, size: 12, color: cs.outline),
                        ],
                      ),
                      if (c.sections[i].summary.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        MarkdownView(data: c.sections[i].summary, fontSize: 13.5),
                      ],
                    ],
                  ),
                ),
              ),
            ),
      ],
    );
  }
}

class _StatusTagBlock extends StatelessWidget {
  const _StatusTagBlock({
    required this.icon,
    required this.title,
    required this.content,
  });

  final IconData icon;
  final String title;
  final String content;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 16, color: cs.primary),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: Theme.of(context).textTheme.labelSmall?.copyWith(color: cs.primary)),
                const SizedBox(height: 2),
                MarkdownView(data: content, fontSize: 13.5),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ============================================================================

class _SessionDivider extends StatelessWidget {
  const _SessionDivider({required this.ordinal, this.startedAt});

  final int ordinal;
  final DateTime? startedAt;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final label = '第 $ordinal 次听课'
        '${startedAt == null ? '' : ' · ${SessionController.formatDateTime(startedAt!)}'}';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Row(
        children: [
          Expanded(child: Divider(color: cs.outlineVariant)),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Text(label, style: Theme.of(context).textTheme.labelMedium?.copyWith(color: cs.outline)),
          ),
          Expanded(child: Divider(color: cs.outlineVariant)),
        ],
      ),
    );
  }
}

class _StatusBar extends StatelessWidget {
  const _StatusBar({required this.controller, required this.settings});

  final SessionController controller;
  final AppSettings settings;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final cs = Theme.of(context).colorScheme;
    final (label, color) = switch (c.status) {
      SessionStatus.idle => (c.segments.isEmpty ? '未开始' : '已暂停', cs.outline),
      SessionStatus.connecting => ('连接中…', Colors.orange),
      SessionStatus.running => ('正在听课', Colors.green),
      SessionStatus.stopping => ('正在结束…', Colors.orange),
    };
    final small = Theme.of(context).textTheme.bodySmall;
    return Container(
      color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Wrap(
        spacing: 16,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.circle, size: 10, color: color),
            const SizedBox(width: 6),
            Text(label, style: small?.copyWith(fontWeight: FontWeight.w600)),
          ]),
          Text('⏱ ${SessionController.formatTime(c.isRunning ? c.elapsed : c.totalDuration)}', style: small),
          if (c.isRunning && c.usesAudio)
            Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(c.usingSystemAudio ? Icons.computer : Icons.mic, size: 14),
              const SizedBox(width: 4),
              SizedBox(
                width: 70,
                child: LinearProgressIndicator(value: c.level, minHeight: 5, borderRadius: BorderRadius.circular(3)),
              ),
            ]),
          Text('识别：${settings.asrProvider.label}', style: small),
          if (settings.asrProvider.usesAppAudioCapture)
            Text(
              '音源：${settings.audioSource == AudioSource.systemAudio && SystemAudioCapture.isSupported ? '系统音频' : '麦克风'}',
              style: small,
            ),
          Text(
            settings.llmConfigured
                ? '翻译：每 ${settings.translateBatchSize} 句（前文 ${settings.translateContextCount} 句）'
                : '翻译：未配置',
            style: small,
          ),
          Text('${c.segments.length} 句', style: small),
        ],
      ),
    );
  }
}

class _ErrorBanner extends StatelessWidget {
  const _ErrorBanner({required this.message, required this.onClose});

  final String message;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      color: cs.errorContainer,
      padding: const EdgeInsets.fromLTRB(16, 6, 4, 6),
      child: Row(children: [
        Icon(Icons.error_outline, color: cs.onErrorContainer, size: 18),
        const SizedBox(width: 8),
        Expanded(child: SelectableText(message, style: TextStyle(color: cs.onErrorContainer))),
        IconButton(onPressed: onClose, icon: const Icon(Icons.close, size: 18)),
      ]),
    );
  }
}

class _EmptyHint extends StatelessWidget {
  const _EmptyHint({required this.provider, required this.running});

  final AsrProvider provider;
  final bool running;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final outline = Theme.of(context).colorScheme.outline;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(running ? Icons.hearing : Icons.school_outlined, size: 56, color: outline),
          const SizedBox(height: 16),
          Text(
            running ? '正在听…老师开口后文字会出现在这里' : '点击下方「开始听课」，老师说的话会实时转成文字并按批次修复翻译成中文',
            textAlign: TextAlign.center,
            style: t.titleMedium,
          ),
          if (provider == AsrProvider.demo && !running) ...[
            const SizedBox(height: 8),
            Text(
              '当前是演示模式（模拟一段经济学课）。到右上角「设置」里可切换为 Windows 自带实时字幕、本地离线或云端识别。',
              textAlign: TextAlign.center,
              style: t.bodySmall?.copyWith(color: outline),
            ),
          ],
        ]),
      ),
    );
  }
}

class _SegmentTile extends StatelessWidget {
  const _SegmentTile({
    required this.index,
    required this.segment,
    required this.mode,
    required this.wide,
    required this.fontScale,
    required this.onRetry,
  });

  final int index;
  final Segment segment;
  final ViewMode mode;
  final bool wide;
  final double fontScale;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final base = theme.textTheme.bodyLarge!;
    final outline = theme.colorScheme.outline;
    final time = Text(
      '#${index + 1}  ${SessionController.formatTime(segment.time)}',
      style: theme.textTheme.labelSmall?.copyWith(color: outline),
    );

    final ja = Text(
      segment.ja,
      locale: const Locale('ja', 'JP'),
      style: jaTextStyle(base.copyWith(fontSize: 17 * fontScale, height: 1.5)),
    );
    final zh = _zh(context, base, big: mode == ViewMode.zh);

    final Widget body = switch (mode) {
      ViewMode.ja => ja,
      ViewMode.zh => zh,
      ViewMode.both when wide => Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(child: ja),
          const SizedBox(width: 24),
          Expanded(child: zh),
        ]),
      _ => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [ja, const SizedBox(height: 2), zh]),
    };

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [time, const SizedBox(height: 2), body]),
    );
  }

  Widget _zh(BuildContext context, TextStyle base, {required bool big}) {
    final cs = Theme.of(context).colorScheme;
    final style = zhTextStyle(base.copyWith(
      fontSize: (big ? 22 : 17) * fontScale,
      height: 1.5,
      color: big ? null : cs.primary,
    ));
    final hint = style.copyWith(color: cs.outline, fontStyle: FontStyle.italic, fontSize: 14 * fontScale);
    switch (segment.state) {
      case TranslationState.skipped:
        return Text('（未配置翻译模型）', style: hint);
      case TranslationState.waiting:
        return Text('待凑批翻译（可点右上角「立即翻译」）', style: hint);
      case TranslationState.translating when segment.zh.isEmpty:
        return Text('修复并翻译中…', style: hint);
      case TranslationState.failed:
        return Row(children: [
          Flexible(
            child: Tooltip(
              message: segment.error ?? '',
              child: Text(
                '翻译失败：${segment.error ?? ''}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: hint.copyWith(color: cs.error),
              ),
            ),
          ),
          TextButton(onPressed: onRetry, child: const Text('重试')),
        ]);
      case TranslationState.translating:
      case TranslationState.done:
        return Text(segment.zh, locale: const Locale('zh', 'CN'), style: style);
    }
  }
}

class _LiveTile extends StatelessWidget {
  const _LiveTile({
    required this.pending,
    required this.partial,
    required this.mode,
    required this.fontScale,
  });

  final String pending;
  final String partial;
  final ViewMode mode;
  final double fontScale;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final outline = theme.colorScheme.outline;
    final small = mode == ViewMode.zh;
    final base = jaTextStyle(
      theme.textTheme.bodyLarge!.copyWith(fontSize: (small ? 14 : 17) * fontScale, height: 1.5),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Padding(
          padding: const EdgeInsets.only(top: 6, right: 8),
          child: Icon(Icons.graphic_eq, size: 16, color: theme.colorScheme.primary),
        ),
        Expanded(
          child: Text.rich(
            TextSpan(children: [
              TextSpan(text: pending, style: small ? base.copyWith(color: outline) : base),
              TextSpan(text: partial, style: base.copyWith(color: outline)),
            ]),
            locale: const Locale('ja', 'JP'),
          ),
        ),
      ]),
    );
  }
}

class _BottomBar extends StatelessWidget {
  const _BottomBar({required this.controller, required this.settings});

  final SessionController controller;
  final AppSettings settings;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final s = settings;
    final busy = c.status == SessionStatus.connecting || c.status == SessionStatus.stopping;
    final showSourceToggle =
        SystemAudioCapture.isSupported && s.asrProvider.usesAppAudioCapture;
    final cs = Theme.of(context).colorScheme;
    return SafeArea(
      child: Container(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: Theme.of(context).dividerColor)),
        ),
        child: Row(children: [
          Expanded(
            child: Text(
              c.notesDir != null ? '笔记位置：${c.notesDir}' : '自动保存到本地数据库与课程笔记',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: cs.outline),
            ),
          ),
          if (showSourceToggle) ...[
            const SizedBox(width: 8),
            Tooltip(
              message: s.audioSource == AudioSource.systemAudio
                  ? '当前：直录电脑系统音频（点击切回麦克风）'
                  : '当前：麦克风收音（点击切换为直录电脑系统音频）',
              child: OutlinedButton.icon(
                onPressed: c.isIdle
                    ? () => s.audioSource = s.audioSource == AudioSource.systemAudio
                        ? AudioSource.microphone
                        : AudioSource.systemAudio
                    : null,
                icon: Icon(
                  s.audioSource == AudioSource.systemAudio ? Icons.computer : Icons.mic_none,
                  size: 18,
                ),
                label: Text(s.audioSource == AudioSource.systemAudio ? '系统音频' : '麦克风'),
              ),
            ),
          ],
          const SizedBox(width: 12),
          SizedBox(
            height: 48,
            child: c.isRunning
                ? FilledButton.icon(
                    style: FilledButton.styleFrom(backgroundColor: cs.error),
                    onPressed: c.stop,
                    icon: const Icon(Icons.stop_rounded),
                    label: const Text('结束'),
                  )
                : FilledButton.icon(
                    onPressed: busy || c.loading ? null : c.start,
                    icon: busy
                        ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.mic_rounded),
                    label: Text(c.segments.isEmpty ? '开始听课' : '继续听课'),
                  ),
          ),
        ]),
      ),
    );
  }
}
