//! ReleaseFast micro-benchmark for codemode data helpers and helper chains.
//!
//!   zig build bench_data_helpers -Doptimize=ReleaseFast -- [REPS] [ROWS]
//!
//! Reports per-iteration wall time (us), arena memory allocated (bytes), Lua tables allocated,
//! and Lua string bytes allocated for single helpers, chained pipelines, and equivalent
//! imperative Lua loops.
const std = @import("std");
const ast = @import("lua/ast.zig");
const Parser = @import("lua/parser.zig");
const value = @import("lua/value.zig");
const eval = @import("lua/eval.zig");
const engine = @import("lua/engine.zig");
const host = @import("lua/host.zig");
const lib = @import("lua/lib.zig");
const data_helpers = @import("codemode/data_helpers.zig");

const REPS_DEFAULT: u32 = 200;
const ROWS_DEFAULT: u32 = 2000;

const Case = struct {
    name: []const u8,
    expr: []const u8,
};

const CASES = [_]Case{
    .{ .name = "filter_eq", .expr = "return rows:filter({kind = 'zig'})" },
    .{
        .name = "filter_ops",
        .expr = "return rows:filter({path = {contains = 'codemode'}, line = {gt = 500}})",
    },
    .{
        .name = "filter_regex",
        .expr = "return rows:filter({path = {match = 'codemode|subagent'}})",
    },
    .{
        .name = "filter_in",
        .expr = "return rows:filter({dir = {['in'] = {'codemode', 'lua', 'host'}}})",
    },
    .{ .name = "filter_dotted", .expr = "return rows:filter({['meta.tag'] = 'hot'})" },
    .{ .name = "filter_str_lines", .expr = "return filter(big_log, {contains = 'ERROR'})" },
    .{ .name = "filter_str_regex", .expr = "return filter(big_log, {match = 'ERROR|FATAL'})" },
    .{ .name = "filter_fn", .expr = "return rows:filter(function(r) return r.line > 500 end)" },
    .{ .name = "map_key", .expr = "return rows:map('path')" },
    .{ .name = "map_dotted", .expr = "return rows:map('meta.tag')" },
    .{ .name = "map_fn", .expr = "return rows:map(function(r) return r.line end)" },
    .{ .name = "count_pred", .expr = "return rows:count({kind = 'zig'})" },
    .{ .name = "count_by_top", .expr = "return rows:count_by('dir', 10)" },
    .{ .name = "uniq_key", .expr = "return rows:uniq('dir')" },
    .{ .name = "group_by_key", .expr = "return rows:group_by('dir')" },
    .{ .name = "sort_by_desc", .expr = "return rows:sort_by('line', 'desc')" },
    .{ .name = "stats_key", .expr = "return rows:stats('line')" },
    .{
        .name = "chain_flt_map_take",
        .expr = "return rows:filter({kind = 'zig'}):map('path'):take(20)",
    },
    .{
        .name = "chain_flt_sort_take",
        .expr = "return rows:filter({path = {contains = 'codemode'}})" ++
            ":sort_by('line', 'desc'):take(10)",
    },
    .{
        .name = "chain_flt_count",
        .expr = "return rows:filter({kind = 'zig'}):count()",
    },
    .{
        .name = "chain_flt_first",
        .expr = "return rows:filter({line = {gt = 1500}}):first()",
    },
    .{
        .name = "chain_flt_map_join",
        .expr = "return rows:filter({kind = 'zig'}):map('path'):take(50):join(',')",
    },
    .{
        .name = "chain_str_flt_take",
        .expr = "return filter(big_log, {contains = 'ERROR'}):take(10)",
    },
    .{
        .name = "chain_flt_fn_map_take",
        .expr = "return rows:filter(function(r) return r.line > 500 end)" ++
            ":map(function(r) return r.path end):take(20)",
    },
    .{
        .name = "imp_flt_eq",
        .expr = "local out = {}; for i = 1, #rows do local r = rows[i]; " ++
            "if r.kind == 'zig' then out[#out+1] = r end end; return out",
    },
    .{
        .name = "imp_flt_map_take",
        .expr = "local out = {}; for i = 1, #rows do local r = rows[i]; " ++
            "if r.kind == 'zig' then out[#out+1] = r.path; " ++
            "if #out == 20 then break end end end; return out",
    },
    .{
        .name = "imp_flt_count",
        .expr = "local n = 0; for i = 1, #rows do " ++
            "if rows[i].kind == 'zig' then n = n + 1 end end; return n",
    },
    .{
        .name = "imp_flt_first",
        .expr = "for i = 1, #rows do " ++
            "if rows[i].line > 1500 then return rows[i] end end; return nil",
    },
};

