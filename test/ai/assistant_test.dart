import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:novel_workspace/ai/ai_channel.dart';
import 'package:novel_workspace/ai/assistant.dart';
import 'package:novel_workspace/workspace.dart';

class _Channel implements AiChannel {
  _Channel(this.responses);
  final List<Object> responses;
  final sent = <String>[];
  @override
  Future<String> complete({required List<AiMessage> messages}) async {
    sent.add(messages.last.text);
    return jsonEncode(responses[sent.length - 1]);
  }
}

const _item = {
  'fact': '钥匙出现', 'idea': '可能与失踪有关',
  'refs': [{'id': 1, 'quote': '她收起钥匙'}],
};
const _clue = {
  'title': '塔边的钥匙', 'summary': '# 钥匙', 'people': '阿晴',
  'first': '塔边', 'echoes': '待定', 'status': '未确认',
};
const _person = {
  'name': '阿晴', 'role': '守卫', 'personality': '待定', 'goals': '待定',
  'relations': '阿晴 → 阿林 · 姐弟', 'background': '待定',
};

void main() {
  test('counts title-only clues while excluding trash and other works', () {
    Entry clue(String id, String work, String body, {bool deleted = false}) =>
        Entry.fromRow({
          'id': id, 'work_id': work, 'kind': 'foreshadow', 'title': '钥匙',
          'body': body, 'version': 1, 'deleted_at': deleted ? 1 : null,
        });
    final active = SourceText.active('x', [
      clue('i', 'x', ''), clue('j', 'x', '有内容'),
      clue('k', 'x', '已删除', deleted: true), clue('l', 'y', '其他作品'),
    ]);
    expect(active.map((e) => e.id), ['i', 'j']);
    expect(ReadingDesk(active.map((e) => SourceText(e.title, e.body))).length, 1);
  });

  final desk = ReadingDesk([const SourceText('第二章', '她收起钥匙。')]);

  test('excludes deleted and unrelated entries', () {
    Entry entry(String id, bool deleted) => Entry.fromRow({
      'id': id, 'work_id': id, 'kind': 'chapter', 'version': 1,
      'deleted_at': deleted ? 1 : null, 'title': '章', 'body': '文',
    });
    expect(SourceText.active('a', [entry('a', true), entry('b', false)]), isEmpty);
  });

  test('searches beyond initial excerpts, reads a page and cites it', () async {
    final many = ReadingDesk([
      for (var i = 1; i < 6; i++) SourceText('第$i章', '河岸'),
      const SourceText('尾章', '她收起钥匙。'),
    ]);
    final channel = _Channel([
      {'tool': 'search', 'query': '钥匙'},
      {'tool': 'read', 'id': 6},
      {'items': [{..._item, 'refs': [{'id': 6, 'quote': '她收起钥匙'}]}]},
    ]);
    final result = await AuthorAssistant(channel).ask(many, AssistantMode.ask, '在哪里');
    expect(channel.sent.first, isNot(contains('尾章')));
    expect(channel.sent.last, contains('尾章'));
    expect(result.items.single.citations.single.label, contains('尾章'));
    expect(result.items.single.title, isNull);
    expect(many.batch(1).single.number, 6);
  });

  test('creates separate labeled previews with validated evidence', () async {
    for (final mode in [AssistantMode.people, AssistantMode.clues]) {
      final channel = _Channel([
        {'items': [{..._item, if (mode == AssistantMode.people) 'person': _person else 'clue': _clue}]},
      ]);
      final f = (await AuthorAssistant(channel).ask(desk, mode, '整理')).items.single;
      expect(f.preview, contains('AI 整理'));
      expect(f.preview, contains('推测（未确认）'));
      expect(f.preview, contains('第二章'));
      expect(f.preview, contains('她收起钥匙'));
      expect(f.preview, contains(mode == AssistantMode.people ? '姐弟' : r'\# 钥匙'));
    }
  });

  test('rejects writes, bad citations, unbounded queries and invalid statuses', () async {
    for (final response in [
      {'tool': 'save', 'id': 1},
      {'tool': 'read', 'id': 2},
      {'tool': 'search', 'query': '钥匙'},
      {'items': [{..._item, 'clue': {..._clue, 'status': '杜撰'}}]},
      {'items': [{..._item, 'clue': _clue, 'refs': [{'id': 1, 'quote': '不存在'}]}]},
      {'items': [{..._item, 'clue': _clue, 'kind': 'chapter'}]},
    ]) {
      final channel = _Channel(List<Object>.filled(3, response));
      await expectLater(AuthorAssistant(channel).ask(desk, AssistantMode.clues, '查'),
          throwsA(isA<AiException>()));
      expect(channel.sent.length, lessThanOrEqualTo(3));
    }
  });

  test('discussion retains context but cannot create cards', () async {
    final channel = _Channel([
      {'items': [{'fact': '', 'idea': '可能是误会', 'refs': []}]},
    ]);
    final reply = await AuthorAssistant(channel).ask(desk, AssistantMode.discuss, '继续',
        context: ['此前的假设']);
    expect(channel.sent.single, contains('此前的假设'));
    expect(reply.items.single.title, isNull);
  });

  test('a conflict requires two different quotes', () async {
    final channel = _Channel([{'items': [_item]}]);
    await expectLater(AuthorAssistant(channel).ask(desk, AssistantMode.check, '检查'),
        throwsA(isA<AiException>()));
  });
}
