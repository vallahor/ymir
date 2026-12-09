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
const Scout = @import("../scout/tool.zig").Scout;
const start_scout = @import("../subagent/start_scout.zig");
const input_check = @import("../subagent/input_check.zig");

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
        self.coord.coordinator.scout = .{ .scout = &self.scout, .gate = .{} };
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

    // 6. Existing tools.scout continues to work on the same session Scout/Store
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
    try testing.expect(std.mem.find(u8, no_scout.text, "active session scout") != null);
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

    // 2. input_check accepts `query={{clone="<qid>"}}` as a valid scope without scout/scout_skip.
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

    // 4. Composes cleanly with `scout_skip` without failing.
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
