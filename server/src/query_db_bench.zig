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
const DiskCache = @import("code_ir/disk_cache.zig");
const tree_module = @import("scout/tree.zig");
const TreeFinder = @import("syntax/tree_finder.zig");
const sqlite = @import("store/sqlite.zig");
const dep_graph = @import("scout/dep_graph.zig");
const file_query = @import("scout/file_query.zig");
const codemode = @import("codemode/codemode.zig");
const codemode_helpers = @import("codemode/helpers.zig");
const codemode_catalog = @import("codemode/catalog.zig");
const agent_tools = @import("agent/tools.zig");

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
    code_ir: Store.CodeIrMode,
) !ShadowTotals {
    var dir = try Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true });
    defer dir.close(io);
    var disk: tree_module.DiskTree = .{ .io = io, .root = dir };
    var tf: TreeFinder = .{ .io = io };
    defer tf.deinit();
    var store = Store.init(gpa, "qb".*);
    defer store.deinit();
    store.ast_cache.code_ir_mode = code_ir;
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
    return shadow_totals(io, out, &store, code_ir);
}

/// The CodeIr rows that differ from the extractor rows, and the files the lowering refused.
const ShadowTotals = struct {
    files: u32 = 0,
    diffs: u32 = 0,
    fallbacks: u32 = 0,

    fn add(totals: *ShadowTotals, other: ShadowTotals) void {
        totals.files +|= other.files;
        totals.diffs +|= other.diffs;
        totals.fallbacks +|= other.fallbacks;
    }
};

fn shadow_totals(
    io: Io,
    out: *std.Io.Writer,
    store: *Store,
    code_ir: Store.CodeIrMode,
) !ShadowTotals {
    const final = store.ast_cache.stats(io);
    try out.print("ast_cache: bytes_MiB={d:.1} code_ir={t} shadow_files={d} shadow_diffs={d}" ++
        " fallbacks={d}\n", .{
        @as(f64, @floatFromInt(final.bytes)) / (1024.0 * 1024.0),
        code_ir,
        final.shadow_files,
        final.shadow_diffs,
        final.shadow_fallbacks,
    });
    return .{
        .files = final.shadow_files,
        .diffs = final.shadow_diffs,
        .fallbacks = final.shadow_fallbacks,
    };
}

