//! ReleaseFast profiler for codemode `symbols{}`, `files{}`, and `db{}` queries.
//!
//!   zig build bench_query_db -Doptimize=ReleaseFast -- [REPS] [SESSION_DB_PATH]
//!
//! Measures cold and repeat wall-clock latency (ms), rows, files scanned/parsed, and SQLite
//! read/snapshot timings on the real repository and optional SQLite DBs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const repo_query = @import("scout/repo_query.zig");
const Scout = @import("scout/tool.zig").Scout;
const Store = @import("scout/store.zig");
const tree_module = @import("scout/tree.zig");
const TreeFinder = @import("syntax/tree_finder.zig");
const sqlite = @import("store/sqlite.zig");

const Case = struct {
    name: []const u8,
    req: []const u8,
};

const REPO_CASES = [_]Case{
    .{
        .name = "imports_icontains_not_ui",
        .req =
        \\{"from":"imports","path":".","where":{"target":{"icontains":"titan"},"path":{"not_prefix":"ui/"}},"limit":200}
        ,
    },
    .{
        .name = "imports_ui_not_test",
        .req =
        \\{"from":"imports","path":"ui","where":{"target":{"icontains":"titan"},"path":{"not_suffix":"_test.zig","not_prefix":"ui/ymui/titan/"}},"limit":500}
        ,
    },
    .{
        .name = "imports_repo_group",
        .req =
        \\{"from":"imports","path":".","group":"target","order":"-count","limit":30}
        ,
    },
    .{
        .name = "calls_ui_app_group",
        .req =
        \\{"from":"calls","path":"ui/app","group":"callee","agg":{"calls":"count","files":"count_distinct(path)"},"order":"-calls","limit":30}
        ,
    },
    .{
        .name = "defs_server_src_all",
        .req =
        \\{"from":"symbols","path":"server/src","limit":50}
        ,
    },
    .{
        .name = "defs_server_icontains",
        .req =
        \\{"from":"symbols","path":"server/src","where":{"name":{"icontains":"retry"}},"limit":50}
        ,
    },
    .{
        .name = "refs_exact_server",
        .req =
        \\{"from":"refs","path":"server/src","where":{"name":"breaks_read_streak"},"limit":50}
        ,
    },
    .{
        .name = "files_ui_zig_not_test",
        .req =
        \\{"from":"files","path":"ui","glob":"*.zig","where":{"path":{"not_suffix":"_test.zig"}},"limit":500}
        ,
    },
    .{
        .name = "files_repo_zig_lines",
        .req =
        \\{"from":"files","path":".","glob":"*.zig","order":"-lines","limit":20}
        ,
    },
};

const NVIM_CASES = [_]Case{
    .{
        .name = "nvim_calls_group",
        .req =
        \\{"from":"calls","path":".","group":"callee","agg":{"calls":"count","files":"count_distinct(path)"},"order":"-calls","limit":30}
        ,
    },
    .{
        .name = "nvim_calls_500",
        .req =
        \\{"from":"calls","path":".","limit":500}
        ,
    },
    .{
        .name = "nvim_defs_500",
        .req =
        \\{"from":"symbols","path":".","limit":500}
        ,
    },
};

fn elapsed_ms(io: Io, start: Io.Timestamp) f64 {
    const ns = start.untilNow(io, .awake).toNanoseconds();
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}

