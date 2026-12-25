import 'dart:convert';
import 'dart:math';

import 'package:sqflite_common/sqlite_api.dart';

import 'workspace.dart';

class SqlWorkspace implements Workspace {
  SqlWorkspace(this.db);
  final Database db;
  static final _random = Random.secure();
  static final _statements = RegExp(r'^-- statement\r?$', multiLine: true);
  static const _format = 'novel-workspace';

  static Future<SqlWorkspace> open(DatabaseFactory factory, String path, String schema) async {
    final database = await factory.openDatabase(path, options: OpenDatabaseOptions(
      version: 2,
      onConfigure: (db) => db.execute('PRAGMA foreign_keys = ON'),
      onCreate: (db, _) async {
        await _executeScript(db, schema);
        await _executeScript(db, _upgradeV2);
      },
      onUpgrade: (db, oldVersion, newVersion) async {
        if (oldVersion < 2) await _executeScript(db, _upgradeV2);
      },
    ));
    return SqlWorkspace(database);
  }

  // sqflite wraps both callbacks in transactions. Keep foreign keys enabled,
  // copy history before dropping its parent, then restore triggers and indexes.
  static Future<void> _executeScript(DatabaseExecutor db, String script) async {
    for (final statement in script.split(_statements)) {
      if (statement.trim().isNotEmpty) await db.execute(statement.trim());
    }
  }

  static const _upgradeV2 = r"""
ALTER TABLE revisions RENAME TO revisions_v1;
-- statement
ALTER TABLE entries RENAME TO entries_v1;
-- statement
CREATE TABLE entries (
  id TEXT PRIMARY KEY NOT NULL,
  work_id TEXT NOT NULL REFERENCES works(id) ON DELETE CASCADE,
  kind TEXT NOT NULL CHECK (kind IN ('volume', 'chapter', 'note', 'character', 'foreshadow')),
  volume_id TEXT,
  title TEXT NOT NULL CHECK (length(trim(title)) > 0),
  body TEXT NOT NULL DEFAULT '',
  position INTEGER NOT NULL CHECK (position >= 0),
  version INTEGER NOT NULL DEFAULT 1 CHECK (version >= 1),
  deleted_at INTEGER,
  updated_at INTEGER NOT NULL,
  UNIQUE (work_id, id),
  FOREIGN KEY (work_id, volume_id) REFERENCES entries(work_id, id),
  CHECK (volume_id IS NULL OR kind = 'chapter')
);
-- statement
CREATE TABLE revisions (
  entry_id TEXT NOT NULL REFERENCES entries(id) ON DELETE CASCADE,
  version INTEGER NOT NULL CHECK (version >= 1),
  title TEXT NOT NULL,
  body TEXT NOT NULL,
  saved_at INTEGER NOT NULL,
  PRIMARY KEY (entry_id, version)
);
-- statement
INSERT INTO entries (id,work_id,kind,volume_id,title,body,position,version,deleted_at,updated_at)
SELECT id,work_id,kind,volume_id,title,body,position,version,deleted_at,updated_at FROM entries_v1;
-- statement
INSERT INTO revisions (entry_id,version,title,body,saved_at)
SELECT entry_id,version,title,body,saved_at FROM revisions_v1;
-- statement
DROP TABLE revisions_v1;
-- statement
DROP TABLE entries_v1;
-- statement
-- The parent must be a volume within this work, including during import.
CREATE TRIGGER entries_parent_insert
BEFORE INSERT ON entries
WHEN NEW.volume_id IS NOT NULL AND NOT EXISTS (
  SELECT 1 FROM entries WHERE id = NEW.volume_id AND work_id = NEW.work_id AND kind = 'volume'
)
BEGIN
  SELECT RAISE(ABORT, 'invalid volume');
END;
-- statement
CREATE TRIGGER entries_parent_update
BEFORE UPDATE OF volume_id, work_id ON entries
WHEN NEW.volume_id IS NOT NULL AND NOT EXISTS (
  SELECT 1 FROM entries WHERE id = NEW.volume_id AND work_id = NEW.work_id AND kind = 'volume'
)
BEGIN
  SELECT RAISE(ABORT, 'invalid volume');
END;
-- statement
CREATE TRIGGER volumes_with_active_children_cannot_be_deleted
BEFORE UPDATE OF deleted_at ON entries
WHEN NEW.kind = 'volume'
  AND OLD.deleted_at IS NULL
  AND NEW.deleted_at IS NOT NULL
  AND EXISTS (
    SELECT 1 FROM entries
    WHERE volume_id = OLD.id AND deleted_at IS NULL
  )
BEGIN
  SELECT RAISE(ABORT, 'move chapters to trash first');
END;
-- statement
CREATE TRIGGER entries_kind_immutable
BEFORE UPDATE OF kind ON entries
WHEN NEW.kind <> OLD.kind
BEGIN
  SELECT RAISE(ABORT, 'immutable kind');
END;
-- statement
CREATE INDEX entries_work_order ON entries(work_id, deleted_at, position, id);
""";

