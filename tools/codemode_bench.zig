//! The codemode evaluator bench: the same Lua chunks on two evaluators, timed per process.
//!
//!   zig build codemode_bench -Doptimize=ReleaseFast -- BASE_BIN [REPS]
//!
//! The step passes this build's ymir-server as BIN: it runs each chunk as `BIN script FILE`.
//! BASE_BIN is the evaluator it is compared with: it runs each chunk as `BASE_BIN lua FILE`. REPS
//! (default 15) is the number of paired runs per chunk; the pairs alternate their order (A B, then
//! B A). Build with -Doptimize=ReleaseFast and run on a quiet machine.
//!
//! The chunks are the data file tools/codemode_bench_chunks.lua. Each chunk prints one result
//! line; both arms must print the same text. Per chunk the bench prints the median wall time of
//! each arm, the speedup (base median over BIN median) and the paired slowdown (BIN minus base,
//! over base): its median and the upper limit of its 95 % bootstrap interval (2,000 resamples, a
//! fixed seed). A chunk whose upper limit is above 5 % is a regression. Exit 0 when no chunk
//! regresses and every output matches, 1 when one does, 2 on a usage error. The runs use a
//! private HOME and TMPDIR under .zig-cache.
const std = @import("std");
const Io = std.Io;
const common = @import("gate/common.zig");

const USAGE = "usage: zig build codemode_bench -- BASE_BIN [REPS]";
const SLOWDOWN_MAX = 0.05;
const RESAMPLES = 2000;
const RUN_SECONDS_MAX = 120;
const REPS_DEFAULT = 15;
const REPS_MAX = 1000;
const CHUNKS_MAX = 64;
const CHUNKS_TEXT = @embedFile("codemode_bench_chunks.lua");

const Chunk = struct { name: []const u8, code: []const u8 };

/// The entries `{ name = "NAME", code = [[CODE]] }` of the chunk file, with one newline after
/// `[[` dropped, as tools/gate/codemode_parity.zig reads them.
fn parse_chunks(arena: std.mem.Allocator, text: []const u8) error{
    OutOfMemory,
    TooManyChunks,
}![]const Chunk {
    const head = "{ name = \"";
    const middle = "\", code = [[";
    const tail = "]] }";
    var chunks: std.ArrayList(Chunk) = .empty;
    var pos: usize = 0;
    while (std.mem.findPos(u8, text, pos, head)) |start| {
        pos = start + 1;
        var i = start + head.len;
        const name_start = i;
        while (i < text.len and common.is_word(text[i])) i += 1;
        if (i == name_start or !std.mem.startsWith(u8, text[i..], middle)) continue;
        const name = text[name_start..i];
        i += middle.len;
        if (i < text.len and text[i] == '\n') i += 1;
        const end = std.mem.findPos(u8, text, i, tail) orelse break;
        if (chunks.items.len >= CHUNKS_MAX) return error.TooManyChunks;
        try chunks.append(arena, .{ .name = name, .code = text[i..end] });
        pos = end + tail.len;
    }
    return chunks.items;
}

const Timed = union(enum) {
    ok: struct { ms: f64, out: []const u8 },
    failed: []const u8,
};

fn timed(
    arena: std.mem.Allocator,
    io: Io,
    argv: []const []const u8,
    scratch: []const u8,
    env: *const std.process.Environ.Map,
) error{OutOfMemory}!Timed {
    const start = Io.Timestamp.now(io, .awake);
    const r = try common.run(arena, io, argv, .{
        .cwd = scratch,
        .timeout_seconds = RUN_SECONDS_MAX,
        .environ_map = env,
    });
    const ns: f64 = @floatFromInt(start.untilNow(io, .awake).toNanoseconds());
    if (!r.ok()) {
        return .{ .failed = try arena.print("{s}\n{s}", .{ r.failure orelse "failed", r.stderr }) };
    }
    return .{ .ok = .{ .ms = ns / 1e6, .out = std.mem.trimEnd(u8, r.stdout, " \t\n\r\x0b\x0c") } };
}

fn median(scratch: []f64, xs: []const f64) f64 {
    std.debug.assert(xs.len > 0);
    std.debug.assert(scratch.len == xs.len);
    @memcpy(scratch, xs);
    std.mem.sort(f64, scratch, {}, std.sort.asc(f64));
    const n = scratch.len;
    if (n % 2 == 1) return scratch[n / 2];
    return (scratch[n / 2 - 1] + scratch[n / 2]) / 2;
}

/// A fixed-seed generator, so a rerun gives the same interval for the same timings.
const Lcg = struct {
    seed: u64 = 12345,

    fn next_index(g: *Lcg, n: usize) usize {
        g.seed = (g.seed * 1103515245 + 12345) % 2147483648;
        return @intCast(g.seed % n);
    }
};

/// The upper limit of the 95 % bootstrap interval of the median of xs.
fn upper_95(arena: std.mem.Allocator, g: *Lcg, xs: []const f64) error{OutOfMemory}!f64 {
    const medians = try arena.alloc(f64, RESAMPLES);
    const sample = try arena.alloc(f64, xs.len);
    const sorted = try arena.alloc(f64, xs.len);
    for (medians) |*m| {
        for (sample) |*s| s.* = xs[g.next_index(xs.len)];
        m.* = median(sorted, sample);
    }
    std.mem.sort(f64, medians, {}, std.sort.asc(f64));
    return medians[@divExact(RESAMPLES * 975, 1000) - 1];
}

