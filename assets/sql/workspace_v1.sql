CREATE TABLE works (
  id TEXT PRIMARY KEY NOT NULL,
  title TEXT NOT NULL CHECK (length(trim(title)) > 0),
  created_at INTEGER NOT NULL
);
-- statement
CREATE TABLE entries (
  id TEXT PRIMARY KEY NOT NULL,
  work_id TEXT NOT NULL REFERENCES works(id) ON DELETE CASCADE,
  kind TEXT NOT NULL CHECK (kind IN ('volume', 'chapter', 'note', 'character')),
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
-- statement
CREATE TABLE revisions (
  entry_id TEXT NOT NULL REFERENCES entries(id) ON DELETE CASCADE,
  version INTEGER NOT NULL CHECK (version >= 1),
  title TEXT NOT NULL,
  body TEXT NOT NULL,
  saved_at INTEGER NOT NULL,
  PRIMARY KEY (entry_id, version)
);
