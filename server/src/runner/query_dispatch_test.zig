//! Contract tests for unified `query{}` dispatch in `Coordination`.
const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Coordination = @import("coordination.zig");
const clock_module = @import("../clock.zig");
const sqlite = @import("../store/sqlite.zig");
const tree_module = @import("../scout/tree.zig");
const TreeFinder = @import("../syntax/tree_finder.zig");
const Store = @import("../scout/store.zig");
const git_run = @import("../git/run.zig");
const Scout = @import("../scout/tool.zig").Scout;
const start_scout = @import("../subagent/start_scout.zig");
const input_check = @import("../subagent/input_check.zig");
const context_budget = @import("../codemode/context_budget.zig");

const DispatchFixture = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    sys_clock: clock_module.SystemClock,
    root: []const u8,
    coord: Coordination,
    disk: tree_module.DiskTree,
    tf: TreeFinder,
    store: Store,
    scout: Scout,

    fn init(self: *DispatchFixture) !void {
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.arena_state = .init(testing.allocator);
        errdefer self.arena_state.deinit();
        const arena = self.arena_state.allocator();

        try self.tmp.dir.createDirPath(testing.io, ".ymir/local/sessions/s_disp");
        self.root = try self.tmp.dir.realPathFileAlloc(testing.io, ".", arena);

        // Create source files for repo/AST queries.
        try write_file(self.tmp.dir, "src/app.zig",
            \\const std = @import("std");
            \\
            \\pub fn send_packet(dst: []const u8) void {
            \\    const tag = "packet-v1";
            \\    log_event(dst, tag);
            \\}
            \\
            \\fn log_event(a: []const u8, b: []const u8) void {
            \\    _ = a;
            \\    _ = b;
            \\}
        );
        try write_file(self.tmp.dir, "docs/guide.md",
            \\# Guide
            \\```zig
            \\const x = 1;
            \\```
        );
        try write_file(self.tmp.dir, "config/settings.json",
            \\{"server": {"port": 8080, "host": "localhost"}}
        );

        // Create generic SQLite DB inside the repo.
        const app_db_path = try std.fs.path.join(arena, &.{ self.root, "app.db" });
        const app_db_z = try arena.dupeSentinel(u8, app_db_path, 0);
        var app_db = try sqlite.Db.open(app_db_z, .read_write_create);
        defer app_db.close();
        try app_db.exec(
            \\CREATE TABLE teams (id INTEGER PRIMARY KEY, name TEXT NOT NULL);
            \\CREATE TABLE items (
            \\  id INTEGER PRIMARY KEY,
            \\  team_id INTEGER REFERENCES teams(id),
            \\  title TEXT NOT NULL,
            \\  score INTEGER NOT NULL
            \\);
            \\INSERT INTO teams(id, name) VALUES (1, 'core'), (2, 'ui');
            \\INSERT INTO items(id, team_id, title, score) VALUES
            \\  (10, 1, 'alpha', 90),
            \\  (11, 1, 'beta', 70),
            \\  (12, 2, 'gamma', 85);
        );

        const project_db_path = try std.fs.path.join(
            arena,
            &.{ self.root, ".ymir/local/project.db" },
        );
        const planner_db_path = try std.fs.path.join(
            arena,
            &.{ self.root, ".ymir/local/planner.db" },
        );
        const session_db_path = try std.fs.path.join(
            arena,
            &.{ self.root, ".ymir/local/sessions/s_disp/session.db" },
        );

        self.sys_clock = .init(testing.io);
        try self.coord.open(testing.allocator, testing.io, self.sys_clock.clock(), .{
            .project_db = try arena.dupeSentinel(u8, project_db_path, 0),
            .planner_db = try arena.dupeSentinel(u8, planner_db_path, 0),
            .caller = .{
                .id = "sup:s_disp",
                .session = "s_disp",
                .cwd = self.root,
                .role = .main,
            },
            .root = self.root,
            .session_db = session_db_path,
        });
        errdefer self.coord.deinit();

        // Seed Ymir run rows for backward-compatibility tests.
        try self.coord.db.exec(
            \\INSERT INTO run(id, name, state, parent, session, created, ended, plan, step,
            \\  data, answer, cost_reported, cost_estimate) VALUES
            \\  ('yw_d1', 'first_run', 'done', 'sup:s_disp', 's_disp', 100, 150, '1', 1,
            \\   '{"task":"Alpha task","role":"subagent"}', 'ok', 0.5, 0.5),
            \\  ('yw_d2', 'second_run', 'failed', 'sup:s_disp', 's_disp', 200, 260, '1', 2,
            \\   '{"task":"Beta task","role":"subagent"}', 'boom', 1.2, 1.2);
        );

        self.disk = .{ .io = testing.io, .root = self.tmp.dir };
        self.tf = .{ .io = testing.io };
        self.store = Store.init(testing.allocator, "dq".*);
        self.store.root = self.root;
        errdefer self.store.deinit();

        var t = self.disk.tree();
        t.checkout = self.root;
        self.scout = .{
            .io = testing.io,
            .tree = t,
            .finder = self.tf.finder(),
            .store = &self.store,
            .session = "s_disp",
        };
        self.coord.scout = &self.scout;
        self.coord.coordinator.scout = .{
            .scout = &self.scout,
            .gate = .{},
            .query_handles = &self.coord.query_state.virtual_handles,
        };
    }

    fn deinit(self: *DispatchFixture) void {
        self.coord.deinit();
        self.store.deinit();
        self.tf.deinit();
        self.arena_state.deinit();
        self.tmp.cleanup();
    }
};

fn write_file(dir: std.Io.Dir, rel_path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(rel_path)) |parent| {
        try dir.createDirPath(testing.io, parent);
    }
    var file = try dir.createFile(testing.io, rel_path, .{});
    defer file.close(testing.io);
    try file.writeStreamingAll(testing.io, data);
}

fn parse_json(arena: Allocator, raw: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{
        .allocate = .alloc_always,
    });
}

fn extract_qid(arena: Allocator, details_json: []const u8) ![]const u8 {
    const val = try parse_json(arena, details_json);
    const qv = val.object.get("qid") orelse return error.TestUnexpectedResult;
    return qv.string;
}

test "query dispatch: Ymir entities, generic db=, and SQL qid continue/from refinement" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();

    // 1. Ymir entity backward compatibility
    const ymir_res = try fx.coord.query(
        arena,
        "{\"from\":\"runs\",\"where\":{\"state\":\"failed\"},\"select\":[\"id\",\"state\"]}",
    );
    try testing.expect(!ymir_res.failed);
    try testing.expect(std.mem.find(u8, ymir_res.text, "yw_d2") != null);
    try testing.expect(std.mem.find(u8, ymir_res.text, "yw_d1") == null);

    // 2. Generic db= with FK dot-path and limit=1 for pagination
    const db_res = try fx.coord.query(
        arena,
        "{\"db\":\"app.db\",\"from\":\"items\",\"select\":[\"title\",\"team.name\",\"score\"]," ++
            "\"order\":[\"id\"],\"limit\":1}",
    );
    try testing.expect(!db_res.failed);
    try testing.expect(std.mem.find(u8, db_res.text, "alpha") != null);
    try testing.expect(std.mem.find(u8, db_res.text, "core") != null);
    const sql_qid = try extract_qid(arena, db_res.details_json);
    try testing.expect(sql_qid.len > 0);

    // 3. SQL continue=<qid> advances to next page
    const cont_args = try std.fmt.allocPrint(arena, "{{\"continue\":\"{s}\"}}", .{sql_qid});
    const cont_res = try fx.coord.query(arena, cont_args);
    try testing.expect(!cont_res.failed);
    try testing.expect(std.mem.find(u8, cont_res.text, "beta") != null);

    // 4. SQL from=<qid> refines stored query
    const ref_args = try std.fmt.allocPrint(
        arena,
        "{{\"from\":\"{s}\",\"where\":{{\"score\":{{\"ge\":85}}}},\"limit\":10}}",
        .{sql_qid},
    );
    const ref_res = try fx.coord.query(arena, ref_args);
    try testing.expect(!ref_res.failed);
    try testing.expect(std.mem.find(u8, ref_res.text, "alpha") != null);
    try testing.expect(std.mem.find(u8, ref_res.text, "gamma") != null);
    try testing.expect(std.mem.find(u8, ref_res.text, "beta") == null);
}

test "query dispatch: repo universal entities, from=ast, continue/from/recall/clone, scout compat" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();

    // 1. Universal entities: strings, calls, symbols, pairs, code_blocks
    const strings_res = try fx.coord.query(
        arena,
        "{\"from\":\"strings\",\"path\":\"src\"}",
    );
    try testing.expect(!strings_res.failed);
    try testing.expect(std.mem.find(u8, strings_res.text, "packet-v1") != null);
    // Ensure details_json carries "text" for codemode Lua text_result compatibility
    const strings_json = try parse_json(arena, strings_res.details_json);
    try testing.expect(strings_json.object.get("text") != null);

    const calls_res = try fx.coord.query(arena, "{\"from\":\"calls\",\"path\":\"src\"}");
    try testing.expect(!calls_res.failed);
    try testing.expect(std.mem.find(u8, calls_res.text, "log_event") != null);

    const syms_res = try fx.coord.query(
        arena,
        "{\"from\":\"symbols\",\"path\":\"src\",\"limit\":1}",
    );
    try testing.expect(!syms_res.failed);
    const repo_qid = try extract_qid(arena, syms_res.details_json);
    try testing.expect(repo_qid.len > 0);

    const pairs_res = try fx.coord.query(arena, "{\"from\":\"pairs\",\"path\":\"config\"}");
    try testing.expect(!pairs_res.failed);
    try testing.expect(std.mem.find(u8, pairs_res.text, "8080") != null);

    const blocks_res = try fx.coord.query(arena, "{\"from\":\"code_blocks\",\"path\":\"docs\"}");
    try testing.expect(!blocks_res.failed);
    try testing.expect(std.mem.find(u8, blocks_res.text, "zig") != null);

    // 2. Level 2 from="ast"
    const ast_res = try fx.coord.query(
        arena,
        "{\"from\":\"ast\",\"path\":\"src\",\"lang\":\"zig\"," ++
            "\"match\":\"(function_declaration name: (identifier) @fn)\"}",
    );
    try testing.expect(!ast_res.failed);
    try testing.expect(std.mem.find(u8, ast_res.text, "send_packet") != null);

    // 3. Repo continue=<qid> and from=<qid> refinement
    const cont_args = try std.fmt.allocPrint(arena, "{{\"continue\":\"{s}\"}}", .{repo_qid});
    const cont_res = try fx.coord.query(arena, cont_args);
    try testing.expect(!cont_res.failed);

    const ref_args = try std.fmt.allocPrint(
        arena,
        "{{\"from\":\"{s}\",\"where\":{{\"name\":\"send_packet\"}}}}",
        .{repo_qid},
    );
    const ref_res = try fx.coord.query(arena, ref_args);
    try testing.expect(!ref_res.failed);
    try testing.expect(std.mem.find(u8, ref_res.text, "send_packet") != null);

    // 4. Repo recall=<qid>
    const rec_args = try std.fmt.allocPrint(arena, "{{\"recall\":\"{s}\"}}", .{repo_qid});
    const rec_res = try fx.coord.query(arena, rec_args);
    try testing.expect(!rec_res.failed);
    try testing.expect(std.mem.find(u8, rec_res.text, "recalled") != null);

    // 5. Subagent scout={{clone="<id>"}} handoff via start_scout.prepare
    const clone_json_str = try std.fmt.allocPrint(arena, "[{{\"clone\":\"{s}\"}}]", .{repo_qid});
    const clone_val = try parse_json(arena, clone_json_str);
    const prep = try start_scout.prepare(
        arena,
        fx.coord.coordinator.scout,
        clone_val,
        null,
        "inspect symbols",
    );
    try testing.expect(!prep.failed);
    try testing.expect(std.mem.find(u8, prep.text, repo_qid) != null);

    // 6. The existing scout tool continues to work on the same session Scout/Store
    const scout_res = try fx.scout.call(
        arena,
        "{\"path\":\"src\",\"queries\":[{\"id\":\"o\",\"op\":\"orient\"}]}",
        false,
    );
    try testing.expect(!scout_res.failed);
    try testing.expect(std.mem.find(u8, scout_res.text, "app.zig") != null);
}

test "query dispatch: unknown handle and mixed-backend batch errors" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();

    // Unknown handle in continue=
    const bad_cont = try fx.coord.query(arena, "{\"continue\":\"q99-zz\"}");
    try testing.expect(bad_cont.failed);
    try testing.expect(std.mem.find(u8, bad_cont.text, "unknown query handle") != null);

    // Unknown handle in from=
    const bad_from = try fx.coord.query(arena, "{\"from\":\"s99-zz\"}");
    try testing.expect(bad_from.failed);
    try testing.expect(std.mem.find(u8, bad_from.text, "unknown query handle") != null);

    // Mixed SQL + repo batch rejected with clear actionable error
    const mixed = try fx.coord.query(
        arena,
        "{\"queries\":[{\"id\":\"a\",\"from\":\"runs\"}," ++
            "{\"id\":\"b\",\"from\":\"symbols\",\"path\":\"src\"}]}",
    );
    try testing.expect(mixed.failed);
    try testing.expect(std.mem.find(u8, mixed.text, "mixed SQL and repo") != null);

    // Null-safe scout check when scout is detached
    fx.coord.scout = null;
    fx.coord.coordinator.scout = null;
    const no_scout = try fx.coord.query(arena, "{\"from\":\"symbols\",\"path\":\"src\"}");
    try testing.expect(no_scout.failed);
    try testing.expect(std.mem.find(u8, no_scout.text, "require an active session.") != null);
}

