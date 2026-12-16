//! Native plugins: a shared library over the C ABI of sdk/plugin/ymir_plugin.h. The header is
//! the contract: this file uses its translation, so a change of the header changes the types
//! here. A library is refused before any of its functions runs past the version handshake:
//! on another ABI major, a later minor than the server reads, a table smaller than the ABI's,
//! another contract major or a null function. Native plugins are trusted in-process code; they
//! are not sandboxed.

const NativePlugin = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const c = @import("ymir_plugin_h");
const Plugin = @import("invoke.zig");

const Outcome = Plugin.Outcome;

gpa: Allocator,
/// Null for a table the caller gave (tests and statically linked plugins).
library: ?Library,
api: *const Api,
context: ?*anyopaque,
config: []u8,
ownership: Ownership = .owned,

/// Who ends the instance: an owned plugin destroys it and closes its library; a borrowed copy
/// of an instance another plugin owns frees only its configuration.
pub const Ownership = enum { owned, borrowed };

pub const Api = c.ymir_plugin_api;
pub const String = c.ymir_plugin_string;
pub const ABI_MAJOR: u32 = c.YMIR_PLUGIN_ABI_MAJOR;
pub const ABI_MINOR: u32 = c.YMIR_PLUGIN_ABI_MINOR;
pub const CONTRACT_MAJOR: u32 = c.YMIR_PLUGIN_CONTRACT_MAJOR;
pub const ENTRY = "ymir_plugin_entry";

pub const EntryFn = *const fn (abi_major: u32, max_minor: u32) callconv(.c) ?*const Api;

comptime {
    // The table of ABI 1.0: four u32 and three function pointers, natural alignment.
    assert(@sizeOf(Api) == 16 + 3 * @sizeOf(usize));
    assert(@sizeOf(String) == 16);
}

/// Why a table, a start or a library is refused.
pub const ApiError = error{
    EntryNull,
    TableSize,
    AbiMajor,
    AbiMinor,
    ContractMajor,
    NoCreate,
    NoInvoke,
    NoDestroy,
};
pub const StartError = ApiError || error{CreateFailed};
pub const LoadError = StartError || error{ LibraryOpen, EntryMissing };

/// Classified OS reason a shared library failed to open.
pub const OpenFailure = enum {
    not_found,
    permission_or_policy,
    invalid_image,
    missing_dependency,
    other,
};

/// Platform-specific detail captured when `Library.open_detailed` fails.
pub const OpenDetail = union(enum) {
    none,
    posix: struct {
        failure: OpenFailure,
        message: []const u8,
    },
    windows: struct {
        failure: OpenFailure,
        win32_code: u32,
    },
};

/// The detail of a refused library.
pub const Diagnostics = struct {
    path: []const u8 = "",
    /// The error name of a library that does not load.
    cause: []const u8 = "",
    /// OS loader failure classification and detail (dlerror / Win32 GetLastError).
    open_detail: OpenDetail = .none,
    /// The table size, the ABI or contract number, or the create result.
    number: i64 = 0,
};

const DLERROR_BYTES_MAX: usize = 512;

/// Classifies a POSIX `dlerror()` message (macOS AMFI/XProtect/dyld, Linux ld.so/noexec/fapolicyd).
pub fn classify_posix_dlerror(message: []const u8) OpenFailure {
    const policy_markers = [_][]const u8{
        "code signature",
        "not valid for use in process",
        "disallowed by system policy",
        "library validation",
        "Team ID",
        "AMFI",
        "quarantine",
        "Operation not permitted",
        "Permission denied",
        "failed to map segment",
        "cannot enable executable stack",
    };
    for (policy_markers) |marker| {
        if (std.mem.find(u8, message, marker) != null) return .permission_or_policy;
    }
    const image_markers = [_][]const u8{
        "incompatible architecture",
        "wrong ELF class",
        "invalid ELF header",
        "not a mach-o",
        "not a valid Mach-O",
        "file too short",
    };
    for (image_markers) |marker| {
        if (std.mem.find(u8, message, marker) != null) return .invalid_image;
    }
    const dep_markers = [_][]const u8{
        "Library not loaded",
        "dependent dylib",
        "undefined symbol",
        "cannot find symbol",
    };
    for (dep_markers) |marker| {
        if (std.mem.find(u8, message, marker) != null) return .missing_dependency;
    }
    const missing_markers = [_][]const u8{
        "no such file",
        "No such file",
        "file does not exist",
        "cannot open shared object file",
    };
    for (missing_markers) |marker| {
        if (std.mem.find(u8, message, marker) != null) return .not_found;
    }
    return .other;
}

