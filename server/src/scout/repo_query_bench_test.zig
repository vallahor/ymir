const std = @import("std");
const Allocator = std.mem.Allocator;
const JsonValue = std.json.Value;
const repo_query = @import("repo_query.zig");
const run_repo_query = repo_query.run_repo_query;
const run_repo_query_with_options = repo_query.run_repo_query_with_options;
const Searcher = @import("../search/backends.zig");
const context_budget = @import("../codemode/context_budget.zig");
const Scout = @import("tool.zig").Scout;
const Store = @import("store.zig");
const tree_module = @import("tree.zig");
const TreeFinder = @import("../syntax/tree_finder.zig");
const metric = @import("../metric.zig");

const SPILL_THRESHOLD_BYTES: usize = 16 * 1024;
const MAX_READ_BYTES: usize = 2 * 1024 * 1024;
const REPO_PARSES_MAX: u32 = 2048;

const BenchMetric = struct {
    pattern: []const u8,
    scope: []const u8,
    latency_ms: f64,
    query_calls: usize,
    legacy_calls: usize,
    query_text_bytes: usize,
    query_json_bytes: usize,
    legacy_bytes: usize,
    row_count: usize,
    total_rows: usize,
    partial: bool,
    qid: []const u8,
    files_scanned: usize,
    spill_avoided: bool,
};

const OutcomeStats = struct {
    row_count: usize = 0,
    total_rows: usize = 0,
    partial: bool = false,
    qid: []const u8 = "",
    files_scanned: usize = 0,
};

const LegacyBaseline = struct {
    matched_files: usize = 0,
    matched_lines: usize = 0,
    grep_bytes: usize = 0,
    read_bytes: usize = 0,

    fn total_bytes(self: LegacyBaseline) usize {
        return self.grep_bytes + self.read_bytes;
    }

    fn legacy_calls(self: LegacyBaseline) usize {
        return 1 + self.matched_files;
    }
};

const LineFilter = enum {
    has_quote,
    has_icon_ident,
    has_tui_ident,
    has_fence,
    has_pair_sep,
};

fn line_matches(line: []const u8, filter: LineFilter) bool {
    return switch (filter) {
        .has_quote => std.mem.findScalar(u8, line, '"') != null,
        .has_icon_ident => std.mem.find(u8, line, "IconButton") != null or
            std.mem.find(u8, line, "IconSize") != null,
        .has_tui_ident => std.mem.find(u8, line, "init") != null or
            std.mem.find(u8, line, "deinit") != null,
        .has_fence => std.mem.find(u8, line, "```") != null,
        .has_pair_sep => std.mem.findScalar(u8, line, '=') != null or
            std.mem.findScalar(u8, line, ':') != null,
    };
}

fn extension_allowed(path: []const u8, exts: []const []const u8) bool {
    if (exts.len == 0) return true;
    for (exts) |ext| {
        if (std.mem.endsWith(u8, path, ext)) return true;
    }
    return false;
}

fn measure_legacy_dir(
    arena: Allocator,
    root: std.Io.Dir,
    sub_path: []const u8,
    exts: []const []const u8,
    filter: LineFilter,
) !LegacyBaseline {
    var base: LegacyBaseline = .{};
    var target = try root.openDir(std.testing.io, sub_path, .{ .iterate = true });
    defer target.close(std.testing.io);

    var walker = try target.walk(arena);
    defer walker.deinit(std.testing.io);

    while (try walker.next(std.testing.io)) |entry| {
        if (entry.kind != .file) continue;
        if (!extension_allowed(entry.path, exts)) continue;
        const data = target.readFileAlloc(
            std.testing.io,
            entry.path,
            arena,
            .limited(MAX_READ_BYTES),
        ) catch continue;

        var file_hits: usize = 0;
        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |line| {
            if (line_matches(line, filter)) {
                file_hits += 1;
                base.matched_lines += 1;
                // Legacy grep format: "<sub_path>/<entry.path>:<line>:<text>\n"
                base.grep_bytes += sub_path.len + 1 + entry.path.len + 8 + line.len + 1;
            }
        }
        if (file_hits > 0) {
            base.matched_files += 1;
            base.read_bytes += data.len;
        }
    }
    return base;
}

fn measure_legacy_file(
    arena: Allocator,
    root: std.Io.Dir,
    sub_path: []const u8,
    filter: LineFilter,
) !LegacyBaseline {
    var base: LegacyBaseline = .{};
    const data = try root.readFileAlloc(
        std.testing.io,
        sub_path,
        arena,
        .limited(MAX_READ_BYTES),
    );
    var file_hits: usize = 0;
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |line| {
        if (line_matches(line, filter)) {
            file_hits += 1;
            base.matched_lines += 1;
            base.grep_bytes += sub_path.len + 8 + line.len + 1;
        }
    }
    if (file_hits > 0) {
        base.matched_files = 1;
        base.read_bytes = data.len;
    }
    return base;
}

fn pct_reduction(query_val: usize, legacy_val: usize) f64 {
    if (legacy_val == 0 or query_val >= legacy_val) return 0.0;
    const saved: f64 = @floatFromInt(legacy_val - query_val);
    const total: f64 = @floatFromInt(legacy_val);
    return (saved / total) * 100.0;
}

fn elapsed_ms(start: std.Io.Timestamp) f64 {
    const dur = start.durationTo(std.Io.Timestamp.now(std.testing.io, .awake));
    const ns: f64 = @floatFromInt(dur.toNanoseconds());
    return ns / 1_000_000.0;
}

