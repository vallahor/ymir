//! Check the import directions of the UI layers (docs/design/levi.md section 1.2). The scan
//! reads Zig tokens, so an `@import` in a comment or a plain string is not an import.
//!
//! `layer_lint [--quiet] UI_DIR`: a forbidden import always fails. A direct `ymui` import in a
//! screen (L5) is tracked: `layer_lint_allow.zon` holds the count of each file, and a new file,
//! a higher count, a lower count or a stale entry fails, so the list only shrinks until WP9.
const std = @import("std");

const Allow = struct {
    path: []const u8,
    count: u32,
};
const ALLOW: []const Allow = @import("layer_lint_allow.zon");

const Layer = enum {
    /// L0 `ui/gui/`, `ui/tui/`.
    platform,
    /// L1 `ui/ymui/` without `levi/` and `titan/`.
    core,
    /// L2 `ui/ymui/levi/`.
    levi,
    /// L3 `ui/ymui/titan/`.
    titan,
    /// L4 `ui/app/components/`.
    app_components,
    /// L5 `ui/app/` without `components/`.
    screens,
};

/// The module names of the build that belong to a UI layer. `root` is the root file of the
/// executable or test (an entry point), so only the platform may name it.
const MODULE_LAYERS = std.StaticStringMap(Layer).initComptime(.{
    .{ "gui", .platform },
    .{ "tui", .platform },
    .{ "root", .platform },
    .{ "sdl", .platform },
    .{ "vt", .platform },
    .{ "stb_truetype", .platform },
    .{ "fonts", .platform },
    .{ "gui_build_options", .platform },
    .{ "ymui", .core },
    .{ "levi", .levi },
    .{ "titan", .titan },
    .{ "ymir_app", .screens },
    .{ "state_store", .platform },
    .{ "oneshot", .platform },
    .{ "pty", .platform },
    .{ "io_threaded", .platform },
    .{ "qa_audit", .screens },
    .{ "stb_png", .screens },
});

const Target = union(enum) {
    /// `std` or `builtin`.
    std_lib,
    /// A module or a file under the UI folder that is not in a UI layer.
    outside,
    /// A file path that leaves the UI folder, is absolute, has a `\`, or passes a limit.
    escaped_path,
    /// An `@import` whose argument is not one plain string literal with no escape.
    not_literal,
    layer: Layer,
};

const Verdict = enum { allowed, forbidden, tracked };

const DEPTH_MAX = 32;
const PATH_BYTES_MAX = 1024;
const SOURCE_BYTES_MAX = 4 * 1024 * 1024;
const ENTRY_COUNT_MAX = 64 * 1024;

/// The layer of a path relative to the UI folder, with `/` separators.
fn layer_of(path: []const u8) ?Layer {
    if (under(path, "gui") or under(path, "tui")) return .platform;
    if (under(path, "ymui/levi")) return .levi;
    if (under(path, "ymui/titan")) return .titan;
    if (under(path, "ymui")) return .core;
    if (under(path, "app/components")) return .app_components;
    if (under(path, "app")) return .screens;
    return null;
}

fn under(path: []const u8, dir: []const u8) bool {
    return path.len > dir.len and std.mem.startsWith(u8, path, dir) and path[dir.len] == '/';
}

/// Joins the folder of `from` and `relative`, and removes `.` and `..` parts. Null when the
/// result leaves the UI folder, the path is absolute or has a `\`, or a limit is passed.
fn resolve_file(
    buffer: *[PATH_BYTES_MAX]u8,
    from: []const u8,
    relative: []const u8,
) ?[]const u8 {
    if (relative.len == 0 or relative[0] == '/') return null;
    if (std.mem.findScalar(u8, relative, '\\') != null) return null;
    var parts: [DEPTH_MAX][]const u8 = undefined;
    var depth: u32 = 0;
    const dir = std.fs.path.dirnamePosix(from) orelse "";
    for ([_][]const u8{ dir, relative }) |piece| {
        var it = std.mem.tokenizeScalar(u8, piece, '/');
        while (it.next()) |part| {
            if (std.mem.eql(u8, part, ".")) continue;
            if (std.mem.eql(u8, part, "..")) {
                if (depth == 0) return null;
                depth -= 1;
                continue;
            }
            if (depth == DEPTH_MAX) return null;
            parts[depth] = part;
            depth += 1;
        }
    }
    var writer: std.Io.Writer = .fixed(buffer);
    for (parts[0..depth], 0..) |part, index| {
        if (index != 0) writer.writeByte('/') catch return null;
        writer.writeAll(part) catch return null;
    }
    return writer.buffered();
}

