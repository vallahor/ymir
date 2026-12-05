//! Settings -> Code checks: checkers, formatters, and language servers from built-in defaults
//! merged with ~/.ymir/checks.json and <project>/.ymir/checks.json.
const CodeChecks = @This();
const std = @import("std");
const ymui = @import("ymui");
const controls = @import("settings_controls.zig");
const SectionHeader = ymui.components.SectionHeader;
const SettingsRow = ymui.components.SettingsRow;

const Allocator = std.mem.Allocator;
const Context = ymui.Context;
const Error = ymui.context.Error || Allocator.Error;

pub const ITEMS_MAX: usize = 128;
pub const ARGV_MAX: usize = 32;
pub const ID_BYTES_MAX: usize = 64;
pub const PATH_BYTES_MAX: usize = 512;
pub const CMD_BYTES_MAX: usize = 512;
pub const ERROR_BYTES_MAX: usize = 512;

pub const Kind = enum(u8) {
    checks,
    servers,

    pub fn wire_key(kind: Kind) []const u8 {
        return switch (kind) {
            .checks => "checks",
            .servers => "servers",
        };
    }
};

pub const FlagKey = enum(u8) {
    enabled,
    format_on,

    pub fn wire_key(key: FlagKey) []const u8 {
        return switch (key) {
            .enabled => "enabled",
            .format_on => "format_on",
        };
    }
};

pub const Checker = struct {
    id: []const u8,
    enabled: bool = true,
    run: []const []const u8 = &.{},
    format: []const []const u8 = &.{},
    format_on: bool = false,
    found: bool = true,
};

pub const Server = struct {
    id: []const u8,
    enabled: bool = true,
    command: []const []const u8 = &.{},
    found: bool = true,
};

pub const PendingToggle = struct {
    kind: Kind,
    id_bytes: [ID_BYTES_MAX]u8 = undefined,
    id_len: usize = 0,
    key: FlagKey,
    value: bool,

    pub fn id(self: *const PendingToggle) []const u8 {
        return self.id_bytes[0..self.id_len];
    }
};

const DefaultChecker = struct {
    id: []const u8,
    run: []const []const u8,
    format: []const []const u8 = &.{},
};

const DefaultServer = struct {
    id: []const u8,
    command: []const []const u8,
};

const DEFAULT_CHECKS = [_]DefaultChecker{
    .{
        .id = "go",
        .run = &.{ "go", "vet", "./..." },
        .format = &.{"gofmt"},
    },
    .{
        .id = "rust",
        .run = &.{ "cargo", "check", "--quiet", "--message-format", "short" },
        .format = &.{ "rustfmt", "--emit", "stdout", "--quiet" },
    },
    .{
        .id = "typescript",
        .run = &.{ "tsc", "--noEmit", "--pretty", "false", "-p", "{root}" },
    },
    .{
        .id = "python",
        .run = &.{ "ruff", "check", "--output-format", "concise", "{files}" },
        .format = &.{ "ruff", "format", "--stdin-filename", "{file}", "-" },
    },
    .{
        .id = "odin",
        .run = &.{ "odin", "check", "{dir}", "-vet", "-no-entry-point" },
        .format = &.{ "odinfmt", "{file}" },
    },
    .{
        .id = "c",
        .run = &.{ "clang", "-fsyntax-only", "{file}" },
        .format = &.{ "clang-format", "--assume-filename={file}" },
    },
};

const DEFAULT_SERVERS = [_]DefaultServer{
    .{ .id = "gopls", .command = &.{"gopls"} },
    .{ .id = "rust-analyzer", .command = &.{"rust-analyzer"} },
    .{ .id = "typescript", .command = &.{ "typescript-language-server", "--stdio" } },
    .{ .id = "pyright", .command = &.{ "pyright-langserver", "--stdio" } },
    .{ .id = "ols", .command = &.{"ols"} },
    .{ .id = "clangd", .command = &.{ "clangd", "--background-index" } },
    .{ .id = "sourcekit-lsp", .command = &.{"sourcekit-lsp"} },
};

arena: ?std.heap.ArenaAllocator = null,
checks: []Checker = &.{},
servers: []Server = &.{},
loaded: bool = false,
loading: bool = false,
load_requested: bool = false,
last_project_bytes: [PATH_BYTES_MAX]u8 = undefined,
last_project_len: usize = 0,
user_path_bytes: [PATH_BYTES_MAX]u8 = undefined,
user_path_len: usize = 0,
project_path_bytes: [PATH_BYTES_MAX]u8 = undefined,
project_path_len: usize = 0,
pending_toggle: ?PendingToggle = null,

