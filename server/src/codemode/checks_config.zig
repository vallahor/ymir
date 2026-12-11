//! The test runners and the gate of `checks.json`, for the tests{}, headless{}, steps{} and
//! gate{} helpers. The files apply in order (the user's `~/.ymir/checks.json`, then the
//! project's `.ymir/checks.json`), each key by key over the earlier ones: a runner with the same
//! id takes only the fields the later file gives. The built-in defaults have no runner and no
//! gate. The text is JSON5 (settings/json5.zig).
//!
//!   "runners": [{"id": "tests", "run": ["go", "test", "{args}"], "env": {"K": "{names}"},
//!                "format": "lines", "report": "", "timeout": 1800, "dirs": ["src/{arg}"],
//!                "args": ["./..."]}]
//!   "gate": ["make", "tests", "headless"]
//!
//! id: tests or headless. {args}: the call's packages or scripts, one argument each, or the
//! runner's "args" when the call names none; {names}: the test names, comma-joined; a word with
//! {name} (`-Dfilter={name}`): that word once per test name, none without names. dirs: where a
//! package's folder is ({arg}: the package).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const json5 = @import("../settings/json5.zig");
const changed_files = @import("../harness/changed_files.zig");

const EXAMPLE_DEPTH_MAX: u32 = 64;

/// The most runners a config keeps; more are a config error the loader reports.
pub const RUNNERS_MAX: u32 = 64;

/// The runner ids the helpers run.
pub const Kind = enum { tests, headless };

pub const Env = struct { key: []const u8, value: []const u8 };

pub const Runner = struct {
    id: []const u8,
    run: []const []const u8 = &.{},
    env: []const Env = &.{},
    format: []const u8 = "",
    report: []const u8 = "",
    /// Seconds; 0: the caller's default.
    timeout_s: u32 = 0,
    dirs: []const []const u8 = &.{},
    /// The {args} of a call that names no package or script.
    args: []const []const u8 = &.{},
};

/// A user's test-output parser (the test_parsers setting): its format name and Lua source.
pub const Parser = struct { name: []const u8, source: []const u8 };

pub const Config = struct {
    runners: []const Runner = &.{},
    /// The delivery chain in order: a runner id (tests, headless) or a shell command each.
    gate: []const []const u8 = &.{},
    /// Optional argv that prints a JSON filter plan for `steps{base=...}` (`{base}` placeholder).
    plan: []const []const u8 = &.{},
    /// The user's test-output parsers, from the settings (not from checks.json).
    parsers: []const Parser = &.{},
    /// The clock of the parsers' time limit; null: only the calling run's stop ends them.
    io: ?std.Io = null,
    /// The checks.json files (the user's, then the project's) that each tests{}, headless{},
    /// steps{} and gate{} call reads again with `io`. Empty: the runners and the gate stay.
    files: []const []const u8 = &.{},
    launch: []const u8 = "",
    languages: @import("../settings/languages.zig").Table = .{},

    /// The config as the files are now: their runners and gate, with these parsers, io and
    /// files. A file that is missing or not valid is skipped, as at the start.
    pub fn reread(config: Config, arena: Allocator) Allocator.Error!Config {
        const io = config.io orelse return config;
        if (config.files.len == 0) return config;
        var fresh = (try load(arena, io, config.files)).config;
        fresh.parsers = config.parsers;
        fresh.io = config.io;
        fresh.files = config.files;
        fresh.launch = config.launch;
        fresh.languages = config.languages;
        return fresh;
    }

    /// A runner example for the nearest matching language in the working tree.
    pub fn example(config: Config, arena: Allocator) Allocator.Error![]const u8 {
        const io = config.io orelse return "";
        var folder = config.launch;
        const top = try changed_files.git_root(arena, io, folder) orelse folder;
        for (0..EXAMPLE_DEPTH_MAX) |_| {
            if (folder.len == 0) break;
            for (config.languages.entries) |entry| {
                const hint = std.json.parseFromSliceLeaky(struct {
                    run: []const []const u8 = &.{},
                    format: []const u8 = "",
                }, arena, entry.get("test") orelse continue, .{
                    .ignore_unknown_fields = true,
                }) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => continue,
                };
                if (hint.run.len == 0) continue;
                const markers = std.json.parseFromSliceLeaky(
                    []const []const u8,
                    arena,
                    entry.get("markers") orelse continue,
                    .{},
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => continue,
                };
                for (markers) |marker| {
                    if (!try has_marker(io, arena, folder, marker)) continue;
                    const item = if (hint.format.len == 0)
                        try std.json.Stringify.valueAlloc(arena, .{ .id = "tests", .run = hint.run }, .{})
                    else
                        try std.json.Stringify.valueAlloc(arena, .{ .id = "tests", .run = hint.run, .format = hint.format }, .{});
                    return arena.print(", e.g. {{\"runners\":[{s}]}}", .{item});
                }
            }
            if (std.mem.eql(u8, folder, top)) break;
            const parent = std.fs.path.dirname(folder) orelse break;
            if (parent.len >= folder.len) break;
            folder = parent;
        }
        return "";
    }

    /// The Lua source of the user's parser of that format; null: none.
    pub fn parser(config: Config, name: []const u8) ?[]const u8 {
        for (config.parsers) |p| {
            if (std.mem.eql(u8, p.name, name)) return p.source;
        }
        return null;
    }

    /// The runner with that id that has a command; null: the project configured none.
    pub fn runner(config: Config, id: []const u8) ?*const Runner {
        for (config.runners) |*r| {
            if (std.mem.eql(u8, r.id, id) and r.run.len > 0) return r;
        }
        return null;
    }
};

