//! The SQLite schemas of every database the server writes, each at its one known version.
//!
//! The text of each statement is exactly what SQLite keeps in `sqlite_schema.sql` for it, so a
//! file made here and a file made by any other writer of the same schema compare equal row by
//! row (type, name, tbl_name, sql in rowid order). Never reformat a statement: the whitespace is
//! part of the contract. A schema change is a change of the on-disk contract; there is no
//! upgrade path, and a file at another version is refused (see `store.zig`).

/// One schema object: a table, index, trigger or virtual table, by the name SQLite gives it.
pub const Object = struct {
    name: []const u8,
    sql: [:0]const u8,
};

pub const Kind = enum {
    /// `<root>/.ymir/local/project.db`
    project,
    /// `<root>/.ymir/local/sessions/<id>/session.db`
    session,
    /// `<root>/.ymir/local/runs/<id>/session.db`: a subagent run's conversation, no version.
    run_session,
    /// `<state>/planner.db`
    planner,
    /// `<state>/host.db`: made with the schema, no code reads or writes it.
    host,
    /// `<state>/trust.db`, `<state>/mcp.db`, `<state>/plugins.db`: consent, no version.
    trust,
    mcp,
    plugins,
    /// `<state>/ymir.db`: global values by key, the sessions' prompt queues, the answer log,
    /// the model prices, and the global usage ledger.
    ymir,
};

pub const Schema = struct {
    objects: []const Object,
    /// The `PRAGMA user_version` of a file at this schema.
    version: u32,
    /// True: the file has a version, and its objects are made once on an empty file. False:
    /// the file has no version (0), and each missing object is made on open.
    versioned: bool,
};

pub fn of(kind: Kind) Schema {
    return switch (kind) {
        .project => .{ .objects = &project, .version = 6, .versioned = true },
        .session => .{ .objects = &session, .version = 4, .versioned = true },
        .run_session => .{ .objects = &run_session, .version = 0, .versioned = false },
        .planner => .{ .objects = &planner, .version = 3, .versioned = true },
        .host => .{ .objects = &host, .version = 1, .versioned = true },
        .trust => .{ .objects = &trust, .version = 0, .versioned = false },
        .mcp => .{ .objects = &mcp, .version = 0, .versioned = false },
        .plugins => .{ .objects = &plugins, .version = 0, .versioned = false },
        .ymir => .{ .objects = &ymir, .version = 5, .versioned = true },
    };
}

const setting_table: Object = .{ .name = "setting", .sql =
    \\CREATE TABLE setting (key TEXT PRIMARY KEY, value TEXT NOT NULL, author TEXT NOT NULL DEFAULT '', at INTEGER NOT NULL)
};

const policy_event_table: Object = .{ .name = "policy_event", .sql =
    \\CREATE TABLE policy_event (id INTEGER PRIMARY KEY AUTOINCREMENT, at INTEGER NOT NULL,
    \\ run TEXT NOT NULL DEFAULT '', call_id TEXT NOT NULL, tool TEXT NOT NULL, action TEXT NOT NULL,
    \\ decision TEXT NOT NULL CHECK(decision IN ('deny','ask','sandbox_deny')), rule TEXT NOT NULL DEFAULT '',
    \\ layer TEXT NOT NULL DEFAULT '',
    \\ answer TEXT NOT NULL DEFAULT '' CHECK(answer IN ('','allow_once','allow_session','allow_project','deny','timeout','unattended')),
    \\ answered_by TEXT NOT NULL DEFAULT '', answered_at INTEGER NOT NULL DEFAULT 0, note TEXT NOT NULL DEFAULT '')
};

