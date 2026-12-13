//! The project side of a test report (test_run parse, tests{}, headless{}): bare file names
//! as project paths; per failure its frames with the enclosing definition and source line, the
//! test's body and the last commit; a failed headless script's line and last shot; what an
//! odin-format run ran; the "build" failures of a cached pass whose code no longer compiles.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const check_items = @import("check_items.zig");
const test_report = @import("test_report.zig");
const git_run = @import("../git/run.zig");
const line_finder = @import("../scout/line_finder.zig");
const Finder = @import("../scout/finder.zig");
const LineDef = Finder.Def;

/// The bytes of `git log` output that last_commit reads.
const COMMIT_BYTES_MAX = 4096;
/// The files whose last commit a report names.
pub const COMMITS_MAX = 3;

/// A bare file name found in one runner dir ({arg}: the failure's package, then each item) as
/// the project path of each failure and leak.
pub fn resolve_paths(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    real_root: []const u8,
    report: *test_report.Report,
    dirs: []const []const u8,
    items: []const []const u8,
) Allocator.Error!void {
    const failures = try arena.dupe(test_report.Failure, report.failures);
    for (failures) |*f| {
        f.path = try resolve_file(arena, io, root, real_root, f.path, f.pkg, dirs, items);
    }
    report.failures = failures;
    const leaks = try arena.dupe(test_report.Leak, report.leaks);
    for (leaks) |*l| {
        l.path = try resolve_file(arena, io, root, real_root, l.path, l.pkg, dirs, items);
    }
    report.leaks = leaks;
}

/// A printed path as the project names it: an absolute one under the root (or its real path)
/// without it; a bare file name found in a runner dir ({arg}: `pkg`, then each of `items`)
/// with that dir; else as printed.
pub fn resolve_file(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    real_root: []const u8,
    file: []const u8,
    pkg: []const u8,
    dirs: []const []const u8,
    items: []const []const u8,
) Allocator.Error![]const u8 {
    if (std.fs.path.isAbsolute(file)) {
        // The runner may print /private/tmp for /tmp.
        for ([_][]const u8{ root, real_root }) |r| {
            const prefix = std.mem.trimEnd(u8, r, "/");
            const under = file.len > prefix.len and std.mem.startsWith(u8, file, prefix) and
                file[prefix.len] == '/';
            if (under) return file[prefix.len + 1 ..];
        }
        return file;
    }
    if (file.len == 0 or std.mem.findScalar(u8, file, '/') != null) return file;
    for (dirs) |dir| {
        if (std.mem.find(u8, dir, "{arg}") == null) {
            if (try in_dir(arena, io, root, dir, file)) |rel| return rel;
            continue;
        }
        if (pkg.len > 0) {
            const named = try std.mem.replaceOwned(u8, arena, dir, "{arg}", pkg);
            if (try in_dir(arena, io, root, named, file)) |rel| return rel;
        }
        for (items) |item| {
            const named = try std.mem.replaceOwned(u8, arena, dir, "{arg}", item);
            if (try in_dir(arena, io, root, named, file)) |rel| return rel;
        }
    }
    return file;
}

/// `dir/file` when that path exists under the root; null: it does not.
fn in_dir(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    dir: []const u8,
    file: []const u8,
) Allocator.Error!?[]const u8 {
    const rel = try std.mem.concat(arena, u8, &.{ std.mem.trimEnd(u8, dir, "/"), "/", file });
    const full = try std.mem.concat(arena, u8, &.{ root, "/", rel });
    if (std.Io.Dir.cwd().statFile(io, full, .{})) |_| return rel else |_| return null;
}