fn has_marker(io: std.Io, arena: Allocator, folder: []const u8, marker: []const u8) Allocator.Error!bool {
    if (std.mem.findAny(u8, marker, "*?[") == null) {
        const path = try std.fs.path.join(arena, &.{ folder, marker });
        _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
        return true;
    }
    var dir = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var entries = dir.iterate();
    const matches = @import("../platform/glob.zig").star_match;
    for (0..8192) |_| {
        const entry = (entries.next(io) catch return false) orelse return false;
        if (entry.kind != .directory and matches(marker, entry.name)) return true;
    }
    return false;
}

/// The config as the files apply one by one. Everything lives in the arena.
pub const Builder = struct {
    runners: std.ArrayList(Runner) = .empty,
    gate: []const []const u8 = &.{},
    plan: []const []const u8 = &.{},

    /// Applies one file's text over the earlier ones. A text that is not JSON5 (or not UTF-8)
    /// changes nothing.
    pub fn apply(
        builder: *Builder,
        arena: Allocator,
        text: []const u8,
        diagnostics: ?*json5.Diagnostics,
    ) ApplyError!void {
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
        const root = try json5.parse(arena, text, .{}, diagnostics);
        if (root != .object) return;
        if (root.object.get("gate")) |gate| {
            if (gate == .array) builder.gate = try strings_of(arena, gate);
        }
        if (root.object.get("plan")) |plan| {
            if (plan == .array) builder.plan = try strings_of(arena, plan);
        }
        const runners = root.object.get("runners") orelse return;
        if (runners != .array) return;
        for (runners.array.items) |item| {
            if (item != .object) continue;
            const o = item.object;
            const id = string_of(o.get("id"));
            if (id.len == 0) continue;
            const r = try builder.runner_slot(arena, id);
            if (o.get("run")) |v| r.run = try strings_of(arena, v);
            if (o.get("dirs")) |v| r.dirs = try strings_of(arena, v);
            if (o.get("args")) |v| r.args = try strings_of(arena, v);
            if (o.get("format")) |v| r.format = string_of(v);
            if (o.get("report")) |v| r.report = string_of(v);
            if (seconds_of(o.get("timeout"))) |s| r.timeout_s = s;
            if (o.get("env")) |env| {
                if (env == .object) r.env = try env_of(arena, env);
            }
        }
    }

    fn runner_slot(builder: *Builder, arena: Allocator, id: []const u8) error{
        OutOfMemory,
        TooManyRunners,
    }!*Runner {
        for (builder.runners.items) |*r| {
            if (std.mem.eql(u8, r.id, id)) return r;
        }
        if (builder.runners.items.len >= RUNNERS_MAX) return error.TooManyRunners;
        try builder.runners.append(arena, .{ .id = id });
        return &builder.runners.items[builder.runners.items.len - 1];
    }

    pub fn config(builder: *const Builder) Config {
        return .{
            .runners = builder.runners.items,
            .gate = builder.gate,
            .plan = builder.plan,
        };
    }
};

