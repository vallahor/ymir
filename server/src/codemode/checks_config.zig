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
const git_run = @import("../git/run.zig");
const platform_paths = @import("../platform/paths.zig");

const EXAMPLE_DEPTH_MAX: u32 = 64;
const ZIG_BUILD_BYTES_MAX: usize = 512 * 1024;
const ZIG_STEPS_MAX: usize = 256;
const ZIG_HINT_STEPS_MAX: usize = 16;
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
    path_env: []const u8 = "",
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
        fresh.path_env = config.path_env;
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
    /// Resolves a runner: explicit checks.json entry wins; for `.tests`, falls back to
    /// zero-config detection from `languages.json` markers + PATH binary availability.
    pub fn resolve_runner(
        config: Config,
        arena: Allocator,
        kind: Kind,
    ) Allocator.Error!?*const Runner {
        if (config.runner(@tagName(kind))) |explicit| return explicit;
        if (kind != .tests) return null;
        const detected = (try config.detect_tests_runner(arena)) orelse return null;
        const copy = try arena.create(Runner);
        copy.* = detected;
        return copy;
    }

    /// True when a `tests{}` runner is configured or auto-detected with its binary on PATH.
    pub fn has_tests_runner(config: Config, arena: Allocator) Allocator.Error!bool {
        return (try config.resolve_runner(arena, .tests)) != null;
    }

    /// Auto-detects a `tests` runner from project markers and `languages.json` when the runner's
    /// executable exists on `path_env`. Returns null when `io`, `launch`, or `path_env` is empty.
    pub fn detect_tests_runner(config: Config, arena: Allocator) Allocator.Error!?Runner {
        const io = config.io orelse return null;
        if (config.launch.len == 0 or config.path_env.len == 0) return null;
        var folder = config.launch;
        const top = try changed_files.git_root(arena, io, folder) orelse folder;
        for (0..EXAMPLE_DEPTH_MAX) |_| {
            if (folder.len == 0) break;
            if (try detect_js_tests_runner(arena, io, folder, config.path_env)) |js_runner| {
                return js_runner;
            }
            for (config.languages.entries) |entry| {
                const lang_id = entry.id;
                if (std.mem.eql(u8, lang_id, "javascript") or
                    std.mem.eql(u8, lang_id, "bun") or
                    std.mem.eql(u8, lang_id, "deno")) continue;
                const hint = std.json.parseFromSliceLeaky(struct {
                    run: []const []const u8 = &.{},
                    args: []const []const u8 = &.{},
                    filter: []const u8 = "",
                    format: []const u8 = "",
                }, arena, entry.get("test") orelse continue, .{
                    .ignore_unknown_fields = true,
                }) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => continue,
                };
                if (hint.run.len == 0 or hint.run[0].len == 0) continue;
                const markers = std.json.parseFromSliceLeaky(
                    []const []const u8,
                    arena,
                    entry.get("markers") orelse continue,
                    .{},
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => continue,
                };
                var matched_marker: ?[]const u8 = null;
                for (markers) |marker| {
                    if (try has_marker_or_src(io, arena, folder, marker)) {
                        matched_marker = marker;
                        break;
                    }
                }
                const mm = matched_marker orelse continue;
                if (try platform_paths.find_program(
                    arena,
                    io,
                    config.path_env,
                    hint.run[0],
                ) == null) continue;
                var default_args = hint.args;
                if (default_args.len == 1 and std.mem.eql(u8, default_args[0], ".") and
                    !try has_marker(io, arena, folder, mm))
                {
                    const src_dir = try std.fs.path.join(arena, &.{ folder, "src" });
                    if (try has_marker(io, arena, src_dir, mm)) {
                        default_args = &.{"src"};
                    }
                }
                var run_words: std.ArrayList([]const u8) = .empty;
                try run_words.appendSlice(arena, hint.run);
                if (hint.filter.len > 0) try run_words.append(arena, hint.filter);
                return .{
                    .id = "tests",
                    .run = run_words.items,
                    .args = default_args,
                    .format = hint.format,
                };
            }
            if (std.mem.eql(u8, folder, top)) break;
            const parent = std.fs.path.dirname(folder) orelse break;
            if (parent.len >= folder.len) break;
            folder = parent;
        }
        return null;
    }

    /// True when `check{}` has at least one configured or language-matched checker on PATH.
    pub fn has_check_tool(config: Config, arena: Allocator) Allocator.Error!bool {
        const io = config.io orelse return false;
        if (config.launch.len == 0 or config.path_env.len == 0) return false;
        for (config.files) |file| {
            if (file.len == 0) continue;
            const data = std.Io.Dir.cwd().readFileAlloc(
                io,
                file,
                arena,
                .limited(json5.BYTES_MAX_DEFAULT),
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            const parsed = json5.parse(arena, data, .{}, null) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            if (parsed == .object) {
                if (parsed.object.get("checks")) |checks_val| {
                    if (checks_val == .array) {
                        for (checks_val.array.items) |item| {
                            if (item != .object) continue;
                            const en = item.object.get("enabled");
                            if (en == null or en.? != .bool or en.?.bool) return true;
                        }
                    }
                }
            }
        }
        var folder = config.launch;
        const top = try changed_files.git_root(arena, io, folder) orelse folder;
        for (0..EXAMPLE_DEPTH_MAX) |_| {
            if (folder.len == 0) break;
            for (config.languages.entries) |entry| {
                const lint = std.json.parseFromSliceLeaky(struct {
                    id: []const u8 = "",
                    run: []const []const u8 = &.{},
                }, arena, entry.get("lint") orelse continue, .{
                    .ignore_unknown_fields = true,
                }) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => continue,
                };
                const prog = if (lint.run.len > 0 and lint.run[0].len > 0)
                    lint.run[0]
                else if (lint.id.len > 0)
                    (try lint_program_by_id(arena, config.languages.entries, lint.id)) orelse continue
                else
                    continue;
                var matched = false;
                if (entry.get("markers")) |raw_markers| {
                    const markers = std.json.parseFromSliceLeaky(
                        []const []const u8,
                        arena,
                        raw_markers,
                        .{},
                    ) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => &[_][]const u8{},
                    };
                    for (markers) |marker| {
                        if (try has_marker_or_src(io, arena, folder, marker)) {
                            matched = true;
                            break;
                        }
                    }
                }
                if (!matched) {
                    if (entry.get("extensions")) |raw_exts| {
                        const exts = std.json.parseFromSliceLeaky(
                            []const []const u8,
                            arena,
                            raw_exts,
                            .{},
                        ) catch |err| switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            else => &[_][]const u8{},
                        };
                        for (exts) |ext| {
                            const pat = try arena.print("*{s}", .{ext});
                            if (try has_marker_or_src(io, arena, folder, pat)) {
                                matched = true;
                                break;
                            }
                        }
                    }
                }
                if (!matched) continue;
                if (try platform_paths.find_program(
                    arena,
                    io,
                    config.path_env,
                    prog,
                ) != null) return true;
            }
            if (std.mem.eql(u8, folder, top)) break;
            const parent = std.fs.path.dirname(folder) orelse break;
            if (parent.len >= folder.len) break;
            folder = parent;
        }
        return false;
    }
};

