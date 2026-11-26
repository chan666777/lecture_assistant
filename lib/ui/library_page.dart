import 'dart:io';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../core/app_settings.dart';
import '../core/session_controller.dart';
import '../data/database.dart';
import '../data/library_files.dart';
import 'course_page.dart';
import 'settings_page.dart';

/// 启动首页：先管理文件夹和课程，点击课程进入听课工作区（类似 V3 的首页流程）。
class LibraryPage extends StatefulWidget {
  const LibraryPage({
    super.key,
    required this.settings,
    required this.db,
  });

  final AppSettings settings;
  final LectureDatabase db;

  @override
  State<LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<LibraryPage> {
  final _searchCtrl = TextEditingController();
  int? _currentFolderId;
  List<FolderRecord> _breadcrumb = const [];
  List<FolderRecord> _folders = const [];
  List<CourseRecord> _courses = const [];
  List<SearchHit> _searchHits = const [];
  bool _loading = true;
  String _currentDiskPath = '';

  AppSettings get s => widget.settings;
  LectureDatabase get db => widget.db;

  bool get _isSearching => _searchCtrl.text.trim().isNotEmpty;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _reload() async {
    setState(() => _loading = true);
    if (_isSearching) {
      final hits = await db.search(_searchCtrl.text);
      if (!mounted) return;
      setState(() {
        _searchHits = hits;
        _loading = false;
      });
      return;
    }

    final path = await db.folderPath(_currentFolderId);
    final folders = await db.listFolders(_currentFolderId);
    final courses = await db.listCourses(_currentFolderId);
    String diskPath = '';
    try {
      diskPath = await LibraryFiles.folderDirPath(s, db, _currentFolderId);
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _breadcrumb = path;
      _folders = folders;
      _courses = courses;
      _searchHits = const [];
      _currentDiskPath = diskPath;
      _loading = false;
    });
  }

  Future<void> _enterFolder(int? folderId) async {
    _currentFolderId = folderId;
    await _reload();
  }