test "query dispatch: top-level db batch routes repo-named tables to SQL" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();

    // Add SQLite tables whose names collide with repo entities (`files`, `comments`).
    const app_db_path = try std.fs.path.join(arena, &.{ fx.root, "app.db" });
    const app_db_z = try arena.dupeSentinel(u8, app_db_path, 0);
    {
        var app_db = try sqlite.Db.open(app_db_z, .read_write);
        defer app_db.close();
        try app_db.exec(
            \\CREATE TABLE files (id INTEGER PRIMARY KEY, name TEXT NOT NULL);
            \\CREATE TABLE comments (id INTEGER PRIMARY KEY, body TEXT NOT NULL);
            \\INSERT INTO files(id, name) VALUES (1, 'sql_file_row');
            \\INSERT INTO comments(id, body) VALUES (1, 'sql_comment_row');
        );
    }

    // (a) Top-level db= batch with table names `files` and `comments` dispatches to .sql.
    const sql_batch = try fx.coord.query(
        arena,
        "{\"db\":\"app.db\",\"queries\":{\"a\":{\"from\":\"files\"}," ++
            "\"b\":{\"from\":\"comments\"}}}",
    );
    try testing.expect(!sql_batch.failed);
    try testing.expect(std.mem.find(u8, sql_batch.text, "sql_file_row") != null);
    try testing.expect(std.mem.find(u8, sql_batch.text, "sql_comment_row") != null);

    // (b) Genuinely mixed batch (top-level db= with explicit repo dispatch key path=) still fails.
    const mixed = try fx.coord.query(
        arena,
        "{\"db\":\"app.db\",\"queries\":{\"a\":{\"from\":\"files\",\"path\":\"src\"}}}",
    );
    try testing.expect(mixed.failed);
    try testing.expect(std.mem.find(u8, mixed.text, "mixed SQL and repo") != null);
}

test "query dispatch: pre-set stop and expired deadline abort repo query cleanly" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();

    var canceled: std.atomic.Value(bool) = .init(true);
    const stopped = try fx.coord.query_with(
        arena,
        "{\"from\":\"symbols\",\"path\":\"src\"}",
        &canceled,
        null,
    );
    try testing.expect(stopped.failed);
    try testing.expect(std.mem.find(u8, stopped.text, "interrupted") != null);

    var open_stop: std.atomic.Value(bool) = .init(false);
    const expired_ms = std.Io.Timestamp.now(testing.io, .awake).toMilliseconds() - 1;
    const timed_out = try fx.coord.query_with(
        arena,
        "{\"from\":\"symbols\",\"path\":\"src\"}",
        &open_stop,
        expired_ms,
    );
    try testing.expect(timed_out.failed);
    try testing.expect(std.mem.find(u8, timed_out.text, "deadline") != null);
}

test "query dispatch: deterministic qid handoff via subagent query={{clone=<qid>}}" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();

    // 1. Run a repo query to obtain a stored qid packet in compact TOON/fx2 format.
    const sym_res = try fx.coord.query(arena, "{\"from\":\"symbols\",\"path\":\"src\"}");
    try testing.expect(!sym_res.failed);
    try testing.expect(std.mem.startsWith(u8, sym_res.text, "summary: symbols ("));
    const sym_json = try parse_json(arena, sym_res.details_json);
    const repo_qid = sym_json.object.get("qid").?.string;
    try testing.expect(repo_qid.len > 0);

    // 2. input_check accepts `query={{clone="<qid>"}}` as a valid scope without scout/query_skip.
    const check_json = try std.fmt.allocPrint(
        arena,
        "{{\"task\":\"inspect packet\",\"accept\":[\"zig build check\"]," ++
            "\"query\":[{{\"clone\":\"{s}\"}}]}}",
        .{repo_qid},
    );
    const check_obj = (try parse_json(arena, check_json)).object;
    const refusal = try input_check.validate_json(arena, .code, check_obj, .{});
    try testing.expect(refusal == null);

    // 3. start_scout.prepare_with clones the qid packet deterministically via `options.query`.
    const clone_json_str = try std.fmt.allocPrint(arena, "[{{\"clone\":\"{s}\"}}]", .{repo_qid});
    const clone_val = try parse_json(arena, clone_json_str);
    const prep = try start_scout.prepare_with(
        arena,
        fx.coord.coordinator.scout,
        null,
        null,
        "inspect symbols",
        .{ .query = clone_val },
    );
    try testing.expect(!prep.failed);
    try testing.expect(std.mem.find(u8, prep.text, repo_qid) != null);
    try testing.expect(std.mem.find(u8, prep.text, "send_packet") != null);

    // 4. Composes cleanly with `query_skip` without failing.
    const prep_with_skip = try start_scout.prepare_with(
        arena,
        fx.coord.coordinator.scout,
        null,
        "extra context already in query clone",
        "inspect symbols",
        .{ .query = clone_val },
    );
    try testing.expect(!prep_with_skip.failed);
    try testing.expect(std.mem.find(u8, prep_with_skip.text, repo_qid) != null);
}

fn run_git_cmd(arena: Allocator, cwd: []const u8, argv: []const []const u8) !void {
    const res = try @import("safe_root").run_git(arena, testing.io, .{
        .args = if (argv.len > 0 and std.mem.eql(u8, argv[0], "git")) argv[1..] else argv,
        .cwd = .{ .path = cwd },
    });
    switch (res.term) {
        .exited => |code| if (code != 0) return error.GitCommandFailed,
        else => return error.GitCommandFailed,
    }
}

test "query dispatch: virtual backends file, graph (vs AST), and obs" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();

    // Seed extra files for file_query, dep_graph, and obs_query.
    try write_file(fx.tmp.dir, ".env",
        \\APP_ENV=staging
        \\API_SECRET=super_secret_token_999
    );
    try write_file(fx.tmp.dir, "src/net.zig",
        \\const app = @import("app.zig");
        \\
        \\pub fn dispatch() void {
        \\    app.send_packet("127.0.0.1");
        \\}
    );
    try write_file(fx.tmp.dir, "logs/run.log",
        \\2026-12-09T01:00:00Z INFO server started
        \\2026-12-09T01:00:01Z ERROR timeout waiting for peer
        \\2026-12-09T01:00:02Z WARN retrying connection
    );

    // 1. .file backend: json and env (with secret masking)
    const json_res = try fx.coord.query(
        arena,
        "{\"from\":\"json\",\"path\":\"config/settings.json\"}",
    );
    try testing.expect(!json_res.failed);
    try testing.expect(std.mem.find(u8, json_res.text, "8080") != null);
    const json_qid = try extract_qid(arena, json_res.details_json);
    try testing.expect(json_qid.len > 0);

    const env_res = try fx.coord.query(arena, "{\"from\":\"env\",\"path\":\".env\"}");
    try testing.expect(!env_res.failed);
    try testing.expect(std.mem.find(u8, env_res.text, "staging") != null);
    try testing.expect(std.mem.find(u8, env_res.text, "[REDACTED]") != null);
    try testing.expect(std.mem.find(u8, env_res.text, "super_secret_token_999") == null);

    // 2. .graph backend: plain imports and callers
    const imp_res = try fx.coord.query(arena, "{\"from\":\"imports\",\"path\":\"src\"}");
    try testing.expect(!imp_res.failed);
    try testing.expect(std.mem.find(u8, imp_res.text, "app.zig") != null);

    const callers_res = try fx.coord.query(
        arena,
        "{\"from\":\"callers\",\"path\":\"src\",\"callee\":\"send_packet\"}",
    );
    try testing.expect(!callers_res.failed);
    try testing.expect(std.mem.find(u8, callers_res.text, "src/net.zig") != null);

    // 3. imports with AST-specific `match` routes to .repo instead of .graph
    const ast_imp_res = try fx.coord.query(
        arena,
        "{\"from\":\"imports\",\"path\":\"src\",\"lang\":\"zig\"," ++
            "\"match\":\"(builtin_call_expression) @imp\"}",
    );
    try testing.expect(!ast_imp_res.failed);
    try testing.expect(std.mem.startsWith(u8, ast_imp_res.text, "summary: imports ("));

    // 4. .obs backend: logs, procs, diagnostics
    const logs_res = try fx.coord.query(
        arena,
        "{\"from\":\"logs\",\"path\":\"logs/run.log\",\"where\":{\"level\":\"error\"}}",
    );
    try testing.expect(!logs_res.failed);
    try testing.expect(std.mem.find(u8, logs_res.text, "timeout waiting for peer") != null);
    try testing.expect(std.mem.find(u8, logs_res.text, "server started") == null);

    const procs_res = try fx.coord.query(arena, "{\"from\":\"procs\"}");
    try testing.expect(!procs_res.failed);

    const diag_res = try fx.coord.query(arena, "{\"from\":\"diagnostics\"}");
    try testing.expect(!diag_res.failed);
}

test "query dispatch: git backend, virtual qid ops, and cross-source pipelines" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();

    // Create a second file and initialize a real git repository in fx.root.
    try write_file(fx.tmp.dir, "src/net.zig",
        \\const app = @import("app.zig");
        \\
        \\pub fn dispatch() void {
        \\    app.send_packet("127.0.0.1");
        \\}
    );
    try write_file(fx.tmp.dir, "config/extra.json",
        \\{"feature": {"enabled": true, "retries": 3}}
    );

    try run_git_cmd(arena, fx.root, &.{ "git", "init" });
    try run_git_cmd(arena, fx.root, &.{ "git", "config", "user.email", "test@example.com" });
    try run_git_cmd(arena, fx.root, &.{ "git", "config", "user.name", "Test Author" });
    try run_git_cmd(arena, fx.root, &.{
        "git",
        "add",
        "src/app.zig",
        "src/net.zig",
        "config/settings.json",
        "config/extra.json",
    });
    try run_git_cmd(arena, fx.root, &.{ "git", "commit", "-m", "Initial commit" });

    // Second commit modifying src/net.zig so commits/git_churn have history.
    try write_file(fx.tmp.dir, "src/net.zig",
        \\const app = @import("app.zig");
        \\
        \\pub fn dispatch() void {
        \\    app.send_packet("10.0.0.1");
        \\}
    );
    try run_git_cmd(arena, fx.root, &.{ "git", "add", "src/net.zig" });
    try run_git_cmd(arena, fx.root, &.{ "git", "commit", "-m", "Update peer address" });

    // Unstaged modification for status and diff.
    try write_file(fx.tmp.dir, "src/net.zig",
        \\const app = @import("app.zig");
        \\
        \\pub fn dispatch() void {
        \\    app.send_packet("10.0.0.2");
        \\}
    );

    // 1. .git backend: commits, status, diff, git_churn
    const commits_res = try fx.coord.query(arena, "{\"from\":\"commits\",\"limit\":1}");
    try testing.expect(!commits_res.failed);
    try testing.expect(std.mem.find(u8, commits_res.text, "Update peer address") != null);
    const commits_qid = try extract_qid(arena, commits_res.details_json);
    try testing.expect(commits_qid.len > 0);

    // 2. Virtual handle continue=r.qid advances pagination
    const cont_args = try std.fmt.allocPrint(arena, "{{\"continue\":\"{s}\"}}", .{commits_qid});
    const cont_res = try fx.coord.query(arena, cont_args);
    try testing.expect(!cont_res.failed);
    try testing.expect(std.mem.find(u8, cont_res.text, "Initial commit") != null);

    // 3. Virtual handle recall=r.qid returns cached output without re-executing
    const rec_args = try std.fmt.allocPrint(arena, "{{\"recall\":\"{s}\"}}", .{commits_qid});
    const rec_res = try fx.coord.query(arena, rec_args);
    try testing.expect(!rec_res.failed);
    try testing.expectEqualStrings(cont_res.text, rec_res.text);

    // 4. Same-source refinement from=r.qid merges new where/limit onto stored spec
    const ref_args = try std.fmt.allocPrint(
        arena,
        "{{\"from\":\"{s}\",\"where\":{{\"subject\":{{\"contains\":\"Initial\"}}}},\"limit\":5}}",
        .{commits_qid},
    );
    const ref_res = try fx.coord.query(arena, ref_args);
    try testing.expect(!ref_res.failed);
    try testing.expect(std.mem.find(u8, ref_res.text, "Initial commit") != null);
    try testing.expect(std.mem.find(u8, ref_res.text, "Update peer address") == null);

    const status_res = try fx.coord.query(arena, "{\"from\":\"status\"}");
    try testing.expect(!status_res.failed);
    try testing.expect(std.mem.find(u8, status_res.text, "src/net.zig") != null);

    const diff_res = try fx.coord.query(arena, "{\"from\":\"diff\"}");
    try testing.expect(!diff_res.failed);
    try testing.expect(std.mem.find(u8, diff_res.text, "src/net.zig") != null);
    const diff_qid = try extract_qid(arena, diff_res.details_json);
    try testing.expect(diff_qid.len > 0);

    const churn_res = try fx.coord.query(arena, "{\"from\":\"git_churn\",\"window\":10}");
    try testing.expect(!churn_res.failed);
    try testing.expect(std.mem.find(u8, churn_res.text, "src/net.zig") != null);

    // 5. Cross-source qid pipeline Syntax A: from=r.qid, to="callers" and pipe="imports"
    const pipe_to_args = try std.fmt.allocPrint(
        arena,
        "{{\"from\":\"{s}\",\"to\":\"callers\",\"callee\":\"send_packet\"}}",
        .{diff_qid},
    );
    const pipe_to_res = try fx.coord.query(arena, pipe_to_args);
    try testing.expect(!pipe_to_res.failed);
    try testing.expect(std.mem.find(u8, pipe_to_res.text, "src/net.zig") != null);

    const pipe_alias_args = try std.fmt.allocPrint(
        arena,
        "{{\"from\":\"{s}\",\"pipe\":\"imports\"}}",
        .{diff_qid},
    );
    const pipe_alias_res = try fx.coord.query(arena, pipe_alias_args);
    try testing.expect(!pipe_alias_res.failed);
    try testing.expect(std.mem.find(u8, pipe_alias_res.text, "app.zig") != null);

    // 6. Cross-source qid pipeline Syntax B: from="imports", paths=r.qid (and repo handle -> file)
    const paths_pipe_args = try std.fmt.allocPrint(
        arena,
        "{{\"from\":\"imports\",\"paths\":\"{s}\"}}",
        .{diff_qid},
    );
    const paths_pipe_res = try fx.coord.query(arena, paths_pipe_args);
    try testing.expect(!paths_pipe_res.failed);
    try testing.expect(std.mem.find(u8, paths_pipe_res.text, "app.zig") != null);

    // Repo handle -> file query via Syntax B (path=repo_qid)
    const repo_files = try fx.coord.query(
        arena,
        "{\"from\":\"files\",\"path\":\"config\",\"where\":{\"path\":{\"contains\":\"settings\"}}}",
    );
    try testing.expect(!repo_files.failed);
    const repo_qid = try extract_qid(arena, repo_files.details_json);
    const repo_to_json_args = try std.fmt.allocPrint(
        arena,
        "{{\"from\":\"json\",\"paths\":\"{s}\"}}",
        .{repo_qid},
    );
    const repo_to_json = try fx.coord.query(arena, repo_to_json_args);
    try testing.expect(!repo_to_json.failed);
    try testing.expect(std.mem.find(u8, repo_to_json.text, "8080") != null);
    try testing.expect(std.mem.find(u8, repo_to_json.text, "retries") == null);

    // 7. Empty-paths source handle returns clean empty result with helpful note (no full repo scan)
    const empty_pipe_args = try std.fmt.allocPrint(
        arena,
        "{{\"from\":\"{s}\",\"to\":\"imports\"}}",
        .{commits_qid},
    );
    const empty_pipe = try fx.coord.query(arena, empty_pipe_args);
    try testing.expect(!empty_pipe.failed);
    try testing.expect(std.mem.find(u8, empty_pipe.text, "0 paths in source handle") != null);
}