const project = [_]Object{
    .{ .name = "session", .sql =
    \\CREATE TABLE session (id TEXT PRIMARY KEY, kind TEXT NOT NULL CHECK(kind IN ('user','run')), title TEXT NOT NULL DEFAULT '',
    \\ parent TEXT NOT NULL DEFAULT '', backend TEXT NOT NULL DEFAULT 'ymir', created INTEGER NOT NULL,
    \\ last_seq INTEGER NOT NULL DEFAULT 0, last_active INTEGER NOT NULL DEFAULT 0)
    },
    .{ .name = "session_active", .sql =
    \\CREATE INDEX session_active ON session (last_active)
    },
    setting_table,
    .{ .name = "share", .sql =
    \\CREATE TABLE share (id TEXT PRIMARY KEY, session TEXT NOT NULL, level TEXT NOT NULL CHECK(level IN ('view','mail','drive','admin')),
    \\ label TEXT NOT NULL DEFAULT '', created_by TEXT NOT NULL, created_at INTEGER NOT NULL, expires_at INTEGER NOT NULL DEFAULT 0,
    \\ revoked_at INTEGER NOT NULL DEFAULT 0, from_seq INTEGER NOT NULL DEFAULT 0, uses INTEGER NOT NULL DEFAULT 0,
    \\ last_used INTEGER NOT NULL DEFAULT 0, token_hash TEXT NOT NULL UNIQUE)
    },
    .{ .name = "share_session", .sql =
    \\CREATE INDEX share_session ON share (session)
    },
    .{ .name = "request", .sql =
    \\CREATE TABLE request (seq INTEGER PRIMARY KEY AUTOINCREMENT, at INTEGER NOT NULL, op TEXT NOT NULL, sender TEXT NOT NULL,
    \\ run TEXT NOT NULL DEFAULT '', body TEXT NOT NULL DEFAULT '', reply TEXT NOT NULL DEFAULT '')
    },
    .{ .name = "reply", .sql =
    \\CREATE TABLE reply (key TEXT PRIMARY KEY, at INTEGER NOT NULL, body TEXT NOT NULL)
    },
    .{ .name = "link", .sql =
    \\CREATE TABLE link (a TEXT NOT NULL, b TEXT NOT NULL, kind TEXT NOT NULL, PRIMARY KEY (a, b, kind))
    },
    .{ .name = "claim", .sql =
    \\CREATE TABLE claim (owner TEXT NOT NULL, pattern TEXT NOT NULL, at INTEGER NOT NULL, note TEXT NOT NULL DEFAULT '',
    \\ PRIMARY KEY (owner, pattern))
    },
    .{ .name = "plan", .sql =
    \\CREATE TABLE plan (id TEXT PRIMARY KEY CHECK(id GLOB 'pl_[0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z]'),
    \\ session TEXT NOT NULL DEFAULT '', owner_run TEXT NOT NULL DEFAULT '',
    \\ title TEXT NOT NULL, summary TEXT NOT NULL DEFAULT '',
    \\ state INTEGER NOT NULL DEFAULT 0 CHECK(typeof(state)='integer' AND state BETWEEN 0 AND 2),
    \\ created INTEGER NOT NULL, updated INTEGER NOT NULL)
    },
    .{ .name = "plan_state", .sql =
    \\CREATE INDEX plan_state ON plan (state, updated)
    },
    .{ .name = "step", .sql =
    \\CREATE TABLE step (plan TEXT NOT NULL, n INTEGER NOT NULL, title TEXT NOT NULL, summary TEXT NOT NULL DEFAULT '',
    \\ state INTEGER NOT NULL DEFAULT 0 CHECK(typeof(state)='integer' AND state BETWEEN 0 AND 4), who TEXT NOT NULL DEFAULT '',
    \\ brief TEXT NOT NULL DEFAULT '', updated INTEGER NOT NULL, notes TEXT NOT NULL DEFAULT '', skills TEXT NOT NULL DEFAULT '',
    \\ PRIMARY KEY (plan, n))
    },
    .{ .name = "plan_link", .sql =
    \\CREATE TABLE plan_link (plan TEXT NOT NULL, a INTEGER NOT NULL, b INTEGER NOT NULL,
    \\ kind INTEGER NOT NULL CHECK(typeof(kind)='integer' AND kind BETWEEN 0 AND 1), PRIMARY KEY (plan, a, b, kind))
    },
    .{ .name = "criterion", .sql =
    \\CREATE TABLE criterion (plan TEXT NOT NULL, n INTEGER NOT NULL, k INTEGER NOT NULL, text TEXT NOT NULL, pass INTEGER,
    \\ note TEXT NOT NULL DEFAULT '', PRIMARY KEY (plan, n, k))
    },
    .{ .name = "entry", .sql =
    \\CREATE TABLE entry (id INTEGER PRIMARY KEY AUTOINCREMENT, plan TEXT NOT NULL, n INTEGER NOT NULL CHECK(typeof(n)='integer' AND n>0),
    \\ kind INTEGER NOT NULL CHECK(typeof(kind)='integer' AND kind BETWEEN 0 AND 3),
    \\ verdict INTEGER NOT NULL DEFAULT 0 CHECK(typeof(verdict)='integer' AND verdict BETWEEN 0 AND 2),
    \\ body TEXT NOT NULL CHECK(typeof(body)='text' AND length(CAST(body AS BLOB)) BETWEEN 1 AND 65536),
    \\ author TEXT NOT NULL, created INTEGER NOT NULL, source TEXT NOT NULL DEFAULT '',
    \\ CHECK((kind=2 AND verdict IN (1,2)) OR (kind!=2 AND verdict=0)))
    },
    .{ .name = "entry_step", .sql =
    \\CREATE INDEX entry_step ON entry (plan, n, kind, id)
    },
    .{ .name = "entry_source", .sql =
    \\CREATE UNIQUE INDEX entry_source ON entry (source) WHERE source!=''
    },
    .{ .name = "plan_delete", .sql =
    \\CREATE TRIGGER plan_delete AFTER DELETE ON plan BEGIN
    \\ DELETE FROM step WHERE plan=OLD.id; DELETE FROM plan_link WHERE plan=OLD.id;
    \\ DELETE FROM criterion WHERE plan=OLD.id; DELETE FROM entry WHERE plan=OLD.id; END
    },
    .{ .name = "decision", .sql =
    \\CREATE TABLE decision (id INTEGER PRIMARY KEY AUTOINCREMENT, at INTEGER NOT NULL, session TEXT NOT NULL, key TEXT NOT NULL,
    \\ question TEXT NOT NULL, answer TEXT NOT NULL)
    },
    .{ .name = "decision_key", .sql =
    \\CREATE INDEX decision_key ON decision (key)
    },
    .{ .name = "summary", .sql =
    \\CREATE TABLE summary (session TEXT PRIMARY KEY, at INTEGER NOT NULL, through_seq INTEGER NOT NULL, text TEXT NOT NULL)
    },
    .{ .name = "run_summary", .sql =
    \\CREATE TABLE run_summary (run TEXT PRIMARY KEY, project_id TEXT NOT NULL, parent_session TEXT NOT NULL DEFAULT '',
    \\ of TEXT NOT NULL DEFAULT '', agent TEXT NOT NULL DEFAULT '', model TEXT NOT NULL DEFAULT '', task_title TEXT NOT NULL DEFAULT '',
    \\ plan TEXT NOT NULL DEFAULT '', step INTEGER NOT NULL DEFAULT 0, state TEXT NOT NULL, result TEXT NOT NULL DEFAULT '',
    \\ error TEXT NOT NULL DEFAULT '', created_ms INTEGER NOT NULL DEFAULT 0, started_ms INTEGER NOT NULL DEFAULT 0,
    \\ ended_ms INTEGER NOT NULL DEFAULT 0, attempts INTEGER NOT NULL DEFAULT 0, restarts INTEGER NOT NULL DEFAULT 0,
    \\ input INTEGER NOT NULL DEFAULT 0, output INTEGER NOT NULL DEFAULT 0, cache_read INTEGER NOT NULL DEFAULT 0,
    \\ cache_write INTEGER NOT NULL DEFAULT 0, cost REAL NOT NULL DEFAULT 0, branch TEXT NOT NULL DEFAULT '',
    \\ base TEXT NOT NULL DEFAULT '', base_commit TEXT NOT NULL DEFAULT '', tip TEXT NOT NULL DEFAULT '',
    \\ landed_commit TEXT NOT NULL DEFAULT '', commits_json TEXT NOT NULL DEFAULT '[]', retained_ref TEXT NOT NULL DEFAULT '',
    \\ verdicts_json TEXT NOT NULL DEFAULT '[]', files_changed INTEGER NOT NULL DEFAULT 0, insertions INTEGER NOT NULL DEFAULT 0,
    \\ deletions INTEGER NOT NULL DEFAULT 0, lessons_json TEXT NOT NULL DEFAULT '[]', cleanup_outcome TEXT NOT NULL DEFAULT '',
    \\ cleanup_why TEXT NOT NULL DEFAULT '', kind TEXT NOT NULL DEFAULT '',
    \\ strategy TEXT NOT NULL DEFAULT '', source TEXT NOT NULL DEFAULT '',
    \\ turns INTEGER NOT NULL DEFAULT 0, stall_ms INTEGER NOT NULL DEFAULT 0,
    \\ false_pass INTEGER)
    },
    .{ .name = "run", .sql =
    \\CREATE TABLE run (id TEXT PRIMARY KEY, parent TEXT NOT NULL, name TEXT NOT NULL DEFAULT '', state TEXT NOT NULL,
    \\ created INTEGER NOT NULL, ended INTEGER NOT NULL DEFAULT 0, data TEXT NOT NULL, answer TEXT NOT NULL DEFAULT '',
    \\ metadata TEXT, session TEXT NOT NULL DEFAULT '',
    \\ orchestrator TEXT NOT NULL DEFAULT '', plan TEXT NOT NULL DEFAULT '',
    \\ step INTEGER NOT NULL DEFAULT 0, cost_reported REAL NOT NULL DEFAULT 0, cost_estimate REAL)
    },
    .{ .name = "run_parent", .sql =
    \\CREATE INDEX run_parent ON run (parent)
    },
    .{ .name = "run_orchestrator", .sql =
    \\CREATE INDEX run_orchestrator ON run (orchestrator)
    },
    .{ .name = "mail", .sql =
    \\CREATE TABLE mail (id INTEGER PRIMARY KEY AUTOINCREMENT, at INTEGER NOT NULL,
    \\ sender TEXT NOT NULL, recipient TEXT NOT NULL, text TEXT NOT NULL,
    \\ urgent INTEGER NOT NULL DEFAULT 0, call INTEGER NOT NULL DEFAULT 0,
    \\ reply_to INTEGER NOT NULL DEFAULT 0, read INTEGER NOT NULL DEFAULT 0,
    \\ hops INTEGER NOT NULL DEFAULT 0, chain TEXT NOT NULL DEFAULT '',
    \\ delivered INTEGER NOT NULL DEFAULT 0, failed TEXT NOT NULL DEFAULT '',
    \\ kind TEXT, priority TEXT,
    \\ run TEXT, status TEXT, exit INTEGER, tip TEXT, verdict TEXT)
    },
    .{ .name = "mail_to", .sql =
    \\CREATE INDEX mail_to ON mail (recipient, read)
    },
    .{ .name = "mail_reply", .sql =
    \\CREATE INDEX mail_reply ON mail (reply_to)
    },
    .{ .name = "kv", .sql =
    \\CREATE TABLE kv (key TEXT PRIMARY KEY, value TEXT NOT NULL)
    },
    .{ .name = "event", .sql =
    \\CREATE TABLE event (seq INTEGER PRIMARY KEY AUTOINCREMENT, at INTEGER NOT NULL, run TEXT NOT NULL, kind TEXT NOT NULL,
    \\ text TEXT NOT NULL)
    },
    .{ .name = "bell", .sql =
    \\CREATE TABLE bell (port INTEGER PRIMARY KEY, who TEXT NOT NULL, pid INTEGER NOT NULL)
    },
    .{ .name = "bell_who", .sql =
    \\CREATE INDEX bell_who ON bell (who)
    },
    .{ .name = "search_doc", .sql =
    \\CREATE TABLE search_doc (id INTEGER PRIMARY KEY, source INTEGER NOT NULL, unit TEXT NOT NULL,
    \\ path TEXT NOT NULL, line INTEGER NOT NULL, title TEXT NOT NULL, body TEXT NOT NULL)
    },
    .{ .name = "search_doc_unit", .sql =
    \\CREATE INDEX search_doc_unit ON search_doc (source, unit)
    },
    .{ .name = "search_unit", .sql =
    \\CREATE TABLE search_unit (source INTEGER NOT NULL, unit TEXT NOT NULL, stamp TEXT NOT NULL,
    \\ PRIMARY KEY (source, unit))
    },
    .{ .name = "task_context_task", .sql =
    \\CREATE TABLE task_context_task (
    \\ id TEXT PRIMARY KEY, project_id TEXT NOT NULL, owner TEXT NOT NULL, publisher TEXT NOT NULL,
    \\ generation INTEGER NOT NULL DEFAULT 1, version INTEGER NOT NULL DEFAULT 0,
    \\ planner_store TEXT NOT NULL, planner_id TEXT NOT NULL,
    \\ created INTEGER NOT NULL, expires INTEGER NOT NULL, hard_expires INTEGER NOT NULL,
    \\ closed INTEGER NOT NULL DEFAULT 0)
    },
    .{ .name = "task_context_bundle", .sql =
    \\CREATE TABLE task_context_bundle (
    \\ task TEXT NOT NULL, generation INTEGER NOT NULL, version INTEGER NOT NULL,
    \\ schema INTEGER NOT NULL DEFAULT 1, hash TEXT NOT NULL, idem TEXT NOT NULL,
    \\ bytes INTEGER NOT NULL, created INTEGER NOT NULL,
    \\ PRIMARY KEY(task,version), UNIQUE(task,generation,idem))
    },
    .{ .name = "task_context_record", .sql =
    \\CREATE TABLE task_context_record (
    \\ task TEXT NOT NULL, version INTEGER NOT NULL, position INTEGER NOT NULL,
    \\ key TEXT NOT NULL, kind TEXT NOT NULL, summary TEXT NOT NULL, hash TEXT NOT NULL,
    \\ data BLOB NOT NULL, bytes INTEGER NOT NULL,
    \\ PRIMARY KEY(task,version,key), UNIQUE(task,version,position))
    },
    .{ .name = "task_context_expiry", .sql =
    \\CREATE INDEX task_context_expiry ON task_context_task(expires)
    },
    .{ .name = "mail_sender", .sql =
    \\CREATE INDEX mail_sender ON mail (sender, id)
    },
};

