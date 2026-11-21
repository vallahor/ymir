//! The grammar store (`~/.ymir/grammars`): the grammars that are not built in. A pinned grammar
//! (grammars.DOWNLOADS) is downloaded file by file, each file checked against its sha256, and
//! compiled into a shared library with the first C compiler found; the library is loaded at run
//! time. A user's own grammar (`<id>/local/`) needs no download and no hash, and it wins over
//! every other grammar of the same id. Each failure gives one line (`note_of`) and the line
//! finder reads the files.
//!
//! The network and the compiler are passed in. In the server they are tool calls through the
//! harness catalog (`CatalogTools`): the policy checks them and the bash tool runs them in the
//! sandbox.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ts = @import("ts.zig");
const grammars = @import("grammars.zig");

const Grammar = grammars.Grammar;
const Download = grammars.Download;

/// Grammars the store knows at most (user grammars and downloads together).
pub const SLOTS_MAX: u32 = 64;
/// Folders of the store read at most when it looks for user grammars.
const ENTRIES_MAX: u32 = 256;
/// Extensions one user grammar may name at most.
const EXTENSIONS_MAX: u32 = 16;
/// The largest file of a grammar (a generated parser.c reaches 15 MB).
pub const FILE_BYTES_MAX: u32 = 64 << 20;
/// The largest meta.json or outline query read.
const SMALL_BYTES_MAX: u32 = 1 << 20;
/// The longest note line kept.
const NOTE_BYTES_MAX: u32 = 300;

/// The bytes of one download, or the one-line reason it failed.
pub const Fetched = union(enum) { data: []const u8, failure: []const u8 };

/// The network: one URL to its bytes.
pub const Network = struct {
    context: *anyopaque,
    fetch: *const fn (context: *anyopaque, arena: Allocator, url: []const u8, bytes_max: u32) Allocator.Error!Fetched,
};

/// The compiler side: whether a program is on the PATH, and one command run to its end.
pub const Compiler = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        found: *const fn (context: *anyopaque, arena: Allocator, program: []const u8) Allocator.Error!bool,
        /// Null: the command ended with exit 0; else the reason it failed.
        run: *const fn (context: *anyopaque, arena: Allocator, argv: []const []const u8) Allocator.Error!?[]const u8,
    };
};

/// A C compiler the store may use, in the order it looks for them.
const Toolchain = struct { program: []const u8, prefix: []const []const u8 };

const TOOLCHAINS_POSIX = [_]Toolchain{
    .{ .program = "zig", .prefix = &.{ "zig", "cc" } },
    .{ .program = "clang", .prefix = &.{"clang"} },
    .{ .program = "cc", .prefix = &.{"cc"} },
};
const TOOLCHAINS_WINDOWS = [_]Toolchain{
    .{ .program = "zig", .prefix = &.{ "zig", "cc" } },
    .{ .program = "clang", .prefix = &.{"clang"} },
};

pub fn toolchains(os: std.Target.Os.Tag) []const Toolchain {
    return if (os == .windows) &TOOLCHAINS_WINDOWS else &TOOLCHAINS_POSIX;
}

pub fn library_name(os: std.Target.Os.Tag) []const u8 {
    return switch (os) {
        .windows => "grammar.dll",
        .macos, .ios => "grammar.dylib",
        else => "grammar.so",
    };
}