  static int _now() => DateTime.now().millisecondsSinceEpoch;
  static String _id() => List.generate(16, (_) => _random.nextInt(256)
      .toRadixString(16).padLeft(2, '0')).join();

  static String _title(String value) {
    final result = value.trim();
    if (result.isEmpty) throw const FormatException('标题不能为空');
    return result;
  }

  static Future<Entry> _read(DatabaseExecutor tx, String id) async {
    final rows = await tx.query('entries', where: 'id = ?', whereArgs: [id]);
    if (rows.isEmpty) throw const EditConflict();
    return Entry.fromRow(rows.single);
  }

  @override
  Future<List<Work>> works() async =>
      (await db.query('works', orderBy: 'created_at, id')).map(Work.fromRow).toList();

  @override
  Future<Work> createWork(String title) async {
    final work = Work(_id(), _title(title));
    await db.insert('works', {'id': work.id, 'title': work.title, 'created_at': _now()});
    return work;
  }

  @override
  Future<List<Entry>> entries(String workId, {bool deleted = false}) async =>
      (await db.query('entries',
          where: 'work_id = ? AND deleted_at IS ${deleted ? 'NOT NULL' : 'NULL'}',
          whereArgs: [workId], orderBy: 'position, id')).map(Entry.fromRow).toList();

  @override
  Future<Entry> createEntry(String workId, EntryKind kind, String title,
      {String body = '', String? volumeId}) => db.transaction((tx) async {
    if (volumeId != null) {
      final volume = await _read(tx, volumeId);
      if (volume.deleted || volume.kind != EntryKind.volume || volume.workId != workId) {
        throw const FormatException('所选卷不可用');
      }
    }
    final order = await tx.rawQuery(
        'SELECT COALESCE(MAX(position), -1) + 1 AS next FROM entries WHERE work_id = ?', [workId]);
    final row = <String, Object?>{
      'id': _id(), 'work_id': workId, 'kind': kind.name, 'volume_id': volumeId,
      'title': _title(title), 'body': body, 'position': order.single['next'],
      'version': 1, 'deleted_at': null, 'updated_at': _now(),
    };
    await tx.insert('entries', row);
    return Entry.fromRow(row);
  });

  @override
  Future<Entry> save(Entry base, {required String title, required String body}) =>
      db.transaction((tx) async {
    final current = await _read(tx, base.id);
    if (current.deleted || current.version != base.version) throw const EditConflict();
    title = _title(title);
    if (current.body == body && current.title == title) return current;
    // Archive the old revision and update the current entry in the same transaction.
    await tx.insert('revisions', {
      'entry_id': current.id, 'version': current.version,
      'title': current.title, 'body': current.body, 'saved_at': _now(),
    });
    await tx.update('entries', {
      'title': title, 'body': body, 'version': current.version + 1, 'updated_at': _now(),
    }, where: 'id = ?', whereArgs: [current.id]);
    return _read(tx, current.id);
  });

