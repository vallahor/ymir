//! Windows UI Automation provider for `a11y_platform`: COM objects for
//! `IRawElementProviderSimple`, `IRawElementProviderFragment` and
//! `IRawElementProviderFragmentRoot` over the bridge's `ymui.a11y` tree, the window hook that
//! gives the fragment root to UIA (`WM_GETOBJECT`), and the event calls
//! (`UiaRaiseAutomationEvent`, `UiaRaiseAutomationPropertyChangedEvent`,
//! `UiaRaiseStructureChangedEvent`) on the element of each changed node.
//! `uiautomationcore.dll` and `oleaut32.dll` load at run time. Off Windows the method tables use
//! the C calling convention, so the tests run the COM objects on any host.

const std = @import("std");
const builtin = @import("builtin");
const ymui = @import("ymui");
const a11y_platform = @import("a11y_platform.zig");

const Allocator = std.mem.Allocator;
const GUID = std.os.windows.GUID;
const a11y = ymui.a11y;
const Id = ymui.Id;
const Rect = ymui.metrics.Rect;
const UiaProperty = a11y_platform.UiaProperty;
const UiaNotification = a11y_platform.UiaNotification;
const UiaNavigateDirection = a11y_platform.UiaNavigateDirection;

pub const HRESULT = i32;

/// The COM calling convention; the C one lets the tests call the method tables on any host.
pub const WINAPI: std.builtin.CallingConvention = if (builtin.os.tag == .windows) .winapi else .c;

pub const S_OK: HRESULT = 0;
pub const E_NOINTERFACE: HRESULT = @bitCast(@as(u32, 0x80004002));
pub const E_POINTER: HRESULT = @bitCast(@as(u32, 0x80004003));
pub const E_FAIL: HRESULT = @bitCast(@as(u32, 0x80004005));
pub const E_OUTOFMEMORY: HRESULT = @bitCast(@as(u32, 0x8007000e));
pub const E_INVALIDARG: HRESULT = @bitCast(@as(u32, 0x80070057));
pub const UIA_E_ELEMENTNOTAVAILABLE: HRESULT = @bitCast(@as(u32, 0x80040201));

pub const IID_UNKNOWN = GUID.parse("{00000000-0000-0000-c000-000000000046}");
pub const IID_SIMPLE = GUID.parse("{d6dd68d1-86fd-4332-8666-9abedea2d24c}");
pub const IID_FRAGMENT = GUID.parse("{f7063da8-8359-439c-9297-bbc5299a7d87}");
pub const IID_FRAGMENT_ROOT = GUID.parse("{620ce2a5-ab8f-40a9-86cb-de3c75599b58}");

/// `ProviderOptions_ServerSideProvider | ProviderOptions_UseComThreading`: UIA calls the
/// provider on the GUI thread that made it, so the tree view never changes during a call.
pub const PROVIDER_OPTIONS: i32 = 0x2 | 0x20;
/// `UiaAppendRuntimeId`: the runtime id starts with the host window's id.
pub const APPEND_RUNTIME_ID: i32 = 3;
/// `UiaRootObjectId`: the `WM_GETOBJECT` object id that asks for the UIA root.
pub const ROOT_OBJECT_ID: i32 = -25;
const VARIANT_TRUE: i16 = -1;
const VARIANT_FALSE: i16 = 0;
/// UTF-16 units of one name or value given to UIA.
const STRING_UNITS_MAX = 1024;
/// Levels that the hit test descends.
const HIT_DEPTH_MAX = 64;
const USER_DEFAULT_DPI = 96.0;

/// Closed set of `StructureChangeType` values that the bridge raises.
pub const StructureChange = enum(i32) {
    child_added = 0,
    child_removed = 1,
};

/// Closed set of `VARENUM` tags that the provider writes.
pub const VarType = enum(u16) {
    empty = 0,
    i4 = 3,
    bstr = 8,
    boolean = 11,
};

