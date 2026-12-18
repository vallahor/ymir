//! Platform accessibility adapter mapping `ymui.a11y` trees and frame diffs onto native OS
//! bridges: macOS `NSAccessibility` via the Objective-C runtime, Windows UI Automation (`UIA`)
//! under `builtin.os.tag == .windows`, Linux AT-SPI2 over D-Bus (`a11y_linux.zig`), and a clean
//! no-op backend in headless or other targets.
//! When no assistive technology is active, `Bridge.update_frame` short-circuits in O(1) with
//! zero allocations and no tree construction so GUI frame latency stays unaffected.

const std = @import("std");
const builtin = @import("builtin");
const ymui = @import("ymui");
const a11y_linux = @import("a11y_linux.zig");
const a11y_uia = @import("a11y_uia.zig");

const Allocator = std.mem.Allocator;
const a11y = ymui.a11y;
const command = ymui.command;
const context = ymui.context;
const Id = ymui.Id;
const Rect = ymui.metrics.Rect;

/// Closed set of supported platform accessibility backends.
pub const Backend = enum(u8) {
    macos_nsaccessibility,
    windows_uia,
    linux_atspi,
    noop,

    pub fn native() Backend {
        return switch (builtin.os.tag) {
            .macos => .macos_nsaccessibility,
            .windows => .windows_uia,
            .linux => .linux_atspi,
            else => .noop,
        };
    }
};

/// Closed set of macOS AppKit `NSAccessibilityRole` constants.
pub const NsRole = enum(u8) {
    unknown,
    button,
    check_box,
    radio_button,
    radio_group,
    row,
    text_field,
    group,
    static_text,
    link,
    pop_up_button,
    slider,
    menu,
    menu_item,
    sheet,
    image,
    table,
    cell,
    progress_indicator,

    pub fn raw_name(role: NsRole) [:0]const u8 {
        return switch (role) {
            .unknown => "AXUnknown",
            .button => "AXButton",
            .check_box => "AXCheckBox",
            .radio_button => "AXRadioButton",
            .radio_group => "AXRadioGroup",
            .row => "AXRow",
            .text_field => "AXTextField",
            .group => "AXGroup",
            .static_text => "AXStaticText",
            .link => "AXLink",
            .pop_up_button => "AXPopUpButton",
            .slider => "AXSlider",
            .menu => "AXMenu",
            .menu_item => "AXMenuItem",
            .sheet => "AXSheet",
            .image => "AXImage",
            .table => "AXTable",
            .cell => "AXCell",
            .progress_indicator => "AXProgressIndicator",
        };
    }
};

/// Closed set of macOS AppKit `NSAccessibilitySubrole` constants.
pub const NsSubrole = enum(u8) {
    switch_control,
    tab_button,
    dialog,
    outline_row,

    pub fn raw_name(subrole: NsSubrole) [:0]const u8 {
        return switch (subrole) {
            .switch_control => "AXSwitch",
            .tab_button => "AXTabButton",
            .dialog => "AXDialog",
            .outline_row => "AXOutlineRow",
        };
    }
};

pub const NsRoleMapping = struct {
    role: NsRole,
    subrole: ?NsSubrole = null,
};

/// Maps a closed `ymui.a11y.Role` onto its macOS `NSAccessibility` role and optional subrole.
pub fn map_macos_role(role: a11y.Role) NsRoleMapping {
    return switch (role) {
        .none => .{ .role = .unknown },
        .button => .{ .role = .button },
        .toggle => .{ .role = .check_box, .subrole = .switch_control },
        .list_item => .{ .role = .row },
        .segmented => .{ .role = .radio_group },
        .text_field => .{ .role = .text_field },
        .group => .{ .role = .group },
        .text => .{ .role = .static_text },
        .link => .{ .role = .link },
        .choice => .{ .role = .pop_up_button },
        .checkbox => .{ .role = .check_box },
        .radio => .{ .role = .radio_button },
        .slider => .{ .role = .slider },
        .tab => .{ .role = .radio_button, .subrole = .tab_button },
        .menu => .{ .role = .menu },
        .menu_item => .{ .role = .menu_item },
        .dialog => .{ .role = .sheet, .subrole = .dialog },
        .heading => .{ .role = .static_text },
        .image => .{ .role = .image },
        .table => .{ .role = .table },
        .row => .{ .role = .row },
        .cell => .{ .role = .cell },
        .tree_item => .{ .role = .row, .subrole = .outline_row },
        .progress => .{ .role = .progress_indicator },
        .status => .{ .role = .static_text },
    };
}

