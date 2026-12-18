//! Linux AT-SPI2 backend for `a11y_platform`: maps the `ymui.a11y` tree onto AT-SPI2 roles,
//! state sets, object paths and `org.a11y.atspi.*` interfaces, and talks to the accessibility
//! bus through `libdbus-1.so.3`, loaded at run time with `std.DynLib`.
//!
//! Native Zig over AccessKit-C. AccessKit's C binding would add a Rust (cargo) build and a
//! prebuilt C library per target to a repository whose build and code are Zig only (user
//! decision 2026-12-02). The native path needs no build dependency at all: `libdbus-1.so.3` is on
//! every desktop that runs a screen reader, it is opened only on Linux at run time, and when it
//! or the accessibility bus is absent the backend is a no-op. It cross-compiles from macOS with
//! the rest of the GUI, and the bridge's O(1) short-circuit stays allocation-free while no
//! assistive technology is active, as on macOS and Windows. The cost is the D-Bus code here: a
//! fixed set of AT-SPI2 methods, signals and properties that this file owns.

const std = @import("std");
const builtin = @import("builtin");
const ymui = @import("ymui");
const paint = @import("paint.zig");

const assert = std.debug.assert;
const a11y = ymui.a11y;
const Id = ymui.Id;

/// The AT-SPI2 roles (`AtspiRole` in at-spi2-core) that the `ymui` roles map onto.
pub const AtSpiRole = enum(u32) {
    alert = 2,
    check_box = 7,
    combo_box = 11,
    dialog = 16,
    image = 27,
    label = 29,
    list = 31,
    list_item = 32,
    menu = 33,
    menu_item = 35,
    page_tab = 37,
    panel = 39,
    progress_bar = 42,
    push_button = 43,
    radio_button = 44,
    slider = 51,
    status_bar = 54,
    table = 55,
    table_cell = 56,
    toggle_button = 62,
    tree = 65,
    unknown = 67,
    application = 75,
    entry = 79,
    heading = 83,
    link = 88,
    table_row = 90,
    tree_item = 91,
    grouping = 99,

    /// The role name that `Accessible.GetRoleName` returns (at-spi2-core's names).
    pub fn role_name(role: AtSpiRole) [:0]const u8 {
        return switch (role) {
            .alert => "alert",
            .check_box => "check box",
            .combo_box => "combo box",
            .dialog => "dialog",
            .image => "image",
            .label => "label",
            .list => "list",
            .list_item => "list item",
            .menu => "menu",
            .menu_item => "menu item",
            .page_tab => "page tab",
            .panel => "panel",
            .progress_bar => "progress bar",
            .push_button => "push button",
            .radio_button => "radio button",
            .slider => "slider",
            .status_bar => "status bar",
            .table => "table",
            .table_cell => "table cell",
            .toggle_button => "toggle button",
            .tree => "tree",
            .unknown => "unknown",
            .application => "application",
            .entry => "entry",
            .heading => "heading",
            .link => "link",
            .table_row => "table row",
            .tree_item => "tree item",
            .grouping => "grouping",
        };
    }
};

/// Maps a closed `ymui.a11y.Role` onto its AT-SPI2 role.
pub fn map_role(role: a11y.Role) AtSpiRole {
    return switch (role) {
        .none => .unknown,
        .button => .push_button,
        .toggle => .toggle_button,
        .list_item => .list_item,
        .segmented => .grouping,
        .text_field => .entry,
        .group => .panel,
        .text => .label,
        .link => .link,
        .choice => .combo_box,
        .checkbox => .check_box,
        .radio => .radio_button,
        .slider => .slider,
        .tab => .page_tab,
        .menu => .menu,
        .menu_item => .menu_item,
        .dialog => .dialog,
        .heading => .heading,
        .image => .image,
        .table => .table,
        .row => .table_row,
        .cell => .table_cell,
        .tree_item => .tree_item,
        .progress => .progress_bar,
        .status => .status_bar,
    };
}

/// The AT-SPI2 states (`AtspiStateType`) this backend reports; the value is the bit index in
/// the 64-bit state set that `Accessible.GetState` returns as two 32-bit words.
pub const AtSpiState = enum(u6) {
    busy = 3,
    checked = 4,
    editable = 7,
    enabled = 8,
    expandable = 9,
    expanded = 10,
    focusable = 11,
    focused = 12,
    modal = 16,
    selectable = 22,
    selected = 23,
    sensitive = 24,
    showing = 25,
    visible = 30,
    invalid_entry = 36,
    checkable = 41,
    read_only = 43,
};

pub const StateSet = std.EnumSet(AtSpiState);

/// The AT-SPI2 state set of one node.
pub fn states_of(node: a11y.Node) StateSet {
    var set: StateSet = .empty;
    set.insert(.visible);
    set.insert(.showing);
    if (!node.state.disabled) {
        set.insert(.enabled);
        set.insert(.sensitive);
    }
    if (is_focusable(node.role) and !node.state.disabled) set.insert(.focusable);
    if (node.state.focused) set.insert(.focused);
    if (node.state.selected) set.insert(.selected);
    if (node.state.invalid) set.insert(.invalid_entry);
    if (node.state.expanded) {
        set.insert(.expandable);
        set.insert(.expanded);
    }
    switch (node.role) {
        .toggle, .checkbox, .radio => {
            set.insert(.checkable);
            if (node.state.on) set.insert(.checked);
        },
        .tab, .list_item, .menu_item, .row, .cell => set.insert(.selectable),
        .tree_item, .choice => {
            set.insert(.selectable);
            set.insert(.expandable);
        },
        .text_field => set.insert(.editable),
        .text, .heading, .status, .image => set.insert(.read_only),
        .progress => set.insert(.busy),
        .dialog => set.insert(.modal),
        .none,
        .button,
        .segmented,
        .group,
        .link,
        .slider,
        .menu,
        .table,
        => {},
    }
    return set;
}