/// The COM `VARIANT`: a type tag and an 8- or 16-byte value.
pub const Variant = extern struct {
    tag: VarType = .empty,
    reserved: [3]u16 = @splat(0),
    value: extern union {
        i4: i32,
        boolean: i16,
        bstr: ?[*:0]u16,
        r8: f64,
        record: [2]usize,
    } = .{ .record = @splat(0) },
};

comptime {
    std.debug.assert(@sizeOf(Variant) == 8 + 2 * @sizeOf(usize));
}

/// The UIA `UiaRect`: screen pixels.
pub const UiaRect = extern struct {
    left: f64 = 0,
    top: f64 = 0,
    width: f64 = 0,
    height: f64 = 0,
};

/// A COM object: its first word points at its method table.
pub const Object = extern struct {
    vtable: [*]const *const anyopaque,
};

pub const SafeArray = opaque {};

/// The entry points loaded from `uiautomationcore.dll` and `oleaut32.dll`; null off Windows or
/// when a library is missing.
const Api = struct {
    host_provider: ?*const fn (*anyopaque, *?*Object) callconv(WINAPI) HRESULT = null,
    raise_event: ?*const fn (*Object, i32) callconv(WINAPI) HRESULT = null,
    raise_property: ?*const fn (*Object, i32, Variant, Variant) callconv(WINAPI) HRESULT = null,
    raise_structure: ?*const fn (*Object, i32, [*]const i32, i32) callconv(WINAPI) HRESULT = null,
    return_provider: ?*const fn (*anyopaque, usize, isize, ?*Object) callconv(WINAPI) isize = null,
    clients_listening: ?*const fn () callconv(WINAPI) i32 = null,
    alloc_string: ?*const fn ([*]const u16, u32) callconv(WINAPI) ?[*:0]u16 = null,
    free_string: ?*const fn (?[*:0]u16) callconv(WINAPI) void = null,
    create_vector: ?*const fn (u16, i32, u32) callconv(WINAPI) ?*SafeArray = null,
    put_element: ?*const fn (*SafeArray, *const i32, *const anyopaque) callconv(WINAPI) HRESULT =
        null,
};

var api: Api = .{};
var api_loaded = false;

const Win32 = if (builtin.os.tag == .windows) struct {
    const HWND = *anyopaque;
    extern "kernel32" fn LoadLibraryW(name: [*:0]const u16) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetProcAddress(
        module: *anyopaque,
        name: [*:0]const u8,
    ) callconv(.winapi) ?*const anyopaque;
    extern "user32" fn SetWindowLongPtrW(
        window: HWND,
        index: i32,
        value: isize,
    ) callconv(.winapi) isize;
    extern "user32" fn CallWindowProcW(
        previous: isize,
        window: HWND,
        message: u32,
        wparam: usize,
        lparam: isize,
    ) callconv(.winapi) isize;
    extern "user32" fn DefWindowProcW(
        window: HWND,
        message: u32,
        wparam: usize,
        lparam: isize,
    ) callconv(.winapi) isize;
    extern "user32" fn SetPropW(
        window: HWND,
        name: [*:0]const u16,
        data: ?*anyopaque,
    ) callconv(.winapi) i32;
    extern "user32" fn GetPropW(window: HWND, name: [*:0]const u16) callconv(.winapi) ?*anyopaque;
    extern "user32" fn RemovePropW(
        window: HWND,
        name: [*:0]const u16,
    ) callconv(.winapi) ?*anyopaque;
    extern "user32" fn ClientToScreen(window: HWND, point: *[2]i32) callconv(.winapi) i32;
    extern "user32" fn GetDpiForWindow(window: HWND) callconv(.winapi) u32;

    const GWLP_WNDPROC: i32 = -4;
    const WM_GETOBJECT: u32 = 0x003d;
    const WM_NCDESTROY: u32 = 0x0082;
    const PROPERTY_NAME = std.unicode.utf8ToUtf16LeStringLiteral("ymir.a11y.uia");
} else struct {};

