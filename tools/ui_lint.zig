//! Check Zig tokens, not substrings: comments, strings and whitespace are not calls.
const std = @import("std");
const owners = @import("owners");
const Allow = struct {
    path: []const u8,
    count: u32 = 0,
    raw_scale: u32 = 0,
    raw_fixed: u32 = 0,
};
const ALLOW: []const Allow = @import("ui_lint_allow.zon");
const Result = struct {
    old_calls: u32 = 0,
    raw_scale: u32 = 0,
    raw_fixed: u32 = 0,
    copied: ?owners.Look = null,
};

const Word = enum {
    other,
    period,
    paren,
    declaration,
    number,
    asterisk,
    equal,
    scale,
    fixed,
    pad_exact,
    ctx,
    open,
    close,
    ymui,
    titan,
    Overlay,
    styled_open,
    box_begin,
    box_end,
    row_begin,
    row_end,
    column_begin,
    column_end,
    scroll_list_begin,
    scroll_list_end,
    list_begin,
    list_end,
    scroll_area_begin,
    scroll_area_end,
    message_begin,
    message_end,
    bubble_begin,
    bubble_end,
    toolbar_begin,
    toolbar_end,
    sidebar_begin,
    sidebar_end,
    status_bar_begin,
    status_bar_end,
    title_bar_begin,
    title_bar_end,
    list_item,
    menu_item,
};

fn legacy(prev: [4]Word, current: Word) bool {
    if ((prev[2] == .ymui or prev[2] == .titan) and prev[3] == .period and current == .Overlay)
        return true;
    if (current != .paren or prev[2] == .declaration) return false;
    return switch (prev[3]) {
        .open, .close => prev[1] == .ctx and prev[2] == .period,
        .box_begin,
        .box_end,
        .row_begin,
        .row_end,
        .column_begin,
        .column_end,
        .styled_open,
        .scroll_list_begin,
        .scroll_list_end,
        .list_begin,
        .list_end,
        .scroll_area_begin,
        .scroll_area_end,
        .message_begin,
        .message_end,
        .bubble_begin,
        .bubble_end,
        .toolbar_begin,
        .toolbar_end,
        .sidebar_begin,
        .sidebar_end,
        .status_bar_begin,
        .status_bar_end,
        .title_bar_begin,
        .title_bar_end,
        .list_item,
        .menu_item,
        => true,
        else => false,
    };
}

fn is_raw_scale(prev: [4]Word, current: Word) bool {
    return prev[2] == .number and prev[3] == .asterisk and current == .scale;
}

fn is_raw_fixed(prev: [4]Word, current: Word) bool {
    return (prev[1] == .period and prev[2] == .fixed and
        prev[3] == .equal and current == .number) or
        (prev[2] == .period and prev[3] == .pad_exact and current == .paren);
}

fn scan(path: []const u8, src: [:0]const u8) Result {
    const app = std.mem.startsWith(u8, path, "app/");
    const app_screen = app and !std.mem.endsWith(u8, path, "_test.zig");
    const definitions = std.mem.eql(u8, path, "ymui/style.zig") or
        std.mem.eql(u8, path, "ymui/titan/controls/owners.zig");
    var prev: [4]Word = @splat(.other);
    var tokens = std.zig.Tokenizer.init(src);
    var result: Result = .{};
    while (true) {
        const token = tokens.next();
        const word: Word = switch (token.tag) {
            .eof => return result,
            .doc_comment, .container_doc_comment => continue,
            .period => .period,
            .l_paren => .paren,
            .keyword_fn => .declaration,
            .number_literal => .number,
            .asterisk => .asterisk,
            .equal => .equal,
            .identifier => blk: {
                var name = src[token.loc.start..token.loc.end];
                if (std.mem.startsWith(u8, name, "@\"")) name = name[2 .. name.len - 1];
                if (!definitions) if (std.meta.stringToEnum(owners.Look, name)) |look| {
                    if (!std.mem.eql(u8, path, owners.owner(look))) result.copied = look;
                };
                break :blk std.meta.stringToEnum(Word, name) orelse .other;
            },
            else => .other,
        };
        if (app and legacy(prev, word)) result.old_calls += 1;
        if (app_screen and is_raw_scale(prev, word)) result.raw_scale += 1;
        if (app_screen and is_raw_fixed(prev, word)) result.raw_fixed += 1;
        prev = .{ prev[1], prev[2], prev[3], word };
    }
}