/// Per failure: the frames of its log inside the project (its own place when the log shows
/// none) with their source line and enclosing definition, and for the first BODIES_MAX the
/// test's body. A frame's definition comes from `finder`'s syntax tree; a file the finder does
/// not read, no finder, or a file over TREE_BYTES_MAX has the line guesses.
pub fn enrich(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    real_root: []const u8,
    dirs: []const []const u8,
    items: []const []const u8,
    finder: ?Finder,
    failures: []test_report.Failure,
) Allocator.Error!void {
    var sources: Sources = .{ .finder = finder };
    for (failures, 0..) |*failure, i| {
        const frames = try project_frames(arena, io, .{
            .root = root,
            .real_root = real_root,
            .dirs = dirs,
            .items = items,
        }, failure.*, &sources);
        for (frames) |*frame| try frame_source(arena, io, root, frame, &sources);
        failure.frames = frames;
        if (i < BODIES_MAX) {
            failure.body = try test_body(arena, io, root, dirs, failure.*, &sources);
        }
    }
}

/// Each failure with frames gets the last commit of its top frame's file; at most
/// COMMITS_MAX files are asked.
pub fn add_commits(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    failures: []test_report.Failure,
) Allocator.Error!void {
    var commits: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (failures) |*failure| {
        if (failure.frames.len == 0) continue;
        const path = failure.frames[0].path;
        if (commits.get(path)) |commit| {
            failure.commit = commit;
        } else if (commits.count() < COMMITS_MAX) {
            failure.commit = try last_commit(arena, io, root, path);
            try commits.put(arena, path, failure.commit);
        }
    }
    assert(commits.count() <= COMMITS_MAX);
}

/// "abc1234 subject": the last commit of `path`; "": none, or git failed.
fn last_commit(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    path: []const u8,
) Allocator.Error![]const u8 {
    const args = [_][]const u8{ "log", "-1", "--format=%h %s", "--", path };
    const r = try git_run.run(arena, io, null, root, &args, COMMIT_BYTES_MAX);
    if (!r.success) return "";
    return std.mem.trim(u8, r.output, " \t\r\n");
}

/// Where project_frames looks for a printed path.
const Place = struct {
    root: []const u8,
    real_root: []const u8,
    dirs: []const []const u8,
    items: []const []const u8,
};

/// The frames of a failure's log inside the project (its own place when the log shows none):
/// each path as the project names it, kept when its file has that line.
fn project_frames(
    arena: Allocator,
    io: std.Io,
    place: Place,
    failure: test_report.Failure,
    sources: *Sources,
) Allocator.Error![]test_report.Frame {
    var raw: []const test_report.Frame = if (failure.frames.len > 0)
        failure.frames
    else
        try test_report.log_frames(arena, failure.log_excerpt);
    if (raw.len == 0 and failure.path.len > 0 and failure.line > 0) {
        const own: test_report.Frame = .{ .path = failure.path, .line = failure.line };
        raw = try arena.dupe(test_report.Frame, &.{own});
    }
    var out: std.ArrayList(test_report.Frame) = .empty;
    next: for (raw) |frame| {
        if (frame.line == 0) continue;
        const path = try resolve_file(
            arena,
            io,
            place.root,
            place.real_root,
            frame.path,
            failure.pkg,
            place.dirs,
            place.items,
        );
        if (frame.line > (try source_of(arena, io, place.root, path, sources)).lines.len) continue;
        for (out.items) |x| {
            if (x.line == frame.line and std.mem.eql(u8, x.path, path)) continue :next;
        }
        var kept = frame;
        kept.path = path;
        try out.append(arena, kept);
    }
    return out.items;
}