/// A loaded shared library. std.DynLib has no Windows side in this Zig, so Windows calls
/// LoadLibraryW and GetProcAddress itself.
const Library = if (builtin.os.tag == .windows) struct {
    handle: *anyopaque,

    extern "kernel32" fn LoadLibraryW(name: [*:0]const u16) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetProcAddress(module: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn FreeLibrary(module: *anyopaque) callconv(.winapi) c_int;

    fn open(arena: Allocator, path: []const u8) !@This() {
        const wide = try std.unicode.wtf8ToWtf16LeAllocZ(arena, path);
        return .{ .handle = LoadLibraryW(wide.ptr) orelse return error.FileNotFound };
    }

    fn lookup(library: *@This(), comptime T: type, name: [:0]const u8) ?T {
        return @ptrCast(GetProcAddress(library.handle, name.ptr) orelse return null);
    }

    fn close(library: *@This()) void {
        _ = FreeLibrary(library.handle);
    }
} else struct {
    inner: std.DynLib,

    fn open(arena: Allocator, path: []const u8) !@This() {
        _ = arena;
        return .{ .inner = try std.DynLib.open(path) };
    }

    fn lookup(library: *@This(), comptime T: type, name: [:0]const u8) ?T {
        return library.inner.lookup(T, name);
    }

    fn close(library: *@This()) void {
        library.inner.close();
    }
};

const LanguageFn = *const fn () callconv(.c) *const ts.Language;

const State = enum { unknown, ready, failed };

const Slot = struct {
    /// The folder name under the store root; for a download, its tag name.
    id: []const u8,
    /// A user grammar (`<id>/local/`); else a pinned download.
    user: bool,
    download: ?Download = null,
    /// The library's grammar name: it exports `tree_sitter_<grammar>`.
    grammar: []const u8,
    extensions: []const []const u8,
    state: State = .unknown,
    library: ?Library = null,
    language: ?*const ts.Language = null,
    outline: []const u8 = "",
    note: ?[]const u8 = null,
};

pub const Options = struct {
    gpa: Allocator,
    io: Io,
    /// The store root (`<home>/.ymir/grammars`); it outlives the store.
    root: []const u8,
    network: Network,
    compiler: Compiler,
    os: std.Target.Os.Tag = builtin.os.tag,
};

pub const Store = struct {
    gpa: Allocator,
    io: Io,
    root: []const u8,
    network: Network,
    compiler: Compiler,
    os: std.Target.Os.Tag,
    /// Slot texts, outlines and notes: they live as long as the store.
    arena: std.heap.ArenaAllocator,
    mutex: Io.Mutex = .init,
    slots: [SLOTS_MAX]Slot = undefined,
    slot_count: u32 = 0,

    /// Reads the user grammars of the store root (a missing root has none).
    pub fn init(store: *Store, options: Options) Allocator.Error!void {
        store.* = .{
            .gpa = options.gpa,
            .io = options.io,
            .root = options.root,
            .network = options.network,
            .compiler = options.compiler,
            .os = options.os,
            .arena = .init(options.gpa),
        };
        errdefer store.arena.deinit();
        try store.scan_user();
    }

    pub fn deinit(store: *Store) void {
        for (store.slots[0..store.slot_count]) |*slot| {
            if (slot.library) |*library| library.close();
        }
        store.arena.deinit();
        store.* = undefined;
    }

    /// The user grammar that reads files with `extension`, loaded; null: none, or it failed.
    pub fn user_grammar(store: *Store, extension: []const u8) ?Grammar {
        if (extension.len == 0) return null;
        store.mutex.lockUncancelable(store.io);
        defer store.mutex.unlock(store.io);
        const index = store.find_user(extension) orelse return null;
        return store.ready(index);
    }

    /// Whether an installed grammar with an outline query reads `extension`: a user grammar
    /// with its own or ymir's query, or a pinned grammar whose library is in the store. A
    /// grammar that can be downloaded but is not installed does not count. Nothing is loaded.
    pub fn has_installed(store: *Store, extension: []const u8) bool {
        if (extension.len == 0) return false;
        var buffer: [4096]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
        const scratch = fixed.allocator();
        store.mutex.lockUncancelable(store.io);
        defer store.mutex.unlock(store.io);
        if (store.find_user(extension)) |index| {
            const slot = store.slots[index];
            if (grammars.known_of_id(slot.id)) |known| {
                if (grammars.outline_of(known).len > 0) return true;
            }
            const query_path = std.fs.path.join(scratch, &.{ store.root, slot.id, "local", "queries", "outline.scm" }) catch return false;
            return store.exists(query_path);
        }
        const known = grammars.known_of_extension(extension) orelse return false;
        const download = switch (known) {
            .download => |download| download,
            .builtin => return false,
        };
        const entry = grammars.DOWNLOADS.get(download);
        if (entry.outline.len == 0) return false;
        const library_path = std.fs.path.join(scratch, &.{ store.root, @tagName(download), entry.rev, library_name(store.os) }) catch return false;
        return store.exists(library_path);
    }

    /// A pinned grammar, installed on its first use; null: the install or the load failed.
    pub fn download_grammar(store: *Store, download: Download) ?Grammar {
        store.mutex.lockUncancelable(store.io);
        defer store.mutex.unlock(store.io);
        const index = store.find_download(download) orelse return null;
        return store.ready(index);
    }

    /// The one line about the failed grammar of `extension`, or null.
    pub fn note_of(store: *Store, extension: []const u8) ?[]const u8 {
        if (extension.len == 0) return null;
        store.mutex.lockUncancelable(store.io);
        defer store.mutex.unlock(store.io);
        for (store.slots[0..store.slot_count]) |slot| {
            if (has_extension(slot.extensions, extension)) {
                if (slot.note) |note| return note;
            }
        }
        return null;
    }

    fn find_user(store: *Store, extension: []const u8) ?u32 {
        for (store.slots[0..store.slot_count], 0..) |slot, index| {
            if (slot.user and has_extension(slot.extensions, extension)) return @intCast(index);
        }
        return null;
    }

    fn find_download(store: *Store, download: Download) ?u32 {
        for (store.slots[0..store.slot_count], 0..) |slot, index| {
            if (slot.download == download) return @intCast(index);
        }
        if (store.slot_count >= SLOTS_MAX) return null;
        const entry = grammars.DOWNLOADS.get(download);
        store.slots[store.slot_count] = .{
            .id = @tagName(download),
            .user = false,
            .download = download,
            .grammar = entry.grammar,
            .extensions = entry.extensions,
        };
        store.slot_count += 1;
        return store.slot_count - 1;
    }

    /// The grammar of a slot, loaded on its first use. A failure is kept: the next call gets
    /// null at once.
    fn ready(store: *Store, index: u32) ?Grammar {
        const slot = &store.slots[index];
        switch (slot.state) {
            .ready => return .{ .name = slot.id, .language = slot.language.?, .outline = slot.outline },
            .failed => return null,
            .unknown => {},
        }
        var scratch: std.heap.ArenaAllocator = .init(store.gpa);
        defer scratch.deinit();
        const failure = (if (slot.user) store.load_user(scratch.allocator(), slot) else store.install(scratch.allocator(), slot)) catch |err| switch (err) {
            error.OutOfMemory => "out of memory",
        };
        if (failure) |reason| {
            slot.state = .failed;
            slot.note = note_line(store.arena.allocator(), slot.id, reason) catch null;
            return null;
        }
        slot.state = .ready;
        return .{ .name = slot.id, .language = slot.language.?, .outline = slot.outline };
    }

    /// The folders `<root>/<id>/local/`: a known id reads its known extensions; meta.json may
    /// name the grammar and the extensions (needed for an id ymir does not know).
    fn scan_user(store: *Store) Allocator.Error!void {
        const arena = store.arena.allocator();
        var root = Io.Dir.cwd().openDir(store.io, store.root, .{ .iterate = true }) catch return;
        defer root.close(store.io);
        var iterator = root.iterate();
        var entries: u32 = 0;
        while (entries < ENTRIES_MAX and store.slot_count < SLOTS_MAX) : (entries += 1) {
            const entry = (iterator.next(store.io) catch return) orelse return;
            if (entry.kind != .directory) continue;
            const local = try std.fs.path.join(arena, &.{ store.root, entry.name, "local" });
            Io.Dir.cwd().access(store.io, local, .{}) catch continue;
            const id = try arena.dupe(u8, entry.name);
            var slot: Slot = .{ .id = id, .user = true, .grammar = id, .extensions = &.{} };
            if (grammars.known_of_id(id)) |known| {
                slot.extensions = grammars.extensions_of(known);
                if (known == .download) slot.grammar = grammars.DOWNLOADS.get(known.download).grammar;
                if (known == .builtin and known.builtin == .csharp) slot.grammar = "c_sharp";
            }
            try store.read_meta(arena, local, &slot);
            if (slot.extensions.len == 0) continue;
            store.slots[store.slot_count] = slot;
            store.slot_count += 1;
        }
    }

    const Meta = struct { grammar: ?[]const u8 = null, extensions: ?[]const []const u8 = null };

    fn read_meta(store: *Store, arena: Allocator, local: []const u8, slot: *Slot) Allocator.Error!void {
        const path = try std.fs.path.join(arena, &.{ local, "meta.json" });
        const text = Io.Dir.cwd().readFileAlloc(store.io, path, arena, .limited(SMALL_BYTES_MAX)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        const meta = std.json.parseFromSliceLeaky(Meta, arena, text, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                slot.note = try note_line(arena, slot.id, "local/meta.json is not valid JSON");
                return;
            },
        };
        if (meta.grammar) |grammar| slot.grammar = grammar;
        if (meta.extensions) |extensions| slot.extensions = extensions[0..@min(extensions.len, EXTENSIONS_MAX)];
    }

    /// A user grammar: `local/grammar.<so|dylib|dll>`, else `local/src/parser.c` compiled there
    /// (no hash). Its outline query: `local/queries/outline.scm`, else ymir's for the id.
    fn load_user(store: *Store, scratch: Allocator, slot: *Slot) Allocator.Error!?[]const u8 {
        const local = try std.fs.path.join(scratch, &.{ store.root, slot.id, "local" });
        const library_path = try std.fs.path.join(scratch, &.{ local, library_name(store.os) });
        if (!store.exists(library_path)) {
            const source = try std.fs.path.join(scratch, &.{ local, "src" });
            if (!store.exists(try std.fs.path.join(scratch, &.{ source, "parser.c" }))) {
                return try std.fmt.allocPrint(scratch, "local/ has no {s} and no src/parser.c", .{library_name(store.os)});
            }
            if (try store.compile(scratch, source, library_path)) |reason| return reason;
        }
        const query_path = try std.fs.path.join(scratch, &.{ local, "queries", "outline.scm" });
        const arena = store.arena.allocator();
        slot.outline = Io.Dir.cwd().readFileAlloc(store.io, query_path, arena, .limited(SMALL_BYTES_MAX)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => if (grammars.known_of_id(slot.id)) |known| grammars.outline_of(known) else return "no outline query: add local/queries/outline.scm",
        };
        return store.open(scratch, slot, library_path);
    }

    /// A pinned grammar: `<root>/<id>/<rev>/` holds its files and its library. A missing library
    /// is installed: every file downloaded and checked first (into `<rev>.tmp`), then compiled,
    /// then the folder renamed.
    fn install(store: *Store, scratch: Allocator, slot: *Slot) Allocator.Error!?[]const u8 {
        const entry = grammars.DOWNLOADS.get(slot.download.?);
        slot.outline = entry.outline;
        const folder = try std.fs.path.join(scratch, &.{ store.root, slot.id, entry.rev });
        const library_path = try std.fs.path.join(scratch, &.{ folder, library_name(store.os) });
        if (store.exists(library_path)) return store.open(scratch, slot, library_path);

        const temporary = try std.mem.concat(scratch, u8, &.{ folder, ".tmp" });
        Io.Dir.cwd().deleteTree(store.io, temporary) catch {};
        for (entry.files) |file| {
            const url = try std.fmt.allocPrint(scratch, "https://raw.githubusercontent.com/{s}/{s}/{s}", .{ entry.repo, entry.rev, file.path });
            const data = switch (try store.network.fetch(store.network.context, scratch, url, FILE_BYTES_MAX)) {
                .data => |data| data,
                .failure => |reason| return try std.fmt.allocPrint(scratch, "download of {s} failed: {s}", .{ file.path, reason }),
            };
            if (!sha256_matches(data, file.sha256)) {
                return try std.fmt.allocPrint(scratch, "{s} does not match its sha256; it is not installed", .{file.path});
            }
            const path = try std.fs.path.join(scratch, &.{ temporary, file.path });
            store.write(path, data) catch |err| return try std.fmt.allocPrint(scratch, "cannot write {s}: {t}", .{ path, err });
        }
        const source = try std.fs.path.join(scratch, &.{ temporary, "src" });
        const temporary_library = try std.fs.path.join(scratch, &.{ temporary, library_name(store.os) });
        if (try store.compile(scratch, source, temporary_library)) |reason| return reason;
        Io.Dir.cwd().deleteTree(store.io, folder) catch {};
        Io.Dir.rename(Io.Dir.cwd(), temporary, Io.Dir.cwd(), folder, store.io) catch |err|
            return try std.fmt.allocPrint(scratch, "cannot move {s}: {t}", .{ temporary, err });
        return store.open(scratch, slot, library_path);
    }

    /// Compiles `source/parser.c` (and `source/scanner.c` when it is there) into a shared
    /// library with the first compiler found.
    fn compile(store: *Store, scratch: Allocator, source: []const u8, output: []const u8) Allocator.Error!?[]const u8 {
        const toolchain = for (toolchains(store.os)) |candidate| {
            if (try store.compiler.vtable.found(store.compiler.context, scratch, candidate.program)) break candidate;
        } else {
            const names = if (store.os == .windows) "zig cc, clang" else "zig cc, clang, cc";
            return try std.fmt.allocPrint(scratch, "no C compiler found ({s}); install one to read these files with the grammar", .{names});
        };
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(scratch, toolchain.prefix);
        try argv.appendSlice(scratch, &.{ "-shared", "-O2", "-std=c11" });
        if (store.os != .windows) try argv.append(scratch, "-fPIC");
        try argv.appendSlice(scratch, &.{ "-I", source, "-o", output });
        try argv.append(scratch, try std.fs.path.join(scratch, &.{ source, "parser.c" }));
        const scanner = try std.fs.path.join(scratch, &.{ source, "scanner.c" });
        if (store.exists(scanner)) try argv.append(scratch, scanner);
        const failure = try store.compiler.vtable.run(store.compiler.context, scratch, argv.items) orelse return null;
        return try std.fmt.allocPrint(scratch, "compile with {s} failed: {s}", .{ toolchain.program, failure });
    }

    /// Loads the library and checks its language's ABI.
    fn open(store: *Store, scratch: Allocator, slot: *Slot, path: []const u8) Allocator.Error!?[]const u8 {
        var library = Library.open(scratch, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return try std.fmt.allocPrint(scratch, "cannot load {s}: {t}", .{ path, err }),
        };
        const symbol = try std.fmt.allocPrintSentinel(scratch, "tree_sitter_{s}", .{slot.grammar}, 0);
        const language_fn = library.lookup(LanguageFn, symbol) orelse {
            library.close();
            return try std.fmt.allocPrint(scratch, "{s} has no {s}", .{ path, symbol });
        };
        const language = language_fn();
        const version = ts.ts_language_abi_version(language);
        if (version < ts.LANGUAGE_VERSION_MIN or version > ts.LANGUAGE_VERSION_MAX) {
            library.close();
            return try std.fmt.allocPrint(scratch, "ABI {d} is outside {d} to {d}", .{ version, ts.LANGUAGE_VERSION_MIN, ts.LANGUAGE_VERSION_MAX });
        }
        _ = store;
        slot.library = library;
        slot.language = language;
        return null;
    }

    fn exists(store: *Store, path: []const u8) bool {
        Io.Dir.cwd().access(store.io, path, .{}) catch return false;
        return true;
    }

    fn write(store: *Store, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |parent| try Io.Dir.cwd().createDirPath(store.io, parent);
        try Io.Dir.cwd().writeFile(store.io, .{ .sub_path = path, .data = data });
    }
};

fn has_extension(extensions: []const []const u8, extension: []const u8) bool {
    for (extensions) |candidate| {
        if (std.ascii.eqlIgnoreCase(candidate, extension)) return true;
    }
    return false;
}

pub fn sha256_matches(data: []const u8, expected_hex: []const u8) bool {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.ascii.eqlIgnoreCase(&hex, expected_hex);
}

/// "grammar <id>: <reason>; the line finder reads its files", on one line.
fn note_line(arena: Allocator, id: []const u8, reason: []const u8) Allocator.Error![]const u8 {
    const first = reason[0 .. std.mem.findAny(u8, reason, "\r\n") orelse reason.len];
    const cut = first[0..@min(first.len, NOTE_BYTES_MAX)];
    return std.fmt.allocPrint(arena, "grammar {s}: {s}; the line finder reads its files", .{ id, cut });
}
