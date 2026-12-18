//! The block after a bash call that ran a test or check command the project knows (its
//! checks.json runners and checks, or a language's test commands with a format and its check
//! commands): the failures or diagnostics of its output, each with its enclosing definition and
//! source line, and one hint line with the next call. The raw output stays before it; a passing
//! command gets no block; the block is cut at KNOWN_MAX bytes.
//!
//! known_block reads files as the block needs them: the source lines of the frames and of the
//! diagnostics, and the checks.json files of `config` again (as tests{} does). It runs nothing.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Writer = std.Io.Writer;
const test_report = @import("../codemode/test_report.zig");
const checks_config = @import("../codemode/checks_config.zig");
const lint_config = @import("../checks/config.zig");
const languages = @import("../settings/languages.zig");
const Finder = @import("../scout/finder.zig");
const line_finder = @import("../scout/line_finder.zig");
const paths = @import("../platform/paths.zig");
const bash_facts = @import("bash_facts.zig");

/// The bytes of a block at most.
pub const KNOWN_MAX: u32 = 1500;
/// The failures or diagnostics a block shows at most.
pub const KNOWN_ITEMS: u32 = 5;
/// The error locations error_lines and check_items give at most.
pub const ERRORS_MAX: u32 = 20;
/// The parts of one command chain that known_command reads at most.
const SEGMENTS_MAX: u32 = 1024;
/// The bytes of a source file that a block reads lines from at most.
const SOURCE_BYTES_MAX: u32 = 8 << 20;
/// The attribute lines above a definition that its signature takes at most.
const ATTRIBUTES_MAX: u32 = 4;
/// The bytes of a frame's signature in the block.
const SIGNATURE_MAX: u32 = 80;
const WHITESPACE = " \t\r\n\x0b\x0c";

pub const KnownKind = enum { none, tests, check };

/// A known command: what it runs and how its output is read.
pub const Known = struct {
    kind: KnownKind = .none,
    /// tests: the parser of its output; null for a check.
    format: ?test_report.Format = null,
    /// The command as matched: "odin test", "test.sh".
    label: []const u8 = "",
    /// Its arguments that are not flags (packages, folders).
    items: []const []const u8 = &.{},
    /// Where a bare file name is looked for ({arg}: each item).
    dirs: []const []const u8 = &.{},
    /// The project's tests runner: tests{} runs the same.
    runner: bool = false,
    /// The folder of a "cd DIR" before it in the chain; "": none.
    cd: []const u8 = "",
    /// The project has a tests runner (a built-in command did not go through it).
    tests: bool = false,
};

/// The project's commands that known_command matches before and after the languages' ones.
pub const Project = struct {
    runners: []const checks_config.Runner = &.{},
    checks: []const lint_config.Checker = &.{},
};

/// One error location of an output.
pub const ErrLine = struct {
    file: []const u8,
    line: u32,
    col: u32,
    text: []const u8,
    count: u32 = 1,
};

/// What known_block reads besides the call's own facts.
pub const Context = struct {
    io: Io,
    /// The checks.json files, the runners and the languages table (the harness's checks).
    config: checks_config.Config,
    /// The definitions of a source file; null: the line finder.
    finder: ?Finder = null,
};

const Builtin = struct {
    words: []const []const u8,
    kind: KnownKind,
    format: ?test_report.Format,
};

/// A bare file name: in the command's folder argument, else where it ran.
const BUILTIN_DIRS: []const []const u8 = &.{ "{arg}", "." };

/// The languages' test commands whose output a parser reads (a format), then their check
/// commands.
fn builtins(arena: Allocator, table: *const languages.Table) Allocator.Error![]const Builtin {
    const TestCommand = struct { run: []const []const u8 = &.{}, format: []const u8 = "" };
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    var out: std.ArrayList(Builtin) = .empty;
    for (table.entries) |*entry| {
        const raw = entry.get("test_commands") orelse continue;
        const list = std.json.parseFromSliceLeaky(
            []const TestCommand,
            arena,
            raw,
            options,
        ) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
        for (list) |t| {
            if (t.format.len == 0) continue;
            try out.append(arena, .{
                .words = t.run,
                .kind = .tests,
                .format = test_report.format_of(t.format),
            });
        }
    }
    for (table.entries) |*entry| {
        const raw = entry.get("check_commands") orelse continue;
        const list = std.json.parseFromSliceLeaky(
            []const []const []const u8,
            arena,
            raw,
            options,
        ) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
        for (list) |c| try out.append(arena, .{ .words = c, .kind = .check, .format = null });
    }
    return out.items;
}

/// The words of one simple command without what only wraps it: K=V, time, env, timeout N,
/// npx, uv run, python -m, sh or bash before a script; "./" before the program.
fn bare_words(arena: Allocator, seg: []const u8) Allocator.Error![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < seg.len) {
        while (i < seg.len and std.mem.findScalar(u8, WHITESPACE, seg[i]) != null) : (i += 1) {}
        if (i >= seg.len) break;
        const start = i;
        var quote: u8 = 0;
        while (i < seg.len) : (i += 1) {
            const c = seg[i];
            if (quote != 0) {
                if (c == quote) {
                    quote = 0;
                } else if (quote == '"' and c == '\\' and i + 1 < seg.len) {
                    i += 1;
                }
            } else if (c == '\'' or c == '"') {
                quote = c;
            } else if (std.mem.findScalar(u8, WHITESPACE, c) != null) {
                break;
            }
        }
        var tok = seg[start..i];
        if (tok.len >= 2 and ((tok[0] == '\'' and tok[tok.len - 1] == '\'') or
            (tok[0] == '"' and tok[tok.len - 1] == '"')))
        {
            const inner = tok[1 .. tok.len - 1];
            if (std.mem.findScalar(u8, inner, tok[0]) == null) tok = inner;
        }
        try list.append(arena, tok);
    }
    var w = list.items;
    // Each pass drops at least one word.
    while (w.len > 0) {
        const x = w[0];
        if (std.mem.findScalar(u8, x, '=')) |eq| {
            if (eq > 0 and std.mem.findScalar(u8, x[0..eq], '/') == null) {
                w = w[1..];
                continue;
            }
        }
        if (one_of(x, &.{ "time", "env", "command", "exec", "npx", "nice" })) {
            w = w[1..];
        } else if (one_of(x, &.{ "timeout", "gtimeout" })) {
            w = w[@min(2, w.len)..];
        } else if (one_of(x, &.{ "uv", "poetry", "pnpm", "yarn" }) and w.len > 1 and
            one_of(w[1], &.{ "run", "exec" }))
        {
            w = w[2..];
        } else if (std.mem.startsWith(u8, x, "python") and w.len > 2 and eql(w[1], "-m")) {
            w = w[2..];
        } else if (one_of(x, &.{ "sh", "bash" }) and w.len > 1 and
            !std.mem.startsWith(u8, w[1], "-"))
        {
            w = w[1..];
        } else {
            w[0] = trim_prefix(w[0], "./");
            return w;
        }
    }
    return w;
}

/// The arguments of `w` after `n`: not flags, up to a redirect.
fn args_after(
    arena: Allocator,
    w: []const []const u8,
    n: usize,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (w[@min(n, w.len)..]) |x| {
        if (std.mem.findAny(u8, x, "<>") != null) break;
        if (std.mem.startsWith(u8, x, "-")) continue;
        try out.append(arena, x);
    }
    return out.items;
}

/// Reuse requires a single test with its own exit status. A chain can mask a test's failure
/// or perform other work; a redirection or expansion can have effects of its own.
pub fn single_test(
    arena: Allocator,
    context: Context,
    cmd: []const u8,
) Allocator.Error!?test_report.Format {
    if (std.mem.findAny(u8, cmd, "\\;|&<>\n\r`$(){}*?[]~#") != null) return null;
    const config = try context.config.reread(arena);
    const words = try bare_words(arena, cmd);
    if (words.len == 0) return null;
    for (config.runners) |runner| {
        const kind = std.meta.stringToEnum(checks_config.Kind, runner.id) orelse continue;
        if (kind != .tests) continue;
        const prefix = try runner_prefix(arena, &runner);
        if (prefix.len == 0 or words.len < prefix.len) continue;
        if (same_words(prefix, words[0..prefix.len])) {
            return if (runner.format.len == 0) .lines else test_report.format_of(runner.format);
        }
    }
    const known = try known_command(arena, cmd, &config.languages, null);
    return if (known.kind == .tests) known.format else null;
}

/// Which known test or check command `cmd` runs: the first one of its chain (a; b && c | d).
/// `table`: the languages' commands; `project`: the project's runners and checks (null: the
/// languages' commands only).
pub fn known_command(
    arena: Allocator,
    cmd: []const u8,
    table: *const languages.Table,
    project: ?Project,
) Allocator.Error!Known {
    const separators = [_][]const u8{ "&&", "||", ";", "|", "\n" };
    const list = try builtins(arena, table);
    var cd: []const u8 = "";
    var rest = cmd;
    for (0..SEGMENTS_MAX) |_| {
        if (rest.len == 0) break;
        var cut = rest.len;
        var skip: usize = 0;
        for (separators) |sep| {
            const i = std.mem.find(u8, rest, sep) orelse continue;
            if (i < cut) {
                cut = i;
                skip = sep.len;
            }
        }
        const seg = rest[0..cut];
        rest = rest[@min(cut + skip, rest.len)..];
        const w = try bare_words(arena, seg);
        if (w.len == 0) continue;
        if (eql(w[0], "cd")) {
            cd = if (w.len > 1) w[1] else "";
            continue;
        }
        if (project) |p| {
            if (try runner_match(arena, p, w, cd)) |known| return known;
        }
        for (list) |b| {
            if (w.len < b.words.len) continue;
            if (!same_words(b.words, w[0..b.words.len])) continue;
            var tests = false;
            if (project) |p| tests = has_tests_runner(p);
            return .{
                .kind = b.kind,
                .format = b.format,
                .label = try std.mem.join(arena, " ", b.words),
                .items = try args_after(arena, w, b.words.len),
                .dirs = BUILTIN_DIRS,
                .cd = cd,
                .tests = tests,
            };
        }
        if (project) |p| {
            for (p.checks) |*k| {
                const rw = try bare_words(arena, try std.mem.join(arena, " ", k.run));
                if (rw.len < 2 or std.mem.findScalar(u8, rw[1], '{') != null) continue;
                if (w.len < 2 or !eql(rw[0], w[0]) or !eql(rw[1], w[1])) continue;
                return .{
                    .kind = .check,
                    .label = try std.mem.join(arena, " ", w[0..2]),
                    .items = try args_after(arena, w, 2),
                    .cd = cd,
                };
            }
        }
    }
    return .{};
}