const session = [_]Object{
    .{ .name = "meta", .sql =
    \\CREATE TABLE meta (k INTEGER PRIMARY KEY CHECK(k=0), id TEXT NOT NULL, parent TEXT NOT NULL DEFAULT '',
    \\ fork_seq INTEGER NOT NULL DEFAULT 0, fork_item TEXT NOT NULL DEFAULT '', created INTEGER NOT NULL, title TEXT NOT NULL DEFAULT '')
    },
    .{ .name = "event", .sql =
    \\CREATE TABLE event (seq INTEGER PRIMARY KEY AUTOINCREMENT, type TEXT NOT NULL, turn TEXT NOT NULL DEFAULT '',
    \\ item TEXT NOT NULL DEFAULT '', author TEXT NOT NULL DEFAULT '', at INTEGER NOT NULL, data TEXT NOT NULL)
    },
    .{ .name = "event_item", .sql =
    \\CREATE INDEX event_item ON event (item)
    },
    .{ .name = "item", .sql =
    \\CREATE TABLE item (id TEXT PRIMARY KEY, seq INTEGER NOT NULL, kind TEXT NOT NULL, data TEXT NOT NULL)
    },
    .{ .name = "item_seq", .sql =
    \\CREATE INDEX item_seq ON item (seq)
    },
    .{ .name = "queue", .sql =
    \\CREATE TABLE queue (id INTEGER PRIMARY KEY AUTOINCREMENT, pos INTEGER NOT NULL, mode TEXT NOT NULL DEFAULT 'queue'
    \\ CHECK(mode IN ('queue','steer')), author TEXT NOT NULL DEFAULT '', text TEXT NOT NULL, images TEXT NOT NULL DEFAULT '[]',
    \\ at INTEGER NOT NULL)
    },
    .{ .name = "inbox", .sql =
    \\CREATE TABLE inbox (id INTEGER PRIMARY KEY AUTOINCREMENT, at INTEGER NOT NULL, sender TEXT NOT NULL, text TEXT NOT NULL,
    \\ urgent INTEGER NOT NULL DEFAULT 0, call INTEGER NOT NULL DEFAULT 0, reply_to INTEGER NOT NULL DEFAULT 0,
    \\ read INTEGER NOT NULL DEFAULT 0, hops INTEGER NOT NULL DEFAULT 0, chain TEXT NOT NULL DEFAULT '')
    },
    .{ .name = "inbox_unread", .sql =
    \\CREATE INDEX inbox_unread ON inbox (read, id)
    },
    setting_table,
    .{ .name = "peer", .sql =
    \\CREATE TABLE peer (link_id TEXT PRIMARY KEY, link TEXT NOT NULL, level TEXT NOT NULL CHECK(level IN ('view','mail','drive','admin')),
    \\ label TEXT NOT NULL UNIQUE, added_by TEXT NOT NULL, added_at INTEGER NOT NULL)
    },
    policy_event_table,
};