/// Classifies a Win32 `GetLastError()` code from `LoadLibraryExW` (Defender, AppLocker, WDAC, etc.).
pub fn classify_windows_error(code: u32) OpenFailure {
    return switch (code) {
        2, 3 => .not_found, // ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND
        5, // ERROR_ACCESS_DENIED
        225, // ERROR_VIRUS_INFECTED
        226, // ERROR_VIRUS_DELETED
        577, // ERROR_INVALID_IMAGE_HASH (Code Integrity / WDAC)
        1260, // ERROR_ACCESS_DISABLED_BY_POLICY (AppLocker / SRP)
        1275, // ERROR_DRIVER_BLOCKED
        => .permission_or_policy,
        193, 216 => .invalid_image, // ERROR_BAD_EXE_FORMAT, ERROR_EXE_MACHINE_TYPE_MISMATCH
        126, 127, 182 => .missing_dependency, // ERROR_MOD_NOT_FOUND, PROC_NOT_FOUND, ORDINAL
        else => .other,
    };
}

/// The refusal line of `err`, in `arena`.
pub fn describe(
    arena: Allocator,
    err: LoadError,
    diagnostics: Diagnostics,
) Allocator.Error![]const u8 {
    const d = diagnostics;
    return switch (err) {
        error.EntryNull => std.fmt.comptimePrint(
            ENTRY ++ " returned NULL: the plugin does not support ABI {d}.{d}",
            .{ ABI_MAJOR, ABI_MINOR },
        ),
        error.TableSize => arena.print(
            "the api table is {d} bytes; ABI {d}.{d} needs {d}",
            .{ d.number, ABI_MAJOR, ABI_MINOR, @sizeOf(Api) },
        ),
        error.AbiMajor => arena.print(
            "the plugin is built for ABI major {d}; the server reads {d}",
            .{ d.number, ABI_MAJOR },
        ),
        error.AbiMinor => arena.print(
            "the plugin reports ABI minor {d}; the server reads at most {d}",
            .{ d.number, ABI_MINOR },
        ),
        error.ContractMajor => arena.print(
            "the plugin is built for contract {d}; the server reads {d}",
            .{ d.number, CONTRACT_MAJOR },
        ),
        error.NoCreate => "the api table has no create function",
        error.NoInvoke => "the api table has no invoke function",
        error.NoDestroy => "the api table has no destroy function",
        error.CreateFailed => arena.print("create returned {d}", .{d.number}),
        error.LibraryOpen => switch (d.open_detail) {
            .none => arena.print("{s}: the library does not load ({s})", .{ d.path, d.cause }),
            .posix => |p| arena.print(
                "{s}: the library does not load ({t}: {s})",
                .{ d.path, p.failure, p.message },
            ),
            .windows => |w| arena.print(
                "{s}: the library does not load ({t}: win32 error {d})",
                .{ d.path, w.failure, w.win32_code },
            ),
        },
        error.EntryMissing => arena.print("{s}: the library exports no " ++ ENTRY, .{d.path}),
    };
}

fn note_number(diagnostics: ?*Diagnostics, number: i64) void {
    if (diagnostics) |out| out.* = .{ .number = number };
}

/// The table `api` when the server may use it.
pub fn check_api(api: ?*const Api, diagnostics: ?*Diagnostics) ApiError!*const Api {
    const table = api orelse return error.EntryNull;
    if (table.struct_size < @sizeOf(Api)) {
        note_number(diagnostics, table.struct_size);
        return error.TableSize;
    }
    if (table.abi_major != ABI_MAJOR) {
        note_number(diagnostics, table.abi_major);
        return error.AbiMajor;
    }
    if (table.abi_minor > ABI_MINOR) {
        note_number(diagnostics, table.abi_minor);
        return error.AbiMinor;
    }
    if (table.contract_major != CONTRACT_MAJOR) {
        note_number(diagnostics, table.contract_major);
        return error.ContractMajor;
    }
    if (table.create == null) return error.NoCreate;
    if (table.invoke == null) return error.NoInvoke;
    if (table.destroy == null) return error.NoDestroy;
    return table;
}