fn seed_globals(ev: *eval.Eval, row_count: u32) !void {
    const dirs = [_][]const u8{
        "codemode", "subagent", "lua", "host", "runner", "agent", "wire", "git",
    };
    const kinds = [_][]const u8{ "zig", "zig", "md", "json" };
    const tags = [_][]const u8{ "hot", "warm", "cold", "cold" };

    const k_path = try value.str_copy(&ev.o, ev.arena, "path");
    const k_dir = try value.str_copy(&ev.o, ev.arena, "dir");
    const k_kind = try value.str_copy(&ev.o, ev.arena, "kind");
    const k_line = try value.str_copy(&ev.o, ev.arena, "line");
    const k_bytes = try value.str_copy(&ev.o, ev.arena, "bytes");
    const k_meta = try value.str_copy(&ev.o, ev.arena, "meta");
    const k_tag = try value.str_copy(&ev.o, ev.arena, "tag");

    var dir_vals: [dirs.len]value.Value = undefined;
    for (dirs, 0..) |d, i| dir_vals[i] = try value.str_copy(&ev.o, ev.arena, d);
    var kind_vals: [kinds.len]value.Value = undefined;
    for (kinds, 0..) |k, i| kind_vals[i] = try value.str_copy(&ev.o, ev.arena, k);
    var tag_vals: [tags.len]value.Value = undefined;
    for (tags, 0..) |t, i| tag_vals[i] = try value.str_copy(&ev.o, ev.arena, t);

    const rows = try value.new_table(&ev.o, ev.arena, row_count, .array);
    var buf: [96]u8 = undefined;
    for (0..row_count) |idx| {
        const d_i = idx % dirs.len;
        const k_i = idx % kinds.len;
        const t_i = idx % tags.len;
        const path_s = try std.fmt.bufPrint(&buf, "server/src/{s}/file_{d}.{s}", .{
            dirs[d_i], idx, kinds[k_i],
        });
        const path_v = try value.str_copy(&ev.o, ev.arena, path_s);
        const meta_t = try value.new_table(&ev.o, ev.arena, 0, .object);
        try value.raw_set(&ev.o, ev.arena, meta_t, k_tag, tag_vals[t_i]);

        const row = try value.new_table(&ev.o, ev.arena, 0, .object);
        try value.raw_set(&ev.o, ev.arena, row, k_path, path_v);
        try value.raw_set(&ev.o, ev.arena, row, k_dir, dir_vals[d_i]);
        try value.raw_set(&ev.o, ev.arena, row, k_kind, kind_vals[k_i]);
        const line_num: i64 = @intCast((idx * 37) % 2000);
        const bytes_num: i64 = @intCast(256 + (idx * 13) % 8192);
        try value.raw_set(&ev.o, ev.arena, row, k_line, value.int_value(line_num));
        try value.raw_set(&ev.o, ev.arena, row, k_bytes, value.int_value(bytes_num));
        try value.raw_set(&ev.o, ev.arena, row, k_meta, value.table_value(meta_t));
        const row_idx: i64 = @intCast(idx + 1);
        try value.raw_set(&ev.o, ev.arena, rows, value.int_value(row_idx), value.table_value(row));
    }
    try value.raw_set_str(&ev.o, ev.arena, ev.globals, "rows", value.table_value(rows));

    // 4000-line log string (~2% ERROR / FATAL lines)
    var log_buf: std.ArrayList(u8) = .empty;
    const log_lines: usize = @max(@as(usize, row_count) * 2, 100);
    for (0..log_lines) |i| {
        if (i % 50 == 7) {
            try log_buf.print(
                ev.arena,
                "2026-12-17 09:00:{d:0>2} ERROR worker_{d} failed check\n",
                .{ i % 60, i },
            );
        } else if (i % 200 == 19) {
            try log_buf.print(
                ev.arena,
                "2026-12-17 09:00:{d:0>2} FATAL host_{d} lost lock\n",
                .{ i % 60, i },
            );
        } else {
            try log_buf.print(
                ev.arena,
                "2026-12-17 09:00:{d:0>2} INFO tick step={d} ok=true\n",
                .{ i % 60, i },
            );
        }
    }
    const log_v = try value.str_copy(&ev.o, ev.arena, log_buf.items);
    try value.raw_set_str(&ev.o, ev.arena, ev.globals, "big_log", log_v);
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const cmd_arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(cmd_arena);

    var reps: u32 = REPS_DEFAULT;
    var row_count: u32 = ROWS_DEFAULT;
    if (args.len > 1) reps = try std.fmt.parseInt(u32, args[1], 10);
    if (args.len > 2) row_count = try std.fmt.parseInt(u32, args[2], 10);

    var stdout_buf: [4096]u8 = undefined;
    var stdout_file = std.Io.File.stdout().writer(io, &stdout_buf);
    const out = &stdout_file.interface;
    defer out.flush() catch |err| switch (err) {
        error.WriteFailed => {},
    };

    try out.print(
        "data_helpers_bench: rows={d} reps={d}\n" ++
            "{s:<24} {s:>10} {s:>10} {s:>10} {s:>10}\n",
        .{ row_count, reps, "case", "us/iter", "alloc_B", "tables", "str_B" },
    );

    // Brief CPU frequency warmup so case 0 is not skewed by idle P-core ramp.
    var spin: u64 = 1;
    for (0..5_000_000) |k| spin = spin *% 6364136223846793005 +% k;
    std.mem.doNotOptimizeAway(&spin);

    var sink_out: std.Io.Writer.Allocating = .init(gpa);
    defer sink_out.deinit();
    var wh: host.WriterHost = .{
        .text = &sink_out.writer,
        .console = &sink_out.writer,
        .err = &sink_out.writer,
    };

    for (CASES) |c| {
        const script = try std.fmt.allocPrint(
            cmd_arena,
            "function __bench() {s} end",
            .{c.expr},
        );
        var p: Parser = undefined;
        p.init(gpa);
        defer p.deinit();
        if (!try p.parse(script, .{})) {
            try out.print("PARSE FAIL {s}: {s}\n", .{ c.name, p.err().message });
            return 1;
        }

        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        var guard: engine.MemGuard = .{
            .inner = arena_state.allocator(),
            .limit = 4 * (@as(usize, 1) << 30),
        };
        const ev_arena = guard.allocator();
        var ev: eval.Eval = undefined;
        try ev.init(ev_arena, wh.host());
        ev.on_table_method = data_helpers.table_method;
        try lib.setup(&ev);
        try data_helpers.register(&ev);
        try seed_globals(&ev, row_count);
        ev.main = try engine.chunk_func(&ev, p.ast, "bench");
        _ = try eval.call_value(&ev, value.func_value(ev.main), &.{});
        const bench_fn = value.raw_get_str(&ev.o, ev.globals, "__bench");
        // Warmup 3 iterations
        for (0..3) |_| {
            _ = eval.call_value(&ev, bench_fn, &.{}) catch |err| {
                try out.print("FAIL {s}: {t} ({s})\n", .{
                    c.name, err, if (ev.err.kind == .string) value.as_str(&ev.o, ev.err) else "",
                });
                return 1;
            };
        }

        const mem_before = guard.used;
        const tables_before = ev.o.tables.len;
        const str_before = ev.o.bytes.items.len;
        const t0 = std.Io.Timestamp.now(io, .awake);
        for (0..reps) |_| {
            _ = eval.call_value(&ev, bench_fn, &.{}) catch |err| {
                try out.print("FAIL {s}: {t} ({s})\n", .{
                    c.name, err, if (ev.err.kind == .string) value.as_str(&ev.o, ev.err) else "",
                });
                return 1;
            };
        }
        const elapsed_ns: u64 = @intCast(@max(t0.untilNow(io, .awake).toNanoseconds(), 1));
        const mem_delta = guard.used - mem_before;
        const tables_delta = ev.o.tables.len - tables_before;
        const str_delta = ev.o.bytes.items.len - str_before;

        const us_per_iter = @as(f64, @floatFromInt(elapsed_ns)) /
            (@as(f64, @floatFromInt(reps)) * 1000.0);
        try out.print(
            "{s:<24} {d:>10.2} {d:>10} {d:>10} {d:>10}\n",
            .{
                c.name,
                us_per_iter,
                mem_delta / reps,
                tables_delta / reps,
                str_delta / reps,
            },
        );
    }
    return 0;
}