fn load_api() void {
    if (api_loaded) return;
    api_loaded = true;
    if (builtin.os.tag != .windows) return;
    const uia_name = std.unicode.utf8ToUtf16LeStringLiteral("uiautomationcore.dll");
    if (Win32.LoadLibraryW(uia_name)) |module| {
        api.host_provider = @ptrCast(Win32.GetProcAddress(module, "UiaHostProviderFromHwnd"));
        api.raise_event = @ptrCast(Win32.GetProcAddress(module, "UiaRaiseAutomationEvent"));
        api.raise_property = @ptrCast(
            Win32.GetProcAddress(module, "UiaRaiseAutomationPropertyChangedEvent"),
        );
        api.raise_structure = @ptrCast(
            Win32.GetProcAddress(module, "UiaRaiseStructureChangedEvent"),
        );
        api.return_provider = @ptrCast(Win32.GetProcAddress(module, "UiaReturnRawElementProvider"));
        api.clients_listening = @ptrCast(Win32.GetProcAddress(module, "UiaClientsAreListening"));
    }
    const ole_name = std.unicode.utf8ToUtf16LeStringLiteral("oleaut32.dll");
    if (Win32.LoadLibraryW(ole_name)) |module| {
        api.alloc_string = @ptrCast(Win32.GetProcAddress(module, "SysAllocStringLen"));
        api.free_string = @ptrCast(Win32.GetProcAddress(module, "SysFreeString"));
        api.create_vector = @ptrCast(Win32.GetProcAddress(module, "SafeArrayCreateVector"));
        api.put_element = @ptrCast(Win32.GetProcAddress(module, "SafeArrayPutElement"));
    }
}

/// Whether a UIA client (a screen reader, an inspector) listens for events.
pub fn clients_listening() bool {
    load_api();
    const listening = api.clients_listening orelse return false;
    return listening() != 0;
}

/// The runtime id of a node: the host window's id, then the 64-bit `Id` in two halves.
pub fn runtime_id_of(id: Id) [3]i32 {
    const raw: u64 = @backingInt(id);
    return .{
        APPEND_RUNTIME_ID,
        @bitCast(@as(u32, @truncate(raw))),
        @bitCast(@as(u32, @truncate(raw >> 32))),
    };
}

/// Where the client area starts on the screen, and the physical pixels per logical pixel.
pub const Origin = struct {
    x: f64 = 0,
    y: f64 = 0,
    scale: f64 = 1,
};

/// A node rectangle (logical client pixels) in screen pixels.
pub fn screen_rect(rect: Rect, origin: Origin) UiaRect {
    return .{
        .left = origin.x + @as(f64, rect.x) * origin.scale,
        .top = origin.y + @as(f64, rect.y) * origin.scale,
        .width = @as(f64, rect.width) * origin.scale,
        .height = @as(f64, rect.height) * origin.scale,
    };
}

/// The deepest node whose rectangle holds the point; the last sibling wins (drawn on top).
pub fn hit_test(tree: *const a11y.Tree, point: ymui.metrics.Point) a11y.NodeIndex {
    var found: a11y.NodeIndex = .none;
    var candidates: []const a11y.NodeIndex = tree.roots;
    for (0..HIT_DEPTH_MAX) |_| {
        var next: a11y.NodeIndex = .none;
        for (candidates) |candidate| {
            if (tree.node_at(candidate).rect.contains(point)) next = candidate;
        }
        if (next == .none) break;
        found = next;
        candidates = tree.children_of(tree.node_at(next).*);
    }
    return found;
}

