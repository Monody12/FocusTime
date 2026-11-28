import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:super_clipboard/super_clipboard.dart';
import 'package:focus_my_time/core/theme/app_icons.dart';
import 'package:focus_my_time/core/theme/app_theme.dart';
import 'package:focus_my_time/data/database/memo_database.dart';
import 'package:focus_my_time/data/sync/sync_service.dart';
import 'package:focus_my_time/features/memos/providers/memo_provider.dart';
import 'package:focus_my_time/features/memos/services/memo_attachment_service.dart';
import 'package:focus_my_time/features/memos/services/memo_clipboard_service.dart';
import 'package:focus_my_time/features/memos/services/memo_crypto_service.dart';
import 'package:focus_my_time/core/utils/debug_error_reporter.dart';
import 'package:focus_my_time/features/memos/services/memo_escrow_service.dart';
import 'package:focus_my_time/features/memos/services/memo_draft_service.dart';
import 'package:focus_my_time/features/memos/services/memo_diff.dart';
import 'package:focus_my_time/features/memos/services/memo_image_service.dart';
import 'package:focus_my_time/features/memos/services/memo_markdown_transfer_service.dart';
import 'package:focus_my_time/features/memos/services/memo_private_payload.dart';
import 'package:focus_my_time/features/memos/presentation/widgets/markdown_preview.dart';

enum _MemoListMode { active, archived, trash }

enum _MemoViewMode { read, edit, split }

class MemoPage extends ConsumerStatefulWidget {
  const MemoPage({super.key, required this.onClose});

  final VoidCallback onClose;

  @override
  ConsumerState<MemoPage> createState() => _MemoPageState();
}

class _MemoPageState extends ConsumerState<MemoPage> {
  final _searchController = TextEditingController();
  late final FocusNode _searchFocusNode;
  final _folderFilterKey = GlobalKey();
  final _tagFilterKey = GlobalKey();
  final _sortFilterKey = GlobalKey();
  Timer? _searchDebounce;
  String? _selectedId;
  _MemoViewMode _viewMode = _MemoViewMode.read;
  _MemoListMode _listMode = _MemoListMode.active;
  bool _searchVisible = false;
  String? _selectedFolderId;
  String? _selectedTagId;
  MemoSortOption _sort = MemoSortOption.updatedDesc;
  List<Map<String, dynamic>> _folders = const [];
  Map<String, Map<String, dynamic>> _locksByFolder = const {};
  List<Map<String, dynamic>> _tags = const [];
  List<Map<String, dynamic>>? _trashItems;

  static const _manageFoldersAction = '__manage_folders__';

  @override
  void initState() {
    super.initState();
    _searchFocusNode = FocusNode();
    HardwareKeyboard.instance.addHandler(_handlePageKeyEvent);
    _loadFolders();
    _loadTags();
    _loadListPreferences();
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchController.dispose();
    _searchFocusNode.dispose();
    HardwareKeyboard.instance.removeHandler(_handlePageKeyEvent);
    super.dispose();
  }