/// Closed set of macOS AppKit `NSAccessibilityNotificationName` constants.
pub const NsNotification = enum(u8) {
    created,
    ui_element_destroyed,
    layout_changed,
    title_changed,
    value_changed,
    selected_children_changed,
    focused_ui_element_changed,
    moved,
    resized,

    pub fn raw_name(notification: NsNotification) [:0]const u8 {
        return switch (notification) {
            .created => "AXCreated",
            .ui_element_destroyed => "AXUIElementDestroyed",
            .layout_changed => "AXLayoutChanged",
            .title_changed => "AXTitleChanged",
            .value_changed => "AXValueChanged",
            .selected_children_changed => "AXSelectedChildrenChanged",
            .focused_ui_element_changed => "AXFocusedUIElementChanged",
            .moved => "AXMoved",
            .resized => "AXResized",
        };
    }
};

/// Maps a semantic tree diff event onto the macOS `NSAccessibility` notification to post.
pub fn map_macos_event(ev: a11y.Event) NsNotification {
    return switch (ev) {
        .added => .created,
        .removed => .ui_element_destroyed,
        .moved => .layout_changed,
        .name_changed => .title_changed,
        .value_changed => .value_changed,
        .state_changed => |sc| if (sc.old.selected != sc.new.selected)
            .selected_children_changed
        else
            .value_changed,
        .focus_changed => .focused_ui_element_changed,
        .bounds_changed => |bc| if (bc.old.width != bc.new.width or
            bc.old.height != bc.new.height)
            .resized
        else
            .moved,
    };
}

/// Closed set of Windows UI Automation `UIA_*ControlTypeId` constants.
pub const UiaControlType = enum(i32) {
    button = 50000,
    check_box = 50002,
    combo_box = 50003,
    edit = 50004,
    hyperlink = 50005,
    image = 50006,
    list_item = 50007,
    menu = 50009,
    menu_item = 50011,
    progress_bar = 50012,
    radio_button = 50013,
    slider = 50015,
    status_bar = 50017,
    tab_item = 50019,
    text = 50020,
    tree_item = 50024,
    custom = 50025,
    group = 50026,
    data_item = 50029,
    window = 50032,
    table = 50036,
};

/// Maps a closed `ymui.a11y.Role` onto its Windows UIA control type identifier.
pub fn map_windows_role(role: a11y.Role) UiaControlType {
    return switch (role) {
        .none => .custom,
        .button => .button,
        .toggle => .check_box,
        .list_item => .list_item,
        .segmented => .group,
        .text_field => .edit,
        .group => .group,
        .text => .text,
        .link => .hyperlink,
        .choice => .combo_box,
        .checkbox => .check_box,
        .radio => .radio_button,
        .slider => .slider,
        .tab => .tab_item,
        .menu => .menu,
        .menu_item => .menu_item,
        .dialog => .window,
        .heading => .text,
        .image => .image,
        .table => .table,
        .row => .data_item,
        .cell => .data_item,
        .tree_item => .tree_item,
        .progress => .progress_bar,
        .status => .status_bar,
    };
}

/// Closed set of Windows UIA `UIA_*EventId` constants.
pub const UiaEvent = enum(i32) {
    structure_changed = 20002,
    automation_property_changed = 20004,
    automation_focus_changed = 20005,
    layout_invalidated = 20008,
    selection_item_selected = 20012,
    live_region_changed = 20024,
};

/// Closed set of Windows UIA `UIA_*PropertyId` constants.
pub const UiaProperty = enum(i32) {
    bounding_rectangle = 30001,
    control_type = 30003,
    name = 30005,
    has_keyboard_focus = 30008,
    is_keyboard_focusable = 30009,
    is_enabled = 30010,
    value_value = 30045,
    expand_collapse_state = 30070,
    selection_item_is_selected = 30079,
    toggle_state = 30086,
    live_setting = 30135,
};

pub const UiaNotification = struct {
    event: UiaEvent,
    property: ?UiaProperty = null,
};

/// Maps a semantic tree diff event onto its Windows UIA event and property identifier.
pub fn map_windows_event(ev: a11y.Event) UiaNotification {
    return switch (ev) {
        .added, .removed => .{ .event = .structure_changed },
        .moved => .{ .event = .layout_invalidated },
        // A status is a live region: Narrator reads its new text without a focus move.
        .name_changed => |e| switch (e.role) {
            .status => .{ .event = .live_region_changed, .property = .name },
            else => .{ .event = .automation_property_changed, .property = .name },
        },
        .value_changed => |e| switch (e.role) {
            .status => .{ .event = .live_region_changed, .property = .value_value },
            else => .{ .event = .automation_property_changed, .property = .value_value },
        },
        .state_changed => |sc| blk: {
            if (sc.old.selected != sc.new.selected) {
                break :blk if (sc.new.selected)
                    .{
                        .event = .selection_item_selected,
                        .property = .selection_item_is_selected,
                    }
                else
                    .{
                        .event = .automation_property_changed,
                        .property = .selection_item_is_selected,
                    };
            }
            if (sc.old.on != sc.new.on) {
                break :blk .{
                    .event = .automation_property_changed,
                    .property = .toggle_state,
                };
            }
            if (sc.old.expanded != sc.new.expanded) {
                break :blk .{
                    .event = .automation_property_changed,
                    .property = .expand_collapse_state,
                };
            }
            if (sc.old.disabled != sc.new.disabled) {
                break :blk .{
                    .event = .automation_property_changed,
                    .property = .is_enabled,
                };
            }
            break :blk .{ .event = .automation_property_changed, .property = .toggle_state };
        },
        .focus_changed => .{
            .event = .automation_focus_changed,
            .property = .has_keyboard_focus,
        },
        .bounds_changed => .{
            .event = .automation_property_changed,
            .property = .bounding_rectangle,
        },
    };
}