/// The UTF-16 form of `text` as a `BSTR`, cut at a codepoint after `STRING_UNITS_MAX` units.
fn bstr(text: []const u8) Variant {
    const alloc_string = api.alloc_string orelse return .{};
    var units: [STRING_UNITS_MAX]u16 = undefined;
    var count: u32 = 0;
    const view = std.unicode.Utf8View.init(text) catch return .{};
    var codepoints = view.iterator();
    while (codepoints.nextCodepoint()) |codepoint| {
        const width: u32 = if (codepoint < 0x10000) 1 else 2;
        if (count + width > STRING_UNITS_MAX) break;
        if (width == 1) {
            units[count] = std.mem.nativeToLittle(u16, @intCast(codepoint));
        } else {
            const high: u16 = @intCast(0xd800 + ((codepoint - 0x10000) >> 10));
            const low: u16 = @intCast(0xdc00 + ((codepoint - 0x10000) & 0x3ff));
            units[count] = std.mem.nativeToLittle(u16, high);
            units[count + 1] = std.mem.nativeToLittle(u16, low);
        }
        count += width;
    }
    const string = alloc_string(&units, count) orelse return .{};
    return .{ .tag = .bstr, .value = .{ .bstr = string } };
}

fn integer(value: i32) Variant {
    return .{ .tag = .i4, .value = .{ .i4 = value } };
}

fn boolean(value: bool) Variant {
    const raw: i16 = if (value) VARIANT_TRUE else VARIANT_FALSE;
    return .{ .tag = .boolean, .value = .{ .boolean = raw } };
}

/// The value of one property; the caller owns a `BSTR` in it.
pub fn property_variant(element: a11y_platform.UiaElement, property: UiaProperty) Variant {
    return switch (property) {
        // `get_BoundingRectangle` serves the bounds; UIA reads them again on the change.
        .bounding_rectangle => .{},
        .control_type => integer(@backingInt(element.control_type)),
        .name => bstr(element.name),
        .has_keyboard_focus => boolean(element.has_keyboard_focus),
        .is_keyboard_focusable => boolean(element.is_keyboard_focusable),
        .is_enabled => boolean(element.is_enabled),
        .value_value => bstr(element.value),
        .expand_collapse_state => integer(if (element.expanded) 1 else 0),
        .selection_item_is_selected => boolean(element.is_selected),
        .toggle_state => integer(if (element.toggle_on) 1 else 0),
        .live_setting => integer(@backingInt(element.live_setting)),
    };
}

fn free_variant(value: Variant) void {
    if (value.tag != .bstr) return;
    const free_string = api.free_string orelse return;
    free_string(value.value.bstr);
}