fn target_of(from: []const u8, name: []const u8) Target {
    if (std.mem.eql(u8, name, "std") or std.mem.eql(u8, name, "builtin")) return .std_lib;
    const file = std.mem.endsWith(u8, name, ".zig") or std.mem.endsWith(u8, name, ".zon");
    if (!file) {
        const layer = MODULE_LAYERS.get(name) orelse return .outside;
        return .{ .layer = layer };
    }
    var buffer: [PATH_BYTES_MAX]u8 = undefined;
    const path = resolve_file(&buffer, from, name) orelse return .escaped_path;
    const layer = layer_of(path) orelse return .outside;
    return .{ .layer = layer };
}

/// The layer matrix of titan-prompt.md section 2.
fn verdict(from: Layer, target: Target) Verdict {
    const to = switch (target) {
        .std_lib => return .allowed,
        // An import the scan cannot place fails closed in every layer.
        .escaped_path, .not_literal => return .forbidden,
        // Levi is pure: only `std`, `builtin` and its own files.
        .outside => return if (from == .levi) .forbidden else .allowed,
        .layer => |layer| layer,
    };
    return switch (from) {
        // Levi serves the core and Titan, the app components serve the screens.
        .platform => switch (to) {
            .platform, .core, .titan, .screens => .allowed,
            .levi, .app_components => .forbidden,
        },
        .levi => if (to == .levi) .allowed else .forbidden,
        .core => switch (to) {
            .core, .levi => .allowed,
            .platform, .titan, .app_components, .screens => .forbidden,
        },
        .titan => switch (to) {
            .core, .levi, .titan => .allowed,
            .platform, .app_components, .screens => .forbidden,
        },
        .app_components => switch (to) {
            .titan, .app_components => .allowed,
            .platform, .core, .levi, .screens => .forbidden,
        },
        .screens => switch (to) {
            .titan, .app_components, .screens => .allowed,
            // Until WP9 moves the screens to Titan: counted against the allow list.
            .core => .tracked,
            .platform, .levi => .forbidden,
        },
    };
}

const Result = struct {
    forbidden: u32 = 0,
    tracked: u32 = 0,
};

/// Counts the imports of one file and writes a line for each forbidden import.
fn scan(path: []const u8, src: [:0]const u8, out: *std.Io.Writer) std.Io.Writer.Error!Result {
    var result: Result = .{};
    const from = layer_of(path) orelse return result;
    var tokens = std.zig.Tokenizer.init(src);
    var line: u32 = 1;
    var counted: usize = 0;
    while (true) {
        const token = tokens.next();
        switch (token.tag) {
            .eof => return result,
            .builtin => {
                if (!std.mem.eql(u8, src[token.loc.start..token.loc.end], "@import")) continue;
                const name = import_name(&tokens, src);
                const target: Target = if (name) |text| target_of(path, text) else .not_literal;
                switch (verdict(from, target)) {
                    .allowed => {},
                    .tracked => result.tracked += 1,
                    .forbidden => {
                        line += @intCast(std.mem.countScalar(
                            u8,
                            src[counted..token.loc.start],
                            '\n',
                        ));
                        counted = token.loc.start;
                        result.forbidden += 1;
                        try out.print("ui/{s}:{d}: {t} must not import \"{s}\" ({s})\n", .{
                            path, line, from, name orelse "?", describe(target),
                        });
                    },
                }
            },
            else => {},
        }
    }
}

/// The name of `@import("name")` (an optional trailing comma is allowed). Null when the
/// argument is anything else: an identifier, a `++`, a multiline string or an escape.
fn import_name(tokens: *std.zig.Tokenizer, src: [:0]const u8) ?[]const u8 {
    if (tokens.next().tag != .l_paren) return null;
    const literal = tokens.next();
    if (literal.tag != .string_literal) return null;
    const name = src[literal.loc.start + 1 .. literal.loc.end - 1];
    if (std.mem.findScalar(u8, name, '\\') != null) return null;
    var close = tokens.next();
    if (close.tag == .comma) close = tokens.next();
    if (close.tag != .r_paren) return null;
    return name;
}