fn parse_single_stats(obj: std.json.ObjectMap) OutcomeStats {
    var st: OutcomeStats = .{};
    if (obj.get("count")) |v| {
        if (v == .integer and v.integer >= 0) st.row_count = @intCast(v.integer);
    }
    if (obj.get("total")) |v| {
        if (v == .integer and v.integer >= 0) st.total_rows = @intCast(v.integer);
    }
    if (obj.get("partial")) |v| {
        if (v == .bool) st.partial = v.bool;
    }
    if (obj.get("qid")) |v| {
        if (v == .string) st.qid = v.string;
    }
    if (obj.get("files_scanned")) |v| {
        if (v == .integer and v.integer >= 0) st.files_scanned = @intCast(v.integer);
    }
    return st;
}

fn parse_outcome_stats(arena: Allocator, details_json: []const u8) !OutcomeStats {
    const val = try std.json.parseFromSliceLeaky(JsonValue, arena, details_json, .{});
    try std.testing.expect(val == .object);
    if (val.object.get("queries")) |qarr| {
        try std.testing.expect(qarr == .array);
        var combined: OutcomeStats = .{};
        for (qarr.array.items) |item| {
            try std.testing.expect(item == .object);
            const sub = parse_single_stats(item.object);
            combined.row_count += sub.row_count;
            combined.total_rows += sub.total_rows;
            combined.partial = combined.partial or sub.partial;
            if (combined.qid.len == 0 and sub.qid.len > 0) combined.qid = sub.qid;
            combined.files_scanned = @max(combined.files_scanned, sub.files_scanned);
        }
        return combined;
    }
    return parse_single_stats(val.object);
}

fn subquery_count(arena: Allocator, details_json: []const u8, id: []const u8) !usize {
    const val = try std.json.parseFromSliceLeaky(JsonValue, arena, details_json, .{});
    try std.testing.expect(val == .object);
    const qarr = val.object.get("queries") orelse return error.MissingQueries;
    try std.testing.expect(qarr == .array);
    for (qarr.array.items) |item| {
        try std.testing.expect(item == .object);
        const item_id = item.object.get("id") orelse continue;
        if (item_id == .string and std.mem.eql(u8, item_id.string, id)) {
            return parse_single_stats(item.object).row_count;
        }
    }
    return error.MissingSubquery;
}

fn emit_metric(m: BenchMetric) !void {
    const call_red = pct_reduction(m.query_calls, m.legacy_calls);
    const byte_red = pct_reduction(m.query_text_bytes, m.legacy_bytes);
    try metric.line(
        "[repo_query bench] {s} | {s} | latency={d:.2}ms | calls={d} vs {d} (-{d:.1}%) | " ++
            "bytes={d} vs {d} (-{d:.1}%) | json={d}B | spill_avoided={} | " ++
            "rows={d}/{d} | files={d} | partial={} | qid={s}",
        .{
            m.scope,
            m.pattern,
            m.latency_ms,
            m.query_calls,
            m.legacy_calls,
            call_red,
            m.query_text_bytes,
            m.legacy_bytes,
            byte_red,
            m.query_json_bytes,
            m.spill_avoided,
            m.row_count,
            m.total_rows,
            m.files_scanned,
            m.partial,
            m.qid,
        },
    );
}

