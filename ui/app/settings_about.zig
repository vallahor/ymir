//! GUI component credits from THIRD_PARTY.md, the font and icon notices under ui/gui,
//! and the palette notices under licenses/. The build installs the full notices separately.
const std = @import("std");
const builtin = @import("builtin");
const ymui = @import("ymui");
const controls = @import("settings_controls.zig");
const wire = @import("ymir_client").wire;

/// The longest executable path that the About page keeps.
pub const EXE_BYTES_MAX = 512;

pub const GrammarLicense = struct {
    name: []const u8,
    version: []const u8,
    licence: []const u8,
    repo: []const u8,
    installed: bool,
};

/// The most built-in grammars the About page keeps from the host.
pub const GRAMMARS_MAX = 64;
/// The bytes of their texts together.
pub const GRAMMAR_BYTES_MAX = 8192;

/// The host's built-in grammars (`server_info.grammars`), copied: the handshake's memory does
/// not outlive the attach. Rows past a limit are dropped.
pub const Grammars = struct {
    const Span = struct { start: u16, len: u16 };
    const Row = struct { name: Span, version: Span, licence: Span, repo: Span };

    rows: [GRAMMARS_MAX]Row = undefined,
    count: u8 = 0,
    bytes: [GRAMMAR_BYTES_MAX]u8 = undefined,
    len: u16 = 0,

    pub fn set(grammars: *Grammars, from: []const wire.GrammarLicence) void {
        grammars.count = 0;
        grammars.len = 0;
        for (from) |row| {
            if (grammars.count == GRAMMARS_MAX) return;
            const all = row.name.len + row.version.len + row.licence.len + row.repo.len;
            if (all > GRAMMAR_BYTES_MAX - grammars.len) return;
            grammars.rows[grammars.count] = .{
                .name = grammars.keep(row.name),
                .version = grammars.keep(row.version),
                .licence = grammars.keep(row.licence),
                .repo = grammars.keep(row.repo),
            };
            grammars.count += 1;
        }
    }

    fn keep(grammars: *Grammars, text: []const u8) Span {
        const start = grammars.len;
        @memcpy(grammars.bytes[start..][0..text.len], text);
        grammars.len += @intCast(text.len);
        return .{ .start = start, .len = @intCast(text.len) };
    }

    fn slice(grammars: *const Grammars, span: Span) []const u8 {
        return grammars.bytes[span.start..][0..span.len];
    }

    /// The host sends only built-in grammars.
    pub fn get(grammars: *const Grammars, index: u32) GrammarLicense {
        std.debug.assert(index < grammars.count);
        const row = grammars.rows[index];
        return .{
            .name = grammars.slice(row.name),
            .version = grammars.slice(row.version),
            .licence = grammars.slice(row.licence),
            .repo = grammars.slice(row.repo),
            .installed = false,
        };
    }
};

pub const AboutInfo = struct {
    exe_path: []const u8 = "",
    version: []const u8 = @import("ymir_client").client.VERSION,
    state_dir: []const u8 = "",
    home_dir: []const u8 = "",
    grammars: []const GrammarLicense = &.{},
};

const CREDITS = [_][]const u8{
    "Clay: Zlib",
    "SDL3: Zlib",
    "stb_truetype: MIT or public domain",
    "Source Sans 3: OFL-1.1",
    "Source Code Pro: OFL-1.1",
    "Lucide icons: ISC",
    "Feather subset: MIT",
    "Octicons: MIT",
    "JetBrains icons: Apache-2.0 and MIT",
    "Catppuccin palette: MIT",
    "Rosé Pine palette: MIT",
    "Nord palette: MIT",
    "Dracula palette: MIT",
    "Kanagawa palette: MIT",
    "Everforest palette: MIT",
    "One Dark palette: MIT",
    "Solarized palette: MIT",
    "GitHub palette: MIT",
    "Tokyo Night palette: Apache-2.0",
    "Gruvbox palette: MIT",
};