test "query dispatch: error-as-prompt on missing from or unknown handle" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();

    const missing = try fx.coord.query(arena, "{}");
    try testing.expect(missing.failed);
    try testing.expect(std.mem.find(u8, missing.text, "Next step:") != null);

    const unknown = try fx.coord.query(arena, "{\"continue\":\"q99-zz\"}");
    try testing.expect(unknown.failed);
    try testing.expect(std.mem.find(u8, unknown.text, "Next step:") != null);
}

test "query dispatch: git_coupled and imports resolved_path cross-source pipelines" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();

    try write_file(fx.tmp.dir, "src/net.zig",
        \\const app = @import("app.zig");
        \\
        \\pub fn dispatch() void {
        \\    app.send_packet("127.0.0.1");
        \\}
    );

    try run_git_cmd(arena, fx.root, &.{ "git", "init" });
    try run_git_cmd(arena, fx.root, &.{ "git", "config", "user.email", "test@example.com" });
    try run_git_cmd(arena, fx.root, &.{ "git", "config", "user.name", "Test Author" });
    try run_git_cmd(arena, fx.root, &.{ "git", "add", "src/app.zig", "src/net.zig" });
    try run_git_cmd(arena, fx.root, &.{ "git", "commit", "-m", "Co-change 1" });

    // Second co-change touching both src/app.zig and src/net.zig so git_coupled pairs them.
    try write_file(fx.tmp.dir, "src/app.zig",
        \\pub fn send_packet(addr: []const u8) void {
        \\    log_event("packet-v2", addr);
        \\}
        \\
        \\fn log_event(tag: []const u8, addr: []const u8) void {
        \\    _ = tag;
        \\    _ = addr;
        \\}
    );
    try write_file(fx.tmp.dir, "src/net.zig",
        \\const app = @import("app.zig");
        \\
        \\pub fn dispatch() void {
        \\    app.send_packet("10.0.0.1");
        \\}
    );
    try run_git_cmd(arena, fx.root, &.{ "git", "add", "src/app.zig", "src/net.zig" });
    try run_git_cmd(arena, fx.root, &.{ "git", "commit", "-m", "Co-change 2" });

    // 1. git_coupled emits file_a / file_b -> piping into symbols must extract both paths.
    const coupled_res = try fx.coord.query(arena, "{\"from\":\"git_coupled\",\"window\":10}");
    try testing.expect(!coupled_res.failed);
    try testing.expect(std.mem.find(u8, coupled_res.text, "src/app.zig") != null);
    try testing.expect(std.mem.find(u8, coupled_res.text, "src/net.zig") != null);
    const coupled_qid = try extract_qid(arena, coupled_res.details_json);
    try testing.expect(coupled_qid.len > 0);

    const coupled_pipe_args = try std.fmt.allocPrint(
        arena,
        "{{\"from\":\"{s}\",\"to\":\"symbols\",\"path\":\"src\"}}",
        .{coupled_qid},
    );
    const coupled_pipe = try fx.coord.query(arena, coupled_pipe_args);
    try testing.expect(!coupled_pipe.failed);
    try testing.expect(std.mem.find(u8, coupled_pipe.text, "0 paths in source handle") == null);
    try testing.expect(std.mem.find(u8, coupled_pipe.text, "send_packet") != null);
    try testing.expect(std.mem.find(u8, coupled_pipe.text, "dispatch") != null);

    // 2. imports on src/net.zig emits resolved_path="src/app.zig" -> piping into strings
    // must reach "packet-v2" which exists only in src/app.zig, and ignore conflicting path=.
    const imports_res = try fx.coord.query(
        arena,
        "{\"from\":\"imports\",\"path\":\"src/net.zig\"}",
    );
    try testing.expect(!imports_res.failed);
    try testing.expect(std.mem.find(u8, imports_res.text, "src/app.zig") != null);
    const imports_qid = try extract_qid(arena, imports_res.details_json);
    try testing.expect(imports_qid.len > 0);

    const imports_pipe_args = try std.fmt.allocPrint(
        arena,
        "{{\"from\":\"strings\",\"paths\":\"{s}\",\"path\":\"src/net.zig\"}}",
        .{imports_qid},
    );
    const imports_pipe = try fx.coord.query(arena, imports_pipe_args);
    try testing.expect(!imports_pipe.failed);
    try testing.expect(std.mem.find(u8, imports_pipe.text, "packet-v2") != null);

    // 3. Virtual handle continue accepts explicit offset override.
    const commits_res = try fx.coord.query(arena, "{\"from\":\"commits\",\"limit\":1}");
    try testing.expect(!commits_res.failed);
    const commits_qid = try extract_qid(arena, commits_res.details_json);
    const jump_args = try std.fmt.allocPrint(
        arena,
        "{{\"continue\":\"{s}\",\"offset\":0,\"limit\":1}}",
        .{commits_qid},
    );
    const jump_res = try fx.coord.query(arena, jump_args);
    try testing.expect(!jump_res.failed);
    try testing.expect(std.mem.find(u8, jump_res.text, "Co-change 2") != null);
}

test "query dispatch: handle path normalization drops NUL and root-only entries" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();

    // Save a virtual handle containing invalid entries alongside a valid path.
    const qid = try fx.coord.query_state.virtual_handles.save_with_id(
        "q77-aa",
        .file,
        "{}",
        "",
        "{}",
        0,
        10,
        1,
        false,
        &.{
            "src/app\x00.zig",
            ".",
            "./",
            "src/app.zig",
        },
    );
    const vh = fx.coord.query_state.virtual_handles.get(qid) orelse
        return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 1), vh.paths.len);
    try testing.expectEqualStrings("src/app.zig", vh.paths[0]);

    // Handle containing only invalid paths yields 0 stored paths and skips downstream scan.
    const invalid_qid = try fx.coord.query_state.virtual_handles.save_with_id(
        "q78-bb",
        .file,
        "{}",
        "",
        "{}",
        0,
        10,
        0,
        false,
        &.{ "a\x00b", ".", "./" },
    );
    const pipe_args = try std.fmt.allocPrint(
        arena,
        "{{\"from\":\"{s}\",\"to\":\"symbols\"}}",
        .{invalid_qid},
    );
    const pipe_res = try fx.coord.query(arena, pipe_args);
    try testing.expect(!pipe_res.failed);
    try testing.expect(std.mem.find(u8, pipe_res.text, "0 paths in source handle") != null);
}

test "query dispatch: ContextBudget tier scaling (compact vs huge)" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();

    // Seed 55 rows + a 4KB body row into app.db and 55 entries into config/many.json.
    const app_db_path = try std.fs.path.join(arena, &.{ fx.root, "app.db" });
    const app_db_z = try arena.dupeSentinel(u8, app_db_path, 0);
    {
        var app_db = try sqlite.Db.open(app_db_z, .read_write);
        defer app_db.close();
        try app_db.exec("CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL);");
        var i: usize = 1;
        while (i <= 55) : (i += 1) {
            const sql = try std.fmt.allocPrintSentinel(
                arena,
                "INSERT INTO notes(id, body) VALUES ({d}, 'note-{d:0>3}');",
                .{ i, i },
                0,
            );
            try app_db.exec(sql);
        }
        const long_body = try arena.alloc(u8, 3500);
        @memset(long_body, 'A');
        const long_sql = try std.fmt.allocPrintSentinel(
            arena,
            "INSERT INTO notes(id, body) VALUES (999, '{s}');",
            .{long_body},
            0,
        );
        try app_db.exec(long_sql);
    }

    var json_buf: std.Io.Writer.Allocating = .init(arena);
    try json_buf.writer.writeByte('{');
    var k: usize = 0;
    while (k < 55) : (k += 1) {
        if (k > 0) try json_buf.writer.writeByte(',');
        try json_buf.writer.print("\"k{d:0>3}\":\"val-{d:0>3}\"", .{ k, k });
    }
    try json_buf.writer.writeByte('}');
    try write_file(fx.tmp.dir, "config/many.json", json_buf.written());

    // Compact tier (32K): default_rows=30, inline_bytes=10240, body_bytes_max=3072.
    {
        const guard = context_budget.WindowGuard.enter(32_768);
        defer guard.exit();

        const sql_compact = try fx.coord.query(
            arena,
            "{\"db\":\"app.db\",\"from\":\"notes\",\"order\":\"id\"}",
        );
        try testing.expect(!sql_compact.failed);
        const sql_c_json = try parse_json(arena, sql_compact.details_json);
        try testing.expectEqual(@as(usize, 30), sql_c_json.object.get("rows").?.array.items.len);
        try testing.expect(sql_compact.text.len <= 10 * 1024);

        const body_compact = try fx.coord.query(
            arena,
            "{\"db\":\"app.db\",\"from\":\"notes\",\"where\":{\"id\":999}}",
        );
        try testing.expect(!body_compact.failed);
        try testing.expect(body_compact.text.len <= 10 * 1024);
        // Rendered body is clipped to <= 3072 bytes while structured row retains full 3500 bytes.
        try testing.expect(body_compact.text.len < 3500);
        const body_c_json = try parse_json(arena, body_compact.details_json);
        try testing.expectEqual(
            @as(usize, 3500),
            body_c_json.object.get("rows").?.array.items[0].object.get("body").?.string.len,
        );

        const file_compact = try fx.coord.query(
            arena,
            "{\"from\":\"json\",\"path\":\"config/many.json\"}",
        );
        try testing.expect(!file_compact.failed);
        const file_c_json = try parse_json(arena, file_compact.details_json);
        try testing.expectEqual(@as(usize, 30), file_c_json.object.get("rows").?.array.items.len);
        try testing.expect(file_compact.text.len <= 10 * 1024);
    }

    // Huge tier (1M): query_default_rows=150, query_inline_bytes=40960, query_body_bytes_max=16384.
    {
        const guard = context_budget.WindowGuard.enter(1_048_576);
        defer guard.exit();

        const sql_huge = try fx.coord.query(
            arena,
            "{\"db\":\"app.db\",\"from\":\"notes\",\"order\":\"id\"}",
        );
        try testing.expect(!sql_huge.failed);
        const sql_h_json = try parse_json(arena, sql_huge.details_json);
        try testing.expectEqual(@as(usize, 56), sql_h_json.object.get("rows").?.array.items.len);

        const body_huge = try fx.coord.query(
            arena,
            "{\"db\":\"app.db\",\"from\":\"notes\",\"where\":{\"id\":999}}",
        );
        try testing.expect(!body_huge.failed);
        try testing.expect(body_huge.text.len > 3500);

        const file_huge = try fx.coord.query(
            arena,
            "{\"from\":\"json\",\"path\":\"config/many.json\"}",
        );
        try testing.expect(!file_huge.failed);
        const file_h_json = try parse_json(arena, file_huge.details_json);
        try testing.expectEqual(@as(usize, 55), file_h_json.object.get("rows").?.array.items.len);
    }
}