const SyntheticFixture = struct {
    tmp: std.testing.TmpDir,
    root_path: []const u8,
    disk: tree_module.DiskTree,
    tf: TreeFinder,
    store: Store,
    scout: Scout,

    fn init(arena: Allocator) !*SyntheticFixture {
        const self = try arena.create(SyntheticFixture);
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.root_path = try self.tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);

        // Pattern 1 + 2 synthetic UI tree: IconButton/IconSize defs + 10 screen callers.
        try write_file(self.tmp.dir, "ui/ymui/IconButton.zig",
            \\const std = @import("std");
            \\const IconSize = @import("IconSize.zig").IconSize;
            \\
            \\pub const IconButton = struct {
            \\    pub const DEFAULT_SIDE: f32 = 28.0;
            \\    pub const LABEL = "icon-button";
            \\
            \\    pub fn button(ctx: anytype, id: []const u8, size: IconSize) bool {
            \\        _ = ctx;
            \\        _ = id;
            \\        _ = size;
            \\        return false;
            \\    }
            \\
            \\    pub fn side_of(size: IconSize) f32 {
            \\        return switch (size) {
            \\            .compact => 22.0,
            \\            .default => DEFAULT_SIDE,
            \\            .large => 36.0,
            \\        };
            \\    }
            \\};
        );
        try write_file(self.tmp.dir, "ui/ymui/IconSize.zig",
            \\pub const IconSize = enum {
            \\    compact,
            \\    default,
            \\    large,
            \\
            \\    pub fn label(self: IconSize) []const u8 {
            \\        return switch (self) {
            \\            .compact => "compact-icon",
            \\            .default => "default-icon",
            \\            .large => "large-icon",
            \\        };
            \\    }
            \\};
        );

        var idx: usize = 0;
        while (idx < 10) : (idx += 1) {
            const path = try arena.print("ui/app/Screen{d}.zig", .{idx});
            var buf: std.Io.Writer.Allocating = .init(arena);
            const w = &buf.writer;
            try w.print(
                \\const std = @import("std");
                \\const IconButton = @import("../ymui/IconButton.zig").IconButton;
                \\const IconSize = @import("../ymui/IconSize.zig").IconSize;
                \\
                \\pub const SCREEN_TITLE_{d} = "Screen {d} Workspace";
                \\pub const SCREEN_HINT_{d} = "Press enter to open panel {d}";
                \\
                \\pub fn render_screen_{d}(ctx: anytype) void {{
                \\    const side = IconButton.side_of(IconSize.default);
                \\    _ = side;
                \\    if (IconButton.button(ctx, "refresh-{d}", IconSize.compact)) {{
                \\        const msg = "Refreshed screen {d}";
                \\        _ = msg;
                \\    }}
                \\
            , .{ idx, idx, idx, idx, idx, idx, idx });
            // Add realistic non-string layout boilerplate so raw file reads are much larger.
            var j: usize = 0;
            while (j < 24) : (j += 1) {
                try w.print(
                    "    const pad_{d}: u32 = ({d} * 4) + {d}; _ = pad_{d};\n",
                    .{ j, j, idx, j },
                );
            }
            try w.writeAll("}\n");
            try write_file(self.tmp.dir, path, buf.written());
        }

        // Pattern 3 synthetic docs tree: 6 markdown guides with fenced code blocks and prose.
        idx = 0;
        while (idx < 6) : (idx += 1) {
            const path = try arena.print("docs/guide_{d}.md", .{idx});
            var buf: std.Io.Writer.Allocating = .init(arena);
            const w = &buf.writer;
            try w.print(
                \\# Guide {d}
                \\
                \\This document describes subsystem {d} invariants, architecture boundaries,
                \\wire message contracts, and operational troubleshooting steps for operators.
                \\
                \\## Setup {d}
                \\
                \\```zig
                \\pub fn init_subsystem_{d}() void {{}}
                \\```
                \\
                \\## Example Config {d}
                \\
                \\```json
                \\{{"subsystem": "s{d}", "enabled": true}}
                \\```
                \\
            , .{ idx, idx, idx, idx, idx, idx });
            var p: usize = 0;
            while (p < 18) : (p += 1) {
                try w.print(
                    "Paragraph {d}.{d}: detailed prose explaining design constraints, " ++
                        "latency budgets, memory ownership, and verification steps.\n\n",
                    .{ idx, p },
                );
            }
            try write_file(self.tmp.dir, path, buf.written());
        }

        // Pattern 4 synthetic structured config files: ZON, YAML, JSON.
        try write_file(self.tmp.dir, "docs/architecture/primitives.zon",
            \\.{
            \\    .primitives = .{
            \\        .{
            \\            .id = "repo_query",
            \\            .group = .server_core,
            \\            .name = "Repository query backend",
            \\            .review = .policy,
            \\        },
            \\        .{
            \\            .id = "ymui_kit",
            \\            .group = .ui_shared,
            \\            .name = "YMUI widget kit",
            \\            .review = .none,
            \\        },
            \\    },
            \\    .invariants = .{
            \\        .{
            \\            .id = "zig_only_tooling",
            \\            .summary = "All tooling is native Zig.",
            \\        },
            \\    },
            \\}
        );
        try write_file(self.tmp.dir, "config/app.yaml",
            \\server:
            \\  host: 127.0.0.1
            \\  port: 8080
            \\  tls: false
            \\query:
            \\  default_limit: 64
            \\  max_limit: 256
        );
        try write_file(self.tmp.dir, "config/app.json",
            \\{
            \\  "server": { "host": "127.0.0.1", "port": 9090, "tls": true },
            \\  "query": { "default_limit": 64, "max_limit": 256 }
            \\}
        );

        self.disk = .{ .io = std.testing.io, .root = self.tmp.dir };
        self.tf = .{ .io = std.testing.io };
        self.store = Store.init(std.testing.allocator, "bq".*);
        self.store.root = self.root_path;
        var t = self.disk.tree();
        t.checkout = self.root_path;
        self.scout = .{
            .io = std.testing.io,
            .tree = t,
            .finder = self.tf.finder(),
            .store = &self.store,
            .session = "bench-synth",
        };
        return self;
    }

    fn deinit(self: *SyntheticFixture) void {
        self.store.deinit();
        self.tf.deinit();
        self.tmp.cleanup();
    }

    fn write_file(dir: std.Io.Dir, sub_path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(sub_path)) |parent| {
            try dir.createDirPath(std.testing.io, parent);
        }
        try dir.writeFile(std.testing.io, .{ .sub_path = sub_path, .data = data });
    }
};

const RepoFixture = struct {
    root_dir: std.Io.Dir,
    root_path: []const u8,
    disk: tree_module.DiskTree,
    tf: TreeFinder,
    store: Store,
    scout: Scout,

    fn open(arena: Allocator) !?*RepoFixture {
        const candidates = [_][]const u8{ ".", "..", "../.." };
        for (candidates) |cand| {
            var dir = std.Io.Dir.cwd().openDir(
                std.testing.io,
                cand,
                .{ .iterate = true },
            ) catch continue;
            const has_ui = dir.access(std.testing.io, "ui", .{}) != error.FileNotFound;
            const has_prim = dir.access(
                std.testing.io,
                "docs/architecture/primitives.zon",
                .{},
            ) != error.FileNotFound;
            if (!has_ui or !has_prim) {
                dir.close(std.testing.io);
                continue;
            }
            errdefer dir.close(std.testing.io);
            const self = try arena.create(RepoFixture);
            self.root_dir = dir;
            self.root_path = try dir.realPathFileAlloc(std.testing.io, ".", arena);
            self.disk = .{ .io = std.testing.io, .root = self.root_dir };
            self.tf = .{ .io = std.testing.io };
            self.store = Store.init(std.testing.allocator, "rq".*);
            self.store.root = self.root_path;
            var t = self.disk.tree();
            t.checkout = self.root_path;
            self.scout = .{
                .io = std.testing.io,
                .tree = t,
                .finder = self.tf.finder(),
                .store = &self.store,
                .session = "bench-repo",
                .bounds = .{
                    .parses_max = REPO_PARSES_MAX,
                    .file_bytes_max = MAX_READ_BYTES,
                    .source_bytes_max = 32 * 1024 * 1024,
                },
            };
            return self;
        }
        return null;
    }

    fn deinit(self: *RepoFixture) void {
        self.store.deinit();
        self.tf.deinit();
        self.root_dir.close(std.testing.io);
    }
};

