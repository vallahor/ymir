//! Native OS application menu bridge (L0): converts `titan.overlays.MenuDescriptor` entries and
//! nested submenu trees into platform menu structures:
//! - macOS (`builtin.os.tag == .macos`): `NSMenu` / `NSMenuItem` via the Objective-C runtime
//!   (`objc_msgSend`), pure Zig with zero Objective-C source files and a safe headless no-op.
//! - Windows (`builtin.os.tag == .windows`): `HMENU` via `user32` (`CreateMenu`,
//!   `CreatePopupMenu`, `AppendMenuW`, `SetMenu`, `DrawMenuBar`, `DestroyMenu`) with zero leaks.
//! - Linux (`builtin.os.tag == .linux`): canonical `com.canonical.dbusmenu` and `org.gtk.Menus`
//!   layout serialization with runtime `libdbus-1.so.3` registrar detection and clean fallback.

const std = @import("std");
const builtin = @import("builtin");
const titan = @import("titan");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const log = std.log.scoped(.native_menu);

const native_notify = @import("native_notify.zig");

pub const app_menu_bar = titan.overlays.app_menu_bar;
pub const MenuDescriptor = titan.overlays.MenuDescriptor;
pub const MenuItem = app_menu_bar.MenuItem;
pub const Menu = app_menu_bar.Menu;

pub const HeadlessEnv = native_notify.HeadlessEnv;
pub const is_headless_from_env = native_notify.is_headless_from_env;
pub const env_is_headless = native_notify.env_is_headless;

/// Closed set of Ymir top-level application menu command IDs.
pub const Command = enum(u32) {
    new_session = 1001,
    close_window = 1002,
    quit = 1003,
    copy = 2001,
    paste = 2002,
    select_all = 2003,
    toggle_sidebar = 3001,
    toggle_right_panel = 3002,
    command_palette = 3003,
    settings = 4001,

    pub fn id(cmd: Command) u32 {
        return @backingInt(cmd);
    }
};

/// Standard Ymir application menu tree synchronized at GUI startup.
pub const DEFAULT_YMIR_MENUS = [_]Menu{
    .{
        .label = "File",
        .items = &.{
            .{
                .label = "New Session",
                .command = Command.new_session.id(),
                .shortcut = "Primary+Shift+N",
            },
            .{
                .label = "Close Window",
                .command = Command.close_window.id(),
                .shortcut = "Primary+W",
            },
            .{ .kind = .separator },
            .{
                .label = "Quit",
                .command = Command.quit.id(),
                .shortcut = "Primary+Q",
            },
        },
    },
    .{
        .label = "Edit",
        .items = &.{
            .{ .label = "Copy", .command = Command.copy.id(), .shortcut = "Primary+C" },
            .{ .label = "Paste", .command = Command.paste.id(), .shortcut = "Primary+V" },
            .{
                .label = "Select All",
                .command = Command.select_all.id(),
                .shortcut = "Primary+A",
            },
        },
    },
    .{
        .label = "View",
        .items = &.{
            .{
                .label = "Toggle Sidebar",
                .command = Command.toggle_sidebar.id(),
                .shortcut = "Primary+B",
            },
            .{
                .label = "Toggle Right Panel",
                .command = Command.toggle_right_panel.id(),
                .shortcut = "Primary+D",
            },
            .{ .kind = .separator },
            .{
                .label = "Command Palette",
                .command = Command.command_palette.id(),
                .shortcut = "Primary+K",
            },
        },
    },
    .{
        .label = "Help",
        .items = &.{
            .{
                .label = "Settings",
                .command = Command.settings.id(),
                .shortcut = "Primary+,",
            },
        },
    },
};

/// Upper bound of `MenuDescriptor` entries produced by `describe_default_menus`.
pub const DEFAULT_YMIR_DESCRIPTORS_MAX: usize = 32;

/// Serializes `DEFAULT_YMIR_MENUS` into `out` via `titan.overlays.app_menu_bar.describe`.
pub fn describe_default_menus(
    out: []MenuDescriptor,
) error{CapacityExceeded}![]MenuDescriptor {
    return app_menu_bar.describe(&DEFAULT_YMIR_MENUS, out);
}

/// Tag stamped on Ymir-managed top-level `NSMenuItem`s so re-syncs and `deinit` preserve
/// SDL3's macOS Application menu item at index 0.
const MACOS_MANAGED_MENU_TAG: isize = 0x594D_4952;

/// Maps standard Ymir menu commands to safe macOS AppKit responder selectors.
/// Only `Command.quit` maps to `"terminate:"`; in-app shortcuts (including `Cmd+W` for
/// `app.close_key` and `Cmd+C/V/A` handled by SDL3) deliberately return `null` so AppKit's
/// `performKeyEquivalent:` never intercepts them ahead of SDL3's `SDL_EVENT_KEY_DOWN`.
pub fn macos_standard_selector(command: u32) ?[*:0]const u8 {
    if (command == Command.quit.id()) return "terminate:";
    return null;
}

/// Resolved AppKit item binding for a leaf `Node`.
pub const MacosItemBinding = struct {
    action_sel: ?[*:0]const u8,
    shortcut: MacosShortcut,
    enabled: bool,
};

/// Resolves the AppKit action selector, key equivalent, and enabled state for a leaf `Node`.
/// Items without an AppKit action selector (`action_sel == null`) receive an empty key
/// equivalent, zero modifier mask, and `enabled = false` so `performKeyEquivalent:` cannot
/// swallow in-app shortcuts when `NSMenu.autoenablesItems` is disabled.
pub fn macos_item_binding(node: Node) MacosItemBinding {
    const action_sel = macos_standard_selector(node.command);
    if (action_sel == null) {
        return .{
            .action_sel = null,
            .shortcut = .{},
            .enabled = false,
        };
    }
    return .{
        .action_sel = action_sel,
        .shortcut = format_macos_shortcut(node.shortcut),
        .enabled = node.enabled,
    };
}
/// Closed set of supported native OS menu bar backends.
pub const Backend = enum(u8) {
    macos_nsmenu,
    windows_win32,
    linux_dbus_menu,
    noop,

    pub fn native() Backend {
        return switch (builtin.os.tag) {
            .macos => .macos_nsmenu,
            .windows => .windows_win32,
            .linux => .linux_dbus_menu,
            else => .noop,
        };
    }
};

/// Closed set of menu tree entry kinds, including nested submenus.
pub const EntryKind = enum(u8) {
    submenu,
    action,
    check,
    separator,
};

/// Tree node representing a top-level menu, nested submenu, action, check item, or separator.
pub const Node = struct {
    kind: EntryKind,
    id: u32 = 0,
    label: []const u8 = "",
    shortcut: []const u8 = "",
    command: u32 = 0,
    enabled: bool = true,
    checked: bool = false,
    children: []const Node = &.{},
};

/// Owned menu tree converted from flat `MenuDescriptor` slices.
pub const MenuTree = struct {
    arena: std.heap.ArenaAllocator,
    roots: []const Node,

    pub fn deinit(tree: *MenuTree) void {
        tree.arena.deinit();
        tree.* = undefined;
    }
};

/// Parsed shortcut components decoded from a Titan shortcut hint (for example `"Ctrl+Shift+P"`).
pub const ParsedShortcut = struct {
    cmd: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,
    super: bool = false,
    primary: bool = false,
    key: []const u8 = "",

    pub fn is_empty(shortcut: ParsedShortcut) bool {
        return shortcut.key.len == 0;
    }
};

/// macOS AppKit `NSEventModifierFlags` bits used by `NSMenuItem.keyEquivalentModifierMask`.
pub const MACOS_MOD_SHIFT: usize = 1 << 17;
pub const MACOS_MOD_CONTROL: usize = 1 << 18;
pub const MACOS_MOD_OPTION: usize = 1 << 19;
pub const MACOS_MOD_COMMAND: usize = 1 << 20;

/// macOS `NSControlStateValue` constants.
pub const MACOS_STATE_OFF: isize = 0;
pub const MACOS_STATE_ON: isize = 1;