test "query dispatch: safe forgiving aliases and fuzzy Error/Next step recovery" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();

    // 1. Safe aliases on SQLite Ymir entity: table, filter, fields, sort, max, skip.
    const sql_alias = try fx.coord.query(
        arena,
        "{\"table\":\"runs\",\"filter\":{\"state\":\"done\"}," ++
            "\"fields\":[\"id\",\"name\"],\"sort\":\"-created\",\"max\":1,\"skip\":0}",
    );
    try testing.expect(!sql_alias.failed);
    const sql_a_json = try parse_json(arena, sql_alias.details_json);
    try testing.expectEqual(@as(usize, 1), sql_a_json.object.get("rows").?.array.items.len);
    try testing.expectEqualStrings(
        "yw_d1",
        sql_a_json.object.get("rows").?.array.items[0].object.get("id").?.string,
    );

    // 2. Safe aliases on structured file table: cols, order_by, take.
    const file_alias = try fx.coord.query(
        arena,
        "{\"table\":\"json\",\"path\":\"config/settings.json\"," ++
            "\"cols\":[\"key\",\"value\"],\"order_by\":\"key\",\"take\":1}",
    );
    try testing.expect(!file_alias.failed);
    const file_a_json = try parse_json(arena, file_alias.details_json);
    try testing.expectEqual(@as(usize, 1), file_a_json.object.get("rows").?.array.items.len);

    // 3. Alias collision fails closed with Error: / Next step:.
    const collide = try fx.coord.query(
        arena,
        "{\"from\":\"runs\",\"table\":\"runs\",\"limit\":1}",
    );
    try testing.expect(collide.failed);
    try testing.expect(std.mem.startsWith(u8, collide.text, "Error: "));
    try testing.expect(std.mem.find(u8, collide.text, "Next step:") != null);

    // 4. Strict refusal for genuinely unknown fields with fuzzy suggestion on SQL & virtual.
    const bad_sql_field = try fx.coord.query(arena, "{\"from\":\"runs\",\"limt\":5}");
    try testing.expect(bad_sql_field.failed);
    try testing.expect(std.mem.startsWith(u8, bad_sql_field.text, "Error: "));
    try testing.expect(std.mem.find(u8, bad_sql_field.text, "did you mean 'limit'") != null);
    try testing.expect(std.mem.find(u8, bad_sql_field.text, "Next step:") != null);

    const bad_virt_field = try fx.coord.query(
        arena,
        "{\"from\":\"json\",\"path\":\"config/settings.json\",\"limt\":5}",
    );
    try testing.expect(bad_virt_field.failed);
    try testing.expect(std.mem.startsWith(u8, bad_virt_field.text, "Error: "));
    try testing.expect(std.mem.find(u8, bad_virt_field.text, "did you mean 'limit'") != null);
    try testing.expect(std.mem.find(u8, bad_virt_field.text, "Next step:") != null);

    // 5. Fuzzy unknown entity recovery across unified tables.
    const cases = [_]struct { typo: []const u8, expect: []const u8 }{
        .{ .typo = "commtis", .expect = "commits" },
        .{ .typo = "imprts", .expect = "imports" },
        .{ .typo = "runz", .expect = "runs" },
        .{ .typo = "diagnostcs", .expect = "diagnostics" },
    };
    for (cases) |c| {
        const req = try std.fmt.allocPrint(arena, "{{\"from\":\"{s}\"}}", .{c.typo});
        const res = try fx.coord.query(arena, req);
        try testing.expect(res.failed);
        try testing.expect(std.mem.startsWith(u8, res.text, "Error: "));
        try testing.expect(std.mem.find(u8, res.text, c.expect) != null);
        try testing.expect(std.mem.find(u8, res.text, "Next step: db{from=\"") != null or
            std.mem.find(u8, res.text, "Next step: symbols{kind=\"") != null);
    }
}

test "query dispatch: query={{clone=r.qid}} handoff for non-repo qids" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();

    // Seed an import file and initialize a tiny git repo in fx.root.
    try write_file(fx.tmp.dir, "src/net.zig",
        \\const app = @import("app.zig");
        \\pub fn run() void { app.send_packet("127.0.0.1"); }
    );
    try run_git_cmd(arena, fx.root, &.{ "git", "init", "-q" });
    try run_git_cmd(arena, fx.root, &.{ "git", "config", "user.name", "Tester" });
    try run_git_cmd(arena, fx.root, &.{ "git", "config", "user.email", "t@example.com" });
    try run_git_cmd(arena, fx.root, &.{
        "git", "add", "src/app.zig", "src/net.zig", "config/settings.json",
    });
    try run_git_cmd(arena, fx.root, &.{ "git", "commit", "-q", "-m", "Initial fixture commit" });

    // Produce 4 non-repo qids: runs (SQLite), json (file), imports (graph), commits (git).
    const runs_res = try fx.coord.query(arena, "{\"from\":\"runs\",\"select\":[\"id\",\"name\"]}");
    try testing.expect(!runs_res.failed);
    const runs_qid = try extract_qid(arena, runs_res.details_json);

    const json_res = try fx.coord.query(
        arena,
        "{\"from\":\"json\",\"path\":\"config/settings.json\"}",
    );
    try testing.expect(!json_res.failed);
    const json_qid = try extract_qid(arena, json_res.details_json);

    const imports_res = try fx.coord.query(arena, "{\"from\":\"imports\",\"path\":\"src\"}");
    try testing.expect(!imports_res.failed);
    const imports_qid = try extract_qid(arena, imports_res.details_json);

    const commits_res = try fx.coord.query(arena, "{\"from\":\"commits\"}");
    try testing.expect(!commits_res.failed);
    const commits_qid = try extract_qid(arena, commits_res.details_json);

    // 1. Single SQLite qid handoff via start_scout.prepare_with + receive.
    const single_val = try parse_json(
        arena,
        try std.fmt.allocPrint(arena, "[{{\"clone\":\"{s}\"}}]", .{runs_qid}),
    );
    const prep_single = try start_scout.prepare_with(
        arena,
        fx.coord.coordinator.scout,
        null,
        null,
        "inspect runs",
        .{ .query = single_val },
    );
    try testing.expect(!prep_single.failed);

    var recv_store = Store.init(testing.allocator, "rx".*);
    defer recv_store.deinit();
    var recv_scout = fx.scout;
    recv_scout.store = &recv_store;
    recv_scout.session = "s_child";
    const recv_ctx: start_scout.Context = .{
        .scout = &recv_scout,
        .gate = .none,
        .query_handles = &fx.coord.query_state.virtual_handles,
    };
    const recv_single = try start_scout.receive(arena, recv_ctx, prep_single.text);
    try testing.expect(std.mem.find(u8, recv_single, runs_qid) != null);
    try testing.expect(std.mem.find(u8, recv_single, "summary: runs") != null);
    try testing.expect(std.mem.find(u8, recv_single, "yw_d1") != null);

    // 2. Multiple qids (all 4 non-repo backends) in one handoff.
    const multi_val = try parse_json(
        arena,
        try std.fmt.allocPrint(
            arena,
            "[{{\"clone\":\"{s}\"}},{{\"clone\":\"{s}\"}}," ++
                "{{\"clone\":\"{s}\"}},{{\"clone\":\"{s}\"}}]",
            .{ runs_qid, json_qid, imports_qid, commits_qid },
        ),
    );
    const prep_multi = try start_scout.prepare_with(
        arena,
        fx.coord.coordinator.scout,
        null,
        null,
        "inspect all 4 packets",
        .{ .query = multi_val },
    );
    try testing.expect(!prep_multi.failed);
    const recv_multi = try start_scout.receive(arena, recv_ctx, prep_multi.text);
    try testing.expect(std.mem.find(u8, recv_multi, "yw_d1") != null);
    try testing.expect(std.mem.find(u8, recv_multi, "8080") != null);
    try testing.expect(std.mem.find(u8, recv_multi, "app.zig") != null);
    try testing.expect(std.mem.find(u8, recv_multi, "Initial fixture commit") != null);

    // 3. Gate path confinement blocks cloning a virtual handle whose path is denied.
    var denied_ctx = fx.coord.coordinator.scout.?;
    denied_ctx.gate = .{ .check_fn = struct {
        const agent = @import("agent.zig");

        fn check(_: ?*anyopaque, _: agent.ToolCall) agent.GateResult {
            return .{ .deny = "path denied by policy" };
        }
    }.check };
    const json_only_val = try parse_json(
        arena,
        try std.fmt.allocPrint(arena, "[{{\"clone\":\"{s}\"}}]", .{json_qid}),
    );
    const denied_prep = try start_scout.prepare_with(
        arena,
        denied_ctx,
        null,
        null,
        "blocked json",
        .{ .query = json_only_val },
    );
    try testing.expect(denied_prep.failed);
    try testing.expect(
        std.mem.find(u8, denied_prep.text, "blocked: path denied by policy") != null,
    );
}