/// Why `library_path_windows` refuses a path.
pub const LibraryPathError = error{ PathNotAbsolute, PathNotNormal } || Allocator.Error;

/// The path LoadLibraryExW gets for the library at `path`: fully qualified (a drive or a UNC
/// share), with `\` separators and no `.` or `..` part, so the loader searches no folder and
/// loads the file that was checked. A file name with no extension gets a trailing `.`: else the
/// loader appends `.dll` and loads another file (LoadLibraryExW, learn.microsoft.com).
pub fn library_path_windows(scratch: Allocator, path: []const u8) LibraryPathError![]const u8 {
    switch (std.fs.path.getWin32PathType(u8, path)) {
        .drive_absolute, .unc_absolute => {},
        .drive_relative, .rooted, .relative, .local_device, .root_local_device => {
            return error.PathNotAbsolute;
        },
    }
    const out = try scratch.alloc(u8, path.len + 1);
    for (path, out[0..path.len]) |byte, *slot| slot.* = if (byte == '/') '\\' else byte;
    const full = out[0..path.len];
    var parts = std.mem.splitScalar(u8, full, '\\');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) {
            return error.PathNotNormal;
        }
    }
    const name_start = if (std.mem.findScalarLast(u8, full, '\\')) |at| at + 1 else 0;
    if (std.mem.findScalar(u8, full[name_start..], '.') != null) return full;
    out[path.len] = '.';
    assert(out.len == path.len + 1);
    return out;
}