/// One window's link to UIA. UIA clients hold elements and each element holds its host, so
/// the host lives until the bridge and the last element release it.
pub const Host = struct {
    references: std.atomic.Value(u32) = .init(1),
    gpa: Allocator,
    /// The window (`HWND`) while hooked; an OS handle, not memory that this module owns.
    window: ?*anyopaque = null,
    /// False after `detach`: every element then reports `UIA_E_ELEMENTNOTAVAILABLE`.
    live: bool = true,
    /// A view of the bridge's current tree. The bridge owns the tree and sets this view each
    /// time it replaces the tree (`Bridge.refresh_views`).
    tree: a11y.Tree = .empty,
    /// Set when UIA asked for the root; the bridge then asks for listeners at once.
    requested: bool = false,
    previous_proc: isize = 0,

    pub const AttachError = Allocator.Error || error{HookFailed};

    /// A host with no window: the tests use it to call the COM objects.
    pub fn create(gpa: Allocator) Allocator.Error!*Host {
        load_api();
        const host = try gpa.create(Host);
        host.* = .{ .gpa = gpa };
        return host;
    }

    /// A host that answers `WM_GETOBJECT` for `window` (an `HWND`).
    pub fn attach(gpa: Allocator, window: *anyopaque) AttachError!*Host {
        const host = try create(gpa);
        if (builtin.os.tag != .windows) return host;
        if (Win32.SetPropW(window, Win32.PROPERTY_NAME, host) == 0) {
            host.release();
            return error.HookFailed;
        }
        host.window = window;
        const proc: isize = @bitCast(@intFromPtr(&window_proc));
        host.previous_proc = Win32.SetWindowLongPtrW(window, Win32.GWLP_WNDPROC, proc);
        if (host.previous_proc == 0) {
            _ = Win32.RemovePropW(window, Win32.PROPERTY_NAME);
            host.window = null;
            host.release();
            return error.HookFailed;
        }
        return host;
    }

    /// Unhooks the window, ends every element and drops the bridge's reference.
    pub fn detach(host: *Host) void {
        host.unhook();
        host.live = false;
        host.tree = .empty;
        host.release();
    }

    fn unhook(host: *Host) void {
        if (builtin.os.tag != .windows) return;
        const window = host.window orelse return;
        _ = Win32.SetWindowLongPtrW(window, Win32.GWLP_WNDPROC, host.previous_proc);
        _ = Win32.RemovePropW(window, Win32.PROPERTY_NAME);
        // UIA drops its references to the root of this window.
        if (api.return_provider) |give| _ = give(window, 0, 0, null);
        host.window = null;
    }

    pub fn retain(host: *Host) void {
        _ = host.references.fetchAdd(1, .monotonic);
    }

    pub fn release(host: *Host) void {
        const before = host.references.fetchSub(1, .acq_rel);
        std.debug.assert(before > 0);
        if (before == 1) host.gpa.destroy(host);
    }

    /// Whether UIA asked for the root since the last call.
    pub fn take_request(host: *Host) bool {
        const requested = host.requested;
        host.requested = false;
        return requested;
    }

    fn origin(host: *const Host) Origin {
        if (builtin.os.tag != .windows) return .{};
        const window = host.window orelse return .{};
        var point: [2]i32 = .{ 0, 0 };
        _ = Win32.ClientToScreen(window, &point);
        const dpi = Win32.GetDpiForWindow(window);
        const scale: f64 = if (dpi == 0) 1 else @as(f64, @floatFromInt(dpi)) / USER_DEFAULT_DPI;
        return .{ .x = @floatFromInt(point[0]), .y = @floatFromInt(point[1]), .scale = scale };
    }

    /// Raises one translated diff event on the element of its node.
    pub fn dispatch(host: *Host, target: Id, notification: UiaNotification) void {
        if (!host.live) return;
        if (target == .none) return;
        if (notification.event == .structure_changed) return host.raise_structure(target);
        const index = host.tree.find(target) orelse return;
        const element = Element.create(host, target) catch return;
        defer _ = element.release();
        if (notification.property) |property| {
            if (api.raise_property) |raise| {
                const node = host.tree.node_at(index).*;
                const uia_el = a11y_platform.uia_element(&host.tree, node);
                const value = property_variant(uia_el, property);
                defer free_variant(value);
                _ = raise(&element.simple, @backingInt(property), .{}, value);
            }
        }
        if (notification.event == .automation_property_changed) return;
        const raise = api.raise_event orelse return;
        _ = raise(&element.simple, @backingInt(notification.event));
    }

    /// An added node raises on itself; a removed one raises on the root with its runtime id.
    fn raise_structure(host: *Host, target: Id) void {
        const raise = api.raise_structure orelse return;
        const ids = runtime_id_of(target);
        const added = host.tree.find(target) != null;
        const element = Element.create(host, if (added) target else .none) catch return;
        defer _ = element.release();
        const change: StructureChange = if (added) .child_added else .child_removed;
        _ = raise(&element.simple, @backingInt(change), &ids, ids.len);
    }
};

/// The window procedure that gives UIA the fragment root, then calls the window's own.
fn window_proc(
    window: *anyopaque,
    message: u32,
    wparam: usize,
    lparam: isize,
) callconv(WINAPI) isize {
    if (builtin.os.tag != .windows) unreachable;
    const data = Win32.GetPropW(window, Win32.PROPERTY_NAME) orelse
        return Win32.DefWindowProcW(window, message, wparam, lparam);
    const host: *Host = @ptrCast(@alignCast(data));
    const previous = host.previous_proc;
    switch (message) {
        Win32.WM_GETOBJECT => if (@as(i32, @truncate(lparam)) == ROOT_OBJECT_ID) {
            host.requested = true;
            if (api.return_provider) |give| {
                if (Element.create(host, .none)) |root| {
                    defer _ = root.release();
                    return give(window, wparam, lparam, &root.simple);
                } else |_| {}
            }
        },
        Win32.WM_NCDESTROY => host.unhook(),
        else => {},
    }
    return Win32.CallWindowProcW(previous, window, message, wparam, lparam);
}