/// The state set as `Accessible.GetState` sends it: two 32-bit words, low word first.
pub fn state_words(set: StateSet) [2]u32 {
    var bits: u64 = 0;
    var it = set.iterator();
    while (it.next()) |state| bits |= @as(u64, 1) << @backingInt(state);
    return .{ @truncate(bits), @truncate(bits >> 32) };
}

fn is_focusable(role: a11y.Role) bool {
    return switch (role) {
        .button,
        .toggle,
        .list_item,
        .text_field,
        .link,
        .choice,
        .checkbox,
        .radio,
        .slider,
        .tab,
        .menu_item,
        .tree_item,
        .cell,
        => true,
        .none,
        .segmented,
        .group,
        .text,
        .menu,
        .dialog,
        .heading,
        .image,
        .table,
        .row,
        .progress,
        .status,
        => false,
    };
}

/// The `org.a11y.atspi` D-Bus interfaces an object can expose.
pub const Interface = enum(u8) {
    accessible,
    component,
    text,
    value,
    action,

    pub fn dbus_name(interface: Interface) [:0]const u8 {
        return switch (interface) {
            .accessible => "org.a11y.atspi.Accessible",
            .component => "org.a11y.atspi.Component",
            .text => "org.a11y.atspi.Text",
            .value => "org.a11y.atspi.Value",
            .action => "org.a11y.atspi.Action",
        };
    }
};

pub const InterfaceSet = std.EnumSet(Interface);

/// The interfaces an object of `role` exposes: every object is an Accessible with a Component
/// (its extents); text holders add Text, ranges add Value, controls add Action.
pub fn interfaces_of(role: a11y.Role) InterfaceSet {
    var set: InterfaceSet = .initMany(&.{ .accessible, .component });
    switch (role) {
        .text_field, .text, .heading, .status, .link => set.insert(.text),
        .slider, .progress => set.insert(.value),
        .none, .segmented, .group, .menu, .dialog, .image, .table, .row => {},
        .button,
        .toggle,
        .list_item,
        .choice,
        .checkbox,
        .radio,
        .tab,
        .menu_item,
        .cell,
        .tree_item,
        => {},
    }
    switch (role) {
        .button,
        .toggle,
        .list_item,
        .link,
        .choice,
        .checkbox,
        .radio,
        .tab,
        .menu_item,
        .tree_item,
        => set.insert(.action),
        .none,
        .segmented,
        .text_field,
        .group,
        .text,
        .slider,
        .menu,
        .dialog,
        .heading,
        .image,
        .table,
        .row,
        .cell,
        .progress,
        .status,
        => {},
    }
    return set;
}

/// The application's root object, where the AT-SPI registry embeds it.
pub const ROOT_PATH = "/org/a11y/atspi/accessible/root";
/// The AT-SPI null reference path: the root's parent before the registry desktop is known.
pub const NULL_PATH = "/org/a11y/atspi/null";
/// Bytes of one name that the bus carries.
pub const TEXT_BYTES_MAX = 256;

/// `text` as a D-Bus string in `buffer`: cut at a codepoint and at a NUL, and empty when it is
/// not UTF-8 (libdbus refuses such a string).
pub fn dbus_text(buffer: *[TEXT_BYTES_MAX:0]u8, text: []const u8) [:0]const u8 {
    const kept = paint.utf8_prefix(text, buffer.len);
    if (!std.unicode.utf8ValidateSlice(kept)) {
        buffer[0] = 0;
        return buffer[0..0 :0];
    }
    @memcpy(buffer[0..kept.len], kept);
    buffer[kept.len] = 0;
    return buffer[0..kept.len :0];
}
/// Every node is an object under this path, named by its `ymui` id.
pub const OBJECT_PATH_PREFIX = "/org/ymir/a11y/accessible/";
pub const OBJECT_PATH_BYTES_MAX = OBJECT_PATH_PREFIX.len + 20 + 1;

/// The D-Bus object path of the node with `id`.
pub fn object_path(buffer: *[OBJECT_PATH_BYTES_MAX]u8, id: Id) [:0]const u8 {
    assert(id != .none);
    return std.mem.printSentinel(buffer, OBJECT_PATH_PREFIX ++ "{d}", .{@backingInt(id)}, 0) catch
        unreachable; // A u64 has at most 20 digits: the buffer always fits.
}

/// The object an incoming path names.
pub const PathTarget = union(enum) {
    root,
    node: Id,
};

pub const PathError = error{UnknownObject};

/// Decodes an object path from the bus: the root, or a node id.
pub fn parse_object_path(path: []const u8) PathError!PathTarget {
    if (std.mem.eql(u8, path, ROOT_PATH)) return .root;
    if (!std.mem.startsWith(u8, path, OBJECT_PATH_PREFIX)) return error.UnknownObject;
    const digits = path[OBJECT_PATH_PREFIX.len..];
    const raw = std.fmt.parseInt(u64, digits, 10) catch return error.UnknownObject;
    if (raw == 0) return error.UnknownObject;
    return .{ .node = @fromBackingInt(raw) };
}