  Future<void> _loadFolders() async {
    try {
      final notifier = ref.read(memoProvider.notifier);
      final folders = await notifier.loadFolders();
      final locks = await notifier.loadLocksByFolder();
      if (!mounted) return;
      setState(() {
        _folders = folders;
        _locksByFolder = locks;
      });
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('加载文件夹失败：$error')));
    }
  }

  bool _folderHasLock(String? folderId) =>
      folderId != null && _locksByFolder.containsKey(folderId);

  bool _folderUnlocked(String? folderId) {
    if (folderId == null) return true;
    if (!_folderHasLock(folderId)) return true;
    return MemoCryptoService.instance.isFolderUnlocked(folderId);
  }

  bool _anyFolderUnlocked() => MemoCryptoService.instance.isUnlocked;

  bool _hasLockedFolders() => _locksByFolder.isNotEmpty;

  Future<void> _loadTags() async {
    try {
      final tags = await ref.read(memoProvider.notifier).loadTags();
      if (!mounted) return;
      setState(() => _tags = tags);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('加载标签失败：$error')));
    }
  }

  Future<void> _loadListPreferences() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      setState(() {
        _sort = MemoSortOption.fromStorage(prefs.getString('memo_sort'));
      });
      _applyMemoFilter();
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('读取备忘录排序设置失败：$error')));
    }
  }

  void _setViewMode(_MemoViewMode mode) {
    setState(() => _viewMode = mode);
  }

  void _openSearch() {
    if (_listMode == _MemoListMode.trash) {
      _setListMode(_MemoListMode.active);
    }
    if (!_searchVisible) setState(() => _searchVisible = true);
  }

  void _createMemoFromShortcut() {
    if (_listMode != _MemoListMode.active) {
      _setListMode(_MemoListMode.active);
    }
    unawaited(_createQuickMemo());
  }

  void _applyMemoFilter() {
    ref
        .read(memoProvider.notifier)
        .refresh(
          query: _searchController.text,
          folderId: _selectedFolderId,
          tagId: _selectedTagId,
          onlyArchived: _listMode == _MemoListMode.archived,
          sort: _sort,
        );
  }

  void _scheduleMemoFilter() {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(
      const Duration(milliseconds: 250),
      _applyMemoFilter,
    );
  }

  void _setListMode(_MemoListMode mode) {
    setState(() {
      _listMode = mode;
      _selectedId = null;
    });
    if (mode == _MemoListMode.trash) {
      _loadTrash();
    } else {
      _applyMemoFilter();
    }
  }

  int _folderDepth(String? folderId) {
    var depth = 0;
    var current = folderId;
    while (current != null) {
      final parent =
          _folders.where((f) => f['id'] == current).firstOrNull?['parentId']
              as String?;
      if (parent == null || depth > 20) break;
      current = parent;
      depth++;
    }
    return depth;
  }

  String get _currentFolderName {
    if (_selectedFolderId == null) return '全部备忘录';
    for (final folder in _folders) {
      if (folder['id'] == _selectedFolderId) {
        return folder['name'] as String? ?? '未命名文件夹';
      }
    }
    return '已删除的文件夹';
  }

  @override
  Widget build(BuildContext context) {
    final memos = ref.watch(memoProvider);
    if (memos.hasError) {
      reportDebugError('memoProvider error: ${memos.error}');
    }
    final isMobile = MediaQuery.sizeOf(context).width < 800;
    return Focus(
      autofocus: true,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 12),
            child: Row(
              children: [
                Text(switch (_listMode) {
                  _MemoListMode.active => '备忘录',
                  _MemoListMode.archived => '已归档',
                  _MemoListMode.trash => '回收站',
                }, style: Theme.of(context).textTheme.headlineSmall),
                const Spacer(),
                IconButton(
                  tooltip: _searchVisible ? '收起搜索' : '搜索备忘录',
                  onPressed: () {
                    setState(() {
                      _searchVisible = !_searchVisible;
                      if (!_searchVisible) {
                        _searchController.clear();
                        _applyMemoFilter();
                      }
                    });
                  },
                  icon: Icon(_searchVisible ? Icons.search_off : Icons.search),
                ),
                if (!isMobile) ...[
                  IconButton(
                    tooltip: _listMode == _MemoListMode.archived
                        ? '返回备忘录列表'
                        : '已归档备忘录',
                    onPressed: () => _setListMode(
                      _listMode == _MemoListMode.archived
                          ? _MemoListMode.active
                          : _MemoListMode.archived,
                    ),
                    icon: Icon(
                      _listMode == _MemoListMode.archived
                          ? Icons.arrow_back
                          : Icons.archive_outlined,
                    ),
                  ),
                  IconButton(
                    tooltip: _anyFolderUnlocked() ? '全部锁定' : '解锁加密文件夹',
                    onPressed: _hasLockedFolders() ? _toggleVault : null,
                    icon: Icon(
                      _anyFolderUnlocked() ? AppIcons.unlock : AppIcons.lock,
                    ),
                  ),
                  IconButton(
                    tooltip: _listMode == _MemoListMode.trash
                        ? '返回备忘录列表'
                        : '回收站',
                    onPressed: () => _setListMode(
                      _listMode == _MemoListMode.trash
                          ? _MemoListMode.active
                          : _MemoListMode.trash,
                    ),
                    icon: Icon(
                      _listMode == _MemoListMode.trash
                          ? Icons.arrow_back
                          : Icons.delete_outline,
                    ),
                  ),
                ],
                if (_listMode == _MemoListMode.active)
                  IconButton(
                    tooltip: '快速新建备忘录',
                    onPressed: _createQuickMemo,
                    icon: const Icon(AppIcons.add),
                  ),
                if (_listMode == _MemoListMode.active && !isMobile)
                  PopupMenuButton<String>(
                    tooltip: '新建与导入',
                    icon: const Icon(Icons.arrow_drop_down),
                    onSelected: (action) {
                      if (action == 'import_markdown') {
                        _importMarkdown();
                      } else {
                        _createMemoWithOptions(context);
                      }
                    },
                    itemBuilder: (context) => const [
                      PopupMenuItem(
                        value: 'advanced',
                        child: Row(
                          children: [
                            Icon(Icons.tune, size: 18),
                            SizedBox(width: 8),
                            Text('新建并设置文件夹、隐私或 AI'),
                          ],
                        ),
                      ),
                      PopupMenuItem(
                        value: 'import_markdown',
                        child: Row(
                          children: [
                            Icon(Icons.file_upload_outlined, size: 18),
                            SizedBox(width: 8),
                            Text('导入 Markdown'),
                          ],
                        ),
                      ),
                    ],
                  ),
                if (isMobile)
                  PopupMenuButton<String>(
                    tooltip: '更多备忘录操作',
                    onSelected: _handleHeaderMenu,
                    itemBuilder: (context) => [
                      PopupMenuItem(
                        value: 'archive',
                        child: ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(
                            _listMode == _MemoListMode.archived
                                ? Icons.notes
                                : Icons.archive_outlined,
                          ),
                          title: Text(
                            _listMode == _MemoListMode.archived
                                ? '全部备忘录'
                                : '已归档',
                          ),
                        ),
                      ),
                      PopupMenuItem(
                        value: 'vault',
                        enabled: _hasLockedFolders(),
                        child: ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(
                            _anyFolderUnlocked() ? AppIcons.lock : AppIcons.unlock,
                          ),
                          title: Text(_anyFolderUnlocked() ? '全部锁定' : '解锁加密文件夹'),
                        ),
                      ),
                      PopupMenuItem(
                        value: 'trash',
                        child: ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(
                            _listMode == _MemoListMode.trash
                                ? Icons.notes
                                : Icons.delete_outline,
                          ),
                          title: Text(
                            _listMode == _MemoListMode.trash ? '全部备忘录' : '回收站',
                          ),
                        ),
                      ),
                      if (_listMode == _MemoListMode.active)
                        const PopupMenuItem(
                          value: 'advanced_create',
                          child: ListTile(
                            contentPadding: EdgeInsets.zero,
                            leading: Icon(Icons.tune),
                            title: Text('新建选项'),
                          ),
                        ),
                      if (_listMode == _MemoListMode.active)
                        const PopupMenuItem(
                          value: 'import_markdown',
                          child: ListTile(
                            contentPadding: EdgeInsets.zero,
                            leading: Icon(Icons.file_upload_outlined),
                            title: Text('导入 Markdown'),
                          ),
                        ),
                      const PopupMenuDivider(),
                      const PopupMenuItem(
                        value: 'close',
                        child: ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(Icons.close),
                          title: Text('返回任务界面'),
                        ),
                      ),
                    ],
                    icon: const Icon(Icons.more_vert),
                  )
                else
                  IconButton(
                    tooltip: '返回任务界面',
                    onPressed: widget.onClose,
                    icon: const Icon(Icons.close),
                  ),
              ],
            ),
          ),
          if (_listMode != _MemoListMode.trash) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Row(
                children: [
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          _buildFolderSelector(),
                          const SizedBox(width: 8),
                          _buildTagSelector(),
                          const SizedBox(width: 8),
                          _buildSortSelector(),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton(
                    tooltip: '新建文件夹',
                    onPressed: () => _showCreateFolderDialog(),
                    icon: const Icon(Icons.create_new_folder_outlined),
                  ),
                ],
              ),
            ),
            if (_searchVisible)
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                child: TextField(
                  controller: _searchController,
                  focusNode: _searchFocusNode,
                  autofocus: true,
                  onChanged: (value) => _scheduleMemoFilter(),
                  decoration: InputDecoration(
                    prefixIcon: const Icon(Icons.search),
                    hintText: '搜索备忘录（解锁后可搜索隐私内容）',
                    isDense: true,
                    suffixIcon: IconButton(
                      tooltip: '收起搜索',
                      icon: const Icon(Icons.close),
                      onPressed: () {
                        setState(() {
                          _searchVisible = false;
                          _searchController.clear();
                        });
                        _applyMemoFilter();
                      },
                    ),
                  ),
                ),
              ),
          ],
          const SizedBox(height: 8),
          Expanded(
            child: memos.when(
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (error, _) => Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text('备忘录加载失败'),
                    const SizedBox(height: 8),
                    FilledButton.icon(
                      onPressed: _applyMemoFilter,
                      icon: const Icon(Icons.refresh),
                      label: const Text('重试'),
                    ),
                  ],
                ),
              ),
              data: (items) => _listMode == _MemoListMode.trash
                  ? _buildTrashList(_trashItems ?? const [])
                  : isMobile
                  ? _buildMobileMemoPane(items)
                  : Row(
                      children: [
                        SizedBox(
                          width: 320,
                          child: items.isEmpty
                              ? _buildEmptyState()
                              : ListView.builder(
                                  itemCount: items.length,
                                  itemBuilder: (context, index) =>
                                      _buildMemoTile(items[index]),
                                ),
                        ),
                        const VerticalDivider(width: 1),
                        Expanded(
                          child: _selectedId == null
                              ? const Center(child: Text('选择一篇备忘录开始编辑'))
                              : _MemoEditor(
                                  onUnlockFolder: _showUnlockFolderDialog,
                                  key: ValueKey(_selectedId),
                                  memoId: _selectedId!,
                                  viewMode: _viewMode,
                                  onBack: () =>
                                      setState(() => _selectedId = null),
                                  onViewModeChanged: _setViewMode,
                                  onTrash: () {
                                    setState(() => _selectedId = null);
                                    ref
                                        .read(memoProvider.notifier)
                                        .reloadCurrentView();
                                  },
                                ),
                        ),
                      ],
                    ),
            ),
          ),
        ],
      ),
    );
  }

  bool _handlePageKeyEvent(KeyEvent event) {
    if (!mounted || ModalRoute.of(context)?.isCurrent == false) return false;
    if (event is! KeyDownEvent) return false;
    final modified =
        HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isMetaPressed;
    if (modified && event.logicalKey == LogicalKeyboardKey.keyF) {
      _openSearch();
      return true;
    }
    if (modified && event.logicalKey == LogicalKeyboardKey.keyN) {
      _createMemoFromShortcut();
      return true;
    }
    return false;
  }

  void _handleHeaderMenu(String action) {
    switch (action) {
      case 'archive':
        _setListMode(
          _listMode == _MemoListMode.archived
              ? _MemoListMode.active
              : _MemoListMode.archived,
        );
      case 'vault':
        _toggleVault();
      case 'trash':
        _setListMode(
          _listMode == _MemoListMode.trash
              ? _MemoListMode.active
              : _MemoListMode.trash,
        );
      case 'advanced_create':
        _createMemoWithOptions(context);
      case 'import_markdown':
        _importMarkdown();
      case 'close':
        widget.onClose();
    }
  }

  Widget _buildEmptyState() {
    final archived = _listMode == _MemoListMode.archived;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              archived ? Icons.archive_outlined : Icons.note_add_outlined,
              size: 36,
              color: context.appColors.textSecondary,
            ),
            const SizedBox(height: 12),
            Text(archived ? '还没有已归档的备忘录' : '还没有备忘录'),
            if (!archived) ...[
              const SizedBox(height: 8),
              FilledButton.icon(
                onPressed: _createQuickMemo,
                icon: const Icon(Icons.add),
                label: const Text('新建备忘录'),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildFolderSelector() {
    return _buildFilterChip(
      key: _folderFilterKey,
      icon: Icons.folder_outlined,
      label: _currentFolderName,
      tooltip: '文件夹筛选：$_currentFolderName',
      maxLabelWidth: 160,
      onPressed: () async {
        final buttonContext = _folderFilterKey.currentContext;
        if (buttonContext == null) return;
        final value = await _showAnchoredMenu<String>(
          anchorContext: buttonContext,
          items: [
            const PopupMenuItem(
              value: '',
              child: Row(
                children: [
                  Icon(Icons.notes, size: 18),
                  SizedBox(width: 8),
                  Text('全部备忘录'),
                ],
              ),
            ),
            for (final folder in _folders)
              PopupMenuItem(
                value: folder['id'] as String,
                child: Row(
                  children: [
                    if (_folderHasLock(folder['id'] as String)) ...[
                      Icon(
                        _folderUnlocked(folder['id'] as String)
                            ? AppIcons.unlock
                            : AppIcons.lock,
                        size: 16,
                      ),
                      const SizedBox(width: 6),
                    ],
                    Expanded(
                      child: Text(
                        '${'　' * _folderDepth(folder['parentId'] as String?)}${folder['name'] ?? ''}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
            const PopupMenuDivider(),
            const PopupMenuItem(
              value: _manageFoldersAction,
              child: Row(
                children: [
                  Icon(Icons.drive_file_rename_outline, size: 18),
                  SizedBox(width: 8),
                  Text('管理文件夹'),
                ],
              ),
            ),
          ],
        );
        if (!mounted || value == null) return;
        if (value == _manageFoldersAction) {
          _showManageFoldersDialog();
          return;
        }
        setState(() => _selectedFolderId = value.isEmpty ? null : value);
        _applyMemoFilter();
      },
    );
  }

  Widget _buildTagSelector() {
    final selectedName = _selectedTagId == null
        ? '全部标签'
        : _tags
                  .where((tag) => tag['id'] == _selectedTagId)
                  .firstOrNull?['name']
                  ?.toString() ??
              '已删除标签';
    return _buildFilterChip(
      key: _tagFilterKey,
      icon: Icons.label_outline,
      label: selectedName,
      tooltip: '标签筛选：$selectedName',
      onPressed: () async {
        final buttonContext = _tagFilterKey.currentContext;
        if (buttonContext == null) return;
        final value = await _showAnchoredMenu<String>(
          anchorContext: buttonContext,
          items: [
            const PopupMenuItem(value: '', child: Text('全部标签')),
            for (final tag in _tags)
              PopupMenuItem(
                value: tag['id'] as String,
                child: Text(
                  tag['name'] as String? ?? '',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
          ],
        );
        if (!mounted || value == null) return;
        setState(() => _selectedTagId = value.isEmpty ? null : value);
        _applyMemoFilter();
      },
    );
  }

  Widget _buildSortSelector() {
    return _buildFilterChip(
      key: _sortFilterKey,
      icon: Icons.sort,
      label: _sortLabel(_sort),
      tooltip: '排序方式：${_sortLabel(_sort)}',
      onPressed: () async {
        final buttonContext = _sortFilterKey.currentContext;
        if (buttonContext == null) return;
        final value = await _showAnchoredMenu<MemoSortOption>(
          anchorContext: buttonContext,
          items: [
            for (final option in MemoSortOption.values)
              PopupMenuItem(value: option, child: Text(_sortLabel(option))),
          ],
        );
        if (!mounted || value == null) return;
        setState(() => _sort = value);
        _applyMemoFilter();
        try {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setString('memo_sort', value.storageValue);
        } catch (error) {
          if (!mounted) return;
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text('保存排序设置失败：$error')));
        }
      },
    );
  }

  Future<T?> _showAnchoredMenu<T>({
    required BuildContext anchorContext,
    required List<PopupMenuEntry<T>> items,
  }) {
    final anchor = anchorContext.findRenderObject();
    final overlay = Overlay.of(anchorContext).context.findRenderObject();
    if (anchor is! RenderBox || overlay is! RenderBox) {
      return Future<T?>.value();
    }
    final rect = Rect.fromPoints(
      anchor.localToGlobal(Offset.zero, ancestor: overlay),
      anchor.localToGlobal(
        anchor.size.bottomRight(Offset.zero),
        ancestor: overlay,
      ),
    );
    return showMenu<T>(
      context: anchorContext,
      position: RelativeRect.fromRect(rect, Offset.zero & overlay.size),
      items: items,
    );
  }

  Widget _buildFilterChip({
    required Key key,
    required IconData icon,
    required String label,
    required String tooltip,
    required VoidCallback onPressed,
    double maxLabelWidth = 140,
  }) {
    return Semantics(
      key: key,
      button: true,
      label: tooltip,
      onTap: onPressed,
      child: ExcludeSemantics(
        child: Tooltip(
          message: tooltip,
          child: OutlinedButton(
            onPressed: onPressed,
            style: OutlinedButton.styleFrom(
              foregroundColor: context.appColors.text,
              side: BorderSide(color: context.appColors.border),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              minimumSize: const Size(0, 36),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              visualDensity: VisualDensity.compact,
              shape: const StadiumBorder(),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 16),
                const SizedBox(width: 6),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: maxLabelWidth),
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13),
                  ),
                ),
                const Icon(Icons.arrow_drop_down, size: 18),
              ],
            ),
          ),
        ),
      ),
    );
  }

  String _sortLabel(MemoSortOption option) => switch (option) {
    MemoSortOption.updatedDesc => '最近修改',
    MemoSortOption.updatedAsc => '最早修改',
    MemoSortOption.titleAsc => '名称 A-Z',
    MemoSortOption.titleDesc => '名称 Z-A',
    MemoSortOption.createdDesc => '最近创建',
    MemoSortOption.createdAsc => '最早创建',
  };

  Future<void> _showCreateFolderDialog() async {
    final nameController = TextEditingController();
    String? parentId;
    final created = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('新建文件夹'),
          content: SizedBox(
            width: 360,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: nameController,
                  autofocus: true,
                  onSubmitted: (value) => Navigator.of(dialogContext).pop(true),
                  decoration: const InputDecoration(labelText: '文件夹名称'),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String?>(
                  initialValue: parentId,
                  decoration: const InputDecoration(labelText: '上级文件夹'),
                  items: [
                    const DropdownMenuItem(value: null, child: Text('不放入文件夹')),
                    for (final folder in _folders)
                      DropdownMenuItem(
                        value: folder['id'] as String,
                        child: Text(
                          '${'　' * _folderDepth(folder['parentId'] as String?)}${folder['name'] ?? ''}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: (value) => setDialogState(() => parentId = value),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('创建'),
            ),
          ],
        ),
      ),
    );
    if (created != true || !mounted) return;
    final name = nameController.text.trim();
    if (name.isEmpty) return;
    try {
      final folder = await ref
          .read(memoProvider.notifier)
          .createFolder(name, parentId: parentId);
      await _loadFolders();
      if (!mounted) return;
      setState(() => _selectedFolderId = folder['id'] as String);
      _applyMemoFilter();
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('文件夹创建失败：$error')));
    }
  }

  Future<void> _showManageFoldersDialog() async {
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('管理文件夹'),
          content: SizedBox(
            width: 380,
            height: 380,
            child: _folders.isEmpty
                ? const Center(child: Text('还没有文件夹'))
                : ListView.builder(
                    itemCount: _folders.length,
                    itemBuilder: (context, index) {
                      final folder = _folders[index];
                      final depth = _folderDepth(folder['parentId'] as String?);
                      return ListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Padding(
                          padding: EdgeInsets.only(left: depth * 16.0),
                          child: Text(
                            folder['name'] ?? '',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        leading: const Icon(Icons.folder_outlined, size: 18),
                        trailing: PopupMenuButton<String>(
                          onSelected: (action) async {
                            final id = folder['id'] as String;
                            final name = folder['name'] as String? ?? '';
                            if (action == 'rename') {
                              final newName = await _askText(
                                dialogContext,
                                '重命名文件夹',
                                '文件夹名称',
                                initialText: name,
                              );
                              if (newName == null || newName.trim().isEmpty) {
                                return;
                              }
                              try {
                                await ref
                                    .read(memoProvider.notifier)
                                    .renameFolder(id, newName.trim());
                              } catch (error) {
                                if (dialogContext.mounted) {
                                  ScaffoldMessenger.of(
                                    dialogContext,
                                  ).showSnackBar(
                                    SnackBar(content: Text('重命名失败：$error')),
                                  );
                                }
                                return;
                              }
                            } else if (action == 'lock_setup') {
                              final recoveryKey = await _showSetupFolderLockDialog(
                                dialogContext,
                                id,
                                name,
                              );
                              if (recoveryKey != null && mounted) {
                                setState(() {});
                                if (dialogContext.mounted) {
                                  await _showRecoveryKeyDisplayDialog(
                                    dialogContext,
                                    recoveryKey,
                                  );
                                }
                              }
                            } else if (action == 'lock_unlock') {
                              final ok = await _showUnlockFolderDialog(
                                dialogContext,
                                id,
                                name,
                              );
                              if (ok && mounted) setState(() {});
                            } else if (action == 'lock_lock') {
                              await ref
                                  .read(memoProvider.notifier)
                                  .lockFolder(id);
                              if (mounted) setState(() {});
                            } else if (action == 'lock_change') {
                              final changed = await _showChangeFolderLockDialog(
                                dialogContext,
                                id,
                                name,
                              );
                              if (changed && mounted) setState(() {});
                            } else if (action == 'lock_rotate') {
                              try {
                                final key = await ref
                                    .read(memoProvider.notifier)
                                    .rotateRecoveryKey(id);
                                if (mounted && dialogContext.mounted) {
                                  await _showRecoveryKeyDisplayDialog(
                                    dialogContext,
                                    key,
                                  );
                                }
                              } catch (error) {
                                if (dialogContext.mounted) {
                                  ScaffoldMessenger.of(dialogContext)
                                      .showSnackBar(
                                    SnackBar(content: Text('$error')),
                                  );
                                }
                              }
                            } else if (action == 'lock_remove') {
                              await _showRemoveFolderLockDialog(
                                dialogContext,
                                id,
                                name,
                              );
                            } else if (action == 'lock_escrow') {
                              await _showEscrowDialog(dialogContext, id, name);
                            } else if (action == 'delete') {
                              final confirmed = await showDialog<bool>(
                                context: dialogContext,
                                builder: (confirmContext) => AlertDialog(
                                  title: const Text('删除文件夹'),
                                  content: Text(
                                    '将删除文件夹“$name”。其中的备忘录会保留，之后可在“全部备忘录”中查看。',
                                  ),
                                  actions: [
                                    TextButton(
                                      onPressed: () =>
                                          Navigator.pop(confirmContext, false),
                                      child: const Text('取消'),
                                    ),
                                    FilledButton(
                                      onPressed: () =>
                                          Navigator.pop(confirmContext, true),
                                      child: const Text('删除'),
                                    ),
                                  ],
                                ),
                              );
                              if (confirmed != true) return;
                              await ref
                                  .read(memoProvider.notifier)
                                  .deleteFolder(id);
                              if (mounted && _selectedFolderId == id) {
                                setState(() => _selectedFolderId = null);
                                _applyMemoFilter();
                              }
                            }
                            final notifier = ref.read(memoProvider.notifier);
                            final folders = await notifier.loadFolders();
                            final locks = await notifier.loadLocksByFolder();
                            setDialogState(() => _folders = folders);
                            if (mounted) {
                              setState(() {
                                _folders = folders;
                                _locksByFolder = locks;
                              });
                            }
                          },
                          itemBuilder: (context) {
                            final hasLock = _folderHasLock(folder['id'] as String);
                            final unlocked = _folderUnlocked(folder['id'] as String);
                            return [
                              const PopupMenuItem(
                                value: 'rename',
                                child: Text('重命名'),
                              ),
                              if (!hasLock)
                                const PopupMenuItem(
                                  value: 'lock_setup',
                                  child: Text('设置文件夹密码'),
                                )
                              else ...[
                                if (!unlocked)
                                  const PopupMenuItem(
                                    value: 'lock_unlock',
                                    child: Text('解锁'),
                                  )
                                else
                                  const PopupMenuItem(
                                    value: 'lock_lock',
                                    child: Text('锁定'),
                                  ),
                                if (unlocked)
                                  const PopupMenuItem(
                                    value: 'lock_change',
                                    child: Text('更改密码'),
                                  ),
                                if (unlocked)
                                  const PopupMenuItem(
                                    value: 'lock_rotate',
                                    child: Text('重新生成恢复密钥'),
                                  ),
                                if (unlocked)
                                  const PopupMenuItem(
                                    value: 'lock_escrow',
                                    child: Text('账号托管找回…'),
                                  ),
                                if (unlocked)
                                  const PopupMenuItem(
                                    value: 'lock_remove',
                                    child: Text('移除密码'),
                                  ),
                              ],
                              const PopupMenuDivider(),
                              const PopupMenuItem(
                                value: 'delete',
                                child: Text('删除'),
                              ),
                            ];
                          },
                        ),
                      );
                    },
                  ),
          ),
          actions: [
            TextButton.icon(
              onPressed: () {
                Navigator.of(dialogContext).pop();
                _showCreateFolderDialog();
              },
              icon: const Icon(Icons.create_new_folder_outlined, size: 18),
              label: const Text('新建文件夹'),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('关闭'),
            ),
          ],
        ),
      ),
    );
  }

  /// 移动端单栏导航：未选中时全屏列表，选中后全屏编辑器。
  Widget _buildMobileMemoPane(List<Map<String, dynamic>> items) {
    if (_selectedId == null) {
      if (items.isEmpty) {
        return _buildEmptyState();
      }
      return ListView.builder(
        itemCount: items.length,
        itemBuilder: (context, index) => _buildMemoTile(items[index]),
      );
    }
    return _MemoEditor(
      onUnlockFolder: _showUnlockFolderDialog,
      key: ValueKey(_selectedId),
      memoId: _selectedId!,
      viewMode: _viewMode == _MemoViewMode.split
          ? _MemoViewMode.read
          : _viewMode,
      isMobile: true,
      onBack: () => setState(() => _selectedId = null),
      onViewModeChanged: _setViewMode,
      onTrash: () {
        setState(() => _selectedId = null);
        ref.read(memoProvider.notifier).reloadCurrentView();
      },
    );
  }

  Widget _buildMemoTile(Map<String, dynamic> memo) {
    final id = memo['id'] as String;
    final isPrivate = memo['isPrivate'] == true;
    final locked = memo['locked'] == true;
    final title = locked
        ? '已加密备忘录'
        : (memo['title'] as String? ?? '未命名备忘录');
    final pinned = memo['pinned'] == true;
    final folderName = memo['folderName'] as String?;
    final tagNames =
        (memo['tagNames'] as List?)
            ?.map((tag) => tag.toString())
            .where((tag) => tag.isNotEmpty)
            .toList() ??
        const <String>[];
    final rawBody = locked ? '' : memo['bodyMd'] as String? ?? '';
    final snippet = rawBody.replaceAll(RegExp(r'\s+'), ' ').trim();
    final metadata = <String>[
      _formatDate(memo['updatedAt'] as int?),
      if (folderName != null && folderName.isNotEmpty) folderName,
      if (tagNames.isNotEmpty) tagNames.take(2).map((tag) => '#$tag').join(' '),
    ].join(' · ');
    return ListTile(
      selected: _selectedId == id,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      leading: Icon(isPrivate ? AppIcons.lock : AppIcons.memo, size: 20),
      title: Row(
        children: [
          if (pinned) ...[
            Icon(
              Icons.push_pin,
              size: 12,
              color: Theme.of(context).colorScheme.primary,
            ),
            const SizedBox(width: 4),
          ],
          Expanded(
            child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
        ],
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (snippet.isNotEmpty)
            Text(snippet, maxLines: 1, overflow: TextOverflow.ellipsis),
          Text(metadata, maxLines: 1, overflow: TextOverflow.ellipsis),
        ],
      ),
      trailing: _listMode == _MemoListMode.archived
          ? IconButton(
              tooltip: '取消归档',
              icon: const Icon(Icons.unarchive_outlined),
              onPressed: () async {
                try {
                  await ref.read(memoProvider.notifier).unarchive(id);
                  if (!mounted) return;
                  ScaffoldMessenger.of(
                    context,
                  ).showSnackBar(const SnackBar(content: Text('备忘录已取消归档')));
                } catch (error) {
                  if (!mounted) return;
                  ScaffoldMessenger.of(
                    context,
                  ).showSnackBar(SnackBar(content: Text('取消归档失败：$error')));
                }
              },
            )
          : null,
      onTap: () => setState(() {
        _selectedId = id;
        _viewMode = _MemoViewMode.read;
      }),
    );
  }

  Widget _buildTrashList(List<Map<String, dynamic>> items) {
    if (items.isEmpty) {
      return const Center(child: Text('回收站是空的'));
    }
    return ListView.builder(
      itemCount: items.length,
      itemBuilder: (context, index) {
        final memo = items[index];
        return ListTile(
          leading: const Icon(Icons.delete_outline, size: 20),
          title: Text(
            memo['title'] as String? ?? '未命名备忘录',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Text('删除于 ${_formatDate(memo['updatedAt'] as int?)}'),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconButton(
                tooltip: '恢复',
                icon: const Icon(Icons.restore),
                onPressed: () async {
                  try {
                    await ref
                        .read(memoProvider.notifier)
                        .restore(memo['id'] as String);
                    await _loadTrash();
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(
                      context,
                    ).showSnackBar(const SnackBar(content: Text('备忘录已恢复')));
                  } catch (error) {
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(
                      context,
                    ).showSnackBar(SnackBar(content: Text('恢复失败：$error')));
                  }
                },
              ),
              IconButton(
                tooltip: '彻底删除',
                icon: const Icon(Icons.delete_forever),
                onPressed: () => _confirmPurge(memo),
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _loadTrash() async {
    try {
      final items = await ref.read(memoProvider.notifier).loadTrash();
      if (mounted) setState(() => _trashItems = items);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('加载回收站失败：$error')));
    }
  }

  Future<void> _confirmPurge(Map<String, dynamic> memo) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('彻底删除'),
        content: const Text('将物理删除这篇备忘录及其全部版本历史，此操作无法撤销。附件记录保留，可在容量管理中清理。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('彻底删除'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await ref.read(memoProvider.notifier).purge(memo['id'] as String);
      await _loadTrash();
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('备忘录已彻底删除')));
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('彻底删除失败：$error')));
    }
  }

  /// 头部锁按钮：有任一解锁会话时执行"全部锁定"；否则打开解锁流程
  /// （选择要解锁的加密文件夹）。
  Future<void> _toggleVault() async {
    if (_anyFolderUnlocked()) {
      await ref.read(memoProvider.notifier).lockAll();
      if (!mounted) return;
      setState(() {});
      return;
    }
    final unlockedAny = await _showUnlockLockedFolderSheet();
    if (unlockedAny && mounted) {
      setState(() {});
      ref.invalidate(memoProvider);
      _applyMemoFilter();
      // 解锁后立即清理上传队列中的私密附件。
      final failure = await MemoImageService.instance.flushUploadQueue();
      if (!mounted) return;
      if (failure != null) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('部分附件上传失败：\n$failure')));
      }
    }
  }

  /// 列出全部加密文件夹供选择解锁；全部解锁完成后返回 true。
  Future<bool> _showUnlockLockedFolderSheet() async {
    final lockedFolders = _folders
        .where((folder) => _folderHasLock(folder['id'] as String))
        .toList();
    if (lockedFolders.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('当前没有加密文件夹')));
      return false;
    }
    final pending = lockedFolders
        .where(
          (folder) =>
              !MemoCryptoService.instance.isFolderUnlocked(
                folder['id'] as String,
              ),
        )
        .toList();
    if (pending.isEmpty) return true;
    final folderId = await showDialog<String>(
      context: context,
      builder: (sheetContext) => SimpleDialog(
        title: const Text('解锁加密文件夹'),
        children: [
          for (final folder in pending)
            SimpleDialogOption(
              onPressed: () =>
                  Navigator.pop(sheetContext, folder['id'] as String),
              child: Row(
                children: [
                  const Icon(AppIcons.lock, size: 18),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      folder['name'] as String? ?? '未命名文件夹',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
    if (!mounted || folderId == null) return false;
    final folder = lockedFolders.firstWhere((f) => f['id'] == folderId);
    final ok = await _showUnlockFolderDialog(
      context,
      folderId,
      folder['name'] as String? ?? '未命名文件夹',
    );
    if (!ok) return false;
    // 还有其他锁定中的文件夹则继续引导。
    final stillLocked = _folders
        .where((f) => _folderHasLock(f['id'] as String))
        .where(
          (f) =>
              !MemoCryptoService.instance.isFolderUnlocked(f['id'] as String),
        )
        .toList();
    if (stillLocked.isNotEmpty && mounted) {
      await _showUnlockLockedFolderSheet();
    }
    return true;
  }

  /// 解锁单个文件夹：密码 / 恢复密钥 / 账号托管 三条路径。
  Future<bool> _showUnlockFolderDialog(
    BuildContext dialogContext,
    String folderId,
    String folderName,
  ) async {
    final notifier = ref.read(memoProvider.notifier);
    final controller = TextEditingController();
    var useRecoveryKey = false;
    var obscure = true;
    final ok = await showDialog<bool>(
      context: dialogContext,
      builder: (innerContext) => StatefulBuilder(
        builder: (innerContext, setDialogState) => AlertDialog(
          title: Text('解锁"$folderName"'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: controller,
                obscureText: obscure && !useRecoveryKey,
                autofocus: true,
                decoration: InputDecoration(
                  labelText: useRecoveryKey
                      ? '恢复密钥（52 位字符）'
                      : '文件夹密码（至少 4 个字符）',
                  suffixIcon: IconButton(
                    icon: Icon(
                      obscure ? Icons.visibility_off : Icons.visibility,
                    ),
                    onPressed: () =>
                        setDialogState(() => obscure = !obscure),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              TextButton(
                onPressed: () =>
                    setDialogState(() => useRecoveryKey = !useRecoveryKey),
                child: Text(
                  useRecoveryKey ? '改用文件夹密码' : '忘记密码？使用恢复密钥',
                ),
              ),
              if (!useRecoveryKey)
                TextButton(
                  onPressed: () async {
                    final escrowOk = await notifier.unlockFolderWithEscrow(
                      folderId,
                    );
                    if (!innerContext.mounted) return;
                    Navigator.pop(innerContext, escrowOk);
                    if (!escrowOk) {
                      ScaffoldMessenger.of(innerContext).showSnackBar(
                        const SnackBar(
                          content: Text(
                            '账号托管解锁失败（未开启托管或账号密码不符）',
                          ),
                        ),
                      );
                    }
                  },
                  child: const Text('使用账号托管解锁'),
                ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(innerContext, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(innerContext, true),
              child: const Text('解锁'),
            ),
          ],
        ),
      ),
    );
    if (ok != true || !mounted) return false;
    bool success;
    if (useRecoveryKey) {
      success = await notifier.unlockFolderWithRecoveryKey(
        folderId,
        controller.text,
      );
    } else {
      success = await notifier.unlockFolderWithPassword(
        folderId,
        controller.text,
      );
    }
    if (!mounted) return success;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(success ? '已解锁"$folderName"' : '解锁失败：密码或密钥不正确'),
      ),
    );
    return success;
  }

  /// 为文件夹设置锁密码（返回恢复密钥；取消返回 null）。
  Future<String?> _showSetupFolderLockDialog(
    BuildContext dialogContext,
    String folderId,
    String folderName,
  ) async {
    final passwordController = TextEditingController();
    final confirmController = TextEditingController();
    var obscure = true;
    final confirmed = await showDialog<bool>(
      context: dialogContext,
      builder: (innerContext) => StatefulBuilder(
        builder: (innerContext, setDialogState) => AlertDialog(
          title: Text('加密"$folderName"'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                '设置密码后，文件夹内全部备忘录（含标题）将立即加密，'
                '并随同步以密文存储。',
              ),
              const SizedBox(height: 12),
              TextField(
                controller: passwordController,
                obscureText: obscure,
                autofocus: true,
                decoration: InputDecoration(
                  labelText: '文件夹密码（至少 4 个字符）',
                  suffixIcon: IconButton(
                    icon: Icon(
                      obscure ? Icons.visibility_off : Icons.visibility,
                    ),
                    onPressed: () =>
                        setDialogState(() => obscure = !obscure),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: confirmController,
                obscureText: obscure,
                decoration: const InputDecoration(labelText: '确认密码'),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(innerContext, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(innerContext, true),
              child: const Text('加密文件夹'),
            ),
          ],
        ),
      ),
    );
    if (confirmed != true) return null;
    final password = passwordController.text;
    if (password.length < 4) {
      if (!dialogContext.mounted) return null;
      ScaffoldMessenger.of(dialogContext).showSnackBar(
        const SnackBar(content: Text('密码至少需要 4 个字符')),
      );
      return null;
    }
    if (password != confirmController.text) {
      if (!dialogContext.mounted) return null;
      ScaffoldMessenger.of(dialogContext).showSnackBar(
        const SnackBar(content: Text('两次输入的密码不一致')),
      );
      return null;
    }
    try {
      return await ref
          .read(memoProvider.notifier)
          .setupFolderLock(folderId, password);
    } catch (error) {
      if (!dialogContext.mounted) return null;
      ScaffoldMessenger.of(dialogContext).showSnackBar(
        SnackBar(content: Text('设置文件夹密码失败：$error')),
      );
      return null;
    }
  }

  Future<bool> _showChangeFolderLockDialog(
    BuildContext dialogContext,
    String folderId,
    String folderName,
  ) async {
    final newController = TextEditingController();
    final confirmController = TextEditingController();
    var obscure = true;
    final confirmed = await showDialog<bool>(
      context: dialogContext,
      builder: (innerContext) => StatefulBuilder(
        builder: (innerContext, setDialogState) => AlertDialog(
          title: Text('更改"$folderName"的密码'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: newController,
                obscureText: obscure,
                autofocus: true,
                decoration: InputDecoration(
                  labelText: '新密码（至少 4 个字符）',
                  suffixIcon: IconButton(
                    icon: Icon(
                      obscure ? Icons.visibility_off : Icons.visibility,
                    ),
                    onPressed: () =>
                        setDialogState(() => obscure = !obscure),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: confirmController,
                obscureText: obscure,
                decoration: const InputDecoration(labelText: '确认新密码'),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(innerContext, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(innerContext, true),
              child: const Text('确认修改'),
            ),
          ],
        ),
      ),
    );
    if (confirmed != true) return false;
    if (newController.text.length < 4) {
      if (!dialogContext.mounted) return false;
      ScaffoldMessenger.of(dialogContext).showSnackBar(
        const SnackBar(content: Text('密码至少需要 4 个字符')),
      );
      return false;
    }
    if (newController.text != confirmController.text) {
      if (!dialogContext.mounted) return false;
      ScaffoldMessenger.of(dialogContext).showSnackBar(
        const SnackBar(content: Text('两次输入的密码不一致')),
      );
      return false;
    }
    try {
      await ref
          .read(memoProvider.notifier)
          .changeFolderLockPassword(folderId, newController.text);
      if (!dialogContext.mounted) return true;
      ScaffoldMessenger.of(dialogContext).showSnackBar(
        const SnackBar(
          content: Text('密码已更改（内容密钥不变，密文无需重写）'),
        ),
      );
      return true;
    } catch (error) {
      if (!dialogContext.mounted) return false;
      ScaffoldMessenger.of(dialogContext).showSnackBar(
        SnackBar(content: Text('更改密码失败：$error')),
      );
      return false;
    }
  }

  Future<void> _showRemoveFolderLockDialog(
    BuildContext dialogContext,
    String folderId,
    String folderName,
  ) async {
    final confirmed = await showDialog<bool>(
      context: dialogContext,
      builder: (innerContext) => AlertDialog(
        title: Text('移除"$folderName"的密码'),
        content: const Text(
          '移除密码后，文件夹内全部备忘录将解密为普通备忘录。此操作需要文件夹处于解锁状态。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(innerContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(innerContext, true),
            child: const Text('移除密码'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      final converted = await ref
          .read(memoProvider.notifier)
          .removeFolderLock(folderId);
      if (mounted) setState(() {});
      if (!dialogContext.mounted) return;
      ScaffoldMessenger.of(dialogContext).showSnackBar(
        SnackBar(content: Text('已移除密码，$converted 条备忘录已解密为普通备忘录')),
      );
    } catch (error) {
      if (!dialogContext.mounted) return;
      ScaffoldMessenger.of(dialogContext).showSnackBar(
        SnackBar(content: Text('移除密码失败：$error')),
      );
    }
  }

  Future<void> _showEscrowDialog(
    BuildContext dialogContext,
    String folderId,
    String folderName,
  ) async {
    final notifier = ref.read(memoProvider.notifier);
    final escrowAvailable = await MemoEscrowService.isAvailable;
    if (!escrowAvailable) {
      if (!dialogContext.mounted) return;
      ScaffoldMessenger.of(dialogContext).showSnackBar(
        const SnackBar(
          content: Text(
            '账号托管需要：已登录同步账号，且服务器支持（升级服务端后可用）',
          ),
        ),
      );
      return;
    }
    final locks = await MemoDatabase.getLocks();
    final lock = locks.where((l) => l['folderId'] == folderId).firstOrNull;
    final escrowEnabled =
        lock != null &&
        (lock['escrowWrappedContentKey'] as String?)?.isNotEmpty == true;
    if (!dialogContext.mounted) return;
    final enable = await showDialog<bool>(
      context: dialogContext,
      builder: (innerContext) => AlertDialog(
        title: Text('"$folderName"的账号托管找回'),
        content: Text(
          escrowEnabled
              ? '当前已开启账号托管：忘记文件夹密码和恢复密钥时，可用同步账号密码解锁。是否关闭？'
              : '开启后，忘记文件夹密码和恢复密钥时，可用同步账号密码解锁。\n\n'
                  '注意：托管密文会随同步上传到服务器。服务器数据库泄露时，'
                  '攻击者可尝试离线猜测你的账号密码。建议仅在低敏感文件夹开启。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(innerContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(innerContext, true),
            child: Text(escrowEnabled ? '关闭托管' : '开启托管'),
          ),
        ],
      ),
    );
    if (enable != true) return;
    try {
      if (escrowEnabled) {
        await notifier.disableEscrow(folderId);
        if (!dialogContext.mounted) return;
        ScaffoldMessenger.of(dialogContext).showSnackBar(
          const SnackBar(content: Text('已关闭账号托管')),
        );
      } else {
        await notifier.enableEscrow(folderId);
        if (!dialogContext.mounted) return;
        ScaffoldMessenger.of(dialogContext).showSnackBar(
          const SnackBar(content: Text('已开启账号托管')),
        );
      }
    } catch (error) {
      if (!dialogContext.mounted) return;
      ScaffoldMessenger.of(dialogContext).showSnackBar(
        SnackBar(content: Text('账号托管操作失败：$error')),
      );
    }
  }

  /// 一次性展示恢复密钥（设置/轮换后调用）。
  Future<void> _showRecoveryKeyDisplayDialog(
    BuildContext dialogContext,
    String recoveryKey,
  ) async {
    await showDialog<void>(
      context: dialogContext,
      barrierDismissible: false,
      builder: (innerContext) => AlertDialog(
        title: const Text('请保存恢复密钥'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '这是唯一一次展示。忘记文件夹密码时，只能用它解锁。请复制并妥善保管：',
            ),
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Theme.of(dialogContext).colorScheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(8),
              ),
              child: SelectableText(
                recoveryKey,
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: recoveryKey));
              if (innerContext.mounted) {
                ScaffoldMessenger.of(
                  innerContext,
                ).showSnackBar(const SnackBar(content: Text('恢复密钥已复制')));
              }
            },
            child: const Text('复制'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(innerContext).pop(),
            child: const Text('我已保存'),
          ),
        ],
      ),
    );
  }

  Future<void> _createQuickMemo() async {
    try {
      final notifier = ref.read(memoProvider.notifier);
      if (_searchVisible || _searchController.text.isNotEmpty) {
        setState(() => _searchVisible = false);
        _searchController.clear();
        await notifier.refresh(
          query: '',
          folderId: _selectedFolderId,
          tagId: _selectedTagId,
          sort: _sort,
        );
      }
      final memo = await notifier.create(folderId: _selectedFolderId);
      if (!mounted) return;
      setState(() {
        _selectedId = memo['id'] as String;
        _viewMode = _MemoViewMode.edit;
      });
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('新建备忘录失败：$error')));
    }
  }

  Future<void> _importMarkdown() async {
    try {
      final result = await FilePicker.pickFiles(
        dialogTitle: '导入 Markdown 备忘录',
        type: FileType.custom,
        allowedExtensions: const ['md', 'markdown'],
        allowMultiple: false,
        withData: kIsWeb,
      );
      if (result == null || result.files.isEmpty) return;
      final file = result.files.single;
      if (file.size > MemoMarkdownTransferService.maxImportBytes) {
        throw const FormatException('Markdown 文件超过 5 MB');
      }
      final bytes =
          file.bytes ??
          (file.path == null
              ? throw const FormatException('无法读取 Markdown 文件内容')
              : await File(file.path!).readAsBytes());
      final imported = MemoMarkdownTransferService.decodeImport(
        file.name,
        bytes,
      );
      final memo = await ref
          .read(memoProvider.notifier)
          .create(
            title: imported.title,
            bodyMd: imported.body,
            folderId: _selectedFolderId,
          );
      if (!mounted) return;
      setState(() {
        _selectedId = memo['id'] as String;
        _viewMode = _MemoViewMode.read;
      });
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Markdown 已导入')));
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('导入 Markdown 失败：$error')));
    }
  }

  Future<void> _createMemoWithOptions(BuildContext context) async {
    final titleController = TextEditingController();
    final bodyController = TextEditingController();
    var isPrivate = false;
    var encryptTitle = false;
    var aiAllowed = false;
    String? folderId;
    final created = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('新建备忘录'),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: titleController,
                  decoration: const InputDecoration(labelText: '标题'),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: bodyController,
                  maxLines: 5,
                  decoration: const InputDecoration(labelText: 'Markdown 内容'),
                ),
                const SizedBox(height: 8),
                FutureBuilder<List<Map<String, dynamic>>>(
                  future: ref.read(memoProvider.notifier).loadFolders(),
                  builder: (context, snapshot) {
                    final folders = snapshot.data ?? const [];
                    return Row(
                      children: [
                        Expanded(
                          child: DropdownButtonFormField<String?>(
                            initialValue: folderId,
                            decoration: InputDecoration(
                              labelText: encryptTitle
                                  ? '所属文件夹（加密标题时隐藏）'
                                  : '所属文件夹',
                              isDense: true,
                            ),
                            items: [
                              const DropdownMenuItem(
                                value: null,
                                child: Text('不放入文件夹'),
                              ),
                              for (final folder in folders)
                                DropdownMenuItem(
                                  value: folder['id'] as String,
                                  child: Text(folder['name'] as String? ?? ''),
                                ),
                            ],
                            onChanged: encryptTitle
                                ? null
                                : (value) =>
                                      setDialogState(() => folderId = value),
                          ),
                        ),
                        IconButton(
                          tooltip: '新建文件夹',
                          icon: const Icon(Icons.create_new_folder_outlined),
                          onPressed: encryptTitle
                              ? null
                              : () async {
                                  final name = await _askText(
                                    dialogContext,
                                    '新建文件夹',
                                    '文件夹名称',
                                  );
                                  if (name == null || name.trim().isEmpty) {
                                    return;
                                  }
                                  try {
                                    final folder = await ref
                                        .read(memoProvider.notifier)
                                        .createFolder(name.trim());
                                    setDialogState(
                                      () => folderId = folder['id'] as String,
                                    );
                                  } catch (error) {
                                    if (dialogContext.mounted) {
                                      ScaffoldMessenger.of(
                                        dialogContext,
                                      ).showSnackBar(
                                        SnackBar(
                                          content: Text('文件夹创建失败：$error'),
                                        ),
                                      );
                                    }
                                  }
                                },
                        ),
                      ],
                    );
                  },
                ),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  value: isPrivate,
                  onChanged: (value) => setDialogState(() {
                    isPrivate = value == true;
                    if (!isPrivate) encryptTitle = false;
                  }),
                  title: const Text('设为隐私备忘录'),
                ),
                if (isPrivate)
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    value: encryptTitle,
                    onChanged: (value) => setDialogState(() {
                      encryptTitle = value == true;
                      if (encryptTitle) folderId = null;
                    }),
                    title: const Text('同时加密标题（隐藏文件夹和标签关系）'),
                  ),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  value: aiAllowed,
                  onChanged: (value) =>
                      setDialogState(() => aiAllowed = value == true),
                  title: const Text('允许 AI 助手读取本篇内容'),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () async {
                try {
                  final memo = await ref
                      .read(memoProvider.notifier)
                      .create(
                        title: titleController.text.trim().isEmpty
                            ? '未命名备忘录'
                            : titleController.text.trim(),
                        bodyMd: bodyController.text,
                        folderId: folderId,
                        isPrivate: isPrivate,
                        encryptTitle: encryptTitle,
                        aiAllowed: aiAllowed,
                      );
                  setState(() {
                    _selectedId = memo['id'] as String;
                    _viewMode = _MemoViewMode.edit;
                  });
                  if (dialogContext.mounted) Navigator.pop(dialogContext, true);
                } catch (error) {
                  if (dialogContext.mounted) {
                    ScaffoldMessenger.of(
                      dialogContext,
                    ).showSnackBar(SnackBar(content: Text('$error')));
                  }
                }
              },
              child: const Text('创建'),
            ),
          ],
        ),
      ),
    );
    titleController.dispose();
    bodyController.dispose();
    if (created == true && mounted) setState(() {});
  }

  Future<String?> _askText(
    BuildContext dialogContext,
    String title,
    String label, {
    String? initialText,
  }) async {
    final controller = TextEditingController(text: initialText);
    final result = await showDialog<String>(
      context: dialogContext,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: TextField(
          controller: controller,
          autofocus: true,
          onSubmitted: (value) => Navigator.pop(context, value),
          decoration: InputDecoration(labelText: label),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    controller.dispose();
    return result;
  }

  static String _formatDate(int? timestamp) => formatMemoDate(timestamp);
}

String formatMemoDate(int? timestamp) {
  if (timestamp == null) return '';
  final date = DateTime.fromMillisecondsSinceEpoch(timestamp);
  return '${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';
}

class _MemoEditor extends ConsumerStatefulWidget {
  const _MemoEditor({
    super.key,
    required this.memoId,
    required this.viewMode,
    required this.onViewModeChanged,
    required this.onTrash,
    required this.onUnlockFolder,
    this.isMobile = false,
    this.onBack,
  });

  final String memoId;
  final _MemoViewMode viewMode;
  final ValueChanged<_MemoViewMode> onViewModeChanged;
  final VoidCallback onTrash;
  final Future<bool> Function(
    BuildContext dialogContext,
    String folderId,
    String folderName,
  ) onUnlockFolder;
  final bool isMobile;
  final VoidCallback? onBack;

  @override
  ConsumerState<_MemoEditor> createState() => _MemoEditorState();
}

class _MemoEditorState extends ConsumerState<_MemoEditor>
    with WidgetsBindingObserver {
  final _titleController = TextEditingController();
  final _bodyController = TextEditingController();
  /// 粘贴去重锁：PasteTextIntent 与 ClipboardEvents 双投时只生效一次。
  final _clipboardGuard = MemoClipboardService();
  late final FocusNode _titleFocusNode;
  late final FocusNode _bodyFocusNode;
  final _editorScrollController = ScrollController();
  final _previewScrollController = ScrollController();
  final _previewText = ValueNotifier<String>('');
  Timer? _previewDebounce;
  Timer? _autoSaveTimer;
  Timer? _draftTimer;
  Future<void> _draftWriteQueue = Future<void>.value();
  String? _savedTitle;
  String? _savedBody;
  _AutoSaveStatus _autoSaveStatus = _AutoSaveStatus.none;
  DateTime? _lastSavedAt;
  DateTime? _lastAutoVersionAt;
  int? _knownUpdatedAt;
  _ExternalMemoChange? _externalChange;
  bool _syncingScroll = false;
  bool _loaded = false;
  bool _saving = false;
  bool _draftChecked = false;
  bool _draftWriteErrorShown = false;
  bool _autoSaveEnabled = true;
  bool _draggingImage = false;
  bool _isPrivateMemo = false;
  int _autoSaveDelayMs = 2500;
  late final MemoNotifier _memoNotifier;
  late final void Function(ClipboardReadEvent) _pasteListener;

  @override
  void initState() {
    super.initState();
    _titleFocusNode = FocusNode();
    _bodyFocusNode = FocusNode();
    _memoNotifier = ref.read(memoProvider.notifier);
    HardwareKeyboard.instance.addHandler(_handleEditorKeyEvent);
    WidgetsBinding.instance.addObserver(this);
    _bodyController.addListener(_onContentChanged);
    _titleController.addListener(_onTitleChanged);
    _pasteListener = _handleWebPaste;
    ClipboardEvents.instance?.registerPasteEventListener(_pasteListener);
    _loadAutoSaveSettings();
    _loadLastAutoVersion();
    _editorScrollController.addListener(() => _syncScroll(fromEditor: true));
    _previewScrollController.addListener(() => _syncScroll(fromEditor: false));
  }

  void _onContentChanged() {
    _schedulePreviewUpdate();
    _scheduleAutoSave();
    _scheduleDraftWrite();
  }

  void _onTitleChanged() {
    _scheduleAutoSave();
    _scheduleDraftWrite();
  }

  bool get _isDirty =>
      _titleController.text != (_savedTitle ?? '') ||
      _bodyController.text != (_savedBody ?? '');

  /// 停止输入后自动保存；自动版本至少间隔 5 分钟，避免高频输入占满历史。
  void _scheduleAutoSave() {
    if (!_autoSaveEnabled || !_isDirty || _externalChange != null) return;
    _autoSaveTimer?.cancel();
    _autoSaveTimer = Timer(Duration(milliseconds: _autoSaveDelayMs), () async {
      final now = DateTime.now();
      final snapshot =
          _lastAutoVersionAt == null ||
          now.difference(_lastAutoVersionAt!) >= const Duration(minutes: 5);
      final saved = await _performSave(
        snapshot: snapshot,
        manual: false,
        source: 'auto',
      );
      if (saved && snapshot) _lastAutoVersionAt = now;
    });
  }

  Future<void> _loadLastAutoVersion() async {
    try {
      final latest = await MemoDatabase.getLatestVersion(
        widget.memoId,
        source: 'auto',
      );
      final createdAt = latest?['createdAt'] as int?;
      if (createdAt != null) {
        _lastAutoVersionAt = DateTime.fromMillisecondsSinceEpoch(createdAt);
      }
    } catch (_) {
      // 历史读取失败不阻塞编辑；保存失败时仍会在状态区提示。
    }
  }

  void _scheduleDraftWrite() {
    if (!_loaded || !_isDirty) return;
    _draftTimer?.cancel();
    _draftTimer = Timer(
      const Duration(milliseconds: 300),
      () => unawaited(_writeDraftNow()),
    );
  }

  /// 当前备忘录所属锁的会话密钥；未解锁返回 null。
  Uint8List? _currentMemoKey() {
    final folderId = _currentMemo?['folderId'] as String?;
    return MemoCryptoService.instance.keyForMemoFolder(folderId);
  }

  String _decryptMemoPayload(String envelope) {
    final key = _currentMemoKey();
    if (key == null) throw StateError('请先解锁文件夹');
    return MemoCryptoService.instance.decryptTextWithKey(envelope, key);
  }

  Future<void> _writeDraftNow({bool reportError = true}) async {
    if (!_loaded || !_isDirty) return;
    late final String encoded;
    try {
      final title = _titleController.text;
      final body = _bodyController.text;
      final draftKey = _currentMemoKey();
      if (_isPrivateMemo && draftKey == null) {
        // 锁定状态下不写加密草稿。
        return;
      }
      final data = _isPrivateMemo
          ? {
              'private': true,
              'savedAt': DateTime.now().millisecondsSinceEpoch,
              'payload': MemoCryptoService.instance.encryptTextWithKey(
                encodeMemoPrivatePayload(title: title, bodyMd: body),
                draftKey!,
              ),
            }
          : {
              'private': false,
              'savedAt': DateTime.now().millisecondsSinceEpoch,
              'title': title,
              'body': body,
            };
      encoded = jsonEncode(data);
    } catch (error) {
      _reportDraftWriteError(error, reportError: reportError);
      return;
    }
    _draftWriteQueue = _draftWriteQueue.then((_) async {
      try {
        await writeMemoDraft(widget.memoId, encoded);
        _draftWriteErrorShown = false;
      } catch (error) {
        _reportDraftWriteError(error, reportError: reportError);
      }
    });
    await _draftWriteQueue;
  }

  void _reportDraftWriteError(Object error, {required bool reportError}) {
    if (mounted && reportError && !_draftWriteErrorShown) {
      _draftWriteErrorShown = true;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('恢复草稿保存失败：$error')));
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.detached ||
        state == AppLifecycleState.hidden) {
      _draftTimer?.cancel();
      unawaited(_writeDraftNow(reportError: false));
    }
  }

  Future<void> _clearDraft({bool reportError = true}) async {
    try {
      await _draftWriteQueue;
      await clearMemoDraft(widget.memoId);
    } catch (error) {
      if (mounted && reportError) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('恢复草稿清理失败：$error')));
      }
    }
  }

  Future<void> _checkDraft(bool isPrivate) async {
    if (_draftChecked) return;
    _draftChecked = true;
    try {
      final raw = await readMemoDraft(widget.memoId);
      if (raw == null || raw.isEmpty) return;
      final data = jsonDecode(raw) as Map<String, dynamic>;
      String title;
      String body;
      if (data['private'] == true) {
        if (!isPrivate) {
          await _clearDraft();
          return;
        }
        final decoded = decodeMemoPrivatePayload(
          _decryptMemoPayload(data['payload'] as String),
        );
        title = decoded.title;
        body = decoded.bodyMd;
      } else {
        title = data['title'] as String? ?? '';
        body = data['body'] as String? ?? '';
      }
      if (title == _savedTitle && body == _savedBody) {
        await _clearDraft();
        return;
      }
      if (!mounted) return;
      final savedAt = data['savedAt'] as int?;
      final storedTitle = (_savedTitle ?? '').trim();
      final draftTitle = title.trim();
      final savedSnippet = (_savedBody ?? '')
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();
      final draftSnippet = body.replaceAll(RegExp(r'\s+'), ' ').trim();
      final restore = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('检测到未保存的草稿'),
          content: SizedBox(
            width: 560,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (savedAt != null)
                  Text(
                    '草稿时间：${formatMemoDate(savedAt)}',
                    style: TextStyle(color: context.appColors.textSecondary),
                  ),
                const SizedBox(height: 12),
                Text(
                  draftTitle.isEmpty ? '未命名备忘录' : draftTitle,
                  style: Theme.of(context).textTheme.titleMedium,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 6),
                Text(
                  draftSnippet.isEmpty ? '（正文为空）' : draftSnippet,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                ),
                if (savedSnippet.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text(
                    '当前已保存：$savedSnippet',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: context.appColors.textSecondary,
                    ),
                  ),
                ],
                const SizedBox(height: 16),
                OutlinedButton.icon(
                  onPressed: () => _showContentDiff(
                    title: '草稿与已保存内容比较',
                    beforeLabel: storedTitle.isEmpty ? '已保存内容' : storedTitle,
                    before: _savedBody ?? '',
                    afterLabel: draftTitle.isEmpty ? '恢复草稿' : draftTitle,
                    after: body,
                  ),
                  icon: const Icon(Icons.difference_outlined),
                  label: const Text('查看差异'),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('丢弃'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('恢复'),
            ),
          ],
        ),
      );
      if (!mounted) return;
      if (restore == true) {
        _titleController.text = title;
        _bodyController.text = body;
        _previewText.value = body;
        _scheduleAutoSave();
      } else {
        await _clearDraft();
      }
    } catch (error) {
      await _clearDraft(reportError: false);
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('草稿恢复失败：$error')));
      }
    }
  }

  Future<void> _loadAutoSaveSettings() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      setState(() {
        _autoSaveEnabled = prefs.getBool('memo_auto_save_enabled') ?? true;
        _autoSaveDelayMs = prefs.getInt('memo_auto_save_delay_ms') ?? 2500;
      });
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('读取自动保存设置失败：$error')));
      }
    }
  }

  Future<void> _showAutoSaveSettings() async {
    var enabled = _autoSaveEnabled;
    var delay = _autoSaveDelayMs;
    final result = await showDialog<(bool, int)>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('自动保存设置'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('启用自动保存'),
                value: enabled,
                onChanged: (value) => setDialogState(() => enabled = value),
              ),
              DropdownButtonFormField<int>(
                initialValue: delay,
                decoration: const InputDecoration(labelText: '保存延迟'),
                items: const [1000, 2500, 5000, 10000]
                    .map(
                      (value) => DropdownMenuItem(
                        value: value,
                        child: Text('${value / 1000} 秒'),
                      ),
                    )
                    .toList(),
                onChanged: (value) =>
                    setDialogState(() => delay = value ?? 2500),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, (enabled, delay)),
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
    if (result == null || !mounted) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('memo_auto_save_enabled', result.$1);
      await prefs.setInt('memo_auto_save_delay_ms', result.$2);
      if (!mounted) return;
      setState(() {
        _autoSaveEnabled = result.$1;
        _autoSaveDelayMs = result.$2;
      });
    } catch (error) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('保存自动保存设置失败：$error')));
    }
  }

  Future<bool> _performSave({
    required bool snapshot,
    required bool manual,
    String source = 'manual',
    bool force = false,
  }) async {
    if (_saving || (!_isDirty && !force)) {
      if (manual && mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('没有需要保存的修改')));
      }
      return false;
    }
    _saving = true;
    _draftTimer?.cancel();
    if (mounted) setState(() => _autoSaveStatus = _AutoSaveStatus.saving);
    final title = _titleController.text;
    final body = _bodyController.text;
    try {
      await ref
          .read(memoProvider.notifier)
          .updateMemo(
            widget.memoId,
            title: title,
            bodyMd: body,
            snapshot: snapshot,
            snapshotSource: source,
          );
      _savedTitle = title;
      _savedBody = body;
      final contentStillCurrent =
          _titleController.text == title && _bodyController.text == body;
      if (contentStillCurrent) {
        await _clearDraft();
      } else {
        await _writeDraftNow();
      }
      if (!mounted) return true;
      setState(() {
        _autoSaveStatus = contentStillCurrent
            ? _AutoSaveStatus.saved
            : _AutoSaveStatus.none;
        _lastSavedAt = DateTime.now();
      });
      if (manual) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('备忘录已保存')));
      }
      SyncService.triggerBackgroundSync();
      return true;
    } catch (error) {
      if (!mounted) return false;
      setState(() => _autoSaveStatus = _AutoSaveStatus.error);
      if (manual) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('保存失败：$error')));
      }
      return false;
    } finally {
      _saving = false;
      if (mounted) {
        setState(() {});
        if (_isDirty) _scheduleAutoSave();
      }
    }
  }

  Widget _buildSaveStatus(Map<String, dynamic> memo) {
    if (_isDirty && !_autoSaveEnabled) {
      return Tooltip(
        message: '自动保存已关闭，离开后将保留恢复草稿，但不会更新正式内容',
        child: InkWell(
          onTap: _showAutoSaveSettings,
          child: const Text(
            '未保存 · 自动保存已关闭',
            style: TextStyle(fontSize: 11, color: Colors.orange),
          ),
        ),
      );
    }
    switch (_autoSaveStatus) {
      case _AutoSaveStatus.saving:
        return const Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 10,
              height: 10,
              child: CircularProgressIndicator(strokeWidth: 1.5),
            ),
            SizedBox(width: 6),
            Text('正在保存…', style: TextStyle(fontSize: 11)),
          ],
        );
      case _AutoSaveStatus.saved:
        return ValueListenableBuilder<SyncActivity>(
          valueListenable: SyncService.syncActivityListenable,
          builder: (context, activity, _) {
            final updatedAt = memo['updatedAt'] as int? ?? 0;
            final synced =
                SyncService.isLoggedIn &&
                updatedAt <= SyncService.memoLastSyncTime;
            final time = _lastSavedAt;
            final localLabel = time == null
                ? '已保存到本机'
                : '已保存到本机 ${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';
            final cloudLabel = !SyncService.isLoggedIn
                ? '未启用云同步'
                : synced
                ? '已同步'
                : activity == SyncActivity.syncing
                ? '正在同步…'
                : activity == SyncActivity.error
                ? '同步失败'
                : '等待同步';
            return Text(
              '$localLabel · $cloudLabel',
              style: TextStyle(
                fontSize: 11,
                color: activity == SyncActivity.error
                    ? Colors.red
                    : context.appColors.textSecondary,
              ),
            );
          },
        );
      case _AutoSaveStatus.error:
        return GestureDetector(
          onTap: () =>
              _performSave(snapshot: false, manual: false, source: 'auto'),
          child: const Text(
            '保存失败 · 点击重试',
            style: TextStyle(fontSize: 11, color: Colors.red),
          ),
        );
      case _AutoSaveStatus.none:
        return const SizedBox.shrink();
    }
  }

  /// 输入防抖后刷新预览面板，避免每次按键都重新解析 Markdown。
  void _schedulePreviewUpdate() {
    _previewDebounce?.cancel();
    _previewDebounce = Timer(const Duration(milliseconds: 150), () {
      _previewText.value = _bodyController.text;
    });
  }

  /// 分屏模式下按滚动比例双向同步编辑区和预览区。
  void _syncScroll({required bool fromEditor}) {
    if (_syncingScroll) return;
    final source = fromEditor
        ? _editorScrollController
        : _previewScrollController;
    final target = fromEditor
        ? _previewScrollController
        : _editorScrollController;
    if (!source.hasClients || !target.hasClients) return;
    final sourceMax = source.position.maxScrollExtent;
    final targetMax = target.position.maxScrollExtent;
    if (sourceMax <= 0 || targetMax <= 0) return;
    _syncingScroll = true;
    target.jumpTo(
      (source.offset / sourceMax * targetMax).clamp(0.0, targetMax),
    );
    _syncingScroll = false;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _draftTimer?.cancel();
    unawaited(_writeDraftNow(reportError: false));
    // 离开编辑器时冲刷未保存内容，并留下一个自动恢复版本。
    if (_isDirty && _autoSaveEnabled && !_saving) {
      _memoNotifier
          .updateMemo(
            widget.memoId,
            title: _titleController.text,
            bodyMd: _bodyController.text,
            snapshot: true,
            snapshotSource: 'auto',
          )
          .then((_) => _clearDraft(reportError: false))
          .catchError((Object _) {});
    }
    _autoSaveTimer?.cancel();
    _bodyController.removeListener(_onContentChanged);
    _titleController.removeListener(_onTitleChanged);
    _titleController.dispose();
    _bodyController.dispose();
    _titleFocusNode.dispose();
    _bodyFocusNode.dispose();
    ClipboardEvents.instance?.unregisterPasteEventListener(_pasteListener);
    _editorScrollController.dispose();
    _previewScrollController.dispose();
    _previewText.dispose();
    HardwareKeyboard.instance.removeHandler(_handleEditorKeyEvent);
    super.dispose();
  }

  Map<String, dynamic>? get _currentMemo => ref
      .watch(memoProvider)
      .valueOrNull
      ?.where((m) => m['id'] == widget.memoId)
      .firstOrNull;

  @override
  Widget build(BuildContext context) {
    final memo = _currentMemo;
    if (memo == null) return const SizedBox.shrink();
    final isPrivate = memo['isPrivate'] == true;
    _isPrivateMemo = isPrivate;
    final locked = memo['locked'] == true;
    if (locked) {
      final folderId = memo['folderId'] as String? ?? '';
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('该备忘录所在文件夹已加密'),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: () async {
                final ok = await widget.onUnlockFolder(
                  context,
                  folderId,
                  '加密文件夹',
                );
                if (ok && mounted) setState(() {});
              },
              icon: const Icon(AppIcons.unlock),
              label: const Text('解锁文件夹'),
            ),
          ],
        ),
      );
    }
    if (!_loaded) {
      _loaded = true;
      var title = memo['title'] as String? ?? '';
      var body = memo['bodyMd'] as String? ?? '';
      if (isPrivate) {
        final encrypted = memo['encryptedPayload'] as String?;
        if (encrypted != null && encrypted.isNotEmpty) {
          try {
            final decoded = decodeMemoPrivatePayload(
              _decryptMemoPayload(encrypted),
            );
            title = decoded.title;
            body = decoded.bodyMd;
          } catch (_) {
            // 密文损坏时保持空白编辑器，保存前由 provider 阻止覆盖。
          }
        }
      }
      _titleController.text = title;
      _bodyController.text = body;
      _previewText.value = body;
      _savedTitle = title;
      _savedBody = body;
      _knownUpdatedAt = memo['updatedAt'] as int?;
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _checkDraft(isPrivate),
      );
    } else {
      _detectExternalChange(memo, isPrivate);
    }
    return Focus(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
        child: Column(
          children: [
            Row(
              children: [
                if (widget.isMobile)
                  IconButton(
                    tooltip: '返回备忘录列表',
                    onPressed: _returnToList,
                    icon: const Icon(Icons.arrow_back),
                  ),
                Expanded(
                  child: TextField(
                    controller: _titleController,
                    focusNode: _titleFocusNode,
                    readOnly: widget.viewMode == _MemoViewMode.read,
                    decoration: const InputDecoration(
                      hintText: '标题',
                      border: InputBorder.none,
                    ),
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                ),
                if (!widget.isMobile) ...[
                  _buildSaveStatus(memo),
                  const SizedBox(width: 4),
                ],
                if (!widget.isMobile)
                  IconButton(
                    tooltip: '插入图片',
                    onPressed: _insertImage,
                    icon: const Icon(Icons.image_outlined),
                  ),
                if (!widget.isMobile)
                  IconButton(
                    tooltip: '附件管理',
                    onPressed: _showAttachmentsDialog,
                    icon: const Icon(Icons.attach_file),
                  ),
                IconButton(
                  tooltip: '更多操作',
                  onPressed: () => _showMoreMenu(memo),
                  icon: const Icon(Icons.more_vert),
                ),
                SegmentedButton<_MemoViewMode>(
                  segments: [
                    const ButtonSegment(
                      value: _MemoViewMode.read,
                      icon: Icon(Icons.menu_book_outlined, size: 18),
                      tooltip: '阅读',
                    ),
                    const ButtonSegment(
                      value: _MemoViewMode.edit,
                      icon: Icon(Icons.edit_outlined, size: 18),
                      tooltip: '编辑 Markdown',
                    ),
                    if (!widget.isMobile)
                      const ButtonSegment(
                        value: _MemoViewMode.split,
                        icon: Icon(Icons.vertical_split_outlined, size: 18),
                        tooltip: '分屏编辑与预览',
                      ),
                  ],
                  selected: {widget.viewMode},
                  showSelectedIcon: false,
                  onSelectionChanged: (selection) =>
                      widget.onViewModeChanged(selection.first),
                  style: const ButtonStyle(
                    visualDensity: VisualDensity.compact,
                  ),
                ),
                IconButton(
                  tooltip: '保存',
                  onPressed: _saving ? null : _save,
                  icon: const Icon(Icons.save_outlined),
                ),
              ],
            ),
            if (widget.isMobile)
              Align(
                alignment: Alignment.centerRight,
                child: Padding(
                  padding: const EdgeInsets.only(right: 4, bottom: 4),
                  child: _buildSaveStatus(memo),
                ),
              ),
            const Divider(height: 1),
            if (_externalChange != null) _buildExternalChangeBanner(),
            Expanded(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  const wideBreakpoint = 1000.0;
                  final wide = constraints.maxWidth >= wideBreakpoint;
                  final editorPane = DropTarget(
                    enable: widget.viewMode != _MemoViewMode.read,
                    onDragEntered: (_) => setState(() => _draggingImage = true),
                    onDragExited: (_) => setState(() => _draggingImage = false),
                    onDragDone: (details) {
                      setState(() => _draggingImage = false);
                      unawaited(_insertDroppedImages(details.files));
                    },
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        // 正文粘贴唯一入口：接管 PasteTextIntent（Ctrl+V 与右键
                        // 菜单粘贴都走这里），框架默认粘贴被覆盖，不再二次写入。
                        // EditableText 内部的 PasteTextIntent 是 overridable 的，
                        // 外层 Actions 优先。标题框不包，保持原生粘贴。
                        //
                        // 注意：右键菜单按钮在 Overlay 中，其 context 向上找不到
                        // 这里包的 Actions，会退回框架默认粘贴（只贴纯文本）。
                        // 因此用 contextMenuBuilder 把菜单里的「粘贴」显式接到
                        // _pasteIntoBody，保证唯一管道。
                        Actions(
                          actions: {
                            PasteTextIntent: CallbackAction<PasteTextIntent>(
                              onInvoke: (intent) {
                                unawaited(_pasteIntoBody());
                                return null;
                              },
                            ),
                          },
                          child: TextField(
                            focusNode: _bodyFocusNode,
                            controller: _bodyController,
                            scrollController: _editorScrollController,
                            expands: true,
                            maxLines: null,
                            minLines: null,
                            textAlignVertical: TextAlignVertical.top,
                            contextMenuBuilder: (context, editableTextState) {
                              final items = editableTextState
                                  .contextMenuButtonItems
                                  .map((item) {
                                if (item.type == ContextMenuButtonType.paste) {
                                  return ContextMenuButtonItem(
                                    type: item.type,
                                    label: item.label,
                                    onPressed: () {
                                      ContextMenuController.removeAny();
                                      unawaited(_pasteIntoBody());
                                    },
                                  );
                                }
                                return item;
                              }).toList();
                              return AdaptiveTextSelectionToolbar.buttonItems(
                                anchors: editableTextState.contextMenuAnchors,
                                buttonItems: items,
                              );
                            },
                            decoration: const InputDecoration(
                              hintText: '使用 Markdown 编写内容，可粘贴或拖入图片',
                              border: InputBorder.none,
                              contentPadding: EdgeInsets.all(16),
                            ),
                          ),
                        ),
                        if (_draggingImage)
                          IgnorePointer(
                            child: ColoredBox(
                              color: context.appColors.accent.withValues(
                                alpha: 0.12,
                              ),
                              child: Center(
                                child: Text(
                                  '松开以插入图片',
                                  style: TextStyle(
                                    color: context.appColors.accent,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  );
                  final previewPane = ValueListenableBuilder<String>(
                    valueListenable: _previewText,
                    builder: (context, text, _) => SingleChildScrollView(
                      controller: _previewScrollController,
                      padding: const EdgeInsets.symmetric(
                        vertical: 16,
                        horizontal: 16,
                      ),
                      child: MarkdownPreview(data: text),
                    ),
                  );
                  if (widget.viewMode == _MemoViewMode.edit) return editorPane;
                  if (widget.viewMode == _MemoViewMode.split && wide) {
                    return Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(child: editorPane),
                        const VerticalDivider(width: 1),
                        Expanded(child: previewPane),
                      ],
                    );
                  }
                  return previewPane;
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _returnToList() async {
    _draftTimer?.cancel();
    await _writeDraftNow();
    if (mounted) widget.onBack?.call();
  }

  bool _handleEditorKeyEvent(KeyEvent event) {
    if (!mounted || ModalRoute.of(context)?.isCurrent == false) return false;
    final isRepeat = event is KeyRepeatEvent;
    if (event is! KeyDownEvent && !isRepeat) return false;
    final modified =
        HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isMetaPressed;
    if (modified && event.logicalKey == LogicalKeyboardKey.keyV) {
      // 连发一律吞掉：放行会让框架快捷键随系统重复率触发粘贴，表现为
      // 长按刷屏式追加。
      if (isRepeat) return true;
      // 阅读模式正文 TextField 不在树里，PasteTextIntent 不会触发：
      // 消费这次按键，切到编辑并粘贴。
      if (widget.viewMode == _MemoViewMode.read) {
        unawaited(_pasteIntoBody());
        return true;
      }
      // 编辑模式交给 PasteTextIntent（正文焦点走唯一管道，标题保持原生）。
      return false;
    }
    if (modified && event.logicalKey == LogicalKeyboardKey.keyS) {
      if (isRepeat) return true;
      unawaited(_save());
      return true;
    }
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      if (isRepeat) return true;
      unawaited(_returnToList());
      return true;
    }
    return false;
  }

  void _detectExternalChange(Map<String, dynamic> memo, bool isPrivate) {
    final updatedAt = memo['updatedAt'] as int?;
    if (updatedAt == null || updatedAt == _knownUpdatedAt || _saving) return;
    _knownUpdatedAt = updatedAt;
    var title = memo['title'] as String? ?? '';
    var body = memo['bodyMd'] as String? ?? '';
    if (isPrivate) {
      final encrypted = memo['encryptedPayload'] as String?;
      if (encrypted == null || encrypted.isEmpty) return;
      try {
        final decoded = decodeMemoPrivatePayload(
          _decryptMemoPayload(encrypted),
        );
        title = decoded.title;
        body = decoded.bodyMd;
      } catch (_) {
        return;
      }
    }
    if (title == _savedTitle && body == _savedBody) return;
    _autoSaveTimer?.cancel();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      setState(() {
        _externalChange = _ExternalMemoChange(
          title: title,
          body: body,
          updatedAt: updatedAt,
        );
      });
    });
  }

  Widget _buildExternalChangeBanner() {
    final change = _externalChange!;
    final actions = <Widget>[
      TextButton(
        onPressed: () => _showContentDiff(
          title: '与其他设备版本比较',
          beforeLabel: '当前编辑',
          before: _bodyController.text,
          afterLabel: '其他设备',
          after: change.body,
        ),
        child: const Text('比较'),
      ),
      TextButton(onPressed: _useExternalChange, child: const Text('采用远端')),
      FilledButton.tonal(
        onPressed: _keepLocalChange,
        child: const Text('保留本地'),
      ),
    ];
    return Material(
      color: context.appColors.warning.withValues(alpha: 0.12),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final message = Row(
              children: [
                Icon(
                  Icons.sync_problem,
                  size: 18,
                  color: context.appColors.warning,
                ),
                const SizedBox(width: 8),
                const Expanded(child: Text('其他设备有更新，当前编辑内容尚未被覆盖')),
              ],
            );
            if (constraints.maxWidth < 600) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  message,
                  const SizedBox(height: 4),
                  Wrap(
                    alignment: WrapAlignment.end,
                    spacing: 4,
                    runSpacing: 4,
                    children: actions,
                  ),
                ],
              );
            }
            return Row(
              children: [
                Expanded(child: message),
                const SizedBox(width: 8),
                ...actions,
              ],
            );
          },
        ),
      ),
    );
  }

  Future<void> _useExternalChange() async {
    final change = _externalChange;
    if (change == null) return;
    _titleController.text = change.title;
    _bodyController.text = change.body;
    _previewText.value = change.body;
    _savedTitle = change.title;
    _savedBody = change.body;
    await _clearDraft();
    if (!mounted) return;
    setState(() {
      _externalChange = null;
      _autoSaveStatus = _AutoSaveStatus.saved;
    });
  }

  Future<void> _keepLocalChange() async {
    final saved = await _performSave(
      snapshot: true,
      manual: false,
      source: 'conflict',
      force: true,
    );
    if (!saved || !mounted) return;
    setState(() => _externalChange = null);
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('已保留本地内容，远端版本已存入冲突历史')));
  }

  Future<void> _showContentDiff({
    required String title,
    required String beforeLabel,
    required String before,
    required String afterLabel,
    required String after,
  }) async {
    final lines = buildMemoLineDiff(before, after);
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(title),
        content: SizedBox(
          width: 720,
          height: 480,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('$beforeLabel → $afterLabel'),
              const SizedBox(height: 8),
              Expanded(
                child: Container(
                  padding: const EdgeInsets.all(12),
                  color: context.appColors.surfaceElevated,
                  child: SelectionArea(
                    child: ListView.builder(
                      itemCount: lines.length,
                      itemBuilder: (context, index) {
                        final line = lines[index];
                        final prefix = switch (line.kind) {
                          MemoDiffKind.unchanged => '  ',
                          MemoDiffKind.added => '+ ',
                          MemoDiffKind.removed => '- ',
                        };
                        final color = switch (line.kind) {
                          MemoDiffKind.unchanged => context.appColors.text,
                          MemoDiffKind.added => context.appColors.success,
                          MemoDiffKind.removed => Colors.red,
                        };
                        return Text(
                          '$prefix${line.text}',
                          style: TextStyle(
                            color: color,
                            fontFamily: 'monospace',
                            fontSize: 13,
                          ),
                        );
                      },
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  void _showMoreMenu(Map<String, dynamic> memo) {
    final pinned = memo['pinned'] == true;
    final archived = memo['archived'] == true;
    final aiAllowed = memo['aiAllowed'] == true;
    final isPrivate = memo['isPrivate'] == true;
    final hidesMetadata = isPrivate && memo['encryptTitle'] == true;
    showDialog(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: const Text('更多操作'),
        children: [
          if (widget.isMobile) ...[
            SimpleDialogOption(
              onPressed: () {
                Navigator.pop(dialogContext);
                _insertImage();
              },
              child: const Row(
                children: [
                  Icon(Icons.image_outlined, size: 18),
                  SizedBox(width: 8),
                  Text('插入图片'),
                ],
              ),
            ),
            SimpleDialogOption(
              onPressed: () {
                Navigator.pop(dialogContext);
                _showAttachmentsDialog();
              },
              child: const Row(
                children: [
                  Icon(Icons.attach_file, size: 18),
                  SizedBox(width: 8),
                  Text('附件管理'),
                ],
              ),
            ),
          ],
          SimpleDialogOption(
            onPressed: () => _applyUpdate(pinned: !pinned, pop: dialogContext),
            child: Row(
              children: [
                const Icon(Icons.push_pin, size: 18),
                const SizedBox(width: 8),
                Text(pinned ? '取消置顶' : '置顶'),
              ],
            ),
          ),
          SimpleDialogOption(
            onPressed: () =>
                _applyUpdate(archived: !archived, pop: dialogContext),
            child: Row(
              children: [
                const Icon(Icons.archive_outlined, size: 18),
                const SizedBox(width: 8),
                Text(archived ? '取消归档' : '归档'),
              ],
            ),
          ),
          if (!hidesMetadata)
            SimpleDialogOption(
              onPressed: () {
                Navigator.pop(dialogContext);
                _showTagsDialog();
              },
              child: const Row(
                children: [
                  Icon(Icons.label_outline, size: 18),
                  SizedBox(width: 8),
                  Text('标签管理'),
                ],
              ),
            ),
          if (!hidesMetadata)
            SimpleDialogOption(
              onPressed: () {
                Navigator.pop(dialogContext);
                _showMoveMemoDialog(memo['folderId'] as String?);
              },
              child: const Row(
                children: [
                  Icon(Icons.drive_file_move_outline, size: 18),
                  SizedBox(width: 8),
                  Text('移动到文件夹'),
                ],
              ),
            ),
          SimpleDialogOption(
            onPressed: () {
              Navigator.pop(dialogContext);
              _showVersionHistoryDialog(isPrivate: isPrivate);
            },
            child: const Row(
              children: [
                Icon(Icons.history, size: 18),
                SizedBox(width: 8),
                Text('版本历史'),
              ],
            ),
          ),
          SimpleDialogOption(
            onPressed: () {
              Navigator.pop(dialogContext);
              _exportMarkdown(includeAttachments: false);
            },
            child: const Row(
              children: [
                Icon(Icons.file_download_outlined, size: 18),
                SizedBox(width: 8),
                Text('导出 Markdown'),
              ],
            ),
          ),
          SimpleDialogOption(
            onPressed: () {
              Navigator.pop(dialogContext);
              _exportMarkdown(includeAttachments: true);
            },
            child: const Row(
              children: [
                Icon(Icons.folder_zip_outlined, size: 18),
                SizedBox(width: 8),
                Text('导出 Markdown + 附件 ZIP'),
              ],
            ),
          ),
          SimpleDialogOption(
            onPressed: () {
              Navigator.pop(dialogContext);
              _showAutoSaveSettings();
            },
            child: const Row(
              children: [
                Icon(Icons.settings_backup_restore, size: 18),
                SizedBox(width: 8),
                Text('自动保存设置'),
              ],
            ),
          ),
          SimpleDialogOption(
            onPressed: () =>
                _applyUpdate(aiAllowed: !aiAllowed, pop: dialogContext),
            child: Row(
              children: [
                Icon(
                  aiAllowed ? Icons.smart_toy : Icons.smart_toy_outlined,
                  size: 18,
                ),
                const SizedBox(width: 8),
                Text(aiAllowed ? '禁止 AI 读取本篇' : '允许 AI 读取本篇'),
              ],
            ),
          ),
          SimpleDialogOption(
            onPressed: () async {
              Navigator.pop(dialogContext);
              try {
                if (_isDirty) {
                  final saved = await _performSave(
                    snapshot: true,
                    manual: true,
                  );
                  if (!saved) return;
                }
                await MemoDatabase.deleteMemo(widget.memoId);
                widget.onTrash();
                if (!mounted) return;
                ScaffoldMessenger.of(
                  context,
                ).showSnackBar(const SnackBar(content: Text('已移到回收站')));
              } catch (error) {
                _toast('移到回收站失败：$error');
              }
            },
            child: const Row(
              children: [
                Icon(Icons.delete_outline, size: 18, color: Colors.red),
                SizedBox(width: 8),
                Text('移到回收站', style: TextStyle(color: Colors.red)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _applyUpdate({
    bool? pinned,
    bool? archived,
    bool? aiAllowed,
    required BuildContext pop,
  }) async {
    Navigator.pop(pop);
    try {
      await _save(silent: true);
      await ref
          .read(memoProvider.notifier)
          .updateMemo(
            widget.memoId,
            pinned: pinned,
            archived: archived,
            aiAllowed: aiAllowed,
          );
      if (mounted) setState(() {});
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('操作失败：$error')));
      }
    }
  }

  Future<void> _showMoveMemoDialog(String? currentFolderId) async {
    const noFolderTarget = '__no_folder__';
    late final List<Map<String, dynamic>> folders;
    final lockedFolderIds = <String>{};
    try {
      folders = await ref.read(memoProvider.notifier).loadFolders();
      final locks = await MemoDatabase.getLocks();
      for (final lock in locks) {
        final folderId = lock['folderId'] as String?;
        if (folderId != null &&
            !MemoCryptoService.instance.isFolderUnlocked(folderId)) {
          lockedFolderIds.add(folderId);
        }
      }
    } catch (error) {
      _toast('加载文件夹失败：$error');
      return;
    }
    if (!mounted) return;
    final selectedTarget = await showDialog<String>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: const Text('移动到文件夹'),
        children: [
          RadioGroup<String>(
            groupValue: currentFolderId ?? noFolderTarget,
            onChanged: (value) {
              if (value != null) Navigator.pop(dialogContext, value);
            },
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const RadioListTile<String>(
                  value: noFolderTarget,
                  title: Text('无文件夹'),
                  secondary: Icon(Icons.folder_off_outlined),
                ),
                // 锁定中的文件夹不进入候选（跨加密区域移动须先解锁，
                // provider.moveMemo 也会兜底拦截）。
                for (final folder in folders)
                  if (!lockedFolderIds.contains(folder['id'] as String))
                    RadioListTile<String>(
                      value: folder['id'] as String,
                      title: Text(
                        folder['name'] as String? ?? '未命名文件夹',
                      ),
                      secondary: const Icon(Icons.folder_outlined),
                    ),
                if (lockedFolderIds.isNotEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                    child: Row(
                      children: [
                        Icon(Icons.lock_outline, size: 14),
                        SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '锁定中的文件夹需先解锁才能移入',
                            style: TextStyle(fontSize: 12),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          const Divider(),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('取消', textAlign: TextAlign.end),
          ),
        ],
      ),
    );
    if (!mounted || selectedTarget == null) return;
    final targetFolderId = selectedTarget == noFolderTarget
        ? null
        : selectedTarget;
    if (targetFolderId == currentFolderId) return;
    try {
      if (_isDirty) await _save(silent: true);
      await ref
          .read(memoProvider.notifier)
          .moveMemo(widget.memoId, targetFolderId);
      if (!mounted) return;
      setState(() {});
      _toast(targetFolderId == null ? '已移回无文件夹' : '备忘录已移动');
    } catch (error) {
      _toast('移动备忘录失败：$error');
    }
  }

  Future<void> _exportMarkdown({required bool includeAttachments}) async {
    try {
      final memo = _currentMemo;
      if (memo == null) throw StateError('备忘录不存在或已删除');
      final isPrivate = memo['isPrivate'] == true;
      if (isPrivate && _currentMemoKey() == null) {
        throw StateError('请先解锁备忘录所在文件夹');
      }
      if (_isDirty) {
        final saved = await _performSave(
          snapshot: true,
          manual: false,
          source: 'manual',
        );
        if (!saved) return;
      }
      final title = _titleController.text.trim().isEmpty
          ? '未命名备忘录'
          : _titleController.text.trim();
      final bytes = includeAttachments
          ? await MemoMarkdownTransferService.exportTyporaZip(
              memoId: widget.memoId,
              title: title,
              body: _bodyController.text,
              isPrivate: isPrivate,
            )
          : MemoMarkdownTransferService.encodeMarkdown(_bodyController.text);
      final extension = includeAttachments ? 'zip' : 'md';
      final outputPath = await FilePicker.saveFile(
        dialogTitle: includeAttachments ? '导出 Typora ZIP' : '导出 Markdown',
        fileName:
            '${MemoMarkdownTransferService.safeBaseName(title)}.$extension',
        type: FileType.custom,
        allowedExtensions: [extension],
        bytes: bytes,
      );
      if (!kIsWeb && outputPath == null) return;
      if (!mounted) return;
      _toast(includeAttachments ? 'Markdown 和附件已导出' : 'Markdown 已导出');
    } catch (error) {
      _toast('导出失败：$error');
    }
  }

  Future<void> _showTagsDialog() async {
    final notifier = ref.read(memoProvider.notifier);
    late final List<Map<String, dynamic>> tags;
    late final List<dynamic> linked;
    try {
      tags = await notifier.loadTags();
      linked =
          (await MemoDatabase.getMemo(widget.memoId))?['tags'] as List? ?? [];
    } catch (error) {
      _toast('标签加载失败：$error');
      return;
    }
    final linkedIds = linked.map((t) => (t as Map)['id'] as String).toSet();
    if (!mounted) return;
    final selected = {...linkedIds};
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('标签管理'),
          content: SizedBox(
            width: 360,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    for (final tag in tags)
                      FilterChip(
                        label: Text(tag['name'] as String? ?? ''),
                        selected: selected.contains(tag['id']),
                        onSelected: (value) => setDialogState(() {
                          value
                              ? selected.add(tag['id'] as String)
                              : selected.remove(tag['id']);
                        }),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                TextButton.icon(
                  onPressed: () async {
                    final name = await showDialog<String>(
                      context: dialogContext,
                      builder: (context) {
                        final controller = TextEditingController();
                        return AlertDialog(
                          title: const Text('新建标签'),
                          content: TextField(
                            controller: controller,
                            autofocus: true,
                            onSubmitted: (value) =>
                                Navigator.pop(context, value),
                            decoration: const InputDecoration(
                              labelText: '标签名称',
                            ),
                          ),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(context),
                              child: const Text('取消'),
                            ),
                            FilledButton(
                              onPressed: () =>
                                  Navigator.pop(context, controller.text),
                              child: const Text('创建'),
                            ),
                          ],
                        );
                      },
                    );
                    if (name == null || name.trim().isEmpty) return;
                    try {
                      final tag = await notifier.createTag(name.trim());
                      setDialogState(() => selected.add(tag['id'] as String));
                    } catch (error) {
                      if (dialogContext.mounted) {
                        ScaffoldMessenger.of(dialogContext).showSnackBar(
                          SnackBar(content: Text('标签创建失败：$error')),
                        );
                      }
                    }
                  },
                  icon: const Icon(Icons.add),
                  label: const Text('新建标签'),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
    if (confirmed == true) {
      try {
        await notifier.setTags(widget.memoId, selected.toList());
        _toast('标签已更新');
      } catch (error) {
        _toast('标签保存失败：$error');
      }
    }
  }

  Future<void> _showVersionHistoryDialog({required bool isPrivate}) async {
    late final List<Map<String, dynamic>> versions;
    try {
      versions = await ref
          .read(memoProvider.notifier)
          .loadVersions(widget.memoId);
    } catch (error) {
      _toast('版本历史加载失败：$error');
      return;
    }
    if (!mounted) return;
    showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('版本历史'),
        content: SizedBox(
          width: 420,
          height: 360,
          child: versions.isEmpty
              ? const Center(child: Text('暂无历史版本'))
              : ListView.builder(
                  itemCount: versions.length,
                  itemBuilder: (context, index) {
                    final version = versions[index];
                    final time = version['createdAt'] as int?;
                    return ListTile(
                      leading: Text(
                        '#${version['versionNumber'] ?? index + 1}',
                      ),
                      title: Text(
                        _versionTitle(version, isPrivate),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        '${_versionSourceLabel(version['source'] as String?)} · ${formatMemoDate(time)}',
                        maxLines: 1,
                      ),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () async {
                        final restore = await _showVersionPreviewDialog(
                          version,
                          isPrivate: isPrivate,
                        );
                        if (restore != true) return;
                        final ok = await _restoreVersion(
                          version,
                          isPrivate: isPrivate,
                        );
                        if (ok && dialogContext.mounted) {
                          Navigator.pop(dialogContext);
                        }
                      },
                    );
                  },
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  String _versionSourceLabel(String? source) => switch (source) {
    'auto' => '自动恢复点',
    'conflict' => '跨端冲突',
    _ => '手动保存',
  };

  String _versionTitle(Map<String, dynamic> version, bool isPrivate) {
    if (!isPrivate) return version['title'] as String? ?? '(无标题)';
    final payload = version['encryptedPayload'] as String?;
    if (payload == null) return '(加密版本)';
    try {
      return decodeMemoPrivatePayload(
        _decryptMemoPayload(payload),
      ).title;
    } catch (_) {
      return '(无法解密)';
    }
  }

  String _versionBody(Map<String, dynamic> version, bool isPrivate) {
    if (!isPrivate) return version['bodyMd'] as String? ?? '';
    final payload = version['encryptedPayload'] as String?;
    if (payload == null) return '';
    try {
      return decodeMemoPrivatePayload(
        _decryptMemoPayload(payload),
      ).bodyMd;
    } catch (_) {
      return '';
    }
  }

  Future<bool?> _showVersionPreviewDialog(
    Map<String, dynamic> version, {
    required bool isPrivate,
  }) {
    final title = _versionTitle(version, isPrivate);
    final body = _versionBody(version, isPrivate);
    return showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(title.isEmpty ? '未命名版本' : title),
        content: SizedBox(
          width: 680,
          height: 460,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '${_versionSourceLabel(version['source'] as String?)} · ${formatMemoDate(version['createdAt'] as int?)}',
                style: TextStyle(color: context.appColors.textSecondary),
              ),
              const SizedBox(height: 8),
              const Divider(height: 1),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: MarkdownPreview(data: body),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton.icon(
            onPressed: () => _showContentDiff(
              title: '与当前内容比较',
              beforeLabel: '历史版本',
              before: body,
              afterLabel: '当前内容',
              after: _bodyController.text,
            ),
            icon: const Icon(Icons.difference_outlined),
            label: const Text('比较差异'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('关闭'),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.pop(dialogContext, true),
            icon: const Icon(Icons.restore),
            label: const Text('恢复此版本'),
          ),
        ],
      ),
    );
  }

  Future<bool> _restoreVersion(
    Map<String, dynamic> version, {
    required bool isPrivate,
  }) async {
    try {
      if (isPrivate) {
        final payload = version['encryptedPayload'] as String?;
        if (payload == null) throw StateError('该版本没有可恢复内容');
        final decoded = decodeMemoPrivatePayload(
          _decryptMemoPayload(payload),
        );
        await ref
            .read(memoProvider.notifier)
            .updateMemo(
              widget.memoId,
              title: decoded.title,
              bodyMd: decoded.bodyMd,
            );
      } else {
        await ref
            .read(memoProvider.notifier)
            .updateMemo(
              widget.memoId,
              title: version['title'] as String?,
              bodyMd: version['bodyMd'] as String?,
            );
      }
      _loaded = false;
      if (mounted) setState(() {});
      return true;
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('恢复失败：$error')));
      }
      return false;
    }
  }

  Future<void> _insertImage() async {
    final memo = _currentMemo;
    if (memo == null) return;
    try {
      final result = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['png', 'jpg', 'jpeg', 'webp', 'gif'],
        withData: true,
      );
      if (result == null || result.files.isEmpty) return;
      final file = result.files.single;
      Uint8List bytes;
      if (file.bytes != null) {
        bytes = file.bytes!;
      } else if (file.path != null) {
        bytes = await File(file.path!).readAsBytes();
      } else {
        throw StateError('无法读取所选图片');
      }
      await _insertImageBytes(filename: file.name, bytes: bytes);
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('插入图片失败：$error')));
      }
    }
  }

  Future<void> _insertDroppedImages(List<DropItem> files) async {
    final supported = files.where((file) {
      final extension = file.name.split('.').last.toLowerCase();
      return const {'png', 'jpg', 'jpeg', 'webp', 'gif'}.contains(extension);
    }).toList();
    if (supported.isEmpty) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请拖入 PNG、JPEG、WebP 或 GIF 图片')),
      );
      return;
    }
    for (final file in supported) {
      try {
        await _insertImageBytes(
          filename: file.name,
          bytes: await file.readAsBytes(),
          showSuccess: false,
        );
      } catch (error) {
        if (!mounted) return;
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('插入 ${file.name} 失败：$error')));
      }
    }
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('已插入 ${supported.length} 张图片')));
  }

  /// 正文粘贴唯一入口（PasteTextIntent Action 与阅读模式快捷键调用）。
  ///
  /// Web 端不在此读剪贴板：浏览器 paste 事件由 [_handleWebPaste] 监听并
  /// `getClipboardReader()`（调用即 preventDefault，隐藏 textarea 不会再插
  /// 一次）。若快捷键意图与 paste 事件双投，靠 [_clipboardGuard] 去重。
  /// 桌面端读系统剪贴板（不能用 ClipboardEvents.instance 判断，那是旧 bug：
  /// Web 上该值恒非空，会掐断桌面路径；一律用 kIsWeb 分发）。
  Future<void> _pasteIntoBody() async {
    if (!mounted) return;
    if (widget.viewMode == _MemoViewMode.read) {
      await _enterEditModeAndPaste();
      return;
    }
    if (!_bodyFocusNode.hasFocus) return;
    if (kIsWeb) return;
    await _pasteFromSystemClipboard();
  }

  /// 阅读模式粘贴：切到编辑，等正文 TextField 进树并聚焦后再读剪贴板。
  ///
  /// Web 端不在此读剪贴板（reader 由 [_handleWebPaste] 的 paste 事件持有）。
  Future<void> _enterEditModeAndPaste() async {
    if (kIsWeb) return;
    widget.onViewModeChanged(_MemoViewMode.edit);
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    _bodyFocusNode.requestFocus();
    final inserted = await _pasteFromSystemClipboard();
    if (inserted) _toast('已进入编辑并粘贴');
  }

  /// Web 端浏览器 paste 事件（ClipboardEvents 监听）。
  ///
  /// 阅读模式同样先切编辑：先记下 wasReadMode 并立即切（getClipboardReader
  /// 的 preventDefault 链与原有一致），拿到 reader 后等正文进树再插入。
  Future<void> _handleWebPaste(ClipboardReadEvent event) async {
    if (!mounted) return;
    final wasReadMode = widget.viewMode == _MemoViewMode.read;
    if (wasReadMode) {
      widget.onViewModeChanged(_MemoViewMode.edit);
    } else if (!_bodyFocusNode.hasFocus) {
      return;
    }
    try {
      final reader = await event.getClipboardReader();
      if (wasReadMode) {
        await WidgetsBinding.instance.endOfFrame;
        if (!mounted) return;
        _bodyFocusNode.requestFocus();
      }
      final inserted = await _insertClipboardContent(reader);
      if (wasReadMode && inserted) _toast('已进入编辑并粘贴');
    } catch (error) {
      _toast('粘贴内容读取失败：$error');
    }
  }

  /// 桌面端读系统剪贴板。返回是否产生了插入（或被去重锁吸收）。
  Future<bool> _pasteFromSystemClipboard() async {
    final clipboard = SystemClipboard.instance;
    if (clipboard == null) return false;
    try {
      return await _insertClipboardContent(await clipboard.read());
    } catch (error) {
      if (!mounted) return false;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('读取剪贴板失败：$error')));
      return false;
    }
  }

  /// 按「图片 → HTML → 纯文本」优先级插入，图 + 文同时存在时都插入。
  /// 返回是否插入了内容；都空时提示并返回 false。
  Future<bool> _insertClipboardContent(ClipboardReader reader) async {
    final content = await MemoClipboardService.readFromReader(reader);
    final image = content.imageBytes;
    if (image != null) {
      // 与 PasteTextIntent 双投时，同一份内容 300ms 内只生效一次。
      if (!_clipboardGuard.shouldAcceptImage(image)) return true;
      await _insertImageBytes(filename: content.imageFilename, bytes: image);
      // 有图也有文：图（block）已插，文本追加在图下，不再只留图。
      final text = content.markdown;
      if (text != null && text.trim().isNotEmpty) {
        _insertTextAtSelection(text);
      }
      return true;
    }
    final markdown = content.markdown;
    if (markdown != null && markdown.trim().isNotEmpty) {
      // 指纹用最终插入的 Markdown，不对 HTML 原文与转换结果各锁一次。
      if (!_clipboardGuard.shouldAcceptText(markdown)) return true;
      _insertTextAtSelection(markdown);
      return true;
    }
    _toast('剪贴板为空或没有可插入的格式');
    return false;
  }

  Future<void> _insertImageBytes({
    required String filename,
    required Uint8List bytes,
    bool showSuccess = true,
  }) async {
    final memo = _currentMemo;
    if (memo == null) return;
    final attachment = await MemoImageService.instance.saveImportedImage(
      filename: filename,
      bytes: bytes,
      memoId: widget.memoId,
      isPrivate: memo['isPrivate'] == true,
    );
    final name = (attachment['filename'] as String?) ?? '图片';
    final markdown =
        '![${name.replaceAll(']', '')}](memo-attachment://${attachment['id']})';
    _insertTextAtSelection(markdown, block: true);
    if (showSuccess && mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('图片已插入，保存后开始上传')));
    }
  }

  void _insertTextAtSelection(String value, {bool block = false}) {
    // 替换选区（base/extent 排序后删掉选中再插入），不是只插在 baseOffset。
    MemoClipboardService.insertTextAtSelection(
      _bodyController,
      value,
      block: block,
    );
  }

  Future<void> _showAttachmentsDialog() async {
    final memo = _currentMemo;
    if (memo == null) return;
    await showDialog(
      context: context,
      builder: (dialogContext) => _AttachmentsDialog(memoId: widget.memoId),
    );
    if (mounted) setState(() {});
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _save({bool silent = false}) async {
    if (_saving) return;
    if (_externalChange != null) {
      await _keepLocalChange();
      return;
    }
    try {
      await _performSave(snapshot: true, manual: !silent);
      if (!mounted) return;
      // 保存后触发附件上传队列（登录状态下）。
      final failure = await MemoImageService.instance.flushUploadQueue();
      if (!mounted) return;
      if (!silent && failure == null) {
        // _performSave 已展示“备忘录已保存”。
      } else if (failure != null) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('部分附件上传失败：\n$failure')));
      }
    } catch (error) {
      if (!mounted || silent) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('保存附件状态失败：$error')));
    }
  }
}