/// The project's tests or headless runner that runs the words `w`; null: none.
fn runner_match(
    arena: Allocator,
    project: Project,
    w: []const []const u8,
    cd: []const u8,
) Allocator.Error!?Known {
    for (project.runners) |*r| {
        const id = std.meta.stringToEnum(checks_config.Kind, r.id) orelse continue;
        const rw = try runner_prefix(arena, r);
        if (rw.len == 0 or w.len < rw.len or !same_words(rw, w[0..rw.len])) continue;
        const n = rw.len;
        const format: test_report.Format = if (r.format.len > 0)
            test_report.format_of(r.format)
        else switch (id) {
            .headless => .headless,
            .tests => .lines,
        };
        return .{
            .kind = .tests,
            .format = format,
            .label = try std.mem.join(arena, " ", w[0..n]),
            .items = try args_after(arena, w, n),
            .dirs = r.dirs,
            .runner = id == .tests,
            .cd = cd,
        };
    }
    return null;
}

/// The words that start each command of runner `r`: its run words up to the first placeholder,
/// `{args}` as the runner's own args, without the wrappers that bare_words drops.
fn runner_prefix(
    arena: Allocator,
    r: *const checks_config.Runner,
) Allocator.Error![]const []const u8 {
    var literal: std.ArrayList([]const u8) = .empty;
    for (r.run) |word| {
        if (eql(word, "{args}")) {
            try literal.appendSlice(arena, r.args);
            break;
        }
        if (std.mem.findScalar(u8, word, '{') != null) break;
        try literal.append(arena, word);
    }
    return bare_words(arena, try std.mem.join(arena, " ", literal.items));
}

fn has_tests_runner(project: Project) bool {
    for (project.runners) |r| {
        const id = std.meta.stringToEnum(checks_config.Kind, r.id) orelse continue;
        switch (id) {
            .tests => return true,
            .headless => {},
        }
    }
    return false;
}

/// One frame of a failure inside the project, as the block shows it.
const Frame = struct {
    path: []const u8,
    line: u32,
    symbol: []const u8 = "",
    signature: []const u8 = "",
    text: []const u8 = "",
};

/// The source lines and definitions of the files a block reads, read once each.
const Sources = struct {
    io: Io,
    finder: ?Finder,
    lines: std.StringHashMapUnmanaged([]const []const u8) = .empty,
    defs: std.StringHashMapUnmanaged([]const Finder.Def) = .empty,

    /// The lines of the file at `full` (the last line end gives an empty last line); empty:
    /// unreadable.
    fn lines_of(
        s: *Sources,
        arena: Allocator,
        full: []const u8,
    ) Allocator.Error![]const []const u8 {
        if (s.lines.get(full)) |l| return l;
        const limit: std.Io.Limit = .limited(SOURCE_BYTES_MAX);
        const data = Io.Dir.cwd().readFileAlloc(s.io, full, arena, limit) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
        var out: std.ArrayList([]const u8) = .empty;
        if (data) |bytes| {
            var it = std.mem.splitScalar(u8, bytes, '\n');
            while (it.next()) |l| try out.append(arena, std.mem.trimEnd(u8, l, "\r"));
        }
        try s.lines.put(arena, full, out.items);
        return out.items;
    }

    /// The innermost definition of the file at `full` that holds `line`; null: none.
    fn enclosing(
        s: *Sources,
        arena: Allocator,
        full: []const u8,
        line: u32,
    ) Allocator.Error!?Finder.Def {
        if (s.defs.get(full)) |list| return Finder.enclosing(list, line);
        const lines = try s.lines_of(arena, full);
        const data = try std.mem.join(arena, "\n", lines);
        var list: []const Finder.Def = &.{};
        if (s.finder) |finder| {
            if (try finder.defs(arena, full, data)) |found| list = found;
        } else if (line_finder.syntax_of(full)) |syntax| {
            list = try line_finder.defs(arena, syntax, data);
        }
        try s.defs.put(arena, full, list);
        return Finder.enclosing(list, line);
    }
};

/// The block for a failed known command; "" when `cmd` is not one or its output holds nothing
/// the parsers know. `dir`: where it ran ("" or `base`: not tracked; a "cd DIR" before the
/// command then gives it); `base`: the session's folder (paths are shown relative to it). An
/// exit 0 is read only in a chain (odin test | tail, odin test; echo: the exit is the last
/// command's). A test run whose output has no failure but has compile errors gets the check
/// block.
pub fn known_block(
    arena: Allocator,
    context: Context,
    cmd: []const u8,
    dir: []const u8,
    base: []const u8,
    output: []const u8,
    code: i64,
) Allocator.Error![]const u8 {
    if (cmd.len == 0) return "";
    if (code == 0 and std.mem.findAny(u8, cmd, "|;&\n") == null) return "";
    const config = try context.config.reread(arena);
    const checkers = try lint_config.load(arena, context.io, &config.languages, config.files);
    const k = try known_command(arena, cmd, &config.languages, .{
        .runners = config.runners,
        .checks = checkers,
    });
    switch (k.kind) {
        .none => return "",
        .tests, .check => {},
    }
    var run_dir = if (dir.len > 0) dir else base;
    if (k.cd.len > 0 and eql(run_dir, base) and std.mem.findAny(u8, k.cd, "$~`") == null) {
        run_dir = if (std.fs.path.isAbsolute(k.cd))
            k.cd
        else
            try arena.print("{s}/{s}", .{ std.mem.trimEnd(u8, base, "/"), k.cd });
        if (std.fs.path.isAbsolute(run_dir)) {
            run_dir = try std.fs.path.resolveAlloc(arena, &.{run_dir});
        }
    }
    // run_dir from base, "a/b/" (absolute when outside).
    var prefix: []const u8 = "";
    if (!eql(run_dir, base)) {
        const pre = try arena.print("{s}/", .{std.mem.trimEnd(u8, base, "/")});
        const rel = if (std.mem.startsWith(u8, run_dir, pre)) run_dir[pre.len..] else run_dir;
        prefix = try arena.print("{s}/", .{rel});
    }
    var sources: Sources = .{ .io = context.io, .finder = context.finder };
    if (k.format) |format| {
        if (try tests_block(arena, &sources, k, format, run_dir, prefix, output, code)) |block| {
            return block;
        }
    }
    return check_block(arena, &sources, k, run_dir, prefix, output);
}

/// The block of a test run: null when its output holds no failure (the check block may still
/// read it), "" when it holds nothing to show.
fn tests_block(
    arena: Allocator,
    sources: *Sources,
    k: Known,
    format: test_report.Format,
    run_dir: []const u8,
    prefix: []const u8,
    output: []const u8,
    code: i64,
) Allocator.Error!?[]const u8 {
    assert(k.kind == .tests);
    var report = try test_report.parse(arena, format, output);
    var failures: std.ArrayList(test_report.Failure) = .empty;
    try failures.appendSlice(arena, report.failures);
    if (format == .headless) {
        // A failed script is a failure at its line.
        for (report.scripts) |x| {
            if (x.ok) continue;
            const message = if (x.step.len == 0)
                x.got
            else
                try arena.print("{s}: {s}", .{ x.step, x.got });
            try failures.append(arena, .{
                .name = x.script,
                .path = x.script,
                .line = x.line,
                .message = if (message.len > 0) message else "failed",
            });
        }
    }
    if (code == 0) {
        // A chain's exit 0 (odin test | tail): the error lines of a package that printed its
        // Finished line are its tests' own log. A package without one keeps them: it did not
        // compile.
        var kept: usize = 0;
        for (failures.items) |f| {
            if (eql(f.name, "build") and f.finished) continue;
            failures.items[kept] = f;
            kept += 1;
        }
        const dropped = failures.items.len - kept;
        failures.shrinkRetainingCapacity(kept);
        report.failed = @intCast(kept);
        if (kept == 0 and (report.passed > 0 or dropped > 0)) return "";
    }
    if (failures.items.len == 0) return null;
    const real_root = real_or_same(arena, sources.io, run_dir);
    const frames = try arena.alloc([]const Frame, failures.items.len);
    for (failures.items, frames) |*f, *list| {
        f.path = try resolve_file(
            arena,
            sources.io,
            run_dir,
            real_root,
            f.path,
            f.pkg,
            k.dirs,
            k.items,
        );
        list.* = try frames_of(arena, sources, run_dir, real_root, f.*, k);
        if (f.path.len > 0 and !std.fs.path.isAbsolute(f.path)) {
            f.path = try arena.print("{s}{s}", .{ prefix, trim_prefix(f.path, "./") });
        }
        const owned = try arena.dupe(Frame, list.*);
        for (owned) |*x| {
            if (std.fs.path.isAbsolute(x.path)) continue;
            x.path = try arena.print("{s}{s}", .{ prefix, trim_prefix(x.path, "./") });
        }
        list.* = owned;
    }
    report.failures = failures.items;
    var text: Writer.Allocating = .init(arena);
    write_report(&text.writer, report, frames, code) catch return error.OutOfMemory;
    var txt: []const u8 = text.written();
    var builds: usize = 0;
    for (failures.items) |f| {
        if (eql(f.name, "build")) builds += 1;
    }
    const compile_only = builds == failures.items.len;
    if (compile_only and report.passed == 0) {
        // It did not compile: no test ran.
        if (std.mem.findScalar(u8, txt, '\n')) |nl| {
            if (nl > 0) txt = try arena.print(
                "does not compile: {d} error{s}{s}",
                .{ builds, if (builds == 1) "" else "s", txt[nl..] },
            );
        }
    }
    var b: Writer.Allocating = .init(arena);
    const w = &b.writer;
    w.print("[tests · {s}] {s}\n", .{ k.label, txt }) catch return error.OutOfMemory;
    var path: []const u8 = "";
    var line: u32 = 0;
    for (failures.items, frames) |f, list| {
        if (list.len > 0) {
            path, line = .{ list[0].path, list[0].line };
            break;
        }
        if (f.path.len > 0 and f.line > 0) {
            path, line = .{ f.path, f.line };
            break;
        }
    }
    if (path.len == 0) return try cut_block(arena, b.written());
    write_tests_hint(w, k, path, line, compile_only) catch return error.OutOfMemory;
    return try cut_block(arena, b.written());
}

