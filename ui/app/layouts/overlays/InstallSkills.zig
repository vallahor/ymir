//! Settings -> Skills -> "Install skills": installed sources, groups, update checks, and job
//! progress UI (reference: src/gui/app_skills.odin).
//! Disk and git work runs in ui/gui/skills_job.zig.
const InstallSkills = @This();
const std = @import("std");
const titan = @import("titan");
const controls = @import("../../pages/settings/settings_controls.zig");
const PageColumn = titan.components.PageColumn;
const SectionHeader = titan.components.SectionHeader;
const SettingsRow = titan.components.SettingsRow;
const elements = titan.elements;
const div = elements.div;

const Allocator = std.mem.Allocator;
const Error = titan.context.Error || Allocator.Error;

pub const PATH_BYTES_MAX = 4096;
const NAME_BYTES_MAX = 256;

/// Background job kind (reference: src/gui/app_skills_job.odin:21).
pub const JobKind = enum(u8) { add, check, update };

/// Per-skill or job-wide progress event kind (reference: src/gui/app_skills_job.odin:23).
pub const EvKind = enum(u8) { working, ok, failed, update_yes, update_no };

/// An installed skill source record mirrored into the UI for display.
pub const Source = struct {
    name: []u8,
    url: []u8,
    path: []u8,
    branch: []u8,
    commit: []u8,
    from: []u8,
    group: bool = false,
    off: [][]u8 = &.{},
    disabled: bool = false,
    subs: [][]u8 = &.{},

    pub fn deinit(src: *Source, gpa: Allocator) void {
        gpa.free(src.name);
        gpa.free(src.url);
        gpa.free(src.path);
        gpa.free(src.branch);
        gpa.free(src.commit);
        gpa.free(src.from);
        for (src.off) |x| gpa.free(x);
        gpa.free(src.off);
        for (src.subs) |x| gpa.free(x);
        gpa.free(src.subs);
        src.* = undefined;
    }

    pub fn is_sub_off(src: *const Source, sub: []const u8) bool {
        for (src.off) |x| {
            if (std.mem.eql(u8, x, sub)) return true;
        }
        return false;
    }
};

/// Last status report for one skill (reference: src/gui/app_skills.odin:31).
pub const SkillState = struct {
    text: []u8,
    kind: EvKind,
};

/// One progress event emitted by the background skill job.
pub const Event = struct {
    name: []u8,
    text: []u8,
    kind: EvKind,

    pub fn deinit(ev: *Event, gpa: Allocator) void {
        gpa.free(ev.name);
        gpa.free(ev.text);
        ev.* = undefined;
    }
};

pub const ToggleRequest = struct {
    group: []const u8,
    sub: []const u8,
    on: bool,
};

/// Action requested by the UI for the GUI controller to execute after the frame.
pub const Request = union(enum) {
    reload,
    add: []const u8,
    check,
    update_one: []const u8,
    update_all,
    cancel,
    remove: []const u8,
    toggle: ToggleRequest,
};

const PendingKind = enum(u8) {
    none,
    reload,
    add,
    check,
    update_one,
    update_all,
    cancel,
    remove,
    toggle,
};

available: bool = false,
loaded: bool = false,
running: bool = false,
bytes: [PATH_BYTES_MAX]u8 = undefined,
len: u32 = 0,
field: titan.Id = .none,
srcs: std.ArrayList(Source) = .empty,
open_group: ?[]u8 = null,
states: std.array_hash_map.String(SkillState) = .empty,
msg: ?[]u8 = null,
msg_err: bool = false,
pending_kind: PendingKind = .none,
pending_a_bytes: [PATH_BYTES_MAX]u8 = undefined,
pending_a_len: u32 = 0,
pending_b_bytes: [NAME_BYTES_MAX]u8 = undefined,
pending_b_len: u16 = 0,
pending_on: bool = false,

/// Releases all owned source lists, states, and message strings
/// (reference: src/gui/app_skills.odin:76).
pub fn deinit(install: *InstallSkills, gpa: Allocator) void {
    install.free_srcs(gpa);
    var it = install.states.iterator();
    while (it.next()) |entry| {
        gpa.free(entry.key_ptr.*);
        gpa.free(entry.value_ptr.text);
    }
    install.states.deinit(gpa);
    if (install.msg) |m| gpa.free(m);
    if (install.open_group) |g| gpa.free(g);
    install.* = .{};
}