fn absolute(arena: std.mem.Allocator, io: Io, p: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(p)) return p;
    return common.join(arena, &.{ try std.process.currentPathAlloc(io, arena), p });
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var out_buffer: [4096]u8 = undefined;
    var err_buffer: [4096]u8 = undefined;
    var out_file = Io.File.stdout().writer(io, &out_buffer);
    var err_file = Io.File.stderr().writer(io, &err_buffer);
    const output: common.Output = .{ .out = &out_file.interface, .err = &err_file.interface };

    const reps: u32 = if (args.len == 4)
        std.fmt.parseInt(u32, args[3], 10) catch 0
    else
        REPS_DEFAULT;
    if (args.len < 3 or args.len > 4 or reps < 2 or reps > REPS_MAX) {
        try output.print_err(USAGE ++ "\n", .{});
        return 2;
    }
    const bin = try absolute(arena, io, args[1]);
    const base = try absolute(arena, io, args[2]);
    const chunks = try parse_chunks(arena, CHUNKS_TEXT);

    const cwd = Io.Dir.cwd();
    const scratch = try common.join(arena, &.{
        try std.process.currentPathAlloc(io, arena), ".zig-cache", "codemode_bench",
    });
    try cwd.deleteTree(io, scratch);
    const home = try common.join(arena, &.{ scratch, "home" });
    const tmp = try common.join(arena, &.{ scratch, "tmp" });
    try cwd.createDirPath(io, home);
    try cwd.createDirPath(io, tmp);
    var env = try init.environ_map.clone(arena);
    try env.put("HOME", home);
    try env.put("TMPDIR", tmp);

    const out = output.out;
    var failures: u32 = 0;
    var lcg: Lcg = .{};
    try output.print("codemode_bench: {d} chunks, {d} paired runs each\n", .{ chunks.len, reps });
    try output.print("{s:<9} {s:>10} {s:>10} {s:>8} {s:>9} {s:>9}  {s}\n", .{
        "chunk", "bin ms", "base ms", "speedup", "slow p50", "slow u95", "verdict",
    });
    const a_ms = try arena.alloc(f64, reps);
    const b_ms = try arena.alloc(f64, reps);
    const slow = try arena.alloc(f64, reps);
    const sorted = try arena.alloc(f64, reps);
    for (chunks) |c| {
        const file = try common.join(arena, &.{ scratch, try arena.print("{s}.lua", .{c.name}) });
        try cwd.writeFile(io, .{ .sub_path = file, .data = try arena.print("{s}\n", .{c.code}) });
        const a_argv: []const []const u8 = &.{ bin, "script", file };
        const b_argv: []const []const u8 = &.{ base, "lua", file };
        var problem: ?[]const u8 = null;
        for (0..reps) |r| {
            var a: Timed = undefined;
            var b: Timed = undefined;
            if (r % 2 == 0) {
                a = try timed(arena, io, a_argv, scratch, &env);
                b = try timed(arena, io, b_argv, scratch, &env);
            } else {
                b = try timed(arena, io, b_argv, scratch, &env);
                a = try timed(arena, io, a_argv, scratch, &env);
            }
            const a_ok = switch (a) {
                .ok => |v| v,
                .failed => |why| {
                    problem = try arena.print("bin failed: {s}", .{why});
                    break;
                },
            };
            const b_ok = switch (b) {
                .ok => |v| v,
                .failed => |why| {
                    problem = try arena.print("base failed: {s}", .{why});
                    break;
                },
            };
            if (!std.mem.eql(u8, a_ok.out, b_ok.out)) {
                problem = try arena.print("outputs differ: {s} vs {s}", .{
                    try common.lua_quote(arena, a_ok.out), try common.lua_quote(arena, b_ok.out),
                });
                break;
            }
            a_ms[r] = a_ok.ms;
            b_ms[r] = b_ok.ms;
            slow[r] = (a_ok.ms - b_ok.ms) / b_ok.ms;
        }
        if (problem) |why| {
            failures += 1;
            try output.print("{s:<9} FAIL {s}\n", .{ c.name, why });
            continue;
        }
        const up = try upper_95(arena, &lcg, slow);
        var verdict: []const u8 = "no measurable change";
        if (up > SLOWDOWN_MAX) {
            verdict = "REGRESSION";
            failures += 1;
        } else if (up < 0) {
            verdict = "gain";
        }
        const a_median = median(sorted, a_ms);
        const b_median = median(sorted, b_ms);
        try output.print("{s:<9} {d:>10.2} {d:>10.2} {d:>7.2}x {d:>8.1}% {d:>8.1}%  {s}\n", .{
            c.name,                     a_median, b_median, b_median / a_median,
            median(sorted, slow) * 100, up * 100, verdict,
        });
    }
    try cwd.deleteTree(io, scratch);
    try out.print("codemode_bench: {d} failures\n", .{failures});
    try out.flush();
    return if (failures == 0) 0 else 1;
}

test "codemode bench reads the chunk file as codemode_parity does" {
    // no reference test: build tool moved from tools/codemode_bench.lua; the Lua tool had no
    // test. proof: codemode_bench-lua.txt vs codemode_bench-zig.txt
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const chunks = try parse_chunks(arena_state.allocator(), CHUNKS_TEXT);
    try std.testing.expectEqual(8, chunks.len);
    try std.testing.expectEqualStrings("empty", chunks[0].name);
    try std.testing.expectEqualStrings("print(\"ok\")", chunks[0].code);
    try std.testing.expectEqualStrings("json", chunks[7].name);
    try std.testing.expect(std.mem.startsWith(u8, chunks[1].code, "local s = 0\n"));
    try std.testing.expect(std.mem.endsWith(u8, chunks[7].code, "print(n)"));
}