test "repo_query bench: synthetic pattern 1 - literal strings in ui/" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try SyntheticFixture.init(arena);
    defer fx.deinit();

    const legacy = try measure_legacy_dir(
        arena,
        fx.tmp.dir,
        "ui",
        &.{".zig"},
        .has_quote,
    );

    const req =
        \\{"from":"strings","path":"ui","select":["path","line","value","enclosing"],"limit":64}
    ;
    const t0 = std.Io.Timestamp.now(std.testing.io, .awake);
    const r = try run_repo_query(&fx.scout, arena, req, true);
    const ms = elapsed_ms(t0);

    try std.testing.expect(!r.failed);
    try std.testing.expect(std.math.isFinite(ms) and ms >= 0.0);
    const st = try parse_outcome_stats(arena, r.details_json);
    try std.testing.expect(st.row_count > 0);
    try std.testing.expect(st.total_rows >= 30);
    try std.testing.expect(st.qid.len > 0);
    try std.testing.expect(legacy.matched_files >= 10);
    try std.testing.expect(r.text.len < legacy.total_bytes());

    try emit_metric(.{
        .pattern = "P1:strings(ui/)",
        .scope = "synthetic",
        .latency_ms = ms,
        .query_calls = 1,
        .legacy_calls = legacy.legacy_calls(),
        .query_text_bytes = r.text.len,
        .query_json_bytes = r.details_json.len,
        .legacy_bytes = legacy.total_bytes(),
        .row_count = st.row_count,
        .total_rows = st.total_rows,
        .partial = st.partial,
        .qid = st.qid,
        .files_scanned = st.files_scanned,
        .spill_avoided = legacy.total_bytes() > SPILL_THRESHOLD_BYTES and
            r.text.len <= SPILL_THRESHOLD_BYTES,
    });
}

test "repo_query bench: synthetic pattern 2 - IconButton/IconSize defs + calls batch" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try SyntheticFixture.init(arena);
    defer fx.deinit();

    const legacy = try measure_legacy_dir(
        arena,
        fx.tmp.dir,
        "ui",
        &.{".zig"},
        .has_icon_ident,
    );
    // Legacy needs 2 greps (defs + calls) plus reading every matching file.
    const legacy_calls = 2 + legacy.matched_files;

    const req =
        \\{
        \\  "path": "ui",
        \\  "queries": [
        \\    {
        \\      "id": "defs",
        \\      "from": "symbols",
        \\      "where": {"name": {"in": ["IconButton", "IconSize"]}},
        \\      "select": ["path", "line", "name", "kind"]
        \\    },
        \\    {
        \\      "id": "calls",
        \\      "from": "calls",
        \\      "where": {
        \\        "callee": {"any": [{"contains": "IconButton"}, {"contains": "IconSize"}]}
        \\      },
        \\      "select": ["path", "line", "callee", "enclosing"],
        \\      "limit": 64
        \\    }
        \\  ]
        \\}
    ;
    const t0 = std.Io.Timestamp.now(std.testing.io, .awake);
    const r = try run_repo_query(&fx.scout, arena, req, true);
    const ms = elapsed_ms(t0);

    try std.testing.expect(!r.failed);
    try std.testing.expect(std.math.isFinite(ms) and ms >= 0.0);
    const st = try parse_outcome_stats(arena, r.details_json);
    try std.testing.expect(st.row_count >= 22);
    try std.testing.expect(st.qid.len > 0);
    try std.testing.expect(std.mem.find(u8, r.details_json, "IconButton") != null);
    try std.testing.expect(std.mem.find(u8, r.details_json, "IconSize") != null);
    try std.testing.expect(r.text.len < legacy.total_bytes());

    try emit_metric(.{
        .pattern = "P2:defs+calls(IconButton,IconSize)",
        .scope = "synthetic",
        .latency_ms = ms,
        .query_calls = 1,
        .legacy_calls = legacy_calls,
        .query_text_bytes = r.text.len,
        .query_json_bytes = r.details_json.len,
        .legacy_bytes = legacy.total_bytes(),
        .row_count = st.row_count,
        .total_rows = st.total_rows,
        .partial = st.partial,
        .qid = st.qid,
        .files_scanned = st.files_scanned,
        .spill_avoided = legacy.total_bytes() > SPILL_THRESHOLD_BYTES and
            r.text.len <= SPILL_THRESHOLD_BYTES,
    });
}

test "repo_query bench: synthetic pattern 3 - markdown code_blocks in docs/" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try SyntheticFixture.init(arena);
    defer fx.deinit();

    const legacy = try measure_legacy_dir(
        arena,
        fx.tmp.dir,
        "docs",
        &.{".md"},
        .has_fence,
    );

    const req =
        \\{"from":"code_blocks","path":"docs","select":["path","line","lang","heading"],"limit":64}
    ;
    const t0 = std.Io.Timestamp.now(std.testing.io, .awake);
    const r = try run_repo_query(&fx.scout, arena, req, true);
    const ms = elapsed_ms(t0);

    try std.testing.expect(!r.failed);
    try std.testing.expect(std.math.isFinite(ms) and ms >= 0.0);
    const st = try parse_outcome_stats(arena, r.details_json);
    try std.testing.expectEqual(@as(usize, 12), st.total_rows);
    try std.testing.expect(st.qid.len > 0);
    try std.testing.expect(r.text.len < legacy.total_bytes());

    try emit_metric(.{
        .pattern = "P3:code_blocks(docs/)",
        .scope = "synthetic",
        .latency_ms = ms,
        .query_calls = 1,
        .legacy_calls = legacy.legacy_calls(),
        .query_text_bytes = r.text.len,
        .query_json_bytes = r.details_json.len,
        .legacy_bytes = legacy.total_bytes(),
        .row_count = st.row_count,
        .total_rows = st.total_rows,
        .partial = st.partial,
        .qid = st.qid,
        .files_scanned = st.files_scanned,
        .spill_avoided = legacy.total_bytes() > SPILL_THRESHOLD_BYTES and
            r.text.len <= SPILL_THRESHOLD_BYTES,
    });
}