/// A loaded shared library. std.DynLib has no Windows side in this Zig, so Windows calls
/// LoadLibraryExW and GetProcAddress itself.
pub const Library = if (builtin.os.tag == .windows) struct {
    handle: *anyopaque,

    /// The library's own folder and System32 only: never PATH, the current folder or the
    /// application folder, for the library and for the libraries it imports.
    const LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR: u32 = 0x00000100;
    const LOAD_LIBRARY_SEARCH_SYSTEM32: u32 = 0x00000800;

    pub const OpenError = LibraryPathError || error{ InvalidWtf8, FileNotFound };

    extern "kernel32" fn LoadLibraryExW(
        name: [*:0]const u16,
        file: ?*anyopaque,
        flags: u32,
    ) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetProcAddress(
        module: *anyopaque,
        name: [*:0]const u8,
    ) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn FreeLibrary(module: *anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;

    pub fn open(scratch: Allocator, path: []const u8) OpenError!@This() {
        return open_detailed(scratch, path, null);
    }

    pub fn open_detailed(
        scratch: Allocator,
        path: []const u8,
        detail: ?*OpenDetail,
    ) OpenError!@This() {
        if (detail) |out| out.* = .none;
        const full = try library_path_windows(scratch, path);
        const wide = try std.unicode.wtf8ToWtf16LeAllocZ(scratch, full);
        const flags = LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32;
        const handle = LoadLibraryExW(wide.ptr, null, flags) orelse {
            const code = GetLastError();
            if (detail) |out| out.* = .{ .windows = .{
                .failure = classify_windows_error(code),
                .win32_code = code,
            } };
            return error.FileNotFound;
        };
        return .{ .handle = handle };
    }

    pub fn lookup(library: *@This(), comptime T: type, name: [:0]const u8) ?T {
        // A function pointer has a wider alignment than *anyopaque on aarch64.
        return @ptrCast(@alignCast(GetProcAddress(library.handle, name.ptr) orelse return null));
    }

    pub fn close(library: *@This()) void {
        _ = FreeLibrary(library.handle);
    }
} else struct {
    inner: std.DynLib,

    /// The system loader opens the library with RTLD_NODELETE: it stays mapped after `close`
    /// until the process ends (docs/plugins.md, "Unload"). std.debug keeps the address ranges
    /// and unwind tables of the libraries it saw and does not see an unload, so a stack trace
    /// through a later library mapped at the same addresses reads the old tables and faults.
    extern "c" fn dlerror() ?[*:0]const u8;

    pub fn open(scratch: Allocator, path: []const u8) std.DynLib.Error!@This() {
        return open_detailed(scratch, path, null);
    }

    pub fn open_detailed(
        scratch: Allocator,
        path: []const u8,
        detail: ?*OpenDetail,
    ) std.DynLib.Error!@This() {
        if (detail) |out| out.* = .none;
        if (!@hasField(@FieldType(std.DynLib, "inner"), "handle")) {
            return .{ .inner = try std.DynLib.open(path) };
        }
        const path_c = try std.posix.toPosixPath(path);
        const flags: std.c.RTLD = .{ .LAZY = true, .NODELETE = true };
        const handle = std.c.dlopen(&path_c, flags) orelse {
            if (detail) |out| {
                if (dlerror()) |raw| {
                    const text = std.mem.span(raw);
                    const bounded = text[0..@min(text.len, DLERROR_BYTES_MAX)];
                    if (scratch.dupe(u8, bounded)) |owned| {
                        out.* = .{ .posix = .{
                            .failure = classify_posix_dlerror(owned),
                            .message = owned,
                        } };
                    } else |err| std.log.debug(
                        "plugins: dlerror copy skipped: {t}",
                        .{err},
                    );
                }
            }
            return error.FileNotFound;
        };
        return .{ .inner = .{ .inner = .{ .handle = handle } } };
    }

    pub fn lookup(library: *@This(), comptime T: type, name: [:0]const u8) ?T {
        return library.inner.lookup(T, name);
    }

    pub fn close(library: *@This()) void {
        library.inner.close();
    }
};

/// Opens the library at `path`, negotiates the version and creates the instance. On a
/// refusal nothing stays open, and `diagnostics` gets the detail.
pub fn load(
    plugin: *NativePlugin,
    gpa: Allocator,
    scratch: Allocator,
    path: []const u8,
    config: []const u8,
    diagnostics: ?*Diagnostics,
) (LoadError || Allocator.Error)!void {
    var open_detail: OpenDetail = .none;
    var library = Library.open_detailed(scratch, path, &open_detail) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |open_error| {
            if (diagnostics) |out| out.* = .{
                .path = path,
                .cause = @errorName(open_error),
                .open_detail = open_detail,
            };
            return error.LibraryOpen;
        },
    };
    errdefer library.close();
    const entry = library.lookup(EntryFn, ENTRY) orelse {
        if (diagnostics) |out| out.* = .{ .path = path };
        return error.EntryMissing;
    };
    try plugin.start(gpa, entry, config, diagnostics);
    plugin.library = library;
}

/// Negotiates with `entry` and creates the instance, with no library to close.
pub fn start(
    plugin: *NativePlugin,
    gpa: Allocator,
    entry: EntryFn,
    config: []const u8,
    diagnostics: ?*Diagnostics,
) (StartError || Allocator.Error)!void {
    const api = try check_api(entry(ABI_MAJOR, ABI_MINOR), diagnostics);
    const owned_config = try gpa.dupe(u8, config);
    errdefer gpa.free(owned_config);
    var context: ?*anyopaque = null;
    const created = api.create.?(string_of(owned_config), &context);
    if (created != 0) {
        note_number(diagnostics, created);
        return error.CreateFailed;
    }
    plugin.* = .{
        .gpa = gpa,
        .library = null,
        .api = api,
        .context = context,
        .config = owned_config,
    };
}

pub fn deinit(plugin: *NativePlugin) void {
    switch (plugin.ownership) {
        .owned => {
            plugin.api.destroy.?(plugin.context);
            if (plugin.library) |*library| library.close();
        },
        .borrowed => {},
    }
    plugin.gpa.free(plugin.config);
    plugin.* = undefined;
}

/// A copy of the owned instance `plugin` that calls it with `config`. The copy must end
/// before `plugin` ends.
pub fn borrow(
    plugin: *const NativePlugin,
    gpa: Allocator,
    config: []const u8,
) Allocator.Error!NativePlugin {
    assert(plugin.ownership == .owned);
    return .{
        .gpa = gpa,
        .library = null,
        .api = plugin.api,
        .context = plugin.context,
        .config = try gpa.dupe(u8, config),
        .ownership = .borrowed,
    };
}

