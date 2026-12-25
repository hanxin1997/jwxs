enum EntryKind {
  volume('卷'), chapter('章节'), note('笔记'), character('人物卡'), foreshadow('伏笔');
  const EntryKind(this.label);
  final String label;
}

typedef Fields = Map<String, Object?>;

class Work {
  const Work(this.id, this.title);
  final String id;
  final String title;
  factory Work.fromRow(Fields row) => Work(row['id'] as String, row['title'] as String);
}

class Entry {
  Entry.fromRow(Fields row)
      : id = row['id'] as String,
        workId = row['work_id'] as String,
        kind = EntryKind.values.byName(row['kind'] as String),
        volumeId = row['volume_id'] as String?,
        title = row['title'] as String,
        body = row['body'] as String,
        version = row['version'] as int,
        deleted = row['deleted_at'] != null;
  final String id, workId, title, body;
  final String? volumeId;
  final EntryKind kind;
  final int version;
  final bool deleted;
}

class Revision {
  Revision.fromRow(Fields row)
      : version = row['version'] as int,
        title = row['title'] as String,
        body = row['body'] as String,
        savedAt = DateTime.fromMillisecondsSinceEpoch(row['saved_at'] as int);
  final int version;
  final String title, body;
  final DateTime savedAt;
}

class EditConflict implements Exception {
  const EditConflict();
}

/// Local UI and future API callers share these operations and version checks.
abstract interface class Workspace {
  Future<List<Work>> works();
  Future<Work> createWork(String title);
  Future<List<Entry>> entries(String workId, {bool deleted = false});
  Future<Entry> createEntry(String workId, EntryKind kind, String title,
      {String body = '', String? volumeId});
  Future<Entry> save(Entry base, {required String title, required String body});
  Future<void> setDeleted(Entry base, bool deleted);
  Future<List<Revision>> history(String entryId);
  Future<String> exportWork(String workId);
  Future<Work> importWork(String source);
}
