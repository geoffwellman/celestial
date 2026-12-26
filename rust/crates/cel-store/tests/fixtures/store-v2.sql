-- A mail store of schema version 2 in charge of the workspace w, as `cel store switch`
-- made it from made-up mail, and one message sent since. Not to be changed: tests/schema.rs
-- shows that this build goes on with it.
PRAGMA user_version = 2;
PRAGMA journal_mode = WAL;
BEGIN TRANSACTION;
CREATE TABLE cursor (
  name TEXT PRIMARY KEY,
  body TEXT NOT NULL
) WITHOUT ROWID;
INSERT INTO "cursor" VALUES('ana','1100');
INSERT INTO "cursor" VALUES('root.ana','1000');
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
INSERT INTO "mail" VALUES(1,0,'{"id":"1000","ts":"t","to":"root","from":"ana","kind":"decision","message":"first"}',1,1);
INSERT INTO "mail" VALUES(2,84,'{"id":"900","ts":"t","to":"root","from":"ana","kind":"decision","message":"steps back"}',1,1);
INSERT INTO "mail" VALUES(3,172,'{"id":"1000","ts":"t","to":"ana","from":"root","kind":"status","message":"repeated id"}',1,1);
INSERT INTO "mail" VALUES(4,260,'{"id":"1100","ts":"t","kind":"resolution","ref":"1000","by":"me","to":"root","message":"resolved by me"}',1,1);
INSERT INTO "mail" VALUES(5,365,'{"id":"1050","ts":"t","to":"bob","from":"root","kind":"status","message":"out of order"}',1,1);
INSERT INTO "mail" VALUES(6,454,'{"id":"3000","ts":"t","to":"root","from":"ana","kind":"status","message":"sent"}',1,1);
CREATE TABLE mail_archive (
  seq INTEGER PRIMARY KEY,
  raw TEXT NOT NULL,
  nl  INTEGER NOT NULL DEFAULT 1 CHECK (nl IN (0, 1))
);
INSERT INTO "mail_archive" VALUES(1,'{"id":"500","ts":"t","to":"root","from":"ana","kind":"status","message":"old"}',1);
CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID;
INSERT INTO "meta" VALUES('authority','store');
INSERT INTO "meta" VALUES('changed','1798261498050979307');
INSERT INTO "meta" VALUES('import:archive','{"size":79,"sha256":"19f7fa53da684a2dd7d17e0dfc1803debda2c1ab2cc8528281cb36a616575ca5","mode":436}');
INSERT INTO "meta" VALUES('import:mail','{"size":454,"sha256":"a0d9781f607d414ebadf8a1a9c0b465c2982e8c281534312d62845e0a903f6c3","mode":436}');
INSERT INTO "meta" VALUES('len','535');
INSERT INTO "meta" VALUES('mailbox','1');
INSERT INTO "meta" VALUES('mode:w.ana.cursor','{"mode":436}');
INSERT INTO "meta" VALUES('mode:w.root.ana.cursor','{"mode":436}');
INSERT INTO "meta" VALUES('name','w');
INSERT INTO "meta" VALUES('rev','2');
INSERT INTO "meta" VALUES('written','1');
CREATE INDEX mail_off ON mail (off);
CREATE INDEX mail_unread ON mail (to_, id) WHERE rec = 1 AND kind IS NOT 'resolution';
CREATE INDEX mail_ref ON mail (ref, kind) WHERE ref IS NOT NULL;
CREATE INDEX mail_fp ON mail (fp, from_, to_) WHERE fp IS NOT NULL;
CREATE INDEX mail_via ON mail (via) WHERE via IS NOT NULL;
DELETE FROM "sqlite_sequence";
INSERT INTO "sqlite_sequence" VALUES('mail',6);
COMMIT;