/// Win32 `AppendMenuW` item flags (`MF_*`).
pub const WIN32_MF_STRING: u32 = 0x0000;
pub const WIN32_MF_GRAYED: u32 = 0x0001;
pub const WIN32_MF_DISABLED: u32 = 0x0002;
pub const WIN32_MF_CHECKED: u32 = 0x0008;
pub const WIN32_MF_POPUP: u32 = 0x0010;
pub const WIN32_MF_SEPARATOR: u32 = 0x0800;

/// Maximum UTF-16 code units for one Win32 menu item label including terminating NUL.
pub const WIN32_LABEL_WIDE_MAX: usize = 256;

/// Maximum byte length of a single macOS key equivalent buffer.
pub const MACOS_KEY_EQUIV_MAX: usize = 16;

/// Maximum sanitized UTF-8 label bytes for Linux DBusMenu entries.
pub const LINUX_LABEL_BYTES_MAX: usize = 256;

pub const MacosShortcut = struct {
    key_buf: [MACOS_KEY_EQUIV_MAX]u8 = @splat(0),
    key_len: u8 = 0,
    modifier_mask: usize = 0,

    pub fn key_equivalent(shortcut: *const MacosShortcut) [:0]const u8 {
        return shortcut.key_buf[0..shortcut.key_len :0];
    }
};

pub const SyncStatus = enum(u8) {
    applied,
    suppressed_headless,
    fallback_no_registrar,
    noop,
};

pub const SyncResult = struct {
    backend: Backend,
    status: SyncStatus,
    items_synced: usize = 0,
    revision: u32 = 0,
};

pub const Error = Allocator.Error || error{
    Win32MenuCreateFailed,
    Win32MenuAppendFailed,
};

const ModifierToken = enum(u8) {
    ctrl,
    control,
    cmd,
    command,
    alt,
    option,
    opt,
    shift,
    super,
    meta,
    primary,
};

const MODIFIER_MAP = std.StaticStringMap(ModifierToken).initComptime(.{
    .{ "ctrl", .ctrl },
    .{ "control", .control },
    .{ "cmd", .cmd },
    .{ "command", .command },
    .{ "alt", .alt },
    .{ "option", .option },
    .{ "opt", .opt },
    .{ "shift", .shift },
    .{ "super", .super },
    .{ "meta", .meta },
    .{ "primary", .primary },
});

const SpecialKey = enum(u8) {
    enter,
    @"return",
    escape,
    esc,
    tab,
    space,
    backspace,
    delete,
    del,
    up,
    down,
    left,
    right,
    home,
    end,
    pageup,
    pagedown,
};

const SPECIAL_KEY_MAP = std.StaticStringMap(SpecialKey).initComptime(.{
    .{ "enter", .enter },
    .{ "return", .@"return" },
    .{ "escape", .escape },
    .{ "esc", .esc },
    .{ "tab", .tab },
    .{ "space", .space },
    .{ "backspace", .backspace },
    .{ "delete", .delete },
    .{ "del", .del },
    .{ "up", .up },
    .{ "down", .down },
    .{ "left", .left },
    .{ "right", .right },
    .{ "home", .home },
    .{ "end", .end },
    .{ "pageup", .pageup },
    .{ "pagedown", .pagedown },
});

fn ascii_lower_buf(input: []const u8, buf: []u8) []const u8 {
    const len = @min(input.len, buf.len);
    for (input[0..len], 0..) |byte, i| {
        buf[i] = std.ascii.toLower(byte);
    }
    return buf[0..len];
}

/// Parses a shortcut string such as `"Ctrl+S"`, `"Cmd+Shift+P"`, or `"Alt+F4"`.
pub fn parse_shortcut(raw: []const u8) ParsedShortcut {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return .{};

    var out: ParsedShortcut = .{};
    var it = std.mem.splitScalar(u8, trimmed, '+');
    var lower_buf: [32]u8 = undefined;

    while (it.next()) |segment_raw| {
        const segment = std.mem.trim(u8, segment_raw, " \t");
        if (segment.len == 0) continue;
        const lower = ascii_lower_buf(segment, &lower_buf);
        if (MODIFIER_MAP.get(lower)) |mod| {
            switch (mod) {
                .ctrl, .control => out.ctrl = true,
                .cmd, .command => out.cmd = true,
                .alt, .option, .opt => out.alt = true,
                .shift => out.shift = true,
                .super, .meta => out.super = true,
                .primary => out.primary = true,
            }
        } else {
            out.key = segment;
        }
    }
    return out;
}

/// Converts a Titan shortcut string into a macOS `keyEquivalent` and `NSEventModifierFlags`.
pub fn format_macos_shortcut(raw: []const u8) MacosShortcut {
    const parsed = parse_shortcut(raw);
    if (parsed.is_empty()) return .{};

    var result: MacosShortcut = .{};
    if (parsed.shift) result.modifier_mask |= MACOS_MOD_SHIFT;
    if (parsed.ctrl) result.modifier_mask |= MACOS_MOD_CONTROL;
    if (parsed.alt) result.modifier_mask |= MACOS_MOD_OPTION;
    if (parsed.cmd or parsed.super or parsed.primary) {
        result.modifier_mask |= MACOS_MOD_COMMAND;
    }

    var lower_buf: [32]u8 = undefined;
    const lower = ascii_lower_buf(parsed.key, &lower_buf);
    const mapped: []const u8 = if (SPECIAL_KEY_MAP.get(lower)) |special| switch (special) {
        .enter, .@"return" => "\r",
        .escape, .esc => "\x1b",
        .tab => "\t",
        .space => " ",
        .backspace => "\x08",
        .delete, .del => "\x7f",
        .up => "\xef\x9c\x80",
        .down => "\xef\x9c\x81",
        .left => "\xef\x9c\x82",
        .right => "\xef\x9c\x83",
        .home => "\xef\x9c\xa9",
        .end => "\xef\x9c\xab",
        .pageup => "\xef\x9c\xac",
        .pagedown => "\xef\x9c\xad",
    } else lower;

    const copy_len = @min(mapped.len, MACOS_KEY_EQUIV_MAX - 1);
    @memcpy(result.key_buf[0..copy_len], mapped[0..copy_len]);
    result.key_buf[copy_len] = 0;
    result.key_len = @intCast(copy_len);
    return result;
}

/// Writes the canonical Windows accelerator string (for example `"Ctrl+Shift+P"`).
pub fn write_win32_accelerator(writer: *Io.Writer, raw: []const u8) Io.Writer.Error!void {
    const parsed = parse_shortcut(raw);
    if (parsed.is_empty()) return;

    if (parsed.ctrl or parsed.cmd or parsed.super or parsed.primary) {
        try writer.writeAll("Ctrl+");
    }
    if (parsed.alt) {
        try writer.writeAll("Alt+");
    }
    if (parsed.shift) {
        try writer.writeAll("Shift+");
    }
    try writer.writeAll(parsed.key);
}