pub const ApplyError = json5.Error || error{ TooManyRunners, InvalidUtf8 };

pub const Loaded = struct {
    config: Config,
    /// One line per file that was skipped (`checks: error: PATH is not valid JSON`); "": none.
    problems: []const u8 = "",
};

/// The config of `paths` in order: a missing file is skipped; a file that cannot be read, is
/// not JSON5 or has too many runners is skipped as if absent, with a line in `problems`.
pub fn load(arena: Allocator, io: std.Io, paths: []const []const u8) Allocator.Error!Loaded {
    var builder: Builder = .{};
    var problems: std.ArrayList(u8) = .empty;
    for (paths) |path| {
        if (path.len == 0) continue;
        const text = std.Io.Dir.cwd().readFileAlloc(
            io,
            path,
            arena,
            .limited(json5.BYTES_MAX_DEFAULT),
        ) catch |err| switch (err) {
            error.FileNotFound => continue,
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try problem(arena, &problems, "checks: error: {s}: {t}", .{ path, err });
                continue;
            },
        };
        builder.apply(arena, text, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooManyRunners => try problem(
                arena,
                &problems,
                "checks: error: {s} has more than {d} runners",
                .{ path, RUNNERS_MAX },
            ),
            else => try problem(arena, &problems, INVALID, .{path}),
        };
    }
    return .{ .config = builder.config(), .problems = problems.items };
}

/// The line of a config file that is not valid JSON5 or not UTF-8.
pub const INVALID = "checks: error: {s} is not valid JSON";

fn problem(
    arena: Allocator,
    problems: *std.ArrayList(u8),
    comptime format: []const u8,
    args: anytype,
) Allocator.Error!void {
    if (problems.items.len > 0) try problems.append(arena, '\n');
    try problems.print(arena, format, args);
}

/// The command of runner `r` for `items` (packages or scripts) and `names` (the test name
/// filter): its env pairs, then its run words, `{args}` as one word per item (the runner's args
/// when there is none), `{names}` as the names comma-joined and a word with `{name}` once per
/// name. A first word without `/` or `=` stays bare; the others are shell-quoted.
pub fn words(
    arena: Allocator,
    r: *const Runner,
    items: []const []const u8,
    names: []const []const u8,
) Allocator.Error![]const u8 {
    var command: std.ArrayList(u8) = .empty;
    const joined = try std.mem.join(arena, ",", names);
    for (r.env) |pair| {
        const v = try std.mem.replaceOwned(u8, arena, pair.value, "{names}", joined);
        if (v.len == 0) continue;
        try command.print(arena, "{s}={s} ", .{ pair.key, try shell_quote(arena, v) });
    }
    for (r.run, 0..) |word, i| {
        if (std.mem.eql(u8, word, "{args}")) {
            const given = if (items.len > 0) items else r.args;
            for (given) |item| try command.print(arena, "{s} ", .{try shell_quote(arena, item)});
            continue;
        }
        if (std.mem.find(u8, word, "{name}") != null) {
            for (names) |name| {
                const s = try std.mem.replaceOwned(u8, arena, word, "{name}", name);
                try command.print(arena, "{s} ", .{try shell_quote(arena, s)});
            }
            continue;
        }
        const s = try std.mem.replaceOwned(u8, arena, word, "{names}", joined);
        if (i == 0 and std.mem.findAny(u8, s, "/=") == null) {
            try command.print(arena, "{s} ", .{s});
        } else {
            try command.print(arena, "{s} ", .{try shell_quote(arena, s)});
        }
    }
    return std.mem.trimEnd(u8, command.items, " ");
}

/// A package as the runner names it: without a trailing `/`, a leading `./` and the fixed
/// prefix of the first dir `P{arg}` (`src/agent` with dirs `["src/{arg}"]` is `agent`).
pub fn package_name(dirs: []const []const u8, x: []const u8) []const u8 {
    var s = x;
    while (s.len > 1 and s[s.len - 1] == '/') s = s[0 .. s.len - 1];
    while (s.len > 2 and std.mem.startsWith(u8, s, "./")) s = s[2..];
    if (dirs.len > 0) {
        if (std.mem.find(u8, dirs[0], "{arg}")) |at| {
            const prefix = dirs[0][0..at];
            const after = dirs[0][at + "{arg}".len ..];
            if (prefix.len > 0 and after.len == 0 and s.len > prefix.len and std.mem.startsWith(
                u8,
                s,
                prefix,
            )) s = s[prefix.len..];
        }
    }
    return s;
}