fn run_suite(
    io: Io,
    gpa: Allocator,
    out: *std.Io.Writer,
    label: []const u8,
    root_path: []const u8,
    cases: []const Case,
    reps: u32,
) !void {
    var dir = try Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true });
    defer dir.close(io);
    var disk: tree_module.DiskTree = .{ .io = io, .root = dir };
    var tf: TreeFinder = .{ .io = io };
    defer tf.deinit();
    var store = Store.init(gpa, "qb".*);
    defer store.deinit();
    const real_root = try dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(real_root);
    store.root = real_root;
    var t = disk.tree();
    t.checkout = real_root;
    var scout: Scout = .{
        .io = io,
        .tree = t,
        .finder = tf.finder(),
        .store = &store,
        .session = "bench-qb",
        .bounds = .{
            .parses_max = 2048,
            .file_bytes_max = 2 * 1024 * 1024,
            .source_bytes_max = 64 * 1024 * 1024,
        },
    };

    try out.print("\n=== {s} ({s}) ===\n", .{ label, root_path });
    try out.print("{s:<26} {s:>9} {s:>9} {s:>9} {s:>7}\n", .{
        "case", "cold_ms", "warm_ms", "text_B", "failed",
    });

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();

    for (cases) |c| {
        _ = arena_state.reset(.retain_capacity);
        const t0 = Io.Timestamp.now(io, .awake);
        const r0 = try repo_query.run_repo_query(&scout, arena_state.allocator(), c.req, true);
        const cold = elapsed_ms(io, t0);

        var warm_sum: f64 = 0;
        var warm_reps: u32 = 0;
        while (warm_reps < reps) : (warm_reps += 1) {
            _ = arena_state.reset(.retain_capacity);
            const tw = Io.Timestamp.now(io, .awake);
            _ = try repo_query.run_repo_query(&scout, arena_state.allocator(), c.req, true);
            warm_sum += elapsed_ms(io, tw);
        }
        const warm = if (reps > 0) warm_sum / @as(f64, @floatFromInt(reps)) else cold;
        try out.print("{s:<26} {d:>9.2} {d:>9.2} {d:>9} {s:>7}\n", .{
            c.name, cold, warm, r0.text.len, if (r0.failed) "FAIL" else "ok",
        });
    }
}
fn bench_sqlite_session(io: Io, gpa: Allocator, out: *std.Io.Writer, path: []const u8) !void {
    const path_z = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(path_z);
    const sql =
        \\SELECT json_extract(data, '$.status') AS st,
        \\       json_extract(data, '$.data.tool') AS tool,
        \\       COUNT(*) AS n
        \\FROM item
        \\WHERE kind = 'tool_call' AND octet_length(data) < 500000
        \\GROUP BY st, tool
        \\ORDER BY n DESC LIMIT 20
    ;
    const sql_failed =
        \\SELECT COUNT(*)
        \\FROM item
        \\WHERE kind = 'tool_call' AND octet_length(data) < 500000
        \\  AND json_extract(data, '$.status') = 'failed'
    ;

    try out.print("\n=== sqlite session ({s}) ===\n", .{path});
    const modes = [_]struct { name: []const u8, pragma: [:0]const u8 }{
        .{ .name = "default_readonly", .pragma = "PRAGMA trusted_schema=OFF; PRAGMA temp_store=MEMORY" },
        .{ .name = "mmap256_cache32m", .pragma = "PRAGMA trusted_schema=OFF; PRAGMA temp_store=MEMORY; PRAGMA query_only=ON; PRAGMA mmap_size=268435456; PRAGMA cache_size=-32768" },
        .{ .name = "mmap1g_cache64m", .pragma = "PRAGMA trusted_schema=OFF; PRAGMA temp_store=MEMORY; PRAGMA query_only=ON; PRAGMA mmap_size=1073741824; PRAGMA cache_size=-65536" },
    };
    for (modes) |m| {
        const t0 = Io.Timestamp.now(io, .awake);
        var db = try sqlite.Db.open_read_only_no_follow(path_z);
        defer db.close();
        try db.exec(m.pragma);
        var st = try db.prepare(sql);
        defer st.finalize();
        var rows: u32 = 0;
        while (try st.step()) rows += 1;
        const ms1 = elapsed_ms(io, t0);

        const t1 = Io.Timestamp.now(io, .awake);
        var st2 = try db.prepare(sql_failed);
        defer st2.finalize();
        var failed_n: i64 = 0;
        if (try st2.step()) failed_n = st2.column_int(0);
        const ms2 = elapsed_ms(io, t1);
        try out.print("{s:<20} group_ms={d:>8.2} (rows={d}) failed_ms={d:>8.2} (n={d})\n", .{
            m.name, ms1, rows, ms2, failed_n,
        });
    }
}