/// Shortens `path` under `home` to `~/...`, writing into `buf`.
/// reference: src/gui/app_settings_nav.odin:531 (home_short).
pub fn home_short(buf: []u8, path: []const u8, home: []const u8) []const u8 {
    if (home.len > 0 and std.mem.startsWith(u8, path, home)) {
        const tail = path[home.len..];
        if (tail.len == 0 or tail[0] == '/') {
            return std.mem.print(buf, "~{s}", .{tail}) catch path;
        }
    }
    return path;
}

/// The description of the "ymir" row: path · version · build · compiler.
/// reference: src/gui/app_settings_nav.odin:508.
fn build_description(buf: []u8, info: AboutInfo) []const u8 {
    const build_mode = switch (builtin.mode) {
        .debug => "debug",
        .safe, .fast, .small => "release",
    };
    var exe_buf: [256]u8 = undefined;
    const exe_shown = if (info.exe_path.len > 0)
        home_short(&exe_buf, info.exe_path, info.home_dir)
    else
        "ymir";
    return std.mem.print(buf, "{s} · {s} · {s} · Zig {s}", .{
        exe_shown, info.version, build_mode, builtin.zig_version_string,
    }) catch info.version;
}

/// Draws the full About page: build details, state folder with Show in Finder, component
/// licenses, and installed / built-in grammar licenses. Returns true when Show in Finder clicked.
/// reference: src/gui/app_settings_nav.odin:504 (settings_about).
pub fn draw_full(ctx: *ymui.Context, info: AboutInfo) ymui.context.Error!bool {
    var reveal_clicked = false;
    try controls.section_header(ctx, @src(), "About", .{ .tag = "settings_page" });

    var build_buf: [384]u8 = undefined;
    const build_desc = build_description(&build_buf, info);
    _ = try controls.settings_row_begin(ctx, @src(), .{
        .title = "ymir",
        .description = build_desc,
    });
    controls.settings_row_end(ctx);

    var state_buf: [256]u8 = undefined;
    const state_shown = if (info.state_dir.len > 0)
        home_short(&state_buf, info.state_dir, info.home_dir)
    else
        "~/.ymir";
    _ = try controls.settings_row_begin(ctx, @src(), .{
        .title = "Settings and state",
        .description = state_shown,
    });
    if (try ymui.button(ctx, @src(), "Show in Finder", .{ .tag = "about_reveal_state" })) {
        reveal_clicked = true;
    }
    controls.settings_row_end(ctx);

    try controls.section_header(ctx, @src(), "Licenses", .{ .tag = "about_credits" });
    for (CREDITS, 0..) |credit, at| {
        _ = try controls.settings_row_begin(ctx, @src(), .{
            .key = .{ .number = @intCast(at) },
            .title = credit,
        });
        controls.settings_row_end(ctx);
    }

    for ([_]bool{ true, false }, 0..) |installed, group_i| {
        const heading = if (installed) "Installed grammars" else "Built-in grammars";
        try controls.section_header(ctx, @src(), heading, .{
            .key = .{ .number = @intCast(group_i) },
        });
        var count: u32 = 0;
        for (info.grammars, 0..) |g, gi| {
            if (g.installed != installed) continue;
            var row_buf: [192]u8 = undefined;
            const lic = if (g.licence.len > 0) g.licence else "?";
            const label = std.mem.print(&row_buf, "{s} · {s} · {s}", .{
                g.name, g.version, lic,
            }) catch g.name;
            _ = try controls.settings_row_begin(ctx, @src(), .{
                .key = .{ .number = @as(u32, @intCast(group_i * 1000 + gi)) },
                .title = label,
                .description = g.repo,
            });
            controls.settings_row_end(ctx);
            count += 1;
        }
        if (count == 0) {
            _ = try controls.settings_row_begin(ctx, @src(), .{
                .key = .{ .number = @as(u32, @intCast(0x8000 + group_i)) },
                .title = "None installed",
            });
            controls.settings_row_end(ctx);
        }
    }
    return reveal_clicked;
}