pub fn deinit(self: *CodeChecks) void {
    if (self.arena) |*a| a.deinit();
    self.arena = null;
    self.checks = &.{};
    self.servers = &.{};
    self.loaded = false;
}

pub fn user_path(self: *const CodeChecks) []const u8 {
    if (self.user_path_len == 0) return "~/.ymir/checks.json";
    return self.user_path_bytes[0..self.user_path_len];
}

pub fn project_path(self: *const CodeChecks) []const u8 {
    if (self.project_path_len == 0) return ".ymir/checks.json";
    return self.project_path_bytes[0..self.project_path_len];
}

pub fn set_paths(self: *CodeChecks, user: []const u8, project: []const u8) void {
    const ulen = @min(user.len, self.user_path_bytes.len);
    @memcpy(self.user_path_bytes[0..ulen], user[0..ulen]);
    self.user_path_len = ulen;
    const plen = @min(project.len, self.project_path_bytes.len);
    @memcpy(self.project_path_bytes[0..plen], project[0..plen]);
    self.project_path_len = plen;
}

pub fn last_project(self: *const CodeChecks) []const u8 {
    return self.last_project_bytes[0..self.last_project_len];
}

pub fn set_last_project(self: *CodeChecks, project_root: []const u8) void {
    const n = @min(project_root.len, self.last_project_bytes.len);
    @memcpy(self.last_project_bytes[0..n], project_root[0..n]);
    self.last_project_len = n;
}

/// The text of a checks.json save failure (src/i18n/i18n.odin:2099, `ck_failed`); cut at
/// the buffer's end.
pub fn failed_text(
    buffer: *[ERROR_BYTES_MAX]u8,
    file_path: []const u8,
    detail: []const u8,
) []const u8 {
    return std.mem.print(buffer, "Could not save {s}: {s}", .{ file_path, detail }) catch |err|
        switch (err) {
            error.NoSpaceLeft => buffer,
        };
}

pub fn take_load_request(self: *CodeChecks) bool {
    defer self.load_requested = false;
    return self.load_requested;
}

pub fn take_pending_toggle(self: *CodeChecks) ?PendingToggle {
    defer self.pending_toggle = null;
    return self.pending_toggle;
}

/// Join command arguments with spaces for display (`page_checks.cmd`).
pub fn join_cmd(buf: *[CMD_BYTES_MAX]u8, argv: []const []const u8) []const u8 {
    var used: usize = 0;
    for (argv, 0..) |arg, idx| {
        if (idx > 0) {
            if (used >= buf.len) break;
            buf[used] = ' ';
            used += 1;
        }
        const take = @min(arg.len, buf.len - used);
        @memcpy(buf[used .. used + take], arg[0..take]);
        used += take;
        if (take < arg.len) break;
    }
    return buf[0..used];
}

/// Load built-in defaults, then merge optional user and project `checks.json` texts.
pub fn load_from_texts(
    self: *CodeChecks,
    gpa: Allocator,
    user_json: ?[]const u8,
    project_json: ?[]const u8,
) Allocator.Error!void {
    if (self.arena) |*a| {
        _ = a.reset(.retain_capacity);
    } else {
        self.arena = .init(gpa);
    }
    const arena = self.arena.?.allocator();

    var check_list: std.ArrayList(Checker) = .empty;
    var server_list: std.ArrayList(Server) = .empty;

    for (DEFAULT_CHECKS) |def| {
        try check_list.append(arena, .{
            .id = def.id,
            .enabled = true,
            .run = def.run,
            .format = def.format,
            .format_on = false,
            .found = true,
        });
    }
    for (DEFAULT_SERVERS) |def| {
        try server_list.append(arena, .{
            .id = def.id,
            .enabled = true,
            .command = def.command,
            .found = true,
        });
    }

    if (user_json) |text| try apply_json(arena, &check_list, &server_list, text);
    if (project_json) |text| try apply_json(arena, &check_list, &server_list, text);

    self.checks = check_list.items;
    self.servers = server_list.items;
    self.loaded = true;
    self.loading = false;
}