/// The line of each failed script (`expected`) and the last `shot FILE` at or before it
/// (`screenshot`); a relative script is under the root.
pub fn headless_enrich(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    report: *test_report.Report,
) Allocator.Error!void {
    const scripts = try arena.dupe(test_report.ScriptResult, report.scripts);
    for (scripts) |*x| {
        if (x.ok or x.line == 0) continue;
        const path = if (std.fs.path.isAbsolute(x.script) or root.len == 0)
            x.script
        else
            try std.mem.concat(arena, u8, &.{ root, "/", x.script });
        const data = std.Io.Dir.cwd().readFileAlloc(
            io,
            path,
            arena,
            .limited(FRAME_FILE_BYTES_MAX),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        var lines = std.mem.splitScalar(u8, data, '\n');
        var n: u32 = 0;
        while (lines.next()) |line| {
            n += 1;
            const t = std.mem.trim(u8, line, " \t\r");
            if (std.mem.startsWith(u8, t, "shot ")) {
                var words = std.mem.tokenizeAny(u8, t, " \t");
                _ = words.next();
                if (words.next()) |shot| x.screenshot = shot;
            }
            if (n == x.line) {
                x.expected = t;
                break;
            }
        }
    }
    report.scripts = scripts;
}

/// What an odin-format tests run ran, from what it asked for. A package that passed without a
/// test count or from the cache ran its named tests: those its dir defines count as passed
/// (cached ones as cached_tests). A run where 0 tests ran (no name defined in the package, the
/// runner's "no test matched", an ok with no pass at all) fails with that reason: "ok, passed
/// 0" reads as a pass and costs a rerun. No io or root: no dir to look in.
pub fn runs_check(
    arena: Allocator,
    io_given: ?std.Io,
    root: []const u8,
    dirs: []const []const u8,
    items: []const []const u8,
    names: []const []const u8,
    exit_code: i64,
    report: *test_report.Report,
) Allocator.Error!void {
    var failures: std.ArrayList(test_report.Failure) = .empty;
    try failures.appendSlice(arena, report.failures);
    var uncounted: std.ArrayList([]const u8) = .empty;
    try uncounted.appendSlice(arena, report.uncounted_items);
    const asked = std.math.cast(u32, names.len) orelse std.math.maxInt(u32);
    if (names.len > 0) for (items) |item| {
        var dir: []const u8 = "";
        if (io_given) |io| {
            if (root.len > 0) dir = try runner_dir(arena, io, root, dirs, item);
        }
        var no_match = false;
        for (failures.items) |f| {
            if (std.mem.eql(u8, f.name, test_report.NO_MATCH) and std.mem.eql(u8, f.pkg, item)) {
                no_match = true;
            }
        }
        var found: u32 = 0;
        if (dir.len > 0) for (names) |name| {
            const dot = if (std.mem.findScalarLast(u8, name, '.')) |d| d + 1 else 0;
            if (try defines_proc(arena, io_given.?, root, dir, name[dot..])) found += 1;
        };
        if (no_match or (dir.len > 0 and found == 0)) {
            const message = try arena.print("0 tests ran: no test named {s} in {s}", .{
                try std.mem.join(arena, ", ", names),
                if (dir.len > 0) dir else item,
            });
            try none_ran(arena, &failures, report, item, message);
            continue;
        }
        // No dir to look in: the names asked for are the tests the package ran.
        if (found == 0) found = asked;
        if (index_of_text(uncounted.items, item)) |i| {
            report.passed +|= found;
            report.ok_uncounted -|= 1;
            _ = uncounted.orderedRemove(i);
        } else if (index_of_text(report.cached_items, item) != null) {
            report.passed +|= found;
            report.cached_tests +|= found;
        }
    };
    report.uncounted_items = uncounted.items;
    const nothing = report.passed == 0 and report.ok_uncounted == 0 and report.cached == 0;
    if (exit_code == 0 and nothing and failures.items.len == 0) {
        var places: std.ArrayList([]const u8) = .empty;
        for (items) |item| {
            var dir: []const u8 = "";
            if (io_given) |io| {
                if (root.len > 0) dir = try runner_dir(arena, io, root, dirs, item);
            }
            try places.append(arena, if (dir.len > 0) dir else item);
        }
        const message = try arena.print("0 tests ran{s}{s}", .{
            if (places.items.len > 0) " in " else "",
            try std.mem.join(arena, ", ", places.items),
        });
        const pkg = try std.mem.join(arena, ",", items);
        try none_ran(arena, &failures, report, pkg, message);
    }
    report.failures = failures.items;
}

/// The dirs of the cached packages `names` that the project's check reads, each with its
/// package.
pub const CachedDirs = struct {
    paths: []const []const u8,
    of: []const []const u8,
};

pub fn cached_dirs(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    dirs: []const []const u8,
    names: []const []const u8,
) Allocator.Error!CachedDirs {
    var paths: std.ArrayList([]const u8) = .empty;
    var of: std.ArrayList([]const u8) = .empty;
    for (names) |name| {
        const dir = try runner_dir(arena, io, root, dirs, name);
        if (dir.len == 0) continue;
        try paths.append(arena, dir);
        try of.append(arena, name);
    }
    assert(paths.items.len == of.items.len);
    return .{ .paths = paths.items, .of = of.items };
}

/// A cached pass is the runner's result for the files as they were when it passed. Each error
/// of the project's check of the cached packages' dirs (`check_text`) is a "build" failure, so
/// a stale cache entry never reads as a pass.
pub fn cached_failures(
    arena: Allocator,
    root: []const u8,
    cached: CachedDirs,
    check_text: []const u8,
    report: *test_report.Report,
) Allocator.Error!void {
    var failures: std.ArrayList(test_report.Failure) = .empty;
    try failures.appendSlice(arena, report.failures);
    var bad: std.StringHashMapUnmanaged(void) = .empty;
    for (try check_items.parse(arena, check_text)) |item| {
        if (!std.mem.eql(u8, item.severity, "error")) continue;
        var path = item.path;
        if (path.len > root.len and std.mem.startsWith(u8, path, root) and path[root.len] == '/') {
            path = path[root.len + 1 ..];
        }
        var pkg: []const u8 = "";
        for (cached.paths, cached.of) |dir, name| {
            if (path.len > dir.len and std.mem.startsWith(u8, path, dir) and path[dir.len] == '/') {
                pkg = name;
            }
        }
        try failures.append(arena, .{
            .name = "build",
            .pkg = pkg,
            .path = path,
            .line = std.math.cast(u32, item.line orelse 0) orelse 0,
            .message = item.message,
            .log_excerpt = "cached pass; the project's check of the current code fails",
        });
        if (!bad.contains(pkg)) report.failed +|= 1;
        try bad.put(arena, pkg, {});
    }
    report.failures = failures.items;
}

/// The "no test matched" failure of `pkg` gets `message`; with none, one is added.
fn none_ran(
    arena: Allocator,
    failures: *std.ArrayList(test_report.Failure),
    report: *test_report.Report,
    pkg: []const u8,
    message: []const u8,
) Allocator.Error!void {
    for (failures.items) |*f| {
        if (std.mem.eql(u8, f.name, test_report.NO_MATCH) and std.mem.eql(u8, f.pkg, pkg)) {
            f.message = message;
            return;
        }
    }
    try failures.append(arena, .{ .name = test_report.NO_MATCH, .pkg = pkg, .message = message });
    report.failed +|= 1;
}

fn index_of_text(list: []const []const u8, x: []const u8) ?usize {
    for (list, 0..) |item, i| {
        if (std.mem.eql(u8, item, x)) return i;
    }
    return null;
}

/// A file of `dir` declares `name` as a proc ("name :: proc", "@(test) name :: proc").
fn defines_proc(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    dir: []const u8,
    name: []const u8,
) Allocator.Error!bool {
    if (name.len == 0) return false;
    const full = try std.mem.concat(arena, u8, &.{ root, "/", dir });
    var listing = std.Io.Dir.cwd().openDir(io, full, .{ .iterate = true }) catch return false;
    defer listing.close(io);
    var entries = listing.iterate();
    for (0..BODY_DIR_FILES_MAX) |_| {
        const entry = (entries.next(io) catch return false) orelse return false;
        if (entry.kind != .file) continue;
        const data = listing.readFileAlloc(
            io,
            entry.name,
            arena,
            .limited(FRAME_FILE_BYTES_MAX),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        var from: usize = 0;
        while (std.mem.findPos(u8, data, from, name)) |i| {
            from = i + name.len;
            if (i > 0 and is_word_byte(data[i - 1])) continue;
            const rest = std.mem.trimStart(u8, data[from..], " \t\r\n");
            if (!std.mem.startsWith(u8, rest, "::")) continue;
            if (std.mem.startsWith(u8, std.mem.trimStart(u8, rest[2..], " \t"), "proc")) {
                return true;
            }
        }
    }
    return false;
}

fn is_word_byte(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_';
}

/// The dir of a runner's package: the first of `dirs` that exists with {arg} = name; "." (the
/// default package) takes the first dir without {arg}. No dirs: the name itself. "": none exists.
pub fn runner_dir(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    dirs: []const []const u8,
    name: []const u8,
) Allocator.Error![]const u8 {
    const default = std.mem.eql(u8, name, ".");
    if (dirs.len == 0) {
        if (default or name.len == 0) return "";
        return if (try is_dir(arena, io, root, name)) name else "";
    }
    for (dirs) |dir| {
        if ((std.mem.find(u8, dir, "{arg}") != null) == default) continue;
        const named = try std.mem.replaceOwned(u8, arena, dir, "{arg}", name);
        const folder = std.mem.trimEnd(u8, named, "/");
        if (try is_dir(arena, io, root, folder)) return folder;
    }
    return "";
}

fn is_dir(arena: Allocator, io: std.Io, root: []const u8, path: []const u8) Allocator.Error!bool {
    const full = try std.mem.concat(arena, u8, &.{ root, "/", path });
    const stat = std.Io.Dir.cwd().statFile(io, full, .{}) catch return false;
    return stat.kind == .directory;
}

/// The failures whose test body a report gets.
const BODIES_MAX = 3;
/// The lines of one test body; a longer one ends with a cut line.
const BODY_LINES_MAX = 25;
/// The files of one runner dir that the search for a test body reads.
const BODY_DIR_FILES_MAX = 400;

/// A frame's source line and, when a definition holds it, that definition's name and signature
/// (its attribute lines first). The innermost definition wins, as code_tags.region does.
fn frame_source(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    frame: *test_report.Frame,
    sources: *Sources,
) Allocator.Error!void {
    const source = try source_of(arena, io, root, frame.path, sources);
    if (frame.line == 0 or frame.line > source.lines.len) return;
    frame.text = std.mem.trim(u8, source.lines[frame.line - 1], " \t\r");
    var inner: ?LineDef = null;
    for (source.defs) |def| {
        if (def.first > frame.line or def.last < frame.line) continue;
        if (inner == null or def.depth >= inner.?.depth) inner = def;
    }
    const def = inner orelse return;
    frame.symbol = def.name;
    var head_text: std.ArrayList(u8) = .empty;
    for (source.lines[def.first - 1 - def.doc .. def.first - 1]) |line| {
        const attribute = std.mem.trim(u8, line, " \t\r");
        if (!std.mem.startsWith(u8, attribute, "@")) continue;
        try head_text.appendSlice(arena, attribute);
        try head_text.append(arena, ' ');
    }
    try head_text.appendSlice(arena, def.signature);
    const text = head_text.items;
    if (std.mem.eql(u8, text, def.name)) return;
    if (text.len <= test_report.SIGNATURE_MAX) {
        frame.signature = text;
        return;
    }
    var cut: usize = test_report.SIGNATURE_MAX;
    while (cut > 0 and (text[cut] & 0xC0) == 0x80) cut -= 1;
    const head = std.mem.trimEnd(u8, text[0..cut], " \t");
    frame.signature = try std.mem.concat(arena, u8, &.{ head, "…" });
}

/// The definition of a failure's test (its name after the last "."): searched in its file,
/// its frames' files, then the files of its package's runner dirs. At most BODY_LINES_MAX
/// lines, then a cut line with the read that shows the rest.
fn test_body(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    dirs: []const []const u8,
    failure: test_report.Failure,
    sources: *Sources,
) Allocator.Error![]const u8 {
    const dot = if (std.mem.findScalarLast(u8, failure.name, '.')) |d| d + 1 else 0;
    const short = failure.name[dot..];
    if (short.len == 0) return "";
    var candidates: std.ArrayList([]const u8) = .empty;
    if (failure.path.len > 0) try candidates.append(arena, failure.path);
    for (failure.frames) |frame| try candidates.append(arena, frame.path);
    if (failure.pkg.len > 0) {
        for (dirs) |dir| {
            const named = try std.mem.replaceOwned(u8, arena, dir, "{arg}", failure.pkg);
            const folder = std.mem.trimEnd(u8, named, "/");
            const full = try std.mem.concat(arena, u8, &.{ root, "/", folder });
            var listing = std.Io.Dir.cwd().openDir(io, full, .{ .iterate = true }) catch continue;
            defer listing.close(io);
            var entries = listing.iterate();
            for (0..BODY_DIR_FILES_MAX) |_| {
                const entry = (entries.next(io) catch break) orelse break;
                if (entry.kind != .file) continue;
                try candidates.append(arena, try std.mem.concat(
                    arena,
                    u8,
                    &.{ folder, "/", entry.name },
                ));
            }
        }
    }
    for (candidates.items) |path| {
        const source = try source_of(arena, io, root, path, sources);
        for (source.guessed) |def| {
            if (!std.mem.eql(u8, def.name, short)) continue;
            const count = def.last - def.first + 1;
            const kept = source.lines[def.first - 1 ..][0..@min(count, BODY_LINES_MAX)];
            const body = try std.mem.join(arena, "\n", kept);
            if (count <= BODY_LINES_MAX) return body;
            return try arena.print(
                "{s}\n[cut: {d} of {d} lines; read{{path=\"{s}\", lines={{{d}, {d}}}}}]",
                .{ body, BODY_LINES_MAX, count, path, def.first + BODY_LINES_MAX, def.last },
            );
        }
    }
    return "";
}

/// A project file's lines and definitions, read once per report. `defs` are the syntax tree's
/// when the finder reads the file, else the line guesses; `guessed` are always the line guesses,
/// which find a test's body.
const Source = struct {
    lines: []const []const u8 = &.{},
    defs: []const LineDef = &.{},
    guessed: []const LineDef = &.{},
};

/// The files of one report and the finder that parses them.
const Sources = struct {
    map: std.StringHashMapUnmanaged(Source) = .empty,
    finder: ?Finder = null,
};

/// The lines and definitions of a project file; none: outside the project, unreadable, binary
/// or bigger than FRAME_FILE_BYTES_MAX.
fn source_of(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    path: []const u8,
    sources: *Sources,
) Allocator.Error!Source {
    if (path.len == 0 or std.fs.path.isAbsolute(path) or std.mem.find(u8, path, "..") != null) {
        return .{};
    }
    if (sources.map.get(path)) |source| return source;
    const full = try std.mem.concat(arena, u8, &.{ root, "/", path });
    const data = std.Io.Dir.cwd().readFileAlloc(
        io,
        full,
        arena,
        .limited(FRAME_FILE_BYTES_MAX),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    var source: Source = .{};
    if (data) |bytes| {
        if (std.mem.findScalar(u8, bytes[0..@min(bytes.len, 8000)], 0) == null) {
            const guessed = try line_finder.guess_defs(arena, bytes);
            source = .{
                .lines = try line_finder.split_lines(arena, bytes),
                .defs = try tree_defs(arena, sources.finder, path, bytes) orelse guessed,
                .guessed = guessed,
            };
        }
    }
    try sources.map.put(arena, path, source);
    return source;
}

/// The definitions that the finder's syntax tree gives; null: the line guesses answer. A file
/// over TREE_BYTES_MAX takes the guesses, as the reference's code_tags.defs does
/// (code_tags.odin:119-131: a tree for a file up to MAX_FILE, else line_defs).
fn tree_defs(
    arena: Allocator,
    finder: ?Finder,
    path: []const u8,
    bytes: []const u8,
) Allocator.Error!?[]const LineDef {
    const tree = finder orelse return null;
    if (bytes.len > TREE_BYTES_MAX) return null;
    return tree.defs_with_metadata(arena, path, bytes);
}

/// The bytes of a file whose lines a frame may name at most.
const FRAME_FILE_BYTES_MAX = 8 << 20;
/// The bytes of a file up to which its frames' definitions come from a syntax tree.
const TREE_BYTES_MAX = 4 << 20;
const testing = std.testing;
const TreeFinder = @import("../syntax/tree_finder.zig");

// reference: src/test_run/context_test.odin:10
test "test context: enrich signature" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var dir = testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.createDir(io, "src", .default_dir);
    try dir.dir.writeFile(io, .{
        .sub_path = "src/a_test.odin",
        .data = "package a\n\nhelper :: proc(n: int) -> int {\n\treturn n + 1\n}\n",
    });
    try dir.dir.writeFile(io, .{
        .sub_path = "src/t.py",
        .data = "class T:\n    def test_x(self, y):\n        assert y\n",
    });
    try dir.dir.writeFile(io, .{
        .sub_path = "src/t.ts",
        .data = "function check(a: number): void {\n  throw new Error()\n}\n",
    });
    const temp = try dir.dir.realPathFileAlloc(io, ".", arena);
    var failures = [_]test_report.Failure{
        .{ .name = "a.test_a", .path = "src/a_test.odin", .line = 4, .message = "want 2" },
        .{ .name = "t.test_x", .path = "src/t.py", .line = 3, .message = "assert" },
        .{ .name = "t.check", .path = "src/t.ts", .line = 2, .message = "Error" },
    };
    var trees: TreeFinder = .{ .io = io };
    defer trees.deinit();
    try enrich(arena, io, temp, temp, &.{}, &.{}, trees.finder(), &failures);
    const expected = [3][2][]const u8{
        .{ "helper", "helper :: proc(n: int) -> int" },
        .{ "test_x", "def test_x(self, y):" },
        .{ "check", "function check(a: number): void" },
    };
    for (failures, expected) |failure, want| {
        try testing.expectEqual(1, failure.frames.len);
        try testing.expectEqualStrings(want[0], failure.frames[0].symbol);
        try testing.expectEqualStrings(want[1], failure.frames[0].signature);
    }
    const report: test_report.Report = .{ .failed = 3, .failures = &failures };
    const rendered = try test_report.report_text(arena, report, false, .tests, 1, 3);
    const head = "{line,test,message,in,code:raw}:\n  4,";
    try testing.expect(std.mem.find(u8, rendered, head) != null);
    try testing.expect(std.mem.find(u8, rendered, ",helper,return n + 1\n") != null);
}

// no reference test: git grep -n 'test_frame\|--tb=short' a0301b53d -- src/test_run
// The innermost definition supplies the frame, not a partial declaration line (context.odin:84).
test "test context: pytest frames use multiline definitions" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var dir = testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.writeFile(io, .{
        .sub_path = "test_frame.py",
        .data =
        \\def check(
        \\    value,
        \\):
        \\    assert value == 2
        \\
        \\
        \\def test_frame():
        \\    check(1)
        ,
    });
    const root = try dir.dir.realPathFileAlloc(io, ".", arena);
    const output =
        \\F                                                                        [100%]
        \\=================================== FAILURES ===================================
        \\__________________________________ test_frame __________________________________
        \\test_frame.py:8: in test_frame
        \\    check(1)
        \\test_frame.py:4: in check
        \\    assert value == 2
        \\E   assert 1 == 2
        \\=========================== short test summary info ============================
        \\FAILED test_frame.py::test_frame - assert 1 == 2
        \\1 failed in 0.02s
    ;
    const report = try test_report.parse(arena, .pytest, output);
    const failures = try arena.dupe(test_report.Failure, report.failures);
    var trees: TreeFinder = .{ .io = io };
    defer trees.deinit();
    try enrich(arena, io, root, root, &.{}, &.{}, trees.finder(), failures);
    try testing.expectEqual(1, failures.len);
    const frames = failures[0].frames;
    try testing.expectEqual(2, frames.len);
    try testing.expectEqual(4, frames[0].line);
    try testing.expectEqualStrings("check", frames[0].symbol);
    try testing.expectEqualStrings("def check( value, ):", frames[0].signature);
    try testing.expectEqualStrings("assert value == 2", frames[0].text);
    try testing.expectEqual(8, frames[1].line);
    try testing.expectEqualStrings("test_frame", frames[1].symbol);
    try testing.expectEqualStrings("def test_frame():", frames[1].signature);
}

test "test context: each check error of a cached package is one build failure per package" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var report: test_report.Report = .{ .passed = 2, .cached = 2 };
    const cached: CachedDirs = .{ .paths = &.{ "src/a", "src/b" }, .of = &.{ "a", "b" } };
    const check_text = "/r/src/a/x.odin:3:1: error: bad\n/r/src/a/y.odin:4:1: error: worse\n" ++
        "/r/src/b/z.odin:5:1: warning: meh\n";
    try cached_failures(arena, "/r", cached, check_text, &report);
    try testing.expectEqual(1, report.failed);
    try testing.expectEqual(2, report.failures.len);
    try testing.expectEqualStrings("build", report.failures[0].name);
    try testing.expectEqualStrings("a", report.failures[0].pkg);
    try testing.expectEqualStrings("src/a/x.odin", report.failures[0].path);
    try testing.expectEqual(3, report.failures[0].line);
    try testing.expectEqualStrings("bad", report.failures[0].message);
    try testing.expectEqualStrings(
        "cached pass; the project's check of the current code fails",
        report.failures[0].log_excerpt,
    );
    try testing.expectEqualStrings("src/a/y.odin", report.failures[1].path);
}