/// Builds the shell command for a `"plan"` argv, substituting `{base}` in each word.
pub fn plan_command(
    arena: Allocator,
    plan: []const []const u8,
    base: []const u8,
) Allocator.Error![]const u8 {
    var command: std.ArrayList(u8) = .empty;
    for (plan, 0..) |word, i| {
        if (i > 0) try command.append(arena, ' ');
        const s = try std.mem.replaceOwned(u8, arena, word, "{base}", base);
        try command.appendSlice(arena, try shell_quote(arena, s));
    }
    return command.items;
}

/// `s` as one shell word: bare when it has no shell character, else in single quotes.
pub fn shell_quote(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (s.len > 0 and std.mem.findAny(u8, s, " \t\n'\"\\$`;&|<>()*?[]{}~#!") == null) return s;
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '\'');
    for (s) |c| {
        if (c == '\'') try out.appendSlice(arena, "'\\''") else try out.append(arena, c);
    }
    try out.append(arena, '\'');
    return out.items;
}

pub const Match = struct { kind: Kind, items: []const []const u8 };

/// The runner a steps{} command is: the runner's bare command, maybe followed by plain items
/// (no flag, no shell character); null: a plain command.
pub fn runner_of(arena: Allocator, config: Config, command: []const u8) Allocator.Error!?Match {
    for (std.enums.values(Kind)) |kind| {
        const r = config.runner(@tagName(kind)) orelse continue;
        const base = try words(arena, r, &.{}, &.{});
        if (base.len == 0) continue;
        if (!std.mem.eql(u8, command, base)) {
            if (!std.mem.startsWith(
                u8,
                command,
                base,
            ) or command.len <= base.len or command[base.len] != ' ') continue;
        }
        var items: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeAny(
            u8,
            command[@min(base.len + 1, command.len)..],
            &std.ascii.whitespace,
        );
        while (it.next()) |word| {
            if (word[0] == '-') return null;
            for (word) |c| {
                if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(
                    u8,
                    "_./,:+-",
                    c,
                ) == null) return null;
            }
            try items.append(arena, word);
        }
        return .{ .kind = kind, .items = items.items };
    }
    return null;
}

fn string_of(v: ?Value) []const u8 {
    const value = v orelse return "";
    return if (value == .string) value.string else "";
}

/// The strings of an array; other items are skipped. Not an array: none.
fn strings_of(arena: Allocator, v: Value) Allocator.Error![]const []const u8 {
    if (v != .array) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (v.array.items) |item| {
        if (item == .string) try out.append(arena, item.string);
    }
    return out.items;
}

fn seconds_of(v: ?Value) ?u32 {
    const value = v orelse return null;
    const limit: f64 = std.math.maxInt(u32);
    return switch (value) {
        .integer => |n| if (n >= 0) @intCast(@min(n, std.math.maxInt(u32))) else null,
        .float => |f| if (f >= 0) @intFromFloat(@min(f, limit)) else null,
        else => null,
    };
}

fn env_of(arena: Allocator, env: Value) Allocator.Error![]const Env {
    assert(env == .object);
    var out: std.ArrayList(Env) = .empty;
    var it = env.object.iterator();
    while (it.next()) |entry| try out.append(
        arena,
        .{ .key = entry.key_ptr.*, .value = string_of(entry.value_ptr.*) },
    );
    return out.items;
}