fn write_tests_hint(
    w: *Writer,
    k: Known,
    path: []const u8,
    line: u32,
    compile_only: bool,
) Writer.Error!void {
    try w.writeAll("hint: read{path=");
    try write_quoted(w, path);
    const start = @max(1, @as(i64, line) - 5);
    try w.print(
        ",lines={{{d},{d}}}}} opens the {s}",
        .{ start, start + 14, if (compile_only) "first error" else "top frame" },
    );
    if (k.runner) {
        try w.writeAll("; tests{");
        if (k.items.len > 0) {
            try w.writeAll("packages={");
            for (k.items, 0..) |x, i| {
                if (i > 0) try w.writeByte(',');
                try write_quoted(w, x);
            }
            try w.writeAll("}");
        }
        try w.writeAll("} gives every frame, the test body and the last commit.\n");
    } else if (k.tests) {
        try w.writeAll("; tests{} runs the project's runner and gives every frame, the test " ++
            "body and the last commit.\n");
    } else {
        try w.writeAll("; a \"tests\" runner in .ymir/checks.json makes tests{} give every " ++
            "frame, the test body and the last commit.\n");
    }
}

/// The frames of a failure's log inside the project (its own place when the log names none):
/// each with its enclosing definition and its source line, kept when the file has that line.
fn frames_of(
    arena: Allocator,
    sources: *Sources,
    root: []const u8,
    real_root: []const u8,
    f: test_report.Failure,
    k: Known,
) Allocator.Error![]const Frame {
    var raw = try test_report.log_frames(arena, f.log_excerpt);
    if (raw.len == 0 and f.path.len > 0 and f.line > 0) {
        const one = try arena.alloc(test_report.Frame, 1);
        one[0] = .{ .path = f.path, .line = f.line };
        raw = one;
    }
    var out: std.ArrayList(Frame) = .empty;
    next: for (raw) |x| {
        const path = try resolve_file(
            arena,
            sources.io,
            root,
            real_root,
            x.path,
            f.pkg,
            k.dirs,
            k.items,
        );
        var lines: []const []const u8 = &.{};
        var full: []const u8 = "";
        const inside = path.len > 0 and !std.fs.path.isAbsolute(path) and
            std.mem.find(u8, path, "..") == null;
        if (inside) {
            full = try arena.print("{s}/{s}", .{ root, path });
            lines = try sources.lines_of(arena, full);
        }
        if (x.line > lines.len) continue;
        for (out.items) |y| {
            if (y.line == x.line and eql(y.path, path)) continue :next;
        }
        var frame: Frame = .{
            .path = path,
            .line = x.line,
            .text = std.mem.trim(u8, lines[x.line - 1], WHITESPACE),
        };
        if (try sources.enclosing(arena, full, x.line)) |d| {
            frame.symbol = d.name;
            frame.signature = try brief(arena, lines, d);
        }
        try out.append(arena, frame);
    }
    return out.items;
}

/// The declaration of a definition as the block shows it: its line with the attribute lines
/// right above it, without a last `{`, at most SIGNATURE_MAX bytes; "" when it is only the name.
fn brief(arena: Allocator, lines: []const []const u8, d: Finder.Def) Allocator.Error![]const u8 {
    if (d.first == 0 or d.first > lines.len) return "";
    var head = std.mem.trim(u8, lines[d.first - 1], WHITESPACE);
    if (std.mem.endsWith(u8, head, "{")) {
        head = std.mem.trimEnd(u8, head[0 .. head.len - 1], WHITESPACE);
    }
    var first = d.first - 1;
    for (0..ATTRIBUTES_MAX) |_| {
        if (first == 0) break;
        const above = std.mem.trim(u8, lines[first - 1], WHITESPACE);
        if (!std.mem.startsWith(u8, above, "@(")) break;
        first -= 1;
    }
    var s = head;
    if (first < d.first - 1) {
        var parts: std.ArrayList([]const u8) = .empty;
        for (lines[first .. d.first - 1]) |l| {
            try parts.append(arena, std.mem.trim(u8, l, WHITESPACE));
        }
        try parts.append(arena, head);
        s = try std.mem.join(arena, " ", parts.items);
    }
    if (eql(s, d.name)) return "";
    if (s.len <= SIGNATURE_MAX) return s;
    var n: usize = SIGNATURE_MAX;
    while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
    return arena.print("{s}…", .{std.mem.trimEnd(u8, s[0..n], WHITESPACE)});
}

/// A printed file as the project names it: an absolute one under the root without the root, a
/// bare file name found in one of the runner's dirs ({arg}: the failure's package, then each
/// item) with that dir; else as printed.
fn resolve_file(
    arena: Allocator,
    io: Io,
    root: []const u8,
    real_root: []const u8,
    file: []const u8,
    pkg: []const u8,
    dirs: []const []const u8,
    items: []const []const u8,
) Allocator.Error![]const u8 {
    if (std.fs.path.isAbsolute(file)) {
        // Under the project: relative (the runner may print /private/tmp for /tmp).
        for ([_][]const u8{ root, real_root }) |r| {
            const pre = try arena.print("{s}/", .{std.mem.trimEnd(u8, r, "/")});
            if (std.mem.startsWith(u8, file, pre)) return file[pre.len..];
        }
        return file;
    }
    if (file.len == 0 or std.mem.findScalar(u8, file, '/') != null) return file;
    for (dirs) |d| {
        if (std.mem.find(u8, d, "{arg}") == null) {
            if (try found_in(arena, io, root, d, file)) |rel| return rel;
            continue;
        }
        if (pkg.len > 0) {
            const dd = try std.mem.replaceOwned(u8, arena, d, "{arg}", pkg);
            if (try found_in(arena, io, root, dd, file)) |rel| return rel;
        }
        for (items) |x| {
            const dd = try std.mem.replaceOwned(u8, arena, d, "{arg}", x);
            if (try found_in(arena, io, root, dd, file)) |rel| return rel;
        }
    }
    return file;
}

fn found_in(
    arena: Allocator,
    io: Io,
    root: []const u8,
    dir: []const u8,
    file: []const u8,
) Allocator.Error!?[]const u8 {
    const rel = try arena.print("{s}/{s}", .{ std.mem.trimEnd(u8, dir, "/"), file });
    const full = try arena.print("{s}/{s}", .{ root, rel });
    _ = Io.Dir.cwd().statFile(io, full, .{}) catch return null;
    return rel;
}

/// The summary line of a failed run, then per failure (at most KNOWN_ITEMS) its line and its
/// top frame ("  at path:line in symbol (signature): text").
fn write_report(
    w: *Writer,
    report: test_report.Report,
    frames: []const []const Frame,
    code: i64,
) Writer.Error!void {
    assert(frames.len == report.failures.len);
    if (report.not_ran.len > 0) {
        return w.print("FAIL: the tests did not run: {s}", .{report.not_ran});
    }
    if (none_ran(report)) {
        try w.writeAll("FAIL 0 tests ran");
    } else {
        try w.print("FAIL {d} of {d} tests", .{ report.failed, report.passed +| report.failed });
        if (report.timed_out) {
            try w.writeAll(" (timed out)");
        } else if (code != 0 and report.failed == 0) {
            try w.print(" (exit {d})", .{code});
        }
    }
    var crash_leaks: usize = 0;
    for (report.leaks) |l| {
        if (l.after_crash) crash_leaks += 1;
    }
    if (report.leaks.len > crash_leaks) {
        try w.print(", {d} memory problems (leaks)", .{report.leaks.len - crash_leaks});
    }
    if (crash_leaks > 0) try w.print(
        ", {d} leak{s} after a crash (its consequence: the crash skipped the frees)",
        .{ crash_leaks, if (crash_leaks == 1) "" else "s" },
    );
    for (report.failures, frames, 0..) |f, list, i| {
        if (i >= KNOWN_ITEMS) {
            try w.print("\n… {d} more failures", .{report.failures.len - i});
            break;
        }
        try w.print("\n{s}: {s}", .{ f.name, first_line(f.message) });
        if (list.len == 0) {
            if (f.path.len > 0) try w.print(" ({s}:{d})", .{ f.path, f.line });
            continue;
        }
        const top = list[0];
        try w.print("\n  at {s}:{d}", .{ top.path, top.line });
        if (top.symbol.len > 0) try w.print(" in {s}", .{top.symbol});
        if (top.signature.len > 0) try w.print(" ({s})", .{top.signature});
        if (top.text.len > 0) try w.print(": {s}", .{top.text});
    }
}

/// Nothing ran: no pass, and every failure is a name filter that matched no test.
fn none_ran(report: test_report.Report) bool {
    if (report.passed > 0 or report.failures.len == 0) return false;
    for (report.failures) |f| {
        if (!eql(f.name, test_report.NO_MATCH)) return false;
    }
    return true;
}