const SOURCE_BYTES_MAX = 4 * 1024 * 1024;
const ENTRY_COUNT_MAX = 64 * 1024;

pub fn main(init: std.process.Init) u8 {
    return run(init) catch |err| {
        std.log.err("ui_lint: {t}", .{err});
        return 1;
    };
}

fn run(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedUiDirectory;
    var dir = try std.Io.Dir.cwd().openDir(init.io, args[1], .{ .iterate = true });
    defer dir.close(init.io);
    var walk = try dir.walk(init.gpa);
    defer walk.deinit(init.io);
    var seen: [ALLOW.len]bool = @splat(false);
    var failed = false;
    var buffer: [4096]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(init.io, &buffer);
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
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (entry.path.len > path_buf.len) return error.NameTooLong;
        const path = path_buf[0..entry.path.len];
        for (entry.path, path) |c, *out| out.* = if (c == std.fs.path.sep) '/' else c;
        const result = scan(path, src);
        const budget: Allow = for (ALLOW, &seen) |item, *found| {
            if (std.mem.eql(u8, path, item.path)) {
                found.* = true;
                break item;
            }
        } else .{ .path = path };
        if (try check_budget(path, result, budget, &stderr.interface)) failed = true;
    } else return error.TooManyEntries;
    for (seen, ALLOW) |found, item| {
        const empty = item.count == 0 and item.raw_scale == 0 and item.raw_fixed == 0;
        if (found and !empty) continue;
        try stderr.interface.print("ui/{s}: remove stale allow entry\n", .{item.path});
        failed = true;
    }
    try stderr.interface.flush();
    return @intFromBool(failed);
}

fn check_budget(
    path: []const u8,
    result: Result,
    budget: Allow,
    out: *std.Io.Writer,
) std.Io.Writer.Error!bool {
    var failed = false;
    if (result.copied) |look| {
        try out.print("ui/{s}: .{t} belongs to ui/{s}\n", .{
            path, look, owners.owner(look),
        });
        failed = true;
    }
    if (result.old_calls != budget.count) {
        try out.print("ui/{s}: {d} old calls, allow list has {d}\n", .{
            path, result.old_calls, budget.count,
        });
        failed = true;
    }
    if (try check_raw_count(
        path,
        "raw `* scale` sizes",
        result.raw_scale,
        budget.raw_scale,
        out,
    )) failed = true;
    if (try check_raw_count(
        path,
        "raw `.fixed` sizes",
        result.raw_fixed,
        budget.raw_fixed,
        out,
    )) failed = true;
    return failed;
}

fn check_raw_count(
    path: []const u8,
    label: []const u8,
    actual: u32,
    allowed: u32,
    out: *std.Io.Writer,
) std.Io.Writer.Error!bool {
    if (actual == allowed) return false;
    if (actual < allowed) {
        try out.print("ui/{s}: {d} {s}, allow list has {d}; lower the allow entry\n", .{
            path, actual, label, allowed,
        });
    } else {
        try out.print("ui/{s}: {d} {s}, allow list has {d}\n", .{
            path, actual, label, allowed,
        });
    }
    return true;
}

test "ui lint: a second widget cannot use the tab look" {
    const src = @embedFile("testdata/copied_tab.zig");
    try std.testing.expectEqual(owners.Look.tabs_item_look, scan("app/copied.zig", src).copied);
    try std.testing.expectEqual(null, scan(owners.owner(.tabs_item_look), src).copied);
}

test "ui lint: an old open in a new app file exceeds its budget" {
    const src = @embedFile("testdata/old_ui_call.zig");
    try std.testing.expectEqual(1, scan("app/new.zig", src).old_calls);
    try std.testing.expectEqual(0, scan("ymui/kit/new.zig", src).old_calls);
}