fn lint_program_by_id(
    arena: Allocator,
    entries: []const @import("../settings/languages.zig").Entry,
    id: []const u8,
) Allocator.Error!?[]const u8 {
    for (entries) |entry| {
        const lint = std.json.parseFromSliceLeaky(struct {
            id: []const u8 = "",
            run: []const []const u8 = &.{},
        }, arena, entry.get("lint") orelse continue, .{
            .ignore_unknown_fields = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (std.mem.eql(u8, lint.id, id) and lint.run.len > 0 and lint.run[0].len > 0) {
            return lint.run[0];
        }
    }
    return null;
}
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
fn has_marker_or_src(
    io: std.Io,
    arena: Allocator,
    folder: []const u8,
    marker: []const u8,
) Allocator.Error!bool {
    if (try has_marker(io, arena, folder, marker)) return true;
    if (std.mem.findAny(u8, marker, "*?[") == null) return false;
    const src_dir = try std.fs.path.join(arena, &.{ folder, "src" });
    if (try has_marker(io, arena, src_dir, marker)) return true;
    // Check 1 level under `src/` (e.g. `src/core/*.c`).
    var dir = std.Io.Dir.cwd().openDir(io, src_dir, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var entries = dir.iterate();
    for (0..64) |_| {
        const entry = (entries.next(io) catch return false) orelse return false;
        if (entry.kind != .directory) continue;
        const sub = try std.fs.path.join(arena, &.{ src_dir, entry.name });
        if (try has_marker(io, arena, sub, marker)) return true;
    }
    return false;
}

fn detect_js_tests_runner(
    arena: Allocator,
    io: std.Io,
    folder: []const u8,
    path_env: []const u8,
) Allocator.Error!?Runner {
    if ((try has_marker(io, arena, folder, "bun.lock")) or
        (try has_marker(io, arena, folder, "bun.lockb")))
    {
        if (try platform_paths.find_program(arena, io, path_env, "bun") != null) {
            return .{
                .id = "tests",
                .run = &.{ "bun", "test", "{args}", "--test-name-pattern={name}" },
                .format = "lines",
            };
        }
    }
    if ((try has_marker(io, arena, folder, "deno.json")) or
        (try has_marker(io, arena, folder, "deno.jsonc")))
    {
        if (try platform_paths.find_program(arena, io, path_env, "deno") != null) {
            return .{
                .id = "tests",
                .run = &.{ "deno", "test", "{args}", "--filter={name}" },
                .format = "lines",
            };
        }
    }
    if (!try has_marker(io, arena, folder, "package.json")) return null;
    if (try has_marker(io, arena, folder, "vitest.config.*")) {
        if (try platform_paths.find_program(arena, io, path_env, "npx") != null) {
            return .{
                .id = "tests",
                .run = &.{ "npx", "vitest", "run", "{args}", "--testNamePattern={name}" },
                .format = "lines",
            };
        }
    }
    if (try has_marker(io, arena, folder, "jest.config.*")) {
        if (try platform_paths.find_program(arena, io, path_env, "npx") != null) {
            return .{
                .id = "tests",
                .run = &.{ "npx", "jest", "{args}", "--testNamePattern={name}" },
                .format = "lines",
            };
        }
    }
    if (try package_json_has_test_script(arena, io, folder)) {
        if (try platform_paths.find_program(arena, io, path_env, "npm") != null) {
            return .{
                .id = "tests",
                .run = &.{ "npm", "test", "--", "{args}" },
                .format = "lines",
            };
        }
    }
    return null;
}

fn package_json_has_test_script(
    arena: Allocator,
    io: std.Io,
    folder: []const u8,
) Allocator.Error!bool {
    const pkg_path = try std.fs.path.join(arena, &.{ folder, "package.json" });
    const raw = std.Io.Dir.cwd().readFileAlloc(
        io,
        pkg_path,
        arena,
        .limited(256 * 1024),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    if (parsed != .object) return false;
    const scripts = parsed.object.get("scripts") orelse return false;
    if (scripts != .object) return false;
    const test_val = scripts.object.get("test") orelse return false;
    if (test_val != .string) return false;
    const cmd = std.mem.trim(u8, test_val.string, " \t\r\n");
    if (cmd.len == 0) return false;
    if (std.mem.find(u8, cmd, "no test specified") != null) return false;
    return true;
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
        if (std.mem.find(u8, word, "{names}") != null and joined.len == 0) continue;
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

/// True when `r` runs `zig build` with a `{args}` placeholder for step/package arguments.
pub fn is_zig_build_args_runner(r: *const Runner) bool {
    if (r.run.len < 3) return false;
    if (!std.mem.eql(u8, r.run[0], "zig") or !std.mem.eql(u8, r.run[1], "build")) return false;
    for (r.run[2..]) |word| {
        if (std.mem.eql(u8, word, "{args}")) return true;
    }
    return false;
}

/// True when `name` follows standard Zig test step naming (`test`, `test_*`, `*_test`, etc.).
pub fn is_zig_test_step(name: []const u8) bool {
    return std.mem.eql(u8, name, "test") or
        std.mem.eql(u8, name, "tests") or
        std.mem.startsWith(u8, name, "test_") or
        std.mem.startsWith(u8, name, "tests_") or
        std.mem.endsWith(u8, name, "_test") or
        std.mem.endsWith(u8, name, "_tests");
}

const ImportEntry = struct { alias: []const u8, path: []const u8 };
const EnumLoopBinding = struct { var_name: []const u8, mod: []const u8, enum_name: []const u8 };

/// Discovers `b.step(...)` step names from `<root>/build.zig`, including comptime
/// `inline for (@typeInfo(...).@"enum".field_names)` prefix loops.
pub fn discover_zig_steps(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
) Allocator.Error![]const []const u8 {
    if (root.len == 0) return &.{};
    const build_path = try std.fs.path.join(arena, &.{ root, "build.zig" });
    const raw = std.Io.Dir.cwd().readFileAlloc(
        io,
        build_path,
        arena,
        .limited(ZIG_BUILD_BYTES_MAX),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    const src = try arena.dupeSentinel(u8, raw, 0);
    const tokens = try tokenize_zig(arena, src);

    var imports: std.ArrayList(ImportEntry) = .empty;
    var bindings: std.ArrayList(EnumLoopBinding) = .empty;
    var steps: std.ArrayList([]const u8) = .empty;

    for (tokens, 0..) |tok, i| {
        // const <alias> = @import("<rel_path>");
        if (tok.tag == .keyword_const and i + 5 < tokens.len and
            tokens[i + 1].tag == .identifier and
            tokens[i + 2].tag == .equal and
            tokens[i + 3].tag == .builtin and
            std.mem.eql(u8, tok_slice(src, tokens[i + 3]), "@import") and
            tokens[i + 4].tag == .l_paren and
            tokens[i + 5].tag == .string_literal)
        {
            if (unquote_zig_string(tok_slice(src, tokens[i + 5]))) |rel_path| {
                if (is_safe_rel_zig_path(rel_path)) {
                    try imports.append(arena, .{
                        .alias = tok_slice(src, tokens[i + 1]),
                        .path = rel_path,
                    });
                }
            }
        }

        // inline for (@typeInfo(mod.Enum).@"enum".field_names) |var|
        if (tok.tag == .keyword_inline and i + 10 < tokens.len and
            tokens[i + 1].tag == .keyword_for and
            tokens[i + 2].tag == .l_paren and
            tokens[i + 3].tag == .builtin and
            std.mem.eql(u8, tok_slice(src, tokens[i + 3]), "@typeInfo") and
            tokens[i + 4].tag == .l_paren)
        {
            var mod: []const u8 = "";
            var enum_name: []const u8 = "";
            var j = i + 5;
            if (j + 2 < tokens.len and tokens[j].tag == .identifier and
                tokens[j + 1].tag == .period and tokens[j + 2].tag == .identifier)
            {
                mod = tok_slice(src, tokens[j]);
                enum_name = tok_slice(src, tokens[j + 2]);
                j += 3;
            } else if (j < tokens.len and tokens[j].tag == .identifier) {
                enum_name = tok_slice(src, tokens[j]);
                j += 1;
            }
            if (enum_name.len > 0 and j + 7 < tokens.len and
                tokens[j].tag == .r_paren and
                tokens[j + 1].tag == .period and
                tokens[j + 2].tag == .identifier and
                tokens[j + 3].tag == .period and
                tokens[j + 4].tag == .identifier and
                std.mem.eql(u8, tok_slice(src, tokens[j + 4]), "field_names") and
                tokens[j + 5].tag == .r_paren and
                tokens[j + 6].tag == .pipe and
                tokens[j + 7].tag == .identifier)
            {
                try bindings.append(arena, .{
                    .var_name = tok_slice(src, tokens[j + 7]),
                    .mod = mod,
                    .enum_name = enum_name,
                });
            }
        }

        // <builder>.step("literal", ...) or <builder>.step("prefix_" ++ var, ...)
        if (tok.tag == .period and i + 3 < tokens.len and
            tokens[i + 1].tag == .identifier and
            std.mem.eql(u8, tok_slice(src, tokens[i + 1]), "step") and
            tokens[i + 2].tag == .l_paren and
            tokens[i + 3].tag == .string_literal)
        {
            const lit = unquote_zig_string(tok_slice(src, tokens[i + 3])) orelse continue;
            if (i + 5 < tokens.len and tokens[i + 4].tag == .plus_plus and
                tokens[i + 5].tag == .identifier)
            {
                const var_name = tok_slice(src, tokens[i + 5]);
                for (bindings.items) |binding| {
                    if (!std.mem.eql(u8, binding.var_name, var_name)) continue;
                    const fields = try enum_fields_for(
                        arena,
                        io,
                        root,
                        src,
                        tokens,
                        imports.items,
                        binding,
                    );
                    for (fields) |field| {
                        const combined = try std.mem.concat(arena, u8, &.{ lit, field });
                        try append_unique_step(arena, &steps, combined);
                    }
                }
            } else {
                try append_unique_step(arena, &steps, lit);
            }
        }
    }
    return steps.items;
}

/// Discovers valid test step names from `build.zig` and any non-flag defaults in `r.args`.
pub fn discover_zig_test_steps(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    r: *const Runner,
) Allocator.Error![]const []const u8 {
    const all = try discover_zig_steps(arena, io, root);
    var out: std.ArrayList([]const u8) = .empty;
    for (all) |step| {
        if (is_zig_test_step(step)) try append_unique_step(arena, &out, step);
    }
    for (r.args) |arg| {
        if (arg.len > 0 and arg[0] != '-') try append_unique_step(arena, &out, arg);
    }
    return out.items;
}

/// Maps short package aliases (e.g. `"app"` -> `"test_app"`) when `test_<item>` exists in
/// `build.zig`, preserving exact step names and flags unchanged.
pub fn resolve_zig_package(
    arena: Allocator,
    steps: []const []const u8,
    item: []const u8,
) Allocator.Error![]const u8 {
    if (item.len == 0 or item[0] == '-' or std.mem.findScalar(u8, item, '/') != null) {
        return item;
    }
    if (is_zig_test_step(item)) return item;
    const candidate = try std.mem.concat(arena, u8, &.{ "test_", item });
    for (steps) |step| {
        if (std.mem.eql(u8, step, candidate)) return candidate;
    }
    return item;
}

/// Extracts the missing step name from `zig build` error output (`error: no step named '...'`).
pub fn missing_zig_step(output: []const u8) ?[]const u8 {
    const marker = "error: no step named '";
    const at = std.mem.find(u8, output, marker) orelse return null;
    const rest = output[at + marker.len ..];
    const end = std.mem.findScalar(u8, rest, '\'') orelse return null;
    const name = rest[0..end];
    if (name.len == 0 or std.mem.findScalar(u8, name, '\n') != null) return null;
    return name;
}

/// Formats a copy-paste hint listing valid `build.zig` test steps when a requested step is missing.
pub fn missing_step_hint(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    r: *const Runner,
    missing: []const u8,
) Allocator.Error![]const u8 {
    const valid = try discover_zig_test_steps(arena, io, root, r);
    if (valid.len == 0) return "";
    const best = pick_suggested_step(valid, r.args, missing);
    const shown_len = @min(valid.len, ZIG_HINT_STEPS_MAX);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "Valid test steps: ");
    for (valid[0..shown_len], 0..) |step, i| {
        if (i > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, step);
    }
    if (valid.len > shown_len) {
        try out.print(arena, " (+{d} more)", .{valid.len - shown_len});
    }
    try out.print(
        arena,
        "\nNext step: tests{{packages={{{s}}}}}",
        .{try std.json.Stringify.valueAlloc(arena, best, .{})},
    );
    return out.items;
}

/// Returns a helpful note when `tests{}` runs default server-only args while only `ui/` files
/// changed in the working tree. Keeps default runner execution unchanged.
pub fn ui_only_changes_note(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    r: *const Runner,
) Allocator.Error![]const u8 {
    if (root.len == 0 or !is_zig_build_args_runner(r)) return "";
    var default_step: []const u8 = "";
    var skips_ui = false;
    for (r.args) |arg| {
        if (std.mem.eql(u8, arg, "-Dui=none") or std.mem.eql(u8, arg, "test_server")) {
            skips_ui = true;
        }
        if (default_step.len == 0 and arg.len > 0 and arg[0] != '-') default_step = arg;
    }
    if (!skips_ui) return "";

    const status = try git_run.run(
        arena,
        io,
        null,
        root,
        &.{ "status", "--porcelain", "-uall" },
        64 * 1024,
    );
    if (!status.success or status.output.len == 0) return "";

    var ui_paths: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, status.output, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len < 4) continue;
        var path = line[3..];
        if (std.mem.find(u8, path, " -> ")) |arrow| path = path[arrow + 4 ..];
        if (path.len >= 2 and path[0] == '"' and path[path.len - 1] == '"') {
            path = path[1 .. path.len - 1];
        }
        if (path.len == 0) continue;
        if (!std.mem.startsWith(u8, path, "ui/")) return "";
        try ui_paths.append(arena, path);
    }
    if (ui_paths.items.len == 0) return "";

    const valid = try discover_zig_test_steps(arena, io, root, r);
    if (valid.len == 0) return "";
    var suggested: std.ArrayList([]const u8) = .empty;
    for (ui_paths.items) |path| {
        const rest = path["ui/".len..];
        const slash = std.mem.findScalar(u8, rest, '/') orelse continue;
        const sub = rest[0..slash];
        if (sub.len == 0) continue;
        const cand = try std.mem.concat(arena, u8, &.{ "test_", sub });
        for (valid) |step| {
            if (std.mem.eql(u8, step, cand)) {
                try append_unique_step(arena, &suggested, step);
                break;
            }
        }
    }
    if (suggested.items.len == 0) {
        for ([_][]const u8{ "ui_test", "gui_test" }) |fallback| {
            for (valid) |step| {
                if (std.mem.eql(u8, step, fallback)) {
                    try append_unique_step(arena, &suggested, step);
                    break;
                }
            }
        }
    }
    if (suggested.items.len == 0) return "";

    var out: std.ArrayList(u8) = .empty;
    try out.print(
        arena,
        "Note: only ui/ files changed; default tests{{}} ran {s}. Next step: tests{{packages={{",
        .{if (default_step.len > 0) default_step else "default"},
    );
    for (suggested.items, 0..) |step, i| {
        if (i > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, try std.json.Stringify.valueAlloc(arena, step, .{}));
    }
    try out.appendSlice(arena, "}}");
    return out.items;
}

fn pick_suggested_step(
    valid: []const []const u8,
    default_args: []const []const u8,
    missing: []const u8,
) []const u8 {
    const trimmed = std.mem.trimEnd(u8, missing, "/");
    const needle = if (std.mem.findScalarLast(u8, trimmed, '/')) |slash|
        trimmed[slash + 1 ..]
    else
        trimmed;
    if (needle.len > 0) {
        for (valid) |step| {
            if (step.len == "test_".len + needle.len and
                std.mem.startsWith(u8, step, "test_") and
                std.ascii.eqlIgnoreCase(step["test_".len..], needle))
            {
                return step;
            }
            if (step.len == needle.len + "_test".len and
                std.mem.endsWith(u8, step, "_test") and
                std.ascii.eqlIgnoreCase(step[0..needle.len], needle))
            {
                return step;
            }
        }
        for (valid) |step| {
            if (std.ascii.findIgnoreCase(step, needle) != null) return step;
        }
    }
    for (default_args) |arg| {
        if (arg.len == 0 or arg[0] == '-') continue;
        for (valid) |step| {
            if (std.mem.eql(u8, step, arg)) return step;
        }
    }
    return valid[0];
}

fn tokenize_zig(arena: Allocator, src: [:0]const u8) Allocator.Error![]const std.zig.Token {
    var tokenizer: std.zig.Tokenizer = .init(src);
    var out: std.ArrayList(std.zig.Token) = .empty;
    while (true) {
        const tok = tokenizer.next();
        if (tok.tag == .eof) break;
        try out.append(arena, tok);
    }
    return out.items;
}

fn tok_slice(src: [:0]const u8, tok: std.zig.Token) []const u8 {
    return src[tok.loc.start..tok.loc.end];
}

fn unquote_zig_string(raw: []const u8) ?[]const u8 {
    if (raw.len < 2 or raw[0] != '"' or raw[raw.len - 1] != '"') return null;
    const inner = raw[1 .. raw.len - 1];
    if (inner.len == 0 or std.mem.findScalar(u8, inner, '\\') != null) return null;
    return inner;
}

fn is_safe_rel_zig_path(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/' or !std.mem.endsWith(u8, path, ".zig")) return false;
    if (std.mem.findScalar(u8, path, '\\') != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

fn append_unique_step(
    arena: Allocator,
    list: *std.ArrayList([]const u8),
    step: []const u8,
) Allocator.Error!void {
    if (step.len == 0 or list.items.len >= ZIG_STEPS_MAX) return;
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, step)) return;
    }
    try list.append(arena, step);
}

fn enum_fields_for(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    build_src: [:0]const u8,
    build_tokens: []const std.zig.Token,
    imports: []const ImportEntry,
    binding: EnumLoopBinding,
) Allocator.Error![]const []const u8 {
    if (binding.mod.len == 0) {
        return extract_enum_fields(arena, build_src, build_tokens, binding.enum_name);
    }
    var rel: ?[]const u8 = null;
    for (imports) |imp| {
        if (std.mem.eql(u8, imp.alias, binding.mod)) {
            rel = imp.path;
            break;
        }
    }
    const import_rel = rel orelse return &.{};
    const full = try std.fs.path.join(arena, &.{ root, import_rel });
    const raw = std.Io.Dir.cwd().readFileAlloc(
        io,
        full,
        arena,
        .limited(ZIG_BUILD_BYTES_MAX),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    const mod_src = try arena.dupeSentinel(u8, raw, 0);
    const mod_tokens = try tokenize_zig(arena, mod_src);
    return extract_enum_fields(arena, mod_src, mod_tokens, binding.enum_name);
}

fn extract_enum_fields(
    arena: Allocator,
    src: [:0]const u8,
    tokens: []const std.zig.Token,
    enum_name: []const u8,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (tokens, 0..) |tok, i| {
        if (tok.tag != .keyword_const or i + 4 >= tokens.len) continue;
        if (tokens[i + 1].tag != .identifier or
            !std.mem.eql(u8, tok_slice(src, tokens[i + 1]), enum_name)) continue;
        if (tokens[i + 2].tag != .equal or tokens[i + 3].tag != .keyword_enum) continue;
        var j = i + 4;
        if (j < tokens.len and tokens[j].tag == .l_paren) {
            var paren_depth: u32 = 1;
            j += 1;
            while (j < tokens.len and paren_depth > 0) : (j += 1) {
                if (tokens[j].tag == .l_paren) paren_depth += 1;
                if (tokens[j].tag == .r_paren) paren_depth -= 1;
            }
        }
        if (j >= tokens.len or tokens[j].tag != .l_brace) continue;
        j += 1;
        var depth: u32 = 1;
        var expect_field = true;
        while (j < tokens.len and depth > 0) : (j += 1) {
            const t = tokens[j].tag;
            if (t == .l_brace) {
                depth += 1;
                continue;
            }
            if (t == .r_brace) {
                depth -= 1;
                continue;
            }
            if (depth != 1) continue;
            if (expect_field) {
                if (t == .keyword_pub or t == .keyword_fn or t == .keyword_const or
                    t == .keyword_var or t == .keyword_test or t == .keyword_comptime)
                {
                    break;
                }
                if (t == .identifier) {
                    var name = tok_slice(src, tokens[j]);
                    if (name.len > 3 and std.mem.startsWith(u8, name, "@\"") and
                        name[name.len - 1] == '"')
                    {
                        name = name[2 .. name.len - 1];
                    }
                    try append_unique_step(arena, &out, name);
                    expect_field = false;
                }
            } else if (t == .comma) {
                expect_field = true;
            }
        }
        break;
    }
    return out.items;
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

test "checks config: discovers build.zig test steps, resolves short aliases, and hints on missing" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "tools");
    try tmp.dir.writeFile(io, .{
        .sub_path = "tools/roots.zig",
        .data = "pub const Root = enum { server, app, gui, tui, client, ymui };\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "build.zig",
        .data =
        \\const std = @import("std");
        \\const roots = @import("tools/roots.zig");
        \\pub fn build(b: *std.Build) void {
        \\    _ = b.step("test", "Run all");
        \\    _ = b.step("ui_test", "Run UI");
        \\    _ = b.step("gui", "Install GUI");
        \\    inline for (@typeInfo(roots.Root).@"enum".field_names) |name| {
        \\        _ = b.step("test_" ++ name, "Run " ++ name);
        \\    }
        \\}
        ,
    });
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const runner: Runner = .{
        .id = "tests",
        .run = &.{ "zig", "build", "{args}", "-Dfilter={name}" },
        .args = &.{ "test_server", "-Dui=none" },
        .format = "zig",
    };
    try std.testing.expect(is_zig_build_args_runner(&runner));

    const steps = try discover_zig_steps(arena, io, root);
    try std.testing.expectEqualStrings("test_app", try resolve_zig_package(arena, steps, "app"));
    try std.testing.expectEqualStrings("test_gui", try resolve_zig_package(arena, steps, "gui"));
    try std.testing.expectEqualStrings("test_tui", try resolve_zig_package(arena, steps, "tui"));
    try std.testing.expectEqualStrings(
        "test_client",
        try resolve_zig_package(arena, steps, "client"),
    );
    try std.testing.expectEqualStrings(
        "test_server",
        try resolve_zig_package(arena, steps, "server"),
    );
    try std.testing.expectEqualStrings("test_ymui", try resolve_zig_package(arena, steps, "ymui"));
    // Exact step names and unknown aliases stay unchanged.
    try std.testing.expectEqualStrings("ui_test", try resolve_zig_package(arena, steps, "ui_test"));
    try std.testing.expectEqualStrings(
        "test_app",
        try resolve_zig_package(arena, steps, "test_app"),
    );
    try std.testing.expectEqualStrings("bogus", try resolve_zig_package(arena, steps, "bogus"));
    try std.testing.expectEqualStrings(
        "-Dui=none",
        try resolve_zig_package(arena, steps, "-Dui=none"),
    );
    try std.testing.expectEqualStrings("ui", missing_zig_step("error: no step named 'ui'\n").?);
    const hint_ui = try missing_step_hint(arena, io, root, &runner, "ui");
    try std.testing.expect(std.mem.find(u8, hint_ui, "Valid test steps:") != null);
    try std.testing.expect(std.mem.find(u8, hint_ui, "test_app") != null);
    try std.testing.expect(
        std.mem.find(u8, hint_ui, "Next step: tests{packages={\"ui_test\"}}") != null,
    );
    const hint_path = try missing_step_hint(arena, io, root, &runner, "ui/app");
    try std.testing.expect(
        std.mem.find(u8, hint_path, "Next step: tests{packages={\"test_app\"}}") != null,
    );
}

test "checks config: discovers repo build.zig steps and notes ui-only changes for default args" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;

    const repo_steps = try discover_zig_steps(arena, io, ".");
    try std.testing.expectEqualStrings(
        "test_app",
        try resolve_zig_package(arena, repo_steps, "app"),
    );
    try std.testing.expectEqualStrings(
        "test_gui",
        try resolve_zig_package(arena, repo_steps, "gui"),
    );
    try std.testing.expectEqualStrings(
        "test_tui",
        try resolve_zig_package(arena, repo_steps, "tui"),
    );
    try std.testing.expectEqualStrings(
        "test_client",
        try resolve_zig_package(arena, repo_steps, "client"),
    );
    try std.testing.expectEqualStrings(
        "test_server",
        try resolve_zig_package(arena, repo_steps, "server"),
    );
    try std.testing.expectEqualStrings(
        "test_ymui",
        try resolve_zig_package(arena, repo_steps, "ymui"),
    );

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ui/app");
    try tmp.dir.writeFile(io, .{
        .sub_path = "build.zig",
        .data =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    _ = b.step("test_server", "server");
        \\    _ = b.step("test_app", "app");
        \\}
        ,
    });
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const init_res = try git_run.run(arena, io, null, root, &.{ "init", "-q" }, 4096);
    if (!init_res.success) return error.SkipZigTest;
    _ = try git_run.run(arena, io, null, root, &.{ "add", "build.zig" }, 4096);
    _ = try git_run.run(arena, io, null, root, &.{
        "-c",     "user.name=Test",
        "-c",     "user.email=test@example.com",
        "commit", "-q",
        "-m",     "init",
    }, 4096);
    try tmp.dir.writeFile(io, .{ .sub_path = "ui/app/panel.zig", .data = "pub const x = 1;\n" });

    const runner: Runner = .{
        .id = "tests",
        .run = &.{ "zig", "build", "{args}", "-Dfilter={name}" },
        .args = &.{ "test_server", "-Dui=none" },
        .format = "zig",
    };
    const ui_note = try ui_only_changes_note(arena, io, root, &runner);
    try std.testing.expect(
        std.mem.find(u8, ui_note, "Next step: tests{packages={\"test_app\"}}") != null,
    );

    // Once a non-ui file changes too, no ui-only note is emitted.
    try tmp.dir.createDirPath(io, "server");
    try tmp.dir.writeFile(io, .{ .sub_path = "server/main.zig", .data = "pub const y = 2;\n" });
    try std.testing.expectEqualStrings("", try ui_only_changes_note(arena, io, root, &runner));
}