test "query dispatch: Gate blocks denied files without path column, denied abs db, and session db" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();

    // Seed a denied JSON file, commit it, and create a denied SQLite DB inside the checkout.
    try write_file(fx.tmp.dir, "secrets/prod.json", "{\"api_key\":\"topsecret\",\"env\":\"prod\"}");
    try run_git_cmd(arena, fx.root, &.{ "git", "init", "-q" });
    try run_git_cmd(arena, fx.root, &.{ "git", "config", "user.name", "Tester" });
    try run_git_cmd(arena, fx.root, &.{ "git", "config", "user.email", "t@example.com" });
    try run_git_cmd(arena, fx.root, &.{ "git", "add", "secrets/prod.json" });
    try run_git_cmd(arena, fx.root, &.{ "git", "commit", "-q", "-m", "Add prod secret config" });

    const secret_db_path = try std.fs.path.join(arena, &.{ fx.root, "secrets/prod.db" });
    const secret_db_z = try arena.dupeSentinel(u8, secret_db_path, 0);
    {
        var sdb = try sqlite.Db.open(secret_db_z, .read_write_create);
        defer sdb.close();
        try sdb.exec(
            \\CREATE TABLE creds (id INTEGER PRIMARY KEY, token TEXT NOT NULL);
            \\INSERT INTO creds(id, token) VALUES (1, 'supersecret');
        );
    }

    var deny_secret_ctx = fx.coord.coordinator.scout.?;
    deny_secret_ctx.gate = .{ .check_fn = struct {
        const agent = @import("agent.zig");

        fn check(_: ?*anyopaque, call: agent.ToolCall) agent.GateResult {
            if (std.mem.find(u8, call.args, "secrets/prod") != null) {
                return .{ .deny = "secret file denied" };
            }
            return .allow;
        }
    }.check };

    // (a1) Virtual query where `select` omits `path`.
    const no_path_res = try fx.coord.query(
        arena,
        "{\"from\":\"json\",\"path\":\"secrets/prod.json\",\"select\":[\"key\"]}",
    );
    try testing.expect(!no_path_res.failed);
    const no_path_qid = try extract_qid(arena, no_path_res.details_json);
    const no_path_clone = try parse_json(
        arena,
        try std.fmt.allocPrint(arena, "[{{\"clone\":\"{s}\"}}]", .{no_path_qid}),
    );
    const no_path_prep = try start_scout.prepare_with(
        arena,
        deny_secret_ctx,
        null,
        null,
        "inspect secret key",
        .{ .query = no_path_clone },
    );
    try testing.expect(no_path_prep.failed);
    try testing.expect(std.mem.find(u8, no_path_prep.text, "blocked: secret file denied") != null);

    // (a2) Virtual query with aggregation omitting `path`.
    const agg_res = try fx.coord.query(
        arena,
        "{\"from\":\"json\",\"path\":\"secrets/prod.json\"," ++
            "\"group\":[\"key\"],\"agg\":{\"n\":{\"count\":\"*\"}}}",
    );
    try testing.expect(!agg_res.failed);
    const agg_qid = try extract_qid(arena, agg_res.details_json);
    const agg_clone = try parse_json(
        arena,
        try std.fmt.allocPrint(arena, "[{{\"clone\":\"{s}\"}}]", .{agg_qid}),
    );
    const agg_prep = try start_scout.prepare_with(
        arena,
        deny_secret_ctx,
        null,
        null,
        "inspect agg",
        .{ .query = agg_clone },
    );
    try testing.expect(agg_prep.failed);
    try testing.expect(std.mem.find(u8, agg_prep.text, "blocked: secret file denied") != null);

    // (a3) Virtual table without a `path` column (`commits` with `path="secrets/prod.json"`).
    const commits_res = try fx.coord.query(
        arena,
        "{\"from\":\"commits\",\"path\":\"secrets/prod.json\"}",
    );
    try testing.expect(!commits_res.failed);
    const commits_qid = try extract_qid(arena, commits_res.details_json);
    const commits_clone = try parse_json(
        arena,
        try std.fmt.allocPrint(arena, "[{{\"clone\":\"{s}\"}}]", .{commits_qid}),
    );
    const commits_prep = try start_scout.prepare_with(
        arena,
        deny_secret_ctx,
        null,
        null,
        "inspect commit history",
        .{ .query = commits_clone },
    );
    try testing.expect(commits_prep.failed);
    try testing.expect(std.mem.find(u8, commits_prep.text, "blocked: secret file denied") != null);

    // (b1) Denied absolute checkout `db` path is normalized and blocked by Gate.
    const abs_db_args = try std.json.Stringify.valueAlloc(arena, .{
        .db = secret_db_path,
        .from = "creds",
        .select = .{"id"},
    }, .{});
    const abs_db_res = try fx.coord.query(arena, abs_db_args);
    try testing.expect(!abs_db_res.failed);
    const abs_db_qid = try extract_qid(arena, abs_db_res.details_json);
    const abs_db_clone = try parse_json(
        arena,
        try std.fmt.allocPrint(arena, "[{{\"clone\":\"{s}\"}}]", .{abs_db_qid}),
    );
    const abs_db_prep = try start_scout.prepare_with(
        arena,
        deny_secret_ctx,
        null,
        null,
        "inspect creds",
        .{ .query = abs_db_clone },
    );
    try testing.expect(abs_db_prep.failed);
    try testing.expect(std.mem.find(u8, abs_db_prep.text, "blocked: secret file denied") != null);

    // (b2) Parent-only `db="session"` handle is marked non-cloneable even with Gate.none.
    const sess_res = try fx.coord.query(
        arena,
        "{\"db\":\"session\",\"from\":\"sqlite_master\",\"select\":[\"name\"],\"limit\":5}",
    );
    if (!sess_res.failed) {
        const sess_qid = try extract_qid(arena, sess_res.details_json);
        const sess_clone = try parse_json(
            arena,
            try std.fmt.allocPrint(arena, "[{{\"clone\":\"{s}\"}}]", .{sess_qid}),
        );
        const sess_prep = try start_scout.prepare_with(
            arena,
            fx.coord.coordinator.scout,
            null,
            null,
            "inspect session db",
            .{ .query = sess_clone },
        );
        try testing.expect(sess_prep.failed);
        try testing.expect(std.mem.find(u8, sess_prep.text, "blocked") != null);
    }
}

test "query dispatch: virtual has_more right at query_inline_bytes preserves continue qid" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();

    // Create a JSON file large enough to hit `.compact` query_inline_bytes (10240 bytes)
    // with more rows available (`has_more = true`).
    var buf: std.Io.Writer.Allocating = .init(arena);
    try buf.writer.writeAll("{");
    const long_val: [600]u8 = @splat('v');
    var i: usize = 0;
    while (i < 30) : (i += 1) {
        if (i != 0) try buf.writer.writeAll(",");
        try buf.writer.print("\"k_{d:0>3}\":\"{s}\"", .{ i, long_val });
    }
    try buf.writer.writeAll("}");
    try write_file(fx.tmp.dir, "config/big_inline.json", buf.written());

    const guard = context_budget.WindowGuard.enter(32_768);
    defer guard.exit();

    const res = try fx.coord.query(
        arena,
        "{\"from\":\"json\",\"path\":\"config/big_inline.json\",\"limit\":20}",
    );
    try testing.expect(!res.failed);
    const qid = try extract_qid(arena, res.details_json);
    const want_cont = try std.fmt.allocPrint(arena, "continue=\"{s}\"", .{qid});
    try testing.expect(res.text.len <= 10 * 1024);
    try testing.expect(std.mem.find(u8, res.text, want_cont) != null);
}

test "query dispatch: queries batch normalizes sub-query aliases before classify_batch" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();

    // 1. Array form with sub-query aliases (`table`, `max`) routes to `.repo` and executes cleanly.
    const arr_res = try fx.coord.query(
        arena,
        "{\"queries\":[{\"id\":\"a\",\"table\":\"files\",\"max\":2}]}",
    );
    try testing.expect(!arr_res.failed);
    try testing.expect(std.mem.find(u8, arr_res.text, "app.zig") != null);

    // 2. Object form with sub-query aliases routes to `.repo` (not `.sql`).
    const obj_res = try fx.coord.query(
        arena,
        "{\"queries\":{\"a\":{\"table\":\"files\",\"max\":5}}}",
    );
    try testing.expect(obj_res.failed);
    try testing.expect(std.mem.find(u8, obj_res.text, "queries must be a JSON array") != null);

    // 3. Mixed SQL + repo batch with aliases is caught by classify_batch.
    const mixed_res = try fx.coord.query(
        arena,
        "{\"queries\":{\"a\":{\"table\":\"files\",\"max\":5}," ++
            "\"b\":{\"table\":\"runs\",\"max\":5}}}",
    );
    try testing.expect(mixed_res.failed);
    try testing.expect(std.mem.find(u8, mixed_res.text, "mixed SQL and repo") != null);
}

test "query dispatch: empirical shorthands (agg, ast, ext dot, nested key)" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();

    // 1. Ymir runs table accepts agg="count" (with string or array group) and agg=["count(*)"].
    const r_str = try fx.coord.query(
        arena,
        "{\"from\":\"runs\",\"group\":\"state\",\"agg\":\"count\"}",
    );
    try testing.expect(!r_str.failed);
    const j_str = try parse_json(arena, r_str.details_json);
    try testing.expect(j_str.object.get("rows").?.array.items.len > 0);

    const r_arr = try fx.coord.query(
        arena,
        "{\"from\":\"runs\",\"group\":[\"state\"],\"agg\":[\"count(*)\"]}",
    );
    try testing.expect(!r_arr.failed);
    const j_arr = try parse_json(arena, r_arr.details_json);
    try testing.expectEqual(
        j_str.object.get("rows").?.array.items.len,
        j_arr.object.get("rows").?.array.items.len,
    );

    // Flat `{func = col}` shorthands (`{count = "*"}`, `{count = true}`, `{sum = "input"}`).
    const r_flat_star = try fx.coord.query(
        arena,
        "{\"from\":\"runs\",\"group\":[\"state\"],\"agg\":{\"count\":\"*\"}}",
    );
    try testing.expect(!r_flat_star.failed);
    const j_flat_star = try parse_json(arena, r_flat_star.details_json);
    try testing.expectEqual(
        j_str.object.get("rows").?.array.items.len,
        j_flat_star.object.get("rows").?.array.items.len,
    );

    const r_flat_bool = try fx.coord.query(
        arena,
        "{\"from\":\"runs\",\"group\":\"state\",\"agg\":{\"count\":true}}",
    );
    try testing.expect(!r_flat_bool.failed);

    const r_flat_sum = try fx.coord.query(
        arena,
        "{\"from\":\"runs\",\"group\":\"state\",\"agg\":{\"sum\":\"input\"}}",
    );
    try testing.expect(!r_flat_sum.failed);

    // Negative cases: non-count flat agg with "*" and unknown alias string still fail.
    const r_bad_avg = try fx.coord.query(
        arena,
        "{\"from\":\"runs\",\"group\":\"state\",\"agg\":{\"avg\":\"*\"}}",
    );
    try testing.expect(r_bad_avg.failed);
    const r_bad_alias = try fx.coord.query(
        arena,
        "{\"from\":\"runs\",\"group\":\"state\",\"agg\":{\"n\":\"bogus\"}}",
    );
    try testing.expect(r_bad_alias.failed);

    // 2. AST queries via dispatch accept both pattern= and where={kind=...}.
    const ast_pat = try fx.coord.query(
        arena,
        "{\"from\":\"ast\",\"path\":\"src/app.zig\",\"lang\":\"zig\"," ++
            "\"pattern\":\"(function_declaration) @fn\"}",
    );
    try testing.expect(!ast_pat.failed);
    try testing.expect(std.mem.find(u8, ast_pat.text, "send_packet") != null);

    const ast_kind = try fx.coord.query(
        arena,
        "{\"from\":\"ast\",\"path\":\"src/app.zig\"," ++
            "\"where\":{\"kind\":\"function_declaration\"}}",
    );
    try testing.expect(!ast_kind.failed);
    try testing.expect(std.mem.find(u8, ast_kind.text, "send_packet") != null);

    // 3. files query with leading-dot ext matches identically.
    const ext_dot = try fx.coord.query(
        arena,
        "{\"from\":\"files\",\"path\":\"src\",\"where\":{\"ext\":\".zig\"}}",
    );
    try testing.expect(!ext_dot.failed);
    try testing.expect(std.mem.find(u8, ext_dot.text, "app.zig") != null);

    // 4. Structured json query matches nested key segment (e.g. `server.port` via `key="port"`).
    const nested = try fx.coord.query(
        arena,
        "{\"from\":\"json\",\"path\":\"config/settings.json\",\"where\":{\"key\":\"port\"}}",
    );
    try testing.expect(!nested.failed);
    try testing.expect(std.mem.find(u8, nested.text, "port") != null);
}

test "query dispatch: unknown where/order/group column fails with valid columns and fixed query" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();

    // A clear alias runs the corrected query and says so.
    const size = try fx.coord.query(
        arena,
        "{\"from\":\"files\",\"where\":{\"size\":{\"gt\":100}}}",
    );
    try testing.expect(!size.failed);
    try testing.expect(std.mem.find(u8, size.text, "src/app.zig") != null);
    const size_note = "note: where column \"size\" read as \"bytes\"";
    try testing.expect(std.mem.find(u8, size.text, size_note) !=
        null);

    // No alias: Error with the valid columns; Next step is the model's query without it.
    const mtime = try fx.coord.query(
        arena,
        "{\"from\":\"files\",\"where\":{\"owner\":{\"gt\":1}},\"format\":\"rows\"}",
    );
    try testing.expect(mtime.failed);
    try testing.expectEqualStrings(
        "Error: query: unknown column \"owner\" in where on files; valid columns: path, lang, " ++
            "bytes, lines, ext, frecency, mtime, kind, ignored, tree_size, depth, target, " ++
            "name, dir\n" ++
            "Next step: files{format=\"rows\"}",
        mtime.text,
    );

    // `name` on a table with `path` (and no `name` column): the Next step filters and sorts on `path`.
    const name = try fx.coord.query(arena, "{\"from\":\"imports\",\"where\":{\"name\":\"app.zig\"}}");
    try testing.expect(name.failed);
    try testing.expect(std.mem.endsWith(
        u8,
        name.text,
        "\nNext step: symbols{kind=\"imports\", where={path={contains=\"app.zig\"}}}",
    ));
    const name_op = try fx.coord.query(
        arena,
        "{\"from\":\"imports\",\"where\":{\"name\":{\"contains\":\"app\"}},\"order\":[\"name\"]}",
    );
    try testing.expect(name_op.failed);
    try testing.expect(std.mem.endsWith(
        u8,
        name_op.text,
        "\nNext step: symbols{kind=\"imports\", where={path={contains=\"app\"}}, order={\"name\"}}",
    ));
    const name_order = try fx.coord.query(arena, "{\"from\":\"imports\",\"order\":[\"-name\"]}");
    try testing.expect(name_order.failed);
    try testing.expect(std.mem.endsWith(
        u8,
        name_order.text,
        "\nNext step: symbols{kind=\"imports\", order={\"-path\"}}",
    ));
    // A close name replaces the wrong one in order and group.
    const order = try fx.coord.query(
        arena,
        "{\"from\":\"files\",\"order\":[\"-byts\"],\"limit\":2}",
    );
    try testing.expect(order.failed);
    try testing.expect(std.mem.endsWith(
        u8,
        order.text,
        "\nNext step: files{order={\"-bytes\"}, limit=2}",
    ));
    const group = try fx.coord.query(arena, "{\"from\":\"files\",\"group\":[\"nope\"]}");
    try testing.expect(group.failed);
    try testing.expect(std.mem.startsWith(
        u8,
        group.text,
        "Error: query: unknown column \"nope\" in group on files; valid columns: path,",
    ));
    try testing.expect(std.mem.endsWith(u8, group.text, "\nNext step: files{}"));

    // An unknown select column stays a note.
    const select = try fx.coord.query(arena, "{\"from\":\"files\",\"select\":[\"path\",\"nope\"]}");
    try testing.expect(!select.failed);
    try testing.expect(std.mem.find(u8, select.text, "note: ignored unknown_column \"nope\"") !=
        null);

    // Structured file tables follow the same rule.
    const json_where = try fx.coord.query(
        arena,
        "{\"from\":\"json\",\"path\":\"config/settings.json\",\"where\":{\"nope\":1}}",
    );
    try testing.expect(json_where.failed);
    try testing.expect(std.mem.startsWith(
        u8,
        json_where.text,
        "Error: query: unknown column \"nope\" in where on json; valid columns: ",
    ));
    try testing.expect(std.mem.endsWith(
        u8,
        json_where.text,
        "\nNext step: db{from=\"json\", path=\"config/settings.json\"}",
    ));
}