  @override
  Future<void> setDeleted(Entry base, bool deleted) => db.transaction((tx) async {
    final current = await _read(tx, base.id);
    if (current.version != base.version) throw const EditConflict();
    if (current.deleted == deleted) return;
    if (deleted && current.kind == EntryKind.volume) {
      final children = await tx.query('entries',
          where: 'volume_id = ? AND deleted_at IS NULL', whereArgs: [current.id], limit: 1);
      if (children.isNotEmpty) throw const FormatException('请先将卷内章节移入回收站');
    }
    if (!deleted && current.volumeId != null) {
      final parent = await _read(tx, current.volumeId!);
      if (parent.deleted) throw const FormatException('请先恢复所属卷');
    }
    await tx.update('entries', {
      'deleted_at': deleted ? _now() : null,
      'version': current.version + 1, 'updated_at': _now(),
    }, where: 'id = ?', whereArgs: [current.id]);
  });

  @override
  Future<List<Revision>> history(String entryId) async =>
      (await db.query('revisions', where: 'entry_id = ?', whereArgs: [entryId],
          orderBy: 'version DESC')).map(Revision.fromRow).toList();

  @override
  Future<String> exportWork(String workId) => db.transaction((tx) async {
    final work = (await tx.query('works', where: 'id = ?', whereArgs: [workId])).single;
    final rows = await tx.query('entries', where: 'work_id = ?', whereArgs: [workId],
        orderBy: 'position, id');
    final versions = await tx.rawQuery(
        'SELECT r.* FROM revisions r JOIN entries e ON r.entry_id = e.id '
        'WHERE e.work_id = ? ORDER BY r.entry_id, r.version', [workId]);
    return const JsonEncoder.withIndent('  ').convert({
      'format': _format,
      // Continue emitting v1 for works that old clients can still read.
      'version': rows.any((row) => row['kind'] == 'foreshadow') ? 2 : 1,
      'work': work, 'entries': rows, 'revisions': versions,
    });
  });

  @override
  Future<Work> importWork(String source) async {
    final data = jsonDecode(source);
    if (data is! Map<String, dynamic> || data['format'] != _format || data['version'] is! int ||
        !const <int>{1, 2}.contains(data['version'])) {
      throw const FormatException('不支持的作品包格式');
    }
    final work = Work(_id(), _title(data['work']['title'] as String));
    final rows = (data['entries'] as List).cast<Map<String, dynamic>>();
    if (data['version'] == 1 && rows.any((r) => r['kind'] == 'foreshadow')) {
      throw const FormatException('伏笔记录需要第二版作品包');
    }
    final versions = (data['revisions'] as List).cast<Map<String, dynamic>>();
    final ids = {for (final row in rows) row['id'] as String: _id()};
    if (ids.length != rows.length) throw const FormatException('作品包中有重复编号');
    final byId = {for (final row in rows) row['id'] as String: row};
    // A restored work is independent of the original, including its chapter and history IDs.
    await db.transaction((tx) async {
      await tx.insert('works', {'id': work.id, 'title': work.title, 'created_at': _now()});
      for (final row in [...rows.where((r) => r['kind'] == 'volume'),
                        ...rows.where((r) => r['kind'] != 'volume')]) {
        final parent = row['volume_id'] as String?;
        if (parent != null && (!ids.containsKey(parent) ||
            (row['deleted_at'] == null && byId[parent]!['deleted_at'] != null))) {
          throw const FormatException('作品包中的章节归属有误');
        }
        await tx.insert('entries', {
          'id': ids[row['id']], 'work_id': work.id, 'kind': row['kind'] as String,
          'volume_id': ids[parent], 'title': _title(row['title'] as String),
          'body': row['body'] as String, 'position': row['position'] as int,
          'version': row['version'] as int, 'updated_at': row['updated_at'] as int,
          'deleted_at': row['deleted_at'] as int?,
        });
      }
      for (final row in versions) {
        final id = row['entry_id'] as String;
        final entry = byId[id];
        final version = row['version'] as int;
        if (entry == null || version >= (entry['version'] as int)) {
          throw const FormatException('作品包中的历史版本有误');
        }
        await tx.insert('revisions', {
          'entry_id': ids[id], 'version': version, 'title': row['title'] as String,
          'body': row['body'] as String, 'saved_at': row['saved_at'] as int,
        });
      }
    });
    return work;
  }
}
