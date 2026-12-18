//! The General page's fff library controls. The host owns the installed release and the jobs.
const std = @import("std");
const titan = @import("titan");
const controls = @import("settings_controls.zig");
const SettingsRow = titan.components.SettingsRow;

const KEY = 0x102;
const VERSION_BYTES_MAX = 64;
const POLL_MS = 250;
const NOTE = "Version {s}, {s}. An update is checked before it is used " ++
    "(checksum, then a test search); Use previous goes back. A change applies to " ++
    "sessions started from now on";

pub const Command = enum { status, check, install, previous };
const Notice = enum {
    check_failed,
    none_found,
    checked,
    bad_release,
    download_failed,
    checksum_download_failed,
    checksum_mismatch,
    write_failed,
    test_failed,
    no_previous,
    changed,
};

pub const Reply = struct {
    local: ?struct { version: []const u8, installed: bool, loads: bool } = null,
    busy: bool = false,
    latest: ?[]const u8 = null,
    nightly: bool = false,
    notice: ?Notice = null,
};

const Version = struct {
    bytes: [VERSION_BYTES_MAX]u8 = undefined,
    len: u8 = 0,

    fn set(version: *Version, value: []const u8) void {
        version.len = if (value.len <= VERSION_BYTES_MAX) @intCast(value.len) else 0;
        @memcpy(version.bytes[0..version.len], value[0..version.len]);
    }

    fn text(version: *const Version) []const u8 {
        return version.bytes[0..version.len];
    }
};

pub const State = struct {
    version: Version = .{},
    latest: Version = .{},
    installed: bool = false,
    loads: bool = false,
    nightly: bool = false,
    busy: bool = false,
    unavailable: bool = false,
    notice: ?Notice = null,
    wanted: ?Command = null,
    poll_at_ms: u64 = 0,

    pub fn take_command(state: *State) ?Command {
        const command = state.wanted;
        state.wanted = null;
        return command;
    }

    pub fn accept(state: *State, reply: ?Reply) void {
        state.wanted = null;
        const result = reply orelse {
            state.unavailable = true;
            state.busy = false;
            return;
        };
        state.busy = result.busy;
        if (state.busy) return;
        if (result.local) |local| {
            state.version.set(local.version);
            state.installed = local.installed;
            state.loads = local.loads;
        }
        state.unavailable = state.version.len == 0;
        state.latest.set(result.latest orelse "");
        state.nightly = result.nightly;
        state.notice = result.notice;
    }

    pub fn draw(state: *State, ctx: *titan.Context) titan.context.Error!void {
        if (state.busy) {
            if (ctx.now_ms >= state.poll_at_ms) {
                state.wanted = .status;
                state.poll_at_ms = ctx.now_ms +| POLL_MS;
            }
            ctx.wake_at(state.poll_at_ms, @src());
        } else if (state.version.len == 0 and !state.unavailable and state.wanted == null) {
            state.wanted = .status;
            ctx.refresh(@src());
        }
        const source = if (!state.loads) "not found: searches fall back" else if (state.installed)
            "installed from GitHub"
        else
            "shipped with ymir";
        var note: [320]u8 = undefined;
        const description = if (state.version.len > 0)
            std.mem.print(&note, NOTE, .{ state.version.text(), source }) catch unreachable
        else if (state.unavailable)
            "This server does not report its fff library."
        else
            "Reading the server's fff version…";
        {
            _ = try SettingsRow.new("fff library")
                .key(.{ .number = KEY })
                .tag("settings_row")
                .description(description)
                .begin(ctx, @src());
            defer SettingsRow.end(ctx);
            if (state.version.len > 0) try state.buttons(ctx);
        }
        try state.notes(ctx);
    }

    fn buttons(state: *State, ctx: *titan.Context) titan.context.Error!void {
        const newer = state.latest.len > 0 and
            !std.mem.eql(u8, state.latest.text(), state.version.text());
        const offer_install = newer and state.notice != .check_failed;
        var install_label: ["Install ".len + VERSION_BYTES_MAX]u8 = undefined;
        const text = if (offer_install)
            std.mem.print(&install_label, "Install {s}", .{state.latest.text()}) catch unreachable
        else if (state.busy) "Checking…" else "Check for updates";
        const clicked = try titan.Button.wide(ctx, @src(), text, .{
            .tag = if (offer_install) "fff_install" else "fff_check",
            .disabled = state.busy or state.unavailable,
        });
        if (clicked) state.request(ctx, if (offer_install) .install else .check);
        if (state.installed and try titan.Button.wide(ctx, @src(), "Use previous", .{
            .tag = "fff_previous",
            .disabled = state.busy or state.unavailable,
        })) state.request(ctx, .previous);
    }

    fn request(state: *State, ctx: *titan.Context, command: Command) void {
        state.wanted = command;
        state.poll_at_ms = ctx.now_ms +| POLL_MS;
        ctx.refresh(@src());
    }

    fn notes(state: *const State, ctx: *titan.Context) titan.context.Error!void {
        if (state.nightly and state.latest.len > 0 and
            !std.mem.eql(u8, state.latest.text(), state.version.text()))
        {
            _ = try titan.label(ctx, @src(), "fff publishes only nightly builds now", .{
                .color = .warning,
            });
        }
        const notice = state.notice orelse return;
        var buffer: [VERSION_BYTES_MAX + 64]u8 = undefined;
        const text = switch (notice) {
            .checked => if (std.mem.eql(u8, state.latest.text(), state.version.text()))
                "Up to date"
            else
                std.mem.print(&buffer, "fff {s} is available", .{
                    state.latest.text(),
                }) catch unreachable,
            .check_failed => "Could not reach GitHub",
            .none_found => "No release has a library for this machine",
            .bad_release => "bad release",
            .download_failed => "download failed",
            .checksum_download_failed => "checksum download failed",
            .checksum_mismatch => "checksum mismatch",
            .write_failed => "Could not save the fff update",
            .test_failed => "the new library failed its test: kept the current one",
            .no_previous => "No version before this one",
            .changed => std.mem.print(&buffer, "Now fff {s} (sessions started from now on)", .{
                state.version.text(),
            }) catch unreachable,
        };
        _ = try titan.label(ctx, @src(), text, .{
            .color = if (notice == .checked or notice == .changed) .success else .danger,
        });
    }
};