/// A failure message as the block shows it: its first line, at most MESSAGE_MAX bytes of whole
/// UTF-8 sequences.
fn first_line(message: []const u8) []const u8 {
    var m = message;
    if (std.mem.findScalar(u8, m, '\n')) |nl| m = m[0..nl];
    if (m.len <= test_report.MESSAGE_MAX) return m;
    var n: usize = test_report.MESSAGE_MAX;
    while (n > 0 and (m[n] & 0xC0) == 0x80) n -= 1;
    return m[0..n];
}

/// The block of a check's diagnostics; "" when the output holds none (or a test run's output
/// holds only warnings).
fn check_block(
    arena: Allocator,
    sources: *Sources,
    k: Known,
    run_dir: []const u8,
    prefix: []const u8,
    output: []const u8,
) Allocator.Error![]const u8 {
    const errs = try check_items(arena, output);
    if (errs.len == 0) return "";
    var nerr: usize = 0;
    for (errs) |e| {
        if (!is_warning(e.text)) nerr += 1;
    }
    switch (k.kind) {
        .none => unreachable,
        // A passing run's warnings.
        .tests => if (nerr == 0) return "",
        .check => {},
    }
    var b: Writer.Allocating = .init(arena);
    const w = &b.writer;
    var path: []const u8 = "";
    var line: u32 = 0;
    write_check(arena, w, sources, k, run_dir, prefix, errs, nerr, &path, &line) catch |err|
        switch (err) {
            error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
        };
    // A check of a package with no main: a flag, not a fix in the file it names.
    if (errs.len == 1 and std.mem.find(u8, errs[0].text, "Undefined entry point " ++
        "procedure") != null)
    {
        w.writeAll("hint: the package has no main (a library): check it with -no-entry-point, " ++
            "or with check{paths={") catch return error.OutOfMemory;
        write_quoted(w, std.fs.path.dirname(path) orelse ".") catch return error.OutOfMemory;
        w.writeAll("}} (the project's flags).\n") catch return error.OutOfMemory;
        return try cut_block(arena, b.written());
    }
    write_check_hint(w, path, line) catch return error.OutOfMemory;
    return try cut_block(arena, b.written());
}

fn write_check(
    arena: Allocator,
    w: *Writer,
    sources: *Sources,
    k: Known,
    run_dir: []const u8,
    prefix: []const u8,
    errs: []const ErrLine,
    nerr: usize,
    path: *[]const u8,
    line: *u32,
) (Allocator.Error || Writer.Error)!void {
    try w.print("[check · {s}] {d} errors", .{ k.label, nerr });
    if (errs.len > nerr) try w.print(", {d} warnings", .{errs.len - nerr});
    try w.writeByte('\n');
    const real_run = real_or_same(arena, sources.io, run_dir);
    for (errs, 0..) |e, i| {
        if (i >= KNOWN_ITEMS) {
            try w.print("… {d} more\n", .{errs.len - i});
            break;
        }
        var p = trim_prefix(e.file, "./");
        for ([_][]const u8{ run_dir, real_run }) |r| {
            const pre = try arena.print("{s}/", .{std.mem.trimEnd(u8, r, "/")});
            if (std.mem.startsWith(u8, p, pre)) p = p[pre.len..];
        }
        const absolute = std.fs.path.isAbsolute(p);
        const full = if (absolute) p else try arena.print("{s}/{s}", .{ run_dir, p });
        if (!absolute) p = try arena.print("{s}{s}", .{ prefix, p });
        if (i == 0) {
            path.* = p;
            line.* = e.line;
        }
        try w.print("{s}:{d}:{d}", .{ p, e.line, e.col });
        const lines = try sources.lines_of(arena, full);
        if (try sources.enclosing(arena, full, e.line)) |d| try w.print(" in {s}", .{d.name});
        try w.writeAll(": ");
        try write_one_line(w, e.text, 200);
        if (e.count > 1) try w.print(" (×{d})", .{e.count});
        try w.writeByte('\n');
        if (e.line >= 1 and e.line <= lines.len) {
            try w.writeAll("  | ");
            try write_one_line(w, std.mem.trim(u8, lines[e.line - 1], WHITESPACE), 160);
            try w.writeByte('\n');
        }
    }
}

fn write_check_hint(w: *Writer, path: []const u8, line: u32) Writer.Error!void {
    try w.writeAll("hint: read{path=");
    try write_quoted(w, path);
    const start = @max(1, @as(i64, line) - 5);
    try w.print(
        ",lines={{{d},{d}}}}} opens the first one; check{{paths={{",
        .{ start, start + 14 },
    );
    try write_quoted(w, path);
    try w.writeAll("}} checks it again after the fix.\n");
}

/// The diagnostics of a check's output: the rustc form (cargo, ruff: "error[E1]: msg" or
/// "F401 msg", then "--> path:line:col"), error_lines ("vet: " cut), and ESLint's default form
/// (the path alone on its line, then "  12:5  error  message  rule").
fn check_items(arena: Allocator, output: []const u8) Allocator.Error![]const ErrLine {
    var out: std.ArrayList(ErrLine) = .empty;
    var head: []const u8 = "";
    var it = std.mem.splitScalar(u8, output, '\n');
    while (it.next()) |raw| {
        const l = std.mem.trimEnd(u8, raw, "\r");
        const t = std.mem.trim(u8, l, WHITESPACE);
        if (std.mem.startsWith(u8, t, "--> ") and head.len > 0) {
            const after = t[4..];
            const colon = std.mem.findScalar(u8, after, ':');
            const p = if (colon) |c| after[0..c] else after;
            const rest = if (colon) |c| after[c + 1 ..] else "";
            const n = digits(rest);
            if (n.used == 0) continue;
            var col: u32 = 0;
            if (n.used < rest.len and rest[n.used] == ':') col = digits(rest[n.used + 1 ..]).n;
            try append_unique_err(arena, &out, .{
                .file = p,
                .line = n.n,
                .col = col,
                .text = head,
            });
            head = "";
        } else if (l.len > 0 and l[0] != ' ' and l[0] != '|' and
            !std.mem.startsWith(u8, t, "help:") and !std.mem.startsWith(u8, t, "note:"))
        {
            head = t;
        }
    }
    if (out.items.len > 0) return out.items;
    const vet = try std.mem.replaceOwned(u8, arena, output, "\nvet: ", "\n");
    const errs = try error_lines(arena, trim_prefix(vet, "vet: "));
    if (errs.len > 0) return errs;
    var file: []const u8 = "";
    it = std.mem.splitScalar(u8, output, '\n');
    while (it.next()) |raw| {
        const l = std.mem.trimEnd(u8, raw, "\r");
        const named = std.mem.trim(u8, l, WHITESPACE);
        if (l.len > 0 and !std.mem.startsWith(u8, l, " ") and pathish(named)) {
            file = std.mem.trim(u8, l, WHITESPACE);
            continue;
        }
        if (file.len == 0 or !std.mem.startsWith(u8, l, " ")) continue;
        var fields: std.ArrayList([]const u8) = .empty;
        var words = std.mem.tokenizeAny(u8, l, WHITESPACE);
        while (words.next()) |x| try fields.append(arena, x);
        const f = fields.items;
        if (f.len < 3 or !one_of(f[1], &.{ "error", "warning" })) continue;
        const colon = std.mem.findScalar(u8, f[0], ':');
        const ln = if (colon) |c| f[0][0..c] else f[0];
        const col = if (colon) |c| f[0][c + 1 ..] else "";
        const n = digits(ln);
        if (n.used == 0) continue;
        try append_unique_err(arena, &out, .{
            .file = file,
            .line = n.n,
            .col = digits(col).n,
            .text = try std.mem.join(arena, " ", f[1..]),
        });
    }
    return out.items;
}

const Digits = struct { n: u32, used: usize };

/// The decimal number at the start of `s` (saturated) and its digit count.
fn digits(s: []const u8) Digits {
    var out: Digits = .{ .n = 0, .used = 0 };
    while (out.used < s.len and std.ascii.isDigit(s[out.used])) : (out.used += 1) {
        out.n = out.n *| 10 +| (s[out.used] - '0');
    }
    return out;
}

fn pathish(s: []const u8) bool {
    if (s.len == 0 or std.mem.findAny(u8, s, " \t") != null) return false;
    return std.mem.findAny(u8, s, "./") != null;
}

/// One line as an error location; null when it is not one. Forms: `path(L:C) Error: msg`, the
/// common `path:L:C: msg` and `path:L: msg`, and the rustc `--> path:L:C`.
fn parse_err_line(l: []const u8) ?ErrLine {
    var t = std.mem.trim(u8, l, WHITESPACE);
    if (std.mem.startsWith(u8, t, "--> ")) {
        t = t[4..];
        const c1 = std.mem.findScalar(u8, t, ':') orelse return null;
        if (c1 == 0) return null;
        const n = digits(t[c1 + 1 ..]);
        if (n.used == 0) return null;
        var col: u32 = 0;
        const rest = t[c1 + 1 + n.used ..];
        if (std.mem.startsWith(u8, rest, ":")) col = digits(rest[1..]).n;
        if (!pathish(t[0..c1])) return null;
        return .{ .file = t[0..c1], .line = n.n, .col = col, .text = "" };
    }
    if (std.mem.findScalar(u8, t, '(')) |p| {
        if (p > 0 and pathish(t[0..p])) {
            const n = digits(t[p + 1 ..]);
            var rest = t[p + 1 + n.used ..];
            if (n.used > 0 and std.mem.startsWith(u8, rest, ":")) {
                const col = digits(rest[1..]);
                rest = rest[1 + col.used ..];
                const tagged = std.mem.find(u8, rest, "Error") != null or
                    std.mem.find(u8, rest, "Warning") != null;
                if (std.mem.startsWith(u8, rest, ") ") and tagged) {
                    return .{
                        .file = t[0..p],
                        .line = n.n,
                        .col = col.n,
                        .text = std.mem.trim(u8, rest[2..], WHITESPACE),
                    };
                }
            }
        }
    }
    const c1 = std.mem.findScalar(u8, t, ':') orelse return null;
    if (c1 == 0 or !pathish(t[0..c1])) return null;
    const n = digits(t[c1 + 1 ..]);
    if (n.used == 0) return null;
    var rest = t[c1 + 1 + n.used ..];
    var col: u32 = 0;
    if (std.mem.startsWith(u8, rest, ":")) {
        const c = digits(rest[1..]);
        if (c.used > 0) {
            col = c.n;
            rest = rest[1 + c.used ..];
        }
    }
    if (!std.mem.startsWith(u8, rest, ":")) return null;
    const message = std.mem.trim(u8, rest[1..], WHITESPACE);
    if (message.len == 0) return null;
    return .{ .file = t[0..c1], .line = n.n, .col = col, .text = message };
}