test "checks config: later files override runners key by key and replace the gate" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var builder: Builder = .{};
    try builder.apply(arena,
        \\{runners: [{id: 'tests', run: ['./test.sh', '{args}'], format: 'odin', timeout: 60,
        \\  env: {ONLY: '{names}'}}], gate: ['make', 'tests'],}
    , null);
    try builder.apply(arena,
        \\// the project's file
        \\{"runners": [{"id": "tests", "format": "lines"}, {"id": "headless", "run": ["sh", "h.sh"]}]}
    , null);
    const config = builder.config();
    const tests = config.runner("tests").?;
    try std.testing.expectEqualStrings("lines", tests.format);
    try std.testing.expectEqual(@as(usize, 2), tests.run.len);
    try std.testing.expectEqualStrings("{args}", tests.run[1]);
    try std.testing.expectEqual(@as(u32, 60), tests.timeout_s);
    try std.testing.expectEqualStrings("ONLY", tests.env[0].key);
    try std.testing.expectEqualStrings("{names}", tests.env[0].value);
    try std.testing.expectEqualStrings("h.sh", config.runner("headless").?.run[1]);
    try std.testing.expectEqual(@as(usize, 2), config.gate.len);
    try std.testing.expectEqual(@as(?*const Runner, null), config.runner("other"));
}

test "checks config: a runner without run is none, and a bad text is an error that changes nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var builder: Builder = .{};
    try builder.apply(arena, "{runners: [{id: 'tests', format: 'tap'}]}", null);
    try std.testing.expectEqual(@as(?*const Runner, null), builder.config().runner("tests"));
    var diagnostics: json5.Diagnostics = .{};
    try std.testing.expectError(
        error.UnexpectedToken,
        builder.apply(arena, "{gate: ['a']}\n x", &diagnostics),
    );
    try std.testing.expectEqual(@as(u32, 2), diagnostics.line);
    try std.testing.expectEqual(@as(usize, 0), builder.config().gate.len);
    try std.testing.expectError(error.InvalidUtf8, builder.apply(arena, "{gate: ['\xff']}", null));
}

test "checks config: the runner command quotes words, expands {args} and {names}, and drops empty env" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const r: Runner = .{
        .id = "tests",
        .run = &.{ "./test.sh", "{args}", "-run={names}" },
        .env = &.{ .{ .key = "ONLY", .value = "{names}" }, .{ .key = "MODE", .value = "a b" } },
    };
    try std.testing.expectEqualStrings(
        "MODE='a b' ./test.sh",
        try words(
            arena,
            &.{ .id = "tests", .run = &.{ "./test.sh", "{args}" }, .env = r.env },
            &.{},
            &.{},
        ),
    );
    try std.testing.expectEqualStrings(
        "ONLY=t1,t2 MODE='a b' ./test.sh pkg 'it'\\''s' -run=t1,t2",
        try words(arena, &r, &.{ "pkg", "it's" }, &.{ "t1", "t2" }),
    );
    try std.testing.expectEqualStrings(
        "x=1",
        try words(arena, &.{ .id = "tests", .run = &.{"x=1"} }, &.{}, &.{}),
    );
    try std.testing.expectEqualStrings("''", try shell_quote(arena, ""));
}

test "checks config: a {name} word repeats per test name, and the runner's args stand for none" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var builder: Builder = .{};
    try builder.apply(arena,
        \\{runners: [{id: 'tests', run: ['zig', 'build', '{args}', '-Dfilter={name}'],
        \\  args: ['test_server'], format: 'zig'}]}
    , null);
    const r = builder.config().runner("tests").?;
    try std.testing.expectEqualStrings("zig build test_server", try words(arena, r, &.{}, &.{}));
    try std.testing.expectEqualStrings(
        "zig build test_server -Dfilter=passes '-Dfilter=a b'",
        try words(arena, r, &.{}, &.{ "passes", "a b" }),
    );
    try std.testing.expectEqualStrings(
        "zig build ui_test -Dfilter=x",
        try words(arena, r, &.{"ui_test"}, &.{"x"}),
    );
}

test "checks config: a package path is the runner's package name" {
    const dirs: []const []const u8 = &.{ "src/{arg}", "lib/{arg}" };
    try std.testing.expectEqualStrings("agent", package_name(dirs, "./src/agent/"));
    try std.testing.expectEqualStrings("src", package_name(dirs, "src"));
    try std.testing.expectEqualStrings("lib/x", package_name(&.{}, "./lib/x/"));
}