/// True when the library's entry returns NULL for `major`: a plugin must refuse an ABI it
/// was not built for. False for a table with no library.
pub fn refuses_major(plugin: *NativePlugin, major: u32) bool {
    assert(major != ABI_MAJOR);
    const library = if (plugin.library) |*library| library else return false;
    const entry = library.lookup(EntryFn, ENTRY) orelse return false;
    return entry(major, ABI_MINOR) == null;
}

pub fn as_plugin(native: *NativePlugin) Plugin {
    return .{ .context = native, .invoke_fn = invoke_erased };
}

fn invoke_erased(
    context: *anyopaque,
    arena: Allocator,
    operation: []const u8,
    input: []const u8,
    payload: Plugin.Payload,
) Allocator.Error!Outcome {
    const native: *NativePlugin = @ptrCast(@alignCast(context));
    return native.invoke_payload(arena, operation, input, payload);
}

/// One call with the standard limit.
pub fn invoke(
    native: *const NativePlugin,
    arena: Allocator,
    operation: []const u8,
    input: []const u8,
) Allocator.Error!Outcome {
    return native.invoke_payload(arena, operation, input, .standard);
}

/// One call. The plugin emits exactly once; zero or two emits, a nonzero return or an
/// output over the limit of `payload` fail the call. The caller calls one instance at a time.
pub fn invoke_payload(
    native: *const NativePlugin,
    arena: Allocator,
    operation: []const u8,
    input: []const u8,
    payload: Plugin.Payload,
) Allocator.Error!Outcome {
    var sink: Sink = .{ .arena = arena, .bytes_max = payload.bytes_max() };
    const code = native.api.invoke.?(native.context, string_of(
        operation,
    ), string_of(input), string_of(native.config), emit, &sink);
    if (sink.out_of_memory) return error.OutOfMemory;
    if (sink.count != 1) return .{
        .is_error = true,
        .text = "plugin must emit exactly one synchronous result",
    };
    if (sink.invalid_result) return .{
        .is_error = true,
        .text = "plugin result pointer or length invalid",
    };
    if (code != 0 and sink.error_text.len == 0) {
        return .{ .is_error = true, .text = try arena.print(
            "native plugin returned status {d}",
            .{code},
        ) };
    }
    if (sink.error_text.len != 0) return .{ .is_error = true, .text = sink.error_text };
    return .{ .is_error = false, .text = sink.text };
}

fn string_of(text: []const u8) String {
    return .{ .data = text.ptr, .len = text.len };
}

/// What one invoke emitted: the first emit is kept, every emit is counted.
const Sink = struct {
    arena: Allocator,
    /// The most bytes of the emitted text.
    bytes_max: u32,
    count: u32 = 0,
    text: []const u8 = "",
    error_text: []const u8 = "",
    invalid_result: bool = false,
    out_of_memory: bool = false,
};

fn emit(context: ?*anyopaque, is_error: i32, text: String) callconv(.c) void {
    const sink: *Sink = @ptrCast(@alignCast(context.?));
    sink.count +|= 1;
    if (sink.count != 1) return;
    if (text.len > sink.bytes_max or (text.len != 0 and text.data == null)) {
        sink.invalid_result = true;
        return;
    }
    const bytes: []const u8 = if (text.len == 0) "" else text.data[0..@intCast(text.len)];
    const owned = sink.arena.dupe(u8, bytes) catch {
        sink.out_of_memory = true;
        return;
    };
    if (is_error == 0) {
        sink.text = owned;
    } else {
        sink.error_text = if (owned.len == 0) "plugin reported an error" else owned;
    }
}

const testing = std.testing;