/// Draws the About page: the "ymir" row with this build's version, then the component licences.
/// `extent`: the height under the page header row; `exe_shown`: the executable path, already
/// shortened ("" shows "ymir").
pub fn draw(
    ctx: *ymui.Context,
    row_height: f32,
    extent: f32,
    opened: bool,
    exe_shown: []const u8,
    grammars: *const Grammars,
) ymui.context.Error!void {
    _ = try ymui.row_begin(ctx, @src(), .{
        .width = .grow,
        .height = .{ .fixed = row_height },
        .padding_x = .sm,
        .gap = .md,
        .align_y = .center,
    });
    _ = try ymui.label(ctx, @src(), "About", .{ .role = .bold, .tag = "settings_page" });
    _ = try ymui.label(ctx, @src(), "Component licenses", .{ .color = .muted });
    ymui.row_end(ctx);

    // The "ymir" row of the reference, drawn by the settings row (padding, gap, hairline),
    // with its own height from its content; the inset keeps it at the edge of the header.
    // reference: src/gui/app_settings_nav.odin:508.
    _ = try ymui.column_begin(ctx, @src(), .{ .width = .grow, .padding_x = .sm });
    var build_buf: [384]u8 = undefined;
    const row = try controls.settings_row_begin(ctx, @src(), .{
        .tag = "about_version",
        .title = "ymir",
        .description = build_description(&build_buf, .{ .exe_path = exe_shown }),
    });
    controls.settings_row_end(ctx);
    ymui.column_end(ctx);
    // The list takes the rest; the row's height comes from the last layout.
    const version_height = if (ctx.box_of(row.id)) |box| box.height else estimate: {
        ctx.refresh(@src());
        break :estimate 2 * row_height;
    };
    const room = @max(0, extent - version_height);
    const rows: u16 = @intFromFloat(@min(65535, @max(1, @floor(room / row_height))));

    const count = item_count(grammars);
    const list = try ymui.scroll.scroll_list_begin(ctx, @src(), count, .{
        .tag = "about_credits",
        .rows = rows,
        .reveal = 0,
        .force_reveal = opened,
        .row_height = row_height,
    });
    defer ymui.scroll.scroll_list_end(ctx);
    for (list.first..list.end) |at| {
        _ = try ymui.row_begin(ctx, @src(), .{
            .key = .{ .number = @intCast(at) },
            .width = .grow,
            .height = .{ .fixed = row_height },
            .padding_x = .sm,
            .align_y = .center,
        });
        var title_buf: [192]u8 = undefined;
        switch (item_at(grammars, @intCast(at))) {
            .credit => |credit| _ = try ymui.label(ctx, @src(), credit, .{ .wrap = .none }),
            .heading => |heading| _ = try ymui.label(ctx, @src(), heading, .{
                .role = .bold,
                .wrap = .none,
            }),
            .none => _ = try ymui.label(ctx, @src(), "None installed", .{ .wrap = .none }),
            .title => |g| {
                const licence = if (g.licence.len > 0) g.licence else "?";
                const title = std.mem.print(&title_buf, "{s} · {s} · {s}", .{
                    g.name, g.version, licence,
                }) catch g.name;
                _ = try ymui.label(ctx, @src(), title, .{ .wrap = .none });
            },
            .repo => |repo| _ = try ymui.label(ctx, @src(), repo, .{
                .color = .muted,
                .wrap = .none,
            }),
        }
        ymui.row_end(ctx);
    }
}

/// A row of the About list: the component licences, then each grammar group (installed, then
/// built in) with its heading, and per grammar its title line and the repository under it.
/// reference: src/gui/app_settings_nav.odin:521-527.
const Item = union(enum) {
    credit: []const u8,
    heading: []const u8,
    none,
    title: GrammarLicense,
    repo: []const u8,
};