/// Platform-translated accessibility event emitted from a semantic diff event.
pub const PlatformEvent = union(Backend) {
    macos_nsaccessibility: struct {
        target: Id,
        notification: NsNotification,
    },
    windows_uia: struct {
        target: Id,
        notification: UiaNotification,
    },
    linux_atspi: struct {
        target: Id,
        signal: a11y_linux.AtSpiSignal,
    },
    noop: void,
};

pub fn target_id_of(ev: a11y.Event) Id {
    return switch (ev) {
        .added => |e| e.id,
        .removed => |e| e.id,
        .moved => |e| e.id,
        .name_changed => |e| e.id,
        .value_changed => |e| e.id,
        .state_changed => |e| e.id,
        .focus_changed => |e| e.new,
        .bounds_changed => |e| e.id,
    };
}

/// Translates one semantic diff event for `backend`.
pub fn translate_event(backend: Backend, ev: a11y.Event) PlatformEvent {
    const target = target_id_of(ev);
    return switch (backend) {
        .macos_nsaccessibility => .{ .macos_nsaccessibility = .{
            .target = target,
            .notification = map_macos_event(ev),
        } },
        .windows_uia => .{ .windows_uia = .{
            .target = target,
            .notification = map_windows_event(ev),
        } },
        .linux_atspi => .{ .linux_atspi = .{
            .target = target,
            .signal = a11y_linux.map_event(ev),
        } },
        .noop => .noop,
    };
}

/// Translates every event in `frame_diff` for `backend`.
pub fn translate_diff(
    gpa: Allocator,
    backend: Backend,
    frame_diff: *const a11y.Diff,
) Allocator.Error![]PlatformEvent {
    if (frame_diff.events.len == 0 or backend == .noop) return &.{};
    const out = try gpa.alloc(PlatformEvent, frame_diff.events.len);
    for (frame_diff.events, 0..) |ev, i| {
        out[i] = translate_event(backend, ev);
    }
    return out;
}