/// Frees installed source and group member lists (reference: src/gui/app_skills.odin:55).
pub fn free_srcs(install: *InstallSkills, gpa: Allocator) void {
    for (install.srcs.items) |*src| src.deinit(gpa);
    install.srcs.deinit(gpa);
    install.srcs = .empty;
}

/// Replaces the displayed source list with `srcs` (takes ownership of `srcs`).
pub fn replace_srcs(install: *InstallSkills, gpa: Allocator, srcs: std.ArrayList(Source)) void {
    install.free_srcs(gpa);
    install.srcs = srcs;
    install.loaded = true;
}

/// Records a job-wide (`name == ""`) or per-skill status message
/// (reference: src/gui/app_skills.odin:92).
pub fn say(
    install: *InstallSkills,
    gpa: Allocator,
    name: []const u8,
    kind: EvKind,
    text: []const u8,
) Allocator.Error!void {
    if (name.len == 0) {
        const duped: ?[]u8 = if (text.len > 0) try gpa.dupe(u8, text) else null;
        if (install.msg) |old| gpa.free(old);
        install.msg = duped;
        install.msg_err = kind == .failed;
        return;
    }
    if (install.states.getPtr(name)) |st| {
        const duped = try gpa.dupe(u8, text);
        gpa.free(st.text);
        st.* = .{ .text = duped, .kind = kind };
        return;
    }
    const key = try gpa.dupe(u8, name);
    errdefer gpa.free(key);
    const val = try gpa.dupe(u8, text);
    errdefer gpa.free(val);
    try install.states.put(gpa, key, .{ .text = val, .kind = kind });
}

/// Removes a skill's cached status entry (used after Remove).
pub fn clear_state(install: *InstallSkills, gpa: Allocator, name: []const u8) void {
    if (install.states.fetchSwapRemove(name)) |kv| {
        gpa.free(kv.key);
        gpa.free(kv.value.text);
    }
}

/// Applies one event emitted by a running job (reference: src/gui/app_skills.odin:116).
pub fn apply_event(
    install: *InstallSkills,
    gpa: Allocator,
    job_kind: JobKind,
    ev: *const Event,
) Allocator.Error!void {
    try install.say(gpa, ev.name, ev.kind, ev.text);
    if (ev.kind == .ok and ev.name.len > 0 and job_kind == .add) {
        install.len = 0;
    }
}

/// Finalizes UI state when a background job ends (reference: src/gui/app_skills.odin:128).
pub fn finish_job(install: *InstallSkills, gpa: Allocator) Allocator.Error!void {
    install.running = false;
    if (install.msg != null and !install.msg_err) {
        try install.say(gpa, "", .ok, "");
    }
    var it = install.states.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.kind == .working) {
            const duped = try gpa.dupe(u8, "git failed.");
            gpa.free(entry.value_ptr.text);
            entry.value_ptr.* = .{ .text = duped, .kind = .failed };
        }
    }
}

/// Returns the pending UI request once, resetting it to `.none`.
pub fn take_request(install: *InstallSkills) ?Request {
    const kind = install.pending_kind;
    if (kind == .none) return null;
    install.pending_kind = .none;
    return switch (kind) {
        .none => null,
        .reload => .reload,
        .add => .{ .add = install.pending_a_bytes[0..install.pending_a_len] },
        .check => .check,
        .update_one => .{ .update_one = install.pending_a_bytes[0..install.pending_a_len] },
        .update_all => .update_all,
        .cancel => .cancel,
        .remove => .{ .remove = install.pending_a_bytes[0..install.pending_a_len] },
        .toggle => .{ .toggle = .{
            .group = install.pending_a_bytes[0..install.pending_a_len],
            .sub = install.pending_b_bytes[0..install.pending_b_len],
            .on = install.pending_on,
        } },
    };
}

