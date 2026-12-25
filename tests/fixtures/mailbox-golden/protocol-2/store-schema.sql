CREATE INDEX mail_fp ON mail (fp, from_, to_) WHERE fp IS NOT NULL;
CREATE INDEX mail_off ON mail (off);
CREATE INDEX mail_ref ON mail (ref, kind) WHERE ref IS NOT NULL;
CREATE INDEX mail_unread ON mail (to_, id) WHERE rec = 1 AND kind IS NOT 'resolution';
CREATE INDEX mail_via ON mail (via) WHERE via IS NOT NULL;
CREATE TABLE cursor (
  name TEXT PRIMARY KEY,
  body TEXT NOT NULL
) WITHOUT ROWID;
CREATE TABLE mail (
  seq   INTEGER PRIMARY KEY AUTOINCREMENT, -- never used again: a watcher asks for what is past the last it saw
  off   INTEGER NOT NULL,                  -- where the line starts in the mailbox file: the position `--seq` reports
  raw   TEXT NOT NULL,
  rec   INTEGER NOT NULL DEFAULT 1 CHECK (rec IN (0, 1)),
  nl    INTEGER NOT NULL DEFAULT 1 CHECK (nl IN (0, 1)),
  id    TEXT GENERATED ALWAYS AS (CASE WHEN rec = 1 AND json_type(raw, '$.id') = 'text' THEN json_extract(raw, '$.id') END) STORED,
  kind  TEXT GENERATED ALWAYS AS (CASE WHEN rec = 1 AND json_type(raw, '$.kind') = 'text' THEN json_extract(raw, '$.kind') END) STORED,
  to_   TEXT GENERATED ALWAYS AS (CASE WHEN rec = 1 AND json_type(raw, '$.to') = 'text' THEN json_extract(raw, '$.to') END) STORED,
  from_ TEXT GENERATED ALWAYS AS (CASE WHEN rec = 1 AND json_type(raw, '$.from') = 'text' THEN json_extract(raw, '$.from') END) STORED,
  ref   TEXT GENERATED ALWAYS AS (CASE WHEN rec = 1 AND json_type(raw, '$.ref') = 'text' THEN json_extract(raw, '$.ref') END) STORED,
  fp    TEXT GENERATED ALWAYS AS (CASE WHEN rec = 1 AND json_type(raw, '$.fp') = 'text' THEN json_extract(raw, '$.fp') END) STORED,
  via   TEXT GENERATED ALWAYS AS (CASE WHEN rec = 1 AND json_type(raw, '$.via') = 'text' THEN json_extract(raw, '$.via') END) STORED,
  CHECK (rec = 0 OR (json_valid(raw) AND json_type(raw) = 'object'))
);
CREATE TABLE mail_archive (
  seq INTEGER PRIMARY KEY,
  raw TEXT NOT NULL,
  nl  INTEGER NOT NULL DEFAULT 1 CHECK (nl IN (0, 1))
);
CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID;
CREATE TABLE sqlite_sequence(name,seq);
