import 'package:flutter/material_ui/material_ui.dart';

import 'ai/ai_channel.dart';
import 'ai/assistant.dart';
import 'ai/openai_channel.dart';
import 'workspace.dart';

Future<void> showAiPanel(BuildContext context, List<Entry> entries, {
  required String workId,
  required Future<List<Revision>> Function(String) history,
  required Future<void> Function(Finding) save,
}) => showDialog<void>(
  context: context,
  barrierDismissible: false,
  builder: (_) => _Panel(entries: entries, workId: workId, history: history, save: save),
);

class _Panel extends StatefulWidget {
  const _Panel({required this.entries, required this.workId, required this.history,
    required this.save});
  final String workId;
  final List<Entry> entries;
  final Future<List<Revision>> Function(String) history;
  final Future<void> Function(Finding) save;
  @override
  State<_Panel> createState() => _PanelState();
}

class _PanelState extends State<_Panel> {
  final _url = TextEditingController();
  final _model = TextEditingController();
  final _key = TextEditingController();
  final _question = TextEditingController();
  final _filter = TextEditingController();
  final _excerpt = TextEditingController();
  final _scroll = ScrollController();
  final _selected = <String>{};
  final _old = <String, SourceText>{};
  final _context = <String>[];
  final _results = <(String, AssistantReply)>[];
  final _saved = <String>{};
  late final _entries = SourceText.active(widget.workId, widget.entries);
  late final _volumes = {
    for (final e in widget.entries)
      if (e.workId == widget.workId && !e.deleted && e.kind == EntryKind.volume) e.id: e.title,
  };
  AssistantMode _mode = AssistantMode.ask;
  OpenAiChannel? _channel;
  bool _http = false, _busy = false, _full = false;
  String _message = '';
  final _addedClues = <Finding>[];

  @override
  void dispose() {
    _channel?.close();
    for (final c in [_url, _model, _key, _question, _filter, _excerpt]) {
      c.dispose();
    }
    _scroll.dispose();
    super.dispose();
  }

  String _label(Entry e) => [
    if (_volumes.containsKey(e.volumeId)) _volumes[e.volumeId]!,
    e.kind.label, e.title, 'v${e.version}',
  ].join(' · ');

  List<SourceText> get _sources => [
    for (final e in _entries)
      if (_selected.contains(e.id) && e.body.trim().isNotEmpty) SourceText(_label(e), e.body),
    ..._old.values,
    if (_excerpt.text.trim().isNotEmpty) SourceText('自选摘录', _excerpt.text),
  ];

  // An old reply can contain private excerpts. Never reuse it across scopes,
  // providers, or when switching from discussion to reference extraction.
  void _clear() {
    _context.clear();
    _results.clear();
    _message = '';
  }

  void _change(VoidCallback action) => setState(() {
    _clear();
    action();
  });