/// Error locations in a long stream, including lines outside its retained head and tail.
/// Keep only lines accepted by the same parser as the short path. Pending rustc text
/// and a partial input line are each bounded, including a line without a delimiter.
pub const DiagnosticLines = struct {
    const LINE_BYTES_MAX = 4096;
    const SEEN_MAX = ERRORS_MAX * 2;
    line: std.ArrayList(u8) = .empty,
    pending: std.ArrayList(u8) = .empty,
    kept: std.ArrayList(u8) = .empty,
    seen: [SEEN_MAX]u64 = undefined,
    seen_len: u32 = 0,
    errors: u32 = 0,
    warnings: u32 = 0,

    pub fn feed(
        d: *DiagnosticLines,
        gpa: Allocator,
        bytes: []const u8,
        final: bool,
    ) Allocator.Error!void {
        if (d.errors >= ERRORS_MAX) return;
        var rest = bytes;
        while (rest.len != 0) {
            const end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
            const room = LINE_BYTES_MAX - d.line.items.len;
            try d.line.appendSlice(gpa, rest[0..@min(end, room)]);
            if (end == rest.len) break;
            try d.finish(gpa);
            if (d.errors >= ERRORS_MAX) return;
            rest = rest[end + 1 ..];
        }
        if (final) try d.finish(gpa);
    }

    fn finish(d: *DiagnosticLines, gpa: Allocator) Allocator.Error!void {
        const line = d.line.items;
        defer d.line.clearRetainingCapacity();
        if (std.mem.startsWith(u8, line, "error") or std.mem.startsWith(u8, line, "warning")) {
            d.pending.clearRetainingCapacity();
            try d.pending.appendSlice(gpa, line);
        }
        const loc = parse_err_line(line) orelse return;
        const pending = loc.text.len == 0;
        const msg = if (pending) d.pending.items else loc.text;
        const key = err_line_hash(loc.file, loc.line, loc.col, msg);
        for (d.seen[0..d.seen_len]) |prev| {
            if (prev == key) return;
        }
        if (is_warning(msg)) {
            if (d.warnings >= ERRORS_MAX) return;
            d.warnings += 1;
        } else d.errors += 1;
        if (d.seen_len < SEEN_MAX) {
            d.seen[d.seen_len] = key;
            d.seen_len += 1;
        }
        if (pending) {
            try d.kept.appendSlice(gpa, d.pending.items);
            try d.kept.append(gpa, '\n');
        }
        try d.kept.appendSlice(gpa, line);
        try d.kept.append(gpa, '\n');
    }

    pub fn deinit(d: *DiagnosticLines, gpa: Allocator) void {
        d.kept.deinit(gpa);
        d.pending.deinit(gpa);
        d.line.deinit(gpa);
    }
};

fn err_line_hash(file: []const u8, line: u32, col: u32, text: []const u8) u64 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(file);
    hasher.update(&[_]u8{0});
    hasher.update(std.mem.asBytes(&line));
    hasher.update(std.mem.asBytes(&col));
    hasher.update(text);
    return hasher.final();
}

fn same_err_line(a: ErrLine, b: ErrLine) bool {
    return a.line == b.line and
        a.col == b.col and
        std.mem.eql(u8, a.file, b.file) and
        std.mem.eql(u8, a.text, b.text);
}

fn append_unique_err(
    arena: Allocator,
    list: *std.ArrayList(ErrLine),
    entry: ErrLine,
) Allocator.Error!void {
    assert(list.items.len <= ERRORS_MAX);
    for (list.items) |*existing| {
        if (same_err_line(existing.*, entry)) {
            existing.count +|= 1;
            return;
        }
    }
    if (list.items.len < ERRORS_MAX) try list.append(arena, entry);
}

/// The error locations in `text`, deduplicated with repeat counts, errors before warnings, at
/// most ERRORS_MAX. For the `[errors: n]` lines of a failed bash call and the check block.
pub fn error_lines(arena: Allocator, text: []const u8) Allocator.Error![]const ErrLine {
    var errs: std.ArrayList(ErrLine) = .empty;
    var warns: std.ArrayList(ErrLine) = .empty;
    // rustc: the "error[...]: msg" line before its location.
    var pending: []const u8 = "";
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const l = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, l, "error") or std.mem.startsWith(u8, l, "warning")) pending = l;
        var e = parse_err_line(l) orelse continue;
        if (e.text.len == 0) e.text = pending;
        if (is_warning(e.text)) {
            try append_unique_err(arena, &warns, e);
        } else {
            try append_unique_err(arena, &errs, e);
        }
    }
    try errs.appendSlice(arena, warns.items);
    return errs.items[0..@min(errs.items.len, ERRORS_MAX)];
}

/// The lines of a failed bash call after its `[changed: ...]` line: the known block, else
/// `[errors: n]` and one line per error location; nothing when both are empty.
pub fn write_errors(w: *Writer, known: []const u8, errs: []const ErrLine) Writer.Error!void {
    if (known.len > 0) return w.writeAll(known);
    if (errs.len == 0) return;
    try w.print("[errors: {d}]\n", .{errs.len});
    for (errs) |e| {
        try w.print("  {s}:{d}:{d} {s}", .{ e.file, e.line, e.col, e.text });
        if (e.count > 1) try w.print(" (×{d})", .{e.count});
        try w.writeByte('\n');
    }
}
/// The members of the details' `"errors"` array: `{"file","line","col","text"}` each, comma
/// separated, without the brackets.
pub fn write_errors_json(w: *Writer, errs: []const ErrLine) Writer.Error!void {
    for (errs, 0..) |e, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"file\":");
        try bash_facts.write_string(w, e.file);
        try w.print(",\"line\":{d},\"col\":{d},\"text\":", .{ e.line, e.col });
        try bash_facts.write_string(w, e.text);
        try w.writeByte('}');
    }
}

fn is_warning(s: []const u8) bool {
    if (std.ascii.findIgnoreCase(s, "warning") == null) return false;
    return std.ascii.findIgnoreCase(s, "error") == null;
}

/// The first line of `s`, at most `max` bytes of whole UTF-8 sequences, then "…" when cut.
fn write_one_line(w: *Writer, s: []const u8, max: usize) Writer.Error!void {
    var t = s;
    if (std.mem.findScalar(u8, t, '\n')) |nl| t = t[0..nl];
    if (t.len <= max) return w.writeAll(t);
    var n = max;
    while (n > 0 and (t[n] & 0xC0) == 0x80) n -= 1;
    try w.print("{s}…", .{t[0..n]});
}

/// The block cut at KNOWN_MAX bytes on a line end, its hint line kept.
fn cut_block(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (s.len <= KNOWN_MAX) return s;
    var hint: []const u8 = "";
    var body = s;
    if (std.mem.findLast(u8, s, "\nhint: ")) |h| {
        body = s[0 .. h + 1];
        hint = s[h + 1 ..];
    }
    if (hint.len + 16 > KNOWN_MAX) return s[0..KNOWN_MAX];
    const keep = KNOWN_MAX - hint.len - 16;
    if (std.mem.findScalarLast(u8, body[0..@min(keep, body.len)], '\n')) |nl| {
        if (nl > 0) body = body[0 .. nl + 1];
    }
    return arena.print("{s}… (cut)\n{s}", .{ body, hint });
}

/// `s` in double quotes with `"`, `\` and control bytes escaped.
fn write_quoted(w: *Writer, s: []const u8) Writer.Error!void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\t' => try w.writeAll("\\t"),
        '\r' => try w.writeAll("\\r"),
        0...0x08, 0x0b, 0x0c, 0x0e...0x1f, 0x7f => try w.print("\\x{x:0>2}", .{c}),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}

/// The real path of `path`; `path` itself when it has none.
fn real_or_same(arena: Allocator, io: Io, path: []const u8) []const u8 {
    return paths.real_path(arena, io, path) catch path;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn one_of(x: []const u8, set: []const []const u8) bool {
    for (set) |s| {
        if (eql(x, s)) return true;
    }
    return false;
}

fn same_words(a: []const []const u8, b: []const []const u8) bool {
    assert(a.len == b.len);
    for (a, b) |x, y| {
        if (!eql(x, y)) return false;
    }
    return true;
}

fn trim_prefix(s: []const u8, prefix: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, s, prefix)) s[prefix.len..] else s;
}

const testing = std.testing;

const WINDOW_ODIN = "package m\n\n" ++
    "window_sum :: proc(xs: []int, n: int) -> int {\n" ++
    "\ts := 0\n" ++
    "\tfor i in 0 ..< n - 1 {\n" ++
    "\t\ts += xs[i]\n" ++
    "\t}\n" ++
    "\treturn s\n" ++
    "}\n\n" ++
    "peak :: proc(xs: []int) -> int {\n" ++
    "\treturn window_sum(xs, len(xs))\n" ++
    "}\n\n" ++
    "crash :: proc(xs: []int) -> int {\n" ++
    "\treturn xs[len(xs)]\n" ++
    "}\n";

const M_TEST_ODIN = "package m\n\n" ++
    "import \"core:testing\"\n\n" ++
    "@(test)\n" ++
    "test_peak :: proc(t: ^testing.T) {\n" ++
    "\ttesting.expect_value(t, peak([]int{1, 2, 9}), 12)\n" ++
    "}\n";