/// Which interface of an element a call gives out.
pub const Interface = enum { simple, fragment, fragment_root };

/// One UIA element: a node of the host's tree by `Id`, resolved at each call, or the window's
/// fragment root (`Id.none`). Reference counted by COM.
pub const Element = struct {
    simple: Object = .{ .vtable = &SIMPLE_TABLE },
    fragment: Object = .{ .vtable = &FRAGMENT_TABLE },
    fragment_root: Object = .{ .vtable = &ROOT_TABLE },
    references: std.atomic.Value(u32) = .init(1),
    /// The COM reference to the host that this element holds until its last release.
    host: *Host,
    id: Id,

    pub fn create(host: *Host, id: Id) Allocator.Error!*Element {
        const element = try host.gpa.create(Element);
        element.* = .{ .host = host, .id = id };
        host.retain();
        return element;
    }

    pub fn interface(element: *Element, which: Interface) *Object {
        return switch (which) {
            .simple => &element.simple,
            .fragment => &element.fragment,
            .fragment_root => &element.fragment_root,
        };
    }

    fn retain(element: *Element) u32 {
        return element.references.fetchAdd(1, .monotonic) + 1;
    }

    pub fn release(element: *Element) u32 {
        const before = element.references.fetchSub(1, .acq_rel);
        std.debug.assert(before > 0);
        if (before == 1) {
            const host = element.host;
            host.gpa.destroy(element);
            host.release();
        }
        return before - 1;
    }

    fn query(element: *Element, iid: *const GUID, out: ?*?*Object) HRESULT {
        const slot = out orelse return E_POINTER;
        slot.* = null;
        const which: Interface = if (std.meta.eql(iid.*, IID_UNKNOWN))
            .simple
        else if (std.meta.eql(iid.*, IID_SIMPLE))
            .simple
        else if (std.meta.eql(iid.*, IID_FRAGMENT))
            .fragment
        else if (std.meta.eql(iid.*, IID_FRAGMENT_ROOT) and element.id == .none)
            .fragment_root
        else
            return E_NOINTERFACE;
        _ = element.retain();
        slot.* = element.interface(which);
        return S_OK;
    }

    /// The node of this element in the current tree; null when it is gone or the root.
    fn node(element: *const Element) ?a11y.NodeIndex {
        return element.host.tree.find(element.id);
    }

    fn available(element: *const Element) bool {
        if (!element.host.live) return false;
        if (element.id == .none) return true;
        return element.node() != null;
    }

    /// Gives out a new element for `id` through `slot`.
    fn give(element: *const Element, id: Id, which: Interface, slot: *?*Object) HRESULT {
        const other = Element.create(element.host, id) catch return E_OUTOFMEMORY;
        slot.* = other.interface(which);
        return S_OK;
    }
};

/// The `IUnknown` methods of one interface of `Element`.
fn Unknown(comptime field: []const u8) type {
    return struct {
        fn of(this: *Object) *Element {
            return @alignCast(@fieldParentPtr(field, this));
        }

        fn query(this: *Object, iid: *const GUID, out: ?*?*Object) callconv(WINAPI) HRESULT {
            return of(this).query(iid, out);
        }

        fn add_ref(this: *Object) callconv(WINAPI) u32 {
            return of(this).retain();
        }

        fn release(this: *Object) callconv(WINAPI) u32 {
            return of(this).release();
        }
    };
}

const SimpleUnknown = Unknown("simple");
const FragmentUnknown = Unknown("fragment");
const RootUnknown = Unknown("fragment_root");