fn bench_sqlite_snapshot(io: Io, gpa: Allocator, out: *std.Io.Writer, label: []const u8, path: []const u8, table: []const u8) !void {
    const path_z = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(path_z);
    try out.print("\n=== sqlite snapshot {s} ({s}) ===\n", .{ label, table });

    // Current snapshot path: open_workspace + ATTACH + CREATE TABLE AS SELECT
    {
        const t0 = Io.Timestamp.now(io, .awake);
        var ws = try sqlite.Db.open_workspace();
        defer ws.close();
        try ws.exec("PRAGMA page_size=4096; PRAGMA max_page_count=16384; PRAGMA trusted_schema=OFF; PRAGMA temp_store=MEMORY");
        var att = try ws.prepare("ATTACH DATABASE ? AS src");
        defer att.finalize();
        try att.bind_text(1, path);
        _ = try att.step();
        const copy_sql = try std.fmt.allocPrintSentinel(gpa, "CREATE TABLE main.\"{s}\" AS SELECT * FROM src.\"{s}\"", .{ table, table }, 0);
        defer gpa.free(copy_sql);
        ws.exec(copy_sql) catch |err| {
            try out.print("snapshot_copy: err={t} ({d:.2} ms)\n", .{ err, elapsed_ms(io, t0) });
            return;
        };
        try ws.exec("DETACH DATABASE src");
        const ms_copy = elapsed_ms(io, t0);

        const t1 = Io.Timestamp.now(io, .awake);
        const q_sql = try std.fmt.allocPrintSentinel(gpa, "SELECT COUNT(*) FROM main.\"{s}\"", .{table}, 0);
        defer gpa.free(q_sql);
        var q = try ws.prepare(q_sql);
        defer q.finalize();
        var n: i64 = 0;
        if (try q.step()) n = q.column_int(0);
        try out.print("snapshot_copy       copy_ms={d:>8.2} query_ms={d:>6.2} rows={d}\n", .{
            ms_copy, elapsed_ms(io, t1), n,
        });
    }

    // Direct read-only with mmap
    {
        const t0 = Io.Timestamp.now(io, .awake);
        var db = try sqlite.Db.open_read_only_no_follow(path_z);
        defer db.close();
        try db.exec("PRAGMA trusted_schema=OFF; PRAGMA temp_store=MEMORY; PRAGMA query_only=ON; PRAGMA mmap_size=268435456; PRAGMA cache_size=-32768");
        const q_sql = try std.fmt.allocPrintSentinel(gpa, "SELECT COUNT(*) FROM \"{s}\"", .{table}, 0);
        defer gpa.free(q_sql);
        var q = try db.prepare(q_sql);
        defer q.finalize();
        var n: i64 = 0;
        if (try q.step()) n = q.column_int(0);
        try out.print("direct_mmap         total_ms={d:>7.2} rows={d}\n", .{ elapsed_ms(io, t0), n });
    }
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const reps: u32 = if (args.len > 1) std.fmt.parseInt(u32, args[1], 10) catch 2 else 2;
    const only_db = args.len > 2 and std.mem.eql(u8, args[2], "--db-only");

    var stdout_buf: [8192]u8 = undefined;
    var stdout_file = Io.File.stdout().writer(io, &stdout_buf);
    const out = &stdout_file.interface;
    defer out.flush() catch {};

    if (!only_db) {
        try run_suite(io, gpa, out, "YMIR REPO", ".", &REPO_CASES, reps);
        if (init.environ_map.get("HOME")) |home| {
            const nvim_dir = try std.fs.path.join(init.arena.allocator(), &.{ home, ".config", "nvim" });
            if (Io.Dir.cwd().access(io, nvim_dir, .{})) |_| {
                try run_suite(io, gpa, out, "NVIM CONFIG", nvim_dir, &NVIM_CASES, reps);
            } else |_| {}
        }
    }

    const db_arg_idx: usize = if (only_db) 3 else 2;
    if (args.len > db_arg_idx) {
        try bench_sqlite_session(io, gpa, out, args[db_arg_idx]);
    }
    if (Io.Dir.cwd().access(io, ".ymir/local/project.db", .{})) |_| {
        try bench_sqlite_snapshot(io, gpa, out, "project.db", ".ymir/local/project.db", "run");
        try bench_sqlite_snapshot(io, gpa, out, "project.db", ".ymir/local/project.db", "mail");
        try bench_sqlite_snapshot(io, gpa, out, "project.db", ".ymir/local/project.db", "event");
    } else |_| {}
    if (init.environ_map.get("HOME")) |home| {
        const ymir_db = try std.fs.path.join(init.arena.allocator(), &.{ home, ".ymir", "ymir.db" });
        if (Io.Dir.cwd().access(io, ymir_db, .{})) |_| {
            try bench_sqlite_snapshot(io, gpa, out, "ymir.db", ymir_db, "usage_ledger");
        } else |_| {}
    }
    return 0;
}