fn describe(target: Target) []const u8 {
    return switch (target) {
        .std_lib => "std",
        .outside => "outside the layers Levi may import",
        .escaped_path => "a path out of the UI folder",
        .not_literal => "not one plain string literal",
        .layer => |layer| @tagName(layer),
    };
}

/// True when the tracked count of a file differs from its allow entry.
fn check_budget(
    path: []const u8,
    tracked: u32,
    allowed: u32,
    out: *std.Io.Writer,
) std.Io.Writer.Error!bool {
    if (tracked == allowed) return false;
    if (tracked < allowed) {
        try out.print("ui/{s}: {d} direct ymui imports, allow list has {d}; " ++
            "lower the allow entry\n", .{ path, tracked, allowed });
    } else {
        try out.print("ui/{s}: {d} direct ymui imports, allow list has {d}; " ++
            "import titan instead\n", .{ path, tracked, allowed });
    }
    return true;
}

pub fn main(init: std.process.Init) u8 {
    return run(init) catch |err| {
        std.log.err("layer_lint: {t}", .{err});
        return 1;
    };
}

fn run(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const quiet = args.len == 3 and std.mem.eql(u8, args[1], "--quiet");
    if (args.len != 2 and !quiet) return error.ExpectedUiDirectory;
    var dir = try std.Io.Dir.cwd().openDir(init.io, args[args.len - 1], .{ .iterate = true });
    defer dir.close(init.io);
    var walk = try dir.walk(init.gpa);
    defer walk.deinit(init.io);
    var seen: [ALLOW.len]bool = @splat(false);
    var failed = false;
    var tracked_total: u32 = 0;
    var tracked_files: u32 = 0;
    var stderr_buffer: [4096]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(init.io, &stderr_buffer);
    var stdout_buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &stdout_buffer);
    for (0..ENTRY_COUNT_MAX) |_| {
        const entry = try walk.next(init.io) orelse break;
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        const src = try entry.dir.readFileAllocOptions(
            init.io,
            entry.basename,
            init.gpa,
            .limited(SOURCE_BYTES_MAX),
            .of(u8),
            0,
        );
        defer init.gpa.free(src);
        var path_buffer: [PATH_BYTES_MAX]u8 = undefined;
        if (entry.path.len > path_buffer.len) return error.NameTooLong;
        const path = path_buffer[0..entry.path.len];
        for (entry.path, path) |c, *out| out.* = if (c == std.fs.path.sep) '/' else c;
        const result = try scan(path, src, &stderr.interface);
        if (result.forbidden != 0) failed = true;
        const allowed: u32 = for (ALLOW, &seen) |item, *found| {
            if (std.mem.eql(u8, path, item.path)) {
                found.* = true;
                break item.count;
            }
        } else 0;
        if (try check_budget(path, result.tracked, allowed, &stderr.interface)) failed = true;
        if (result.tracked != 0) {
            tracked_total += result.tracked;
            tracked_files += 1;
            if (!quiet) try stdout.interface.print("ui/{s}: {d}\n", .{ path, result.tracked });
        }
    } else return error.TooManyEntries;
    for (seen, ALLOW) |found, item| {
        if (found and item.count != 0) continue;
        try stderr.interface.print("ui/{s}: remove stale allow entry\n", .{item.path});
        failed = true;
    }
    if (!quiet) {
        try stdout.interface.print(
            "layer_lint: {d} direct ymui imports in {d} screen files (allow list baseline)\n",
            .{ tracked_total, tracked_files },
        );
    }
    try stdout.interface.flush();
    try stderr.interface.flush();
    return @intFromBool(failed);
}

fn expect_scan(path: []const u8, src: [:0]const u8, forbidden: u32, tracked: u32) !void {
    var discard_buffer: [256]u8 = undefined;
    var discard: std.Io.Writer.Discarding = .init(&discard_buffer);
    const result = try scan(path, src, &discard.writer);
    try std.testing.expectEqual(forbidden, result.forbidden);
    try std.testing.expectEqual(tracked, result.tracked);
}

