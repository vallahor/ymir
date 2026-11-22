-- Current private headless fixture schema. Source: planner.SCHEMA and ENTRY_SCHEMA.
CREATE TABLE IF NOT EXISTS plan (id INTEGER PRIMARY KEY, cwd TEXT NOT NULL, session TEXT NOT NULL DEFAULT '',
 title TEXT NOT NULL, summary TEXT NOT NULL DEFAULT '', state INTEGER NOT NULL DEFAULT 0 CHECK(typeof(state)='integer' AND state BETWEEN 0 AND 2),
 created INTEGER NOT NULL, updated INTEGER NOT NULL);
CREATE INDEX IF NOT EXISTS plan_cwd ON plan (cwd, state, updated);
CREATE TABLE IF NOT EXISTS step (plan INTEGER NOT NULL, n INTEGER NOT NULL, title TEXT NOT NULL,
 summary TEXT NOT NULL DEFAULT '', state INTEGER NOT NULL DEFAULT 0 CHECK(typeof(state)='integer' AND state BETWEEN 0 AND 4), who TEXT NOT NULL DEFAULT '',
 brief TEXT NOT NULL DEFAULT '', updated INTEGER NOT NULL, notes TEXT NOT NULL DEFAULT '', PRIMARY KEY (plan, n));
CREATE TABLE IF NOT EXISTS link (plan INTEGER NOT NULL, a INTEGER NOT NULL, b INTEGER NOT NULL, kind INTEGER NOT NULL CHECK(typeof(kind)='integer' AND kind BETWEEN 0 AND 1),
 PRIMARY KEY (plan, a, b, kind));
CREATE TABLE IF NOT EXISTS criterion (plan INTEGER NOT NULL, n INTEGER NOT NULL, k INTEGER NOT NULL,
 text TEXT NOT NULL, pass INTEGER, note TEXT NOT NULL DEFAULT '', PRIMARY KEY (plan, n, k));
CREATE TRIGGER IF NOT EXISTS plan_criterion_delete AFTER DELETE ON plan BEGIN DELETE FROM criterion WHERE plan=OLD.id; END;
CREATE TABLE IF NOT EXISTS entry (
 id INTEGER PRIMARY KEY AUTOINCREMENT,
 plan INTEGER NOT NULL CHECK(typeof(plan)='integer'),
 n INTEGER NOT NULL CHECK(typeof(n)='integer' AND n>0),
 kind INTEGER NOT NULL CHECK(typeof(kind)='integer' AND kind BETWEEN 0 AND 3),
 verdict INTEGER NOT NULL DEFAULT 0 CHECK(typeof(verdict)='integer' AND verdict BETWEEN 0 AND 2),
 body TEXT NOT NULL CHECK(typeof(body)='text' AND length(CAST(body AS BLOB)) BETWEEN 1 AND 65536),
 author TEXT NOT NULL CHECK(typeof(author)='text'),
 created INTEGER NOT NULL CHECK(typeof(created)='integer'),
 source TEXT NOT NULL DEFAULT '' CHECK(typeof(source)='text'),
 CHECK((kind=2 AND verdict IN (1,2)) OR (kind!=2 AND verdict=0)));
CREATE INDEX IF NOT EXISTS entry_step ON entry(plan,n,kind,id);
CREATE UNIQUE INDEX IF NOT EXISTS entry_source ON entry(source) WHERE source!='';
CREATE TRIGGER IF NOT EXISTS plan_entry_delete AFTER DELETE ON plan BEGIN DELETE FROM entry WHERE plan=OLD.id; END;
PRAGMA user_version = 3;