  Future<void> _history(Entry e) async {
    setState(() => _busy = true);
    try {
      final versions = await widget.history(e.id);
      if (!mounted) return;
      final revision = await showDialog<Revision>(context: context, builder: (ctx) =>
        SimpleDialog(title: const Text('选择旧稿 · 仅本次使用'), children: [
          if (versions.isEmpty) const Padding(padding: EdgeInsets.all(16), child: Text('暂无历史版本')),
          for (final v in versions)
            SimpleDialogOption(onPressed: v.body.trim().isEmpty ? null : () => Navigator.pop(ctx, v),
              child: Text('v${v.version} · ${v.title}\n${v.savedAt} · ${v.body.length} 字符')),
        ]));
      if (mounted && revision != null) {
        _change(() => _old[e.id] = SourceText(
          '旧稿 · ${e.kind.label} · ${revision.title} · v${revision.version}', revision.body));
      }
    } catch (_) {
      if (mounted) setState(() => _message = '无法读取旧稿。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _send() async {
    if (_busy) return;
    final desk = ReadingDesk(_sources);
    var q = _question.text.trim();
    if (q.isEmpty && _mode != AssistantMode.ask && _mode != AssistantMode.discuss) {
      q = _mode.example;
    }
    if (desk.length == 0 || q.isEmpty || q.length > 1500) {
      setState(() => _message = '请选择资料，并填写 1 到 1500 字符的问题。');
      return;
    }
    final count = _full ? desk.batches : 1;
    setState(() {
      _busy = true;
      _message = '';
    });
    OpenAiChannel? client;
    try {
      if (count > 1) {
        final proceed = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
          title: const Text('分批通读'),
          content: Text('将向所填服务发送全部所选资料，共 $count 批，最多 ${3 * count} 次请求。各批单独分析，可能重复或遗漏跨批关联。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('确认发送')),
          ],
        ));
        if (!mounted || proceed != true) return;
      }
      client = OpenAiChannel(baseUrl: _url.text.trim(), model: _model.text.trim(),
          apiKey: _key.text.trim(), allowInsecureHttp: _http);
      _channel = client;
      final assistant = AuthorAssistant(client);
      final prior = List<String>.of(_context);
      for (var i = 0; i < count; i++) {
        if (!mounted || _channel == null) return;
        setState(() => _message = '正在查阅 · 第 ${i + 1} / $count 批');
        final reply = await assistant.ask(desk, _mode, q,
            batch: _full ? i : null, context: prior);
        if (!mounted || _channel == null) return;
        setState(() {
          _results.add((count > 1 ? '$q · 第 ${i + 1} / $count 批' : q, reply));
          if (_mode == AssistantMode.ask || _mode == AssistantMode.discuss) {
            _context.add('作者 · $q');
            for (final f in reply.items) {
              _context.add('上轮回答 · ${f.fact}\n推测 · ${f.idea}');
            }
            if (_context.length > 6) _context.removeRange(0, _context.length - 6);
          }
        });
      }
      _question.clear();
      setState(() => _message = '');
    } on AiException catch (error) {
      if (mounted && _channel != null) {
        setState(() => _message = error.message);
      } else if (mounted && client == null) {
        setState(() => _message = error.message);
      }
    } catch (_) {
      if (mounted) setState(() => _message = '分析失败，已完成的批次仍可查看。');
    } finally {
      client?.close();
      _channel = null;
      if (mounted) {
        setState(() => _busy = false);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
        });
      }
    }
  }

  Future<void> _preview(Finding f) async {
    if (_busy || _saved.contains(f.preview)) return;
    final kind = f.person == null ? EntryKind.foreshadow : EntryKind.character;
    final duplicate = _entries.any((e) => e.kind == kind && e.title == f.title) ||
        _created.contains((kind, f.title!));
    final confirmed = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
      title: Text('核对${kind.label} · ${f.title}'),
      scrollable: true,
      content: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (duplicate) const Text('已有同名资料，继续将另建一条。'),
        const Text('请核对原文和推测。保存只会新增资料。'),
        const Divider(),
        SelectableText(f.preview),
      ]),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('返回')),
        FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text('确认新建${kind.label}')),
      ],
    ));
    if (confirmed != true || !mounted || _busy) return;
    setState(() => _busy = true);
    try {
      await widget.save(f);
      if (!mounted) return;
      setState(() {
        _created.add((kind, f.title!));
        _saved.add(f.preview);
        if (f.clue != null) _addedClues.add(f);
        _message = '已新建${kind.label}「${f.title}」，重新打开助手即可检索。';
      });
    } catch (_) {
      if (mounted) setState(() => _message = '资料保存失败，草案仍可重试。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  final _created = <(EntryKind, String)>{};

  Widget _field(TextEditingController c, String label, {bool secret = false}) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: TextField(controller: c, enabled: !_busy, obscureText: secret,
      autocorrect: !secret, enableSuggestions: !secret,
      onChanged: (_) => _change(() {}),
      decoration: InputDecoration(labelText: label)),
  );

  Widget _finding(Finding f) => Card(child: Padding(
    padding: const EdgeInsets.all(14),
    child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (f.title != null) Text([f.title, f.clue?.status].whereType<String>().join(' · '),
          style: Theme.of(context).textTheme.titleMedium),
      if (f.relations.isNotEmpty) SelectableText(f.relations),
      if (f.fact.isNotEmpty) SelectableText('资料所述 · ${f.fact}'),
      if (f.idea.isNotEmpty) SelectableText('推测与讨论 · ${f.idea}'),
      for (final c in f.citations)
        ExpansionTile(tilePadding: EdgeInsets.zero, title: Text('「${c.quote}」'),
          subtitle: Text(c.label), children: [SelectableText(c.passage.text)]),
      if (f.title != null)
        OutlinedButton(onPressed: _busy || _saved.contains(f.preview) ? null : () => _preview(f),
          child: Text(_saved.contains(f.preview) ? '已新建' : '核对并新建${f.person == null ? '伏笔' : '人物卡'}')),
    ]),
  ));

  @override
  Widget build(BuildContext context) {
    final filter = _filter.text.trim().toLowerCase();
    final filtered = _entries.where((e) => filter.isEmpty ||
        _label(e).toLowerCase().contains(filter) || e.body.toLowerCase().contains(filter));
    final clues = _entries.where((e) => e.kind == EntryKind.foreshadow).toList();
    final total = clues.length + _addedClues.length;
    final sources = _sources;
    return Dialog.fullscreen(child: Scaffold(
      appBar: AppBar(
        leading: IconButton(icon: const Icon(Icons.close), tooltip: '关闭并清除会话',
          onPressed: _busy && _channel == null ? null : () => Navigator.pop(context)),
        title: const Text('AI 资料助手'),
        actions: [TextButton(onPressed: _busy ? null : () => setState(_clear), child: const Text('清空对话'))],
      ),
      body: SafeArea(child: Center(child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 820),
        child: SingleChildScrollView(controller: _scroll, padding: const EdgeInsets.all(16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            ExpansionTile(
              title: Text('本书已登记 $total 条伏笔'),
              subtitle: const Text('本地清单 · 不含未保存的 AI 候选'),
              children: [
                if (total == 0) const ListTile(title: Text('还没有登记伏笔，可从伏笔总览中核对新建。')),
                for (final e in clues)
                  ExpansionTile(title: Text(e.title), children: [
                    SelectableText(e.body.trim().isEmpty ? '仅标题，尚未填写内容' : e.body),
                  ]),
                for (final f in _addedClues)
                  ExpansionTile(title: Text(f.title!), children: [SelectableText(f.preview)]),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(spacing: 6, children: [
              for (final mode in AssistantMode.values)
                ChoiceChip(label: Text(mode.label), selected: _mode == mode,
                  onSelected: _busy ? null : (_) => _change(() => _mode = mode)),
            ]),
            ExpansionTile(title: const Text('渠道设置'), initiallyExpanded: true,
              subtitle: const Text('OpenAI 兼容 · 关闭后清除密钥和对话'),
              children: [
                _field(_url, '服务地址'), _field(_model, '模型 ID'),
                _field(_key, 'API 密钥（可选）', secret: true),
                CheckboxListTile(value: _http, title: const Text('允许非本机 HTTP 明文传输'),
                  onChanged: _busy ? null : (v) => setState(() => _http = v ?? false)),
              ]),
            ExpansionTile(title: Text('资料范围 · 已选 ${sources.length} 份'), initiallyExpanded: true,
              subtitle: const Text('变更资料、模式或渠道会清空回答。搜索只筛选列表，旧稿需单独选择。'),
              children: [
                TextField(controller: _filter, enabled: !_busy,
                  decoration: const InputDecoration(prefixIcon: Icon(Icons.search), labelText: '本地搜索标题或原文'),
                  onChanged: (_) => setState(() {})),
                Wrap(spacing: 6, children: [
                  TextButton(onPressed: _busy ? null : () => _change(() {
                    _selected.addAll(filtered.where((e) => e.body.trim().isNotEmpty).map((e) => e.id));
                  }), child: Text(filter.isEmpty ? '选择全书' : '追加搜索结果')),
                  for (final v in _volumes.entries)
                    TextButton(onPressed: _busy ? null : () => _change(() {
                      _selected.addAll(_entries.where((e) => e.volumeId == v.key && e.body.trim().isNotEmpty).map((e) => e.id));
                    }), child: Text('＋${v.value}')),
                  TextButton(onPressed: _busy ? null : () => _change(() {
                    _selected.clear();
                    _old.clear();
                    _excerpt.clear();
                    _filter.clear();
                  }), child: const Text('清除选择')),
                ]),
                SizedBox(height: 195, child: ListView(children: [
                  for (final e in filtered)
                    CheckboxListTile(value: _selected.contains(e.id), title: Text(_label(e)),
                      subtitle: Text('${e.body.length} 字符'),
                      onChanged: _busy || e.body.trim().isEmpty ? null : (v) => _change(() {
                        if (v == true) { _selected.add(e.id); } else { _selected.remove(e.id); }
                      }),
                      secondary: IconButton(icon: const Icon(Icons.history), tooltip: '选择旧稿',
                        onPressed: _busy ? null : () => _history(e))),
                ])),
                for (final item in _old.entries)
                  ListTile(title: Text(item.value.label), trailing: IconButton(
                    icon: const Icon(Icons.close), onPressed: _busy ? null : () => _change(() => _old.remove(item.key)))),
                TextField(controller: _excerpt, enabled: !_busy, minLines: 2, maxLines: 5,
                  onChanged: (_) => _change(() {}),
                  decoration: const InputDecoration(labelText: '可另贴摘录或删减后的原文')),
              ]),
            if (sources.isNotEmpty) ExpansionTile(title: const Text('核对可发送的全部资料'),
              children: [for (final s in sources) ExpansionTile(title: Text(s.label),
                  children: [SelectableText(s.body)])]),
            SwitchListTile(value: _full, title: const Text('分批通读所选资料'),
              subtitle: const Text('关闭时按需取片段，适合追问。通读适合排查遗漏，各批独立分析。'),
              onChanged: _busy ? null : (v) => setState(() => _full = v)),
            const Text('发送后，服务可按需查阅所选资料的标题和内容，并收到问题及最近对话。仅人物卡和伏笔可经核对后新建。'),
            const SizedBox(height: 12),
            for (final entry in _results) ...[
              const Divider(),
              SelectableText(entry.$1, style: Theme.of(context).textTheme.titleMedium),
              Text('本批查阅 ${entry.$2.pages} 个片段 · ${entry.$2.calls} 次请求 · ${entry.$2.items.length} 项'),
              if (entry.$2.items.isEmpty) const Text('未找到可核对的依据。可换关键词或扩大资料范围。'),
              for (final item in entry.$2.items) _finding(item),
            ],
            if (_busy) const LinearProgressIndicator(),
            if (_message.isNotEmpty) SelectableText(_message),
            const SizedBox(height: 12),
            TextField(controller: _question, enabled: !_busy, minLines: 1, maxLines: 4,
              decoration: InputDecoration(labelText: _mode.label, hintText: _mode.example)),
            const SizedBox(height: 10),
            if (_channel != null)
              OutlinedButton(onPressed: () => setState(() {
                _channel?.close();
                _channel = null;
                _message = '已停止，保留已完成的结果。';
              }), child: const Text('停止查询'))
            else
              FilledButton.icon(onPressed: _busy ? null : _send, icon: const Icon(Icons.send_outlined),
                label: Text('发送 · ${_mode.label}')),
          ]),
        ),
      ))),
    ));
  }
}