test "layer lint: levi imports only std, builtin and its own files" {
    try expect_scan("ymui/levi/flex.zig",
        \\const std = @import("std");
        \\const builtin = @import("builtin");
        \\const style = @import("style.zig");
        \\const cache = @import("cache/measure.zig");
    , 0, 0);
    try expect_scan("ymui/levi/flex.zig",
        \\const a = @import("ymui");
        \\const b = @import("titan");
        \\const c = @import("sdl3");
        \\const d = @import("ymir_client");
        \\const e = @import("gui");
        \\const f = @import("ymir_app");
    , 6, 0);
}

test "layer lint: a relative path out of levi is forbidden" {
    try expect_scan("ymui/levi/flex.zig",
        \\const a = @import("../context.zig");
        \\const b = @import("../titan/root.zig");
        \\const c = @import("../../app/app.zig");
        \\const d = @import("../../../../server/x.zig");
    , 4, 0);
}

test "layer lint: core imports levi, never a layer above it or the platform" {
    try expect_scan("ymui/kit/menu.zig",
        \\const levi = @import("levi");
        \\const client = @import("ymir_client");
        \\const context = @import("../context.zig");
    , 0, 0);
    try expect_scan("ymui/kit/menu.zig",
        \\const a = @import("titan");
        \\const b = @import("ymir_app");
        \\const c = @import("gui");
        \\const d = @import("tui");
        \\const e = @import("../../app/components/root.zig");
        \\const f = @import("../titan/root.zig");
    , 6, 0);
}

test "layer lint: titan imports core and levi, never app or platform" {
    try expect_scan("ymui/titan/controls/button.zig",
        \\const ymui = @import("ymui");
        \\const levi = @import("levi");
        \\const base = @import("../base/root.zig");
    , 0, 0);
    try expect_scan("ymui/titan/controls/button.zig",
        \\const a = @import("gui");
        \\const b = @import("ymir_app");
        \\const c = @import("../../../app/components/root.zig");
        \\const d = @import("../../../app/app.zig");
    , 4, 0);
}

test "layer lint: app components import titan only" {
    try expect_scan("app/components/side_row.zig",
        \\const titan = @import("titan");
        \\const tokens = @import("tokens.zig");
    , 0, 0);
    try expect_scan("app/components/side_row.zig",
        \\const a = @import("ymui");
        \\const b = @import("levi");
        \\const c = @import("../app.zig");
        \\const d = @import("tui");
        \\const e = @import("../../ymui/context.zig");
    , 5, 0);
}

test "layer lint: screens track ymui and never import levi or the platform" {
    try expect_scan("app/pages/hub.zig",
        \\const titan = @import("titan");
        \\const components = @import("../components/root.zig");
        \\const state = @import("../state.zig");
    , 0, 0);
    try expect_scan("app/pages/hub.zig",
        \\const a = @import("ymui");
        \\const b = @import("../../ymui/context.zig");
        \\const c = @import("levi");
        \\const d = @import("gui");
    , 2, 2);
}

test "layer lint: comments, plain strings and other builtins are not imports" {
    try expect_scan("ymui/levi/flex.zig",
        \\// const a = @import("ymui");
        \\/// @import("titan")
        \\const b = "@import(\"ymui\")";
        \\const c = @embedFile("ymui");
        \\const e = .{"ymui"};
    , 0, 0);
}
test "layer lint: an import that is not one plain string literal fails in each layer" {
    const paths = [_][]const u8{
        "gui/main.zig",     "ymui/kit/menu.zig",           "ymui/levi/flex.zig",
        "ymui/titan/a.zig", "app/components/side_row.zig", "app/pages/hub.zig",
    };
    for (paths) |path| {
        try expect_scan(path,
            \\const a = @import(name);
            \\const b = @import(("ymui"));
            \\const c = @import("ym" ++ "ui");
            \\const d = @import("\x79mui");
            \\const e = @import(
            \\    \\ymui
            \\);
            \\const f = @import(if (x) "a.zig" else "b.zig");
            \\const g = @import;
        , 7, 0);
        try expect_scan(path,
            \\const std = @import("std",);
        , 0, 0);
    }
}