/// Draw Settings -> Code checks (`page_checks`).
pub fn draw(self: *CodeChecks, ctx: *Context, gpa: Allocator) Error!void {
    if (!self.loaded) {
        try self.load_from_texts(gpa, null, null);
        self.loading = true;
        self.load_requested = true;
    }

    var note_buf: [PATH_BYTES_MAX * 2 + 256]u8 = undefined;
    const note = std.mem.print(
        &note_buf,
        "What the agent's check tool runs to validate code without tests or a model, and the " ++
            "language servers of its lsp tool (definitions, references, symbols). Defaults, " ++
            "then {s}, then {s} (the project's wins).",
        .{ self.user_path(), self.project_path() },
    ) catch "Defaults, then user checks.json, then project checks.json (the project's wins).";
    _ = try ymui.label(ctx, @src(), note, .{
        .tag = "checks_note",
        .role = .small,
        .color = .muted,
    });

    try SectionHeader.new("Checkers").tag("checks_head").show(ctx, @src());
    for (self.checks, 0..) |*ch, idx| {
        var cmd_buf: [CMD_BYTES_MAX]u8 = undefined;
        const cmd_text = join_cmd(&cmd_buf, ch.run);
        var desc_buf: [CMD_BYTES_MAX + 128]u8 = undefined;
        const desc = if (ch.run.len > 0 and !ch.found)
            std.mem.print(
                &desc_buf,
                "{s} · not installed: {s}",
                .{ cmd_text, ch.run[0] },
            ) catch cmd_text
        else
            cmd_text;

        const base_key: u64 = @as(u64, @intCast(idx)) * 2;
        var row_tag_buf: [ID_BYTES_MAX + 16]u8 = undefined;
        const row_tag = std.mem.print(&row_tag_buf, "ck_row_{s}", .{ch.id}) catch "ck_row";
        {
            _ = try SettingsRow.new(ch.id)
                .key(.{ .number = base_key })
                .tag(row_tag)
                .description(desc)
                .begin(ctx, @src());
            defer SettingsRow.end(ctx);
            var tag_buf: [ID_BYTES_MAX + 16]u8 = undefined;
            const tag = std.mem.print(&tag_buf, "ck_on_{s}", .{ch.id}) catch "ck_on";
            var on = if (self.loading) false else ch.enabled;
            if (try ymui.Toggle.draw(ctx, @src(), "", &on, .{
                .key = .{ .number = base_key },
                .tag = tag,
                .disabled = self.loading,
            })) {
                ch.enabled = on;
                self.queue_toggle(.checks, ch.id, .enabled, on);
                ctx.refresh(@src());
            }
        }

        if (ch.format.len > 0 and (self.loading or ch.enabled)) {
            var fmt_title_buf: [ID_BYTES_MAX + 32]u8 = undefined;
            const fmt_title = std.mem.print(
                &fmt_title_buf,
                "Format {s} files",
                .{ch.id},
            ) catch "Format files";
            var fmt_cmd_buf: [CMD_BYTES_MAX]u8 = undefined;
            const fmt_cmd = join_cmd(&fmt_cmd_buf, ch.format);
            var fmt_desc_buf: [CMD_BYTES_MAX + 160]u8 = undefined;
            const fmt_desc = std.mem.print(
                &fmt_desc_buf,
                "{s} at each check, keeping only its changes to the lines the agent changed: " ++
                    "the rest of the file, and its git blame, stay as they are",
                .{fmt_cmd},
            ) catch fmt_cmd;
            var fmt_row_tag_buf: [ID_BYTES_MAX + 16]u8 = undefined;
            const fmt_row_tag = std.mem.print(
                &fmt_row_tag_buf,
                "ck_fmt_row_{s}",
                .{ch.id},
            ) catch "ck_fmt_row";

            _ = try SettingsRow.new(fmt_title)
                .key(.{ .number = base_key + 1 })
                .tag(fmt_row_tag)
                .description(fmt_desc)
                .child(true)
                .begin(ctx, @src());
            defer SettingsRow.end(ctx);
            var fmt_tag_buf: [ID_BYTES_MAX + 16]u8 = undefined;
            const fmt_tag = std.mem.print(&fmt_tag_buf, "ck_fmt_{s}", .{ch.id}) catch "ck_fmt";
            var fmt_on = if (self.loading) false else ch.format_on;
            if (try ymui.Toggle.draw(ctx, @src(), "", &fmt_on, .{
                .key = .{ .number = base_key + 1 },
                .tag = fmt_tag,
                .disabled = self.loading,
            })) {
                ch.format_on = fmt_on;
                self.queue_toggle(.checks, ch.id, .format_on, fmt_on);
                ctx.refresh(@src());
            }
        }
    }

    try SectionHeader.new("Language servers").tag("servers_head").show(ctx, @src());
    for (self.servers, 0..) |*srv, idx| {
        var cmd_buf: [CMD_BYTES_MAX]u8 = undefined;
        const cmd_text = join_cmd(&cmd_buf, srv.command);
        var desc_buf: [CMD_BYTES_MAX + 128]u8 = undefined;
        const desc = if (srv.command.len > 0 and !srv.found)
            std.mem.print(
                &desc_buf,
                "{s} · not installed: {s}",
                .{ cmd_text, srv.command[0] },
            ) catch cmd_text
        else
            cmd_text;

        var title_buf: [ID_BYTES_MAX + 16]u8 = undefined;
        const title = std.mem.print(&title_buf, "{s} (lsp)", .{srv.id}) catch srv.id;
        const key_num: u64 = 10_000 + @as(u64, @intCast(idx));
        _ = try SettingsRow.new(title)
            .key(.{ .number = key_num })
            .description(desc)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        var tag_buf: [ID_BYTES_MAX + 16]u8 = undefined;
        const tag = std.mem.print(&tag_buf, "ck_srv_{s}", .{srv.id}) catch "ck_srv";
        var on = if (self.loading) false else srv.enabled;
        if (try ymui.Toggle.draw(ctx, @src(), "", &on, .{
            .key = .{ .number = key_num },
            .tag = tag,
            .disabled = self.loading,
        })) {
            srv.enabled = on;
            self.queue_toggle(.servers, srv.id, .enabled, on);
            ctx.refresh(@src());
        }
    }
}