test "query dispatch: Error Next step repeats the model's own query" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();

    const table = try fx.coord.query(arena, "{\"from\":\"runz\",\"format\":\"rows\",\"limit\":3}");
    try testing.expect(table.failed);
    try testing.expect(std.mem.endsWith(
        u8,
        table.text,
        "\nNext step: db{from=\"runs\", format=\"rows\", limit=3}",
    ));

    const sql_column = try fx.coord.query(
        arena,
        "{\"from\":\"runs\",\"where\":{\"nope\":1},\"format\":\"rows\"}",
    );
    try testing.expect(sql_column.failed);
    try testing.expect(std.mem.endsWith(
        u8,
        sql_column.text,
        "\nNext step: db{from=\"runs\", format=\"rows\"}",
    ));

    const sql_field = try fx.coord.query(
        arena,
        "{\"from\":\"runs\",\"limt\":5,\"format\":\"rows\"}",
    );
    try testing.expect(sql_field.failed);
    try testing.expect(std.mem.endsWith(
        u8,
        sql_field.text,
        "\nNext step: db{from=\"runs\", limit=5, format=\"rows\"}",
    ));

    const format = try fx.coord.query(arena, "{\"from\":\"runs\",\"format\":\"json\",\"limit\":2}");
    try testing.expect(format.failed);
    try testing.expect(std.mem.endsWith(
        u8,
        format.text,
        "\nNext step: db{from=\"runs\", limit=2}",
    ));

    const logs = try fx.coord.query(arena, "{\"from\":\"logs\",\"where\":{\"level\":\"error\"}}");
    try testing.expect(logs.failed);
    try testing.expect(std.mem.endsWith(
        u8,
        logs.text,
        "\nNext step: db{from=\"logs\", where={level=\"error\"}, path=\".\"}",
    ));

    const virtual_field = try fx.coord.query(
        arena,
        "{\"from\":\"json\",\"path\":\"config/settings.json\",\"limt\":5}",
    );
    try testing.expect(virtual_field.failed);
    try testing.expect(std.mem.endsWith(
        u8,
        virtual_field.text,
        "\nNext step: db{from=\"json\", path=\"config/settings.json\", limit=5}",
    ));
}
test "query dispatch: queries batch runs virtual entries as own queries keyed by name" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();

    const res = try fx.coord.query(
        arena,
        "{\"queries\":{\"b\":{\"from\":\"json\",\"path\":\"config/settings.json\"," ++
            "\"where\":{\"key\":\"port\"}},\"a\":{\"from\":\"files\",\"where\":" ++
            "{\"path\":\"src/app.zig\"}},\"c\":{\"from\":\"runs\",\"limit\":1}}}",
    );
    try testing.expect(!res.failed);
    const b_at = std.mem.find(u8, res.text, "=== b ===\n") orelse return error.TestMissingEntry;
    const a_at = std.mem.find(u8, res.text, "=== a ===\n") orelse return error.TestMissingEntry;
    const c_at = std.mem.find(u8, res.text, "=== c ===\n") orelse return error.TestMissingEntry;
    try testing.expect(b_at < a_at and a_at < c_at);
    try testing.expect(std.mem.find(u8, res.text[b_at..a_at], "port") != null);
    try testing.expect(std.mem.find(u8, res.text[a_at..c_at], "src/app.zig") != null);
    try testing.expect(std.mem.startsWith(u8, res.details_json, "{\"queries\":{\"b\":"));

    // An entry error stays in its entry; the other entries still run.
    const bad = try fx.coord.query(
        arena,
        "{\"queries\":{\"a\":{\"from\":\"json\",\"path\":\"config/settings.json\"," ++
            "\"where\":{\"mtime\":1}}," ++
            "\"b\":{\"from\":\"files\",\"where\":{\"path\":\"src/app.zig\"}}}}",
    );
    try testing.expect(bad.failed);
    const bad_head = "=== a ===\nerror: Error: query: unknown column \"mtime\"";
    try testing.expect(std.mem.find(u8, bad.text, bad_head) != null);
    try testing.expect(std.mem.find(u8, bad.text, "=== b ===\nsummary: files (1 row") != null);
}
test "query dispatch: with outside db= fails and names its one use" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();

    const files = try fx.coord.query(
        arena,
        "{\"from\":\"files\",\"with\":[\"callers\"],\"limit\":2}",
    );
    try testing.expect(files.failed);
    try testing.expectEqualStrings(
        "Error: query: with holds SQL CTEs for db= queries only " ++
            "(with={name={from=..., ...}}); from=\"files\" does not take it\n" ++
            "Next step: files{limit=2}",
        files.text,
    );

    const runs = try fx.coord.query(
        arena,
        "{\"from\":\"runs\",\"with\":{\"x\":{\"from\":\"run\"}}}",
    );
    try testing.expect(runs.failed);
    try testing.expect(std.mem.endsWith(u8, runs.text, "\nNext step: db{from=\"runs\"}"));

    const batch = try fx.coord.query(
        arena,
        "{\"queries\":{\"a\":{\"from\":\"symbols\",\"with\":[\"callers\"]}}}",
    );
    try testing.expect(batch.failed);
    try testing.expect(std.mem.find(u8, batch.text, "with holds SQL CTEs") != null);
}
test "query dispatch: git and obs headers name no file count" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();
    // The fixture has its own repository: the checkout around it can have no commit.
    for ([_][]const []const u8{
        &.{ "init", "-q" },
        &.{ "add", "src/app.zig" },
        &.{
            "-c",     "user.name=Test",
            "-c",     "user.email=test@example.com",
            "commit", "-q",
            "-m",     "init",
        },
    }) |argv| {
        const made = try git_run.run(arena, testing.io, null, fx.root, argv, 4096);
        try testing.expect(made.success);
    }

    const commits = try fx.coord.query(arena, "{\"from\":\"commits\",\"limit\":1}");
    try testing.expect(!commits.failed);
    try testing.expect(std.mem.startsWith(u8, commits.text, "summary: "));
    try testing.expect(std.mem.find(u8, commits.text, " rows in ") == null);
    const procs = try fx.coord.query(arena, "{\"from\":\"procs\"}");
    try testing.expect(!procs.failed);
    try testing.expect(std.mem.startsWith(u8, procs.text, "summary: 0 procs rows"));
    try testing.expect(std.mem.find(u8, procs.text, " rows in ") == null);

    // A file-based table keeps its count.
    const json = try fx.coord.query(arena, "{\"from\":\"json\",\"path\":\"config/settings.json\"}");
    try testing.expect(std.mem.find(u8, json.text, " json rows in 1 files") != null);
}

test "query dispatch: schema=true of every from= entity has rows like db= schema" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();
    const entities = [_][]const u8{
        "files", "symbols", "refs", "commits", "handoffs", "backlog", "lessons", "runs",
    };
    for (entities) |entity| {
        const args = try arena.print("{{\"from\":\"{s}\",\"schema\":true}}", .{entity});
        const got = try fx.coord.query(arena, args);
        try testing.expect(!got.failed);
        try testing.expect(std.mem.startsWith(u8, got.text, "strict fields: "));
        const details = try parse_json(arena, got.details_json);
        const rows = details.object.get("rows") orelse return error.TestUnexpectedResult;
        try testing.expect(rows.array.items.len > 0);
        const count = details.object.get("count") orelse return error.TestUnexpectedResult;
        try testing.expectEqual(@as(i64, @intCast(rows.array.items.len)), count.integer);
        const more = details.object.get("more") orelse return error.TestUnexpectedResult;
        try testing.expectEqual(false, more.bool);
        const text = details.object.get("text") orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(got.text, text.string);
        const first = rows.array.items[0].object;
        const name = first.get("entity") orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(entity, name.string);
        const column = first.get("column") orelse return error.TestUnexpectedResult;
        try testing.expect(std.mem.find(u8, got.text, column.string) != null);
    }
    // The db= schema has the same keys.
    const planner = try fx.coord.query(arena, "{\"db\":\"planner\",\"schema\":true}");
    try testing.expect(!planner.failed);
    const details = try parse_json(arena, planner.details_json);
    for ([_][]const u8{ "columns", "rows", "count", "more", "text" }) |key| {
        try testing.expect(details.object.get(key) != null);
    }
}

test "query: unknown where column on an empty source fails with the column list" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();

    // A file table with 0 rows: no toml file in the tree.
    const toml = try fx.coord.query(
        arena,
        "{\"from\":\"toml\",\"path\":\".\",\"where\":{\"ky\":\"a\"}}",
    );
    try testing.expect(toml.failed);
    try testing.expectEqualStrings(
        "Error: query: unknown column \"ky\" in where on toml; valid columns: path, line, " ++
            "section, key, value, type\nNext step: db{from=\"toml\", path=\".\", " ++
            "where={key=\"a\"}}",
        toml.text,
    );

    // `logs` on an empty file.
    try write_file(fx.tmp.dir, "logs/empty.log", "");
    const logs = try fx.coord.query(
        arena,
        "{\"from\":\"logs\",\"path\":\"logs/empty.log\",\"where\":{\"levl\":\"error\"}}",
    );
    try testing.expect(logs.failed);
    try testing.expectEqualStrings(
        "Error: query: unknown column \"levl\" in where on logs; valid columns: path, line, " ++
            "level, ts, msg, norm_msg, raw, logger, code\nNext step: db{from=\"logs\", " ++
            "path=\"logs/empty.log\", where={level=\"error\"}}",
        logs.text,
    );

    // A git table with 0 rows: a clean tree has no diff.
    try run_git_cmd(arena, fx.root, &.{ "git", "init" });
    try run_git_cmd(arena, fx.root, &.{ "git", "config", "user.email", "test@example.com" });
    try run_git_cmd(arena, fx.root, &.{ "git", "config", "user.name", "Test Author" });
    try run_git_cmd(arena, fx.root, &.{ "git", "add", "src/app.zig" });
    try run_git_cmd(arena, fx.root, &.{ "git", "commit", "-m", "Initial commit" });
    const diff = try fx.coord.query(arena, "{\"from\":\"diff\",\"where\":{\"nope\":1}}");
    try testing.expect(diff.failed);
    try testing.expect(std.mem.startsWith(
        u8,
        diff.text,
        "Error: query: unknown column \"nope\" in where on diff; valid columns: ",
    ));
    try testing.expect(std.mem.endsWith(u8, diff.text, "\nNext step: db{from=\"diff\"}"));
}

test "query: obs and ymir errors keep the model's own args in Next step" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();

    // A typo in a where operator: the close operator, the rest of the query kept.
    try write_file(fx.tmp.dir, "logs/build.log", "error: boom\ninfo: ok\n");
    const op = try fx.coord.query(
        arena,
        "{\"from\":\"logs\",\"path\":\"logs/build.log\"," ++
            "\"where\":{\"msg\":{\"contain\":\"error:\"}},\"limit\":5}",
    );
    try testing.expect(op.failed);
    try testing.expectEqualStrings(
        "Error: query: unknown operator \"contain\" on \"msg\" in where on logs; valid " ++
            "operators: eq, ne, in, one_of, any_of, not_in, contains, not_contains, icontains, " ++
            "not_icontains, starts_with, prefix, not_starts_with, not_prefix, ends_with, " ++
            "suffix, not_ends_with, not_suffix, like, not_like, gt, ge, gte, lt, le, lte, null, " ++
            "between, match, not_match\n" ++
            "Next step: db{from=\"logs\", path=\"logs/build.log\", " ++
            "where={msg={contains=\"error:\"}}, limit=5}",
        op.text,
    );

    // A bad agg or where shape: the same query without it.
    const agg = try fx.coord.query(
        arena,
        "{\"from\":\"json\",\"path\":\"config/settings.json\"," ++
            "\"agg\":{\"n\":{\"bogus\":\"depth\"}},\"limit\":3}",
    );
    try testing.expect(agg.failed);
    try testing.expect(std.mem.endsWith(
        u8,
        agg.text,
        "\nNext step: db{from=\"json\", path=\"config/settings.json\", limit=3}",
    ));
    const where = try fx.coord.query(
        arena,
        "{\"from\":\"json\",\"path\":\"config/settings.json\",\"where\":\"key=port\"}",
    );
    try testing.expect(where.failed);
    try testing.expect(std.mem.endsWith(
        u8,
        where.text,
        "\nNext step: db{from=\"json\", path=\"config/settings.json\"}",
    ));

    // An unknown qid: the same query without it.
    const qid = try fx.coord.query(arena, "{\"continue\":\"q99-zz\",\"limit\":5}");
    try testing.expect(qid.failed);
    try testing.expect(std.mem.endsWith(
        u8,
        qid.text,
        "\nNext step: db{from=\"runs\", limit=5}",
    ));

    // A bad partial flag: the same query without it.
    const partial = try fx.coord.query(
        arena,
        "{\"from\":\"runs\",\"partial\":\"yes\",\"limit\":2}",
    );
    try testing.expect(partial.failed);
    try testing.expect(std.mem.endsWith(
        u8,
        partial.text,
        "\nNext step: db{from=\"runs\", limit=2}",
    ));
}

