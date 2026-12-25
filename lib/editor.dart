import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppExitResponse;

import 'ai_panel.dart';
import 'workspace.dart';

class Editor extends StatefulWidget {
  const Editor({super.key, required this.workspace});
  final Workspace workspace;

  @override
  State<Editor> createState() => _EditorState();
}

class _EditorState extends State<Editor> with WidgetsBindingObserver {
  Workspace get _store => widget.workspace;
  final _title = TextEditingController();
  final _body = TextEditingController();
  final _sheet = GlobalKey<ScaffoldState>();
  List<Work> _works = [];
  List<Entry> _entries = [];
  Work? _work;
  Entry? _entry;
  Timer? _timer;
  Future<bool>? _saving;
  bool _busy = false, _selecting = false, _saveFailed = false;
  bool _focus = false;
  bool get _dirty => _entry != null &&
      (_entry!.title != _title.text.trim() || _entry!.body != _body.text);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _title.addListener(_changed);
    _body.addListener(_changed);
    unawaited(_action(() async {
      _works = await _store.works();
      if (_works.isNotEmpty) await _open(_works.first);
    }));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    _title.dispose();
    _body.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive || state == AppLifecycleState.paused) {
      unawaited(_flush());
    }
  }

  @override
  Future<AppExitResponse> didRequestAppExit() async =>
      await _flush() ? AppExitResponse.exit : AppExitResponse.cancel;

  void _changed() {
    if (_selecting || !_dirty) return;
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 450), () => unawaited(_flush()));
    setState(() => _saveFailed = false);
  }

  void _select(Entry? value) {
    _selecting = true;
    _entry = value;
    _title.text = value?.title ?? '';
    _body.text = value?.body ?? '';
    _saveFailed = false;
    _selecting = false;
  }

  Future<void> _open(Work work) async {
    final items = await _store.entries(work.id);
    if (!mounted) return;
    setState(() {
      _work = work;
      _entries = items;
      _select(items.where((e) => e.kind != EntryKind.volume).firstOrNull);
    });
  }

  Future<bool> _flush() async {
    _timer?.cancel();
    while (mounted) {
      final pending = _saving;
      if (pending != null) {
        if (!await pending) return false;
        continue;
      }
      if (!_dirty) return true;
      // Snapshot the input. Edits arriving during the write remain dirty.
      final job = _save(_entry!, _title.text, _body.text);
      _saving = job;
      final ok = await job;
      _saving = null;
      if (!ok) return false;
    }
    return false;
  }

  Future<bool> _save(Entry base, String title, String body) async {
    try {
      final saved = await _store.save(base, title: title, body: body);
      if (mounted) {
        setState(() {
          _entry = saved;
          _entries = [for (final item in _entries) item.id == saved.id ? saved : item];
          _saveFailed = false;
        });
      }
      return true;
    } catch (_) {
      if (mounted) setState(() => _saveFailed = true);
      return false;
    }
  }

  Future<void> _action(Future<void> Function() run, {bool flush = true}) async {
    if (_busy || !mounted) return;
    setState(() => _busy = true);
    try {
      if (flush && !await _flush()) {
        _notice('保存失败。请检查标题和存储空间，当前正文仍在编辑器内。');
        return;
      }
      if (mounted) await run();
    } on FormatException catch (error) {
      _notice(error.message);
    } on EditConflict {
      _notice('资料版本已变化，请重新打开后再试。');
    } catch (_) {
      _notice('操作未完成，请检查文件格式、权限和存储空间后重试。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _notice(String message) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<String?> _askTitle(String heading) => showDialog<String>(
    context: context,
    builder: (_) => _NameDialog(heading: heading),
  );

  Future<void> _newWork() => _action(() async {
    final name = await _askTitle('新建作品');
    if (name == null) return;
    final work = await _store.createWork(name);
    _works = await _store.works();
    await _open(work);
  });

  Future<void> _newEntry(EntryKind kind, {String? volumeId}) => _action(() async {
    final work = _work!;
    final name = await _askTitle('新建${kind.label}');
    if (name == null) return;
    final entry = await _store.createEntry(work.id, kind, name, volumeId: volumeId);
    if (mounted) setState(() {
      _entries = [..._entries, entry];
      _select(entry);
    });
  });

  Future<void> _moveToTrash() => _action(() async {
    final entry = _entry!;
    final okay = await showDialog<bool>(context: context, builder: (context) => AlertDialog(
      title: const Text('移入回收站'),
      content: Text('「${entry.title}」可以从回收站恢复。'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('移入')),
      ],
    ));
    if (okay != true) return;
    await _store.setDeleted(entry, true);
    await _open(_work!);
  });

  Future<void> _trash() => _action(() async {
    final items = await _store.entries(_work!.id, deleted: true);
    if (!mounted) return;
    final chosen = await showDialog<Entry>(context: context, builder: (context) => SimpleDialog(
      title: const Text('回收站 · 点击恢复'),
      children: [
        if (items.isEmpty) const ListTile(title: Text('回收站为空')),
        for (final entry in items)
          SimpleDialogOption(onPressed: () => Navigator.pop(context, entry), child: Text(entry.title)),
      ],
    ));
    if (chosen == null) return;
    await _store.setDeleted(chosen, false);
    await _open(_work!);
    _notice('已恢复「${chosen.title}」');
  });

  Future<void> _history() => _action(() async {
    final entry = _entry!;
    final versions = await _store.history(entry.id);
    if (!mounted) return;
    final chosen = await showDialog<Revision>(context: context, builder: (context) => SimpleDialog(
      title: const Text('历史版本'),
      children: [
        if (versions.isEmpty) const ListTile(title: Text('暂无历史版本')),
        for (final version in versions)
          SimpleDialogOption(onPressed: () => Navigator.pop(context, version),
            child: Text('版本 ${version.version} · ${version.title}')),
      ],
    ));
    if (!mounted || chosen == null) return;
    final restore = await showDialog<bool>(context: context, builder: (context) => AlertDialog(
      title: Text('版本 ${chosen.version} · ${chosen.title}'),
      content: SizedBox(width: 540, height: 320, child: SingleChildScrollView(child: SelectableText(chosen.body))),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('关闭')),
        FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('恢复此版本')),
      ],
    ));
    if (restore != true) return;
    final restored = await _store.save(entry, title: chosen.title, body: chosen.body);
    if (mounted) setState(() {
      _entries = [for (final item in _entries) item.id == restored.id ? restored : item];
      _select(restored);
    });
  });

  Future<void> _import() => _action(() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom, allowedExtensions: ['json', 'txt', 'md'], withData: true,
    );
    if (result == null) return;
    final file = result.files.single;
    final data = file.bytes;
    if (data == null) throw const FormatException('无法读取所选文件');
    final source = utf8.decode(data);
    final name = file.name.replaceFirst(RegExp(r'\.[^.]+$'), '');
    final Work work;
    if (file.extension?.toLowerCase() == 'json') {
      work = await _store.importWork(source);
    } else {
      work = _work ?? await _store.createWork(name.isEmpty ? '导入的作品' : name);
      await _store.createEntry(work.id, EntryKind.chapter, name.isEmpty ? '导入的章节' : name, body: source);
    }
    _works = await _store.works();
    await _open(work);
    _notice('已导入');
  });

  Future<void> _export({required bool plainText}) => _action(() async {
    final work = _work!;
    final encoded = plainText ? _bookText(work) : await _store.exportWork(work.id);
    final bytes = Uint8List.fromList(utf8.encode(encoded));
    final extension = plainText ? 'txt' : 'json';
    final target = await FilePicker.platform.saveFile(
      fileName: 'novel.$extension',
      type: FileType.custom, allowedExtensions: [extension],
      bytes: Platform.isAndroid || Platform.isIOS ? bytes : null,
    );
    if (target == null) return;
    if (!Platform.isAndroid && !Platform.isIOS) {
      await File(target).writeAsBytes(bytes, flush: true);
    }
    _notice('导出完成');
  });

  String _bookText(Work work) {
    final result = StringBuffer('${work.title}\n');
    void write(Entry entry) => result.write('\n${entry.title}\n\n${entry.body}\n');
    for (final item in _entries.where((item) => item.volumeId == null)) {
      if (item.kind == EntryKind.chapter) write(item);
      if (item.kind == EntryKind.volume) {
        result.write('\n${item.title}\n');
        for (final child in _entries.where((child) => child.volumeId == item.id && child.kind == EntryKind.chapter)) {
          write(child);
        }
      }
    }
    return result.toString();
  }

  Future<void> _ai() => _action(() async {
    final work = _work!;
    // Follow the same reading order as the directory, including chapters
    // appended to an earlier volume after later volumes were created.
    final items = [
      for (final e in _entries.where((e) => e.volumeId == null)) ...[
        e,
        if (e.kind == EntryKind.volume)
          ..._entries.where((child) => child.volumeId == e.id),
      ],
    ];
    await showAiPanel(context, items, workId: work.id, history: _store.history,
      save: (finding) async {
        if (!mounted || _work?.id != work.id) throw const EditConflict();
        // No provider-supplied kind, work ID, target ID, or update operation.
        final EntryKind kind;
        if (finding.person != null) {
          kind = EntryKind.character;
        } else if (finding.clue != null) {
          kind = EntryKind.foreshadow;
        } else {
          throw const FormatException('仅可新建人物卡和伏笔');
        }
        final card = await _store.createEntry(work.id, kind, finding.title!, body: finding.preview);
        if (mounted && _work?.id == work.id) {
          setState(() => _entries = [..._entries, card]);
        }
      },
    );
  });

  Widget _entryTile(Entry item, {bool child = false, VoidCallback? closeDrawer}) => ListTile(
    dense: true,
    contentPadding: EdgeInsets.only(left: child ? 30 : 14, right: 8),
    selected: _entry?.id == item.id,
    leading: Icon(switch (item.kind) {
      EntryKind.volume => Icons.folder_outlined,
      EntryKind.chapter => Icons.article_outlined,
      EntryKind.note => Icons.sticky_note_2_outlined,
      EntryKind.character => Icons.person_outline,
      EntryKind.foreshadow => Icons.visibility_outlined,
    }, size: 19),
    title: Text(item.title, overflow: TextOverflow.ellipsis),
    trailing: item.kind == EntryKind.volume ? IconButton(
      tooltip: '在此卷新建章节',
      onPressed: _busy ? null : () {
        closeDrawer?.call();
        unawaited(_newEntry(EntryKind.chapter, volumeId: item.id));
      },
      icon: const Icon(Icons.add, size: 18),
    ) : null,
    onTap: _busy ? null : () {
      closeDrawer?.call();
      unawaited(_action(() async => setState(() => _select(item.id == _entry?.id ? _entry : item))));
    },
  );

  Widget _sidebar({VoidCallback? closeDrawer}) => ColoredBox(
    color: const Color(0xffeceee5),
    child: SafeArea(child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Padding(padding: const EdgeInsets.all(16), child: Text('作品目录',
        style: Theme.of(context).textTheme.titleLarge)),
      if (_works.isNotEmpty)
        Flexible(
          flex: 1,
          child: ListView(shrinkWrap: true, children: [
            for (final work in _works)
              ListTile(dense: true, title: Text(work.title, maxLines: 1, overflow: TextOverflow.ellipsis),
          leading: const Icon(Icons.book_outlined), selected: _work?.id == work.id,
          onTap: _busy ? null : () {
            closeDrawer?.call();
            unawaited(_action(() => _open(work)));
          }),
          ]),
        ),
      Padding(padding: const EdgeInsets.symmetric(horizontal: 12), child: OutlinedButton.icon(
        onPressed: _busy ? null : () {
          closeDrawer?.call();
          unawaited(_newWork());
        }, icon: const Icon(Icons.add), label: const Text('新建作品'),
      )),
      if (_work != null) ...[
        const Divider(height: 28),
        Padding(padding: const EdgeInsets.symmetric(horizontal: 12), child: Wrap(
          spacing: 2,
          children: [
            for (final kind in EntryKind.values)
              TextButton(onPressed: _busy ? null : () {
                closeDrawer?.call();
                unawaited(_newEntry(kind));
              }, child: Text('＋${kind.label}')),
          ],
        )),
        Expanded(child: ListView(children: [
          for (final item in _entries.where((e) => e.volumeId == null)) ...[
            _entryTile(item, closeDrawer: closeDrawer),
            if (item.kind == EntryKind.volume)
              for (final child in _entries.where((e) => e.volumeId == item.id))
                _entryTile(child, child: true, closeDrawer: closeDrawer),
          ],
        ])),
      ],
    ])),
  );

  Widget _page() {
    final entry = _entry;
    if (entry == null) {
      return Center(child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Icon(Icons.auto_stories_outlined, size: 50),
          const SizedBox(height: 16),
          Text(_work == null ? '从一部作品开始' : '打开一页，开始写作',
            style: Theme.of(context).textTheme.headlineSmall),
          const SizedBox(height: 16),
          FilledButton(
            onPressed: _busy ? null : _work == null ? _newWork : () => _newEntry(EntryKind.chapter),
            child: Text(_work == null ? '新建作品' : '新建章节'),
          ),
        ]),
      ));
    }
    return Column(children: [
      Expanded(child: Center(child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 860),
        child: Padding(padding: const EdgeInsets.fromLTRB(24, 20, 24, 12), child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(entry.kind.label, style: Theme.of(context).textTheme.labelLarge),
            TextField(key: ValueKey('title-${entry.id}'), controller: _title, readOnly: _busy,
              textInputAction: TextInputAction.done,
              style: Theme.of(context).textTheme.headlineSmall,
              decoration: const InputDecoration(
                border: InputBorder.none, hintText: '标题', isDense: true,
              )),
            const Divider(),
            if (entry.kind != EntryKind.volume)
              Expanded(child: TextField(
                key: ValueKey('body-${entry.id}'),
                controller: _body, readOnly: _busy, expands: true, maxLines: null,
                keyboardType: TextInputType.multiline, textAlignVertical: TextAlignVertical.top,
                style: const TextStyle(fontSize: 17, height: 1.8),
                decoration: const InputDecoration(border: InputBorder.none, hintText: '在这里写下正文……'),
              )),
          ],
        )),
      ))),
      Padding(padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4), child: Row(
        children: [
          Text(_saveFailed ? '保存失败 · 请检查标题或重试' : _dirty ? '尚未保存' : '已保存到本机'),
          const Spacer(),
          ValueListenableBuilder<TextEditingValue>(valueListenable: _body,
            builder: (context, value, child) => Text('${value.text.runes.length} 字符')),
        ],
      )),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final wide = MediaQuery.sizeOf(context).width >= 760;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyS, control: true): () => unawaited(_flush()),
        const SingleActivator(LogicalKeyboardKey.keyS, meta: true): () => unawaited(_flush()),
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
          key: _sheet,
          appBar: AppBar(
            title: Text(_focus ? '专注写作' : '章间'),
            leading: !wide && !_focus ? IconButton(
              tooltip: '打开目录', onPressed: () => _sheet.currentState?.openDrawer(),
              icon: const Icon(Icons.menu),
            ) : null,
            actions: [
              if (_entry != null)
                IconButton(onPressed: _busy ? null : () => unawaited(_flush()),
                  tooltip: '保存', icon: const Icon(Icons.save_outlined)),
              IconButton(onPressed: () => setState(() => _focus = !_focus),
                tooltip: _focus ? '退出专注' : '专注模式',
                icon: Icon(_focus ? Icons.fullscreen_exit : Icons.fullscreen)),
              PopupMenuButton<String>(
                enabled: !_busy,
                tooltip: '更多操作',
                onSelected: (value) {
                  switch (value) {
                    case 'import': unawaited(_import());
                    case 'backup': unawaited(_export(plainText: false));
                    case 'txt': unawaited(_export(plainText: true));
                    case 'history': unawaited(_history());
                    case 'remove': unawaited(_moveToTrash());
                    case 'trash': unawaited(_trash());
                    case 'ai': unawaited(_ai());
                  }
                },
                itemBuilder: (_) => [
                  const PopupMenuItem(value: 'import', child: Text('导入作品包或文本')),
                  if (_work != null) ...[
                    const PopupMenuItem(value: 'backup', child: Text('导出完整作品包')),
                    const PopupMenuItem(value: 'txt', child: Text('导出整书 TXT')),
                    const PopupMenuItem(value: 'ai', child: Text('AI 资料助手')),
                    const PopupMenuItem(value: 'trash', child: Text('回收站')),
                  ],
                  if (_entry != null) ...[
                    const PopupMenuItem(value: 'history', child: Text('历史版本')),
                    const PopupMenuItem(value: 'remove', child: Text('移入回收站')),
                  ],
                ],
              ),
            ],
          ),
          drawer: wide || _focus ? null : Drawer(child: _sidebar(
            closeDrawer: () => _sheet.currentState?.closeDrawer(),
          )),
          body: Row(children: [
            if (wide && !_focus) SizedBox(width: 248, child: _sidebar()),
            Expanded(child: _page()),
          ]),
        ),
      ),
    );
  }
}

class _NameDialog extends StatefulWidget {
  const _NameDialog({required this.heading});
  final String heading;
  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  final _controller = TextEditingController();
  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }
  void _submit() {
    final title = _controller.text.trim();
    if (title.isNotEmpty) Navigator.pop(context, title);
  }
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.heading),
    content: TextField(controller: _controller, autofocus: true, onSubmitted: (_) => _submit(),
      decoration: const InputDecoration(labelText: '标题')),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
      FilledButton(onPressed: _submit, child: const Text('创建')),
    ],
  );
}