test "test context: enrich preserves parser frames for zig test failures" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var dir = testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.createDirPath(io, "src");
    try dir.dir.writeFile(io, .{
        .sub_path = "src/helper.zig",
        .data = "pub fn check(v: u32) !void {\n    if (v != 2) return error.Bad;\n}\n",
    });
    try dir.dir.writeFile(io, .{
        .sub_path = "src/helper_test.zig",
        .data = "test \"helper\" {\n    try check(1);\n}\n",
    });
    const root = try dir.dir.realPathFileAlloc(io, ".", arena);
    const parsed_frames = [_]test_report.Frame{
        .{ .path = try std.fs.path.join(arena, &.{ root, "src/helper.zig" }), .line = 2 },
        .{ .path = try std.fs.path.join(arena, &.{ root, "src/helper_test.zig" }), .line = 2 },
    };
    var failures = [_]test_report.Failure{.{
        .name = "helper",
        .path = "src/helper_test.zig",
        .line = 2,
        .message = "error.Bad",
        .log_excerpt = "error: 'helper_test.test.helper' failed:",
        .frames = &parsed_frames,
    }};
    try enrich(arena, io, root, root, &.{}, &.{}, null, &failures);
    try testing.expectEqual(@as(usize, 2), failures[0].frames.len);
    try testing.expectEqualStrings("src/helper.zig", failures[0].frames[0].path);
    try testing.expectEqual(@as(u32, 2), failures[0].frames[0].line);
    try testing.expectEqualStrings("src/helper_test.zig", failures[0].frames[1].path);
}