test "checks config: a steps command is a runner only with plain items" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const runners = [_]Runner{.{ .id = "tests", .run = &.{ "./test.sh", "{args}" } }};
    const config: Config = .{ .runners = &runners };
    const match = (try runner_of(arena, config, "./test.sh pkg src/a")).?;
    try std.testing.expectEqual(Kind.tests, match.kind);
    try std.testing.expectEqual(@as(usize, 2), match.items.len);
    try std.testing.expectEqual(
        @as(usize, 0),
        (try runner_of(arena, config, "./test.sh")).?.items.len,
    );
    try std.testing.expect(try runner_of(arena, config, "./test.sh -v") == null);
    try std.testing.expect(try runner_of(arena, config, "./test.sh a;b") == null);
    try std.testing.expect(try runner_of(arena, config, "./test.shx") == null);
    try std.testing.expect(try runner_of(arena, config, "make") == null);
}

test "checks config: load skips a missing file and names a file that is not valid JSON" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "good.json", .data = "{gate: ['make']}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.json", .data = "{gate: [" });
    try tmp.dir.writeFile(io, .{ .sub_path = "latin1.json", .data = "{gate: ['\xe9']}" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const good = try std.fs.path.join(arena, &.{ root, "good.json" });
    const bad = try std.fs.path.join(arena, &.{ root, "bad.json" });
    const latin1 = try std.fs.path.join(arena, &.{ root, "latin1.json" });
    const missing = try std.fs.path.join(arena, &.{ root, "missing.json" });
    const loaded = try load(arena, io, &.{ good, missing, bad, latin1 });
    try std.testing.expectEqualStrings("make", loaded.config.gate[0]);
    const want = try arena.print(
        "checks: error: {s} is not valid JSON\nchecks: error: {s} is not valid JSON",
        .{ bad, latin1 },
    );
    try std.testing.expectEqualStrings(want, loaded.problems);
}

test "checks config: reread reads the files again and keeps the parsers" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(
        io,
        .{ .sub_path = "checks.json", .data = "{runners: [{id: 'tests', run: ['one']}]}" },
    );
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ root, "checks.json" });
    const parsers = [_]Parser{.{ .name = "mine", .source = "return {}" }};
    const config: Config = .{ .parsers = &parsers, .io = io, .files = &.{path} };
    const first = try config.reread(arena);
    try std.testing.expectEqualStrings("one", first.runner("tests").?.run[0]);
    try tmp.dir.writeFile(
        io,
        .{ .sub_path = "checks.json", .data = "{runners: [{id: 'tests', run: ['two']}]}" },
    );
    const second = try first.reread(arena);
    try std.testing.expectEqualStrings("two", second.runner("tests").?.run[0]);
    try std.testing.expectEqualStrings("return {}", second.parser("mine").?);
    try std.testing.expectEqual(@as(usize, 1), second.files.len);
}

test "checks config: the runner example follows the project's marker file; none is empty" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // The walk up stops at the checkout's root: the fixture is one.
    try tmp.dir.createDirPath(io, ".git");
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const languages = @import("../settings/languages.zig");
    const table = try languages.merge(arena, &.{});
    const Case = struct { file: []const u8, want: []const u8 };
    const PYTEST = "\"-m\",\"pytest\",\"{args}\"],\"format\":\"pytest\"";
    const cases = [_]Case{
        .{ .file = "go.mod", .want = "\"run\":[\"go\",\"test\",\"{args}\"],\"format\":\"gotest\"" },
        .{ .file = "Cargo.toml", .want = "\"run\":[\"cargo\",\"test\",\"{args}\"]" },
        .{ .file = "package.json", .want = "\"run\":[\"npm\",\"test\",\"--\",\"{args}\"]" },
        .{ .file = "pyproject.toml", .want = PYTEST },
        .{ .file = "setup.py", .want = PYTEST },
        .{ .file = "build.zig", .want = "\"run\":[\"zig\",\"build\",\"test\"]" },
        .{ .file = "main.odin", .want = "\"run\":[\"odin\",\"test\",\"{args}\"]" },
    };
    var failed: u32 = 0;
    for (cases, 0..) |case, i| {
        // A folder named after no marker: a marker in a sibling folder's name would match.
        const name = try arena.print("p{d}", .{i});
        try tmp.dir.createDirPath(io, name);
        const sub_path = try std.fs.path.join(arena, &.{ name, case.file });
        try tmp.dir.writeFile(io, .{ .sub_path = sub_path, .data = "x\n" });
        const folder = try std.fs.path.join(arena, &.{ root, name });
        const config: Config = .{ .io = io, .launch = folder, .languages = table };
        const got = try config.example(arena);
        var bad = !std.mem.startsWith(u8, got, ", e.g. {\"runners\":[{\"id\":\"tests\",") or
            std.mem.find(u8, got, case.want) == null or
            std.mem.find(u8, got, "%!") != null;
        if (!std.mem.eql(u8, case.file, "go.mod") and std.mem.find(u8, got, "\"go\"") != null) {
            bad = true;
        }
        if (bad) {
            failed += 1;
            std.debug.print("CASE {s}\n---\n{s}\n===\n", .{ case.file, got });
        }
    }
    try std.testing.expectEqual(0, failed);
    try tmp.dir.createDirPath(io, "unknown");
    try tmp.dir.writeFile(io, .{ .sub_path = "unknown/notes.txt", .data = "x\n" });
    const unknown: Config = .{
        .io = io,
        .launch = try std.fs.path.join(arena, &.{ root, "unknown" }),
        .languages = table,
    };
    try std.testing.expectEqualStrings("", try unknown.example(arena));
}