test "checks config: zero-config detects tests and check runners via markers and PATH" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.createDirPath(io, "bin");
    for ([_][]const u8{ "go", "bun", "npm", "zig" }) |exe| {
        const sub = try std.fs.path.join(arena, &.{ "bin", exe });
        try tmp.dir.writeFile(io, .{ .sub_path = sub, .data = "#!/bin/sh\nexit 0\n" });
        const f = try tmp.dir.openFile(io, sub, .{});
        defer f.close(io);
        try f.setPermissions(io, .executable_file);
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const bin_dir = try std.fs.path.join(arena, &.{ root, "bin" });
    const languages = @import("../settings/languages.zig");
    const table = try languages.merge(arena, &.{});

    // Go project -> go test with -run={name} and default ./...
    try tmp.dir.createDirPath(io, "go_proj");
    try tmp.dir.writeFile(io, .{ .sub_path = "go_proj/go.mod", .data = "module demo\n" });
    const go_cfg: Config = .{
        .io = io,
        .launch = try std.fs.path.join(arena, &.{ root, "go_proj" }),
        .path_env = bin_dir,
        .languages = table,
    };
    const go_r = (try go_cfg.resolve_runner(arena, .tests)).?;
    try std.testing.expectEqualStrings("gotest", go_r.format);
    try std.testing.expectEqualStrings("go test ./... -run=TestFoo", try words(arena, go_r, &.{}, &.{"TestFoo"}));
    try std.testing.expectEqualStrings("go test ./...", try words(arena, go_r, &.{}, &.{}));
    try std.testing.expect(try go_cfg.has_check_tool(arena));

    // Bun project -> bun test
    try tmp.dir.createDirPath(io, "bun_proj");
    try tmp.dir.writeFile(io, .{ .sub_path = "bun_proj/bun.lock", .data = "" });
    const bun_cfg: Config = .{
        .io = io,
        .launch = try std.fs.path.join(arena, &.{ root, "bun_proj" }),
        .path_env = bin_dir,
        .languages = table,
    };
    const bun_r = (try bun_cfg.resolve_runner(arena, .tests)).?;
    try std.testing.expectEqualStrings(
        "bun test --test-name-pattern=add",
        try words(arena, bun_r, &.{}, &.{"add"}),
    );

    // package.json without scripts.test -> no auto-detected tests runner
    try tmp.dir.createDirPath(io, "js_notest");
    try tmp.dir.writeFile(io, .{
        .sub_path = "js_notest/package.json",
        .data = "{\"name\":\"demo\",\"scripts\":{\"test\":\"echo \\\"Error: no test specified\\\" && exit 1\"}}",
    });
    const js_none: Config = .{
        .io = io,
        .launch = try std.fs.path.join(arena, &.{ root, "js_notest" }),
        .path_env = bin_dir,
        .languages = table,
    };
    try std.testing.expect(try js_none.resolve_runner(arena, .tests) == null);

    // Docs-only project -> neither check nor tests
    try tmp.dir.createDirPath(io, "docs_only");
    try tmp.dir.writeFile(io, .{ .sub_path = "docs_only/README.md", .data = "# hi\n" });
    const docs_cfg: Config = .{
        .io = io,
        .launch = try std.fs.path.join(arena, &.{ root, "docs_only" }),
        .path_env = bin_dir,
        .languages = table,
    };
    try std.testing.expect(!try docs_cfg.has_check_tool(arena));
    try std.testing.expect(!try docs_cfg.has_tests_runner(arena));

    // Empty path_env -> no auto-detection
    const no_path: Config = .{
        .io = io,
        .launch = try std.fs.path.join(arena, &.{ root, "go_proj" }),
        .languages = table,
    };
    try std.testing.expect(try no_path.resolve_runner(arena, .tests) == null);
}