/// Test tables: each test changes one field of a valid table.
const Fake = struct {
    var table: Api = valid();
    var emits: u32 = 1;
    var destroyed: u32 = 0;

    fn valid() Api {
        return .{
            .struct_size = @sizeOf(Api),
            .abi_major = ABI_MAJOR,
            .abi_minor = ABI_MINOR,
            .contract_major = CONTRACT_MAJOR,
            .create = create,
            .invoke = Fake.invoke,
            .destroy = destroy,
        };
    }

    fn entry(abi_major: u32, max_minor: u32) callconv(.c) ?*const Api {
        _ = abi_major;
        _ = max_minor;
        return &table;
    }

    fn null_entry(abi_major: u32, max_minor: u32) callconv(.c) ?*const Api {
        _ = abi_major;
        _ = max_minor;
        return null;
    }

    fn create(config: String, context: ?*?*anyopaque) callconv(.c) i32 {
        _ = config;
        context.?.* = null;
        return 0;
    }

    fn invoke(
        context: ?*anyopaque,
        operation: String,
        input: String,
        config: String,
        emit_fn: c.ymir_plugin_emit,
        emit_context: ?*anyopaque,
    ) callconv(.c) i32 {
        _ = context;
        _ = input;
        _ = config;
        for (0..emits) |_| emit_fn.?(emit_context, 0, operation);
        return 0;
    }

    fn destroy(context: ?*anyopaque) callconv(.c) void {
        _ = context;
        destroyed += 1;
    }
};

fn start_test(table: Api) (StartError || Allocator.Error)!void {
    Fake.table = table;
    var plugin: NativePlugin = undefined;
    try plugin.start(testing.allocator, Fake.entry, "{}", null);
    plugin.deinit();
}

fn expect_refused(table: Api, expected: StartError) !void {
    try testing.expectError(expected, start_test(table));
}

test "native plugin: a valid table loads" {
    try start_test(Fake.valid());
}

test "native plugin: a smaller table is refused on its struct size" {
    var table = Fake.valid();
    table.struct_size = @sizeOf(Api) - 8;
    try expect_refused(table, error.TableSize);
}

test "native plugin: another ABI major is refused" {
    var table = Fake.valid();
    table.abi_major = ABI_MAJOR + 1;
    try expect_refused(table, error.AbiMajor);
}

test "native plugin: a later ABI minor than the server reads is refused" {
    var table = Fake.valid();
    table.abi_minor = ABI_MINOR + 1;
    try expect_refused(table, error.AbiMinor);
}

test "native plugin: another contract major is refused" {
    var table = Fake.valid();
    table.contract_major = CONTRACT_MAJOR + 1;
    try expect_refused(table, error.ContractMajor);
}

test "native plugin: a null function is refused" {
    var table = Fake.valid();
    table.invoke = null;
    try expect_refused(table, error.NoInvoke);
}

test "native plugin: a NULL entry result is refused" {
    var plugin: NativePlugin = undefined;
    var diagnostics: Diagnostics = .{};
    try testing.expectError(
        error.EntryNull,
        plugin.start(testing.allocator, Fake.null_entry, "{}", &diagnostics),
    );
    const why = try describe(testing.allocator, error.EntryNull, diagnostics);
    try testing.expect(std.mem.startsWith(u8, why, ENTRY ++ " returned NULL"));
}

test "native plugin: an invoke emits exactly once" {
    Fake.table = Fake.valid();
    Fake.emits = 1;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var plugin: NativePlugin = undefined;
    try plugin.start(testing.allocator, Fake.entry, "{}", null);
    defer plugin.deinit();
    try testing.expectEqualStrings(
        "register",
        (try plugin.invoke(arena.allocator(), "register", "{}")).text,
    );
}

test "native plugin: two emits fail the call" {
    Fake.table = Fake.valid();
    Fake.emits = 2;
    defer Fake.emits = 1;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var plugin: NativePlugin = undefined;
    try plugin.start(testing.allocator, Fake.entry, "{}", null);
    defer plugin.deinit();
    try testing.expect((try plugin.invoke(arena.allocator(), "register", "{}")).is_error);
}

test "native plugin: no emit fails the call" {
    Fake.table = Fake.valid();
    Fake.emits = 0;
    defer Fake.emits = 1;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var plugin: NativePlugin = undefined;
    try plugin.start(testing.allocator, Fake.entry, "{}", null);
    defer plugin.deinit();
    try testing.expect((try plugin.invoke(arena.allocator(), "register", "{}")).is_error);
}