/// Backwards-compatible synchronous local-install hook used by `skill_install.perform`.
pub fn request(install: *const InstallSkills) ?[]const u8 {
    if (install.pending_kind != .add) return null;
    const arg = install.pending_a_bytes[0..install.pending_a_len];
    if (!std.fs.path.isAbsolute(arg)) return null;
    return arg;
}

/// Backwards-compatible completion hook for `skill_install.perform`.
pub fn finish(
    install: *InstallSkills,
    gpa: Allocator,
    result: enum { added, failed },
) Allocator.Error!void {
    install.pending_kind = .none;
    install.running = false;
    switch (result) {
        .added => {
            install.len = 0;
            try install.say(gpa, "", .ok, "Added");
            install.loaded = false;
        },
        .failed => {
            try install.say(gpa, "", .failed, "Could not add the skill folder");
        },
    }
}

/// Collects skill names that currently have `.update_yes` status.
pub fn updatable_names(
    install: *const InstallSkills,
    out: *std.ArrayList([]const u8),
    gpa: Allocator,
) Allocator.Error!void {
    for (install.srcs.items) |*src| {
        if (install.states.get(src.name)) |st| {
            if (st.kind == .update_yes) try out.append(gpa, src.name);
        }
    }
}

fn queue_arg(install: *InstallSkills, kind: PendingKind, arg: []const u8) void {
    const n = @min(arg.len, PATH_BYTES_MAX);
    @memcpy(install.pending_a_bytes[0..n], arg[0..n]);
    install.pending_a_len = @intCast(n);
    install.pending_kind = kind;
}

fn queue_toggle(install: *InstallSkills, group: []const u8, sub: []const u8, on: bool) void {
    const gn = @min(group.len, PATH_BYTES_MAX);
    const sn = @min(sub.len, NAME_BYTES_MAX);
    @memcpy(install.pending_a_bytes[0..gn], group[0..gn]);
    install.pending_a_len = @intCast(gn);
    @memcpy(install.pending_b_bytes[0..sn], sub[0..sn]);
    install.pending_b_len = @intCast(sn);
    install.pending_on = on;
    install.pending_kind = .toggle;
}