const ODIN_TEST_OUT = "[INFO ] --- [2026-11-11 10:53:27] Starting test runner with 3 threads. " ++
    "Set with -define:ODIN_TEST_THREADS=n.\n" ++
    "[INFO ] --- [2026-11-11 10:53:27] < Final Mem/ Total Mem> <  Peak Mem> (#Free/Alloc) :: " ++
    "[package.test_name]\n" ++
    "[FATAL] --- [2026-11-11 10:53:27] [window.odin:16:()] Bounds check failed: " ++
    "1 is out of range 0..<1\n" ++
    "[ERROR] --- [2026-11-11 10:53:27] [m_test.odin:7:test_peak()] " ++
    "expected peak([]int{1, 2, 9}) to be 12, got 3\n" ++
    "\n" ++
    "Finished 3 tests in 88µs. 2 tests failed.\n" ++
    " - m.test_crash \tBounds check failed: 1 is out of range 0..<1\n" ++
    " - m.test_peak  \texpected peak([]int{1, 2, 9}) to be 12, got 3\n";

const Fixture = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    root: []const u8 = "",
    table: languages.Table = .{},
    runners: []const checks_config.Runner = &.{},

    fn init(fixture: *Fixture) !void {
        fixture.* = .{ .tmp = testing.tmpDir(.{}), .arena_state = .init(testing.allocator) };
        const arena = fixture.arena_state.allocator();
        fixture.root = try fixture.tmp.dir.realPathFileAlloc(testing.io, ".", arena);
        fixture.table = try languages.merge(arena, &.{});
        try fixture.put("src/m/window.odin", WINDOW_ODIN);
        try fixture.put("src/m/m_test.odin", M_TEST_ODIN);
    }

    fn deinit(fixture: *Fixture) void {
        fixture.arena_state.deinit();
        fixture.tmp.cleanup();
    }

    fn put(fixture: *Fixture, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |parent| {
            try fixture.tmp.dir.createDirPath(testing.io, parent);
        }
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    /// `text` with each `{d}` replaced by the fixture's root.
    fn rooted(fixture: *Fixture, text: []const u8) ![]const u8 {
        return std.mem.replaceOwned(u8, fixture.arena_state.allocator(), text, "{d}", fixture.root);
    }

    fn block(
        fixture: *Fixture,
        cmd: []const u8,
        dir: []const u8,
        output: []const u8,
        code: i64,
    ) ![]const u8 {
        const context: Context = .{
            .io = testing.io,
            .config = .{ .runners = fixture.runners, .languages = fixture.table },
        };
        const arena = fixture.arena_state.allocator();
        const run_dir = try fixture.rooted(dir);
        const text = try fixture.rooted(output);
        return known_block(arena, context, cmd, run_dir, fixture.root, text, code);
    }
};

fn expect_contains(text: []const u8, part: []const u8) !void {
    if (std.mem.find(u8, text, part) != null) return;
    std.debug.print("\n---- expected to contain:\n{s}\n---- in:\n{s}\n", .{ part, text });
    return error.TestExpectedContains;
}

test "bash known: the commands of the table, through wrappers and chains" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const table = try languages.merge(arena, &.{});
    const Case = struct {
        cmd: []const u8,
        kind: KnownKind,
        format: ?test_report.Format,
        label: []const u8,
        items: []const []const u8,
    };
    const cases = [_]Case{
        .{
            .cmd = "odin test src/outline -vet",
            .kind = .tests,
            .format = .odin,
            .label = "odin test",
            .items = &.{"src/outline"},
        },
        .{
            .cmd = "cd src/m && odin test . 2>&1 | tail -30",
            .kind = .tests,
            .format = .odin,
            .label = "odin test",
            .items = &.{"."},
        },
        .{
            .cmd = "ODIN_TEST_NAMES=m.a timeout 60 odin test .",
            .kind = .tests,
            .format = .odin,
            .label = "odin test",
            .items = &.{"."},
        },
        .{
            .cmd = "odin check src -vet -no-entry-point",
            .kind = .check,
            .format = null,
            .label = "odin check",
            .items = &.{"src"},
        },
        .{
            .cmd = "go test ./...",
            .kind = .tests,
            .format = .gotest,
            .label = "go test",
            .items = &.{"./..."},
        },
        .{
            .cmd = "cargo test --quiet",
            .kind = .tests,
            .format = .cargo,
            .label = "cargo test",
            .items = &.{},
        },
        .{
            .cmd = "cargo clippy",
            .kind = .check,
            .format = null,
            .label = "cargo clippy",
            .items = &.{},
        },
        .{
            .cmd = "python3 -m pytest tests/test_a.py -x",
            .kind = .tests,
            .format = .pytest,
            .label = "pytest",
            .items = &.{"tests/test_a.py"},
        },
        .{
            .cmd = "uv run pytest",
            .kind = .tests,
            .format = .pytest,
            .label = "pytest",
            .items = &.{},
        },
        .{
            .cmd = "npx tsc --noEmit",
            .kind = .check,
            .format = null,
            .label = "tsc",
            .items = &.{},
        },
        .{
            .cmd = "npx eslint src",
            .kind = .check,
            .format = null,
            .label = "eslint",
            .items = &.{"src"},
        },
        .{ .cmd = "echo odin test", .kind = .none, .format = null, .label = "", .items = &.{} },
        .{ .cmd = "git status", .kind = .none, .format = null, .label = "", .items = &.{} },
        .{ .cmd = "odin run .", .kind = .none, .format = null, .label = "", .items = &.{} },
    };
    for (cases) |c| {
        const k = try known_command(arena, c.cmd, &table, null);
        errdefer std.debug.print("case: {s}\n", .{c.cmd});
        try testing.expectEqual(c.kind, k.kind);
        try testing.expectEqual(c.format, k.format);
        try testing.expectEqualStrings(c.label, k.label);
        try testing.expectEqual(c.items.len, k.items.len);
        for (c.items, k.items) |x, y| try testing.expectEqualStrings(x, y);
    }
    // "cd src/m && …": the cd is the folder.
    try testing.expectEqualStrings("src/m", (try known_command(arena, "cd src/m && odin test " ++
        ".", &table, null)).cd);
}

test "bash known: the project's runners and checks come before the table" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const table = try languages.merge(arena, &.{});
    const runners = [_]checks_config.Runner{
        .{
            .id = "tests",
            .run = &.{ "./test.sh", "{args}" },
            .format = "odin",
            .dirs = &.{"src/{arg}"},
        },
        .{
            .id = "headless",
            .run = &.{ "sh", "tools/headless_check.sh", "{args}" },
            .format = "headless",
        },
    };
    const checkers = [_]lint_config.Checker{.{ .id = "lint", .run = &.{ "npm", "run", "lint" } }};
    const project: Project = .{ .runners = &runners, .checks = &checkers };
    var k = try known_command(arena, "./test.sh outline git 2>&1 | tail -5", &table, project);
    try testing.expectEqual(KnownKind.tests, k.kind);
    try testing.expect(k.runner);
    try testing.expectEqual(test_report.Format.odin, k.format.?);
    try testing.expectEqualStrings("test.sh", k.label);
    try testing.expectEqual(2, k.items.len);
    try testing.expectEqualStrings("src/{arg}", k.dirs[0]);
    k = try known_command(arena, "sh test.sh outline", &table, project);
    try testing.expectEqual(KnownKind.tests, k.kind);
    try testing.expect(k.runner);
    try testing.expectEqual(1, k.items.len);
    k = try known_command(arena, "sh tools/headless_check.sh " ++
        "testdata/headless/a.txt", &table, project);
    try testing.expectEqual(KnownKind.tests, k.kind);
    try testing.expect(!k.runner);
    try testing.expectEqual(test_report.Format.headless, k.format.?);
    try testing.expectEqualStrings("testdata/headless/a.txt", k.items[0]);
    k = try known_command(arena, "npm run lint", &table, project);
    try testing.expectEqual(KnownKind.check, k.kind);
    try testing.expectEqualStrings("npm run", k.label);
    // A built-in command with a tests runner in the project: tests{} is named.
    k = try known_command(arena, "odin test src/m", &table, project);
    try testing.expect(k.tests and !k.runner);
    k = try known_command(arena, "./test.sh outline", &table, null);
    try testing.expectEqual(KnownKind.none, k.kind);
}

test "bash known: a runner's own args are part of its command; other commands keep their kind" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const table = try languages.merge(arena, &.{});
    // The tests runner of this repository's .ymir/checks.json.
    const runners = [_]checks_config.Runner{.{
        .id = "tests",
        .run = &.{ "zig", "build", "{args}", "-Dfilter={name}" },
        .args = &.{"test_server"},
        .format = "zig",
    }};
    const project: Project = .{ .runners = &runners };
    var k = try known_command(arena, "zig build test_server -Dfilter=x", &table, project);
    try testing.expect(k.runner);
    try testing.expectEqual(test_report.Format.zig, k.format.?);
    try testing.expectEqualStrings("zig build test_server", k.label);
    k = try known_command(arena, "zig build check", &table, project);
    try testing.expectEqual(KnownKind.check, k.kind);
    try testing.expect(!k.runner);
    const context: Context = .{
        .io = testing.io,
        .config = .{ .runners = &runners, .languages = table },
    };
    try testing.expectEqual(
        test_report.Format.zig,
        (try single_test(arena, context, "zig build test_server -Dfilter=x")).?,
    );
    // A build step that is not the runner's is never a reused test run.
    try testing.expect(try single_test(arena, context, "zig build gate") == null);
}