/// Method numbers, counted from the start of `IUnknown`.
pub const Slot = struct {
    pub const query = 0;
    pub const add_ref = 1;
    pub const release = 2;
    pub const simple_provider_options = 3;
    pub const simple_pattern_provider = 4;
    pub const simple_property_value = 5;
    pub const simple_host_provider = 6;
    pub const fragment_navigate = 3;
    pub const fragment_runtime_id = 4;
    pub const fragment_bounding_rectangle = 5;
    pub const fragment_embedded_roots = 6;
    pub const fragment_set_focus = 7;
    pub const fragment_root = 8;
    pub const root_element_from_point = 3;
    pub const root_focus = 4;
};

const SIMPLE_TABLE = [_]*const anyopaque{
    @ptrCast(&SimpleUnknown.query),
    @ptrCast(&SimpleUnknown.add_ref),
    @ptrCast(&SimpleUnknown.release),
    @ptrCast(&simple_provider_options),
    @ptrCast(&simple_pattern_provider),
    @ptrCast(&simple_property_value),
    @ptrCast(&simple_host_provider),
};

const FRAGMENT_TABLE = [_]*const anyopaque{
    @ptrCast(&FragmentUnknown.query),
    @ptrCast(&FragmentUnknown.add_ref),
    @ptrCast(&FragmentUnknown.release),
    @ptrCast(&fragment_navigate),
    @ptrCast(&fragment_runtime_id),
    @ptrCast(&fragment_bounding_rectangle),
    @ptrCast(&fragment_embedded_roots),
    @ptrCast(&fragment_set_focus),
    @ptrCast(&fragment_root),
};

const ROOT_TABLE = [_]*const anyopaque{
    @ptrCast(&RootUnknown.query),
    @ptrCast(&RootUnknown.add_ref),
    @ptrCast(&RootUnknown.release),
    @ptrCast(&root_element_from_point),
    @ptrCast(&root_focus),
};

fn simple_provider_options(_: *Object, out: ?*i32) callconv(WINAPI) HRESULT {
    const slot = out orelse return E_POINTER;
    slot.* = PROVIDER_OPTIONS;
    return S_OK;
}

/// No control patterns yet: the properties carry the state.
fn simple_pattern_provider(_: *Object, _: i32, out: ?*?*Object) callconv(WINAPI) HRESULT {
    const slot = out orelse return E_POINTER;
    slot.* = null;
    return S_OK;
}

fn simple_property_value(this: *Object, property_id: i32, out: ?*Variant) callconv(WINAPI) HRESULT {
    const slot = out orelse return E_POINTER;
    slot.* = .{};
    const element = SimpleUnknown.of(this);
    if (!element.available()) return UIA_E_ELEMENTNOTAVAILABLE;
    // The host provider of the window names the root.
    if (element.id == .none) return S_OK;
    const index = element.node() orelse return UIA_E_ELEMENTNOTAVAILABLE;
    const property = std.enums.fromInt(UiaProperty, property_id) orelse return S_OK;
    const tree = &element.host.tree;
    slot.* = property_variant(a11y_platform.uia_element(tree, tree.node_at(index).*), property);
    return S_OK;
}

fn simple_host_provider(this: *Object, out: ?*?*Object) callconv(WINAPI) HRESULT {
    const slot = out orelse return E_POINTER;
    slot.* = null;
    const element = SimpleUnknown.of(this);
    if (element.id != .none) return S_OK;
    const window = element.host.window orelse return S_OK;
    const host_provider = api.host_provider orelse return S_OK;
    return host_provider(window, slot);
}