test "repo_query bench: synthetic pattern 4 - YAML/JSON/ZON pairs" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try SyntheticFixture.init(arena);
    defer fx.deinit();

    const legacy_cfg = try measure_legacy_dir(
        arena,
        fx.tmp.dir,
        "config",
        &.{ ".yaml", ".json" },
        .has_pair_sep,
    );
    const legacy_zon = try measure_legacy_file(
        arena,
        fx.tmp.dir,
        "docs/architecture/primitives.zon",
        .has_pair_sep,
    );
    const legacy_bytes = legacy_cfg.total_bytes() + legacy_zon.total_bytes();
    const legacy_calls = 1 + legacy_cfg.matched_files + legacy_zon.matched_files;

    const req =
        \\{
        \\  "from": "pairs",
        \\  "paths": ["config", "docs/architecture/primitives.zon"],
        \\  "select": ["path", "line", "key_path", "value", "kind"],
        \\  "limit": 64
        \\}
    ;
    const t0 = std.Io.Timestamp.now(std.testing.io, .awake);
    const r = try run_repo_query(&fx.scout, arena, req, true);
    const ms = elapsed_ms(t0);

    try std.testing.expect(!r.failed);
    try std.testing.expect(std.math.isFinite(ms) and ms >= 0.0);
    const st = try parse_outcome_stats(arena, r.details_json);
    try std.testing.expect(st.total_rows >= 10);
    try std.testing.expect(st.qid.len > 0);
    try std.testing.expect(std.mem.find(u8, r.details_json, "repo_query") != null);
    try std.testing.expect(std.mem.find(u8, r.details_json, "8080") != null);
    try std.testing.expect(std.mem.find(u8, r.details_json, "9090") != null);

    try emit_metric(.{
        .pattern = "P4:pairs(config+primitives.zon)",
        .scope = "synthetic",
        .latency_ms = ms,
        .query_calls = 1,
        .legacy_calls = legacy_calls,
        .query_text_bytes = r.text.len,
        .query_json_bytes = r.details_json.len,
        .legacy_bytes = legacy_bytes,
        .row_count = st.row_count,
        .total_rows = st.total_rows,
        .partial = st.partial,
        .qid = st.qid,
        .files_scanned = st.files_scanned,
        .spill_avoided = legacy_bytes > SPILL_THRESHOLD_BYTES and
            r.text.len <= SPILL_THRESHOLD_BYTES,
    });
}