/// Draws Settings -> Skills -> "Install skills" (reference: src/gui/app_skills.odin:204).
pub fn draw(install: *InstallSkills, gpa: Allocator, ctx: *titan.Context) Error!void {
    std.debug.assert(install.available);
    if (!install.loaded and !install.running and install.pending_kind == .none) {
        install.pending_kind = .reload;
    }
    try SectionHeader.new("Install skills").tag("sec_sk_src").show(ctx, @src());
    try controls.note(
        ctx,
        @src(),
        "Copy skills into ~/.ymir/skills from a git repository or a folder on this computer. " ++
            "Skills added from a git link can be checked for updates.",
        .{},
    );
    const idle = !install.running;
    {
        _ = try SettingsRow.new("Add a skill")
            .description("A git link (a repository, or a folder in it) or a path to a folder. " ++
                "Every skill folder found is added.")
            .control_below(true)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        const row = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).w(.grow)
            .gap(.sm).items_center());
        defer row.end(ctx);
        var buffer: titan.TextField.TextBuffer = .{ .bytes = &install.bytes, .len = install.len };
        const input = try titan.TextField.new(.none).value(&buffer)
            .tag("skill_install_path")
            .label("Skill folder path or git link")
            .placeholder("https://github.com/owner/repo, or /path/to/folder")
            .enter(.submit)
            .height(.{ .fixed = ctx.metrics.control_height(.medium) })
            .disabled(!idle)
            .show(ctx, @src());
        install.len = buffer.len;
        install.field = input.id;
        const source = std.mem.trim(u8, buffer.text(), " \t\r\n");
        if (idle) {
            const enabled = source.len > 0;
            const click = try titan.Button.wide(ctx, @src(), "Add", .{
                .tag = "skill_install_add",
                .disabled = !enabled,
            });
            if (enabled and (click or input.submitted)) {
                try install.say(gpa, "", .ok, "");
                install.queue_arg(.add, source);
                ctx.refresh(@src());
            }
        } else {
            if (try titan.Button.wide(ctx, @src(), "Cancel", .{ .tag = "skill_install_cancel" })) {
                install.pending_kind = .cancel;
                ctx.refresh(@src());
            }
        }
    }
    if (install.msg) |message| {
        if (message.len > 0) {
            try controls.note(ctx, @src(), message, .{
                .tag = "skill_job_msg",
                .color = if (install.msg_err) .danger else .muted,
            });
        }
    }
    if (install.srcs.items.len == 0) {
        try controls.note(ctx, @src(), "No skills added from here yet.", .{
            .tag = "skill_sources_empty",
            .color = .faint_text,
        });
    }

    var updatable: usize = 0;
    var has_git = false;
    var toggle_open_idx: ?usize = null;
    var close_open = false;

    for (install.srcs.items, 0..) |*src, idx| {
        if (src.url.len > 0) has_git = true;
        var from_buf: [512]u8 = undefined;
        const from_text: []const u8 = if (src.url.len == 0)
            std.mem.print(&from_buf, "Copied from {s}", .{src.from}) catch src.from
        else if (src.path.len == 0)
            src.url
        else
            std.mem.print(&from_buf, "{s}/{s}", .{ src.url, src.path }) catch src.url;

        const st = install.states.get(src.name);
        {
            _ = try SettingsRow.new(src.name)
                .key(.{ .number = @intCast(idx) })
                .description(from_text)
                .begin(ctx, @src());
            defer SettingsRow.end(ctx);

            if (st) |info| {
                const status_text: []const u8 = switch (info.kind) {
                    .update_yes => "Update available",
                    .update_no => "Up to date",
                    else => info.text,
                };
                const status_color: titan.command.ColorToken = switch (info.kind) {
                    .failed => .danger,
                    .update_yes => .warning,
                    else => .muted,
                };
                if (status_text.len > 0) {
                    _ = try titan.label(ctx, @src(), status_text, .{
                        .key = .{ .number = @intCast(idx) },
                        .role = .small,
                        .color = status_color,
                        .wrap = .none,
                    });
                }
            }

            if (idle) {
                if (st != null and st.?.kind == .update_yes) {
                    updatable += 1;
                    if (try titan.Button.wide(ctx, @src(), "Update", .{
                        .key = .{ .number = @intCast(idx) },
                        .tag = "skill_update",
                    })) {
                        install.queue_arg(.update_one, src.name);
                        ctx.refresh(@src());
                    }
                }
                if (try titan.Button.wide(ctx, @src(), "Remove", .{
                    .key = .{ .number = @intCast(idx) },
                    .tag = "skill_remove",
                })) {
                    install.queue_arg(.remove, src.name);
                    ctx.refresh(@src());
                }
            }

            if (src.group) {
                const shown = if (install.open_group) |g| std.mem.eql(u8, g, src.name) else false;
                var grp_buf: [32]u8 = undefined;
                const grp_label: []const u8 = if (shown)
                    "Hide"
                else
                    std.mem.print(&grp_buf, "{d} skills", .{src.subs.len}) catch "skills";
                if (try titan.Button.wide(ctx, @src(), grp_label, .{
                    .key = .{ .number = @intCast(idx) },
                    .tag = "skill_group_show",
                })) {
                    if (shown) close_open = true else toggle_open_idx = idx;
                }
                if (idle) {
                    var on = !src.disabled;
                    if (try titan.Toggle.draw(ctx, @src(), "", &on, .{
                        .key = .{ .number = @intCast(idx) },
                        .tag = "skill_group_on",
                    })) {
                        install.queue_toggle(src.name, "", on);
                        ctx.refresh(@src());
                    }
                }
            }
        }

        const is_open = src.group and
            if (install.open_group) |g| std.mem.eql(u8, g, src.name) else false;
        if (is_open) {
            for (src.subs, 0..) |sub, sub_idx| {
                var sub_key_buf: [NAME_BYTES_MAX]u8 = undefined;
                const sub_key = std.mem.print(
                    &sub_key_buf,
                    "{s}/{s}",
                    .{ src.name, sub },
                ) catch sub;
                _ = try SettingsRow.new(sub)
                    .key(.{ .text = sub_key })
                    .child(true)
                    .begin(ctx, @src());
                defer SettingsRow.end(ctx);
                if (idle) {
                    var sub_on = !src.is_sub_off(sub);
                    if (try titan.Toggle.draw(ctx, @src(), "", &sub_on, .{
                        .key = .{ .number = @intCast(idx * 1024 + sub_idx) },
                        .tag = "skill_sub_on",
                    })) {
                        install.queue_toggle(src.name, sub, sub_on);
                        ctx.refresh(@src());
                    }
                }
            }
        }
    }

    if (close_open) {
        if (install.open_group) |g| gpa.free(g);
        install.open_group = null;
        ctx.refresh(@src());
    } else if (toggle_open_idx) |idx| {
        const duped = try gpa.dupe(u8, install.srcs.items[idx].name);
        if (install.open_group) |g| gpa.free(g);
        install.open_group = duped;
        ctx.refresh(@src());
    }

    if (has_git and idle) {
        const row = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).w(.grow)
            .pt(.sm).gap(.sm).items_center());
        defer row.end(ctx);
        if (try titan.Button.wide(ctx, @src(), "Check for updates", .{
            .tag = "skill_check_all",
        })) {
            try install.say(gpa, "", .ok, "");
            install.pending_kind = .check;
            ctx.refresh(@src());
        }
        if (updatable > 1) {
            if (try titan.Button.wide(ctx, @src(), "Update all", .{
                .tag = "skill_update_all",
            })) {
                try install.say(gpa, "", .ok, "");
                install.pending_kind = .update_all;
                ctx.refresh(@src());
            }
        }
    }
}