test "checks config: the runner example reads the languages setting: a glob marker, no format" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.createDirPath(io, "cs");
    try tmp.dir.writeFile(io, .{ .sub_path = "cs/app.csproj", .data = "x\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const folder = try std.fs.path.join(arena, &.{ root, "cs" });
    const languages = @import("../settings/languages.zig");
    const custom = try languages.merge(arena, &.{
        "[{\"id\":\"cs\",\"markers\":[\"*.csproj\"],\"test\":{\"run\":[\"dotnet\",\"test\"]}}]",
    });
    const with_custom: Config = .{ .io = io, .launch = folder, .languages = custom };
    try std.testing.expectEqualStrings(
        ", e.g. {\"runners\":[{\"id\":\"tests\",\"run\":[\"dotnet\",\"test\"]}]}",
        try with_custom.example(arena),
    );
    const none: Config = .{ .io = io, .launch = folder };
    try std.testing.expectEqualStrings("", try none.example(arena));
    const built_in: Config = .{
        .io = io,
        .launch = folder,
        .languages = try languages.merge(arena, &.{}),
    };
    try std.testing.expectEqualStrings("", try built_in.example(arena));
}

test "checks config: each spelling of a package path gives the runner's package name" {
    const dirs: []const []const u8 = &.{ "src/{arg}", "src/gui", "{arg}" };
    const spellings =
        [_][]const u8{ "agent", "src/agent", "src/agent/", "./src/agent", "agent/", "./agent" };
    for (spellings) |x| {
        try std.testing.expectEqualStrings("agent", package_name(dirs, x));
    }
    try std.testing.expectEqualStrings(
        "platform/local_ipc",
        package_name(dirs, "platform/local_ipc/"),
    );
    try std.testing.expectEqualStrings(".", package_name(dirs, "."));
    try std.testing.expectEqualStrings(".", package_name(dirs, "./"));
    try std.testing.expectEqualStrings("src", package_name(dirs, "src/"));
    try std.testing.expectEqualStrings("src/agent", package_name(&.{"{arg}"}, "src/agent/"));
}

test "checks config: plan argv parses, overrides by layer, and substitutes {base}" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var builder: Builder = .{};
    try builder.apply(
        arena,
        "{\"plan\": [\"zig\", \"build\", \"verify_table\", \"--\", \"--json\", \"{base}\"]}",
        null,
    );
    const cfg = builder.config();
    try std.testing.expectEqual(@as(usize, 6), cfg.plan.len);
    const cmd = try plan_command(arena, cfg.plan, "main");
    try std.testing.expectEqualStrings("zig build verify_table -- --json main", cmd);
    const quoted = try plan_command(arena, cfg.plan, "a b;rm");
    try std.testing.expectEqualStrings("zig build verify_table -- --json 'a b;rm'", quoted);
    try builder.apply(arena, "{\"plan\": [\"custom-plan\", \"--base={base}\"]}", null);
    const overridden = try plan_command(arena, builder.config().plan, "origin/main");
    try std.testing.expectEqualStrings("custom-plan --base=origin/main", overridden);
}