class _AttachmentsDialog extends ConsumerStatefulWidget {
  const _AttachmentsDialog({required this.memoId});

  final String memoId;

  @override
  ConsumerState<_AttachmentsDialog> createState() => _AttachmentsDialogState();
}

class _AttachmentsDialogState extends ConsumerState<_AttachmentsDialog> {
  List<Map<String, dynamic>>? _items;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    try {
      final items = await MemoDatabase.getAttachments(memoId: widget.memoId);
      if (mounted) setState(() => _items = items);
    } catch (error) {
      _toast('附件列表加载失败：$error');
    }
  }

  @override
  Widget build(BuildContext context) {
    final items = _items;
    return AlertDialog(
      title: const Text('附件管理'),
      content: SizedBox(
        width: 460,
        height: 380,
        child: items == null
            ? const Center(child: CircularProgressIndicator())
            : items.isEmpty
            ? const Center(child: Text('本篇还没有附件'))
            : ListView.builder(
                itemCount: items.length,
                itemBuilder: (context, index) {
                  final attachment = items[index];
                  final status =
                      attachment['uploadStatus'] as String? ?? 'pending';
                  final storageKey = attachment['storageKey'] as String?;
                  final isPrivate = attachment['isPrivate'] == true;
                  return ListTile(
                    leading: Icon(
                      attachment['mimeType'] == 'image/gif'
                          ? Icons.gif
                          : Icons.image_outlined,
                      size: 20,
                    ),
                    title: Text(
                      attachment['filename'] as String? ?? '（文件名已加密）',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      '${_humanSize(attachment['sizeBytes'] as int?)} · '
                      '${isPrivate ? '私密（端到端加密）' : '普通'} · '
                      '${status == 'uploaded' ? '已上传' : '待上传'}',
                    ),
                    trailing: PopupMenuButton<String>(
                      onSelected: (action) => _handleAction(action, attachment),
                      itemBuilder: (context) => [
                        if (status != 'uploaded')
                          const PopupMenuItem(
                            value: 'retry',
                            child: Text('立即上传'),
                          ),
                        if (storageKey != null &&
                            storageKey.isNotEmpty &&
                            !isPrivate)
                          const PopupMenuItem(
                            value: 'share',
                            child: Text('创建分享链接'),
                          ),
                        const PopupMenuItem(
                          value: 'delete',
                          child: Text('删除附件'),
                        ),
                      ],
                    ),
                  );
                },
              ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
    );
  }

  Future<void> _handleAction(
    String action,
    Map<String, dynamic> attachment,
  ) async {
    final id = attachment['id'] as String;
    try {
      switch (action) {
        case 'retry':
          await MemoImageService.instance.retryUpload(id);
          _toast('附件已上传');
        case 'share':
          await _createShare(attachment);
        case 'delete':
          final confirmed = await _confirmDeleteAttachment(attachment);
          if (!confirmed) return;
          final storageKey = attachment['storageKey'] as String?;
          if (storageKey != null && storageKey.isNotEmpty) {
            await MemoAttachmentService.instance.deleteObject(storageKey);
          }
          if (!kIsWeb) {
            await MemoImageService.instance.deleteLocalFile(
              id,
              attachment['mimeType'] as String? ?? 'application/octet-stream',
            );
          }
          await MemoDatabase.updateAttachment(id, {'deleted': true});
          _toast('附件已删除');
      }
      await _reload();
    } catch (error) {
      _toast('操作失败：$error');
    }
  }

  Future<bool> _confirmDeleteAttachment(Map<String, dynamic> attachment) async {
    final id = attachment['id'] as String;
    final memo = await MemoDatabase.getMemo(widget.memoId);
    var body = memo?['bodyMd'] as String? ?? '';
    if (memo?['isPrivate'] == true) {
      final payload = memo?['encryptedPayload'] as String?;
      final memoKey = MemoCryptoService.instance.keyForMemoFolder(
        memo?['folderId'] as String?,
      );
      if (payload != null && payload.isNotEmpty && memoKey != null) {
        final decoded = decodeMemoPrivatePayload(
          MemoCryptoService.instance.decryptTextWithKey(payload, memoKey),
        );
        body = decoded.bodyMd;
      }
    }
    final referenced = body.contains('${MemoImageService.scheme}$id');
    if (!mounted) return false;
    return await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('删除附件'),
            content: Text(
              referenced
                  ? '正文仍在引用此附件。删除后对应图片或链接将无法显示，远端文件和已有分享也会失效。'
                  : '将删除本地和远端文件，并使已有分享链接失效。此操作无法撤销。',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                child: const Text('删除'),
              ),
            ],
          ),
        ) ??
        false;
  }

  Future<void> _createShare(Map<String, dynamic> attachment) async {
    final passwordController = TextEditingController();
    var expiresDays = 7;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('创建分享链接'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DropdownButtonFormField<int>(
                initialValue: expiresDays,
                decoration: const InputDecoration(labelText: '有效期'),
                items: const [
                  DropdownMenuItem(value: 1, child: Text('1 天')),
                  DropdownMenuItem(value: 7, child: Text('7 天')),
                  DropdownMenuItem(value: 30, child: Text('30 天')),
                  DropdownMenuItem(value: 0, child: Text('永不过期')),
                ],
                onChanged: (value) =>
                    setDialogState(() => expiresDays = value ?? 7),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: passwordController,
                obscureText: true,
                decoration: const InputDecoration(labelText: '访问密码（可选，至少 8 位）'),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('创建'),
            ),
          ],
        ),
      ),
    );
    if (confirmed != true) return;
    final password = passwordController.text;
    if (password.isNotEmpty && password.length < 4) {
      _toast('分享密码至少 8 位');
      return;
    }
    final token = await MemoAttachmentService.instance.createShare(
      objectKey: attachment['storageKey'] as String,
      expiresAt: expiresDays > 0
          ? DateTime.now().add(Duration(days: expiresDays))
          : null,
      password: password.isEmpty ? null : password,
    );
    final link = '${SyncService.serverUrl}/share/$token';
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('分享链接已创建'),
        content: SelectableText(link),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  static String _humanSize(int? bytes) {
    final value = bytes ?? 0;
    if (value < 1024) return '$value B';
    if (value < 1024 * 1024) return '${(value / 1024).toStringAsFixed(1)} KB';
    return '${(value / 1024 / 1024).toStringAsFixed(1)} MB';
  }
}

/// 编辑器自动保存状态；自动保存失败时提供点击重试入口。
enum _AutoSaveStatus { none, saving, saved, error }

class _ExternalMemoChange {
  const _ExternalMemoChange({
    required this.title,
    required this.body,
    required this.updatedAt,
  });

  final String title;
  final String body;
  final int updatedAt;
}