test "repo_query bench: real repo patterns 1-4 impact measurement" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const maybe_repo = try RepoFixture.open(arena);
    const repo = maybe_repo orelse return;
    defer repo.deinit();

    // Pattern 1: Literal strings in ui/tui/
    {
        const legacy = try measure_legacy_dir(
            arena,
            repo.root_dir,
            "ui/tui",
            &.{".zig"},
            .has_quote,
        );
        const req =
            \\{
            \\  "from": "strings",
            \\  "path": "ui/tui",
            \\  "select": ["path", "line", "value", "enclosing"],
            \\  "limit": 64
            \\}
        ;
        const t0 = std.Io.Timestamp.now(std.testing.io, .awake);
        const r = try run_repo_query(&repo.scout, arena, req, true);
        const ms = elapsed_ms(t0);

        try std.testing.expect(!r.failed);
        try std.testing.expect(std.math.isFinite(ms) and ms >= 0.0);
        const st = try parse_outcome_stats(arena, r.details_json);
        try std.testing.expect(!st.partial);
        try std.testing.expect(st.row_count > 0);
        try std.testing.expect(st.qid.len > 0);
        try std.testing.expect(r.text.len < legacy.total_bytes());

        try emit_metric(.{
            .pattern = "P1:strings(ui/tui/)",
            .scope = "repo",
            .latency_ms = ms,
            .query_calls = 1,
            .legacy_calls = legacy.legacy_calls(),
            .query_text_bytes = r.text.len,
            .query_json_bytes = r.details_json.len,
            .legacy_bytes = legacy.total_bytes(),
            .row_count = st.row_count,
            .total_rows = st.total_rows,
            .partial = st.partial,
            .qid = st.qid,
            .files_scanned = st.files_scanned,
            .spill_avoided = legacy.total_bytes() > SPILL_THRESHOLD_BYTES and
                r.text.len <= SPILL_THRESHOLD_BYTES,
        });
    }

    // Pattern 2: Defs + calls for init / deinit in ui/tui/
    {
        const legacy = try measure_legacy_dir(
            arena,
            repo.root_dir,
            "ui/tui",
            &.{".zig"},
            .has_tui_ident,
        );
        const legacy_calls = 2 + legacy.matched_files;
        const req =
            \\{
            \\  "path": "ui/tui",
            \\  "queries": [
            \\    {
            \\      "id": "defs",
            \\      "from": "symbols",
            \\      "where": {"name": {"in": ["init", "deinit"]}},
            \\      "select": ["path", "line", "name", "kind"]
            \\    },
            \\    {
            \\      "id": "calls",
            \\      "from": "calls",
            \\      "where": {
            \\        "callee": {"any": [{"contains": "init"}, {"contains": "deinit"}]}
            \\      },
            \\      "select": ["path", "line", "callee", "enclosing"],
            \\      "limit": 64
            \\    }
            \\  ]
            \\}
        ;
        const t0 = std.Io.Timestamp.now(std.testing.io, .awake);
        const r = try run_repo_query(&repo.scout, arena, req, true);
        const ms = elapsed_ms(t0);

        try std.testing.expect(!r.failed);
        try std.testing.expect(std.math.isFinite(ms) and ms >= 0.0);
        const st = try parse_outcome_stats(arena, r.details_json);
        try std.testing.expect(!st.partial);
        try std.testing.expect(st.row_count > 0);
        try std.testing.expect(try subquery_count(arena, r.details_json, "defs") > 0);
        try std.testing.expect(try subquery_count(arena, r.details_json, "calls") > 0);
        try std.testing.expect(std.mem.find(u8, r.details_json, "init") != null);
        try std.testing.expect(std.mem.find(u8, r.details_json, "deinit") != null);
        try std.testing.expect(st.qid.len > 0);
        try std.testing.expect(r.text.len < legacy.total_bytes());

        try emit_metric(.{
            .pattern = "P2:defs+calls(init,deinit)",
            .scope = "repo",
            .latency_ms = ms,
            .query_calls = 1,
            .legacy_calls = legacy_calls,
            .query_text_bytes = r.text.len,
            .query_json_bytes = r.details_json.len,
            .legacy_bytes = legacy.total_bytes(),
            .row_count = st.row_count,
            .total_rows = st.total_rows,
            .partial = st.partial,
            .qid = st.qid,
            .files_scanned = st.files_scanned,
            .spill_avoided = legacy.total_bytes() > SPILL_THRESHOLD_BYTES and
                r.text.len <= SPILL_THRESHOLD_BYTES,
        });
    }

    // Pattern 3: Markdown code_blocks in docs/
    {
        const legacy = try measure_legacy_dir(
            arena,
            repo.root_dir,
            "docs",
            &.{".md"},
            .has_fence,
        );
        const req =
            \\{
            \\  "from": "code_blocks",
            \\  "path": "docs",
            \\  "select": ["path", "line", "lang", "heading"],
            \\  "limit": 64
            \\}
        ;
        const t0 = std.Io.Timestamp.now(std.testing.io, .awake);
        const r = try run_repo_query(&repo.scout, arena, req, true);
        const ms = elapsed_ms(t0);

        try std.testing.expect(!r.failed);
        try std.testing.expect(std.math.isFinite(ms) and ms >= 0.0);
        const st = try parse_outcome_stats(arena, r.details_json);
        try std.testing.expect(!st.partial);
        try std.testing.expect(st.row_count > 0);
        try std.testing.expect(st.qid.len > 0);
        try std.testing.expect(r.text.len < legacy.total_bytes());

        try emit_metric(.{
            .pattern = "P3:code_blocks(docs/)",
            .scope = "repo",
            .latency_ms = ms,
            .query_calls = 1,
            .legacy_calls = legacy.legacy_calls(),
            .query_text_bytes = r.text.len,
            .query_json_bytes = r.details_json.len,
            .legacy_bytes = legacy.total_bytes(),
            .row_count = st.row_count,
            .total_rows = st.total_rows,
            .partial = st.partial,
            .qid = st.qid,
            .files_scanned = st.files_scanned,
            .spill_avoided = legacy.total_bytes() > SPILL_THRESHOLD_BYTES and
                r.text.len <= SPILL_THRESHOLD_BYTES,
        });
    }

    // Pattern 4: ZON pairs in docs/architecture/primitives.zon
    {
        const legacy = try measure_legacy_file(
            arena,
            repo.root_dir,
            "docs/architecture/primitives.zon",
            .has_pair_sep,
        );
        const req =
            \\{
            \\  "from": "pairs",
            \\  "path": "docs/architecture/primitives.zon",
            \\  "where": {"key": "id"},
            \\  "select": ["path", "line", "key_path", "value", "kind"],
            \\  "limit": 64
            \\}
        ;
        const t0 = std.Io.Timestamp.now(std.testing.io, .awake);
        const r = try run_repo_query(&repo.scout, arena, req, true);
        const ms = elapsed_ms(t0);

        try std.testing.expect(!r.failed);
        try std.testing.expect(std.math.isFinite(ms) and ms >= 0.0);
        const st = try parse_outcome_stats(arena, r.details_json);
        try std.testing.expect(st.row_count > 0);
        try std.testing.expect(st.qid.len > 0);
        try std.testing.expect(r.text.len < legacy.total_bytes());

        try emit_metric(.{
            .pattern = "P4:pairs(primitives.zon)",
            .scope = "repo",
            .latency_ms = ms,
            .query_calls = 1,
            .legacy_calls = legacy.legacy_calls(),
            .query_text_bytes = r.text.len,
            .query_json_bytes = r.details_json.len,
            .legacy_bytes = legacy.total_bytes(),
            .row_count = st.row_count,
            .total_rows = st.total_rows,
            .partial = st.partial,
            .qid = st.qid,
            .files_scanned = st.files_scanned,
            .spill_avoided = legacy.total_bytes() > SPILL_THRESHOLD_BYTES and
                r.text.len <= SPILL_THRESHOLD_BYTES,
        });
    }
}

