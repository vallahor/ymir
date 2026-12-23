//! The image on the clipboard of the system. No shell runs and no temporary file is made:
//! - macOS: `NSPasteboard`, loaded from AppKit at the first use. A copied file gives its path; a
//!   TIFF becomes PNG through `NSBitmapImageRep`.
//! - Linux and the BSDs: `wl-paste` (Wayland), then `xclip` (X11), each started directly.
//! - Windows: the registered clipboard format `PNG`.
const std = @import("std");
const builtin = @import("builtin");
const prompt_image = @import("ymir_client").prompt_image;

const Allocator = std.mem.Allocator;

/// A clipboard owner that does not answer must not stop the terminal client.
const PROGRAM_TIMEOUT_MS = 2000;

pub const Result = union(enum) {
    /// The bytes of an image file.
    image: []const u8,
    /// The clipboard has a copied file.
    file: []const u8,
    /// The clipboard has no image.
    empty,
    /// This system has no way to read it: the text says what to do.
    unavailable: []const u8,
};

/// Where Ctrl+V reads. A test never sees the clipboard of the user.
pub const Source = union(enum) {
    none,
    system,
    fixed: Result,

    pub fn read(source: Source, io: std.Io, arena: Allocator) prompt_image.Error!Result {
        return switch (source) {
            .none => .{ .unavailable = "This client cannot read the clipboard" },
            .fixed => |result| result,
            .system => switch (builtin.os.tag) {
                .macos => macos.read(arena),
                .linux, .freebsd, .netbsd, .openbsd, .dragonfly => read_programs(io, arena),
                .windows => windows.read(arena),
                else => .{ .unavailable = "This system has no clipboard for images" },
            },
        };
    }
};

const PROGRAMS = [_][]const []const u8{
    &.{ "wl-paste", "--no-newline", "--type", "image/png" },
    &.{ "xclip", "-selection", "clipboard", "-target", "image/png", "-out" },
};

