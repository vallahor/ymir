//! GUI component credits from THIRD_PARTY.md, the font and icon notices under ui/gui,
//! and the palette notices under licenses/. The build installs the full notices separately.
const std = @import("std");
const builtin = @import("builtin");
const titan = @import("titan");
const Clipboard = titan.components.Clipboard;
const Collapsible = titan.components.Collapsible;
const EmptyState = titan.components.EmptyState;
const SectionHeader = titan.components.SectionHeader;
const SettingsRow = titan.components.SettingsRow;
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

/// The most grammars the About page keeps from the host.
pub const GRAMMARS_MAX = 128;
/// The bytes of their texts together.
pub const GRAMMAR_BYTES_MAX = 16384;

/// The host's grammars (`server_info.grammars`), copied: the handshake's memory does
/// not outlive the attach. Rows past a limit are dropped.
pub const Grammars = struct {
    const Span = struct { start: u16, len: u16 };
    const Row = struct {
        name: Span,
        version: Span,
        licence: Span,
        repo: Span,
        installed: bool,
    };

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
                .installed = row.installed,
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

    pub fn get(grammars: *const Grammars, index: u32) GrammarLicense {
        std.debug.assert(index < grammars.count);
        const row = grammars.rows[index];
        return .{
            .name = grammars.slice(row.name),
            .version = grammars.slice(row.version),
            .licence = grammars.slice(row.licence),
            .repo = grammars.slice(row.repo),
            .installed = row.installed,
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

/// Disclosure state for the About page. Both start collapsed so the page stays compact.
pub const State = struct {
    licenses_open: bool = false,
    grammars_open: bool = false,
};

const CreditGroup = struct {
    title: []const u8,
    summary: []const u8,
};

/// Grouped third-party component notices from THIRD_PARTY.md and licenses/.
const CREDIT_GROUPS = [_]CreditGroup{
    .{
        .title = "UI and rendering",
        .summary = "SDL3 (Zlib) · stb_truetype (MIT or public domain)",
    },
    .{
        .title = "Fonts",
        .summary = "Source Sans 3 (OFL-1.1) · Source Code Pro (OFL-1.1)",
    },
    .{
        .title = "Icons",
        .summary = "Lucide (ISC) · Feather (MIT) · Octicons (MIT) · JetBrains (Apache-2.0, MIT)",
    },
    .{
        .title = "Color palettes",
        .summary = "Catppuccin, Rosé Pine, Nord, Dracula, Kanagawa, Everforest, One Dark, " ++
            "Solarized, GitHub, Gruvbox (MIT) · Tokyo Night (Apache-2.0)",
    },
};

/// Shortens `path` under `home` to `~/...`, writing into `buf`.
pub fn home_short(buf: []u8, path: []const u8, home: []const u8) []const u8 {
    if (home.len > 0 and std.mem.startsWith(u8, path, home)) {
        const tail = path[home.len..];
        if (tail.len == 0 or tail[0] == '/') {
            return std.mem.print(buf, "~{s}", .{tail}) catch path;
        }
    }
    return path;
}

/// Concise version text shown under the Ymir row.
pub fn version_label(buf: []u8, info: AboutInfo) []const u8 {
    return switch (builtin.mode) {
        .debug => std.mem.print(buf, "{s} · debug", .{info.version}) catch info.version,
        .safe, .fast, .small => info.version,
    };
}

/// Compact build summary copied to the clipboard on demand.
pub fn copy_summary(buf: []u8, info: AboutInfo) []const u8 {
    const os_name = @tagName(builtin.os.tag);
    const arch_name = @tagName(builtin.cpu.arch);
    return switch (builtin.mode) {
        .debug => std.mem.print(buf, "Ymir {s} (debug, {s} {s})", .{
            info.version, os_name, arch_name,
        }) catch info.version,
        .safe, .fast, .small => std.mem.print(buf, "Ymir {s} ({s} {s})", .{
            info.version, os_name, arch_name,
        }) catch info.version,
    };
}

/// Draws the About page: version with Copy, data folder with Show in Finder, and collapsed
/// disclosures for third-party licenses and tree-sitter grammars.
/// Returns true when Show in Finder was clicked.
pub fn draw_full(
    ctx: *titan.Context,
    info: AboutInfo,
    host_grammars: *const Grammars,
    state: *State,
) titan.context.Error!bool {
    var reveal_clicked = false;
    try SectionHeader.new("About").tag("settings_page").show(ctx, @src());

    var version_buf: [64]u8 = undefined;
    const version_desc = version_label(&version_buf, info);
    var copy_buf: [128]u8 = undefined;
    const copy_text = copy_summary(&copy_buf, info);
    _ = try SettingsRow.new("Ymir")
        .tag("about_version")
        .description(version_desc)
        .begin(ctx, @src());
    _ = try Clipboard.draw(ctx, @src(), copy_text, .{
        .tag = "about_copy_version",
        .show_label = true,
        .label = "Copy",
        .copied_label = "Copied",
    });
    SettingsRow.end(ctx);

    var state_buf: [256]u8 = undefined;
    const state_shown = if (info.state_dir.len > 0)
        home_short(&state_buf, info.state_dir, info.home_dir)
    else
        "~/.ymir";
    _ = try SettingsRow.new("Data folder").description(state_shown).begin(ctx, @src());
    if (try titan.Button.wide(ctx, @src(), "Show in Finder", .{ .tag = "about_reveal_state" })) {
        reveal_clicked = true;
    }
    SettingsRow.end(ctx);

    if ((try Collapsible.new("Licenses", &state.licenses_open)
        .key(.{ .number = 0 })
        .tag("about_credits")
        .begin(ctx, @src())).open)
    {
        defer Collapsible.end(ctx);
        for (CREDIT_GROUPS, 0..) |group, at| {
            _ = try SettingsRow.new(group.title)
                .key(.{ .number = @intCast(at) })
                .description(group.summary)
                .begin(ctx, @src());
            SettingsRow.end(ctx);
        }
    }

    if ((try Collapsible.new("Grammars", &state.grammars_open)
        .key(.{ .number = 1 })
        .tag("about_grammars")
        .begin(ctx, @src())).open)
    {
        defer Collapsible.end(ctx);
        for ([_]bool{ true, false }, 0..) |installed, group_i| {
            const heading = if (installed) "Installed grammars" else "Built-in grammars";
            try SectionHeader.new(heading)
                .key(.{ .number = @intCast(group_i) })
                .show(ctx, @src());
            var count: u32 = 0;
            for (info.grammars, 0..) |g, gi| {
                if (g.installed != installed) continue;
                try grammar_row(ctx, @intCast(group_i * 1000 + gi), g);
                count += 1;
            }
            for (0..host_grammars.count) |gi| {
                const g = host_grammars.get(@intCast(gi));
                if (g.installed != installed) continue;
                try grammar_row(ctx, @intCast(0x4000 + group_i * 1000 + gi), g);
                count += 1;
            }
            if (count == 0) {
                _ = try EmptyState.new("None installed")
                    .key(.{ .number = group_i })
                    .variant(.compact)
                    .show(ctx, @src());
            }
        }
    }
    return reveal_clicked;
}

/// A grammar row: "name · version · licence" with the repository under it.
/// reference: src/gui/app_settings_nav.odin:521-527.
fn grammar_row(ctx: *titan.Context, key: u32, g: GrammarLicense) titan.context.Error!void {
    var row_buf: [192]u8 = undefined;
    const lic = if (g.licence.len > 0) g.licence else "?";
    const label = std.mem.print(&row_buf, "{s} · {s} · {s}", .{
        g.name, g.version, lic,
    }) catch g.name;
    _ = try SettingsRow.new(label).key(.{ .number = key }).description(g.repo).begin(ctx, @src());
    SettingsRow.end(ctx);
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

test "settings about: draw_full starts compact and expands licenses and grammars on demand" {
    const gpa = std.testing.allocator;
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1000, .height = 1400 }, 1));
    defer t.deinit();
    const ctx = try titan.Context.create(gpa, .{});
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
        state: State = .{},
        revealed: bool = false,
        pub fn run(h: *@This(), c: *titan.Context) titan.context.Error!void {
            const column = try titan.elements.open(c).begin_and_close(c, titan.elements.div()
                .at(@src()).flex_col().w(.grow).h(.grow));
            defer column.end(c);
            if (try draw_full(c, h.info, &.{}, &h.state)) h.revealed = true;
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
    const compact = t.recorded();
    try std.testing.expect(std.mem.find(u8, compact, "0.2.0") != null);
    try std.testing.expect(std.mem.find(u8, compact, "~/bin/ymir") == null);
    try std.testing.expect(std.mem.find(u8, compact, "Zig ") == null);
    try std.testing.expect(std.mem.find(u8, compact, "Data folder") != null);
    try std.testing.expect(std.mem.find(u8, compact, "~/.ymir") != null);
    try std.testing.expect(std.mem.find(u8, compact, "Show in Finder") != null);
    try std.testing.expect(std.mem.find(u8, compact, "Licenses") != null);
    try std.testing.expect(std.mem.find(u8, compact, "Grammars") != null);
    // Disclosures start collapsed.
    try std.testing.expect(std.mem.find(u8, compact, "UI and rendering") == null);
    try std.testing.expect(std.mem.find(u8, compact, "Installed grammars") == null);
    try std.testing.expect(std.mem.find(u8, compact, "zig · 1.1.2 · MIT") == null);

    h.state.licenses_open = true;
    h.state.grammars_open = true;
    _ = try t.settle(ctx, &h);
    const expanded = t.recorded();
    try std.testing.expect(std.mem.find(u8, expanded, "UI and rendering") != null);
    try std.testing.expect(std.mem.find(u8, expanded, "Color palettes") != null);
    try std.testing.expect(std.mem.find(u8, expanded, "Installed grammars") != null);
    try std.testing.expect(std.mem.find(u8, expanded, "None installed") != null);
    try std.testing.expect(std.mem.find(u8, expanded, "zig · 1.1.2 · MIT") != null);
}