test "repo_query bench: TOON savings, ContextBudget, error recovery, fff vs walk" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try SyntheticFixture.init(arena);
    defer fx.deinit();

    // 1. TOON 4.4 / fx2 vs JSON byte savings across symbols and files.
    const toon_sym = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"symbols\",\"path\":\"ui\",\"limit\":64}",
        true,
    );
    try std.testing.expect(!toon_sym.failed);
    try std.testing.expect(toon_sym.text.len < toon_sym.details_json.len);
    const sym_save_pct: f64 = 100.0 * (1.0 -
        @as(f64, @floatFromInt(toon_sym.text.len)) /
            @as(f64, @floatFromInt(toon_sym.details_json.len)));
    std.debug.print(
        "[repo_query bench] TOON vs JSON (symbols) | text={d}B vs json={d}B (-{d:.1}%)\n",
        .{ toon_sym.text.len, toon_sym.details_json.len, sym_save_pct },
    );

    const toon_files = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"files\",\"select\":[\"path\",\"lang\",\"bytes\",\"frecency\"],\"limit\":64}",
        true,
    );
    try std.testing.expect(!toon_files.failed);
    try std.testing.expect(toon_files.text.len < toon_files.details_json.len);
    const file_save_pct: f64 = 100.0 * (1.0 -
        @as(f64, @floatFromInt(toon_files.text.len)) /
            @as(f64, @floatFromInt(toon_files.details_json.len)));
    std.debug.print(
        "[repo_query bench] TOON vs JSON (files)   | text={d}B vs json={d}B (-{d:.1}%)\n",
        .{ toon_files.text.len, toon_files.details_json.len, file_save_pct },
    );

    // 2. ContextBudget scaling (compact 64K vs huge 1M).
    const compact_len: usize = blk: {
        const g = context_budget.WindowGuard.enter(32_768);
        defer g.exit();
        const q = "{\"from\":\"symbols\",\"path\":\"ui\"}";
        const r = try run_repo_query(&fx.scout, arena, q, true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(r.text.len <= 8 * 1024);
        break :blk r.text.len;
    };
    const huge_len: usize = blk: {
        const g = context_budget.WindowGuard.enter(1_048_576);
        defer g.exit();
        const q = "{\"from\":\"symbols\",\"path\":\"ui\"}";
        const r = try run_repo_query(&fx.scout, arena, q, true);
        try std.testing.expect(!r.failed);
        break :blk r.text.len;
    };
    try std.testing.expect(huge_len >= compact_len);
    std.debug.print(
        "[repo_query bench] ContextBudget scaling  | compact={d}B vs huge={d}B\n",
        .{ compact_len, huge_len },
    );

    // 3. Error-as-prompt recovery coverage.
    const err_reqs = [_][]const u8{
        "{bad",
        "{}",
        "{\"from\":\"symbls\"}",
        "{\"from\":\"symbols\",\"format\":\"tabl\"}",
        "{\"from\":\"symbols\",\"where\":{\"name\":{\"containz\":\"Icon\"}}}",
        "{\"from\":\"symbols\",\"group\":\"kind\",\"agg\":{\"n\":{\"cont\":\"*\"}}}",
        "{\"from\":\"ast\",\"path\":\"ui\"}",
    };
    var recovered: usize = 0;
    for (err_reqs) |req| {
        const r = try run_repo_query(&fx.scout, arena, req, true);
        if (r.failed and std.mem.find(u8, r.text, "Error:") != null and
            std.mem.find(u8, r.text, "Next step: ") != null)
        {
            recovered += 1;
        }
    }
    try std.testing.expectEqual(err_reqs.len, recovered);
    std.debug.print(
        "[repo_query bench] Error-as-prompt        | {d}/{d} (100.0%)\n",
        .{ recovered, err_reqs.len },
    );

    // 4. fff vs walk speedup on real repo when YMIR_FFF_LIB is present.
    const lib_path = std.testing.environ.getAlloc(arena, "YMIR_FFF_LIB") catch null;
    if (lib_path) |lp| {
        if (try RepoFixture.open(arena)) |repo| {
            defer repo.deinit();
            const req_files =
                "{\"from\":\"files\",\"path\":\"server/src\",\"glob\":\"*.zig\"," ++
                "\"select\":[\"path\",\"bytes\",\"frecency\"],\"limit\":50}";
            const req_sym =
                "{\"from\":\"symbols\",\"path\":\"server/src\"," ++
                "\"where\":{\"name\":\"run_repo_query\"}}";

            // Baseline: native walk BEFORE opening/registering fff Searcher.
            const t_walk = std.Io.Timestamp.now(std.testing.io, .awake);
            const r_walk = try run_repo_query(&repo.scout, arena, req_files, true);
            const walk_ms = elapsed_ms(t_walk);
            try std.testing.expect(!r_walk.failed);

            const t_sw = std.Io.Timestamp.now(std.testing.io, .awake);
            const r_sw = try run_repo_query(&repo.scout, arena, req_sym, true);
            const sw_ms = elapsed_ms(t_sw);
            try std.testing.expect(!r_sw.failed);

            // Now open and warm libfff_c 0.11.0 Searcher (production keeps it warm across turns).
            var searcher: Searcher = .init(std.testing.allocator, std.testing.io, repo.root_path);
            defer searcher.deinit();
            try searcher.configure(.{
                .order = .fff,
                .rg = "",
                .fff = .{ .override = lp },
            });
            const fff_opts: repo_query.RunOptions = .{ .searcher = &searcher };
            const warm_req =
                "{\"from\":\"files\",\"path\":\"server/src\"," ++
                "\"select\":[\"path\",\"bytes\",\"frecency\"],\"limit\":20}";
            _ = try run_repo_query_with_options(&repo.scout, arena, warm_req, true, fff_opts);

            const t_fff = std.Io.Timestamp.now(std.testing.io, .awake);
            const r_fff = try run_repo_query_with_options(
                &repo.scout,
                arena,
                req_files,
                true,
                fff_opts,
            );
            const fff_ms = elapsed_ms(t_fff);
            try std.testing.expect(!r_fff.failed);

            const t_sf = std.Io.Timestamp.now(std.testing.io, .awake);
            const r_sf = try run_repo_query_with_options(
                &repo.scout,
                arena,
                req_sym,
                true,
                fff_opts,
            );
            const sf_ms = elapsed_ms(t_sf);
            try std.testing.expect(!r_sf.failed);
            try std.testing.expect(std.mem.find(u8, r_sf.details_json, "run_repo_query") != null);

            const files_speedup = if (fff_ms > 0.001) walk_ms / fff_ms else 0.0;
            const sym_speedup = if (sf_ms > 0.001) sw_ms / sf_ms else 0.0;
            std.debug.print(
                "[repo_query bench] fff vs walk (files)    | " ++
                    "fff={d:.2}ms vs walk={d:.2}ms ({d:.1}x)\n",
                .{ fff_ms, walk_ms, files_speedup },
            );
            std.debug.print(
                "[repo_query bench] fff vs walk (symbols)  | " ++
                    "fff={d:.2}ms vs walk={d:.2}ms ({d:.1}x)\n",
                .{ sf_ms, sw_ms, sym_speedup },
            );
        }
    }
}