test "layer lint: a path out of the UI folder or an absolute path fails in each layer" {
    const paths = [_][]const u8{
        "gui/main.zig",         "ymui/kit/menu.zig", "ymui/titan/controls/a.zig",
        "app/components/a.zig", "app/pages/hub.zig",
    };
    for (paths) |path| {
        try expect_scan(path,
            \\const a = @import("../../../../ui/ymui/context.zig");
            \\const b = @import("../../../../server/x.zig");
            \\const c = @import("/ui/ymui/context.zig");
            \\const d = @import("..\\context.zig");
        , 4, 0);
    }
}

test "layer lint: platform modules and root belong to the platform" {
    try expect_scan("ymui/kit/menu.zig",
        \\const a = @import("sdl");
        \\const b = @import("vt");
        \\const c = @import("stb_truetype");
        \\const d = @import("fonts");
        \\const e = @import("gui_build_options");
        \\const f = @import("root");
    , 6, 0);
    try expect_scan("app/components/side_row.zig",
        \\const root = @import("root");
    , 1, 0);
    try expect_scan("app/pages/hub.zig",
        \\const sdl = @import("sdl");
    , 1, 0);
}

test "layer lint: the platform never imports levi or the app components" {
    try expect_scan("gui/main.zig",
        \\const sdl = @import("sdl");
        \\const ymui = @import("ymui");
        \\const titan = @import("titan");
        \\const app = @import("ymir_app");
        \\const root = @import("root");
    , 0, 0);
    try expect_scan("tui/root.zig",
        \\const a = @import("levi");
        \\const b = @import("../ymui/levi/root.zig");
        \\const c = @import("../app/components/root.zig");
    , 3, 0);
}

test "layer lint: a forbidden import names its file and line" {
    var buffer: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    const src =
        \\const std = @import("std");
        \\
        \\const ymui = @import("ymui");
    ;
    const result = try scan("ymui/levi/flex.zig", src, &out);
    try std.testing.expectEqual(1, result.forbidden);
    try std.testing.expectEqualStrings(
        "ui/ymui/levi/flex.zig:3: levi must not import \"ymui\" (core)\n",
        out.buffered(),
    );
}

test "layer lint: the allow list fails on a new file, a higher and a lower count" {
    var buffer: [256]u8 = undefined;
    var exact: std.Io.Writer = .fixed(&buffer);
    try std.testing.expect(!try check_budget("app/a.zig", 2, 2, &exact));
    try std.testing.expectEqual(0, exact.buffered().len);
    var new_file: std.Io.Writer = .fixed(&buffer);
    try std.testing.expect(try check_budget("app/new.zig", 1, 0, &new_file));
    try std.testing.expect(std.mem.find(u8, new_file.buffered(), "import titan") != null);
    var higher: std.Io.Writer = .fixed(&buffer);
    try std.testing.expect(try check_budget("app/a.zig", 3, 2, &higher));
    var lower: std.Io.Writer = .fixed(&buffer);
    try std.testing.expect(try check_budget("app/a.zig", 1, 2, &lower));
    try std.testing.expect(std.mem.find(u8, lower.buffered(), "lower the allow entry") != null);
}

test "layer lint: allow entries are screen files with a count" {
    for (ALLOW, 0..) |item, index| {
        try std.testing.expectEqual(Layer.screens, layer_of(item.path).?);
        try std.testing.expect(item.count > 0);
        for (ALLOW[0..index]) |before| {
            try std.testing.expect(!std.mem.eql(u8, before.path, item.path));
        }
    }
}

test "layer lint: paths classify by layer" {
    try std.testing.expectEqual(Layer.platform, layer_of("gui/main.zig").?);
    try std.testing.expectEqual(Layer.platform, layer_of("tui/root.zig").?);
    try std.testing.expectEqual(Layer.core, layer_of("ymui/context.zig").?);
    try std.testing.expectEqual(Layer.levi, layer_of("ymui/levi/root.zig").?);
    try std.testing.expectEqual(Layer.titan, layer_of("ymui/titan/base/root.zig").?);
    try std.testing.expectEqual(Layer.app_components, layer_of("app/components/root.zig").?);
    try std.testing.expectEqual(Layer.screens, layer_of("app/app.zig").?);
    try std.testing.expectEqual(null, layer_of("client/root.zig"));
    try std.testing.expectEqual(Layer.core, layer_of("ymui/levi_note.zig").?);
}