test "query: runs ended gt -7d compares in ms" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();

    // One run ended a day ago and one 30 days ago, in ms as the store writes them.
    try fx.coord.db.exec(
        \\INSERT INTO run(id, name, state, parent, session, created, ended, plan, step,
        \\  data, answer, cost_reported, cost_estimate) VALUES
        \\  ('yw_d3', 'recent_run', 'done', 'sup:s_disp', 's_disp', 300,
        \\   CAST(strftime('%s', 'now') AS INTEGER) * 1000 - 86400000, '1', 3,
        \\   '{"task":"Gamma task","role":"subagent"}', 'ok', 0, 0),
        \\  ('yw_d4', 'old_run', 'done', 'sup:s_disp', 's_disp', 400,
        \\   CAST(strftime('%s', 'now') AS INTEGER) * 1000 - 2592000000, '1', 4,
        \\   '{"task":"Delta task","role":"subagent"}', 'ok', 0, 0);
    );
    const runs = try fx.coord.query(
        arena,
        "{\"from\":\"runs\",\"where\":{\"ended\":{\"gt\":\"-7d\"}},\"select\":[\"id\"]}",
    );
    try testing.expect(!runs.failed);
    try testing.expect(std.mem.find(u8, runs.text, "yw_d3") != null);
    try testing.expect(std.mem.find(u8, runs.text, "yw_d4") == null);
    try testing.expect(std.mem.find(u8, runs.text, "yw_d1") == null);

    // A date is midnight UTC of that day.
    const dated = try fx.coord.query(
        arena,
        "{\"from\":\"runs\",\"where\":{\"ended\":{\"lt\":\"1970-01-02\"}},\"select\":[\"id\"]}",
    );
    try testing.expect(!dated.failed);
    try testing.expect(std.mem.find(u8, dated.text, "yw_d1") != null);
    try testing.expect(std.mem.find(u8, dated.text, "yw_d3") == null);

    // Git dates are in seconds: a commit of now is newer than 7 days.
    try run_git_cmd(arena, fx.root, &.{ "git", "init" });
    try run_git_cmd(arena, fx.root, &.{ "git", "config", "user.email", "test@example.com" });
    try run_git_cmd(arena, fx.root, &.{ "git", "config", "user.name", "Test Author" });
    try run_git_cmd(arena, fx.root, &.{ "git", "add", "src/app.zig" });
    try run_git_cmd(arena, fx.root, &.{ "git", "commit", "-m", "Initial commit" });
    const commits = try fx.coord.query(
        arena,
        "{\"from\":\"commits\",\"where\":{\"date\":{\"gt\":\"-7d\"}}}",
    );
    try testing.expect(!commits.failed);
    try testing.expect(std.mem.find(u8, commits.text, "Initial commit") != null);
}

test "query: a bad relative time names the valid forms" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();

    const runs = try fx.coord.query(
        arena,
        "{\"from\":\"runs\",\"where\":{\"ended\":{\"gt\":\"-1 day\"}},\"limit\":5}",
    );
    try testing.expect(runs.failed);
    try testing.expectEqualStrings(
        "Error: query: \"-1 day\" is not a time; use \"-1d\", \"-90m\", \"-30s\" or " ++
            "\"2026-12-01\".\nNext step: db{from=\"runs\", where={ended={gt=\"-1d\"}}, " ++
            "limit=5}",
        runs.text,
    );

    try run_git_cmd(arena, fx.root, &.{ "git", "init" });
    const commits = try fx.coord.query(
        arena,
        "{\"from\":\"commits\",\"where\":{\"date\":{\"gt\":\"yesterday\"}},\"limit\":3}",
    );
    try testing.expect(commits.failed);
    try testing.expectEqualStrings(
        "Error: query: \"yesterday\" is not a time; use \"-1d\", \"-90m\", \"-30s\" or " ++
            "\"2026-12-01\".\nNext step: db{from=\"commits\", where={date={gt=\"-1d\"}}, " ++
            "limit=3}",
        commits.text,
    );
}

test "query: files ignored=true kind=dir lists .zig-cache with tree_size" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();
    const object = try arena.alloc(u8, 1000);
    @memset(object, 'x');
    try write_file(fx.tmp.dir, ".zig-cache/o/a.bin", object);
    try write_file(fx.tmp.dir, ".zig-cache/h/b.txt", object[0..234]);

    const ignored = try fx.coord.query(
        arena,
        "{\"from\":\"files\",\"where\":{\"ignored\":true,\"kind\":\"dir\"}," ++
            "\"select\":[\"path\",\"tree_size\"],\"order\":\"path\"}",
    );
    try testing.expect(!ignored.failed);
    try testing.expect(std.mem.find(u8, ignored.text, "\n  .zig-cache,1234\n") != null);
    // A walked folder is not an ignored one, and an ignored file is not a folder.
    try testing.expect(std.mem.find(u8, ignored.text, "\n  src,") == null);
    try testing.expect(std.mem.find(u8, ignored.text, "a.bin") == null);

    // type reads as kind and modified as mtime; a folder row carries its tree size.
    const dirs = try fx.coord.query(
        arena,
        "{\"from\":\"files\",\"where\":{\"type\":\"dir\",\"modified\":{\"gt\":\"-1d\"}}," ++
            "\"select\":[\"path\",\"kind\",\"ignored\",\"tree_size\"],\"order\":\"path\"}",
    );
    try testing.expect(!dirs.failed);
    try testing.expect(std.mem.find(u8, dirs.text, "\n  src,dir,false,") != null);
    try testing.expect(std.mem.find(u8, dirs.text, ".zig-cache") == null);
    try testing.expect(std.mem.find(u8, dirs.text, "src/app.zig") == null);
    const type_note = "note: where column \"type\" read as \"kind\"";
    try testing.expect(std.mem.find(u8, dirs.text, type_note) != null);
    const modified_note = "note: where column \"modified\" read as \"mtime\"";
    try testing.expect(std.mem.find(u8, dirs.text, modified_note) != null);
}

test "query: files contains names the files it did not read" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();
    // src/app.zig and app.db are over this bound: contains cannot read them.
    fx.scout.bounds.file_bytes_max = 64;

    const r = try fx.coord.query(arena, "{\"from\":\"files\",\"contains\":\"packet\"}");
    try testing.expect(!r.failed);
    const summary = "partial=true, partial_reason=file_bytes_max, files_unread=2";
    try testing.expect(std.mem.find(u8, r.text, summary) != null);
    const note = "note: contains did not read 2 files over the file byte bound: app.db, " ++
        "src/app.zig";
    try testing.expect(std.mem.find(u8, r.text, note) != null);

    // app.db is binary: a scan of the symbols misses nothing in it.
    const defs = try fx.coord.query(arena, "{\"from\":\"symbols\"}");
    errdefer std.debug.print("{s}\n", .{defs.text});
    try testing.expect(!defs.failed);
    try testing.expect(std.mem.find(u8, defs.text, "files_unread=1") != null);
    try testing.expect(std.mem.find(u8, defs.text, "src/app.zig") != null);
    try testing.expect(std.mem.find(u8, defs.text, "app.db") == null);
}

test "query: churn pipe to logs on mentions keeps churn" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();
    try run_git_cmd(arena, fx.root, &.{ "git", "init" });
    try run_git_cmd(arena, fx.root, &.{ "git", "config", "user.email", "test@example.com" });
    try run_git_cmd(arena, fx.root, &.{ "git", "config", "user.name", "Test Author" });
    try run_git_cmd(arena, fx.root, &.{ "git", "add", "src/app.zig" });
    try run_git_cmd(arena, fx.root, &.{ "git", "commit", "-m", "Initial commit" });
    try write_file(fx.tmp.dir, "logs/run.log",
        \\2026-12-09T01:00:00Z ERROR build failed in src/app.zig line 3
        \\2026-12-09T01:00:01Z INFO server started
        \\2026-12-09T01:00:02Z WARN docs/guide.md is stale
    );

    const churn = try fx.coord.query(arena, "{\"from\":\"git_churn\"}");
    try testing.expect(!churn.failed);
    const churn_qid = try extract_qid(arena, churn.details_json);
    const args = try std.fmt.allocPrint(
        arena,
        "{{\"from\":\"{s}\",\"to\":\"logs\",\"path\":\"logs/run.log\",\"on\":\"mentions\"," ++
            "\"keep\":[\"commits\"],\"select\":[\"line\",\"level\",\"commits\"]}}",
        .{churn_qid},
    );
    const logs = try fx.coord.query(arena, args);
    try testing.expect(!logs.failed);
    // Only the line that names a churned file stays, and it carries the churn columns.
    try testing.expect(std.mem.find(u8, logs.text, "\n  1,error,1\n") != null);
    try testing.expect(std.mem.find(u8, logs.text, "\n  2,") == null);
    try testing.expect(std.mem.find(u8, logs.text, "\n  3,") == null);
}

test "query: cache dirs pipe to runs on under" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();
    try write_file(fx.tmp.dir, "wt/yw_w1/src/x.zig", "const x = 1;\n");
    try write_file(fx.tmp.dir, "wt/yw_w1/.zig-cache/o/a.bin", "aaaa");
    try write_file(fx.tmp.dir, ".zig-cache/o/b.bin", "bb");
    const insert = try std.fmt.allocPrint(
        arena,
        "INSERT INTO run(id, name, state, parent, session, created, ended, plan, step, " ++
            "data, answer, cost_reported, cost_estimate) VALUES ('yw_w1', 'wt_run', " ++
            "'done', 'sup:s_disp', 's_disp', 500, 600, '1', 5, " ++
            "'{{\"task\":\"Wt task\",\"wt_path\":\"{s}/wt/yw_w1\"}}', 'ok', 0, 0);\x00",
        .{fx.root},
    );
    try fx.coord.db.exec(insert[0 .. insert.len - 1 :0]);

    const dirs = try fx.coord.query(
        arena,
        "{\"from\":\"files\",\"where\":{\"ignored\":true,\"kind\":\"dir\"},\"select\":[\"path\"]}",
    );
    try testing.expect(!dirs.failed);
    try testing.expect(std.mem.find(u8, dirs.text, "wt/yw_w1/.zig-cache") != null);
    const dirs_qid = try extract_qid(arena, dirs.details_json);
    const args = try std.fmt.allocPrint(
        arena,
        "{{\"from\":\"{s}\",\"to\":\"runs\",\"on\":\"under\",\"keep\":\"path\"," ++
            "\"select\":[\"id\",\"path\"]}}",
        .{dirs_qid},
    );
    const runs = try fx.coord.query(arena, args);
    try testing.expect(!runs.failed);
    // The run whose worktree holds the cache folder; runs with no worktree do not match.
    try testing.expect(std.mem.find(u8, runs.text, "\n  yw_w1,wt/yw_w1/.zig-cache\n") != null);
    try testing.expect(std.mem.find(u8, runs.text, "yw_d1") == null);
    try testing.expect(std.mem.find(u8, runs.text, "\n  yw_w1,.zig-cache\n") == null);
}

test "query: unknown on names the valid modes" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();

    const files = try fx.coord.query(arena, "{\"from\":\"files\",\"path\":\"src\"}");
    try testing.expect(!files.failed);
    const qid = try extract_qid(arena, files.details_json);
    const args = try std.fmt.allocPrint(
        arena,
        "{{\"from\":\"{s}\",\"to\":\"runs\",\"on\":\"undr\",\"limit\":5}}",
        .{qid},
    );
    const r = try fx.coord.query(arena, args);
    try testing.expect(r.failed);
    const expected = try std.fmt.allocPrint(
        arena,
        "Error: query: unknown on \"undr\"; valid modes: same, under, mentions.\n" ++
            "Next step: db{{from=\"{s}\", to=\"runs\", on=\"under\", limit=5}}",
        .{qid},
    );
    try testing.expectEqualStrings(expected, r.text);

    const keep_args = try std.fmt.allocPrint(
        arena,
        "{{\"from\":\"{s}\",\"to\":\"runs\",\"on\":\"under\",\"keep\":[\"pth\"]}}",
        .{qid},
    );
    const keep = try fx.coord.query(arena, keep_args);
    try testing.expect(keep.failed);
    const keep_expected = try std.fmt.allocPrint(
        arena,
        "Error: query: unknown keep column \"pth\" on {s}; valid columns: path, lang, " ++
            "bytes, lines, ext, frecency, mtime\n" ++
            "Next step: db{{from=\"{s}\", to=\"runs\", on=\"under\", keep={{\"path\"}}}}",
        .{ qid, qid },
    );
    try testing.expectEqualStrings(keep_expected, keep.text);
}