test "native plugin: a library with no entry is refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var plugin: NativePlugin = undefined;
    var diag: Diagnostics = .{};
    try testing.expectError(
        error.LibraryOpen,
        plugin.load(testing.allocator, arena.allocator(), "/nonexistent/plugin.so", "{}", &diag),
    );
    if (builtin.os.tag != .windows) {
        try testing.expect(diag.open_detail == .posix);
        try testing.expectEqual(OpenFailure.not_found, diag.open_detail.posix.failure);
    }
}

test "native plugin: OS loader errors classify policy, image, dependency, and missing failures" {
    try testing.expectEqual(
        OpenFailure.permission_or_policy,
        classify_posix_dlerror("dlopen(...): code signature in (...) not valid for use in process"),
    );
    try testing.expectEqual(
        OpenFailure.permission_or_policy,
        classify_posix_dlerror("libfoo.so: failed to map segment from shared object: Operation not permitted"),
    );
    try testing.expectEqual(
        OpenFailure.invalid_image,
        classify_posix_dlerror("mach-o file, but is an incompatible architecture (have 'x86_64', need 'arm64')"),
    );
    try testing.expectEqual(
        OpenFailure.invalid_image,
        classify_posix_dlerror("libfoo.so: wrong ELF class: ELFCLASS32"),
    );
    try testing.expectEqual(
        OpenFailure.missing_dependency,
        classify_posix_dlerror("Library not loaded: @rpath/libdep.dylib"),
    );
    try testing.expectEqual(
        OpenFailure.not_found,
        classify_posix_dlerror("libmissing.so: cannot open shared object file: No such file or directory"),
    );
    try testing.expectEqual(OpenFailure.not_found, classify_windows_error(2));
    try testing.expectEqual(OpenFailure.permission_or_policy, classify_windows_error(5));
    try testing.expectEqual(OpenFailure.permission_or_policy, classify_windows_error(225));
    try testing.expectEqual(OpenFailure.permission_or_policy, classify_windows_error(577));
    try testing.expectEqual(OpenFailure.permission_or_policy, classify_windows_error(1260));
    try testing.expectEqual(OpenFailure.invalid_image, classify_windows_error(193));
    try testing.expectEqual(OpenFailure.missing_dependency, classify_windows_error(126));
}

// no reference test: git grep -n -i "LoadLibrary" a0301b53d -- src (none; the reference
// refuses plugins on Windows in src/platform/plugin_file_windows.odin:4)
test "native plugin: the Windows library path is fully qualified and keeps its file name" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(
        "C:\\state\\plugins\\native\\hello\\plugin.dll",
        try library_path_windows(arena, "C:\\state\\plugins\\native\\hello\\plugin.dll"),
    );
    try std.testing.expectEqualStrings(
        "C:\\state\\plugins\\native\\hello\\plugin.so",
        try library_path_windows(arena, "C:\\state/plugins/native/hello/plugin.so"),
    );
    try std.testing.expectEqualStrings(
        "C:\\state\\hello\\lib\\plugin.",
        try library_path_windows(arena, "C:/state/hello/lib/plugin"),
    );
    try std.testing.expectEqualStrings(
        "\\\\server\\share\\hello\\plugin.dll",
        try library_path_windows(arena, "\\\\server\\share\\hello\\plugin.dll"),
    );
}

// no reference test: git grep -n -i "LoadLibrary" a0301b53d -- src (none; the reference
// refuses plugins on Windows in src/platform/plugin_file_windows.odin:4)
test "native plugin: a Windows library path that the loader would search is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const refused = [_]struct { []const u8, LibraryPathError }{
        .{ "plugin.dll", error.PathNotAbsolute },
        .{ "lib\\plugin.dll", error.PathNotAbsolute },
        .{ "C:plugin.dll", error.PathNotAbsolute },
        .{ "\\state\\plugin.dll", error.PathNotAbsolute },
        .{ "\\\\?\\C:\\state\\plugin.dll", error.PathNotAbsolute },
        .{ "\\\\.\\C:\\state\\plugin.dll", error.PathNotAbsolute },
        .{ "C:\\state\\..\\other\\plugin.dll", error.PathNotNormal },
        .{ "C:\\state\\.\\plugin.dll", error.PathNotNormal },
    };
    for (refused) |case| {
        try std.testing.expectError(case[1], library_path_windows(arena, case[0]));
    }
}