// reference: src/gui/app_skills.odin:92, :139, :147, :154, :204
test "install skills: job events, updatable list, and UI requests work without leaks" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var ui: InstallSkills = .{ .available = true };
    defer ui.deinit(gpa);

    try ui.say(gpa, "alpha", .working, "Checking alpha…");
    try ui.say(gpa, "alpha", .update_no, "Up to date");
    try ui.say(gpa, "beta", .update_yes, "Update available");
    try ui.say(gpa, "gamma", .update_yes, "Update available");

    // Populate two Git sources so updatable_names, Check for updates, and Update all work.
    var srcs: std.ArrayList(Source) = .empty;
    try srcs.append(gpa, .{
        .name = try gpa.dupe(u8, "beta"),
        .url = try gpa.dupe(u8, "https://example.com/beta.git"),
        .path = try gpa.dupe(u8, ""),
        .branch = try gpa.dupe(u8, "main"),
        .commit = try gpa.dupe(u8, "1234567890"),
        .from = try gpa.dupe(u8, ""),
    });
    try srcs.append(gpa, .{
        .name = try gpa.dupe(u8, "gamma"),
        .url = try gpa.dupe(u8, "https://example.com/gamma.git"),
        .path = try gpa.dupe(u8, ""),
        .branch = try gpa.dupe(u8, "main"),
        .commit = try gpa.dupe(u8, "abcdef1234"),
        .from = try gpa.dupe(u8, ""),
    });
    ui.replace_srcs(gpa, srcs);

    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(gpa);
    try ui.updatable_names(&names, gpa);
    try testing.expectEqual(@as(usize, 2), names.items.len);

    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var screen: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 900, .height = 700 }, 1));
    defer screen.deinit();

    const Probe = struct {
        ui: *InstallSkills,
        pub fn run(p: *@This(), c: *titan.Context) Error!void {
            _ = try PageColumn.new().begin(c, @src());
            defer PageColumn.end(c);
            try p.ui.draw(gpa, c);
        }
    };
    var probe: Probe = .{ .ui = &ui };
    _ = try screen.settle(ctx, &probe);
    try testing.expect(ctx.find_tag("skill_install_path") != null);
    try testing.expect(ctx.find_tag("skill_check_all") != null);
    try testing.expect(ctx.find_tag("skill_update_all") != null);

    try screen.click_tag(ctx, "skill_check_all");
    _ = try screen.settle(ctx, &probe);
    const req = ui.take_request() orelse return error.MissingRequest;
    try testing.expectEqual(Request.check, req);
}