/// The `org.a11y.atspi.Event.Object` signal members this backend emits.
pub const Member = enum(u8) {
    children_changed,
    property_change,
    state_changed,
    bounds_changed,
    text_changed,

    pub fn dbus_name(member: Member) [:0]const u8 {
        return switch (member) {
            .children_changed => "ChildrenChanged",
            .property_change => "PropertyChange",
            .state_changed => "StateChanged",
            .bounds_changed => "BoundsChanged",
            .text_changed => "TextChanged",
        };
    }
};

/// The detail string (first signal argument) of a signal.
pub const Detail = enum(u8) {
    none,
    add,
    remove,
    accessible_name,
    accessible_value,
    focused,
    checked,
    selected,
    expanded,
    enabled,
    invalid_entry,
    insert,

    pub fn dbus_name(detail: Detail) [:0]const u8 {
        return switch (detail) {
            .none => "",
            .add => "add",
            .remove => "remove",
            .accessible_name => "accessible-name",
            .accessible_value => "accessible-value",
            .focused => "focused",
            .checked => "checked",
            .selected => "selected",
            .expanded => "expanded",
            .enabled => "enabled",
            .invalid_entry => "invalid-entry",
            .insert => "insert",
        };
    }
};

/// One AT-SPI2 object event: `member` with `detail`, and `detail1` (a state's new value or a
/// child's index).
pub const AtSpiSignal = struct {
    member: Member,
    detail: Detail = .none,
    detail1: i32 = 0,
};

/// Maps a semantic tree diff event onto the AT-SPI2 signal to emit.
pub fn map_event(ev: a11y.Event) AtSpiSignal {
    return switch (ev) {
        .added => |e| .{
            .member = .children_changed,
            .detail = .add,
            .detail1 = @intCast(@min(e.index, std.math.maxInt(i32))),
        },
        .removed => .{ .member = .children_changed, .detail = .remove },
        .moved => .{ .member = .children_changed, .detail = .add },
        .name_changed => .{ .member = .property_change, .detail = .accessible_name },
        .value_changed => |e| switch (e.role) {
            .text_field => .{ .member = .text_changed, .detail = .insert },
            else => .{ .member = .property_change, .detail = .accessible_value },
        },
        .state_changed => |e| state_signal(e.old, e.new),
        .focus_changed => .{ .member = .state_changed, .detail = .focused, .detail1 = 1 },
        .bounds_changed => .{ .member = .bounds_changed },
    };
}

fn state_signal(old: a11y.State, new: a11y.State) AtSpiSignal {
    const flag = struct {
        fn of(value: bool) i32 {
            return @intFromBool(value);
        }
    }.of;
    // A focus move also comes as its own `focus_changed` event: report the other states first.
    if (old.on != new.on) {
        return .{ .member = .state_changed, .detail = .checked, .detail1 = flag(new.on) };
    }
    if (old.selected != new.selected) {
        return .{ .member = .state_changed, .detail = .selected, .detail1 = flag(new.selected) };
    }
    if (old.expanded != new.expanded) {
        return .{ .member = .state_changed, .detail = .expanded, .detail1 = flag(new.expanded) };
    }
    if (old.invalid != new.invalid) {
        const set = flag(new.invalid);
        return .{ .member = .state_changed, .detail = .invalid_entry, .detail1 = set };
    }
    if (old.focused != new.focused) {
        return .{ .member = .state_changed, .detail = .focused, .detail1 = flag(new.focused) };
    }
    return .{ .member = .state_changed, .detail = .enabled, .detail1 = flag(!new.disabled) };
}

/// True when a screen reader or another assistive technology has turned AT-SPI on
/// (`org.a11y.Status.IsEnabled` or `ScreenReaderEnabled` on the session bus). False when
/// `libdbus-1.so.3` or the session bus is absent, and on every other OS.
pub fn is_assistive_active() bool {
    return Dbus.is_assistive_active();
}

/// The connection to the accessibility bus of one window. Opened on the first event while an
/// assistive technology is active; a failed open is not tried again.
pub const Bus = struct {
    link: Dbus.Link = .{},

    pub fn deinit(bus: *Bus) void {
        bus.link.close();
        bus.* = .{};
    }

    /// Emits `signal` for the node `target`, then answers the queued AT-SPI method calls from
    /// `tree`. `tree` is read only during this call.
    pub fn dispatch(bus: *Bus, tree: *const a11y.Tree, target: Id, signal: AtSpiSignal) void {
        bus.link.emit(target, signal);
        bus.link.serve(tree);
    }

    /// Answers the queued AT-SPI method calls from `tree` (read only during this call).
    pub fn serve(bus: *Bus, tree: *const a11y.Tree) void {
        bus.link.serve(tree);
    }
};