const run_session = [_]Object{ in_place.agent_message, setting_table, policy_event_table };

// The statements keep their tab indents: the text is what SQLite keeps for them.
const ymir = [_]Object{
    .{ .name = "kv", .sql = "CREATE TABLE kv (key TEXT PRIMARY KEY, " ++
        "value BLOB NOT NULL, at INTEGER NOT NULL)" },
    .{
        .name = "queue",
        .sql = "CREATE TABLE queue (session TEXT NOT NULL, " ++
            "pos INTEGER NOT NULL, text TEXT NOT NULL, at INTEGER NOT NULL,\n" ++
            "\tPRIMARY KEY (session, pos))",
    },
    .{
        .name = "queue_image",
        .sql = "CREATE TABLE queue_image (session TEXT NOT NULL, " ++
            "pos INTEGER NOT NULL, k INTEGER NOT NULL, name TEXT NOT NULL,\n" ++
            "\tdata BLOB NOT NULL, PRIMARY KEY (session, pos, k))",
    },
    .{ .name = "ask_log", .sql = "CREATE TABLE ask_log (at INTEGER NOT NULL, " ++
        "cwd TEXT NOT NULL, session TEXT NOT NULL, key TEXT NOT NULL,\n" ++
        "\tquestion TEXT NOT NULL, answer TEXT NOT NULL)" },
    .{ .name = "ask_log_key", .sql = "CREATE INDEX ask_log_key ON ask_log (cwd, key)" },
    .{ .name = "model_price", .sql = "CREATE TABLE model_price (\n" ++
        "\tprovider TEXT NOT NULL, model TEXT NOT NULL,\n" ++
        "\tkind TEXT NOT NULL CHECK(kind IN ('manual','fetched')),\n" ++
        "\tsource_url TEXT NOT NULL, currency TEXT NOT NULL CHECK(currency='USD'),\n" ++
        "\tunit TEXT NOT NULL CHECK(unit='per_million_tokens'), " ++
        "fetched_at INTEGER NOT NULL CHECK(fetched_at>=0),\n" ++
        "\tstate TEXT NOT NULL CHECK(state IN ('valid','estimated')), snapshot TEXT NOT NULL,\n" ++
        "\tPRIMARY KEY(provider,model,kind,source_url),\n" ++
        "\tCHECK((kind='manual' AND source_url='') OR (kind='fetched' AND source_url!='')))" },
    .{ .name = "usage_ledger", .sql = "CREATE TABLE usage_ledger (\n" ++
        "\tid INTEGER PRIMARY KEY,\n" ++
        "\tts_ms INTEGER NOT NULL,\n" ++
        "\tproject_id TEXT NOT NULL DEFAULT '',\n" ++
        "\tproject_path TEXT NOT NULL DEFAULT '',\n" ++
        "\tsession_id TEXT NOT NULL DEFAULT '',\n" ++
        "\troot_session_id TEXT NOT NULL DEFAULT '',\n" ++
        "\trun_id TEXT NOT NULL DEFAULT '',\n" ++
        "\tprovider TEXT NOT NULL,\n" ++
        "\tmodel TEXT NOT NULL,\n" ++
        "\trate_model TEXT NOT NULL DEFAULT '',\n" ++
        "\tkind TEXT NOT NULL CHECK(kind IN ('conversation','summary','keepwarm','tool')),\n" ++
        "\tspeed TEXT NOT NULL DEFAULT 'standard' " ++
        "CHECK(speed IN ('standard','fast','ultrafast')),\n" ++
        "\tmodel_calls INTEGER NOT NULL DEFAULT 1 CHECK(model_calls >= 0),\n" ++
        "\tinput_tokens INTEGER NOT NULL DEFAULT 0 CHECK(input_tokens >= 0),\n" ++
        "\tcache_read_tokens INTEGER NOT NULL DEFAULT 0 CHECK(cache_read_tokens >= 0),\n" ++
        "\tcache_write_tokens INTEGER NOT NULL DEFAULT 0 CHECK(cache_write_tokens >= 0),\n" ++
        "\tcache_write_1h_tokens INTEGER NOT NULL DEFAULT 0 CHECK(cache_write_1h_tokens >= 0),\n" ++
        "\toutput_tokens INTEGER NOT NULL DEFAULT 0 CHECK(output_tokens >= 0),\n" ++
        "\treasoning_tokens INTEGER NOT NULL DEFAULT 0 CHECK(reasoning_tokens >= 0),\n" ++
        "\treported_cost_usd REAL,\n" ++
        "\tdedupe_key TEXT\n" ++
        ")" },
    .{ .name = "usage_ledger_dedupe", .sql = "CREATE UNIQUE INDEX usage_ledger_dedupe " ++
        "ON usage_ledger (dedupe_key) WHERE dedupe_key IS NOT NULL" },
    .{ .name = "usage_ledger_ts", .sql = "CREATE INDEX usage_ledger_ts " ++
        "ON usage_ledger (ts_ms)" },
    .{ .name = "usage_ledger_project_ts", .sql = "CREATE INDEX usage_ledger_project_ts " ++
        "ON usage_ledger (project_id, ts_ms)" },
    .{ .name = "usage_ledger_session_ts", .sql = "CREATE INDEX usage_ledger_session_ts " ++
        "ON usage_ledger (session_id, ts_ms)" },
    .{ .name = "usage_ledger_root_session_ts", .sql = "CREATE INDEX " ++
        "usage_ledger_root_session_ts ON usage_ledger (root_session_id, ts_ms)" },
    .{ .name = "usage_ledger_provider_ts", .sql = "CREATE INDEX usage_ledger_provider_ts " ++
        "ON usage_ledger (provider, ts_ms)" },
};