test "repo_query bench: 6-query ymui batch profile" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const maybe_repo = try RepoFixture.open(arena);
    const repo = maybe_repo orelse return;
    defer repo.deinit();
    repo.scout.bounds.file_bytes_max = 1024 * 1024;
    repo.scout.bounds.source_bytes_max = 64 * 1024 * 1024;

    const q1 =
        \\{"id":"q1","from":"imports","glob":"*.zig,!*_test.zig","where":{"target":{"contains":"ymui"}},"group":["target","alias"],"agg":{"n":"count","files":"count_distinct(path)"},"order":"-n","limit":30}
    ;
    const q2 =
        \\{"id":"q2","from":"imports","glob":"*.zig,!*_test.zig","where":{"path":{"prefix":"ui/"}},"group":["target"],"agg":{"n":"count"},"order":"-n","limit":20}
    ;
    const q3 =
        \\{"id":"q3","from":"calls","glob":"*.zig,!*_test.zig","where":{"test_block":false,
        \\"resolved_callee":{"prefix":"ymui."}},"group":"resolved_callee","agg":{"calls":"count",
        \\"files":"count_distinct(path)","ext_calls":"count_if(!path:starts_with('ui/ymui/'))"},
        \\"order":"-calls","limit":35}
    ;
    const q4 =
        \\{"id":"q4","from":"calls","glob":"*.zig,!*_test.zig","where":{"test_block":false,
        \\"resolved_callee":{"contains":"ymui"}},"group":"resolved_callee","agg":{"calls":"count",
        \\"files":"count_distinct(path)"},"order":"-calls","limit":25}
    ;
    const q5 =
        \\{"id":"q5","from":"calls","path":"ui","glob":"*.zig,!*_test.zig",
        \\"where":{"test_block":false,"resolved_callee":{"not_prefix":"std."}},
        \\"group":"resolved_callee","agg":{"calls":"count","files":"count_distinct(path)"},
        \\"order":"-calls","limit":35}
    ;
    const q6 =
        \\{"id":"q6","from":"files","path":"ui/ymui","glob":"*.zig,!*_test.zig","select":["path","lines"],"order":"-lines","limit":15}
    ;
    const batch_req = "{\"queries\":[" ++ q1 ++ "," ++ q2 ++ "," ++ q3 ++ "," ++ q4 ++ "," ++ q5 ++ "," ++ q6 ++ "]}";

    // One worker in Debug needs 20 s and more for this tree. At the default bound of 25 s a busy
    // machine cuts the serial scan, and a cut scan has fewer groups than the whole one.
    const parse_ms_max = 10 * std.time.ms_per_min;
    const whole: repo_query.RunOptions = .{ .parse_ms_max = parse_ms_max };

    // Cold batch (empty AstCache)
    const t_cold = std.Io.Timestamp.now(std.testing.io, .awake);
    const r_cold = try run_repo_query_with_options(&repo.scout, arena, batch_req, true, whole);
    const cold_ms = elapsed_ms(t_cold);
    if (r_cold.failed) std.debug.print("\nCOLD FAILED ({d:.1}ms):\n{s}\n", .{ cold_ms, r_cold.text });
    try std.testing.expect(!r_cold.failed);

    // Warm batch (AstCache populated)
    const t_warm = std.Io.Timestamp.now(std.testing.io, .awake);
    const r_warm = try run_repo_query_with_options(&repo.scout, arena, batch_req, true, whole);
    const warm_ms = elapsed_ms(t_warm);
    try std.testing.expect(!r_warm.failed);

    // Serial baseline (scan_workers = 1, fresh store)
    var serial_store = Store.init(std.testing.allocator, "sq".*);
    defer serial_store.deinit();
    serial_store.root = repo.root_path;
    var serial_scout = repo.scout;
    serial_scout.store = &serial_store;
    const t_serial = std.Io.Timestamp.now(std.testing.io, .awake);
    const r_serial = try run_repo_query_with_options(
        &serial_scout,
        arena,
        batch_req,
        true,
        .{ .scan_workers = 1, .parse_ms_max = parse_ms_max },
    );
    const serial_ms = elapsed_ms(t_serial);
    try std.testing.expect(!r_serial.failed);

    // Parallel batch must match serial reference counts across all 6 sub-queries.
    for ([_][]const u8{ "q1", "q2", "q3", "q4", "q5", "q6" }) |qid| {
        const c_par = try subquery_count(arena, r_cold.details_json, qid);
        const c_warm = try subquery_count(arena, r_warm.details_json, qid);
        const c_ser = try subquery_count(arena, r_serial.details_json, qid);
        try std.testing.expectEqual(c_ser, c_par);
        try std.testing.expectEqual(c_ser, c_warm);
    }

    std.debug.print(
        "[repo_query bench] 6-query ymui batch     | cold={d:.1}ms warm={d:.1}ms serial={d:.1}ms\n",
        .{ cold_ms, warm_ms, serial_ms },
    );
    try std.testing.expect(std.math.isFinite(cold_ms) and cold_ms >= 0.0);
    try std.testing.expect(std.math.isFinite(warm_ms) and warm_ms >= 0.0);
    try std.testing.expect(std.math.isFinite(serial_ms) and serial_ms >= 0.0);
}