/// `--code-ir-diff`: exit 0 only when files were compared, no row differs, and the lowering
/// refused no file.
fn code_ir_diff_exit(out: *std.Io.Writer, totals: ShadowTotals) !u8 {
    if (totals.files == 0 or totals.diffs > 0 or totals.fallbacks > 0) {
        try out.print("code-ir-diff: FAIL (shadow_files={d} shadow_diffs={d} fallbacks={d})\n", .{
            totals.files,
            totals.diffs,
            totals.fallbacks,
        });
        return 1;
    }
    try out.print("code-ir-diff: ok (shadow_files={d} shadow_diffs=0 fallbacks=0)\n", .{
        totals.files,
    });
    return 0;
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

const OrmCase = struct {
    name: []const u8,
    script: []const u8,
};

const ORM_CASES = [_]OrmCase{
    .{
        .name = "r3_t1_dirs_summary",
        .script =
        \\local f = files{path="server/src"}
        \\local kb = function(r) return r.bytes // 1024 end
        \\return {
        \\  top = f:agg("dir", {files="count", lines="sum(lines)", bytes="sum(bytes)"}, "-lines"):take(10):extend{kb=kb}:select{"dir","files","lines","kb"},
        \\  summary = f:agg(nil, {files="count", zig="count_if(name:ends_with('.zig'))", tests="count_if(name:ends_with('_test.zig'))", bytes="sum(bytes)", newest="max(mtime)"}):extend{kb=kb}:select{"files","zig","tests","kb","newest"}
        \\}
        ,
    },
    .{
        .name = "r3_t2_ymui_ranking",
        .script =
        \\local defs = symbols{kind="defs", path="ui/ymui", glob="!*_test.zig"}:where{kind="fn"}
        \\return {
        \\  top = symbols{kind="calls", path="ui"}:where{test_block=false}
        \\    :semi_join(defs, "leaf", "name")
        \\    :agg("leaf", {calls="count", files="count_distinct(path)", spellings="collect_distinct(resolved_callee)"}, "-calls"):take(15)
        \\    :left_join(defs:agg("name", {def_path="first(path)"}), "leaf", "name"),
        \\  unused = defs:where{enclosing=""}:anti_join(symbols{kind="refs", path="ui"}:where{kind={ne="definition"}}, "name"):count()
        \\}
        ,
    },
    .{
        .name = "r3_t3_grep_overlap",
        .script =
        \\local cm, sys = "server/src/prompts/codemode.zig", "server/src/prompts/system.zig"
        \\local needles = {"Collection", "lazy", "where", "agg", "join", "edit", "read", "grep", "symbols", "plan", "workflow", "check"}
        \\return {
        \\  terms = grep{path={cm, sys}, pattern=needles, regex=false, icase=true, extract=true}
        \\    :where_any{{path=sys}, {line={ge=482}}}
        \\    :extend{t=function(r) return r.match:lower() end, cm_line=function(r) return r.path == cm and r.line or nil end, sys_line=function(r) return r.path == sys and r.line or nil end}
        \\    :agg("t", {total="count", cm="count_if(path=='server/src/prompts/codemode.zig')", sys="count_if(path=='server/src/prompts/system.zig')", cm_lines="collect_distinct(cm_line)", sys_lines="collect_distinct(sys_line)"}, "-total")
        \\    :where(function(r) return r.cm >= 2 or (r.cm >= 1 and r.sys >= 1) end)
        \\}
        ,
    },
    .{
        .name = "r3_t4_md_virtual_tbl",
        .script =
        \\local g = grep{path="docs/lessons/decisions", glob="*.md", pattern=[=r[^## (?<date>\d{4}-\d{2}-\d{2})\s+(?<title>.+)]=r], extract=true}
        \\return {
        \\  recent = g:sort_by("-date"):take(10):select{"date","title","path"},
        \\  by_month = g:agg({mo=function(r) return r.date:sub(1,7) end}, {n="count"}, "-mo")
        \\}
        ,
    },
    .{
        .name = "r3_t6_dossier_opus",
        .script =
        \\local md = files{path="docs", glob="*.md"}
        \\return {
        \\  list = md:where{dir="docs/architecture"}:extend{rank=1}
        \\    :concat(md:where{dir="docs/lessons/decisions", mtime={within="7d"}}:extend{rank=2})
        \\    :concat(md:where{mtime={within="30d"}, lines={ge=50}}:extend{rank=3})
        \\    :sort_by{"rank","-mtime"}:uniq("path"):take(20):select{"rank","path","lines","mtime"}
        \\}
        ,
    },
    .{
        .name = "r3_t6_dossier_sonnet",
        .script =
        \\local md = files{path="docs", glob="*.md"}
        \\local p1 = md:where{path={prefix="docs/architecture/"}}:extend{pri=1}
        \\local p2 = md:where{dir="docs/lessons/decisions", mtime={within="7d"}}:extend{pri=2}
        \\local p3 = md:where{mtime={within="30d"}, lines={ge=50}}:anti_join(p1:concat(p2), "path"):extend{pri=3}
        \\return p1:concat(p2):concat(p3):sort_by{"pri","-mtime"}:take(20):select{"path","pri","mtime"}
        ,
    },
    .{
        .name = "s0426_t1_ymui_full",
        .script =
        \\local defs = symbols{kind="defs", path="ui/ymui", glob="!*_test.zig"}:where{kind="fn"}
        \\local calls = symbols{kind="calls", glob="!*_test.zig"}:where{test_block=false}
        \\local imports = symbols{kind="imports", glob="!*_test.zig"}
        \\local def_info = defs:agg("name", {def_count="count", def_paths="collect_distinct(path)", def_enclosing="collect_distinct(enclosing)"})
        \\local top_ymui_resolved = calls:where{resolved_callee={icontains="ymui"}}:agg("resolved_callee", {
        \\  calls="count",
        \\  files="count_distinct(path)",
        \\  ext_calls="count_if(!path:starts_with('ui/ymui/'))",
        \\  int_calls="count_if(path:starts_with('ui/ymui/'))",
        \\  leaf="first(leaf)"
        \\}, "-calls"):take(30):left_join(def_info, "leaf", "name")
        \\local top_leaf_all = calls:semi_join(defs, "leaf", "name"):agg({"resolved_callee","leaf"}, {
        \\  calls="count",
        \\  files="count_distinct(path)",
        \\  ext_calls="count_if(!path:starts_with('ui/ymui/'))",
        \\  int_calls="count_if(path:starts_with('ui/ymui/'))"
        \\}, "-calls"):take(30):left_join(def_info, "leaf", "name")
        \\local ymui_imp = imports:where_any{{target={icontains="ymui"}}, {resolved_path={prefix="ui/ymui/"}}}:agg("target", {n="count", aliases="collect_distinct(alias)", resolved="collect_distinct(resolved_path)"}, "-n"):take(20)
        \\return {
        \\  defs_total = defs:count(),
        \\  unique_def_names = def_info:count(),
        \\  top_ymui_resolved = top_ymui_resolved,
        \\  top_leaf_all = top_leaf_all,
        \\  ymui_imports_n = #ymui_imp
        \\}
        ,
    },
    .{
        .name = "s0426_t1_exact_collect",
        .script =
        \\local defs = symbols{kind="defs", path="ui/ymui", glob="!*_test.zig"}:where{kind="fn"}
        \\local calls = symbols{kind="calls", glob="!*_test.zig"}:where{test_block=false}
        \\local imports = symbols{kind="imports", glob="!*_test.zig"}
        \\local def_info = defs:agg("name", {def_count="count", def_paths="collect_distinct(path)", def_enclosing="collect_distinct(enclosing)"})
        \\local top_leaf_all = calls:semi_join(defs, "leaf", "name"):agg("leaf", {
        \\  calls="count",
        \\  files="count_distinct(path)",
        \\  ext_calls="count_if(!path:starts_with('ui/ymui/'))",
        \\  int_calls="count_if(path:starts_with('ui/ymui/'))",
        \\  spellings="collect_distinct(resolved_callee)"
        \\}, "-calls"):take(10):left_join(def_info, "leaf", "name")
        \\local ymui_imp = imports:where_any{{target={icontains="ymui"}}, {resolved_path={prefix="ui/ymui/"}}}:agg("target", {n="count", aliases="collect_distinct(alias)"}, "-n"):take(20)
        \\return { top_n = #top_leaf_all, ymui_imp_n = #ymui_imp }
        ,
    },
    .{
        .name = "s089e_t3_match_push",
        .script =
        \\local defs = symbols{kind="defs", path="ui/ymui", glob="!*_test.zig"}:where{kind="fn"}
        \\local calls = symbols{kind="calls", path=".", glob="!*_test.zig"}:where{test_block=false}
        \\local defs_by_name = defs:agg("name", {def_count="count", def_path="first(path)"})
        \\local ns_calls = calls:where{resolved_callee={match=[=r[^(ymui\.|titan\.|levi\.|ui/ymui/)]=r]}}
        \\  :agg({"resolved_callee","leaf"}, {calls="count", files="count_distinct(path)"}, "-calls")
        \\  :take(30):left_join(defs_by_name, "leaf", "name")
        \\local ctx_calls = calls:where{path={prefix="ui/"}, resolved_callee={match=[=r[^(ctx|cx|tree)\.|^ui/ymui/]=r]}}
        \\  :semi_join(defs, "leaf", "name")
        \\  :agg({"resolved_callee","leaf"}, {calls="count", files="count_distinct(path)"}, "-calls")
        \\  :take(25):left_join(defs_by_name, "leaf", "name")
        \\return { ns_n = #ns_calls, ctx_n = #ctx_calls }
        ,
    },
    .{
        .name = "s089e_t1_exact",
        .script =
        \\local defs = symbols{kind="defs", path="ui/ymui", glob="!*_test.zig"}:where{kind="fn"}
        \\local calls = symbols{kind="calls", path=".", glob="!*_test.zig"}:where{test_block=false}
        \\local imps = symbols{kind="imports", path=".", glob="!*_test.zig"}
        \\local ymui_imps = imps:where_any{
        \\  {resolved_path={prefix="ui/ymui/"}},
        \\  {target={icontains="ymui"}},
        \\  {target={one_of={"levi","titan"}}},
        \\}:agg({"target","alias","resolved_path"}, {n="count"}, "-n"):take(30)
        \\local defs_by_name = defs:agg("name", {def_count="count", def_path="first(path)", enclosing="first(enclosing)", line="first(line)"})
        \\local by_resolved = calls:semi_join(defs, "leaf", "name")
        \\  :agg({"resolved_callee","leaf"}, {
        \\    calls="count",
        \\    files="count_distinct(path)",
        \\    ext_calls="count_if(!path:starts_with('ui/ymui/'))",
        \\    int_calls="count_if(path:starts_with('ui/ymui/'))",
        \\  }, "-calls")
        \\  :take(60)
        \\  :left_join(defs_by_name, "leaf", "name")
        \\local ymui_prefix = calls:where_any{
        \\  {resolved_callee={prefix="ymui."}},
        \\  {resolved_callee={prefix="levi."}},
        \\  {resolved_callee={prefix="titan."}},
        \\  {resolved_callee={contains="ymui."}},
        \\}:agg({"resolved_callee","leaf"}, {
        \\  calls="count",
        \\  files="count_distinct(path)",
        \\  ext_calls="count_if(!path:starts_with('ui/ymui/'))",
        \\  int_calls="count_if(path:starts_with('ui/ymui/'))",
        \\}, "-calls"):take(40)
        \\  :left_join(defs_by_name, "leaf", "name")
        \\return {
        \\  def_count = defs:count(),
        \\  ymui_imps_n = #ymui_imps,
        \\  by_resolved_n = #by_resolved,
        \\  ymui_prefix_n = #ymui_prefix,
        \\}
        ,
    },
};

const EmptyCatalog = struct {
    const TOOLS = [_]codemode_catalog.Tool{
        .{ .name = "grep", .description = "search files", .schema_json = "{}", .effect = .read },
    };
    const VTABLE: codemode_catalog.Catalog.VTable = .{
        .list = list,
        .start = start,
        .wait = wait_fn,
    };
    fn list(_: *anyopaque) []const codemode_catalog.Tool {
        return &TOOLS;
    }
    fn start(
        _: *anyopaque,
        _: []const u8,
        _: []const u8,
        _: codemode_catalog.StartOptions,
        _: *const std.atomic.Value(bool),
    ) codemode_catalog.StartError!codemode_catalog.CallId {
        return @fromBackingInt(@intCast(1));
    }
    fn wait_fn(_: *anyopaque, _: codemode_catalog.CallId, _: Allocator) error{OutOfMemory}!codemode_catalog.Result {
        return .{ .text = "unavailable", .failed = true };
    }
    fn catalog() codemode_catalog.Catalog {
        const S = struct {
            var dummy: u8 = 0;
        };
        return .{ .context = @ptrCast(&S.dummy), .vtable = &VTABLE };
    }
};
/// Returns the CodeIr rows that differ from the extractor rows (`.shadow`).
fn bench_orm_scripts(
    io: Io,
    gpa: Allocator,
    out: *std.Io.Writer,
    reps: u32,
    code_ir: Store.CodeIrMode,
    cache_path: ?[]const u8,
) !ShadowTotals {
    var dir = try Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    var disk: tree_module.DiskTree = .{ .io = io, .root = dir };
    var tf: TreeFinder = .{ .io = io };
    defer tf.deinit();
    var store = Store.init(gpa, "ob".*);
    defer store.deinit();
    store.ast_cache.code_ir_mode = code_ir;
    const disk_cache = if (cache_path) |path| try open_bench_cache(io, gpa, out, path) else null;
    defer if (disk_cache) |cache| cache.close();
    store.disk_cache = disk_cache;
    defer store.disk_cache = null;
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
        .session = "bench-orm",
        .bounds = .{
            .parses_max = 4096,
            .file_bytes_max = 2 * 1024 * 1024,
            .source_bytes_max = 64 * 1024 * 1024,
        },
    };

    const Coord = struct {
        io: Io,
        dir: Io.Dir,
        scout: *Scout,
        calls: usize = 0,
        /// Per-call wall time and request head of the last run, for the breakdown lines.
        call_ms: [CALLS_MAX]f64 = @splat(0),
        call_req: [CALLS_MAX][REQ_HEAD_BYTES]u8 = undefined,
        call_req_len: [CALLS_MAX]u8 = @splat(0),
        const CALLS_MAX = 16;
        const REQ_HEAD_BYTES = 110;
        fn write_cell_json(w: *std.Io.Writer, cell: file_query.CellValue) Allocator.Error!void {
            switch (cell) {
                .null => w.writeAll("null") catch return error.OutOfMemory,
                .string => |s| w.print("{f}", .{std.json.fmt(s, .{})}) catch return error.OutOfMemory,
                .int => |i| w.print("{d}", .{i}) catch return error.OutOfMemory,
                .float => |f| if (std.math.isFinite(f))
                    w.print("{d}", .{f}) catch return error.OutOfMemory
                else
                    w.writeAll("null") catch return error.OutOfMemory,
                .boolean => |b| w.writeAll(if (b) "true" else "false") catch return error.OutOfMemory,
                .list => |items| {
                    w.writeByte('[') catch return error.OutOfMemory;
                    for (items, 0..) |it, i| {
                        if (i > 0) w.writeByte(',') catch return error.OutOfMemory;
                        try write_cell_json(w, it);
                    }
                    w.writeByte(']') catch return error.OutOfMemory;
                },
            }
        }
        fn call(
            ctx: *anyopaque,
            arena: Allocator,
            _: codemode_helpers.Helper,
            args_json: []const u8,
            stop: *const std.atomic.Value(bool),
            deadline_ms: ?i64,
        ) Allocator.Error!codemode_catalog.Result {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const slot = self.calls;
            self.calls += 1;
            const t_call = Io.Timestamp.now(self.io, .awake);
            defer if (slot < CALLS_MAX) {
                self.call_ms[slot] = elapsed_ms(self.io, t_call);
                const head_len = @min(args_json.len, REQ_HEAD_BYTES);
                @memcpy(self.call_req[slot][0..head_len], args_json[0..head_len]);
                self.call_req_len[slot] = @intCast(head_len);
            };
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch null;
            if (parsed) |pv| if (pv == .object) {
                if (pv.object.get("from")) |fv| if (fv == .string and
                    (std.mem.eql(u8, fv.string, "imports") or std.mem.eql(u8, fv.string, "callers")))
                {
                    var ir_source = try repo_query.CodeIrSource.init(self.scout, arena);
                    defer if (ir_source) |*source| source.deinit();
                    const ir = if (ir_source) |*source| source.source() else null;
                    const gres = try dep_graph.execute_json_ir(
                        self.io,
                        arena,
                        self.dir,
                        null,
                        pv,
                        .{},
                        null,
                        ir,
                    );
                    if (gres.failed) return .{ .text = gres.text, .details_json = "", .failed = true };
                    var out_json: std.Io.Writer.Allocating = .init(arena);
                    const w = &out_json.writer;
                    w.print("{{\"text\":{f},\"rows\":[", .{std.json.fmt(gres.text, .{})}) catch return error.OutOfMemory;
                    for (gres.rows, 0..) |row, ri| {
                        if (ri > 0) w.writeByte(',') catch return error.OutOfMemory;
                        w.writeByte('{') catch return error.OutOfMemory;
                        var it = row.iterator();
                        var fi: usize = 0;
                        while (it.next()) |en| : (fi += 1) {
                            if (fi > 0) w.writeByte(',') catch return error.OutOfMemory;
                            w.print("{f}:", .{std.json.fmt(en.key_ptr.*, .{})}) catch return error.OutOfMemory;
                            try write_cell_json(w, en.value_ptr.*);
                        }
                        w.writeByte('}') catch return error.OutOfMemory;
                    }
                    w.print("],\"count\":{d},\"total\":{d},\"more\":{s}}}", .{
                        gres.rows.len,
                        gres.total,
                        if (gres.truncated) "true" else "false",
                    }) catch return error.OutOfMemory;
                    return .{ .text = gres.text, .details_json = out_json.written(), .failed = false };
                };
            };
            const res = try repo_query.run_repo_query_with_options(self.scout, arena, args_json, true, .{
                .stop = stop,
                .deadline_ms = deadline_ms,
            });
            return .{ .text = res.text, .details_json = res.details_json, .failed = res.failed };
        }
    };

    var coord: Coord = .{ .io = io, .dir = dir, .scout = &scout };
    var stop: std.atomic.Value(bool) = .init(false);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();

    try out.print("\n=== ORM E2E STRESS SUITE (ReleaseFast, real ymir repo) ===\n", .{});
    try out.print("{s:<24} {s:>9} {s:>9} {s:>7} {s:>8} {s:>7}\n", .{
        "case", "cold_ms", "warm_ms", "calls", "text_B", "status",
    });

    for (ORM_CASES) |c| {
        _ = arena_state.reset(.retain_capacity);
        coord.calls = 0;
        const t0 = Io.Timestamp.now(io, .awake);
        const r0 = try codemode.run(gpa, arena_state.allocator(), EmptyCatalog.catalog(), c.script, .{
            .stop = &stop,
            .io = io,
            .root = real_root,
            .coordination = .{ .context = &coord, .call = Coord.call },
        });
        const cold = elapsed_ms(io, t0);
        const cold_calls = coord.calls;

        var warm_sum: f64 = 0;
        var warm_reps: u32 = 0;
        var failed = r0.failed;
        // `r0.text` lives in `arena_state`, which the timed runs below reset.
        const partial = std.mem.find(u8, r0.text, "partial scan:") != null or
            std.mem.find(u8, r0.text, "truncated input:") != null;
        const text_len = r0.text.len;
        var diag_buffer: [600]u8 = undefined;
        const diag_len = @min(r0.text.len, diag_buffer.len);
        @memcpy(diag_buffer[0..diag_len], r0.text[0..diag_len]);
        while (warm_reps < reps) : (warm_reps += 1) {
            _ = arena_state.reset(.retain_capacity);
            coord.calls = 0;
            const tw = Io.Timestamp.now(io, .awake);
            const rw = try codemode.run(gpa, arena_state.allocator(), EmptyCatalog.catalog(), c.script, .{
                .stop = &stop,
                .io = io,
                .root = real_root,
                .coordination = .{ .context = &coord, .call = Coord.call },
            });
            if (rw.failed) failed = true;
            warm_sum += elapsed_ms(io, tw);
        }
        const warm = if (reps > 0) warm_sum / @as(f64, @floatFromInt(reps)) else cold;
        try out.print("{s:<24} {d:>9.2} {d:>9.2} {d:>7} {d:>8} {s:>7}\n", .{
            c.name,
            cold,
            warm,
            cold_calls,
            text_len,
            if (failed) "FAIL" else if (partial) "PARTIAL" else "ok",
        });
        for (0..@min(coord.calls, Coord.CALLS_MAX)) |ci| {
            const head = coord.call_req[ci][0..coord.call_req_len[ci]];
            try out.print("    call {d}: {d:>9.2} ms  {s}\n", .{ ci, coord.call_ms[ci], head });
        }
        const cs = store.ast_cache.stats(io);
        try out.print("    ast_cache: entries={d} stamp_entries={d} bytes_MiB={d}" ++
            " rotations={d}\n", .{
            cs.entries, cs.stamp_entries, cs.bytes / (1024 * 1024), cs.rotations,
        });
        if (code_ir != .off) {
            try out.print("    code_ir={t}: shadow_files={d} shadow_diffs={d}" ++
                " fallbacks={d}\n", .{
                code_ir,
                cs.shadow_files,
                cs.shadow_diffs,
                cs.shadow_fallbacks,
            });
        }
        if (r0.failed or partial) {
            const clip = diag_buffer[0..diag_len];
            try out.print("  DIAG: {s}\n", .{clip});
        }
    }
    if (disk_cache) |cache| {
        cache.flush();
        const cs = store.ast_cache.stats(io);
        const ds = cache.stats();
        try out.print("code_ir_cache: parses={d} disk_hits={d} written={d} dropped={d}" ++
            " records={d} cache_MiB={d:.1}\n", .{
            cs.code_ir_lowerings,
            cs.code_ir_disk_hits,
            ds.written,
            ds.dropped,
            ds.records,
            bytes_mib(ds.file_bytes),
        });
    }
    return shadow_totals(io, out, &store, code_ir);
}

fn bytes_mib(bytes: u64) f64 {
    return @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0);
}

/// Opens the `--code-ir-cache=<path>` file and prints the open and index time.
fn open_bench_cache(
    io: Io,
    gpa: Allocator,
    out: *std.Io.Writer,
    path: []const u8,
) !*DiskCache {
    const dir_path = std.fs.path.dirname(path) orelse ".";
    const name = std.fs.path.basename(path);
    const start = Io.Timestamp.now(io, .awake);
    const cache = try DiskCache.open(gpa, io, Io.Dir.cwd(), dir_path, .{
        .name = name,
    });
    const open_ms = elapsed_ms(io, start);
    const ds = cache.stats();
    try out.print("code_ir_cache: open_index_ms={d:.2} mode={t} records={d} cache_MiB={d:.1}" ++
        " torn_bytes={d}\n", .{
        open_ms,
        ds.mode,
        ds.records,
        bytes_mib(ds.file_bytes),
        ds.torn_bytes,
    });
    return cache;
}
/// Returns the CodeIr rows that differ from the parsed rows (`.shadow`).
fn bench_dep_graph_into(
    io: Io,
    gpa: Allocator,
    out: *std.Io.Writer,
    reps: u32,
    code_ir: Store.CodeIrMode,
    cache_path: ?[]const u8,
) !ShadowTotals {
    try out.print("\n=== DEP_GRAPH INTO= ({d} reps, best-of-N, code_ir={t}) ===\n", .{
        reps,
        code_ir,
    });
    var root = try Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    defer root.close(io);
    var disk: tree_module.DiskTree = .{ .io = io, .root = root };
    var tree_finder: TreeFinder = .{ .io = io };
    defer tree_finder.deinit();
    var store = Store.init(gpa, "oi".*);
    defer store.deinit();
    store.ast_cache.code_ir_mode = code_ir;
    const disk_cache = if (cache_path) |path| try open_bench_cache(io, gpa, out, path) else null;
    defer if (disk_cache) |cache| cache.close();
    store.disk_cache = disk_cache;
    defer store.disk_cache = null;
    const real_root = try root.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(real_root);
    store.root = real_root;
    var tree = disk.tree();
    tree.checkout = real_root;
    var scout: Scout = .{
        .io = io,
        .tree = tree,
        .finder = tree_finder.finder(),
        .store = &store,
        .session = "bench-into",
        .bounds = .{
            .parses_max = 4096,
            .file_bytes_max = 2 * 1024 * 1024,
            .source_bytes_max = 64 * 1024 * 1024,
        },
    };
    const IntoCase = struct { into: []const u8, kind: dep_graph.IntoKind };
    const cases = [_]IntoCase{
        .{ .into = "ui/ymui", .kind = .refs },
        .{ .into = "ui/ymui", .kind = .calls },
        .{ .into = "server/src/codemode", .kind = .refs },
        .{ .into = "server/src/codemode", .kind = .callers },
    };
    const runs: u32 = @max(reps, 1);
    for (cases) |case| {
        var best_ms: f64 = std.math.floatMax(f64);
        var total: usize = 0;
        var files: usize = 0;
        for (0..runs) |_| {
            var arena_state: std.heap.ArenaAllocator = .init(gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const start = Io.Timestamp.now(io, .awake);
            var ir_source = try repo_query.CodeIrSource.init(&scout, arena);
            defer if (ir_source) |*source| source.deinit();
            const res = try dep_graph.execute(io, arena, root, .{
                .table = .callers,
                .path = ".",
                .into = case.into,
                .into_kind = case.kind,
                .ir = if (ir_source) |*source| source.source() else null,
            }, .{});
            best_ms = @min(best_ms, elapsed_ms(io, start));
            if (res.failed) {
                try out.print("  FAIL into={s} kind={t}\n", .{ case.into, case.kind });
                return error.BenchFailed;
            }
            total = res.total;
            files = res.files_scanned;
        }
        try out.print(
            "  into={s:<22} kind={t:<7} best_ms={d:>8.1} rows={d:<7} files={d}\n",
            .{ case.into, case.kind, best_ms, total, files },
        );
    }
    try bench_into_names(io, gpa, out, root, &scout, runs);
    return shadow_totals(io, out, &store, code_ir);
}

/// The uses of the names that one folder defines, grouped in the engine: cold with an empty
/// `IntoCache`, warm with the cache of the cold run. A folder with no code gives no row.
fn bench_into_names(
    io: Io,
    gpa: Allocator,
    out: *std.Io.Writer,
    root: Io.Dir,
    scout: *Scout,
    runs: u32,
) !void {
    var names_arena: std.heap.ArenaAllocator = .init(gpa);
    defer names_arena.deinit();
    const names_json = try defined_names_json(names_arena.allocator(), scout, "server/src/scout");
    const agg_json = ",\"group\":\"name\",\"agg\":{\"uses\":\"count\"," ++
        "\"files\":\"count_distinct(path)\"},\"limit\":65536}";
    for ([_][]const u8{ "server/src/scout", "docs/lessons" }) |into| {
        const request = try names_arena.allocator().print(
            "{{\"from\":\"refs\",\"path\":\".\",\"into\":\"{s}\"," ++
                "\"where\":{{\"name\":{{\"one_of\":{s}}}}}{s}",
            .{ into, names_json, agg_json },
        );
        var cold_ms: f64 = std.math.floatMax(f64);
        var warm_ms: f64 = std.math.floatMax(f64);
        var groups: usize = 0;
        for (0..runs) |_| {
            var cache: dep_graph.IntoCache = .init(gpa);
            defer cache.deinit();
            for ([_]*f64{ &cold_ms, &warm_ms }) |best_ms| {
                var arena_state: std.heap.ArenaAllocator = .init(gpa);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                const json = try std.json.parseFromSliceLeaky(std.json.Value, arena, request, .{});
                const start = Io.Timestamp.now(io, .awake);
                var ir_source = try repo_query.CodeIrSource.init(scout, arena);
                defer if (ir_source) |*source| source.deinit();
                const res = try dep_graph.execute_json_ir(
                    io,
                    arena,
                    root,
                    scout.tree,
                    json,
                    .{},
                    &cache,
                    if (ir_source) |*source| source.source() else null,
                );
                best_ms.* = @min(best_ms.*, elapsed_ms(io, start));
                if (res.failed) {
                    try out.print("  FAIL into={s} names+agg\n", .{into});
                    return error.BenchFailed;
                }
                groups = res.total;
            }
        }
        try out.print(
            "  into={s:<22} names+agg    cold_ms={d:>8.1} warm_ms={d:>8.2} groups={d}\n",
            .{ into, cold_ms, warm_ms, groups },
        );
    }
}

/// The names of the definitions in `path`, as a JSON list.
fn defined_names_json(arena: Allocator, scout: *Scout, path: []const u8) ![]const u8 {
    const request = try arena.print(
        "{{\"from\":\"symbols\",\"path\":\"{s}\",\"_rows_limit\":65536}}",
        .{path},
    );
    const res = try repo_query.run_repo_query(scout, arena, request, true);
    if (res.failed) {
        std.debug.print("names of {s}: {s}\n", .{ path, res.text });
        return error.BenchFailed;
    }
    const Defs = struct { rows: []const struct { name: []const u8 } };
    const defs = try std.json.parseFromSliceLeaky(Defs, arena, res.details_json, .{
        .ignore_unknown_fields = true,
    });
    var names: std.array_hash_map.String(void) = .empty;
    for (defs.rows) |def| try names.put(arena, def.name, {});
    return std.json.Stringify.valueAlloc(arena, names.keys(), .{});
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    // `--code-ir=off|shadow|on` picks where the scans read their rows; `--code-ir-diff` is
    // `shadow` that fails when a CodeIr row differs or a file is not lowered. The other
    // arguments keep their places: reps, mode, sqlite db path.
    var code_ir_flag: ?Store.CodeIrMode = null;
    var code_ir_diff = false;
    var code_ir_cache: ?[]const u8 = null;
    var positional_buffer: [8][]const u8 = undefined;
    var positional: std.ArrayList([]const u8) = .initBuffer(&positional_buffer);
    for (args[@min(args.len, 1)..]) |arg| {
        if (std.mem.eql(u8, arg, "--code-ir-diff")) {
            code_ir_diff = true;
        } else if (std.mem.startsWith(u8, arg, "--code-ir-cache=")) {
            code_ir_cache = arg["--code-ir-cache=".len..];
        } else if (std.mem.startsWith(u8, arg, "--code-ir=")) {
            code_ir_flag = std.meta.stringToEnum(Store.CodeIrMode, arg["--code-ir=".len..]) orelse {
                std.debug.print("unknown --code-ir value: {s} (off, shadow, on)\n", .{arg});
                return 2;
            };
        } else {
            positional.appendBounded(arg) catch {
                std.debug.print("too many arguments (max {d})\n", .{positional_buffer.len});
                return 2;
            };
        }
    }
    // `--code-ir-diff` compares the two paths: only `shadow` runs both.
    if (code_ir_diff and code_ir_flag != null and code_ir_flag.? != .shadow) {
        std.debug.print("--code-ir-diff needs --code-ir=shadow (got {t})\n", .{code_ir_flag.?});
        return 2;
    }
    const code_ir: Store.CodeIrMode = if (code_ir_diff) .shadow else code_ir_flag orelse .off;
    const words = positional.items;
    const reps: u32 = if (words.len > 0) std.fmt.parseInt(u32, words[0], 10) catch 2 else 2;
    const BenchMode = enum { all, db_only, orm_only, into_only };
    const mode_map = std.StaticStringMap(BenchMode).initComptime(.{
        .{ "--db-only", .db_only },
        .{ "--orm-only", .orm_only },
        .{ "--into-only", .into_only },
    });
    const mode: BenchMode = if (words.len > 1) mode_map.get(words[1]) orelse .all else .all;
    const only_db = mode == .db_only;

    var stdout_buf: [8192]u8 = undefined;
    var stdout_file = Io.File.stdout().writer(io, &stdout_buf);
    const out = &stdout_file.interface;
    defer out.flush() catch {};

    switch (mode) {
        .orm_only => {
            const totals = try bench_orm_scripts(io, gpa, out, reps, code_ir, code_ir_cache);
            if (code_ir_diff) return code_ir_diff_exit(out, totals);
            return 0;
        },
        .into_only => {
            const totals = try bench_dep_graph_into(io, gpa, out, reps, code_ir, code_ir_cache);
            if (code_ir_diff) return code_ir_diff_exit(out, totals);
            return 0;
        },
        .all, .db_only => {},
    }

    if (!only_db) {
        var totals = try bench_orm_scripts(io, gpa, out, reps, code_ir, code_ir_cache);
        totals.add(try run_suite(io, gpa, out, "YMIR REPO", ".", &REPO_CASES, reps, code_ir));
        if (init.environ_map.get("HOME")) |home| {
            const nvim_dir = try std.fs.path.join(init.arena.allocator(), &.{ home, ".config", "nvim" });
            if (Io.Dir.cwd().access(io, nvim_dir, .{})) |_| {
                const nvim = try run_suite(
                    io,
                    gpa,
                    out,
                    "NVIM CONFIG",
                    nvim_dir,
                    &NVIM_CASES,
                    reps,
                    code_ir,
                );
                totals.add(nvim);
            } else |_| {}
        }
        if (code_ir_diff) {
            const code = try code_ir_diff_exit(out, totals);
            if (code != 0) return code;
        }
    }
    const db_arg_index: usize = if (only_db) 2 else 1;
    if (words.len > db_arg_index) {
        try bench_sqlite_session(io, gpa, out, words[db_arg_index]);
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