/// Formats a Win32 menu label (`"Label\tCtrl+S"` when a shortcut is present).
pub fn format_win32_label(
    allocator: Allocator,
    label: []const u8,
    shortcut: []const u8,
) Allocator.Error![]u8 {
    var out: Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    w.writeAll(label) catch return error.OutOfMemory;
    const parsed = parse_shortcut(shortcut);
    if (!parsed.is_empty()) {
        w.writeByte('\t') catch return error.OutOfMemory;
        write_win32_accelerator(w, shortcut) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice();
}

/// Encodes a UTF-8 label into a bounded, NUL-terminated UTF-16LE buffer for Win32 `AppendMenuW`.
pub fn encode_win32_utf16(src: []const u8, dst: []u16) usize {
    if (dst.len == 0) return 0;
    const max_units = dst.len - 1;
    var out_len: usize = 0;
    var i: usize = 0;
    while (i < src.len and out_len < max_units) {
        const seq_len = std.unicode.utf8ByteSequenceLength(src[i]) catch {
            dst[out_len] = 0xFFFD;
            out_len += 1;
            i += 1;
            continue;
        };
        if (i + seq_len > src.len) {
            dst[out_len] = 0xFFFD;
            out_len += 1;
            break;
        }
        const cp = std.unicode.utf8Decode(src[i .. i + seq_len]) catch {
            dst[out_len] = 0xFFFD;
            out_len += 1;
            i += 1;
            continue;
        };
        i += seq_len;
        if (cp == 0) continue;
        if (cp <= 0xFFFF) {
            dst[out_len] = @intCast(cp);
            out_len += 1;
        } else {
            if (out_len + 2 > max_units) break;
            const adjusted = cp - 0x10000;
            dst[out_len] = @intCast(0xD800 + (adjusted >> 10));
            dst[out_len + 1] = @intCast(0xDC00 + (adjusted & 0x3FF));
            out_len += 2;
        }
    }
    dst[out_len] = 0;
    return out_len;
}

/// Computes the Win32 `AppendMenuW` flag bitmask for a menu node.
pub fn win32_item_flags(node: Node) u32 {
    if (node.kind == .separator) return WIN32_MF_SEPARATOR;
    var flags: u32 = WIN32_MF_STRING;
    if (node.kind == .submenu) flags |= WIN32_MF_POPUP;
    if (!node.enabled) flags |= WIN32_MF_GRAYED | WIN32_MF_DISABLED;
    if (node.kind == .check and node.checked) flags |= WIN32_MF_CHECKED;
    return flags;
}

/// Sanitizes a UTF-8 label for Linux DBusMenu (`libdbus` aborts on invalid UTF-8 or NUL bytes).
pub fn sanitize_utf8_label(src: []const u8, dst: []u8) []const u8 {
    if (dst.len == 0) return dst[0..0];
    var out_len: usize = 0;
    var i: usize = 0;
    while (i < src.len and out_len < dst.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(src[i]) catch {
            if (out_len + 1 > dst.len) break;
            dst[out_len] = '?';
            out_len += 1;
            i += 1;
            continue;
        };
        if (i + seq_len > src.len) break;
        const cp = std.unicode.utf8Decode(src[i .. i + seq_len]) catch {
            if (out_len + 1 > dst.len) break;
            dst[out_len] = '?';
            out_len += 1;
            i += 1;
            continue;
        };
        if (cp == 0) {
            i += seq_len;
            continue;
        }
        if (out_len + seq_len > dst.len) break;
        @memcpy(dst[out_len .. out_len + seq_len], src[i .. i + seq_len]);
        out_len += seq_len;
        i += seq_len;
    }
    return dst[0..out_len];
}

/// Writes a `com.canonical.dbusmenu` shortcut array (`[["Control","Shift","p"]]`).
pub fn write_dbus_shortcut(writer: *Io.Writer, raw: []const u8) Io.Writer.Error!void {
    const parsed = parse_shortcut(raw);
    if (parsed.is_empty()) {
        try writer.writeAll("[]");
        return;
    }
    try writer.writeAll("[[");
    var first = true;
    if (parsed.ctrl or parsed.primary) {
        try writer.writeAll("\"Control\"");
        first = false;
    }
    if (parsed.cmd or parsed.super) {
        if (!first) try writer.writeByte(',');
        try writer.writeAll("\"Super\"");
        first = false;
    }
    if (parsed.alt) {
        if (!first) try writer.writeByte(',');
        try writer.writeAll("\"Alt\"");
        first = false;
    }
    if (parsed.shift) {
        if (!first) try writer.writeByte(',');
        try writer.writeAll("\"Shift\"");
        first = false;
    }
    if (!first) try writer.writeByte(',');
    var lower_buf: [32]u8 = undefined;
    const key = if (parsed.key.len == 1)
        ascii_lower_buf(parsed.key, &lower_buf)
    else
        parsed.key;
    try writer.print("\"{s}\"]]", .{key});
}

/// Writes an `org.gtk.Menus` accelerator string (for example `"<Control><Shift>p"`).
pub fn write_gtk_accel(writer: *Io.Writer, raw: []const u8) Io.Writer.Error!void {
    const parsed = parse_shortcut(raw);
    if (parsed.is_empty()) return;
    if (parsed.ctrl or parsed.primary) try writer.writeAll("<Control>");
    if (parsed.cmd or parsed.super) try writer.writeAll("<Super>");
    if (parsed.alt) try writer.writeAll("<Alt>");
    if (parsed.shift) try writer.writeAll("<Shift>");
    var lower_buf: [32]u8 = undefined;
    const key = if (parsed.key.len == 1)
        ascii_lower_buf(parsed.key, &lower_buf)
    else
        parsed.key;
    try writer.writeAll(key);
}

/// Converts a flat `[]const MenuDescriptor` (produced by `app_menu_bar.describe`) into a tree
/// of `Node` roots suitable for all OS menu backends.
pub fn build_tree_from_descriptors(
    allocator: Allocator,
    descriptors: []const MenuDescriptor,
) Allocator.Error!MenuTree {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    var menu_count: usize = 0;
    for (descriptors) |desc| {
        if (desc.kind == .title) menu_count += 1;
    }
    const roots = try arena.alloc(Node, menu_count);
    var next_id: u32 = 1;
    var root_idx: usize = 0;
    var i: usize = 0;

    while (i < descriptors.len) {
        const desc = descriptors[i];
        if (desc.kind != .title) {
            i += 1;
            continue;
        }
        const start = i + 1;
        var end = start;
        while (end < descriptors.len and descriptors[end].kind != .title) : (end += 1) {}
        const child_count = end - start;
        const children = try arena.alloc(Node, child_count);
        const menu_id = next_id;
        next_id += 1;

        for (descriptors[start..end], 0..) |child_desc, c_idx| {
            children[c_idx] = .{
                .kind = switch (child_desc.kind) {
                    .title => .submenu,
                    .action => .action,
                    .check => .check,
                    .separator => .separator,
                },
                .id = next_id,
                .label = child_desc.label,
                .shortcut = child_desc.shortcut,
                .command = child_desc.command,
                .enabled = child_desc.enabled,
                .checked = child_desc.checked,
                .children = &.{},
            };
            next_id += 1;
        }

        roots[root_idx] = .{
            .kind = .submenu,
            .id = menu_id,
            .label = desc.label,
            .shortcut = desc.shortcut,
            .command = desc.command,
            .enabled = desc.enabled,
            .checked = false,
            .children = children,
        };
        root_idx += 1;
        i = end;
    }

    return .{
        .arena = arena_state,
        .roots = roots[0..root_idx],
    };
}

/// Formats a deterministic, human- and test-inspectable platform menu plan from flat
/// `titan.overlays.MenuDescriptor` entries.
pub fn format_menu_plan(
    allocator: Allocator,
    backend: Backend,
    descriptors: []const MenuDescriptor,
) Allocator.Error![]u8 {
    var tree = try build_tree_from_descriptors(allocator, descriptors);
    defer tree.deinit();
    return format_tree_plan(allocator, backend, tree.roots);
}

/// Formats a deterministic platform menu plan for an arbitrary nested `Node` tree.
pub fn format_tree_plan(
    allocator: Allocator,
    backend: Backend,
    roots: []const Node,
) Allocator.Error![]u8 {
    var out: Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;

    w.print("backend={s}\n", .{@tagName(backend)}) catch return error.OutOfMemory;
    if (backend == .noop) {
        w.writeAll("noop\n") catch return error.OutOfMemory;
        return out.toOwnedSlice();
    }
    var next_id: u32 = 1;
    for (roots) |root| {
        format_node_plan(w, backend, root, 0, &next_id) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice();
}

fn write_indent(writer: *Io.Writer, depth: usize) Io.Writer.Error!void {
    var d: usize = 0;
    while (d < depth) : (d += 1) {
        try writer.writeAll("  ");
    }
}

fn format_node_plan(
    writer: *Io.Writer,
    backend: Backend,
    node: Node,
    depth: usize,
    next_id: *u32,
) Io.Writer.Error!void {
    const id = if (node.id != 0) node.id else blk: {
        const assigned = next_id.*;
        next_id.* += 1;
        break :blk assigned;
    };
    try write_indent(writer, depth);

    switch (backend) {
        .macos_nsmenu => {
            switch (node.kind) {
                .separator => try writer.writeAll("NSMenuItem.separator\n"),
                .submenu => {
                    try writer.print(
                        "NSMenu title=\"{s}\" enabled={}\n",
                        .{ node.label, node.enabled },
                    );
                    for (node.children) |child| {
                        try format_node_plan(writer, backend, child, depth + 1, next_id);
                    }
                },
                .action, .check => {
                    const sc = format_macos_shortcut(node.shortcut);
                    const state: isize = if (node.kind == .check and node.checked)
                        MACOS_STATE_ON
                    else
                        MACOS_STATE_OFF;
                    try writer.print(
                        "NSMenuItem title=\"{s}\" key=\"{s}\" mask=0x{x} " ++
                            "cmd={d} enabled={} state={d}\n",
                        .{
                            node.label,
                            sc.key_equivalent(),
                            sc.modifier_mask,
                            node.command,
                            node.enabled,
                            state,
                        },
                    );
                },
            }
        },
        .windows_win32 => {
            const flags = win32_item_flags(node);
            switch (node.kind) {
                .separator => try writer.print(
                    "HMENU.AppendMenuW flags=0x{x} SEPARATOR\n",
                    .{flags},
                ),
                .submenu => {
                    try writer.print(
                        "HMENU.CreatePopupMenu label=\"{s}\" flags=0x{x}\n",
                        .{ node.label, flags },
                    );
                    for (node.children) |child| {
                        try format_node_plan(writer, backend, child, depth + 1, next_id);
                    }
                },
                .action, .check => {
                    try writer.print("HMENU.AppendMenuW label=\"{s}", .{node.label});
                    const parsed = parse_shortcut(node.shortcut);
                    if (!parsed.is_empty()) {
                        try writer.writeAll("\\t");
                        try write_win32_accelerator(writer, node.shortcut);
                    }
                    try writer.print("\" cmd={d} flags=0x{x}\n", .{ node.command, flags });
                },
            }
        },
        .linux_dbus_menu => {
            var label_buf: [LINUX_LABEL_BYTES_MAX]u8 = undefined;
            const safe_label = sanitize_utf8_label(node.label, &label_buf);
            switch (node.kind) {
                .separator => {
                    try writer.print("dbusmenu id={d} type=\"separator\"\n", .{id});
                },
                .submenu => {
                    try writer.print(
                        "dbusmenu id={d} label=\"{s}\" children-display=\"submenu\" enabled={}\n",
                        .{ id, safe_label, node.enabled },
                    );
                    for (node.children) |child| {
                        try format_node_plan(writer, backend, child, depth + 1, next_id);
                    }
                },
                .action, .check => {
                    try writer.print(
                        "dbusmenu id={d} label=\"{s}\" enabled={} cmd={d}",
                        .{ id, safe_label, node.enabled, node.command },
                    );
                    if (node.kind == .check) {
                        const toggle_state: u8 = if (node.checked) 1 else 0;
                        try writer.print(
                            " toggle-type=\"checkmark\" toggle-state={d}",
                            .{toggle_state},
                        );
                    }
                    try writer.writeAll(" shortcut=");
                    try write_dbus_shortcut(writer, node.shortcut);
                    try writer.writeAll(" gtk=\"");
                    try write_gtk_accel(writer, node.shortcut);
                    try writer.writeAll("\"\n");
                },
            }
        },
        .noop => {},
    }
}

/// Counts total menu entries (submenus + leaf items) in a `Node` tree.
pub fn count_nodes(roots: []const Node) usize {
    var total: usize = 0;
    for (roots) |node| {
        total += 1;
        if (node.kind == .submenu) {
            total += count_nodes(node.children);
        }
    }
    return total;
}

/// Runtime platform menu bridge holding OS handle ownership and headless guards.
pub const Bridge = struct {
    backend: Backend,
    headless: bool = false,
    revision: u32 = 0,
    items_synced: usize = 0,
    macos_main_menu: ?*anyopaque = null,
    win32_hmenu: ?Win32.HMENU = null,
    win32_attached: bool = false,
    win32_hwnd: ?*anyopaque = null,
    linux_registrar_active: bool = false,
    linux_last_layout: ?[]u8 = null,

    pub fn init(backend: Backend, headless: bool) Bridge {
        return .{
            .backend = backend,
            .headless = headless or env_is_headless(),
        };
    }

    pub fn deinit(bridge: *Bridge, allocator: Allocator) void {
        if (bridge.linux_last_layout) |buf| {
            allocator.free(buf);
            bridge.linux_last_layout = null;
        }
        if (comptime builtin.os.tag == .macos) {
            const should_clean_macos = bridge.backend == .macos_nsmenu and
                !bridge.headless and !env_is_headless() and bridge.revision > 0;
            if (should_clean_macos) {
                if (MacosObjc.shared_application()) |app| {
                    if (MacosObjc.send_obj(app, "mainMenu")) |existing| {
                        MacosObjc.remove_managed_items(existing);
                    }
                }
            }
            if (bridge.macos_main_menu) |menu_ptr| {
                MacosObjc.release(menu_ptr);
                bridge.macos_main_menu = null;
            }
        }
        if (comptime builtin.os.tag == .windows) {
            if (bridge.win32_hmenu) |hmenu| {
                if (!bridge.win32_attached) {
                    _ = Win32.destroy_menu(hmenu);
                }
                bridge.win32_hmenu = null;
                bridge.win32_attached = false;
                bridge.win32_hwnd = null;
            }
        }
        bridge.items_synced = 0;
    }

    /// Synchronizes flat `titan.overlays.MenuDescriptor` entries to the native menu bar.
    pub fn sync_descriptors(
        bridge: *Bridge,
        allocator: Allocator,
        descriptors: []const MenuDescriptor,
        window_handle: ?*anyopaque,
    ) Error!SyncResult {
        var tree = try build_tree_from_descriptors(allocator, descriptors);
        defer tree.deinit();
        return bridge.sync_nodes(allocator, tree.roots, window_handle);
    }

    /// Synchronizes a nested `Node` tree to the native menu bar.
    pub fn sync_nodes(
        bridge: *Bridge,
        allocator: Allocator,
        roots: []const Node,
        window_handle: ?*anyopaque,
    ) Error!SyncResult {
        const count = count_nodes(roots);
        if (bridge.backend == .noop) {
            bridge.items_synced = count;
            return .{
                .backend = .noop,
                .status = .noop,
                .items_synced = count,
                .revision = bridge.revision,
            };
        }
        if (bridge.headless or env_is_headless()) {
            bridge.items_synced = count;
            return .{
                .backend = bridge.backend,
                .status = .suppressed_headless,
                .items_synced = count,
                .revision = bridge.revision,
            };
        }

        return switch (bridge.backend) {
            .macos_nsmenu => bridge.apply_macos(roots, count),
            .windows_win32 => bridge.apply_win32(allocator, roots, count, window_handle),
            .linux_dbus_menu => bridge.apply_linux(allocator, roots, count),
            .noop => .{
                .backend = .noop,
                .status = .noop,
                .items_synced = count,
                .revision = bridge.revision,
            },
        };
    }

    fn apply_macos(bridge: *Bridge, roots: []const Node, count: usize) SyncResult {
        if (comptime builtin.os.tag != .macos) {
            return .{
                .backend = .macos_nsmenu,
                .status = .noop,
                .items_synced = count,
                .revision = bridge.revision,
            };
        }
        const app = MacosObjc.shared_application() orelse {
            return .{
                .backend = .macos_nsmenu,
                .status = .suppressed_headless,
                .items_synced = count,
                .revision = bridge.revision,
            };
        };
        if (MacosObjc.send_obj(app, "mainMenu")) |existing| {
            MacosObjc.remove_managed_items(existing);
            for (roots) |root| {
                MacosObjc.append_top_level_node(existing, root);
            }
            // Drop any +1 ownership from an earlier fallback `build_menu_bar` call:
            // `NSApp.mainMenu` already retains `existing` independently.
            if (bridge.macos_main_menu) |prev| {
                MacosObjc.release(prev);
                bridge.macos_main_menu = null;
            }
        } else {
            const main_menu = MacosObjc.build_menu_bar(roots) orelse {
                return .{
                    .backend = .macos_nsmenu,
                    .status = .noop,
                    .items_synced = count,
                    .revision = bridge.revision,
                };
            };
            MacosObjc.send_set_obj(app, "setMainMenu:", main_menu);
            if (bridge.macos_main_menu) |prev| {
                MacosObjc.release(prev);
            }
            bridge.macos_main_menu = main_menu;
        }
        bridge.revision += 1;
        bridge.items_synced = count;
        return .{
            .backend = .macos_nsmenu,
            .status = .applied,
            .items_synced = count,
            .revision = bridge.revision,
        };
    }

    fn apply_win32(
        bridge: *Bridge,
        allocator: Allocator,
        roots: []const Node,
        count: usize,
        window_handle: ?*anyopaque,
    ) Error!SyncResult {
        if (comptime builtin.os.tag != .windows) {
            return .{
                .backend = .windows_win32,
                .status = .noop,
                .items_synced = count,
                .revision = bridge.revision,
            };
        }
        const new_hmenu = try Win32.build_menu_bar(allocator, roots);
        errdefer _ = Win32.destroy_menu(new_hmenu);

        const prev_hmenu = bridge.win32_hmenu;
        const prev_attached = bridge.win32_attached;
        const prev_hwnd = bridge.win32_hwnd;

        if (window_handle) |hwnd| {
            if (prev_attached) {
                if (prev_hwnd) |old_hwnd| {
                    if (old_hwnd != hwnd) _ = Win32.set_menu(old_hwnd, null);
                }
            }
            _ = Win32.set_menu(hwnd, new_hmenu);
            _ = Win32.draw_menu_bar(hwnd);
            bridge.win32_attached = true;
            bridge.win32_hwnd = hwnd;
            bridge.win32_hmenu = new_hmenu;
            if (prev_hmenu) |old| _ = Win32.destroy_menu(old);
        } else {
            if (prev_attached) {
                if (prev_hwnd) |old_hwnd| {
                    _ = Win32.set_menu(old_hwnd, null);
                    _ = Win32.draw_menu_bar(old_hwnd);
                    if (prev_hmenu) |old| _ = Win32.destroy_menu(old);
                } else {
                    // Window handle unknown while attached: do not destroy an HWND-owned menu.
                }
            } else if (prev_hmenu) |old| {
                _ = Win32.destroy_menu(old);
            }
            bridge.win32_attached = false;
            bridge.win32_hwnd = null;
            bridge.win32_hmenu = new_hmenu;
        }

        bridge.revision += 1;
        bridge.items_synced = count;
        return .{
            .backend = .windows_win32,
            .status = .applied,
            .items_synced = count,
            .revision = bridge.revision,
        };
    }

    fn apply_linux(
        bridge: *Bridge,
        allocator: Allocator,
        roots: []const Node,
        count: usize,
    ) Error!SyncResult {
        const layout = try format_tree_plan(allocator, .linux_dbus_menu, roots);
        if (bridge.linux_last_layout) |prev| {
            allocator.free(prev);
        }
        bridge.linux_last_layout = layout;
        bridge.revision += 1;
        bridge.items_synced = count;

        const registrar = LinuxDbus.registrar_available();
        bridge.linux_registrar_active = registrar;
        return .{
            .backend = .linux_dbus_menu,
            .status = if (registrar) .applied else .fallback_no_registrar,
            .items_synced = count,
            .revision = bridge.revision,
        };
    }
};

const MacosObjc = if (builtin.os.tag == .macos) struct {
    extern "c" fn objc_getClass(name: [*:0]const u8) ?*anyopaque;
    extern "c" fn sel_registerName(name: [*:0]const u8) *anyopaque;
    extern "c" fn objc_msgSend() void;

    fn send_obj(target: *anyopaque, sel: [*:0]const u8) ?*anyopaque {
        const f: *const fn (*anyopaque, *anyopaque) callconv(.c) ?*anyopaque =
            @ptrCast(&objc_msgSend);
        return f(target, sel_registerName(sel));
    }

    fn send_set_obj(target: *anyopaque, sel: [*:0]const u8, arg: ?*anyopaque) void {
        const f: *const fn (*anyopaque, *anyopaque, ?*anyopaque) callconv(.c) void =
            @ptrCast(&objc_msgSend);
        f(target, sel_registerName(sel), arg);
    }

    fn send_set_bool(target: *anyopaque, sel: [*:0]const u8, arg: bool) void {
        const f: *const fn (*anyopaque, *anyopaque, bool) callconv(.c) void =
            @ptrCast(&objc_msgSend);
        f(target, sel_registerName(sel), arg);
    }

    fn send_set_usize(target: *anyopaque, sel: [*:0]const u8, arg: usize) void {
        const f: *const fn (*anyopaque, *anyopaque, usize) callconv(.c) void =
            @ptrCast(&objc_msgSend);
        f(target, sel_registerName(sel), arg);
    }

    fn send_set_isize(target: *anyopaque, sel: [*:0]const u8, arg: isize) void {
        const f: *const fn (*anyopaque, *anyopaque, isize) callconv(.c) void =
            @ptrCast(&objc_msgSend);
        f(target, sel_registerName(sel), arg);
    }

    fn send_isize(target: *anyopaque, sel: [*:0]const u8) isize {
        const f: *const fn (*anyopaque, *anyopaque) callconv(.c) isize = @ptrCast(&objc_msgSend);
        return f(target, sel_registerName(sel));
    }

    fn send_obj_isize(target: *anyopaque, sel: [*:0]const u8, arg: isize) ?*anyopaque {
        const f: *const fn (*anyopaque, *anyopaque, isize) callconv(.c) ?*anyopaque =
            @ptrCast(&objc_msgSend);
        return f(target, sel_registerName(sel), arg);
    }

    fn release(obj: *anyopaque) void {
        const f: *const fn (*anyopaque, *anyopaque) callconv(.c) void = @ptrCast(&objc_msgSend);
        f(obj, sel_registerName("release"));
    }
    fn shared_application() ?*anyopaque {
        const cls = objc_getClass("NSApplication") orelse return null;
        return send_obj(cls, "sharedApplication");
    }

    fn ns_string(text: []const u8) ?*anyopaque {
        const cls = objc_getClass("NSString") orelse return null;
        const alloc_obj = send_obj(cls, "alloc") orelse return null;
        const init_fn: *const fn (
            *anyopaque,
            *anyopaque,
            [*]const u8,
            usize,
            usize,
        ) callconv(.c) ?*anyopaque = @ptrCast(&objc_msgSend);
        // NSUTF8StringEncoding = 4
        return init_fn(
            alloc_obj,
            sel_registerName("initWithBytes:length:encoding:"),
            text.ptr,
            text.len,
            4,
        );
    }

    fn new_menu(title: []const u8) ?*anyopaque {
        const cls = objc_getClass("NSMenu") orelse return null;
        const alloc_obj = send_obj(cls, "alloc") orelse return null;
        const ns_title = ns_string(title) orelse {
            release(alloc_obj);
            return null;
        };
        defer release(ns_title);
        const init_fn: *const fn (*anyopaque, *anyopaque, *anyopaque) callconv(.c) ?*anyopaque =
            @ptrCast(&objc_msgSend);
        const menu = init_fn(alloc_obj, sel_registerName("initWithTitle:"), ns_title) orelse
            return null;
        send_set_bool(menu, "setAutoenablesItems:", false);
        return menu;
    }

    fn new_menu_item(
        title: []const u8,
        key_equiv: []const u8,
        action_sel: ?[*:0]const u8,
    ) ?*anyopaque {
        const cls = objc_getClass("NSMenuItem") orelse return null;
        const alloc_obj = send_obj(cls, "alloc") orelse return null;
        const ns_title = ns_string(title) orelse {
            release(alloc_obj);
            return null;
        };
        defer release(ns_title);
        const ns_key = ns_string(key_equiv) orelse {
            release(alloc_obj);
            return null;
        };
        defer release(ns_key);
        const init_fn: *const fn (
            *anyopaque,
            *anyopaque,
            *anyopaque,
            ?*anyopaque,
            *anyopaque,
        ) callconv(.c) ?*anyopaque = @ptrCast(&objc_msgSend);
        const sel_ptr: ?*anyopaque = if (action_sel) |sel| sel_registerName(sel) else null;
        return init_fn(
            alloc_obj,
            sel_registerName("initWithTitle:action:keyEquivalent:"),
            ns_title,
            sel_ptr,
            ns_key,
        );
    }

    fn build_menu_bar(roots: []const Node) ?*anyopaque {
        const bar = new_menu("") orelse return null;
        for (roots) |root| {
            append_top_level_node(bar, root);
        }
        return bar;
    }

    fn remove_managed_items(bar: *anyopaque) void {
        const count = send_isize(bar, "numberOfItems");
        var i: isize = count - 1;
        while (i >= 0) : (i -= 1) {
            const item = send_obj_isize(bar, "itemAtIndex:", i) orelse continue;
            if (send_isize(item, "tag") == MACOS_MANAGED_MENU_TAG) {
                send_set_isize(bar, "removeItemAtIndex:", i);
            }
        }
    }

    fn append_top_level_node(bar: *anyopaque, node: Node) void {
        append_node_tagged(bar, node, MACOS_MANAGED_MENU_TAG);
    }

    fn append_node(parent_menu: *anyopaque, node: Node) void {
        append_node_tagged(parent_menu, node, null);
    }

    fn append_node_tagged(parent_menu: *anyopaque, node: Node, tag_override: ?isize) void {
        switch (node.kind) {
            .separator => {
                const cls = objc_getClass("NSMenuItem") orelse return;
                const sep = send_obj(cls, "separatorItem") orelse return;
                if (tag_override) |tag| send_set_isize(sep, "setTag:", tag);
                send_set_obj(parent_menu, "addItem:", sep);
            },
            .submenu => {
                const item = new_menu_item(node.label, "", null) orelse return;
                defer release(item);
                send_set_bool(item, "setEnabled:", node.enabled);
                if (tag_override) |tag| send_set_isize(item, "setTag:", tag);
                const sub = new_menu(node.label) orelse return;
                defer release(sub);
                for (node.children) |child| {
                    append_node(sub, child);
                }
                send_set_obj(item, "setSubmenu:", sub);
                send_set_obj(parent_menu, "addItem:", item);
            },
            .action, .check => {
                const binding = macos_item_binding(node);
                const item = new_menu_item(
                    node.label,
                    binding.shortcut.key_equivalent(),
                    binding.action_sel,
                ) orelse return;
                defer release(item);
                if (binding.action_sel != null and binding.shortcut.modifier_mask != 0) {
                    send_set_usize(
                        item,
                        "setKeyEquivalentModifierMask:",
                        binding.shortcut.modifier_mask,
                    );
                }
                send_set_bool(item, "setEnabled:", binding.enabled);
                const state: isize = if (node.kind == .check and node.checked)
                    MACOS_STATE_ON
                else
                    MACOS_STATE_OFF;
                send_set_isize(item, "setState:", state);
                send_set_isize(item, "setTag:", tag_override orelse @intCast(node.command));
                send_set_obj(parent_menu, "addItem:", item);
            },
        }
    }
} else struct {
    fn release(_: *anyopaque) void {}
};

const Win32 = struct {
    pub const HMENU = *opaque {};
    pub const HWND = *anyopaque;
    const WINAPI: std.builtin.CallingConvention = if (builtin.os.tag == .windows) .winapi else .c;

    const Api = if (builtin.os.tag == .windows) struct {
        extern "user32" fn CreateMenu() callconv(WINAPI) ?HMENU;
        extern "user32" fn CreatePopupMenu() callconv(WINAPI) ?HMENU;
        extern "user32" fn AppendMenuW(
            hMenu: HMENU,
            uFlags: u32,
            uIDNewItem: usize,
            lpNewItem: ?[*:0]const u16,
        ) callconv(WINAPI) i32;
        extern "user32" fn SetMenu(hWnd: HWND, hMenu: ?HMENU) callconv(WINAPI) i32;
        extern "user32" fn DrawMenuBar(hWnd: HWND) callconv(WINAPI) i32;
        extern "user32" fn DestroyMenu(hMenu: HMENU) callconv(WINAPI) i32;

        fn create_menu() ?HMENU {
            return CreateMenu();
        }
        fn create_popup_menu() ?HMENU {
            return CreatePopupMenu();
        }
        fn append_menu_w(hmenu: HMENU, flags: u32, id: usize, text: ?[*:0]const u16) i32 {
            return AppendMenuW(hmenu, flags, id, text);
        }
        fn set_menu(hwnd: HWND, hmenu: ?HMENU) i32 {
            return SetMenu(hwnd, hmenu);
        }
        fn draw_menu_bar(hwnd: HWND) i32 {
            return DrawMenuBar(hwnd);
        }
        fn destroy_menu(hmenu: HMENU) i32 {
            return DestroyMenu(hmenu);
        }
    } else struct {
        fn create_menu() ?HMENU {
            return null;
        }
        fn create_popup_menu() ?HMENU {
            return null;
        }
        fn append_menu_w(_: HMENU, _: u32, _: usize, _: ?[*:0]const u16) i32 {
            return 0;
        }
        fn set_menu(_: HWND, _: ?HMENU) i32 {
            return 0;
        }
        fn draw_menu_bar(_: HWND) i32 {
            return 0;
        }
        fn destroy_menu(_: HMENU) i32 {
            return 0;
        }
    };

    fn set_menu(hwnd: HWND, hmenu: ?HMENU) i32 {
        return Api.set_menu(hwnd, hmenu);
    }

    fn draw_menu_bar(hwnd: HWND) i32 {
        return Api.draw_menu_bar(hwnd);
    }

    fn destroy_menu(hmenu: HMENU) i32 {
        return Api.destroy_menu(hmenu);
    }

    fn build_menu_bar(allocator: Allocator, roots: []const Node) Error!HMENU {
        const bar = Api.create_menu() orelse return error.Win32MenuCreateFailed;
        errdefer _ = Api.destroy_menu(bar);
        for (roots) |root| {
            try append_node(allocator, bar, root);
        }
        return bar;
    }

    fn append_node(allocator: Allocator, parent: HMENU, node: Node) Error!void {
        const flags = win32_item_flags(node);
        switch (node.kind) {
            .separator => {
                if (Api.append_menu_w(parent, WIN32_MF_SEPARATOR, 0, null) == 0) {
                    return error.Win32MenuAppendFailed;
                }
            },
            .submenu => {
                const popup = Api.create_popup_menu() orelse return error.Win32MenuCreateFailed;
                errdefer _ = Api.destroy_menu(popup);
                for (node.children) |child| {
                    try append_node(allocator, popup, child);
                }
                var wide: [WIN32_LABEL_WIDE_MAX]u16 = undefined;
                _ = encode_win32_utf16(node.label, &wide);
                const wide_ptr: [*:0]const u16 = @ptrCast(&wide);
                if (Api.append_menu_w(parent, flags, @intFromPtr(popup), wide_ptr) == 0) {
                    return error.Win32MenuAppendFailed;
                }
            },
            .action, .check => {
                const formatted = try format_win32_label(allocator, node.label, node.shortcut);
                defer allocator.free(formatted);
                var wide: [WIN32_LABEL_WIDE_MAX]u16 = undefined;
                _ = encode_win32_utf16(formatted, &wide);
                const wide_ptr: [*:0]const u16 = @ptrCast(&wide);
                if (Api.append_menu_w(parent, flags, node.command, wide_ptr) == 0) {
                    return error.Win32MenuAppendFailed;
                }
            },
        }
    }
};

const LinuxDbus = if (builtin.os.tag == .linux) struct {
    const Connection = opaque {};
    const ErrorStruct = extern struct {
        name: ?[*:0]const u8 = null,
        message: ?[*:0]const u8 = null,
        flags: c_uint = 0,
        padding: ?*anyopaque = null,
    };
    const BUS_SESSION: c_int = 0;

    const Lib = struct {
        error_init: *const fn (*ErrorStruct) callconv(.c) void,
        error_free: *const fn (*ErrorStruct) callconv(.c) void,
        bus_get_private: *const fn (c_int, *ErrorStruct) callconv(.c) ?*Connection,
        bus_name_has_owner: *const fn (*Connection, [*:0]const u8, *ErrorStruct) callconv(.c) u32,
        connection_set_exit_on_disconnect: *const fn (*Connection, u32) callconv(.c) void,
        connection_close: *const fn (*Connection) callconv(.c) void,
        connection_unref: *const fn (*Connection) callconv(.c) void,
    };

    const LoadState = enum(u8) { unloaded, missing, ready };
    var load_state: LoadState = .unloaded;
    var lib: Lib = undefined;

    fn load_lib() ?*const Lib {
        switch (load_state) {
            .ready => return &lib,
            .missing => return null,
            .unloaded => {},
        }
        load_state = .missing;
        var dyn = std.DynLib.open("libdbus-1.so.3") catch |err| {
            log.debug("libdbus-1.so.3 unavailable: {t}; DBusMenu inactive", .{err});
            return null;
        };
        inline for (@typeInfo(Lib).@"struct".field_names) |field| {
            const symbol: [:0]const u8 = "dbus_" ++ field;
            @field(lib, field) = dyn.lookup(@FieldType(Lib, field), symbol) orelse {
                dyn.close();
                return null;
            };
        }
        load_state = .ready;
        return &lib;
    }

    fn registrar_available() bool {
        const l = load_lib() orelse return false;
        var err: ErrorStruct = .{};
        l.error_init(&err);
        defer l.error_free(&err);

        const conn = l.bus_get_private(BUS_SESSION, &err) orelse return false;
        l.connection_set_exit_on_disconnect(conn, 0);
        defer {
            l.connection_close(conn);
            l.connection_unref(conn);
        }

        const has_canonical = l.bus_name_has_owner(
            conn,
            "com.canonical.AppMenu.Registrar",
            &err,
        );
        if (err.name != null) l.error_free(&err);
        return has_canonical != 0;
    }
} else struct {
    fn registrar_available() bool {
        return false;
    }
};

// ---------------------------------------------------------------------------
// Tests (runnable on macOS and every host via `zig build gui_test -Dui=gui`)
// ---------------------------------------------------------------------------

test "native_menu: Backend.native matches host OS" {
    const expected: Backend = switch (builtin.os.tag) {
        .macos => .macos_nsmenu,
        .windows => .windows_win32,
        .linux => .linux_dbus_menu,
        else => .noop,
    };
    try std.testing.expectEqual(expected, Backend.native());
}

test "native_menu: shortcut parsing and cross-OS accelerator formatting" {
    const alloc = std.testing.allocator;

    const p1 = parse_shortcut("Ctrl+Shift+P");
    try std.testing.expect(p1.ctrl);
    try std.testing.expect(p1.shift);
    try std.testing.expect(!p1.alt);
    try std.testing.expect(!p1.cmd);
    try std.testing.expectEqualStrings("P", p1.key);

    const mac_cmd = format_macos_shortcut("Cmd+Shift+P");
    try std.testing.expectEqualStrings("p", mac_cmd.key_equivalent());
    try std.testing.expectEqual(MACOS_MOD_COMMAND | MACOS_MOD_SHIFT, mac_cmd.modifier_mask);

    const mac_ctrl = format_macos_shortcut("Ctrl+Alt+Enter");
    try std.testing.expectEqualStrings("\r", mac_ctrl.key_equivalent());
    try std.testing.expectEqual(MACOS_MOD_CONTROL | MACOS_MOD_OPTION, mac_ctrl.modifier_mask);

    const mac_primary = format_macos_shortcut("Primary+S");
    try std.testing.expectEqualStrings("s", mac_primary.key_equivalent());
    try std.testing.expectEqual(MACOS_MOD_COMMAND, mac_primary.modifier_mask);

    const win_label = try format_win32_label(alloc, "Save As...", "Cmd+Shift+S");
    defer alloc.free(win_label);
    try std.testing.expectEqualStrings("Save As...\tCtrl+Shift+S", win_label);

    var wide: [WIN32_LABEL_WIDE_MAX]u16 = undefined;
    const wide_len = encode_win32_utf16(win_label, &wide);
    try std.testing.expectEqual(win_label.len, wide_len);
    try std.testing.expectEqual(@as(u16, 0), wide[wide_len]);

    var dbus_out: Io.Writer.Allocating = .init(alloc);
    defer dbus_out.deinit();
    try write_dbus_shortcut(&dbus_out.writer, "Ctrl+Shift+P");
    try std.testing.expectEqualStrings("[[\"Control\",\"Shift\",\"p\"]]", dbus_out.written());

    var gtk_out: Io.Writer.Allocating = .init(alloc);
    defer gtk_out.deinit();
    try write_gtk_accel(&gtk_out.writer, "Ctrl+Alt+S");
    try std.testing.expectEqualStrings("<Control><Alt>s", gtk_out.written());
}

test "native_menu: format_menu_plan converts Titan MenuDescriptor across all 3 OS backends" {
    const alloc = std.testing.allocator;
    const menus = [_]Menu{
        .{
            .label = "File",
            .items = &.{
                .{ .label = "New", .command = 101, .shortcut = "Ctrl+N", .kind = .action },
                .{ .label = "Save", .command = 102, .shortcut = "Ctrl+S", .disabled = true },
                .{ .kind = .separator },
                .{
                    .label = "Auto Save",
                    .command = 103,
                    .kind = .check,
                    .checked = true,
                },
            },
        },
        .{
            .label = "View",
            .disabled = true,
            .items = &.{
                .{ .label = "Word Wrap", .command = 201, .kind = .check, .checked = false },
            },
        },
    };
    var desc_buf: [16]MenuDescriptor = undefined;
    const descs = try app_menu_bar.describe(&menus, &desc_buf);

    const mac_plan = try format_menu_plan(alloc, .macos_nsmenu, descs);
    defer alloc.free(mac_plan);
    try std.testing.expect(std.mem.indexOf(u8, mac_plan, "backend=macos_nsmenu") != null);
    try std.testing.expect(
        std.mem.indexOf(u8, mac_plan, "NSMenu title=\"File\" enabled=true") != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, mac_plan, "NSMenuItem.separator") != null);
    try std.testing.expect(std.mem.indexOf(u8, mac_plan, "title=\"Save\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, mac_plan, "enabled=false") != null);
    try std.testing.expect(std.mem.indexOf(u8, mac_plan, "title=\"Auto Save\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, mac_plan, "state=1") != null);

    const win_plan = try format_menu_plan(alloc, .windows_win32, descs);
    defer alloc.free(win_plan);
    try std.testing.expect(std.mem.indexOf(u8, win_plan, "backend=windows_win32") != null);
    try std.testing.expect(std.mem.indexOf(u8, win_plan, "label=\"New\\tCtrl+N\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, win_plan, "SEPARATOR") != null);
    try std.testing.expect(std.mem.indexOf(u8, win_plan, "cmd=103 flags=0x8") != null);
    try std.testing.expect(std.mem.indexOf(u8, win_plan, "cmd=102 flags=0x3") != null);

    const linux_plan = try format_menu_plan(alloc, .linux_dbus_menu, descs);
    defer alloc.free(linux_plan);
    try std.testing.expect(std.mem.indexOf(u8, linux_plan, "backend=linux_dbus_menu") != null);
    try std.testing.expect(std.mem.indexOf(u8, linux_plan, "children-display=\"submenu\"") != null);
    try std.testing.expect(
        std.mem.indexOf(u8, linux_plan, "toggle-type=\"checkmark\" toggle-state=1") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, linux_plan, "shortcut=[[\"Control\",\"n\"]]") != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, linux_plan, "gtk=\"<Control>n\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, linux_plan, "type=\"separator\"") != null);

    const noop_plan = try format_menu_plan(alloc, .noop, descs);
    defer alloc.free(noop_plan);
    try std.testing.expectEqualStrings("backend=noop\nnoop\n", noop_plan);
}

test "native_menu: nested submenus, separators, disabled, and checked states" {
    const alloc = std.testing.allocator;
    const nested = [_]Node{
        .{
            .kind = .submenu,
            .label = "File",
            .enabled = true,
            .children = &.{
                .{
                    .kind = .submenu,
                    .label = "Open Recent",
                    .enabled = true,
                    .children = &.{
                        .{ .kind = .action, .label = "project.zig", .command = 301 },
                        .{ .kind = .separator },
                        .{
                            .kind = .action,
                            .label = "Clear List",
                            .command = 302,
                            .enabled = false,
                        },
                    },
                },
                .{
                    .kind = .check,
                    .label = "Trim Spaces",
                    .command = 303,
                    .shortcut = "Alt+Shift+T",
                    .checked = true,
                },
            },
        },
    };

    try std.testing.expectEqual(@as(usize, 6), count_nodes(&nested));

    const mac_plan = try format_tree_plan(alloc, .macos_nsmenu, &nested);
    defer alloc.free(mac_plan);
    try std.testing.expect(
        std.mem.indexOf(u8, mac_plan, "  NSMenu title=\"Open Recent\" enabled=true") != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, mac_plan, "    NSMenuItem.separator") != null);
    try std.testing.expect(std.mem.indexOf(u8, mac_plan, "title=\"Clear List\"") != null);

    const win_plan = try format_tree_plan(alloc, .windows_win32, &nested);
    defer alloc.free(win_plan);
    try std.testing.expect(
        std.mem.indexOf(u8, win_plan, "  HMENU.CreatePopupMenu label=\"Open Recent\"") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, win_plan, "label=\"Trim Spaces\\tAlt+Shift+T\"") != null,
    );

    const linux_plan = try format_tree_plan(alloc, .linux_dbus_menu, &nested);
    defer alloc.free(linux_plan);
    const submenu_tag = "label=\"Open Recent\" children-display=\"submenu\"";
    try std.testing.expect(std.mem.indexOf(u8, linux_plan, submenu_tag) != null);
    try std.testing.expect(
        std.mem.indexOf(u8, linux_plan, "shortcut=[[\"Alt\",\"Shift\",\"t\"]]") != null,
    );
}

test "native_menu: win32 flags, utf16 bounds, and utf8 sanitization" {
    try std.testing.expectEqual(
        WIN32_MF_SEPARATOR,
        win32_item_flags(.{ .kind = .separator }),
    );
    try std.testing.expectEqual(
        WIN32_MF_STRING | WIN32_MF_POPUP,
        win32_item_flags(.{ .kind = .submenu, .enabled = true }),
    );
    try std.testing.expectEqual(
        WIN32_MF_STRING | WIN32_MF_GRAYED | WIN32_MF_DISABLED | WIN32_MF_CHECKED,
        win32_item_flags(.{ .kind = .check, .enabled = false, .checked = true }),
    );

    // Surrogate pair (U+1F680) must not split across a tight UTF-16 buffer.
    var tiny_wide: [3]u16 = undefined;
    const n = encode_win32_utf16("A\xf0\x9f\x9a\x80", &tiny_wide);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(u16, 'A'), tiny_wide[0]);
    try std.testing.expectEqual(@as(u16, 0), tiny_wide[1]);

    // Invalid UTF-8 and NUL bytes are sanitized safely for Linux DBusMenu.
    var safe_buf: [32]u8 = undefined;
    const safe = sanitize_utf8_label("Open\x00\xffFile", &safe_buf);
    try std.testing.expectEqualStrings("Open?File", safe);
    try std.testing.expect(std.unicode.utf8ValidateSlice(safe));
}

test "native_menu: headless bridge suppresses OS calls across all backends" {
    const alloc = std.testing.allocator;
    const menus = [_]Menu{
        .{
            .label = "Edit",
            .items = &.{
                .{ .label = "Copy", .command = 10, .shortcut = "Ctrl+C" },
            },
        },
    };
    var desc_buf: [8]MenuDescriptor = undefined;
    const descs = try app_menu_bar.describe(&menus, &desc_buf);

    inline for (.{
        Backend.macos_nsmenu,
        Backend.windows_win32,
        Backend.linux_dbus_menu,
        Backend.noop,
    }) |backend| {
        var bridge = Bridge.init(backend, true);
        defer bridge.deinit(alloc);
        const res = try bridge.sync_descriptors(alloc, descs, null);
        try std.testing.expectEqual(backend, res.backend);
        try std.testing.expectEqual(@as(usize, 2), res.items_synced);
        if (backend == .noop) {
            try std.testing.expectEqual(SyncStatus.noop, res.status);
        } else {
            try std.testing.expectEqual(SyncStatus.suppressed_headless, res.status);
        }
    }
}
test "native_menu: env_is_headless parity via is_headless_from_env" {
    try std.testing.expect(!is_headless_from_env(.macos, .{}));
    try std.testing.expect(!is_headless_from_env(.windows, .{}));
    try std.testing.expect(is_headless_from_env(.macos, .{ .ymir_headless = "1" }));
    try std.testing.expect(is_headless_from_env(.windows, .{ .ci = "true" }));
    try std.testing.expect(is_headless_from_env(.linux, .{}));
    try std.testing.expect(!is_headless_from_env(.linux, .{ .display = ":0" }));
    try std.testing.expect(!is_headless_from_env(.linux, .{ .wayland_display = "wayland-0" }));
    try std.testing.expect(is_headless_from_env(.linux, .{ .display = ":0", .ci = "1" }));
}

test "native_menu: default Ymir menu descriptors sync cleanly in headless mode" {
    const alloc = std.testing.allocator;
    var desc_buf: [DEFAULT_YMIR_DESCRIPTORS_MAX]MenuDescriptor = undefined;
    const descs = try describe_default_menus(&desc_buf);
    try std.testing.expect(descs.len >= 14);

    var bridge = Bridge.init(Backend.native(), true);
    defer bridge.deinit(alloc);

    const res = try bridge.sync_descriptors(alloc, descs, null);
    try std.testing.expectEqual(Backend.native(), res.backend);
    try std.testing.expectEqual(descs.len, res.items_synced);
    if (Backend.native() == .noop) {
        try std.testing.expectEqual(SyncStatus.noop, res.status);
    } else {
        try std.testing.expectEqual(SyncStatus.suppressed_headless, res.status);
    }
}

test "native_menu: macOS selector and item binding prevent Cmd+W and in-app shortcut interception" {
    // Only Quit maps to AppKit's standard `terminate:` selector.
    const quit_sel = macos_standard_selector(Command.quit.id()) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("terminate:", std.mem.span(quit_sel));

    const quit_binding = macos_item_binding(.{
        .kind = .action,
        .label = "Quit",
        .shortcut = "Primary+Q",
        .command = Command.quit.id(),
        .enabled = true,
    });
    try std.testing.expect(quit_binding.action_sel != null);
    try std.testing.expectEqualStrings("q", quit_binding.shortcut.key_equivalent());
    try std.testing.expectEqual(MACOS_MOD_COMMAND, quit_binding.shortcut.modifier_mask);
    try std.testing.expect(quit_binding.enabled);

    // Close Window (Cmd+W) and all in-app commands must NOT bind selectors or key equivalents
    // in NSMenu, so AppKit's performKeyEquivalent: never steals them from SDL3.
    const in_app_cases = [_]struct { cmd: Command, label: []const u8, shortcut: []const u8 }{
        .{ .cmd = .close_window, .label = "Close Window", .shortcut = "Primary+W" },
        .{ .cmd = .new_session, .label = "New Session", .shortcut = "Primary+Shift+N" },
        .{ .cmd = .copy, .label = "Copy", .shortcut = "Primary+C" },
        .{ .cmd = .paste, .label = "Paste", .shortcut = "Primary+V" },
        .{ .cmd = .select_all, .label = "Select All", .shortcut = "Primary+A" },
        .{ .cmd = .toggle_sidebar, .label = "Toggle Sidebar", .shortcut = "Primary+B" },
        .{ .cmd = .toggle_right_panel, .label = "Toggle Right Panel", .shortcut = "Primary+D" },
        .{ .cmd = .command_palette, .label = "Command Palette", .shortcut = "Primary+K" },
        .{ .cmd = .settings, .label = "Settings", .shortcut = "Primary+," },
    };
    for (in_app_cases) |case| {
        try std.testing.expect(macos_standard_selector(case.cmd.id()) == null);
        const binding = macos_item_binding(.{
            .kind = .action,
            .label = case.label,
            .shortcut = case.shortcut,
            .command = case.cmd.id(),
            .enabled = true,
        });
        try std.testing.expect(binding.action_sel == null);
        try std.testing.expectEqualStrings("", binding.shortcut.key_equivalent());
        try std.testing.expectEqual(@as(usize, 0), binding.shortcut.modifier_mask);
        try std.testing.expect(!binding.enabled);
    }
}
