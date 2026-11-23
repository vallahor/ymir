//! The parse bench: parses the vm_golden scripts and the Lua files named on the command line
//! REPS times, then prints the throughput, the parse's memory per node and the per-byte ratios
//! that the parser's first capacities come from (parser.zig `begin`).
//!
//!   zig build bench_lua_parse -Doptimize=ReleaseFast -- [REPS] [FILE...]
//!
//! A timing needs ReleaseFast on a quiet machine; a Debug run only shows that the bench works.
const std = @import("std");
const ast = @import("ast.zig");
const Parser = @import("parser.zig");

const GOLDEN = @embedFile("vm_golden");
const REPS_DEFAULT: u32 = 200;
const REPS_MAX: u32 = 1_000_000;
const FILES_MAX: usize = 256;

/// The counts of one parse.
const Counts = struct {
    bytes: u64 = 0,
    nodes: u64 = 0,
    ids: u64 = 0,
    vars: u64 = 0,
    strs: u64 = 0,
    names: u64 = 0,
    protos: u64 = 0,
    arena: u64 = 0,

    fn add(total: *Counts, c: Counts) void {
        inline for (@typeInfo(Counts).@"struct".field_names) |name| {
            @field(total, name) += @field(c, name);
        }
    }
};

/// The largest count per source byte over the scripts, by list.
const Ratios = struct {
    nodes: f64 = 0,
    ids: f64 = 0,
    vars: f64 = 0,
    strs: f64 = 0,

    fn take(r: *Ratios, c: Counts) void {
        const bytes: f64 = @floatFromInt(@max(c.bytes, 1));
        r.nodes = @max(r.nodes, @as(f64, @floatFromInt(c.nodes)) / bytes);
        r.ids = @max(r.ids, @as(f64, @floatFromInt(c.ids)) / bytes);
        r.vars = @max(r.vars, @as(f64, @floatFromInt(c.vars)) / bytes);
        r.strs = @max(r.strs, @as(f64, @floatFromInt(c.strs)) / bytes);
    }
};

const Row = struct { code: []const u8 };

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file = std.Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout_file.interface;
    defer out.flush() catch |err| switch (err) {
        error.WriteFailed => {},
    };

    var sources: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, GOLDEN, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const row = try std.json.parseFromSliceLeaky(
            Row,
            arena,
            line,
            .{ .ignore_unknown_fields = true },
        );
        try sources.append(arena, row.code);
    }
    const golden_count = sources.items.len;
    var reps = REPS_DEFAULT;
    for (args[1..], 1..) |arg, i| {
        if (i == 1) {
            if (std.fmt.parseInt(u32, arg, 10)) |n| {
                if (n == 0 or n > REPS_MAX) {
                    try out.print("REPS must be 1 to {d}\n", .{REPS_MAX});
                    return 2;
                }
                reps = n;
                continue;
            } else |_| {}
        }
        if (sources.items.len - golden_count >= FILES_MAX) {
            try out.print("at most {d} files\n", .{FILES_MAX});
            return 2;
        }
        const bytes = std.Io.Dir.cwd().readFileAlloc(
            io,
            arg,
            arena,
            .limited(ast.SOURCE_MAX),
        ) catch |e| {
            try out.print("{s}: {t}\n", .{ arg, e });
            return 2;
        };
        try sources.append(arena, bytes);
    }

    // One parse per script in its own parser: the counts, and the memory a fresh parse takes.
    var total: Counts = .{};
    var golden: Ratios = .{};
    var files: Ratios = .{};
    var failed: u32 = 0;
    for (sources.items, 0..) |source, i| {
        var p: Parser = undefined;
        p.init(gpa);
        defer p.deinit();
        if (!try p.parse(source, .{})) {
            failed += 1;
            continue;
        }
        const c = counts_of(&p, source.len);
        total.add(c);
        if (i < golden_count) golden.take(c) else files.take(c);
    }

    // The timed loop: one parser, its arena reused, as the engine's load cache does.
    var p: Parser = undefined;
    p.init(gpa);
    defer p.deinit();
    var parsed_bytes: u64 = 0;
    var sink: usize = 0;
    const start = std.Io.Timestamp.now(io, .awake);
    for (0..reps) |_| {
        for (sources.items) |source| {
            if (try p.parse(source, .{})) sink +%= p.ast.nodes.len;
            parsed_bytes += source.len;
        }
    }
    const elapsed = start.untilNow(io, .awake);
    std.mem.doNotOptimizeAway(sink);

    const ns: f64 = @floatFromInt(@max(elapsed.nanoseconds, 1));
    const mb_per_s = @as(f64, @floatFromInt(parsed_bytes)) / ns * 1e3;
    const nodes: f64 = @floatFromInt(@max(total.nodes, 1));
    try out.print("scripts {d} (golden {d}, files {d}), failed {d}, reps {d}\n", .{
        sources.items.len, golden_count, sources.items.len - golden_count, failed, reps,
    });
    try out.print("source bytes {d}, nodes {d}, ids {d}, vars {d}, strs {d}, names {d}, protos " ++
        "{d}\n", .{
        total.bytes, total.nodes, total.ids, total.vars, total.strs, total.names, total.protos,
    });
    try out.print("parse: {d:.2} MB/s, {d:.1} ms\n", .{ mb_per_s, ns / 1e6 });
    try out.print("node columns {d} B, ids per node {d:.2}, arena bytes per node {d:.1}\n", .{
        node_bytes(), @as(f64, @floatFromInt(total.ids)) / nodes,
        @as(
            f64,
            @floatFromInt(total.arena),
        ) / nodes,
    });
    try out.print("per source byte, max (golden): nodes {d:.3} ids {d:.3} vars {d:.3} strs " ++
        "{d:.3}\n", .{
        golden.nodes, golden.ids, golden.vars, golden.strs,
    });
    try out.print("per source byte, max (files):  nodes {d:.3} ids {d:.3} vars {d:.3} strs " ++
        "{d:.3}\n", .{
        files.nodes, files.ids, files.vars, files.strs,
    });
    const bytes: f64 = @floatFromInt(@max(total.bytes, 1));
    try out.print("per source byte, all: nodes {d:.3} ids {d:.3} vars {d:.3} strs {d:.3}\n", .{
        nodes / bytes,
        @as(f64, @floatFromInt(total.ids)) / bytes,
        @as(f64, @floatFromInt(total.vars)) / bytes,
        @as(f64, @floatFromInt(total.strs)) / bytes,
    });
    return if (failed == 0) 0 else 1;
}

fn counts_of(p: *const Parser, len: usize) Counts {
    return .{
        .bytes = len,
        .nodes = p.ast.nodes.len,
        .ids = p.ast.ids.items.len,
        .vars = p.ast.vars.items.len,
        .strs = p.ast.strs.items.len,
        .names = p.ast.names.items.len,
        .protos = p.ast.protos.items.len,
        .arena = p.arena_state.queryCapacity(),
    };
}

/// The bytes of one node over its columns (`std.MultiArrayList` stores no padding).
fn node_bytes() usize {
    var n: usize = 0;
    inline for (@typeInfo(ast.Node).@"struct".field_types) |T| n += @sizeOf(T);
    return n;
}