test "query: files depth lists direct files and folders relative to root or path" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();
    try write_file(fx.tmp.dir, "top.txt", "root\n");
    try write_file(fx.tmp.dir, "sub/mid.zig", "pub fn mid() void {}\n");
    try write_file(fx.tmp.dir, "sub/deep/leaf.zig", "pub fn leaf() void {}\n");
    // At root, depth=1 lists direct files and direct folders (like ls).
    const root_d1 = try fx.coord.query(
        arena,
        "{\"from\":\"files\",\"where\":{\"depth\":1}," ++
            "\"select\":[\"path\",\"kind\",\"depth\"],\"order\":\"path\"}",
    );
    try testing.expect(!root_d1.failed);
    const root_rows = (try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        root_d1.details_json,
        .{},
    )).object.get("rows").?.array.items;
    var saw_top = false;
    var saw_sub = false;
    for (root_rows) |row| {
        const path = row.object.get("path").?.string;
        const kind = row.object.get("kind").?.string;
        const depth = row.object.get("depth").?.integer;
        try testing.expectEqual(@as(i64, 1), depth);
        try testing.expect(std.mem.findScalar(u8, path, '/') == null);
        if (std.mem.eql(u8, path, "top.txt") and std.mem.eql(u8, kind, "file")) saw_top = true;
        if (std.mem.eql(u8, path, "sub") and std.mem.eql(u8, kind, "dir")) saw_sub = true;
    }
    try testing.expect(saw_top);
    try testing.expect(saw_sub);

    // Scoped with path="sub", depth=1 lists direct children of sub/.
    const sub_d1 = try fx.coord.query(
        arena,
        "{\"from\":\"files\",\"path\":\"sub\",\"where\":{\"depth\":1}," ++
            "\"select\":[\"path\",\"kind\",\"depth\"],\"order\":\"path\"}",
    );
    try testing.expect(!sub_d1.failed);
    const sub_rows = (try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        sub_d1.details_json,
        .{},
    )).object.get("rows").?.array.items;
    try testing.expectEqual(@as(usize, 2), sub_rows.len);
    try testing.expectEqualStrings("sub/deep", sub_rows[0].object.get("path").?.string);
    try testing.expectEqualStrings("dir", sub_rows[0].object.get("kind").?.string);
    try testing.expectEqual(@as(i64, 1), sub_rows[0].object.get("depth").?.integer);
    try testing.expectEqualStrings("sub/mid.zig", sub_rows[1].object.get("path").?.string);
    try testing.expectEqualStrings("file", sub_rows[1].object.get("kind").?.string);
    try testing.expectEqual(@as(i64, 1), sub_rows[1].object.get("depth").?.integer);

    // Range filter depth={lte=2} with kind="dir" returns sub and sub/deep.
    const dirs_d2 = try fx.coord.query(
        arena,
        "{\"from\":\"files\",\"where\":{\"depth\":{\"lte\":2},\"kind\":\"dir\"}," ++
            "\"select\":[\"path\",\"depth\"],\"order\":\"path\"}",
    );
    try testing.expect(!dirs_d2.failed);
    const dir_rows = (try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        dirs_d2.details_json,
        .{},
    )).object.get("rows").?.array.items;
    var saw_sub_dir = false;
    var saw_deep_dir = false;
    for (dir_rows) |row| {
        const path = row.object.get("path").?.string;
        const depth = row.object.get("depth").?.integer;
        if (std.mem.eql(u8, path, "sub") and depth == 1) saw_sub_dir = true;
        if (std.mem.eql(u8, path, "sub/deep") and depth == 2) saw_deep_dir = true;
    }
    try testing.expect(saw_sub_dir);
    try testing.expect(saw_deep_dir);
}
test "query dispatch: callers accepts callees array through validate_virtual_keys" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();

    try write_file(
        fx.tmp.dir,
        "src/main.zig",
        \\pub fn run() void {
        \\    alpha();
        \\    beta();
        \\    gamma();
        \\}
        \\
        ,
    );
    const res = try fx.coord.query(
        arena,
        "{\"from\":\"callers\",\"path\":\"src\",\"callees\":[\"alpha\",\"beta\"]}",
    );
    try testing.expect(!res.failed);
    const parsed = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        res.details_json,
        .{},
    );
    const rows = parsed.object.get("rows").?.array.items;
    try testing.expectEqual(@as(usize, 2), rows.len);
    var saw_alpha = false;
    var saw_beta = false;
    for (rows) |row| {
        const c = row.object.get("callee").?.string;
        if (std.mem.eql(u8, c, "alpha")) saw_alpha = true;
        if (std.mem.eql(u8, c, "beta")) saw_beta = true;
    }
    try testing.expect(saw_alpha);
    try testing.expect(saw_beta);
}

test "query dispatch: qid scoping across imports/files -> calls/callers/imports, closed-world" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();

    try write_file(
        fx.tmp.dir,
        "src/mod1.zig",
        "const core = @import(\"core\");\npub fn f1() void { core.hit(); }\n",
    );
    try write_file(
        fx.tmp.dir,
        "src/mod2.zig",
        "const other = @import(\"other\");\npub fn f2() void { other.miss(); }\n",
    );
    try write_file(fx.tmp.dir, "src/mod3.zig", "pub fn f3() void {}\n");
    try write_file(fx.tmp.dir, "src/mod4.zig", "pub fn f4() void {}\n");
    try write_file(fx.tmp.dir, "src/mod5.zig", "pub fn f5() void {}\n");
    try write_file(
        fx.tmp.dir,
        "src/mod6.zig",
        "const core = @import(\"core\");\npub fn f6() void { core.extra(); }\n",
    );
    try write_file(fx.tmp.dir, "data/cfg.json", "{\"k\":1}\n");

    // 1. imports with limit=1 still captures ALL matched paths (mod1 + mod6) in qid handle.
    const imp = try fx.coord.query(
        arena,
        "{\"from\":\"imports\",\"path\":\"src\",\"lang\":\"zig\"," ++
            "\"where\":{\"target\":\"core\"},\"full\":true,\"limit\":1}",
    );
    try testing.expect(!imp.failed);
    const imp_qid = try extract_qid(arena, imp.details_json);
    try testing.expect(imp_qid.len > 0);

    // 2. Scope calls by imp.qid: sees both mod1 (core.hit) and mod6 (core.extra), not mod2.
    const calls_args = try arena.print(
        "{{\"from\":\"calls\",\"qid\":\"{s}\",\"group\":\"callee\",\"order\":\"-count\"}}",
        .{imp_qid},
    );
    const calls = try fx.coord.query(arena, calls_args);
    try testing.expect(!calls.failed);
    try testing.expect(std.mem.find(u8, calls.text, "core.hit") != null);
    try testing.expect(std.mem.find(u8, calls.text, "core.extra") != null);
    try testing.expect(std.mem.find(u8, calls.text, "other.miss") == null);

    // 3. Scope callers and imports by imp.qid.
    const callers_args = try arena.print(
        "{{\"from\":\"callers\",\"qid\":\"{s}\",\"callee\":\"hit\"}}",
        .{imp_qid},
    );
    const callers = try fx.coord.query(arena, callers_args);
    try testing.expect(!callers.failed);
    try testing.expect(std.mem.find(u8, callers.text, "src/mod1.zig") != null);
    try testing.expect(std.mem.find(u8, callers.text, "src/mod2.zig") == null);

    const re_imp_args = try arena.print(
        "{{\"from\":\"imports\",\"qid\":\"{s}\"}}",
        .{imp_qid},
    );
    const re_imp = try fx.coord.query(arena, re_imp_args);
    try testing.expect(!re_imp.failed);
    try testing.expect(std.mem.find(u8, re_imp.text, "src/mod6.zig") != null);

    // 4. files qid as source handle into calls (with limit=1 on files, still sees all matched).
    const f_res = try fx.coord.query(
        arena,
        "{\"from\":\"files\",\"path\":\"src\",\"where\":{\"path\":{\"contains\":\"mod1\"}}," ++
            "\"limit\":1}",
    );
    try testing.expect(!f_res.failed);
    const f_qid = try extract_qid(arena, f_res.details_json);
    const f_calls_args = try arena.print(
        "{{\"from\":\"calls\",\"qid\":\"{s}\"}}",
        .{f_qid},
    );
    const f_calls = try fx.coord.query(arena, f_calls_args);
    try testing.expect(!f_calls.failed);
    try testing.expect(std.mem.find(u8, f_calls.text, "core.hit") != null);
    try testing.expect(std.mem.find(u8, f_calls.text, "other.miss") == null);

    // 5. Empty imports handle -> graceful 0-row pipeline result (not error).
    const empty_imp = try fx.coord.query(
        arena,
        "{\"from\":\"imports\",\"path\":\"src\",\"where\":{\"target\":\"nonexistent_pkg\"}}",
    );
    try testing.expect(!empty_imp.failed);
    const empty_qid = try extract_qid(arena, empty_imp.details_json);
    const empty_calls_args = try arena.print(
        "{{\"from\":\"calls\",\"qid\":\"{s}\"}}",
        .{empty_qid},
    );
    const empty_calls = try fx.coord.query(arena, empty_calls_args);
    try testing.expect(!empty_calls.failed);
    try testing.expect(std.mem.find(u8, empty_calls.text, "0 paths in source handle") != null);

    // 6. Reject qid + path together.
    const both_args = try arena.print(
        "{{\"from\":\"calls\",\"qid\":\"{s}\",\"path\":\"src\"}}",
        .{imp_qid},
    );
    const both = try fx.coord.query(arena, both_args);
    try testing.expect(both.failed);

    // 7. >4 concrete paths in repo_query (`paths` with 5 files) must succeed.
    const five = try fx.coord.query(
        arena,
        "{\"from\":\"symbols\",\"paths\":[" ++
            "\"src/mod1.zig\",\"src/mod2.zig\",\"src/mod3.zig\"," ++
            "\"src/mod4.zig\",\"src/mod5.zig\"]}",
    );
    try testing.expect(!five.failed);
    try testing.expect(std.mem.find(u8, five.text, "f5") != null);

    // 8. Closed-world key validation per backend: unsupported keys must fail with unknown field.
    const bad_cases = [_][]const u8{
        "{\"from\":\"imports\",\"path\":\"src\",\"having\":{\"count\":{\"gt\":1}}}",
        "{\"from\":\"imports\",\"path\":\"src\",\"count\":true}",
        "{\"from\":\"callers\",\"path\":\"src\",\"having\":{\"count\":{\"gt\":1}}}",
        "{\"from\":\"callers\",\"path\":\"src\",\"count\":true}",
        "{\"from\":\"json\",\"path\":\"data\",\"full\":true}",
        "{\"from\":\"json\",\"path\":\"data\",\"glob\":\"*.json\"}",
        "{\"from\":\"json\",\"path\":\"data\",\"lang\":\"json\"}",
        "{\"from\":\"procs\",\"full\":true}",
        "{\"from\":\"procs\",\"lang\":\"zig\"}",
    };
    for (bad_cases) |bad_json| {
        const res = try fx.coord.query(arena, bad_json);
        errdefer std.debug.print("expected unknown-field refusal for: {s}\n", .{bad_json});
        try testing.expect(res.failed);
        try testing.expect(std.mem.find(u8, res.text, "unknown field") != null);
    }
}

test "query dispatch: imports does not read a build.zig that the read scope denies" {
    var fx: DispatchFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const arena = fx.arena_state.allocator();
    try write_file(fx.tmp.dir, "build.zig",
        \\pub fn build(b: *std.Build) void {
        \\    app.addImport("kit", b.createModule(.{ .root_source_file = b.path("kit/root.zig") }));
        \\}
        \\
    );
    try write_file(fx.tmp.dir, "kit/root.zig", "pub fn draw() void {}\n");
    try write_file(fx.tmp.dir, "app/main.zig", "const kit = @import(\"kit\");\n");
    const query = "{\"from\":\"imports\",\"path\":\"app\"}";
    const open = try fx.coord.query(arena, query);
    try testing.expect(!open.failed);
    try testing.expect(std.mem.find(u8, open.text, "kit/root.zig") != null);

    const Scope = struct {
        fn check(_: *anyopaque, _: Allocator, path: []const u8) Allocator.Error![]const u8 {
            return if (std.mem.endsWith(u8, path, "/build.zig")) "denied" else "";
        }
    };
    var context: u8 = 0;
    fx.scout.read_scope = .{ .context = &context, .check = Scope.check };
    const closed = try fx.coord.query(arena, query);
    try testing.expect(!closed.failed);
    try testing.expect(std.mem.find(u8, closed.text, "app/main.zig") != null);
    try testing.expect(std.mem.find(u8, closed.text, "kit/root.zig") == null);
}