  Future<void> _openCourse(CourseRecord course) async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => CoursePage(settings: s, db: db, course: course),
      ),
    );
    await _reload();
  }

  Future<void> _openSettings() async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => SettingsPage(settings: s)),
    );
    await _reload();
  }

  // ---------------------------------------------------------------- 新建 / 编辑文件夹
  Future<void> _createOrEditFolder([FolderRecord? existing]) async {
    final nameCtrl = TextEditingController(text: existing?.name ?? '');
    final glossaryCtrl = TextEditingController(text: existing?.glossary ?? '');
    String? errorText;

    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: Text(existing == null ? '新建文件夹' : '编辑文件夹'),
          content: SizedBox(
            width: math.min(460, MediaQuery.sizeOf(ctx).width * 0.86),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                    controller: nameCtrl,
                    autofocus: true,
                    decoration: InputDecoration(
                      labelText: '文件夹名称',
                      hintText: '例如：2026秋学期 / 経済学',
                      errorText: errorText,
                      border: const OutlineInputBorder(),
                    ),
                    onChanged: (_) {
                      if (errorText != null) setLocal(() => errorText = null);
                    },
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: glossaryCtrl,
                    minLines: 4,
                    maxLines: 10,
                    decoration: const InputDecoration(
                      labelText: '文件夹共享术语表（可选）',
                      hintText: '对该文件夹内所有课程生效，每行一条：日语=中文',
                      alignLabelWithHint: true,
                      border: OutlineInputBorder(),
                    ),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
            FilledButton(
              onPressed: () async {
                final name = nameCtrl.text.trim();
                if (name.isEmpty) {
                  setLocal(() => errorText = '请输入名称');
                  return;
                }
                final parentId = existing == null ? _currentFolderId : existing.parentId;
                if (await db.isNameTaken(parentId, name, excludeFolderId: existing?.id)) {
                  setLocal(() => errorText = '当前目录下已有同名文件夹或课程');
                  return;
                }
                if (ctx.mounted) Navigator.pop(ctx, true);
              },
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );

    if (saved == true) {
      final name = nameCtrl.text.trim();
      if (existing == null) {
        final created = await db.createFolder(
          name: name,
          parentId: _currentFolderId,
          glossary: glossaryCtrl.text,
        );
        try {
          final dir = await LibraryFiles.folderDirPath(s, db, created.id);
          await LibraryFiles.ensureDir(dir);
        } catch (_) {}
      } else {
        final oldPath = await _safeFolderPath(existing.id);
        await db.updateFolder(id: existing.id, name: name, glossary: glossaryCtrl.text);
        final newPath = await _safeFolderPath(existing.id);
        if (oldPath != null && newPath != null) {
          await LibraryFiles.relocate(oldPath, newPath);
        }
      }
      await _reload();
    }
    nameCtrl.dispose();
    glossaryCtrl.dispose();
  }

  // ---------------------------------------------------------------- 新建 / 编辑课程
  Future<void> _createOrEditCourse([CourseRecord? existing]) async {
    final nameCtrl = TextEditingController(text: existing?.name ?? '');
    final glossaryCtrl = TextEditingController(text: existing?.glossary ?? '');
    String? errorText;

    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: Text(existing == null ? '新建课程' : '编辑课程'),
          content: SizedBox(
            width: math.min(460, MediaQuery.sizeOf(ctx).width * 0.86),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                    controller: nameCtrl,
                    autofocus: true,
                    decoration: InputDecoration(
                      labelText: '课程名称',
                      hintText: '例如：経済学入門 第8回 / 機械学習特論',
                      errorText: errorText,
                      border: const OutlineInputBorder(),
                    ),
                    onChanged: (_) {
                      if (errorText != null) setLocal(() => errorText = null);
                    },
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: glossaryCtrl,
                    minLines: 4,
                    maxLines: 10,
                    decoration: const InputDecoration(
                      labelText: '本课程专属术语表（可选）',
                      hintText: '每行一条，格式：日语=中文\n価格弾力性=价格弹性',
                      alignLabelWithHint: true,
                      border: OutlineInputBorder(),
                    ),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
            FilledButton(
              onPressed: () async {
                final name = nameCtrl.text.trim();
                if (name.isEmpty) {
                  setLocal(() => errorText = '请输入课程名称');
                  return;
                }
                final folderId = existing == null ? _currentFolderId : existing.folderId;
                if (await db.isNameTaken(folderId, name, excludeCourseId: existing?.id)) {
                  setLocal(() => errorText = '当前目录下已有同名文件夹或课程');
                  return;
                }
                if (ctx.mounted) Navigator.pop(ctx, true);
              },
              child: Text(existing == null ? '创建并进入' : '保存'),
            ),
          ],
        ),
      ),
    );

    if (saved == true) {
      final name = nameCtrl.text.trim();
      if (existing == null) {
        final created = await db.createCourse(
          name: name,
          folderId: _currentFolderId,
          glossary: glossaryCtrl.text,
        );
        nameCtrl.dispose();
        glossaryCtrl.dispose();
        if (mounted) await _openCourse(created);
        return;
      } else {
        final oldPath = await _safeCoursePath(existing);
        await db.updateCourse(id: existing.id, name: name, glossary: glossaryCtrl.text);
        final updated = await db.getCourse(existing.id);
        final newPath = updated == null ? null : await _safeCoursePath(updated);
        if (oldPath != null && newPath != null) {
          await LibraryFiles.relocate(oldPath, newPath);
        }
        await _reload();
      }
    }
    nameCtrl.dispose();
    glossaryCtrl.dispose();
  }

  // ---------------------------------------------------------------- 移动 / 删除
  Future<void> _moveFolder(FolderRecord folder) async {
    final blocked = (await db.descendantFolderIds(folder.id)).toSet();
    final target = await _pickDestinationFolder(
      title: '移动文件夹「${folder.name}」到…',
      currentParentId: folder.parentId,
      blockedIds: blocked,
    );
    if (target == null) return;
    final destId = target.$1;
    if (destId == folder.parentId) return;
    if (await db.isNameTaken(destId, folder.name, excludeFolderId: folder.id)) {
      _toast('目标文件夹内已有同名项目');
      return;
    }
    final oldPath = await _safeFolderPath(folder.id);
    await db.moveFolder(folder.id, destId);
    final newPath = await _safeFolderPath(folder.id);
    if (oldPath != null && newPath != null) {
      await LibraryFiles.relocate(oldPath, newPath);
    }
    await _reload();
  }

  Future<void> _moveCourse(CourseRecord course) async {
    final target = await _pickDestinationFolder(
      title: '移动课程「${course.name}」到…',
      currentParentId: course.folderId,
      blockedIds: const {},
    );
    if (target == null) return;
    final destId = target.$1;
    if (destId == course.folderId) return;
    if (await db.isNameTaken(destId, course.name, excludeCourseId: course.id)) {
      _toast('目标文件夹内已有同名项目');
      return;
    }
    final oldPath = await _safeCoursePath(course);
    await db.moveCourse(course.id, destId);
    final updated = await db.getCourse(course.id);
    final newPath = updated == null ? null : await _safeCoursePath(updated);
    if (oldPath != null && newPath != null) {
      await LibraryFiles.relocate(oldPath, newPath);
    }
    await _reload();
  }

  /// 返回 `(destFolderId, true)` 表示用户确认选择；返回 `null` 表示取消。
  Future<(int?, bool)?> _pickDestinationFolder({
    required String title,
    required int? currentParentId,
    required Set<int> blockedIds,
  }) async {
    final all = await db.listAllFolders();
    final byId = {for (final f in all) f.id: f};
    String labelOf(FolderRecord f) {
      final parts = <String>[f.name];
      var pid = f.parentId;
      var guard = 0;
      while (pid != null && byId.containsKey(pid) && guard++ < 32) {
        parts.insert(0, byId[pid]!.name);
        pid = byId[pid]!.parentId;
      }
      return parts.join(' / ');
    }

    final candidates = all.where((f) => !blockedIds.contains(f.id)).toList()
      ..sort((a, b) => labelOf(a).compareTo(labelOf(b)));

    if (!mounted) return null;
    return showDialog<(int?, bool)>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: SizedBox(
          width: math.min(420, MediaQuery.sizeOf(ctx).width * 0.86),
          height: math.min(320, MediaQuery.sizeOf(ctx).height * 0.5),
          child: ListView(
            children: [
              ListTile(
                leading: const Icon(Icons.home_outlined),
                title: const Text('根目录'),
                trailing: currentParentId == null ? const Icon(Icons.check, size: 18) : null,
                onTap: () => Navigator.pop(ctx, (null, true)),
              ),
              for (final f in candidates)
                ListTile(
                  leading: const Icon(Icons.folder_outlined),
                  title: Text(labelOf(f)),
                  trailing: currentParentId == f.id ? const Icon(Icons.check, size: 18) : null,
                  onTap: () => Navigator.pop(ctx, (f.id, true)),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
        ],
      ),
    );
  }

  Future<void> _deleteFolder(FolderRecord folder) async {
    final (subFolders, subCourses) = await db.countFolderContents(folder.id);
    if (!mounted) return;
    final detail = (subFolders == 0 && subCourses == 0)
        ? '确定删除空文件夹「${folder.name}」吗？'
        : '将同时删除其中的 $subFolders 个子文件夹、$subCourses 门课程及其全部课堂记录（磁盘已导出的 Markdown 文件会保留）。';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除文件夹？'),
        content: Text(detail),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Theme.of(ctx).colorScheme.error),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await db.deleteFolder(folder.id);
    await _reload();
  }

  Future<void> _deleteCourse(CourseRecord course) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除课程？'),
        content: Text(
          '确定删除课程「${course.name}」及其 ${course.sessionCount} 次听课记录（共 ${course.segmentCount} 句）吗？'
          '\n（磁盘已导出的 Markdown 文件会保留。）',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Theme.of(ctx).colorScheme.error),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await db.deleteCourse(course.id);
    await _reload();
  }

  Future<String?> _safeFolderPath(int? folderId) async {
    try {
      return await LibraryFiles.folderDirPath(s, db, folderId);
    } catch (_) {
      return null;
    }
  }

  Future<String?> _safeCoursePath(CourseRecord c) async {
    try {
      return await LibraryFiles.courseDirPath(s, db, c);
    } catch (_) {
      return null;
    }
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  // ---------------------------------------------------------------- UI
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final compact = MediaQuery.sizeOf(context).width < 640;
    final isMobilePlatform = Platform.isIOS || Platform.isAndroid;

    final searchField = TextField(
      controller: _searchCtrl,
      decoration: InputDecoration(
        isDense: true,
        prefixIcon: const Icon(Icons.search),
        hintText: '搜索课程名、日语原文或中文译文…',
        border: const OutlineInputBorder(),
        suffixIcon: _isSearching
            ? IconButton(
                icon: const Icon(Icons.clear),
                onPressed: () {
                  _searchCtrl.clear();
                  _reload();
                },
              )
            : null,
      ),
      onChanged: (_) => _reload(),
    );

    return Scaffold(
      appBar: AppBar(
        title: const Text('课堂同传助手'),
        actions: [
          if (LibraryFiles.canOpenInExplorer && _currentDiskPath.isNotEmpty)
            IconButton(
              tooltip: '在资源管理器中打开笔记目录',
              icon: const Icon(Icons.folder_open_outlined),
              onPressed: () => LibraryFiles.openInExplorer(_currentDiskPath),
            ),
          IconButton(
            tooltip: '设置',
            icon: const Icon(Icons.settings_outlined),
            onPressed: _openSettings,
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 960),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 顶部操作栏：手机端全宽搜索 + 双按钮等宽排布，桌面端单行流式排布
              Padding(
                padding: EdgeInsets.fromLTRB(compact ? 12 : 16, 10, compact ? 12 : 16, 8),
                child: compact
                    ? Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          searchField,
                          const SizedBox(height: 8),
                          Row(
                            children: [
                              Expanded(
                                child: OutlinedButton.icon(
                                  onPressed: _isSearching ? null : () => _createOrEditFolder(),
                                  icon: const Icon(Icons.create_new_folder_outlined, size: 18),
                                  label: const Text('新建文件夹'),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: FilledButton.icon(
                                  onPressed: _isSearching ? null : () => _createOrEditCourse(),
                                  icon: const Icon(Icons.add, size: 18),
                                  label: const Text('新建课程'),
                                ),
                              ),
                            ],
                          ),
                        ],
                      )
                    : Wrap(
                        spacing: 10,
                        runSpacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          SizedBox(width: 320, child: searchField),
                          OutlinedButton.icon(
                            onPressed: _isSearching ? null : () => _createOrEditFolder(),
                            icon: const Icon(Icons.create_new_folder_outlined),
                            label: const Text('新建文件夹'),
                          ),
                          FilledButton.icon(
                            onPressed: _isSearching ? null : () => _createOrEditCourse(),
                            icon: const Icon(Icons.add),
                            label: const Text('新建课程'),
                          ),
                        ],
                      ),
              ),

              // 面包屑导航
              if (!_isSearching) _buildBreadcrumb(cs),

              // 内容列表
              Expanded(
                child: _loading
                    ? const Center(child: CircularProgressIndicator())
                    : _isSearching
                        ? _buildSearchResults(cs)
                        : _buildDirectoryList(cs),
              ),

              // 桌面端底部提示当前磁盘笔记保存目录（手机端隐藏冗长沙盒路径）
              if (!isMobilePlatform && !_isSearching && _currentDiskPath.isNotEmpty)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                  color: cs.surfaceContainerHighest.withValues(alpha: 0.4),
                  child: Text(
                    '笔记目录：$_currentDiskPath',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(color: cs.outline),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBreadcrumb(ColorScheme cs) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 2, 16, 6),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            TextButton.icon(
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8),
              ),
              onPressed: _currentFolderId == null ? null : () => _enterFolder(null),
              icon: const Icon(Icons.home_outlined, size: 18),
              label: const Text('全部课程'),
            ),
            for (var i = 0; i < _breadcrumb.length; i++) ...[
              Icon(Icons.chevron_right, size: 18, color: cs.outline),
              TextButton(
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
                onPressed: i == _breadcrumb.length - 1
                    ? null
                    : () => _enterFolder(_breadcrumb[i].id),
                child: Text(_breadcrumb[i].name),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildDirectoryList(ColorScheme cs) {
    if (_folders.isEmpty && _courses.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.school_outlined, size: 56, color: cs.outline),
              const SizedBox(height: 16),
              Text(
                _currentFolderId == null ? '还没有课程，先新建一门课程或文件夹吧' : '这个文件夹里还是空的',
                style: Theme.of(context).textTheme.titleMedium,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 8),
              Text(
                '像整理文档一样建文件夹分类课程，进入课程后再点击「开始听课」；\n同一门课可以多次续听，笔记会自动按目录保存为 Markdown。',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(color: cs.outline),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 20),
              Wrap(
                spacing: 12,
                children: [
                  OutlinedButton.icon(
                    onPressed: () => _createOrEditFolder(),
                    icon: const Icon(Icons.create_new_folder_outlined),
                    label: const Text('新建文件夹'),
                  ),
                  FilledButton.icon(
                    onPressed: () => _createOrEditCourse(),
                    icon: const Icon(Icons.add),
                    label: const Text('新建课程'),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
      children: [
        if (_folders.isNotEmpty) ...[
          _GroupHeader('文件夹 (${_folders.length})'),
          for (final f in _folders) _buildFolderCard(f, cs),
          const SizedBox(height: 12),
        ],
        if (_courses.isNotEmpty) ...[
          _GroupHeader('课程 (${_courses.length})'),
          for (final c in _courses) _buildCourseCard(c, cs),
        ],
      ],
    );
  }

  Widget _buildFolderCard(FolderRecord folder, ColorScheme cs) {
    final termCount = folder.glossary
        .split(RegExp(r'\r?\n'))
        .where((l) => l.trim().isNotEmpty && !l.trim().startsWith('#'))
        .length;
    return Card(
      elevation: 0,
      margin: const EdgeInsets.only(bottom: 8),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: cs.outlineVariant),
      ),
      child: ListTile(
        leading: Icon(Icons.folder_rounded, color: cs.primary, size: 30),
        title: Text(folder.name, style: const TextStyle(fontWeight: FontWeight.w600)),
        subtitle: Text(
          '${folder.itemCount} 项${termCount > 0 ? ' · 共享术语 $termCount 条' : ''}',
          style: Theme.of(context).textTheme.bodySmall?.copyWith(color: cs.outline),
        ),
        onTap: () => _enterFolder(folder.id),
        trailing: PopupMenuButton<String>(
          onSelected: (v) async {
            switch (v) {
              case 'edit':
                await _createOrEditFolder(folder);
              case 'move':
                await _moveFolder(folder);
              case 'explorer':
                final path = await _safeFolderPath(folder.id);
                if (path != null) await LibraryFiles.openInExplorer(path);
              case 'delete':
                await _deleteFolder(folder);
            }
          },
          itemBuilder: (_) => [
            const PopupMenuItem(value: 'edit', child: Text('重命名 / 编辑术语表')),
            const PopupMenuItem(value: 'move', child: Text('移动到…')),
            if (LibraryFiles.canOpenInExplorer)
              const PopupMenuItem(value: 'explorer', child: Text('在资源管理器中打开')),
            const PopupMenuItem(value: 'delete', child: Text('删除文件夹')),
          ],
        ),
      ),
    );
  }

  Widget _buildCourseCard(CourseRecord course, ColorScheme cs, {String? snippet}) {
    final lastTime = course.lastSessionAt ?? course.updatedAt;
    final meta = course.sessionCount == 0
        ? '尚未开始听课 · 创建于 ${SessionController.formatDateTime(course.createdAt)}'
        : '${course.sessionCount} 次听课 · ${SessionController.formatTime(course.totalDuration)} · '
            '${course.segmentCount} 句 · 更新于 ${SessionController.formatDateTime(lastTime)}';
    return Card(
      elevation: 0,
      margin: const EdgeInsets.only(bottom: 8),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: cs.outlineVariant),
      ),
      child: ListTile(
        leading: Icon(Icons.menu_book_rounded, color: cs.secondary, size: 28),
        title: Text(course.name, style: const TextStyle(fontWeight: FontWeight.w600)),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(height: 2),
            Text(meta, style: Theme.of(context).textTheme.bodySmall?.copyWith(color: cs.outline)),
            if (snippet != null && snippet.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(snippet, maxLines: 1, overflow: TextOverflow.ellipsis),
            ],
          ],
        ),
        onTap: () => _openCourse(course),
        trailing: PopupMenuButton<String>(
          onSelected: (v) async {
            switch (v) {
              case 'edit':
                await _createOrEditCourse(course);
              case 'move':
                await _moveCourse(course);
              case 'explorer':
                final path = await _safeCoursePath(course);
                if (path != null) await LibraryFiles.openInExplorer(path);
              case 'delete':
                await _deleteCourse(course);
            }
          },
          itemBuilder: (_) => [
            const PopupMenuItem(value: 'edit', child: Text('重命名 / 编辑术语表')),
            const PopupMenuItem(value: 'move', child: Text('移动到…')),
            if (LibraryFiles.canOpenInExplorer)
              const PopupMenuItem(value: 'explorer', child: Text('打开笔记目录')),
            const PopupMenuItem(value: 'delete', child: Text('删除课程')),
          ],
        ),
      ),
    );
  }

  Widget _buildSearchResults(ColorScheme cs) {
    if (_searchHits.isEmpty) {
      return Center(
        child: Text(
          '没有找到包含「${_searchCtrl.text.trim()}」的课程或课堂内容',
          style: Theme.of(context).textTheme.bodyLarge?.copyWith(color: cs.outline),
        ),
      );
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
      children: [
        _GroupHeader('搜索结果 (${_searchHits.length})'),
        for (final hit in _searchHits) _buildCourseCard(hit.course, cs, snippet: hit.snippet),
      ],
    );
  }
}

class _GroupHeader extends StatelessWidget {
  const _GroupHeader(this.title);
  final String title;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 6, bottom: 8, left: 4),
        child: Text(
          title,
          style: Theme.of(context).textTheme.labelLarge?.copyWith(
                color: Theme.of(context).colorScheme.primary,
                fontWeight: FontWeight.w600,
              ),
        ),
      );
}