fn queue_toggle(
    self: *CodeChecks,
    kind: Kind,
    item_id: []const u8,
    key: FlagKey,
    value: bool,
) void {
    var pending: PendingToggle = .{
        .kind = kind,
        .key = key,
        .value = value,
    };
    const n = @min(item_id.len, pending.id_bytes.len);
    @memcpy(pending.id_bytes[0..n], item_id[0..n]);
    pending.id_len = n;
    self.pending_toggle = pending;
}

fn apply_json(
    arena: Allocator,
    check_list: *std.ArrayList(Checker),
    server_list: *std.ArrayList(Server),
    text: []const u8,
) Allocator.Error!void {
    const parsed = std.json.parseFromSlice(
        std.json.Value,
        arena,
        text,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    if (parsed.value != .object) return;
    const root = parsed.value.object;

    if (root.get("checks")) |checks_val| {
        if (checks_val == .array) {
            for (checks_val.array.items) |item| {
                if (item != .object) continue;
                const obj = item.object;
                const id_val = obj.get("id") orelse continue;
                if (id_val != .string or id_val.string.len == 0) continue;
                const target = try find_or_add_checker(arena, check_list, id_val.string) orelse
                    break;
                if (obj.get("enabled")) |v| {
                    if (v == .bool) target.enabled = v.bool;
                }
                if (obj.get("format_on")) |v| {
                    if (v == .bool) target.format_on = v.bool;
                }
                if (obj.get("run")) |v| {
                    if (v == .array) target.run = try dupe_strings(arena, v.array.items);
                }
                if (obj.get("format")) |v| {
                    if (v == .array) target.format = try dupe_strings(arena, v.array.items);
                }
            }
        }
    }

    if (root.get("servers")) |servers_val| {
        if (servers_val == .array) {
            for (servers_val.array.items) |item| {
                if (item != .object) continue;
                const obj = item.object;
                const id_val = obj.get("id") orelse continue;
                if (id_val != .string or id_val.string.len == 0) continue;
                const target = try find_or_add_server(arena, server_list, id_val.string) orelse
                    break;
                if (obj.get("enabled")) |v| {
                    if (v == .bool) target.enabled = v.bool;
                }
                if (obj.get("command")) |v| {
                    if (v == .array) target.command = try dupe_strings(arena, v.array.items);
                }
            }
        }
    }
}

fn find_or_add_checker(
    arena: Allocator,
    list: *std.ArrayList(Checker),
    id: []const u8,
) Allocator.Error!?*Checker {
    for (list.items) |*item| {
        if (std.mem.eql(u8, item.id, id)) return item;
    }
    if (list.items.len >= ITEMS_MAX) return null;
    try list.append(arena, .{ .id = try arena.dupe(u8, id), .enabled = true });
    return &list.items[list.items.len - 1];
}

fn find_or_add_server(
    arena: Allocator,
    list: *std.ArrayList(Server),
    id: []const u8,
) Allocator.Error!?*Server {
    for (list.items) |*item| {
        if (std.mem.eql(u8, item.id, id)) return item;
    }
    if (list.items.len >= ITEMS_MAX) return null;
    try list.append(arena, .{ .id = try arena.dupe(u8, id), .enabled = true });
    return &list.items[list.items.len - 1];
}

fn dupe_strings(
    arena: Allocator,
    items: []const std.json.Value,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (items) |item| {
        if (out.items.len >= ARGV_MAX) break;
        if (item == .string) try out.append(arena, try arena.dupe(u8, item.string));
    }
    return out.items;
}
