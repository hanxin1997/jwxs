import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:novel_workspace/sql_workspace.dart';
import 'package:novel_workspace/workspace.dart';

void main() {
  late SqlWorkspace workspace;
  setUpAll(sqfliteFfiInit);
  setUp(() async {
    final schema = await File('assets/sql/workspace_v1.sql').readAsString();
    workspace = await SqlWorkspace.open(
      databaseFactoryFfi, ':memory:', schema,
    );
  });
  tearDown(() => workspace.db.close());

  test('reopens with ordered works and entries', () async {
    final work = await workspace.createWork('长篇小说');
    final volume = await workspace.createEntry(work.id, EntryKind.volume, '第一卷');
    final chapter = await workspace.createEntry(
      work.id, EntryKind.chapter, '第一章', volumeId: volume.id,
    );
    final updated = await workspace.save(
      chapter, title: chapter.title, body: '你好，世界。\n第二段',
    );
    expect(updated.version, 2);
    expect((await workspace.entries(work.id)).map((e) => e.id), [volume.id, chapter.id]);
    expect((await workspace.history(chapter.id)).single.body, '');
  });

  test('rejects a stale save and preserves the latest text', () async {
    final work = await workspace.createWork('小说');
    final chapter = await workspace.createEntry(work.id, EntryKind.chapter, '第一章');
    await workspace.save(chapter, title: '第一章', body: '新稿');
    await expectLater(workspace.save(chapter, title: '旧稿', body: '旧稿'),
        throwsA(isA<EditConflict>()));
    expect((await workspace.entries(work.id)).single.body, '新稿');
  });

  test('export and import preserves data with independent identifiers', () async {
    final original = await workspace.createWork('作品');
    await workspace.createEntry(original.id, EntryKind.note, '人物设定', body: '林间的守夜人');
    final package = await workspace.exportWork(original.id);
    final restored = await workspace.importWork(package);
    final imported = (await workspace.entries(restored.id)).single;
    expect(imported.title, '人物设定');
    expect(imported.body, '林间的守夜人');
    expect(imported.id, isNot((await workspace.entries(original.id)).single.id));
  });

  test('creates and exports a foreshadow reference entry', () async {
    final work = await workspace.createWork('作品');
    final clue = await workspace.createEntry(
      work.id,
      EntryKind.foreshadow,
      '水塔边的钥匙',
      body: '状态：未回收',
    );
    expect(clue.kind, EntryKind.foreshadow);
    final archive = jsonDecode(await workspace.exportWork(work.id)) as Map<String, dynamic>;
    expect((archive['entries'] as List).single['kind'], 'foreshadow');
  });

  test('rejects unknown archive versions without partial import', () async {
    final work = await workspace.createWork('作品');
    final Map<String, dynamic> archive = jsonDecode(await workspace.exportWork(work.id));
    archive['version'] = 999;
    await expectLater(
      workspace.importWork(jsonEncode(archive)),
      throwsA(isA<FormatException>()),
    );
    expect((await workspace.works()).length, 1);
  });

  test('volume with active children cannot move to trash', () async {
    final work = await workspace.createWork('作品');
    final volume = await workspace.createEntry(work.id, EntryKind.volume, '第一卷');
    await workspace.createEntry(work.id, EntryKind.chapter, '第一章', volumeId: volume.id);
    await expectLater(
      workspace.setDeleted(volume, true),
      throwsA(isA<FormatException>()),
    );
  });

  test('chapter cannot be created inside a deleted or unrelated volume', () async {
    final a = await workspace.createWork('甲');
    final b = await workspace.createWork('乙');
    final volume = await workspace.createEntry(a.id, EntryKind.volume, '第一卷');
    await expectLater(
      workspace.createEntry(b.id, EntryKind.chapter, '第一章', volumeId: volume.id),
      throwsA(isA<FormatException>()),
    );
    await workspace.setDeleted(volume, true);
    await expectLater(
      workspace.createEntry(a.id, EntryKind.chapter, '第一章', volumeId: volume.id),
      throwsA(isA<FormatException>()),
    );
  });

  test('v1 and v2 archives preserve revisions and independent clue IDs', () async {
    final work = await workspace.createWork('旧作');
    await workspace.createEntry(work.id, EntryKind.chapter, '开篇', body: '正文');
    final legacy = await workspace.exportWork(work.id);
    expect(jsonDecode(legacy)['version'], 1);
    final restored = await workspace.importWork(legacy);
    final card = await workspace.createEntry(restored.id, EntryKind.foreshadow, '钥匙', body: '旧');
    await workspace.save(card, title: card.title, body: '新');
    final current = await workspace.exportWork(restored.id);
    expect(jsonDecode(current)['version'], 2);
    final copy = await workspace.importWork(current);
    final next = (await workspace.entries(copy.id)).last;
    expect(next.kind, EntryKind.foreshadow);
    expect(next.id, isNot(card.id));
    expect((await workspace.history(next.id)).single.body, '旧');
    await workspace.setDeleted(next, true);
    expect((await workspace.entries(copy.id)).single.body, '正文');
    final trashed = (await workspace.entries(copy.id, deleted: true)).single;
    await workspace.setDeleted(trashed, false);
    expect((await workspace.entries(copy.id)).last.body, '新');
  });

  test('opening a v1 file keeps chapter history and the volume constraint', () async {
    final dir = await Directory.systemTemp.createTemp('novel_migration_');
    addTearDown(() => dir.delete(recursive: true));
    final path = '${dir.path}/test.sqlite';
    final schema = await File('assets/sql/workspace_v1.sql').readAsString();
    final old = await databaseFactoryFfi.openDatabase(path, options: OpenDatabaseOptions(
      version: 1, onCreate: (db, _) async {
        for (final part in schema.split('-- statement')) {
          await db.execute(part.trim());
        }
      },
    ));
    try {
      final store = SqlWorkspace(old);
      final book = await store.createWork('旧书');
      final v = await store.createEntry(book.id, EntryKind.volume, '卷');
      final c = await store.createEntry(book.id, EntryKind.chapter, '章', body: '旧文', volumeId: v.id);
      await store.save(c, title: '章', body: '新文');
    } finally {
      await old.close();
    }
    final upgraded = await SqlWorkspace.open(databaseFactoryFfi, path, schema);
    try {
      final id = (await upgraded.works()).single.id;
      final entries = await upgraded.entries(id);
      expect(entries.last.body, '新文');
      expect((await upgraded.history(entries.last.id)).single.body, '旧文');
      await upgraded.createEntry(id, EntryKind.foreshadow, '钥匙');
      await expectLater(upgraded.createEntry(id, EntryKind.chapter, '错误', volumeId: entries.last.id),
          throwsA(isA<FormatException>()));
      expect(await upgraded.db.rawQuery('PRAGMA foreign_key_check'), isEmpty);
    } finally {
      await upgraded.db.close();
    }
  });
}