/// Objects added when migrating `ymir.db` from version 4 to version 5.
pub const ymir_v5: []const Object = ymir[6..13];

const planner = [_]Object{
    .{ .name = "plan", .sql =
    \\CREATE TABLE plan (id INTEGER PRIMARY KEY, cwd TEXT NOT NULL, session TEXT NOT NULL DEFAULT '',
    \\ title TEXT NOT NULL, summary TEXT NOT NULL DEFAULT '', state INTEGER NOT NULL DEFAULT 0 CHECK(typeof(state)='integer' AND state BETWEEN 0 AND 2),
    \\ created INTEGER NOT NULL, updated INTEGER NOT NULL)
    },
    .{ .name = "plan_cwd", .sql =
    \\CREATE INDEX plan_cwd ON plan (cwd, state, updated)
    },
    .{ .name = "step", .sql =
    \\CREATE TABLE step (plan INTEGER NOT NULL, n INTEGER NOT NULL, title TEXT NOT NULL,
    \\ summary TEXT NOT NULL DEFAULT '', state INTEGER NOT NULL DEFAULT 0 CHECK(typeof(state)='integer' AND state BETWEEN 0 AND 4), who TEXT NOT NULL DEFAULT '',
    \\ brief TEXT NOT NULL DEFAULT '', updated INTEGER NOT NULL, notes TEXT NOT NULL DEFAULT '', skills TEXT NOT NULL DEFAULT '', kind TEXT NOT NULL DEFAULT '', PRIMARY KEY (plan, n))
    },
    .{ .name = "link", .sql =
    \\CREATE TABLE link (plan INTEGER NOT NULL, a INTEGER NOT NULL, b INTEGER NOT NULL, kind INTEGER NOT NULL CHECK(typeof(kind)='integer' AND kind BETWEEN 0 AND 1),
    \\ PRIMARY KEY (plan, a, b, kind))
    },
    .{ .name = "criterion", .sql =
    \\CREATE TABLE criterion (plan INTEGER NOT NULL, n INTEGER NOT NULL, k INTEGER NOT NULL,
    \\ text TEXT NOT NULL, pass INTEGER, note TEXT NOT NULL DEFAULT '', PRIMARY KEY (plan, n, k))
    },
    .{ .name = "plan_criterion_delete", .sql =
    \\CREATE TRIGGER plan_criterion_delete AFTER DELETE ON plan BEGIN DELETE FROM criterion WHERE plan=OLD.id; END
    },
    .{ .name = "plan_seq", .sql =
    \\CREATE TABLE plan_seq (k INTEGER PRIMARY KEY CHECK(k=0), last INTEGER NOT NULL)
    },
    .{ .name = "entry", .sql =
    \\CREATE TABLE entry (
    \\ id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\ plan INTEGER NOT NULL CHECK(typeof(plan)='integer'),
    \\ n INTEGER NOT NULL CHECK(typeof(n)='integer' AND n>0),
    \\ kind INTEGER NOT NULL CHECK(typeof(kind)='integer' AND kind BETWEEN 0 AND 3),
    \\ verdict INTEGER NOT NULL DEFAULT 0 CHECK(typeof(verdict)='integer' AND verdict BETWEEN 0 AND 2),
    \\ body TEXT NOT NULL CHECK(typeof(body)='text' AND length(CAST(body AS BLOB)) BETWEEN 1 AND 65536),
    \\ author TEXT NOT NULL CHECK(typeof(author)='text'),
    \\ created INTEGER NOT NULL CHECK(typeof(created)='integer'),
    \\ source TEXT NOT NULL DEFAULT '' CHECK(typeof(source)='text'),
    \\ CHECK((kind=2 AND verdict IN (1,2)) OR (kind!=2 AND verdict=0)))
    },
    .{ .name = "entry_step", .sql =
    \\CREATE INDEX entry_step ON entry(plan,n,kind,id)
    },
    .{ .name = "entry_source", .sql =
    \\CREATE UNIQUE INDEX entry_source ON entry(source) WHERE source!=''
    },
    .{ .name = "plan_entry_delete", .sql =
    \\CREATE TRIGGER plan_entry_delete AFTER DELETE ON plan BEGIN DELETE FROM entry WHERE plan=OLD.id; END
    },
    .{ .name = "run_verdict", .sql =
    \\CREATE TABLE run_verdict (
    \\ author TEXT PRIMARY KEY CHECK(typeof(author)='text' AND author!=''),
    \\ verdict INTEGER NOT NULL CHECK(verdict IN (1,2)),
    \\ body TEXT NOT NULL CHECK(typeof(body)='text' AND length(CAST(body AS BLOB)) BETWEEN 1 AND 65536),
    \\ created INTEGER NOT NULL CHECK(typeof(created)='integer'))
    },
    .{ .name = "decision", .sql =
    \\CREATE TABLE decision (
    \\ id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\ plan INTEGER NOT NULL CHECK(typeof(plan)='integer'),
    \\ n INTEGER NOT NULL DEFAULT 0 CHECK(typeof(n)='integer' AND n>=0),
    \\ what TEXT NOT NULL CHECK(typeof(what)='text' AND what!=''),
    \\ why TEXT NOT NULL CHECK(typeof(why)='text' AND why!=''),
    \\ evidence TEXT NOT NULL CHECK(typeof(evidence)='text' AND evidence!=''),
    \\ result TEXT NOT NULL DEFAULT '' CHECK(typeof(result)='text'),
    \\ author TEXT NOT NULL CHECK(typeof(author)='text'),
    \\ created INTEGER NOT NULL CHECK(typeof(created)='integer'),
    \\ updated INTEGER NOT NULL CHECK(typeof(updated)='integer'))
    },
    .{ .name = "decision_plan", .sql =
    \\CREATE INDEX decision_plan ON decision(plan,n,id)
    },
    .{ .name = "plan_decision_delete", .sql =
    \\CREATE TRIGGER plan_decision_delete AFTER DELETE ON plan BEGIN DELETE FROM decision WHERE plan=OLD.id; END
    },
};