const Darwin = if (builtin.os.tag == .macos) struct {
    const RTLD_DEFAULT: ?*anyopaque = @ptrFromInt(@as(usize, @bitCast(@as(isize, -2))));

    extern "c" fn objc_getClass(name: [*:0]const u8) ?*anyopaque;
    extern "c" fn sel_registerName(name: [*:0]const u8) *anyopaque;
    extern "c" fn objc_msgSend() void;
    extern "c" fn dlsym(handle: ?*anyopaque, symbol: [*:0]const u8) ?*anyopaque;

    const NsPoint = extern struct { x: f64, y: f64 };
    const NsSize = extern struct { width: f64, height: f64 };
    const NsRect = extern struct { origin: NsPoint, size: NsSize };

    const PostFn = *const fn (*anyopaque, *anyopaque) callconv(.c) void;

    var post_symbol_resolved: std.atomic.Value(bool) = .init(false);
    var post_symbol: ?PostFn = null;

    fn post_fn() ?PostFn {
        if (!post_symbol_resolved.load(.acquire)) {
            if (dlsym(RTLD_DEFAULT, "NSAccessibilityPostNotification")) |sym| {
                post_symbol = @ptrCast(@alignCast(sym));
            }
            post_symbol_resolved.store(true, .release);
        }
        return post_symbol;
    }

    fn send_obj(target: *anyopaque, sel: [*:0]const u8) ?*anyopaque {
        const f: *const fn (*anyopaque, *anyopaque) callconv(.c) ?*anyopaque =
            @ptrCast(&objc_msgSend);
        return f(target, sel_registerName(sel));
    }

    fn send_bool(target: *anyopaque, sel: [*:0]const u8) bool {
        const f: *const fn (*anyopaque, *anyopaque) callconv(.c) bool = @ptrCast(&objc_msgSend);
        return f(target, sel_registerName(sel));
    }

    fn responds_to(target: *anyopaque, sel: [*:0]const u8) bool {
        const f: *const fn (*anyopaque, *anyopaque, *anyopaque) callconv(.c) bool =
            @ptrCast(&objc_msgSend);
        return f(target, sel_registerName("respondsToSelector:"), sel_registerName(sel));
    }

    fn release(obj: *anyopaque) void {
        const f: *const fn (*anyopaque, *anyopaque) callconv(.c) void = @ptrCast(&objc_msgSend);
        f(obj, sel_registerName("release"));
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

    fn send_set_rect(target: *anyopaque, sel: [*:0]const u8, rect: NsRect) void {
        const f: *const fn (*anyopaque, *anyopaque, NsRect) callconv(.c) void =
            @ptrCast(&objc_msgSend);
        f(target, sel_registerName(sel), rect);
    }

    fn make_ns_string_z(bytes: [:0]const u8) ?*anyopaque {
        const cls = objc_getClass("NSString") orelse return null;
        const alloc = send_obj(cls, "alloc") orelse return null;
        const f: *const fn (*anyopaque, *anyopaque, [*:0]const u8) callconv(.c) ?*anyopaque =
            @ptrCast(&objc_msgSend);
        return f(alloc, sel_registerName("initWithUTF8String:"), bytes.ptr);
    }

    fn make_ns_string(gpa: Allocator, bytes: []const u8) Allocator.Error!?*anyopaque {
        if (bytes.len == 0) return make_ns_string_z("");
        const buf = try gpa.allocSentinel(u8, bytes.len, 0);
        defer gpa.free(buf);
        @memcpy(buf, bytes);
        return make_ns_string_z(buf);
    }

    fn is_assistive_active() bool {
        const ws_cls = objc_getClass("NSWorkspace") orelse return false;
        const ws = send_obj(ws_cls, "sharedWorkspace") orelse return false;
        if (responds_to(ws, "isVoiceOverEnabled") and send_bool(ws, "isVoiceOverEnabled")) {
            return true;
        }
        if (responds_to(ws, "isSwitchControlEnabled") and
            send_bool(ws, "isSwitchControlEnabled"))
        {
            return true;
        }
        return false;
    }

    const ProxyStore = struct {
        elements: std.AutoHashMapUnmanaged(Id, *anyopaque) = .empty,

        fn deinit(store: *ProxyStore, gpa: Allocator) void {
            var it = store.elements.valueIterator();
            while (it.next()) |elem| release(elem.*);
            store.elements.deinit(gpa);
            store.* = .{};
        }

        fn sync_tree(
            store: *ProxyStore,
            gpa: Allocator,
            host_view: *anyopaque,
            tree: *const a11y.Tree,
        ) Allocator.Error!void {
            const elem_cls = objc_getClass("NSAccessibilityElement") orelse return;
            const array_cls = objc_getClass("NSMutableArray") orelse return;

            // Remove entries no longer present in the new tree.
            var stale: std.ArrayList(Id) = .empty;
            defer stale.deinit(gpa);
            var key_it = store.elements.keyIterator();
            while (key_it.next()) |key| {
                if (tree.find(key.*) == null) try stale.append(gpa, key.*);
            }
            for (stale.items) |id| {
                if (store.elements.fetchRemove(id)) |removed| release(removed.value);
            }

            // Create missing proxy objects and update attributes.
            for (tree.nodes) |node| {
                const elem = store.elements.get(node.id) orelse blk: {
                    const alloc = send_obj(elem_cls, "alloc") orelse continue;
                    const created = send_obj(alloc, "init") orelse continue;
                    try store.elements.put(gpa, node.id, created);
                    break :blk created;
                };

                const mapping = map_macos_role(node.role);
                if (make_ns_string_z(mapping.role.raw_name())) |ns_role| {
                    defer release(ns_role);
                    send_set_obj(elem, "setAccessibilityRole:", ns_role);
                }
                if (mapping.subrole) |sub| {
                    if (make_ns_string_z(sub.raw_name())) |ns_sub| {
                        defer release(ns_sub);
                        send_set_obj(elem, "setAccessibilitySubrole:", ns_sub);
                    }
                }
                if (try make_ns_string(gpa, tree.name_of(node))) |ns_label| {
                    defer release(ns_label);
                    send_set_obj(elem, "setAccessibilityLabel:", ns_label);
                }
                const val = tree.value_of(node);
                if (val.len > 0) {
                    if (try make_ns_string(gpa, val)) |ns_val| {
                        defer release(ns_val);
                        send_set_obj(elem, "setAccessibilityValue:", ns_val);
                    }
                } else if (node.role == .toggle or node.role == .checkbox) {
                    const num_cls = objc_getClass("NSNumber");
                    if (num_cls) |cls| {
                        const f: *const fn (*anyopaque, *anyopaque, bool) callconv(.c) ?*anyopaque =
                            @ptrCast(&objc_msgSend);
                        const num = f(cls, sel_registerName("numberWithBool:"), node.state.on);
                        send_set_obj(elem, "setAccessibilityValue:", num);
                    }
                }
                send_set_rect(elem, "setAccessibilityFrame:", .{
                    .origin = .{ .x = @floatCast(node.rect.x), .y = @floatCast(node.rect.y) },
                    .size = .{
                        .width = @floatCast(node.rect.width),
                        .height = @floatCast(node.rect.height),
                    },
                });
                send_set_bool(elem, "setAccessibilityEnabled:", !node.state.disabled);
                send_set_bool(elem, "setAccessibilityFocused:", node.state.focused);
                send_set_bool(elem, "setAccessibilitySelected:", node.state.selected);
            }

            // Wire parent/children relationships.
            for (tree.nodes) |node| {
                const elem = store.elements.get(node.id) orelse continue;
                const parent_obj: *anyopaque = if (node.parent == .none)
                    host_view
                else
                    store.elements.get(tree.node_at(node.parent).id) orelse host_view;
                send_set_obj(elem, "setAccessibilityParent:", parent_obj);

                const kids = tree.children_of(node);
                const arr_alloc = send_obj(array_cls, "alloc") orelse continue;
                const arr = send_obj(arr_alloc, "init") orelse continue;
                defer release(arr);
                for (kids) |child_idx| {
                    const child_id = tree.node_at(child_idx).id;
                    if (store.elements.get(child_id)) |child_obj| {
                        send_set_obj(arr, "addObject:", child_obj);
                    }
                }
                send_set_obj(elem, "setAccessibilityChildren:", arr);
            }

            // Attach root semantic elements to the host NSView.
            if (responds_to(host_view, "setAccessibilityChildren:")) {
                const arr_alloc = send_obj(array_cls, "alloc") orelse return;
                const roots_arr = send_obj(arr_alloc, "init") orelse return;
                defer release(roots_arr);
                for (tree.roots) |root_idx| {
                    const root_id = tree.node_at(root_idx).id;
                    if (store.elements.get(root_id)) |root_obj| {
                        send_set_obj(roots_arr, "addObject:", root_obj);
                    }
                }
                send_set_obj(host_view, "setAccessibilityChildren:", roots_arr);
            }
        }

        fn post(
            store: *const ProxyStore,
            host_view: *anyopaque,
            target: Id,
            notification: NsNotification,
        ) void {
            const post_notif = post_fn() orelse return;
            const ns_name = make_ns_string_z(notification.raw_name()) orelse return;
            defer release(ns_name);
            const element_obj = store.elements.get(target) orelse host_view;
            post_notif(element_obj, ns_name);
        }
    };
} else struct {
    fn is_assistive_active() bool {
        return false;
    }

    const ProxyStore = struct {
        fn deinit(_: *ProxyStore, _: Allocator) void {}
        fn sync_tree(
            _: *ProxyStore,
            _: Allocator,
            _: *anyopaque,
            _: *const a11y.Tree,
        ) Allocator.Error!void {}
        fn post(_: *const ProxyStore, _: *anyopaque, _: Id, _: NsNotification) void {}
    };
};

/// Queries the host OS for active assistive technology without blocking.
pub fn is_os_assistive_active(backend: Backend) bool {
    return switch (backend) {
        .macos_nsaccessibility => Darwin.is_assistive_active(),
        .windows_uia => a11y_uia.clients_listening(),
        .linux_atspi => a11y_linux.is_assistive_active(),
        .noop => false,
    };
}

/// Configuration for `Bridge`.
pub const Config = struct {
    backend: Backend = .native(),
    /// Headless mode disables OS accessibility queries and native notifications.
    headless: bool = false,
    /// Optional native host handle (`NSView*` on macOS, `HWND` on Windows; any non-null
    /// value turns the AT-SPI bus on for Linux, which needs no window handle).
    host_handle: ?*anyopaque = null,
    /// Optional override for assistive technology status (null polls OS periodically).
    force_active: ?bool = null,
    /// Number of inactive frames between OS assistive-technology polls.
    poll_interval_frames: u32 = 60,
};

/// Result of feeding one frame into `Bridge.update_frame`.
pub const UpdateResult = union(enum) {
    /// Assistive technology is inactive or headless: zero tree build or diff work performed.
    skipped,
    /// Active tree matched the previous frame with no changes.
    unchanged,
    /// Active tree changed and emitted this many platform events.
    updated: usize,
};

/// Per-window accessibility bridge owning the previous semantic tree and native proxy state.
pub const Bridge = struct {
    gpa: Allocator,
    config: Config,
    prev_tree: a11y.Tree = .empty,
    last_events: []PlatformEvent = &.{},
    cached_active: bool = false,
    poll_countdown: u32 = 0,
    frames_skipped: u64 = 0,
    frames_updated: u64 = 0,
    events_dispatched: u64 = 0,
    darwin_proxies: Darwin.ProxyStore = .{},
    linux_bus: a11y_linux.Bus = .{},
    /// The UIA link of the Windows host window: a COM-counted object that UIA clients also
    /// hold, so it can outlive this bridge (`a11y_uia.Host`).
    uia_host: ?*a11y_uia.Host = null,

    pub fn init(gpa: Allocator, config: Config) Bridge {
        var bridge: Bridge = .{
            .gpa = gpa,
            .config = config,
        };
        bridge.attach_uia();
        return bridge;
    }

    pub fn deinit(bridge: *Bridge) void {
        bridge.detach_uia();
        bridge.darwin_proxies.deinit(bridge.gpa);
        bridge.linux_bus.deinit();
        bridge.prev_tree.deinit(bridge.gpa);
        if (bridge.last_events.len > 0) bridge.gpa.free(bridge.last_events);
        bridge.last_events = &.{};
    }

    pub fn set_host_handle(bridge: *Bridge, handle: ?*anyopaque) void {
        bridge.detach_uia();
        bridge.config.host_handle = handle;
        bridge.attach_uia();
    }

    /// Hooks the Windows host window so that UIA can ask for the root before any client
    /// listens; the bridge reads `UiaClientsAreListening` only after a client asked.
    fn attach_uia(bridge: *Bridge) void {
        if (builtin.os.tag != .windows) return;
        if (bridge.config.backend != .windows_uia) return;
        if (bridge.config.headless) return;
        const window = bridge.config.host_handle orelse return;
        // COM objects can outlive the bridge and its allocator: they use the process one.
        bridge.uia_host = a11y_uia.Host.attach(std.heap.smp_allocator, window) catch |err| {
            std.log.scoped(.a11y).warn("UIA window hook failed: {t}", .{err});
            return;
        };
        bridge.refresh_views();
    }

    fn detach_uia(bridge: *Bridge) void {
        const host = bridge.uia_host orelse return;
        host.detach();
        bridge.uia_host = null;
    }

    /// The one refresh of every view of `prev_tree`; call it after each change of the tree.
    fn refresh_views(bridge: *Bridge) void {
        if (bridge.uia_host) |host| host.tree = bridge.prev_tree;
    }

    pub fn set_force_active(bridge: *Bridge, active: ?bool) void {
        bridge.config.force_active = active;
        bridge.poll_countdown = 0;
    }

    pub fn is_active(bridge: *Bridge) bool {
        if (bridge.config.force_active) |forced| return forced;
        if (bridge.config.headless or bridge.config.backend == .noop) return false;
        if (bridge.uia_host) |host| {
            if (host.take_request()) bridge.poll_countdown = 0;
        }
        if (bridge.poll_countdown == 0) {
            bridge.cached_active = is_os_assistive_active(bridge.config.backend);
            bridge.poll_countdown = if (bridge.config.poll_interval_frames > 0)
                bridge.config.poll_interval_frames - 1
            else
                0;
        } else {
            bridge.poll_countdown -= 1;
        }
        return bridge.cached_active;
    }

    pub fn current_tree(bridge: *const Bridge) *const a11y.Tree {
        return &bridge.prev_tree;
    }

    /// Processes a finished `ymui.Frame`. Short-circuits with zero allocations when inactive.
    pub fn update_frame(
        bridge: *Bridge,
        frame: *const command.Frame,
        maybe_ctx: ?*const context.Context,
    ) Allocator.Error!UpdateResult {
        if (!bridge.is_active()) {
            bridge.frames_skipped += 1;
            if (!bridge.prev_tree.is_empty()) {
                bridge.prev_tree.deinit(bridge.gpa);
                bridge.refresh_views();
                bridge.darwin_proxies.deinit(bridge.gpa);
            }
            // The AT-SPI connection closes with the screen reader; it opens again on demand.
            bridge.linux_bus.deinit();
            if (bridge.last_events.len > 0) {
                bridge.gpa.free(bridge.last_events);
                bridge.last_events = &.{};
            }
            return .skipped;
        }

        var next_tree = if (maybe_ctx) |ctx|
            try a11y.build_with_context(bridge.gpa, frame, ctx)
        else
            try a11y.build(bridge.gpa, frame);
        errdefer next_tree.deinit(bridge.gpa);

        var frame_diff = try a11y.diff(bridge.gpa, &bridge.prev_tree, &next_tree);
        defer frame_diff.deinit(bridge.gpa);

        if (frame_diff.is_empty()) {
            bridge.prev_tree.deinit(bridge.gpa);
            bridge.prev_tree = next_tree;
            bridge.refresh_views();
            bridge.serve_idle();
            return .unchanged;
        }

        const translated = try translate_diff(bridge.gpa, bridge.config.backend, &frame_diff);
        errdefer if (translated.len > 0) bridge.gpa.free(translated);

        if (!bridge.config.headless) {
            if (bridge.config.host_handle) |host| {
                errdefer bridge.refresh_views();
                try bridge.dispatch_native(host, &next_tree, translated);
            }
        }

        if (bridge.last_events.len > 0) bridge.gpa.free(bridge.last_events);
        bridge.last_events = translated;
        bridge.prev_tree.deinit(bridge.gpa);
        bridge.prev_tree = next_tree;
        bridge.refresh_views();
        bridge.frames_updated += 1;
        bridge.events_dispatched += translated.len;
        return .{ .updated = translated.len };
    }

    /// Answers AT-SPI method calls on frames with no change, so a client never waits for one.
    fn serve_idle(bridge: *Bridge) void {
        if (builtin.os.tag != .linux) return;
        if (bridge.config.backend != .linux_atspi) return;
        if (bridge.config.headless) return;
        if (bridge.config.host_handle == null) return;
        bridge.linux_bus.serve(&bridge.prev_tree);
    }
    fn dispatch_native(
        bridge: *Bridge,
        host: *anyopaque,
        tree: *const a11y.Tree,
        events: []const PlatformEvent,
    ) Allocator.Error!void {
        switch (bridge.config.backend) {
            .macos_nsaccessibility => {
                if (builtin.os.tag != .macos) return;
                try bridge.darwin_proxies.sync_tree(bridge.gpa, host, tree);
                for (events) |ev| switch (ev) {
                    .macos_nsaccessibility => |m| {
                        bridge.darwin_proxies.post(host, m.target, m.notification);
                    },
                    else => {},
                };
            },
            .windows_uia => {
                if (builtin.os.tag != .windows) return;
                const uia_host = bridge.uia_host orelse return;
                // The elements resolve against the new tree during the raise calls.
                uia_host.tree = tree.*;
                for (events) |ev| switch (ev) {
                    .windows_uia => |w| uia_host.dispatch(w.target, w.notification),
                    else => {},
                };
            },
            .linux_atspi => {
                if (builtin.os.tag != .linux) return;
                for (events) |ev| switch (ev) {
                    .linux_atspi => |l| bridge.linux_bus.dispatch(tree, l.target, l.signal),
                    else => {},
                };
                bridge.linux_bus.serve(tree);
            },
            .noop => {},
        }
    }
};

/// Closed set of `IRawElementProviderFragment::Navigate` directions (`NavigateDirection`).
pub const UiaNavigateDirection = enum(i32) {
    parent = 0,
    next_sibling = 1,
    previous_sibling = 2,
    first_child = 3,
    last_child = 4,
};

/// Navigates the UIA fragment tree from `from`. `.none` is the host window's fragment root
/// (the parent of every root node, and no element past the ends).
pub fn uia_navigate(
    tree: *const a11y.Tree,
    from: a11y.NodeIndex,
    direction: UiaNavigateDirection,
) a11y.NodeIndex {
    const children = if (from == .none) tree.roots else tree.children_of(tree.node_at(from).*);
    switch (direction) {
        .first_child => return if (children.len > 0) children[0] else .none,
        .last_child => return if (children.len > 0) children[children.len - 1] else .none,
        .parent => return if (from == .none) .none else tree.node_at(from).parent,
        .next_sibling, .previous_sibling => {},
    }
    if (from == .none) return .none;
    const parent = tree.node_at(from).parent;
    const siblings = if (parent == .none) tree.roots else tree.children_of(tree.node_at(parent).*);
    const at = std.mem.findScalar(a11y.NodeIndex, siblings, from) orelse return .none;
    return switch (direction) {
        .next_sibling => if (at + 1 < siblings.len) siblings[at + 1] else .none,
        .previous_sibling => if (at > 0) siblings[at - 1] else .none,
        .parent, .first_child, .last_child => unreachable,
    };
}

/// Closed set of UIA `LiveSetting` values (`UIA_LiveSettingPropertyId`).
pub const UiaLiveSetting = enum(i32) {
    off = 0,
    polite = 1,
    assertive = 2,
};

/// The UIA properties a fragment provider reports for one node (`GetPropertyValue` and
/// `get_BoundingRectangle`).
pub const UiaElement = struct {
    control_type: UiaControlType,
    name: []const u8,
    value: []const u8,
    is_enabled: bool,
    has_keyboard_focus: bool,
    is_keyboard_focusable: bool,
    is_selected: bool,
    toggle_on: bool,
    expanded: bool,
    live_setting: UiaLiveSetting,
    bounds: Rect,
};

/// The UIA properties of `node`.
pub fn uia_element(tree: *const a11y.Tree, node: a11y.Node) UiaElement {
    const focusable = switch (map_windows_role(node.role)) {
        .button,
        .check_box,
        .combo_box,
        .edit,
        .hyperlink,
        .list_item,
        .menu_item,
        .radio_button,
        .slider,
        .tab_item,
        .tree_item,
        => true,
        .image,
        .menu,
        .progress_bar,
        .status_bar,
        .text,
        .custom,
        .group,
        .data_item,
        .window,
        .table,
        => false,
    };
    return .{
        .control_type = map_windows_role(node.role),
        .name = tree.name_of(node),
        .value = tree.value_of(node),
        .is_enabled = !node.state.disabled,
        .has_keyboard_focus = node.state.focused,
        .is_keyboard_focusable = focusable and !node.state.disabled,
        .is_selected = node.state.selected,
        .toggle_on = node.state.on,
        .expanded = node.state.expanded,
        .live_setting = if (node.role == .status) .polite else .off,
        .bounds = node.rect,
    };
}

/// Deepest tree `format_tree_dump` walks.
pub const DUMP_DEPTH_MAX = 64;
/// Most nodes `format_tree_dump` holds on its walk stack at once.
pub const DUMP_STACK_MAX = 512;

pub const DumpError = std.Io.Writer.Error || error{ TreeTooDeep, TreeTooWide };

/// Writes the tree as `backend` projects it, one node per line in document order, indented
/// two spaces per level: platform role (and subrole, control type or AT-SPI role), label,
/// value, states and bounds. The text is deterministic, for snapshot tests on any host.
pub fn format_tree_dump(
    backend: Backend,
    tree: *const a11y.Tree,
    w: *std.Io.Writer,
) DumpError!void {
    const Entry = struct { index: a11y.NodeIndex, depth: u32 };
    var stack_buffer: [DUMP_STACK_MAX]Entry = undefined;
    var stack: std.ArrayList(Entry) = .initBuffer(&stack_buffer);
    var roots = std.mem.reverseIterator(tree.roots);
    while (roots.next()) |root| {
        stack.appendBounded(.{ .index = root, .depth = 0 }) catch return error.TreeTooWide;
    }
    while (stack.pop()) |entry| {
        if (entry.depth >= DUMP_DEPTH_MAX) return error.TreeTooDeep;
        const node = tree.node_at(entry.index).*;
        try w.splatByteAll(' ', entry.depth * 2);
        try write_dump_line(backend, tree, node, w);
        var children = std.mem.reverseIterator(tree.children_of(node));
        while (children.next()) |child| {
            const next: Entry = .{ .index = child, .depth = entry.depth + 1 };
            stack.appendBounded(next) catch return error.TreeTooWide;
        }
    }
}

fn write_dump_line(
    backend: Backend,
    tree: *const a11y.Tree,
    node: a11y.Node,
    w: *std.Io.Writer,
) std.Io.Writer.Error!void {
    switch (backend) {
        .macos_nsaccessibility => {
            const mapping = map_macos_role(node.role);
            try w.writeAll(mapping.role.raw_name());
            if (mapping.subrole) |subrole| try w.print("/{s}", .{subrole.raw_name()});
        },
        .windows_uia => {
            const control = map_windows_role(node.role);
            try w.print("{t}({d})", .{ control, @backingInt(control) });
        },
        .linux_atspi => {
            const role = a11y_linux.map_role(node.role);
            try w.print("{s}({d})", .{ role.role_name(), @backingInt(role) });
        },
        .noop => try w.print("{t}", .{node.role}),
    }
    try w.print(" \"{s}\"", .{tree.name_of(node)});
    const value = tree.value_of(node);
    if (value.len > 0) try w.print(" value=\"{s}\"", .{value});
    try w.writeAll(" [");
    try write_dump_states(backend, tree, node, w);
    const r = node.rect;
    try w.print("] @{d},{d} {d}x{d}\n", .{ r.x, r.y, r.width, r.height });
}

fn write_dump_states(
    backend: Backend,
    tree: *const a11y.Tree,
    node: a11y.Node,
    w: *std.Io.Writer,
) std.Io.Writer.Error!void {
    var first = true;
    switch (backend) {
        .macos_nsaccessibility => {
            const flags = [_]struct { on: bool, name: []const u8 }{
                .{ .on = !node.state.disabled, .name = "AXEnabled" },
                .{ .on = node.state.focused, .name = "AXFocused" },
                .{ .on = node.state.selected, .name = "AXSelected" },
                .{ .on = node.state.on, .name = "AXValue=1" },
                .{ .on = node.state.expanded, .name = "AXExpanded" },
                .{ .on = node.state.invalid, .name = "AXInvalid" },
            };
            for (flags) |flag| if (flag.on) {
                try write_state(w, &first, flag.name);
            };
        },
        .windows_uia => {
            const element = uia_element(tree, node);
            const flags = [_]struct { on: bool, name: []const u8 }{
                .{ .on = element.is_enabled, .name = "IsEnabled" },
                .{ .on = element.is_keyboard_focusable, .name = "IsKeyboardFocusable" },
                .{ .on = element.has_keyboard_focus, .name = "HasKeyboardFocus" },
                .{ .on = element.is_selected, .name = "IsSelected" },
                .{ .on = element.toggle_on, .name = "ToggleState=On" },
                .{ .on = element.expanded, .name = "ExpandCollapseState=Expanded" },
                .{ .on = element.live_setting == .polite, .name = "LiveSetting=Polite" },
            };
            for (flags) |flag| if (flag.on) {
                try write_state(w, &first, flag.name);
            };
        },
        .linux_atspi => {
            const set = a11y_linux.states_of(node);
            var it = set.iterator();
            while (it.next()) |state| try write_state(w, &first, @tagName(state));
        },
        .noop => {},
    }
}

fn write_state(w: *std.Io.Writer, first: *bool, name: []const u8) std.Io.Writer.Error!void {
    if (!first.*) try w.writeByte(' ');
    first.* = false;
    try w.writeAll(name);
}