const Dbus = if (builtin.os.tag == .linux) struct {
    const log = std.log.scoped(.a11y_linux);

    const Connection = opaque {};
    const Message = opaque {};
    const PendingCall = opaque {};

    /// `DBusError`: two strings, a word of flag bits and a pointer.
    const Error = extern struct {
        name: ?[*:0]const u8 = null,
        message: ?[*:0]const u8 = null,
        flags: c_uint = 0,
        padding: ?*anyopaque = null,
    };

    /// `DBusMessageIter` is 72 bytes on LP64 targets; this storage is larger and aligned.
    const Iter = extern struct {
        storage: [12]u64 = @splat(0),
    };

    const BUS_SESSION: c_int = 0;
    const MESSAGE_METHOD_CALL: c_int = 1;
    const TYPE_BOOLEAN: c_int = 'b';
    const TYPE_INT32: c_int = 'i';
    const TYPE_UINT32: c_int = 'u';
    const TYPE_STRING: c_int = 's';
    const TYPE_OBJECT_PATH: c_int = 'o';
    const TYPE_VARIANT: c_int = 'v';
    const TYPE_ARRAY: c_int = 'a';
    const TYPE_STRUCT: c_int = 'r';
    const TYPE_DICT_ENTRY: c_int = 'e';

    const CALL_TIMEOUT_MS: c_int = 100;
    const MESSAGES_PER_FRAME_MAX = 64;
    const DISPATCH_DATA_REMAINS: c_int = 0;
    /// Failed connects to the session bus before the status poll stops trying.
    const SESSION_ATTEMPTS_MAX = 3;
    const STATUS_TIMEOUT_MS: c_int = 1000;
    /// The `org.a11y.Status` properties whose `true` means a screen reader is on.
    const STATUS_PROPERTIES = [_][*:0]const u8{ "ScreenReaderEnabled", "IsEnabled" };

    /// The libdbus functions in use; each field is `dbus_<name>`.
    const Lib = struct {
        error_init: *const fn (*Error) callconv(.c) void,
        error_free: *const fn (*Error) callconv(.c) void,
        bus_get_private: *const fn (c_int, *Error) callconv(.c) ?*Connection,
        bus_register: *const fn (*Connection, *Error) callconv(.c) u32,
        bus_get_unique_name: *const fn (*Connection) callconv(.c) ?[*:0]const u8,
        connection_open_private: *const fn ([*:0]const u8, *Error) callconv(.c) ?*Connection,
        connection_set_exit_on_disconnect: *const fn (*Connection, u32) callconv(.c) void,
        connection_close: *const fn (*Connection) callconv(.c) void,
        connection_unref: *const fn (*Connection) callconv(.c) void,
        connection_send: *const fn (*Connection, *Message, ?*u32) callconv(.c) u32,
        connection_send_with_reply_and_block: *const fn (
            *Connection,
            *Message,
            c_int,
            *Error,
        ) callconv(.c) ?*Message,
        connection_flush: *const fn (*Connection) callconv(.c) void,
        connection_read_write: *const fn (*Connection, c_int) callconv(.c) u32,
        connection_send_with_reply: *const fn (
            *Connection,
            *Message,
            *?*PendingCall,
            c_int,
        ) callconv(.c) u32,
        connection_get_is_connected: *const fn (*Connection) callconv(.c) u32,
        connection_dispatch: *const fn (*Connection) callconv(.c) c_int,
        pending_call_get_completed: *const fn (*PendingCall) callconv(.c) u32,
        pending_call_steal_reply: *const fn (*PendingCall) callconv(.c) ?*Message,
        pending_call_cancel: *const fn (*PendingCall) callconv(.c) void,
        pending_call_unref: *const fn (*PendingCall) callconv(.c) void,
        connection_pop_message: *const fn (*Connection) callconv(.c) ?*Message,
        message_new_method_call: *const fn (
            ?[*:0]const u8,
            [*:0]const u8,
            ?[*:0]const u8,
            [*:0]const u8,
        ) callconv(.c) ?*Message,
        message_new_signal: *const fn (
            [*:0]const u8,
            [*:0]const u8,
            [*:0]const u8,
        ) callconv(.c) ?*Message,
        message_new_method_return: *const fn (*Message) callconv(.c) ?*Message,
        message_new_error: *const fn (
            *Message,
            [*:0]const u8,
            ?[*:0]const u8,
        ) callconv(.c) ?*Message,
        message_unref: *const fn (*Message) callconv(.c) void,
        message_get_type: *const fn (*Message) callconv(.c) c_int,
        message_get_path: *const fn (*Message) callconv(.c) ?[*:0]const u8,
        message_get_member: *const fn (*Message) callconv(.c) ?[*:0]const u8,
        message_iter_init: *const fn (*Message, *Iter) callconv(.c) u32,
        message_iter_init_append: *const fn (*Message, *Iter) callconv(.c) void,
        message_iter_append_basic: *const fn (*Iter, c_int, *const anyopaque) callconv(.c) u32,
        message_iter_open_container: *const fn (
            *Iter,
            c_int,
            ?[*:0]const u8,
            *Iter,
        ) callconv(.c) u32,
        message_iter_close_container: *const fn (*Iter, *Iter) callconv(.c) u32,
        message_iter_get_arg_type: *const fn (*Iter) callconv(.c) c_int,
        message_iter_get_basic: *const fn (*Iter, *anyopaque) callconv(.c) void,
        message_iter_recurse: *const fn (*Iter, *Iter) callconv(.c) void,
        message_iter_next: *const fn (*Iter) callconv(.c) u32,
    };

    const LoadState = enum(u8) { unloaded, missing, ready };

    // The library is opened once per process and never closed: its functions stay valid for
    // the session connection below. A GUI frame runs on one thread.
    var load_state: LoadState = .unloaded;
    var lib: Lib = undefined;
    var session: ?*Connection = null;
    var session_attempts: u32 = 0;
    /// The status reads in flight, one per `STATUS_PROPERTIES` entry; the poll never blocks.
    var status_calls: [STATUS_PROPERTIES.len]?*PendingCall = @splat(null);
    var status_answers: [STATUS_PROPERTIES.len]bool = @splat(false);

    fn library() ?*const Lib {
        switch (load_state) {
            .ready => return &lib,
            .missing => return null,
            .unloaded => {},
        }
        load_state = .missing;
        var dynamic = std.DynLib.open("libdbus-1.so.3") catch |err| {
            log.debug("libdbus-1.so.3: {t}; AT-SPI is off", .{err});
            return null;
        };
        inline for (@typeInfo(Lib).@"struct".field_names) |field| {
            const symbol: [:0]const u8 = "dbus_" ++ field;
            @field(lib, field) = dynamic.lookup(@FieldType(Lib, field), symbol) orelse {
                log.warn("libdbus-1.so.3 has no {s}; AT-SPI is off", .{symbol});
                dynamic.close();
                return null;
            };
        }
        load_state = .ready;
        return &lib;
    }

    fn drop_error(l: *const Lib, err: *Error, what: []const u8) void {
        if (err.name) |name| {
            log.debug("{s}: {s}", .{ what, std.mem.span(name) });
            l.error_free(err);
        }
    }

    fn session_bus(l: *const Lib) ?*Connection {
        if (session) |conn| return conn;
        if (session_attempts >= SESSION_ATTEMPTS_MAX) return null;
        session_attempts += 1;
        var err: Error = .{};
        l.error_init(&err);
        const conn = l.bus_get_private(BUS_SESSION, &err) orelse {
            drop_error(l, &err, "session bus");
            return null;
        };
        l.connection_set_exit_on_disconnect(conn, 0);
        session = conn;
        session_attempts = 0;
        return conn;
    }

    /// Ends the session connection after a disconnect; the next poll connects again.
    fn drop_session(l: *const Lib) void {
        for (&status_calls, &status_answers) |*slot, *flag| {
            if (slot.*) |pending| {
                l.pending_call_cancel(pending);
                l.pending_call_unref(pending);
            }
            slot.* = null;
            flag.* = false;
        }
        const conn = session orelse return;
        l.connection_close(conn);
        l.connection_unref(conn);
        session = null;
    }

    fn append_string(l: *const Lib, iter: *Iter, text: [*:0]const u8) bool {
        const value: [*:0]const u8 = text;
        return l.message_iter_append_basic(iter, TYPE_STRING, @ptrCast(&value)) != 0;
    }

    fn append_object(l: *const Lib, iter: *Iter, path: [*:0]const u8) bool {
        const value: [*:0]const u8 = path;
        return l.message_iter_append_basic(iter, TYPE_OBJECT_PATH, @ptrCast(&value)) != 0;
    }

    fn append_i32(l: *const Lib, iter: *Iter, value: i32) bool {
        return l.message_iter_append_basic(iter, TYPE_INT32, @ptrCast(&value)) != 0;
    }

    fn append_u32(l: *const Lib, iter: *Iter, value: u32) bool {
        return l.message_iter_append_basic(iter, TYPE_UINT32, @ptrCast(&value)) != 0;
    }

    /// Calls `method` on `org.a11y.Bus` with string arguments and returns the reply.
    fn call_a11y_bus(
        l: *const Lib,
        conn: *Connection,
        interface: [*:0]const u8,
        method: [*:0]const u8,
        args: []const [*:0]const u8,
    ) ?*Message {
        const call = l.message_new_method_call(
            "org.a11y.Bus",
            "/org/a11y/bus",
            interface,
            method,
        ) orelse return null;
        defer l.message_unref(call);
        var iter: Iter = .{};
        l.message_iter_init_append(call, &iter);
        for (args) |arg| {
            if (!append_string(l, &iter, arg)) return null;
        }
        var err: Error = .{};
        l.error_init(&err);
        const reply = l.connection_send_with_reply_and_block(conn, call, CALL_TIMEOUT_MS, &err);
        if (reply == null) drop_error(l, &err, "org.a11y.Bus");
        return reply;
    }

    /// The boolean in a `Properties.Get` reply; false for an error reply.
    fn reply_flag(l: *const Lib, reply: *Message) bool {
        var iter: Iter = .{};
        if (l.message_iter_init(reply, &iter) == 0) return false;
        if (l.message_iter_get_arg_type(&iter) != TYPE_VARIANT) return false;
        var inner: Iter = .{};
        l.message_iter_recurse(&iter, &inner);
        if (l.message_iter_get_arg_type(&inner) != TYPE_BOOLEAN) return false;
        var value: u32 = 0;
        l.message_iter_get_basic(&inner, @ptrCast(&value));
        return value != 0;
    }

    /// Sends `Properties.Get` for one status property; the reply comes on a later poll.
    fn start_status_call(l: *const Lib, conn: *Connection, property: [*:0]const u8) ?*PendingCall {
        const call = l.message_new_method_call(
            "org.a11y.Bus",
            "/org/a11y/bus",
            "org.freedesktop.DBus.Properties",
            "Get",
        ) orelse return null;
        defer l.message_unref(call);
        var iter: Iter = .{};
        l.message_iter_init_append(call, &iter);
        if (!append_string(l, &iter, "org.a11y.Status")) return null;
        if (!append_string(l, &iter, property)) return null;
        var pending: ?*PendingCall = null;
        if (l.connection_send_with_reply(conn, call, &pending, STATUS_TIMEOUT_MS) == 0) return null;
        return pending;
    }

    /// The last answers of the status reads. The poll only sends, reads what has come and
    /// dispatches it, with no wait: a status change shows one poll later.
    fn is_assistive_active() bool {
        const l = library() orelse return false;
        const conn = session_bus(l) orelse return false;
        if (l.connection_get_is_connected(conn) == 0) {
            drop_session(l);
            return false;
        }
        if (l.connection_read_write(conn, 0) == 0) {
            drop_session(l);
            return false;
        }
        // Dispatch completes the pending calls whose replies came in.
        for (0..MESSAGES_PER_FRAME_MAX) |_| {
            if (l.connection_dispatch(conn) != DISPATCH_DATA_REMAINS) break;
        }
        for (&status_calls, &status_answers, STATUS_PROPERTIES) |*slot, *flag, property| {
            if (slot.*) |pending| {
                if (l.pending_call_get_completed(pending) == 0) continue;
                const reply = l.pending_call_steal_reply(pending);
                l.pending_call_unref(pending);
                slot.* = null;
                flag.* = false;
                if (reply) |message| {
                    flag.* = reply_flag(l, message);
                    l.message_unref(message);
                }
            }
            slot.* = start_status_call(l, conn, property);
        }
        // Writes the new calls without a wait.
        _ = l.connection_read_write(conn, 0);
        return status_answers[0] or status_answers[1];
    }

    /// The incoming AT-SPI methods this backend answers, by D-Bus member name.
    const Method = enum(u8) {
        get_role,
        get_role_name,
        get_state,
        get_child_at_index,
        get_children,
        get_index_in_parent,
        get_interfaces,
        get_attributes,
        get_extents,
        get_property,
    };

    const METHODS: std.StaticStringMap(Method) = .initComptime(.{
        .{ "GetRole", .get_role },
        .{ "GetRoleName", .get_role_name },
        .{ "GetState", .get_state },
        .{ "GetChildAtIndex", .get_child_at_index },
        .{ "GetChildren", .get_children },
        .{ "GetIndexInParent", .get_index_in_parent },
        .{ "GetInterfaces", .get_interfaces },
        .{ "GetAttributes", .get_attributes },
        .{ "GetExtents", .get_extents },
        .{ "Get", .get_property },
    });

    /// The `org.a11y.atspi.Accessible` properties this backend answers.
    const Property = enum(u8) { name, description, child_count, parent };

    const PROPERTIES: std.StaticStringMap(Property) = .initComptime(.{
        .{ "Name", .name },
        .{ "Description", .description },
        .{ "ChildCount", .child_count },
        .{ "Parent", .parent },
    });

    const LinkState = enum(u8) { closed, open, failed };

    const Link = struct {
        state: LinkState = .closed,
        /// The accessibility bus; an OS handle owned by this link, not a pointer into memory
        /// that the GUI owns.
        connection: ?*Connection = null,

        fn close(link: *Link) void {
            if (link.connection) |conn| {
                if (library()) |l| {
                    l.connection_close(conn);
                    l.connection_unref(conn);
                }
            }
            link.* = .{};
        }

        fn open(link: *Link) ?*Connection {
            switch (link.state) {
                .open => return link.connection,
                .failed => return null,
                .closed => {},
            }
            link.state = .failed;
            const l = library() orelse return null;
            const session_conn = session_bus(l) orelse return null;
            const address = address: {
                const reply = call_a11y_bus(l, session_conn, "org.a11y.Bus", "GetAddress", &.{});
                break :address reply orelse return null;
            };
            defer l.message_unref(address);
            var iter: Iter = .{};
            if (l.message_iter_init(address, &iter) == 0) return null;
            if (l.message_iter_get_arg_type(&iter) != TYPE_STRING) return null;
            var text: [*:0]const u8 = undefined;
            l.message_iter_get_basic(&iter, @ptrCast(&text));
            var err: Error = .{};
            l.error_init(&err);
            const conn = l.connection_open_private(text, &err) orelse {
                drop_error(l, &err, "accessibility bus");
                return null;
            };
            l.connection_set_exit_on_disconnect(conn, 0);
            if (l.bus_register(conn, &err) == 0) {
                drop_error(l, &err, "accessibility bus register");
                l.connection_close(conn);
                l.connection_unref(conn);
                return null;
            }
            link.connection = conn;
            link.state = .open;
            embed(l, conn);
            return conn;
        }

        /// Registers the root with the AT-SPI registry (`Socket.Embed`), so screen readers
        /// find the application.
        fn embed(l: *const Lib, conn: *Connection) void {
            const call = l.message_new_method_call(
                "org.a11y.atspi.Registry",
                ROOT_PATH,
                "org.a11y.atspi.Socket",
                "Embed",
            ) orelse return;
            defer l.message_unref(call);
            var iter: Iter = .{};
            l.message_iter_init_append(call, &iter);
            if (!append_reference(l, conn, &iter, ROOT_PATH)) return;
            var err: Error = .{};
            l.error_init(&err);
            const reply = l.connection_send_with_reply_and_block(
                conn,
                call,
                CALL_TIMEOUT_MS,
                &err,
            ) orelse {
                drop_error(l, &err, "Socket.Embed");
                return;
            };
            l.message_unref(reply);
        }

        fn emit(link: *Link, target: Id, signal: AtSpiSignal) void {
            const conn = link.open() orelse return;
            const l = &lib;
            var buffer: [OBJECT_PATH_BYTES_MAX]u8 = undefined;
            const path = if (target == .none) ROOT_PATH else object_path(&buffer, target);
            const message = l.message_new_signal(
                path,
                "org.a11y.atspi.Event.Object",
                signal.member.dbus_name(),
            ) orelse return;
            defer l.message_unref(message);
            // Arguments `siiva{sv}`: detail, detail1, detail2, any data, properties.
            var iter: Iter = .{};
            l.message_iter_init_append(message, &iter);
            if (!append_string(l, &iter, signal.detail.dbus_name())) return;
            if (!append_i32(l, &iter, signal.detail1)) return;
            if (!append_i32(l, &iter, 0)) return;
            var variant: Iter = .{};
            if (l.message_iter_open_container(&iter, TYPE_VARIANT, "i", &variant) == 0) return;
            if (!append_i32(l, &variant, 0)) return;
            if (l.message_iter_close_container(&iter, &variant) == 0) return;
            var properties: Iter = .{};
            if (l.message_iter_open_container(&iter, TYPE_ARRAY, "{sv}", &properties) == 0) {
                return;
            }
            if (l.message_iter_close_container(&iter, &properties) == 0) return;
            if (l.connection_send(conn, message, null) == 0) {
                log.debug("AT-SPI signal {s} not sent", .{signal.member.dbus_name()});
            }
            l.connection_flush(conn);
        }

        fn serve(link: *Link, tree: *const a11y.Tree) void {
            if (link.state != .open) return;
            const conn = link.connection orelse return;
            const l = &lib;
            if (l.connection_read_write(conn, 0) == 0) {
                log.debug("accessibility bus closed", .{});
                link.close();
                link.state = .failed;
                return;
            }
            for (0..MESSAGES_PER_FRAME_MAX) |_| {
                const message = l.connection_pop_message(conn) orelse break;
                defer l.message_unref(message);
                if (l.message_get_type(message) != MESSAGE_METHOD_CALL) continue;
                answer(l, conn, tree, message);
            }
            l.connection_flush(conn);
        }
    };

    fn reply_error(l: *const Lib, conn: *Connection, call: *Message, name: [*:0]const u8) void {
        const message = l.message_new_error(call, name, null) orelse return;
        defer l.message_unref(message);
        if (l.connection_send(conn, message, null) == 0) log.debug("AT-SPI error not sent", .{});
    }

    fn answer(l: *const Lib, conn: *Connection, tree: *const a11y.Tree, call: *Message) void {
        const path = std.mem.span(l.message_get_path(call) orelse return);
        const member = std.mem.span(l.message_get_member(call) orelse return);
        const method = METHODS.get(member) orelse
            return reply_error(l, conn, call, "org.freedesktop.DBus.Error.UnknownMethod");
        const target = parse_object_path(path) catch
            return reply_error(l, conn, call, "org.freedesktop.DBus.Error.UnknownObject");
        const node: ?a11y.NodeIndex = switch (target) {
            .root => null,
            .node => |id| tree.find(id) orelse
                return reply_error(l, conn, call, "org.freedesktop.DBus.Error.UnknownObject"),
        };
        const reply = l.message_new_method_return(call) orelse return;
        defer l.message_unref(reply);
        var iter: Iter = .{};
        l.message_iter_init_append(reply, &iter);
        const written = switch (method) {
            .get_role => append_u32(l, &iter, @backingInt(role_at(tree, node))),
            .get_role_name => append_string(l, &iter, role_at(tree, node).role_name()),
            .get_state => append_state(l, &iter, tree, node),
            .get_child_at_index => child_at(l, conn, &iter, tree, node, call),
            .get_children => append_children(l, conn, &iter, tree, node),
            .get_index_in_parent => append_i32(l, &iter, index_in_parent(tree, node)),
            .get_interfaces => append_interfaces(l, &iter, tree, node),
            .get_attributes => append_empty_dict(l, &iter),
            .get_extents => append_extents(l, &iter, tree, node),
            .get_property => append_property(l, conn, &iter, tree, node, call),
        };
        if (!written) {
            return reply_error(l, conn, call, "org.freedesktop.DBus.Error.InvalidArgs");
        }
        if (l.connection_send(conn, reply, null) == 0) log.debug("AT-SPI reply not sent", .{});
    }

    fn role_at(tree: *const a11y.Tree, node: ?a11y.NodeIndex) AtSpiRole {
        const index = node orelse return .application;
        return map_role(tree.node_at(index).role);
    }

    fn children_at(tree: *const a11y.Tree, node: ?a11y.NodeIndex) []const a11y.NodeIndex {
        const index = node orelse return tree.roots;
        return tree.children_of(tree.node_at(index).*);
    }

    fn index_in_parent(tree: *const a11y.Tree, node: ?a11y.NodeIndex) i32 {
        const index = node orelse return -1;
        const parent = tree.node_at(index).parent;
        const siblings = if (parent == .none) tree.roots else children_at(tree, parent);
        const at = std.mem.findScalar(a11y.NodeIndex, siblings, index) orelse return -1;
        return @intCast(at);
    }

    fn append_reference(l: *const Lib, conn: *Connection, iter: *Iter, path: [:0]const u8) bool {
        const unique = l.bus_get_unique_name(conn) orelse return false;
        var reference: Iter = .{};
        if (l.message_iter_open_container(iter, TYPE_STRUCT, null, &reference) == 0) return false;
        if (!append_string(l, &reference, unique)) return false;
        if (!append_object(l, &reference, path)) return false;
        return l.message_iter_close_container(iter, &reference) != 0;
    }

    fn append_node_reference(
        l: *const Lib,
        conn: *Connection,
        iter: *Iter,
        tree: *const a11y.Tree,
        index: a11y.NodeIndex,
    ) bool {
        var buffer: [OBJECT_PATH_BYTES_MAX]u8 = undefined;
        return append_reference(l, conn, iter, object_path(&buffer, tree.node_at(index).id));
    }

    fn append_state(
        l: *const Lib,
        iter: *Iter,
        tree: *const a11y.Tree,
        node: ?a11y.NodeIndex,
    ) bool {
        const set: StateSet = if (node) |index|
            states_of(tree.node_at(index).*)
        else
            .initMany(&.{ .enabled, .sensitive, .visible, .showing });
        const words = state_words(set);
        var array: Iter = .{};
        if (l.message_iter_open_container(iter, TYPE_ARRAY, "u", &array) == 0) return false;
        for (words) |word| {
            if (!append_u32(l, &array, word)) return false;
        }
        return l.message_iter_close_container(iter, &array) != 0;
    }

    fn child_at(
        l: *const Lib,
        conn: *Connection,
        iter: *Iter,
        tree: *const a11y.Tree,
        node: ?a11y.NodeIndex,
        call: *Message,
    ) bool {
        var args: Iter = .{};
        if (l.message_iter_init(call, &args) == 0) return false;
        if (l.message_iter_get_arg_type(&args) != TYPE_INT32) return false;
        var position: i32 = 0;
        l.message_iter_get_basic(&args, @ptrCast(&position));
        const children = children_at(tree, node);
        if (position < 0) return false;
        if (@as(usize, @intCast(position)) >= children.len) return false;
        return append_node_reference(l, conn, iter, tree, children[@intCast(position)]);
    }

    fn append_children(
        l: *const Lib,
        conn: *Connection,
        iter: *Iter,
        tree: *const a11y.Tree,
        node: ?a11y.NodeIndex,
    ) bool {
        var array: Iter = .{};
        if (l.message_iter_open_container(iter, TYPE_ARRAY, "(so)", &array) == 0) return false;
        for (children_at(tree, node)) |child| {
            if (!append_node_reference(l, conn, &array, tree, child)) return false;
        }
        return l.message_iter_close_container(iter, &array) != 0;
    }

    fn append_interfaces(
        l: *const Lib,
        iter: *Iter,
        tree: *const a11y.Tree,
        node: ?a11y.NodeIndex,
    ) bool {
        const set: InterfaceSet = if (node) |index|
            interfaces_of(tree.node_at(index).role)
        else
            .initMany(&.{ .accessible, .component });
        var array: Iter = .{};
        if (l.message_iter_open_container(iter, TYPE_ARRAY, "s", &array) == 0) return false;
        var it = set.iterator();
        while (it.next()) |interface| {
            if (!append_string(l, &array, interface.dbus_name())) return false;
        }
        return l.message_iter_close_container(iter, &array) != 0;
    }

    fn append_empty_dict(l: *const Lib, iter: *Iter) bool {
        var array: Iter = .{};
        if (l.message_iter_open_container(iter, TYPE_ARRAY, "{ss}", &array) == 0) return false;
        return l.message_iter_close_container(iter, &array) != 0;
    }

    fn append_extents(
        l: *const Lib,
        iter: *Iter,
        tree: *const a11y.Tree,
        node: ?a11y.NodeIndex,
    ) bool {
        const rect: ymui.metrics.Rect = if (node) |index| tree.node_at(index).rect else .{};
        const values = [4]i32{
            pixel(rect.x),
            pixel(rect.y),
            pixel(rect.width),
            pixel(rect.height),
        };
        var box: Iter = .{};
        if (l.message_iter_open_container(iter, TYPE_STRUCT, null, &box) == 0) return false;
        for (values) |value| {
            if (!append_i32(l, &box, value)) return false;
        }
        return l.message_iter_close_container(iter, &box) != 0;
    }

    /// A coordinate in whole pixels; a value that is not finite or too large is clamped.
    fn pixel(value: f32) i32 {
        if (!std.math.isFinite(value)) return 0;
        const limit = 1_000_000_000.0;
        return @intFromFloat(@round(std.math.clamp(value, -limit, limit)));
    }
    fn append_property(
        l: *const Lib,
        conn: *Connection,
        iter: *Iter,
        tree: *const a11y.Tree,
        node: ?a11y.NodeIndex,
        call: *Message,
    ) bool {
        var args: Iter = .{};
        if (l.message_iter_init(call, &args) == 0) return false;
        if (l.message_iter_next(&args) == 0) return false;
        if (l.message_iter_get_arg_type(&args) != TYPE_STRING) return false;
        var raw: [*:0]const u8 = undefined;
        l.message_iter_get_basic(&args, @ptrCast(&raw));
        const property = PROPERTIES.get(std.mem.span(raw)) orelse return false;
        var variant: Iter = .{};
        switch (property) {
            .name, .description => {
                if (l.message_iter_open_container(iter, TYPE_VARIANT, "s", &variant) == 0) {
                    return false;
                }
                var buffer: [TEXT_BYTES_MAX:0]u8 = undefined;
                const text = switch (property) {
                    .name => if (node) |index| tree.name_of(tree.node_at(index).*) else "ymir",
                    else => "",
                };
                const kept = dbus_text(&buffer, text);
                if (!append_string(l, &variant, kept)) return false;
            },
            .child_count => {
                if (l.message_iter_open_container(iter, TYPE_VARIANT, "i", &variant) == 0) {
                    return false;
                }
                const count: i32 = @intCast(children_at(tree, node).len);
                if (!append_i32(l, &variant, count)) return false;
            },
            .parent => {
                if (l.message_iter_open_container(iter, TYPE_VARIANT, "(so)", &variant) == 0) {
                    return false;
                }
                const ok = parent: {
                    // The application root has no parent until the registry embeds it.
                    const index = node orelse break :parent append_reference(
                        l,
                        conn,
                        &variant,
                        NULL_PATH,
                    );
                    const parent = tree.node_at(index).parent;
                    if (parent == .none) {
                        break :parent append_reference(l, conn, &variant, ROOT_PATH);
                    }
                    break :parent append_node_reference(l, conn, &variant, tree, parent);
                };
                if (!ok) return false;
            },
        }
        return l.message_iter_close_container(iter, &variant) != 0;
    }
} else struct {
    fn is_assistive_active() bool {
        return false;
    }

    const Link = struct {
        fn close(_: *Link) void {}
        fn emit(_: *Link, _: Id, _: AtSpiSignal) void {}
        fn serve(_: *Link, _: *const a11y.Tree) void {}
    };
};