const host = [_]Object{
    .{ .name = "project", .sql =
    \\CREATE TABLE project (id TEXT PRIMARY KEY, root TEXT NOT NULL UNIQUE, seen INTEGER NOT NULL)
    },
    .{ .name = "device", .sql =
    \\CREATE TABLE device (id TEXT PRIMARY KEY, name TEXT NOT NULL, key_hash TEXT NOT NULL UNIQUE, paired_at INTEGER NOT NULL,
    \\ revoked_at INTEGER NOT NULL DEFAULT 0)
    },
    .{ .name = "host_key", .sql =
    \\CREATE TABLE host_key (k INTEGER PRIMARY KEY CHECK(k=0), ref TEXT NOT NULL, hash TEXT NOT NULL)
    },
    .{ .name = "listener", .sql =
    \\CREATE TABLE listener (name TEXT PRIMARY KEY, config TEXT NOT NULL, updated INTEGER NOT NULL)
    },
};

const trust = [_]Object{
    .{ .name = "trust_meta", .sql =
    \\CREATE TABLE trust_meta (k TEXT PRIMARY KEY, v INTEGER NOT NULL) WITHOUT ROWID
    },
    .{ .name = "trusted_root", .sql =
    \\CREATE TABLE trusted_root (root TEXT PRIMARY KEY, how TEXT NOT NULL, at INTEGER NOT NULL) WITHOUT ROWID
    },
    // The `net_allow` hosts of a trusted root's shared settings file that the user accepted.
    .{ .name = "trusted_host", .sql =
    \\CREATE TABLE trusted_host (root TEXT NOT NULL, host TEXT NOT NULL, PRIMARY KEY (root, host)) WITHOUT ROWID
    },
};

const mcp = [_]Object{
    .{ .name = "mcp_config", .sql =
    \\CREATE TABLE mcp_config (
    \\ root TEXT NOT NULL, id TEXT NOT NULL, config TEXT NOT NULL,
    \\ trusted INTEGER NOT NULL DEFAULT 0, enabled INTEGER NOT NULL DEFAULT 0,
    \\ PRIMARY KEY(root,id)) WITHOUT ROWID
    },
};

const plugins = [_]Object{
    .{ .name = "plugin_policy", .sql =
    \\CREATE TABLE plugin_policy (
    \\ project_root TEXT NOT NULL,
    \\ plugin_id TEXT NOT NULL,
    \\ policy TEXT NOT NULL,
    \\ PRIMARY KEY (project_root, plugin_id)
    \\) WITHOUT ROWID
    },
};

/// The live runs of project.db: queued, running or sleeping; failed with a resume due; or ended
/// with a cleanup that waits for a person (the server's `CleanupWhy.NEEDS_YOU`). The index
/// `in_place.run_live` and the query that lists a session's subagents hold this same text:
/// SQLite uses a partial index only when the query holds its condition.
pub const RUN_LIVE_WHERE =
    \\(state IN ('queued', 'running', 'sleeping')
    \\ OR (state = 'failed' AND json_extract(data, '$.retry_at') > 0)
    \\ OR (coalesce(json_extract(data, '$.cleanup'), '') NOT IN ('done', 'deleted')
    \\ AND substr(json_extract(data, '$.cleanup_why'), 1, 11) = 'needs you: '))
;