const GROUPS = [_]bool{ true, false };
const CREDITS_COUNT: u32 = CREDITS.len;

fn group_count(grammars: *const Grammars, installed: bool) u32 {
    var count: u32 = 0;
    for (0..grammars.count) |index| {
        if (grammars.get(@intCast(index)).installed == installed) count += 1;
    }
    return count;
}

fn item_count(grammars: *const Grammars) u32 {
    var count: u32 = CREDITS_COUNT;
    for (GROUPS) |installed| count += 1 + @max(1, 2 * group_count(grammars, installed));
    return count;
}

fn item_at(grammars: *const Grammars, index: u32) Item {
    if (index < CREDITS_COUNT) return .{ .credit = CREDITS[index] };
    var at: u32 = index - CREDITS_COUNT;
    for (GROUPS) |installed| {
        if (at == 0) return .{
            .heading = if (installed) "Installed grammars" else "Built-in grammars",
        };
        at -= 1;
        const rows = group_count(grammars, installed);
        if (rows == 0) {
            if (at == 0) return .none;
            at -= 1;
            continue;
        }
        if (at < 2 * rows) {
            var seen: u32 = 0;
            for (0..grammars.count) |row| {
                const grammar = grammars.get(@intCast(row));
                if (grammar.installed != installed) continue;
                if (seen == at / 2) {
                    return if (at % 2 == 0) .{ .title = grammar } else .{ .repo = grammar.repo };
                }
                seen += 1;
            }
            unreachable;
        }
        at -= 2 * rows;
    }
    unreachable;
}

// reference: src/gui/app_settings_nav.odin:531
test "settings about: home_short shortens paths under home directory" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "~/.ymir/state",
        home_short(&buf, "/Users/alice/.ymir/state", "/Users/alice"),
    );
    try std.testing.expectEqualStrings(
        "/Users/alice2/.ymir",
        home_short(&buf, "/Users/alice2/.ymir", "/Users/alice"),
    );
    try std.testing.expectEqualStrings(
        "/opt/ymir",
        home_short(&buf, "/opt/ymir", "/Users/alice"),
    );
}

// reference: src/gui/app_settings_nav.odin:504
test "settings about: draw_full renders build details, state reveal, and grammar licenses" {
    const gpa = std.testing.allocator;
    var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 1000, .height = 1400 }, 1));
    defer t.deinit();
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    const grammars = [_]GrammarLicense{
        .{
            .name = "zig",
            .version = "1.1.2",
            .licence = "MIT",
            .repo = "https://github.com/tree-sitter-grammars/tree-sitter-zig",
            .installed = false,
        },
    };
    const Harness = struct {
        info: AboutInfo,
        revealed: bool = false,
        pub fn run(h: *@This(), c: *ymui.Context) ymui.context.Error!void {
            _ = try ymui.column_begin(c, @src(), .{ .width = .grow, .height = .grow });
            defer ymui.column_end(c);
            if (try draw_full(c, h.info)) h.revealed = true;
        }
    };
    var h: Harness = .{ .info = .{
        .exe_path = "/Users/alice/bin/ymir",
        .version = "0.2.0",
        .state_dir = "/Users/alice/.ymir",
        .home_dir = "/Users/alice",
        .grammars = &grammars,
    } };
    _ = try t.settle(ctx, &h);
    const rec = t.recorded();
    try std.testing.expect(std.mem.find(u8, rec, "~/bin/ymir · 0.2.0") != null);
    try std.testing.expect(std.mem.find(u8, rec, "~/.ymir") != null);
    try std.testing.expect(std.mem.find(u8, rec, "Show in Finder") != null);
    try std.testing.expect(std.mem.find(u8, rec, "Installed grammars") != null);
    try std.testing.expect(std.mem.find(u8, rec, "None installed") != null);
    try std.testing.expect(std.mem.find(u8, rec, "zig · 1.1.2 · MIT") != null);
}
