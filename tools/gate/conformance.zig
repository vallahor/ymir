//! Conformance of the script entry: runs each Lua file of the corpus folders with
//! `ymir-server script` and compares what it printed with the file's .expected.
//!
//!   conformance BIN [NAME...]
//!
//! BIN is the ymir-server binary under test; each run gets it as arg[1]. NAME limits the run to
//! the files whose name contains it. A run's output is its stdout, then its stderr, then
//! "--exit N". Addresses ("table: 0x1f..."), which differ per run, are compared as "ADDR".
//! Exit 0 when every file passes, 1 when one fails, 2 on a usage error.
const std = @import("std");
const common = @import("common.zig");
const safe_root = @import("safe_root");
const Io = std.Io;

/// The corpus folders, from the repository root.
const SUITES = [_][]const u8{
    "server/tests/parity", // the evaluator corpus (Lua semantics, base libraries, errors)
    "server/tests/script", // the script library
};

/// A run longer than this fails: a loop that does not end.
const RUN_SECONDS_MAX = 180;
/// The most NAME filters.
const FILTERS_MAX = 256;
/// The part of a differing line that a failure shows.
const SHOWN_BYTES_MAX = 200;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var out_buffer: [4096]u8 = undefined;
    var err_buffer: [1024]u8 = undefined;
    var out_file = Io.File.stdout().writer(io, &out_buffer);
    var err_file = Io.File.stderr().writer(io, &err_buffer);
    const output: common.Output = .{ .out = &out_file.interface, .err = &err_file.interface };

    if (args.len < 2) {
        try output.print_err("usage: conformance BIN [NAME...]\n", .{});
        return 2;
    }
    if (args.len - 2 > FILTERS_MAX) {
        try output.print_err("conformance: more than {d} names\n", .{FILTERS_MAX});
        return 2;
    }
    var bin: []const u8 = args[1];
    if (!std.fs.path.isAbsolute(bin)) {
        // a bare name would be searched on PATH; the runs start in the corpus folder
        const cwd = try std.process.currentPathAlloc(io, arena);
        bin = try common.join(arena, &.{ cwd, bin });
    }
    const filters = args[2..];
    var selected: [FILTERS_MAX]bool = @splat(false);

    var isolated = try safe_root.IsolatedRoot.create(init.gpa, io);
    defer isolated.deinit(init.gpa, io);

    var pass: u32 = 0;
    var total: u32 = 0;
    for (SUITES) |dir| {
        const names = switch (try common.list_sorted(arena, io, .cwd(), dir)) {
            .ok => |names| names,
            .failed => |why| {
                try output.print("FAIL {s}: {s}\n", .{ dir, why });
                return 1;
            },
        };
        for (names) |file| {
            if (!std.mem.endsWith(u8, file, ".lua")) continue;
            const name = file[0 .. file.len - ".lua".len];
            if (!wanted(name, filters, selected[0..filters.len])) continue;
            total += 1;
            if (try check(arena, io, output, bin, dir, name, isolated.env())) pass += 1;
        }
    }
    for (filters, 0..) |filter, i| {
        if (!selected[i]) {
            try output.print_err("conformance: no case for {s}\n", .{filter});
            return 2;
        }
    }
    if (total == 0) {
        try output.print_err("conformance: no case\n", .{});
        return 2;
    }
    try output.print("conformance: {d} of {d} pass\n", .{ pass, total });
    return if (pass == total) 0 else 1;
}

fn wanted(name: []const u8, filters: []const []const u8, selected: []bool) bool {
    if (filters.len == 0) return true;
    var keep = false;
    for (filters, selected) |filter, *mark| {
        if (std.mem.find(u8, name, filter) != null) {
            mark.* = true;
            keep = true;
        }
    }
    return keep;
}