/// Tables made on first use; the file's version stays. Pass them to `store.ensure`.
pub const in_place = struct {
    /// session.db: the conversation the session's agent sends to the model.
    pub const agent_message: Object = .{ .name = "agent_message", .sql =
        \\CREATE TABLE agent_message (n INTEGER PRIMARY KEY AUTOINCREMENT, at INTEGER NOT NULL,
        \\ data TEXT NOT NULL, ctx_window INTEGER NOT NULL DEFAULT 0)
    };
    /// session.db: native provider attempts, including retries and calls without an answer.
    pub const provider_request: Object = .{ .name = "provider_request", .sql =
        \\CREATE TABLE IF NOT EXISTS provider_request (n INTEGER PRIMARY KEY, kind TEXT NOT NULL,
        \\ request_start_ms INTEGER NOT NULL, request_end_ms INTEGER NOT NULL,
        \\ first_token_ms INTEGER)
    };
    /// session.db: the items of one kind in seq order: the snapshot's skill baseline reads
    /// only its two kinds. A file made before it gets it when its writer opens.
    pub const item_kind_seq: Object = .{ .name = "item_kind_seq", .sql =
        \\CREATE INDEX item_kind_seq ON item (kind, seq)
    };
    /// session.db: the events of one type in seq order: the snapshot's turn and queue reads.
    pub const event_type_seq: Object = .{ .name = "event_type_seq", .sql =
        \\CREATE INDEX event_type_seq ON event (type, seq)
    };
    /// session.db: the audit of the user's `!!` shell lines, which bypass the policy check.
    /// Made at the first `!!` line of a session; a file without it is valid.
    pub const user_bypass: Object = .{ .name = "user_bypass", .sql =
        \\CREATE TABLE user_bypass (id INTEGER PRIMARY KEY AUTOINCREMENT, at INTEGER NOT NULL, item TEXT NOT NULL,
        \\ author TEXT NOT NULL, client TEXT NOT NULL DEFAULT '', cwd TEXT NOT NULL, command TEXT NOT NULL,
        \\ exit INTEGER, ended_at INTEGER NOT NULL DEFAULT 0)
    };
    /// project.db: subagent approvals.
    pub const approval: Object = .{ .name = "approval", .sql =
        \\CREATE TABLE approval (id INTEGER PRIMARY KEY, at INTEGER NOT NULL, origin TEXT NOT NULL, holder TEXT NOT NULL, nonce TEXT NOT NULL, body TEXT NOT NULL, taken INTEGER NOT NULL DEFAULT 0, answer TEXT NOT NULL DEFAULT '', answered_by TEXT NOT NULL DEFAULT '', note TEXT NOT NULL DEFAULT '', answered_at INTEGER NOT NULL DEFAULT 0)
    };
    /// project.db: a subagent's result.
    pub const run_result: Object = .{ .name = "run_result", .sql =
        \\CREATE TABLE run_result (run TEXT PRIMARY KEY, at INTEGER NOT NULL, data TEXT NOT NULL)
    };
    /// project.db: per-reader cursor for changes{}.
    pub const changes_cursor: Object = .{ .name = "changes_cursor", .sql =
        \\CREATE TABLE changes_cursor (reader TEXT PRIMARY KEY,
        \\ cursor TEXT NOT NULL, at INTEGER NOT NULL)
    };
    /// project.db: per-reader seen commits for changes{}.
    pub const changes_seen: Object = .{ .name = "changes_seen", .sql =
        \\CREATE TABLE changes_seen (reader TEXT NOT NULL, sha TEXT NOT NULL,
        \\ first_seen_ms INTEGER NOT NULL, PRIMARY KEY (reader, sha))
    };
    /// project.db: the open inline stage of a main or oracle caller.
    pub const inline_stage: Object = .{ .name = "inline_stage", .sql =
        \\CREATE TABLE inline_stage (owner TEXT PRIMARY KEY, stage_id TEXT NOT NULL,
        \\ verb TEXT NOT NULL, started_ms INTEGER NOT NULL, start_rowid INTEGER NOT NULL,
        \\ base_head TEXT NOT NULL)
    };
    /// project.db: a subagent's test record; `run_test_run` goes with it.
    pub const run_test: Object = .{ .name = "run_test", .sql =
        \\CREATE TABLE run_test (run TEXT NOT NULL, at INTEGER NOT NULL, data TEXT NOT NULL)
    };
    pub const run_test_run: Object = .{ .name = "run_test_run", .sql =
        \\CREATE INDEX run_test_run ON run_test (run)
    };
    /// project.db: a plan's token profile at its end.
    pub const plan_profile: Object = .{ .name = "plan_profile", .sql =
        \\CREATE TABLE plan_profile (plan TEXT PRIMARY KEY, ended INTEGER NOT NULL,
        \\ schema INTEGER NOT NULL, data TEXT NOT NULL)
    };
    /// project.db: daily spend rollup per model and provider; preserved across run purges.
    pub const spend_daily: Object = .{ .name = "spend_daily", .sql =
        \\CREATE TABLE spend_daily (day TEXT NOT NULL, provider TEXT NOT NULL,
        \\ model TEXT NOT NULL, runs INTEGER NOT NULL DEFAULT 0,
        \\ input INTEGER NOT NULL DEFAULT 0, output INTEGER NOT NULL DEFAULT 0,
        \\ cache_read INTEGER NOT NULL DEFAULT 0, cache_write INTEGER NOT NULL DEFAULT 0,
        \\ cost_reported REAL NOT NULL DEFAULT 0, cost_estimate REAL,
        \\ PRIMARY KEY (day, provider, model))
    };
    /// project.db: the lesson index.
    pub const lesson: Object = .{ .name = "lesson", .sql =
        \\CREATE TABLE lesson (id INTEGER PRIMARY KEY AUTOINCREMENT, topic TEXT NOT NULL, slug TEXT NOT NULL,
        \\ title TEXT NOT NULL, symptom TEXT NOT NULL DEFAULT '', cause TEXT NOT NULL DEFAULT '', fix TEXT NOT NULL DEFAULT '',
        \\ body TEXT NOT NULL DEFAULT '', paths TEXT NOT NULL DEFAULT '[]', symbols TEXT NOT NULL DEFAULT '[]',
        \\ created INTEGER NOT NULL DEFAULT 0, updated INTEGER NOT NULL DEFAULT 0, verified_commit TEXT NOT NULL DEFAULT '',
        \\ md_path TEXT NOT NULL UNIQUE, md_hash TEXT NOT NULL DEFAULT '', md_stamp TEXT NOT NULL DEFAULT '', md_size INTEGER NOT NULL DEFAULT 0,
        \\ written INTEGER NOT NULL DEFAULT 0, needs_trim INTEGER NOT NULL DEFAULT 0, missing_paths TEXT NOT NULL DEFAULT '[]',
        \\ missing_symbols TEXT NOT NULL DEFAULT '[]', check_stamp TEXT NOT NULL DEFAULT '', checked INTEGER NOT NULL DEFAULT 0)
    };
    /// planner.db: the project's backlog (subagent/backlog.zig). AUTOINCREMENT: a removed
    /// item's id is never given again.
    pub const backlog: Object = .{ .name = "backlog", .sql =
        \\CREATE TABLE backlog (id INTEGER PRIMARY KEY AUTOINCREMENT, project TEXT NOT NULL,
        \\ kind TEXT NOT NULL CHECK(kind IN ('question','task','request','said','constraint')),
        \\ text TEXT NOT NULL CHECK(text!=''),
        \\ state TEXT NOT NULL DEFAULT 'open'
        \\ CHECK(state IN ('open','approved','rejected','done',
        \\  'blocked','queued','in_lane','dropped')),
        \\ answer TEXT NOT NULL DEFAULT '', answer_ref TEXT NOT NULL DEFAULT '',
        \\ answer_by TEXT NOT NULL DEFAULT '' CHECK(answer_by IN ('','user','fold')),
        \\ need TEXT NOT NULL DEFAULT '', done_ref TEXT NOT NULL DEFAULT '',
        \\ source TEXT NOT NULL DEFAULT '',
        \\ run TEXT NOT NULL DEFAULT '', rank INTEGER NOT NULL DEFAULT 0,
        \\ session TEXT NOT NULL DEFAULT '', decision TEXT NOT NULL DEFAULT '',
        \\ triaged INTEGER NOT NULL DEFAULT 0, said_id INTEGER NOT NULL DEFAULT 0,
        \\ created INTEGER NOT NULL, updated INTEGER NOT NULL)
    };
    pub const backlog_project: Object = .{ .name = "backlog_project", .sql =
        \\CREATE INDEX backlog_project ON backlog (project, state, id)
    };
    /// project.db: the live runs of each session in creation order, for the subagent list.
    pub const run_live: Object = .{
        .name = "run_live",
        .sql = "CREATE INDEX run_live ON run (orchestrator, created, id) WHERE " ++ RUN_LIVE_WHERE,
    };
    /// project.db: the branch ledger (subagent/branch_ledger.zig).
    pub const branch: Object = .{ .name = "branch", .sql =
        \\CREATE TABLE branch (run TEXT PRIMARY KEY, branch TEXT NOT NULL,
        \\ tip TEXT NOT NULL DEFAULT '', ahead INTEGER NOT NULL DEFAULT 0,
        \\ disposition TEXT NOT NULL CHECK(disposition IN
        \\ ('merge_pending','merged','held_for_user','rejected','superseded')),
        \\ by TEXT NOT NULL DEFAULT '', at INTEGER NOT NULL,
        \\ bundle TEXT NOT NULL DEFAULT '',
        \\ verdict TEXT CHECK(verdict IS NULL OR verdict IN ('approve','changes')),
        \\ verdict_run TEXT NOT NULL DEFAULT '', verdict_text TEXT NOT NULL DEFAULT '',
        \\ reason TEXT NOT NULL DEFAULT '')
    };
    pub const branch_disposition: Object = .{ .name = "branch_disposition", .sql =
        \\CREATE INDEX branch_disposition ON branch (disposition, at)
    };
    /// project.db: durable review verdicts for subagent lanes (subagent/branch_ledger.zig).
    pub const review: Object = .{ .name = "review", .sql =
        \\CREATE TABLE review (id INTEGER PRIMARY KEY AUTOINCREMENT,
        \\ lane TEXT NOT NULL, reviewer TEXT NOT NULL,
        \\ verdict TEXT NOT NULL CHECK(verdict IN ('approve','changes')),
        \\ text TEXT NOT NULL, at INTEGER NOT NULL)
    };
    pub const review_lane: Object = .{ .name = "review_lane", .sql =
        \\CREATE INDEX review_lane ON review (lane, at, id)
    };
    /// project.db: bundle prune events for the branch ledger (subagent/branch_ledger.zig).
    pub const branch_event: Object = .{ .name = "branch_event", .sql =
        \\CREATE TABLE branch_event (id INTEGER PRIMARY KEY AUTOINCREMENT,
        \\ run TEXT NOT NULL, branch TEXT NOT NULL, tip TEXT NOT NULL DEFAULT '',
        \\ size INTEGER NOT NULL DEFAULT 0,
        \\ reason TEXT NOT NULL CHECK(reason IN ('age','total','user','missing')),
        \\ at INTEGER NOT NULL)
    };
    pub const branch_event_run: Object = .{ .name = "branch_event_run", .sql =
        \\CREATE INDEX branch_event_run ON branch_event (run, at, id)
    };
    /// project.db: per-run paths and refs created by the engine (subagent/created_paths.zig).
    pub const created_path: Object = .{ .name = "created_path", .sql =
        \\CREATE TABLE created_path (run TEXT NOT NULL,
        \\ kind TEXT NOT NULL CHECK(kind IN
        \\ ('worktree','branch','run_folder','run_out','scratch','bundle')),
        \\ path TEXT NOT NULL,
        \\ created_at INTEGER NOT NULL,
        \\ removed_at INTEGER,
        \\ UNIQUE (run, kind, path))
    };
    pub const created_path_run: Object = .{ .name = "created_path_run", .sql =
        \\CREATE INDEX created_path_run ON created_path (run, removed_at)
    };
    /// project.db: durable workflow step journal (server/src/workflow/journal.zig).
    pub const workflow_step: Object = .{ .name = "workflow_step", .sql =
        \\CREATE TABLE workflow_step (
        \\ run TEXT NOT NULL,
        \\ n INTEGER NOT NULL,
        \\ verb TEXT NOT NULL,
        \\ args_hash TEXT NOT NULL,
        \\ input TEXT NOT NULL,
        \\ state TEXT NOT NULL CHECK(state IN ('pending','running','done','failed')),
        \\ child TEXT NOT NULL DEFAULT '',
        \\ result TEXT,
        \\ cause TEXT NOT NULL DEFAULT '',
        \\ log TEXT NOT NULL DEFAULT '',
        \\ attempt INTEGER NOT NULL DEFAULT 1,
        \\ created INTEGER NOT NULL,
        \\ ended INTEGER NOT NULL DEFAULT 0,
        \\ PRIMARY KEY (run, n)) WITHOUT ROWID
    };
    /// project.db: typed commitments (subagent/commitments.zig). AUTOINCREMENT: ids are not reused.
    pub const commitment: Object = .{ .name = "commitment", .sql =
        \\CREATE TABLE commitment (id INTEGER PRIMARY KEY AUTOINCREMENT,
        \\ text TEXT NOT NULL CHECK(text!=''),
        \\ kind TEXT NOT NULL CHECK(kind IN ('feature','fix','bench','tuning','text','cleanup')),
        \\ source_tag TEXT NOT NULL CHECK(source_tag IN
        \\ ('decision','user_message','mandate','review','blocked_lane')),
        \\ source_text TEXT NOT NULL DEFAULT '',
        \\ source_id INTEGER NOT NULL DEFAULT 0,
        \\ state_tag TEXT NOT NULL DEFAULT 'open' CHECK(state_tag IN
        \\ ('open','owned','in_lane','merged','verified','dropped')),
        \\ run TEXT NOT NULL DEFAULT '', branch TEXT NOT NULL DEFAULT '',
        \\ "commit" TEXT NOT NULL DEFAULT '', gate TEXT NOT NULL DEFAULT '',
        \\ test TEXT NOT NULL DEFAULT '', reason TEXT NOT NULL DEFAULT '',
        \\ by_user INTEGER NOT NULL DEFAULT 0,
        \\ created INTEGER NOT NULL, updated INTEGER NOT NULL)
    };
    pub const commitment_state: Object = .{ .name = "commitment_state", .sql =
        \\CREATE INDEX commitment_state ON commitment (state_tag, id)
    };
    /// project.db: typed commitment parts keyed by (commitment, kind) (subagent/commitments.zig).
    pub const commitment_part: Object = .{ .name = "commitment_part", .sql =
        \\CREATE TABLE commitment_part (commitment INTEGER NOT NULL,
        \\ kind TEXT NOT NULL CHECK(kind IN ('code','wiring','bench')),
        \\ state_tag TEXT NOT NULL DEFAULT 'open' CHECK(state_tag IN
        \\ ('open','owned','in_lane','merged','verified','dropped')),
        \\ run TEXT NOT NULL DEFAULT '', branch TEXT NOT NULL DEFAULT '',
        \\ "commit" TEXT NOT NULL DEFAULT '', gate TEXT NOT NULL DEFAULT '',
        \\ test TEXT NOT NULL DEFAULT '', reason TEXT NOT NULL DEFAULT '',
        \\ by_user INTEGER NOT NULL DEFAULT 0,
        \\ created INTEGER NOT NULL, updated INTEGER NOT NULL,
        \\ PRIMARY KEY (commitment, kind))
    };
    /// project.db: the search index; only when SQLite has FTS5.
    pub const search_fts: Object = .{ .name = "search_fts", .sql =
        \\CREATE VIRTUAL TABLE search_fts USING fts5(title, body, terms, path, tokenize='unicode61 remove_diacritics 2', prefix='2 3')
    };
};