test "bash known: a check's diagnostics with their definitions and the check{} hint" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var b = try fixture.block("odin check src/m -vet", "", "{d}/src/m/window.odin(6:8) Error: " ++
        "Undeclared name: xz\n" ++
        "\t\ts += xz[i]\n\t\t     ^~^\n{d}/src/m/window.odin(12:2) Error: oops\n", 1);
    try testing.expectStringStartsWith(b, "[check · odin check] 2 " ++
        "errors\nsrc/m/window.odin:6:8 in window_sum: Error: Undeclared name: xz\n  | s += " ++
        "xs[i]\nsrc/m/window.odin:12:2 in peak: Error: oops\n");
    try testing.expectStringEndsWith(b, "hint: " ++
        "read{path=\"src/m/window.odin\",lines={1,15}} opens the first one; " ++
        "check{paths={\"src/m/window.odin\"}} checks it again after the fix.\n");
    // A library package checked without -no-entry-point: the flag, not the file.
    b = try fixture.block("odin check src/m -vet", "", "{d}/src/m/window.odin(1:1) Error: " ++
        "Undefined entry point procedure 'main'\n", 1);
    try testing.expectStringEndsWith(b, "hint: the package has no main (a library): check it " ++
        "with -no-entry-point, or with check{paths={\"src/m\"}} (the project's flags).\n");
    // ESLint's default form.
    b = try fixture.block("npx eslint src", "", "\n{d}/src/m/window.odin\n  5:2  error  " ++
        "Unexpected var  no-var\n  9:1  warning  Missing semicolon  semi\n\n✖ 2 problems\n", 1);
    try testing.expectStringStartsWith(b, "[check · eslint] 1 errors, 1 " ++
        "warnings\nsrc/m/window.odin:5:2 in window_sum: error Unexpected var no-var\n");
    // ruff's and cargo's full form: the message, then --> path:line:col.
    b = try fixture.block("ruff check src", "", "F821 Undefined name `xz`\n --> " ++
        "src/m/window.odin:6:8\n  |\n6 |   s += xz[i]\n  |        ^^\n\nwarning: unused " ++
        "variable: `s`\n --> src/m/window.odin:4:2\n  |\nhelp: x\n\nFound 2 errors.\n", 1);
    try testing.expectStringStartsWith(b, "[check · ruff check] 1 errors, 1 " ++
        "warnings\nsrc/m/window.odin:6:8 in window_sum: F821 Undefined name `xz`\n  | s += " ++
        "xs[i]\nsrc/m/window.odin:4:2 in window_sum: warning: unused variable: `s`\n");
    // go vet's "vet: " prefix.
    b = try fixture.block("go vet ./...", "", "# m\nvet: src/m/window.odin:12:2: undefined: " ++
        "x\n", 1);
    try testing.expectStringStartsWith(b, "[check · go vet] 1 errors\nsrc/m/window.odin:12:2 " ++
        "in peak: undefined: x\n");
}

test "bash known: a failed odin test run with its frames, a cd and a chain" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var b = try fixture.block("odin test src/m", "", ODIN_TEST_OUT, 1);
    try testing.expectStringStartsWith(b, "[tests · odin test] FAIL 2 of 3 tests\n");
    try expect_contains(b, "m.test_crash: Bounds check failed: 1 is out of range 0..<1\n  at " ++
        "src/m/window.odin:16 in crash (crash :: proc(xs: []int) -> int): return xs[len(xs)]\n");
    try expect_contains(b, "m.test_peak: expected peak([]int{1, 2, 9}) to be 12, got 3\n  at " ++
        "src/m/m_test.odin:7 in test_peak (@(test) test_peak :: proc(t: ^testing.T)): " ++
        "testing.expect_value");
    try expect_contains(b, "hint: read{path=\"src/m/window.odin\",lines={11,25}} " ++
        "opens the top frame; a \"tests\" runner in .ymir/checks.json makes tests{} give");
    try testing.expect(b.len <= KNOWN_MAX);
    // Run in src/m (cd && …): the paths stay relative to the session's folder.
    b = try fixture.block("cd src/m && odin test .", "{d}/src/m", ODIN_TEST_OUT, 1);
    try expect_contains(b, "at src/m/window.odin:16 in crash");
    // Not tracked (dir = base): the cd gives the folder; "; echo" hides the exit.
    b = try fixture.block("cd src/m && odin test .; echo rc=$?", "{d}", ODIN_TEST_OUT, 0);
    try expect_contains(b, "at src/m/window.odin:16 in crash");
}

test "bash known: the headless runner gives a failed script at its line" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.runners = &.{.{
        .id = "headless",
        .run = &.{ "sh", "tools/headless_check.sh", "{args}" },
        .format = "headless",
    }};
    try fixture.put("t/a.txt", "open x\nexpect y\n");
    const b = try fixture.block("./build.sh | tail -3 && sh tools/headless_check.sh t/a.txt " ++
        "2>&1 | tail", "", "FAIL t/a.txt\n     script line 2: expect: no y\nok   0 of 1 " ++
        "scripts\n", 0);
    try testing.expectStringStartsWith(b, "[tests · tools/headless_check.sh] FAIL 1 of 1 " ++
        "tests\nt/a.txt: expect: no y\n");
    try expect_contains(b, "read{path=\"t/a.txt\",lines={1,15}}");
}

test "bash known: a crash and its leak; a passing chain; a run that does not compile" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.runners = &.{.{
        .id = "tests",
        .run = &.{ "sh", "test.sh", "{args}" },
        .format = "odin",
    }};
    const crash = "[FATAL] --- [2026-11-11 11:36:53] [m_test.odin:7:()] Invalid slice " ++
        "indices: 3:17 is out of range 0..<16\n" ++
        "[WARN ] --- [2026-11-11 11:36:53] <      192B/   7.50KiB> <      384B> (   31/   32) " ++
        ":: m.test_peak\n" ++
        "        +++ leak       192B @ 0x41C000038 [window.odin:16:crash()]\n\n" ++
        "Finished 3 tests in 2.709ms. 1 test failed.\n - m.test_peak              \tInvalid " ++
        "slice indices: 3:17 is out of range 0..<16\n";
    var b = try fixture.block("odin test src/m", "", crash, 1);
    try expect_contains(b, "m.test_peak: Invalid slice indices: 3:17 is out of range 0..<16\n " ++
        " at src/m/m_test.odin:7");
    try expect_contains(b, "; tests{} runs the project's runner");
    try expect_contains(b, "FAIL 1 of 3 tests, 1 leak after a crash (its consequence");
    try testing.expect(std.mem.find(u8, b, "memory problems") == null);
    // A passing run in a chain (exit 0) that prints the diagnostics its tests expect: no block.
    const passing = "[INFO ] --- [2026-11-11 11:36:53] [m_test.odin:9:test_bad()] " ++
        "src/m/bad.odin(3:4) Error: Undeclared name: y\n" ++
        "src/m/bad.odin(5:1) Error: Expected an operand\n" ++
        "Finished 3 tests in 2.709ms. All tests were successful.\n";
    try testing.expectEqualStrings("", try fixture.block("odin test src/m | tail " ++
        "-5", "", passing, 0));
    // The same lines on a failed exit: a block.
    b = try fixture.block("odin test src/m | tail -5", "", passing, 1);
    try testing.expectStringStartsWith(b, "[tests · odin test] FAIL");
    // A passing run whose other diagnostics reach the check reading: no block either.
    const c_pass = "src/m/x.c:3:4: error: expected ';'\nFinished 3 tests in 2.709ms. All " ++
        "tests were successful.\n";
    try testing.expectEqualStrings("", try fixture.block("odin test src/m | tail " ++
        "-5", "", c_pass, 0));
    // A test run that does not compile: a "build" failure.
    b = try fixture.block("odin test src/m", "", "{d}/src/m/window.odin(6:8) Error: " ++
        "Undeclared name: xz\n", 1);
    try testing.expectStringStartsWith(b, "[tests · odin test] does not compile: 1 " ++
        "error\nbuild: Undeclared name: xz\n  at src/m/window.odin:6 in window_sum");
    // Passing, unknown, or nothing parsed: no block.
    try testing.expectEqualStrings("", try fixture.block("odin test src/m", "", ODIN_TEST_OUT, 0));
    try testing.expectEqualStrings("", try fixture.block("make test", "", ODIN_TEST_OUT, 2));
    try testing.expectEqualStrings("", try fixture.block("odin test src/m", "", "ld: symbol " ++
        "not found\n", 1));
}

test "bash known: the summary line of each run that is not a plain failure" {
    const Case = struct { report: test_report.Report, code: i64, want: []const u8 };
    const boom: []const test_report.Failure = &.{.{ .name = "m.a", .message = "boom" }};
    const cases = [_]Case{
        .{
            .report = .{ .failures = &.{.{ .name = test_report.NO_MATCH, .message = "m.x" }} },
            .code = 1,
            .want = "FAIL 0 tests ran\nno test matched: m.x",
        },
        .{
            .report = .{ .passed = 2, .failed = 1, .timed_out = true, .failures = boom },
            .code = 137,
            .want = "FAIL 1 of 3 tests (timed out)\nm.a: boom",
        },
        .{
            .report = .{ .passed = 3, .failures = &.{.{ .name = "build", .message = "ld" }} },
            .code = 2,
            .want = "FAIL 0 of 3 tests (exit 2)\nbuild: ld",
        },
        .{
            .report = .{ .passed = 2, .failed = 1, .failures = boom, .leaks = &.{
                .{ .name = "m.a" },
                .{ .name = "m.b" },
                .{ .name = "m.a", .after_crash = true },
            } },
            .code = 1,
            .want = "FAIL 1 of 3 tests, 2 memory problems (leaks), 1 leak after a crash (its " ++
                "consequence: the crash skipped the frees)\nm.a: boom",
        },
        .{
            .report = .{ .not_ran = "no runner", .failures = boom },
            .code = 127,
            .want = "FAIL: the tests did not run: no runner",
        },
    };
    for (cases) |case| {
        var buffer: [256]u8 = undefined;
        var w: Writer = .fixed(&buffer);
        const frames: [1][]const Frame = .{&.{}};
        try write_report(&w, case.report, frames[0..case.report.failures.len], case.code);
        try testing.expectEqualStrings(case.want, w.buffered());
    }
}