fn check(
    arena: std.mem.Allocator,
    io: Io,
    output: common.Output,
    bin: []const u8,
    dir: []const u8,
    name: []const u8,
    env_config: safe_root.IsolatedEnv,
) !bool {
    const expected_name = try arena.print("{s}.expected", .{name});
    const expected_path = try common.join(arena, &.{ dir, expected_name });
    const want = switch (try common.read_file(arena, io, .cwd(), expected_path)) {
        .ok => |data| data,
        .failed => |why| {
            try output.print("FAIL {s}: {s}\n", .{ name, why });
            return false;
        },
    };
    const script = try arena.print("{s}.lua", .{name});
    const r = try common.run_isolated(arena, io, env_config, &.{ bin, "script", script, bin }, .{
        .cwd = dir,
        .timeout_seconds = RUN_SECONDS_MAX,
    });
    if (!r.started) {
        try output.print("FAIL {s}: {s}\n", .{ name, r.failure.? });
        return false;
    }
    const code = r.exit orelse {
        try output.print("FAIL {s}: {s}\n", .{ name, r.failure orelse "the run did not exit" });
        return false;
    };
    const got = try arena.print("{s}{s}--exit {d}\n", .{ r.stdout, r.stderr, code });
    const want_normal = try normalise(arena, want);
    const got_normal = try normalise(arena, got);
    if (std.mem.eql(u8, want_normal, got_normal)) return true;
    try first_difference(output, name, want_normal, got_normal);
    return false;
}

/// "\r\n" as "\n", and each "NAME: 0xHEX" (NAME not inside a longer name) as "NAME: ADDR".
fn normalise(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '\r' and i + 1 < text.len and text[i + 1] == '\n') {
            out.appendAssumeCapacity('\n');
            i += 2;
            continue;
        }
        if (address_end(text, i)) |end| {
            const name_end = std.mem.findPos(u8, text, i, ": 0x").?;
            try out.appendSlice(arena, text[i..name_end]);
            try out.appendSlice(arena, ": ADDR");
            i = end;
            continue;
        }
        try out.append(arena, text[i]);
        i += 1;
    }
    return out.items;
}

fn name_byte(c: u8) bool {
    return common.is_word(c) or c == '.';
}

/// The end of "NAME: 0xHEX" at i, where NAME starts with a letter or "_" and the byte before i
/// is not a name byte; null when there is none.
fn address_end(text: []const u8, i: usize) ?usize {
    if (i > 0 and name_byte(text[i - 1])) return null;
    if (!(std.ascii.isAlphabetic(text[i]) or text[i] == '_')) return null;
    var j = i + 1;
    while (j < text.len and name_byte(text[j])) j += 1;
    if (!std.mem.startsWith(u8, text[j..], ": 0x")) return null;
    j += ": 0x".len;
    const hex_start = j;
    while (j < text.len and std.ascii.isHex(text[j])) j += 1;
    if (j == hex_start) return null;
    return j;
}

fn first_difference(
    output: common.Output,
    name: []const u8,
    want: []const u8,
    got: []const u8,
) !void {
    var a = std.mem.splitScalar(u8, want, '\n');
    var b = std.mem.splitScalar(u8, got, '\n');
    var line: u32 = 1;
    while (true) : (line += 1) {
        const x = a.next();
        const y = b.next();
        if (x == null and y == null) return;
        if (x != null and y != null and std.mem.eql(u8, x.?, y.?)) continue;
        try output.print("FAIL {s} line {d}\n  expected: {s}\n  got:      {s}\n", .{
            name,
            line,
            shown(x orelse "<end>"),
            shown(y orelse "<end>"),
        });
        return;
    }
}

fn shown(line: []const u8) []const u8 {
    return line[0..@min(line.len, SHOWN_BYTES_MAX)];
}

test "normalise replaces addresses and keeps other text" {
    // no reference test: build tool moved from tools/conformance.lua; proof:
    // conformance-lua.txt vs conformance-zig.txt
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(
        "table: ADDR\nfunction: builtin: ADDR x.y: ADDR\nab_table: 0x\n",
        try normalise(arena, "table: 0x1f2a\r\nfunction: builtin: 0xAB x.y: 0x0\nab_table: 0x\n"),
    );
    try std.testing.expectEqualStrings("9table: 0x12", try normalise(arena, "9table: 0x12"));
}