fn fragment_navigate(this: *Object, direction: i32, out: ?*?*Object) callconv(WINAPI) HRESULT {
    const slot = out orelse return E_POINTER;
    slot.* = null;
    const element = FragmentUnknown.of(this);
    const way = std.enums.fromInt(UiaNavigateDirection, direction) orelse return E_INVALIDARG;
    if (!element.available()) return UIA_E_ELEMENTNOTAVAILABLE;
    const tree = &element.host.tree;
    const from: a11y.NodeIndex = if (element.id == .none) .none else element.node().?;
    if (way == .parent) {
        // The host window is the parent of the root.
        if (from == .none) return S_OK;
        const parent = tree.node_at(from).parent;
        const parent_id: Id = if (parent == .none) .none else tree.node_at(parent).id;
        return element.give(parent_id, .fragment, slot);
    }
    const to = a11y_platform.uia_navigate(tree, from, way);
    if (to == .none) return S_OK;
    return element.give(tree.node_at(to).id, .fragment, slot);
}

fn fragment_runtime_id(this: *Object, out: ?*?*SafeArray) callconv(WINAPI) HRESULT {
    const slot = out orelse return E_POINTER;
    slot.* = null;
    const element = FragmentUnknown.of(this);
    if (!element.available()) return UIA_E_ELEMENTNOTAVAILABLE;
    // The host provider gives the root its runtime id.
    if (element.id == .none) return S_OK;
    const create_vector = api.create_vector orelse return E_FAIL;
    const put_element = api.put_element orelse return E_FAIL;
    const ids = runtime_id_of(element.id);
    const VT_I4: u16 = @backingInt(VarType.i4);
    const array = create_vector(VT_I4, 0, ids.len) orelse return E_OUTOFMEMORY;
    for (ids, 0..) |value, position| {
        const index: i32 = @intCast(position);
        const result = put_element(array, &index, &value);
        if (result < 0) return result;
    }
    slot.* = array;
    return S_OK;
}

fn fragment_bounding_rectangle(this: *Object, out: ?*UiaRect) callconv(WINAPI) HRESULT {
    const slot = out orelse return E_POINTER;
    slot.* = .{};
    const element = FragmentUnknown.of(this);
    if (!element.available()) return UIA_E_ELEMENTNOTAVAILABLE;
    // The host window bounds the root.
    if (element.id == .none) return S_OK;
    const host = element.host;
    slot.* = screen_rect(host.tree.node_at(element.node().?).rect, host.origin());
    return S_OK;
}

fn fragment_embedded_roots(_: *Object, out: ?*?*SafeArray) callconv(WINAPI) HRESULT {
    const slot = out orelse return E_POINTER;
    slot.* = null;
    return S_OK;
}

/// The bridge does not move the keyboard focus for a client.
fn fragment_set_focus(_: *Object) callconv(WINAPI) HRESULT {
    return S_OK;
}

fn fragment_root(this: *Object, out: ?*?*Object) callconv(WINAPI) HRESULT {
    const slot = out orelse return E_POINTER;
    slot.* = null;
    const element = FragmentUnknown.of(this);
    if (!element.host.live) return UIA_E_ELEMENTNOTAVAILABLE;
    return element.give(.none, .fragment_root, slot);
}

fn root_element_from_point(
    this: *Object,
    x: f64,
    y: f64,
    out: ?*?*Object,
) callconv(WINAPI) HRESULT {
    const slot = out orelse return E_POINTER;
    slot.* = null;
    const element = RootUnknown.of(this);
    if (!element.host.live) return UIA_E_ELEMENTNOTAVAILABLE;
    const at = element.host.origin();
    const point: ymui.metrics.Point = .{
        .x = @floatCast((x - at.x) / at.scale),
        .y = @floatCast((y - at.y) / at.scale),
    };
    const tree = &element.host.tree;
    const found = hit_test(tree, point);
    if (found == .none) return S_OK;
    return element.give(tree.node_at(found).id, .fragment, slot);
}

fn root_focus(this: *Object, out: ?*?*Object) callconv(WINAPI) HRESULT {
    const slot = out orelse return E_POINTER;
    slot.* = null;
    const element = RootUnknown.of(this);
    if (!element.host.live) return UIA_E_ELEMENTNOTAVAILABLE;
    const tree = &element.host.tree;
    if (tree.find(tree.focused) == null) return S_OK;
    return element.give(tree.focused, .fragment, slot);
}