fn read_programs(io: std.Io, arena: Allocator) prompt_image.Error!Result {
    var started = false;
    for (PROGRAMS) |argv| {
        const result = std.process.run(arena, io, .{
            .argv = argv,
            .stdout_limit = .limited(prompt_image.READ_BYTES_MAX),
            .stderr_limit = .limited(64 << 10),
            .timeout = .{ .duration = .{
                .raw = .fromMilliseconds(PROGRAM_TIMEOUT_MS),
                .clock = .awake,
            } },
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => continue,
            error.StreamTooLong => return error.TooLarge,
            else => {
                std.log.debug("{s}: {t}", .{ argv[0], err });
                started = true;
                continue;
            },
        };
        started = true;
        // The program ends with an error when the clipboard has no such type.
        if (!result.term.eql(.success)) continue;
        if (result.stdout.len > 0) return .{ .image = result.stdout };
    }
    if (started) return .empty;
    return .{ .unavailable = "Install wl-clipboard or xclip to paste an image" };
}

const macos = struct {
    const Id = *anyopaque;
    const Sel = *anyopaque;

    const Function = *const fn () callconv(.c) void;

    const Runtime = struct {
        get_class: *const fn ([*:0]const u8) callconv(.c) ?Id,
        selector: *const fn ([*:0]const u8) callconv(.c) Sel,
        /// `objc_msgSend`: each call gives it the type of its method.
        send: Function,
        pool_push: *const fn () callconv(.c) ?*anyopaque,
        pool_pop: *const fn (?*anyopaque) callconv(.c) void,

        fn load() ?Runtime {
            const appkit = "/System/Library/Frameworks/AppKit.framework/AppKit";
            if (std.c.dlopen(appkit, .{ .LAZY = true }) == null) return null;
            const objc = std.c.dlopen("/usr/lib/libobjc.A.dylib", .{ .LAZY = true }) orelse
                return null;
            return .{
                .get_class = @ptrCast(function(objc, "objc_getClass") orelse return null),
                .selector = @ptrCast(function(objc, "sel_registerName") orelse return null),
                .send = function(objc, "objc_msgSend") orelse return null,
                .pool_push = @ptrCast(function(objc, "objc_autoreleasePoolPush") orelse
                    return null),
                .pool_pop = @ptrCast(function(objc, "objc_autoreleasePoolPop") orelse
                    return null),
            };
        }

        fn function(library: *anyopaque, name: [*:0]const u8) ?Function {
            return @ptrCast(@alignCast(std.c.dlsym(library, name) orelse return null));
        }

        fn get(runtime: Runtime, target: Id, name: [*:0]const u8) ?Id {
            const send: *const fn (Id, Sel) callconv(.c) ?Id = @ptrCast(runtime.send);
            return send(target, runtime.selector(name));
        }

        fn get_with(runtime: Runtime, target: Id, name: [*:0]const u8, argument: Id) ?Id {
            const send: *const fn (Id, Sel, Id) callconv(.c) ?Id = @ptrCast(runtime.send);
            return send(target, runtime.selector(name), argument);
        }

        fn string(runtime: Runtime, text: [*:0]const u8) ?Id {
            const class = runtime.get_class("NSString") orelse return null;
            const send: *const fn (Id, Sel, [*:0]const u8) callconv(.c) ?Id =
                @ptrCast(runtime.send);
            return send(class, runtime.selector("stringWithUTF8String:"), text);
        }

        fn bytes(
            runtime: Runtime,
            arena: Allocator,
            data: Id,
        ) prompt_image.Error!?[]const u8 {
            const length_of: *const fn (Id, Sel) callconv(.c) usize = @ptrCast(runtime.send);
            const length = length_of(data, runtime.selector("length"));
            if (length == 0) return null;
            if (length > prompt_image.READ_BYTES_MAX) return error.TooLarge;
            const first: [*]const u8 = @ptrCast(runtime.get(data, "bytes") orelse return null);
            return try arena.dupe(u8, first[0..length]);
        }

        fn data_of(runtime: Runtime, pasteboard: Id, kind: [*:0]const u8) ?Id {
            const name = runtime.string(kind) orelse return null;
            return runtime.get_with(pasteboard, "dataForType:", name);
        }
    };

    fn read(arena: Allocator) prompt_image.Error!Result {
        const runtime = Runtime.load() orelse
            return .{ .unavailable = "The clipboard of macOS did not load" };
        const pool = runtime.pool_push();
        defer runtime.pool_pop(pool);
        const class = runtime.get_class("NSPasteboard") orelse return .empty;
        return read_pasteboard(runtime, arena, runtime.get(class, "generalPasteboard") orelse
            return .empty);
    }

    fn read_pasteboard(
        runtime: Runtime,
        arena: Allocator,
        pasteboard: Id,
    ) prompt_image.Error!Result {
        // A copied file also has its icon as an image: the file comes first.
        if (runtime.data_of(pasteboard, "public.file-url")) |url_data| {
            const url = try runtime.bytes(arena, url_data) orelse "";
            const buffer = try arena.alloc(u8, prompt_image.PATH_BYTES_MAX);
            if (prompt_image.clipboard_file_path(buffer, url)) |path| return .{ .file = path };
        }
        for ([_][*:0]const u8{ "public.png", "public.jpeg" }) |kind| {
            const data = runtime.data_of(pasteboard, kind) orelse continue;
            if (try runtime.bytes(arena, data)) |image| return .{ .image = image };
        }
        const tiff = runtime.data_of(pasteboard, "public.tiff") orelse return .empty;
        const class = runtime.get_class("NSBitmapImageRep") orelse return .empty;
        const bitmap = runtime.get_with(class, "imageRepWithData:", tiff) orelse return .empty;
        const dictionary = runtime.get_class("NSDictionary") orelse return .empty;
        const options = runtime.get(dictionary, "dictionary") orelse return .empty;
        const encode: *const fn (Id, Sel, usize, Id) callconv(.c) ?Id = @ptrCast(runtime.send);
        const PNG_FILE_TYPE = 4;
        const selector = runtime.selector("representationUsingType:properties:");
        const png = encode(bitmap, selector, PNG_FILE_TYPE, options) orelse return .empty;
        const image = try runtime.bytes(arena, png) orelse return .empty;
        return .{ .image = image };
    }
};

const windows = struct {
    const Handle = *anyopaque;
    extern "user32" fn OpenClipboard(owner: ?Handle) callconv(.winapi) c_int;
    extern "user32" fn CloseClipboard() callconv(.winapi) c_int;
    extern "user32" fn RegisterClipboardFormatA(name: [*:0]const u8) callconv(.winapi) c_uint;
    extern "user32" fn GetClipboardData(format: c_uint) callconv(.winapi) ?Handle;
    extern "kernel32" fn GlobalLock(memory: Handle) callconv(.winapi) ?[*]const u8;
    extern "kernel32" fn GlobalUnlock(memory: Handle) callconv(.winapi) c_int;
    extern "kernel32" fn GlobalSize(memory: Handle) callconv(.winapi) usize;

    fn read(arena: Allocator) prompt_image.Error!Result {
        if (OpenClipboard(null) == 0) {
            return .{ .unavailable = "Another program has the clipboard" };
        }
        defer _ = CloseClipboard();
        const memory = GetClipboardData(RegisterClipboardFormatA("PNG")) orelse return .empty;
        const length = GlobalSize(memory);
        if (length == 0) return .empty;
        if (length > prompt_image.READ_BYTES_MAX) return error.TooLarge;
        const first = GlobalLock(memory) orelse return .empty;
        defer _ = GlobalUnlock(memory);
        return .{ .image = try arena.dupe(u8, first[0..length]) };
    }
};

test "clipboard image: a macOS pasteboard gives a PNG, a TIFF as PNG and a copied file" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const runtime = macos.Runtime.load() orelse return error.NoAppKit;
    const pool = runtime.pool_push();
    defer runtime.pool_pop(pool);
    const class = runtime.get_class("NSPasteboard") orelse return error.NoPasteboard;
    // A pasteboard of its own: the clipboard of the user stays as it is.
    const board = runtime.get(class, "pasteboardWithUniqueName") orelse return error.NoPasteboard;
    defer _ = runtime.get(board, "releaseGlobally");
    const Put = struct {
        fn put(run: macos.Runtime, target: macos.Id, kind: [*:0]const u8, bytes: []const u8) !void {
            _ = run.get(target, "clearContents");
            const data_class = run.get_class("NSData") orelse return error.NoData;
            const make: *const fn (macos.Id, macos.Sel, [*]const u8, usize) callconv(.c) ?macos.Id =
                @ptrCast(run.send);
            const selector = run.selector("dataWithBytes:length:");
            const data = make(data_class, selector, bytes.ptr, bytes.len) orelse
                return error.NoData;
            const set: *const fn (macos.Id, macos.Sel, macos.Id, macos.Id) callconv(.c) bool =
                @ptrCast(run.send);
            const name = run.string(kind) orelse return error.NoString;
            if (!set(target, run.selector("setData:forType:"), data, name)) return error.NotSet;
        }
    };
    try testing.expect(try macos.read_pasteboard(runtime, arena, board) == .empty);
    const png = "\x89PNG\r\n\x1a\nrest";
    try Put.put(runtime, board, "public.png", png);
    try testing.expectEqualStrings(png, (try macos.read_pasteboard(runtime, arena, board)).image);
    // One gray pixel, uncompressed: width, height, 8 bits, black is zero, strip at 8, one byte.
    const entry = struct {
        fn of(comptime tag: u16, comptime value: u32) [12]u8 {
            var bytes: [12]u8 = undefined;
            std.mem.writeInt(u16, bytes[0..2], tag, .little);
            std.mem.writeInt(u16, bytes[2..4], 4, .little);
            std.mem.writeInt(u32, bytes[4..8], 1, .little);
            std.mem.writeInt(u32, bytes[8..12], value, .little);
            return bytes;
        }
    }.of;
    const tiff = "II*\x00\x0a\x00\x00\x00\x80\x00" ++ "\x08\x00" ++ entry(256, 1) ++
        entry(257, 1) ++ entry(258, 8) ++ entry(259, 1) ++ entry(262, 1) ++ entry(273, 8) ++
        entry(278, 1) ++ entry(279, 1) ++ "\x00\x00\x00\x00";
    try Put.put(runtime, board, "public.tiff", tiff);
    const converted = (try macos.read_pasteboard(runtime, arena, board)).image;
    try testing.expectEqual(prompt_image.Mime.png, prompt_image.Mime.sniff(converted).?);
    try testing.expectEqual(
        prompt_image.Size{ .w = 1, .h = 1 },
        prompt_image.pixel_size(converted).?,
    );
    try Put.put(runtime, board, "public.file-url", "file:///tmp/a%20b.png");
    try testing.expectEqualStrings(
        "/tmp/a b.png",
        (try macos.read_pasteboard(runtime, arena, board)).file,
    );
}