test "bash known: a project runner names tests{} with its packages" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.runners = &.{.{
        .id = "tests",
        .run = &.{ "./test.sh", "{args}" },
        .format = "odin",
        .dirs = &.{"src/{arg}"},
    }};
    var b = try fixture.block("./test.sh m", "", ODIN_TEST_OUT, 1);
    try testing.expectStringStartsWith(b, "[tests · test.sh] FAIL 2 of 3 tests\n");
    try expect_contains(b, "opens the top frame; tests{packages={\"m\"}} gives every frame, " ++
        "the test body and the last commit.");
    // A known test command that is not the runner: the hint names tests{} and the runner.
    b = try fixture.block("odin test src/m", "", ODIN_TEST_OUT, 1);
    try testing.expectStringEndsWith(b, "opens the top frame; tests{} runs the project's runner " ++
        "and gives every frame, the test body and the last commit.\n");
    // Many packages through tail (exit 0): m printed its Finished line, so its error lines are
    // its tests' log; n has none, so its error is a compile error and keeps the block.
    const m_fail = "FAIL m (2s)\n" ++
        "src/m/bad.odin(5:1) Error: Expected an operand\n" ++
        "[ERROR] --- [2026-11-11 11:36:53] [m_test.odin:9:test_bad()] boom\n" ++
        "Finished 3 tests in 2.709ms. 1 test failed.\n - m.test_bad              \tboom\n";
    const multi = m_fail ++ "FAIL n (1s)\n" ++
        "src/n/n.odin(4:2) Error: Undeclared name: zz\n" ++
        "ok   o (1s) Finished 5 tests in 1.2ms. \n";
    b = try fixture.block("./test.sh m n o 2>&1 | tail -20", "", multi, 0);
    try testing.expectStringStartsWith(b, "[tests · test.sh] FAIL 2 of ");
    try expect_contains(b, "m.test_bad: boom");
    try expect_contains(b, "build: Undeclared name: zz");
    try testing.expect(std.mem.find(u8, b, "Expected an operand") == null);
    // Without n: m's test failure only.
    b = try fixture.block("./test.sh m o 2>&1 | tail -20", "", m_fail ++ "ok   o (1s) " ++
        "Finished 5 tests in 1.2ms. \n", 0);
    try testing.expectStringStartsWith(b, "[tests · test.sh] FAIL 1 of ");
    try testing.expect(std.mem.find(u8, b, "Expected an operand") == null);
    // Only n, which does not compile (no test passed): the block too.
    b = try fixture.block("./test.sh n 2>&1 | tail -20", "", "FAIL n (1s)\nsrc/n/n.odin(4:2) " ++
        "Error: Undeclared name: zz\n", 0);
    try expect_contains(b, "does not compile: 1 error");
    try expect_contains(b, "Undeclared name: zz");
}

test "bash known: many failures stay under the budget" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var out: std.ArrayList(u8) = .empty;
    const arena = fixture.arena_state.allocator();
    try out.appendSlice(arena, "Finished 40 tests in 1ms. 40 tests failed.\n");
    const long: [250]u8 = @splat('x');
    for (0..40) |i| try out.print(arena, " - m.test_{d} \t{s}\n", .{ i, &long });
    const b = try fixture.block("odin test src/m", "", out.items, 1);
    try testing.expect(b.len <= KNOWN_MAX);
    try testing.expect(std.mem.find(u8, b, "35 more " ++
        "failures") != null or std.mem.find(u8, b, "… (cut)") != null);
    // No location: no hint, but the failures are there.
    try expect_contains(b, "m.test_0: xxx");
}

test "bash known: a piped test run that exits 0 still gets the block" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // The output of `odin test src/m 2>&1 | tail -3`.
    const tail = "Finished 3 tests in 88µs. 2 tests failed.\n" ++
        " - m.test_crash \tBounds check failed: 1 is out of range 0..<1\n" ++
        " - m.test_peak  \texpected peak([]int{1, 2, 9}) to be 12, got 3\n";
    const b = try fixture.block("odin test src/m 2>&1 | tail -3", "", tail, 0);
    try testing.expectStringStartsWith(b, "[tests · odin test] FAIL 2 of 3 tests\n");
    // Not in a chain: an exit 0 gives no block.
    try testing.expectEqualStrings("", try fixture.block("odin test src/m", "", tail, 0));
}

test "bash known: the error lines of a failed call, as text and as details" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const output = "src/a.odin(3:4) Error: Undeclared name: y\n" ++
        "src/b.c:7: warning: unused \"x\"\n" ++
        "error[E0425]: cannot find value `z`\n --> src/c.rs:9:5\n" ++
        "not a location: here\n";
    const errs = try error_lines(arena, output);
    try testing.expectEqual(3, errs.len);
    // Errors before warnings.
    try testing.expectEqualStrings("src/c.rs", errs[1].file);
    try testing.expectEqualStrings("error[E0425]: cannot find value `z`", errs[1].text);
    try testing.expectEqualStrings("src/b.c", errs[2].file);
    var out: Writer.Allocating = .init(arena);
    try write_errors(&out.writer, "", errs);
    try testing.expectEqualStrings("[errors: 3]\n" ++
        "  src/a.odin:3:4 Error: Undeclared name: y\n" ++
        "  src/c.rs:9:5 error[E0425]: cannot find value `z`\n" ++
        "  src/b.c:7:0 warning: unused \"x\"\n", out.written());
    // A known block replaces the [errors: n] lines.
    out.clearRetainingCapacity();
    try write_errors(&out.writer, "[check · tsc] 1 errors\n", errs);
    try testing.expectEqualStrings("[check · tsc] 1 errors\n", out.written());
    // Nothing to show: nothing written.
    out.clearRetainingCapacity();
    try write_errors(&out.writer, "", &.{});
    try testing.expectEqualStrings("", out.written());
    out.clearRetainingCapacity();
    try write_errors_json(&out.writer, errs[1..]);
    try testing.expectEqualStrings(
        "{\"file\":\"src/c.rs\",\"line\":9,\"col\":5,\"text\":\"error[E0425]: cannot find " ++
            "value `z`\"}," ++
            "{\"file\":\"src/b.c\",\"line\":7,\"col\":0,\"text\":\"warning: unused \\\"x\\\"\"}",
        out.written(),
    );
    // At most ERRORS_MAX.
    var many: std.ArrayList(u8) = .empty;
    for (0..30) |i| try many.print(arena, "src/a.c:{d}:1: error: e\n", .{i + 1});
    try testing.expectEqual(ERRORS_MAX, (try error_lines(arena, many.items)).len);
}

test "bash known: quoted flag values with spaces do not leak into tests{packages=...}" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.runners = &.{.{
        .id = "tests",
        .run = &.{ "zig", "build", "test_server", "-Dui=none", "{args}" },
        .format = "zig",
    }};
    const b = try fixture.block(
        "zig build test_server -Dui=none -Dfilter='codemode helpers: subagent and db'",
        "",
        "1/2 codemode.helpers_test.test.subagent...FAIL (TestExpectedEqual)\n" ++
            "/tmp/x/server/src/codemode/helpers_test.zig:10:5: 0x1 in test (test)\n" ++
            "1 passed; 0 skipped; 1 failed.\n",
        1,
    );
    try testing.expect(std.mem.find(u8, b, "packages={\"helpers:\"") == null);
    try testing.expect(std.mem.find(u8, b, "; tests{} gives every frame") != null);
}

test "bash known: deduplicates repeated diagnostics with repeat counts without starving slots" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var output: std.ArrayList(u8) = .empty;
    for (0..25) |_| {
        try output.appendSlice(arena, "src/dup.zig:10:5: error: undeclared 'x'\n");
    }
    try output.appendSlice(arena, "src/other.zig:4:2: error: type mismatch\n");

    const errs = try error_lines(arena, output.items);
    try testing.expectEqual(@as(usize, 2), errs.len);
    try testing.expectEqual(@as(u32, 25), errs[0].count);
    try testing.expectEqualStrings("src/other.zig", errs[1].file);
    try testing.expectEqual(@as(u32, 1), errs[1].count);

    var rendered: Writer.Allocating = .init(arena);
    try write_errors(&rendered.writer, "", errs);
    try testing.expectEqualStrings(
        "[errors: 2]\n" ++
            "  src/dup.zig:10:5 error: undeclared 'x' (×25)\n" ++
            "  src/other.zig:4:2 error: type mismatch\n",
        rendered.written(),
    );

    // Streaming DiagnosticLines also deduplicates so duplicates never starve ERRORS_MAX.
    var stream: DiagnosticLines = .{};
    defer stream.deinit(testing.allocator);
    try stream.feed(testing.allocator, output.items, true);
    try testing.expectEqual(@as(u32, 2), stream.errors);
    const streamed = try error_lines(arena, stream.kept.items);
    try testing.expectEqual(@as(usize, 2), streamed.len);
    try testing.expectEqualStrings("src/other.zig", streamed[1].file);
}

test "bash known: bare_words unquotes single outer quote pair on tokens" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const words = try bare_words(arena, "'zig' \"build\" 'check' '' \"a'b\" 'x'\"y\"");
    try testing.expectEqual(@as(usize, 6), words.len);
    try testing.expectEqualStrings("zig", words[0]);
    try testing.expectEqualStrings("build", words[1]);
    try testing.expectEqualStrings("check", words[2]);
    try testing.expectEqualStrings("", words[3]);
    try testing.expectEqualStrings("a'b", words[4]);
    try testing.expectEqualStrings("'x'\"y\"", words[5]);

    const runners = [_]checks_config.Runner{.{
        .id = "tests",
        .run = &.{ "zig", "build", "test_server", "-Dui=none", "{args}" },
        .format = "zig",
    }};
    const known = try known_command(
        arena,
        "'zig' \"build\" 'test_server' '-Dui=none' '-Dfilter=foo'",
        &.{},
        .{ .runners = &runners },
    );
    try testing.expectEqual(@TypeOf(known.kind).tests, known.kind);
}