test "ui lint: raw .fixed = 14 * scale over its allowed count fails" {
    const src = @embedFile("testdata/raw_size.zig");
    const result = scan("app/new.zig", src);
    try std.testing.expectEqual(@as(u32, 1), result.raw_scale);
    try std.testing.expectEqual(@as(u32, 1), result.raw_fixed);
    const kit = scan("ymui/kit/new.zig", src);
    try std.testing.expectEqual(@as(u32, 0), kit.raw_scale);
    try std.testing.expectEqual(@as(u32, 0), kit.raw_fixed);
    const app_test = scan("app/new_test.zig", src);
    try std.testing.expectEqual(@as(u32, 0), app_test.raw_scale);
    try std.testing.expectEqual(@as(u32, 0), app_test.raw_fixed);

    var buf: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    const failed = try check_budget("app/new.zig", result, .{ .path = "app/new.zig" }, &out);
    try std.testing.expect(failed);
    try std.testing.expect(std.mem.find(u8, out.buffered(), "raw `* scale` sizes") != null);
    try std.testing.expect(std.mem.find(u8, out.buffered(), "raw `.fixed` sizes") != null);
}

test "ui lint: raw size counts accept exact match, reject lower count and ignore non-code" {
    const src = @embedFile("testdata/raw_size.zig");
    const result = scan("app/new.zig", src);
    var buf: [512]u8 = undefined;

    var exact_out: std.Io.Writer = .fixed(&buf);
    const exact_failed = try check_budget(
        "app/new.zig",
        result,
        .{ .path = "app/new.zig", .raw_scale = 1, .raw_fixed = 1 },
        &exact_out,
    );
    try std.testing.expect(!exact_failed);
    try std.testing.expectEqual(@as(usize, 0), exact_out.buffered().len);

    var lower_scale_out: std.Io.Writer = .fixed(&buf);
    const lower_scale_failed = try check_budget(
        "app/new.zig",
        .{ .raw_scale = 0, .raw_fixed = 1 },
        .{ .path = "app/new.zig", .raw_scale = 1, .raw_fixed = 1 },
        &lower_scale_out,
    );
    try std.testing.expect(lower_scale_failed);
    try std.testing.expect(
        std.mem.find(u8, lower_scale_out.buffered(), "lower the allow entry") != null,
    );

    var lower_fixed_out: std.Io.Writer = .fixed(&buf);
    const lower_fixed_failed = try check_budget(
        "app/new.zig",
        .{ .raw_scale = 1, .raw_fixed = 0 },
        .{ .path = "app/new.zig", .raw_scale = 1, .raw_fixed = 1 },
        &lower_fixed_out,
    );
    try std.testing.expect(lower_fixed_failed);
    try std.testing.expect(
        std.mem.find(u8, lower_fixed_out.buffered(), "lower the allow entry") != null,
    );

    const non_code =
        \\// .fixed = 14 * scale
        \\/// .fixed = 14 * scale
        \\const text = ".fixed = 14 * scale";
        \\const ok = .{ .fixed = width };
    ;
    const clean = scan("app/clean.zig", non_code);
    try std.testing.expectEqual(@as(u32, 0), clean.raw_scale);
    try std.testing.expectEqual(@as(u32, 0), clean.raw_fixed);
}

test "ui lint: pad_exact in app screens counts as raw size, kit and tests allow it" {
    const src =
        \\const box = div().pad_exact(3, 5, 7, 11);
        \\// .pad_exact(1, 2, 3, 4)
        \\const note = ".pad_exact(1, 2, 3, 4)";
    ;
    try std.testing.expectEqual(@as(u32, 1), scan("app/new.zig", src).raw_fixed);
    try std.testing.expectEqual(@as(u32, 0), scan("ymui/kit/new.zig", src).raw_fixed);
    try std.testing.expectEqual(@as(u32, 0), scan("app/new_test.zig", src).raw_fixed);
}
