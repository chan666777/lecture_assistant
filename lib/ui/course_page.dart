import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../audio/system_audio.dart';
import '../core/app_settings.dart';
import '../core/session_controller.dart';
import '../data/database.dart';
import '../data/library_files.dart';
import '../main.dart' show jaTextStyle, zhTextStyle;
import 'settings_page.dart';

enum ViewMode { both, ja, zh }

/// 进入某门课程后的听课工作区：显示历史内容，点击「开始听课 / 继续听课」持续追加。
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
  final _scroll = ScrollController();
  ViewMode _mode = ViewMode.both;
  bool _follow = true;

  AppSettings get s => widget.settings;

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
    if (!_follow) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  @override
  void dispose() {
    c.removeListener(_autoScroll);
    if (widget.controller == null) c.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _openSettings() async {
    final hadLlm = s.llmConfigured;
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => SettingsPage(settings: s)));
    await c.reloadCourseInfo();
    if (!hadLlm && s.llmConfigured && c.segments.isNotEmpty) c.translateMissing();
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

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([c, s]),
      builder: (context, _) {
        final folderSubtitle =
            c.folderPath.isEmpty ? null : c.folderPath.map((f) => f.name).join(' / ');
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
                if (c.missingTranslations > 0 && s.llmConfigured)
                  TextButton.icon(
                    onPressed: c.translateMissing,
                    icon: const Icon(Icons.translate, size: 18),
                    label: Text('补翻 ${c.missingTranslations} 句'),
                  ),
                IconButton(
                  tooltip: '本课程术语表',
                  icon: const Icon(Icons.book_outlined),
                  onPressed: _editCourseGlossary,
                ),
                if (LibraryFiles.canOpenInExplorer && c.notesDir != null)
                  IconButton(
                    tooltip: '打开笔记目录',
                    icon: const Icon(Icons.folder_open_outlined),
                    onPressed: _openNotesDir,
                  ),
                IconButton(
                  tooltip: '复制全部笔记',
                  icon: const Icon(Icons.copy_all_outlined),
                  onPressed: c.segments.isEmpty ? null : _copyAll,
                ),
                IconButton(
                  tooltip: '缩小字体',
                  icon: const Icon(Icons.text_decrease),
                  onPressed: () => s.fontScale = s.fontScale - 0.1,
                ),
                IconButton(
                  tooltip: '放大字体',
                  icon: const Icon(Icons.text_increase),
                  onPressed: () => s.fontScale = s.fontScale + 0.1,
                ),
                IconButton(
                  tooltip: '设置',
                  icon: const Icon(Icons.settings_outlined),
                  onPressed: c.isIdle ? _openSettings : null,
                ),
                const SizedBox(width: 4),
              ],
            ),
            body: Column(
              children: [
                _StatusBar(controller: c, settings: s),
                if (c.error != null) _ErrorBanner(message: c.error!, onClose: c.clearError),
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                  child: SizedBox(
                    width: double.infinity,
                    child: SegmentedButton<ViewMode>(
                      segments: const [
                        ButtonSegment(value: ViewMode.both, label: Text('中日对照'), icon: Icon(Icons.view_column_outlined)),
                        ButtonSegment(value: ViewMode.ja, label: Text('日语原文'), icon: Icon(Icons.subject)),
                        ButtonSegment(value: ViewMode.zh, label: Text('中文翻译'), icon: Icon(Icons.translate)),
                      ],
                      selected: {_mode},
                      onSelectionChanged: (v) => setState(() => _mode = v.first),
                    ),
                  ),
                ),
                Expanded(child: _buildTranscript(context)),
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
          final showDivider =
              c.sessions.length > 1 && (i == 0 || c.segments[i - 1].sessionKey != seg.sessionKey);
          final tile = _SegmentTile(
            segment: seg,
            mode: _mode,
            wide: wide,
            fontScale: s.fontScale,
            onRetry: () => c.retry(seg),
          );
          if (!showDivider) return tile;
          final info = c.sessions[seg.sessionKey];
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _SessionDivider(
                ordinal: c.sessionOrdinal(seg.sessionKey),
                startedAt: info?.startedAt,
              ),
              tile,
            ],
          );
        },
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
          Text(settings.llmConfigured ? '翻译：${settings.llmModel}' : '翻译：未配置', style: small),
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
          Text(running ? '正在听…老师开口后文字会出现在这里' : '点击下方「开始听课」，老师说的话会实时转成文字并翻译成中文',
              textAlign: TextAlign.center, style: t.titleMedium),
          if (provider == AsrProvider.demo && !running) ...[
            const SizedBox(height: 8),
            Text('当前是演示模式（模拟一段经济学课）。到右上角「设置」里可切换为 Windows 自带实时字幕、本地离线或云端识别。',
                textAlign: TextAlign.center, style: t.bodySmall?.copyWith(color: outline)),
          ],
        ]),
      ),
    );
  }
}

class _SegmentTile extends StatelessWidget {
  const _SegmentTile({
    required this.segment,
    required this.mode,
    required this.wide,
    required this.fontScale,
    required this.onRetry,
  });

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
    final time = Text(SessionController.formatTime(segment.time),
        style: theme.textTheme.labelSmall?.copyWith(color: outline));

    final ja = Text(segment.ja,
        locale: const Locale('ja', 'JP'),
        style: jaTextStyle(base.copyWith(fontSize: 17 * fontScale, height: 1.5)));
    final zh = _zh(context, base, big: mode == ViewMode.zh);

    final Widget body = switch (mode) {
      ViewMode.ja => ja,
      ViewMode.zh => zh,
      ViewMode.both when wide => Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(child: ja),
          const SizedBox(width: 24),
          Expanded(child: zh),
        ]),
      ViewMode.both => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [ja, const SizedBox(height: 2), zh]),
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
        return Text('…', style: hint);
      case TranslationState.translating when segment.zh.isEmpty:
        return Text('翻译中…', style: hint);
      case TranslationState.failed:
        return Row(children: [
          Flexible(
            child: Tooltip(
              message: segment.error ?? '',
              child: Text('翻译失败：${segment.error ?? ''}',
                  maxLines: 2, overflow: TextOverflow.ellipsis, style: hint.copyWith(color: cs.error)),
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
  const _LiveTile({required this.pending, required this.partial, required this.mode, required this.fontScale});

  final String pending;
  final String partial;
  final ViewMode mode;
  final double fontScale;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final outline = theme.colorScheme.outline;
    final small = mode == ViewMode.zh;
    final base = jaTextStyle(theme.textTheme.bodyLarge!.copyWith(fontSize: (small ? 14 : 17) * fontScale, height: 1.5));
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
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  c.notesDir != null ? '笔记位置：${c.notesDir}' : '自动保存到本地数据库与课程笔记',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(color: cs.outline),
                ),
              ],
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
