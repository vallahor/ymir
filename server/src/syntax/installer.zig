//! The grammar store (`~/.ymir/grammars`): the grammars that are not built in. A pinned grammar
//! (grammars.DOWNLOADS) is downloaded file by file, each file checked against its sha256, and
//! compiled into a shared library with the first C compiler found; the library is loaded at run
//! time. A user's own grammar (`<id>/local/`) needs no download and no hash, and it wins over
//! every other grammar of the same id. Each failure gives one line (`note_of`) and the line
//! finder reads the files.
//!
//! The network and the compiler are passed in. In the server the server runs them itself, not
//! the agent's bash (`InstallTools`): a download goes only to a host the `net` policy rules
//! and the network allowlist allow, and the compiler runs in the OS sandbox with the network off and only the install's
//! `<version>.tmp` folder writable. With `auto_download` off (the default) nothing downloads or
//! compiles by itself: a pinned grammar that is not installed stays missing, and its files get
//! the line finder.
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
/// The store index: the current and the previous version of each installed id.
pub const INDEX_FILE = "index.json";

/// The network: one URL into one file.
pub const Network = struct {
    context: *anyopaque,
    /// Writes the bytes of `url` (at most `bytes_max`) into `path`; null: written, else the
    /// one-line reason it failed.
    fetch: *const fn (context: *anyopaque, arena: Allocator, url: []const u8, path: []const u8, bytes_max: u32) Allocator.Error!?[]const u8,
};

/// The compiler side: whether a program is on the PATH, and one command run to its end.
pub const Compiler = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        found: *const fn (context: *anyopaque, arena: Allocator, program: []const u8) Allocator.Error!bool,
        /// Null: the command ended with exit 0; else the reason it failed. `writable` is the
        /// one folder the compile may write; the output is in it.
        run: *const fn (context: *anyopaque, arena: Allocator, argv: []const []const u8, writable: []const u8) Allocator.Error!?[]const u8,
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

/// missing: a pinned grammar that is not installed while `auto_download` is off.
const State = enum { unknown, ready, failed, missing };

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
    /// A missing grammar went out in an Install notice (`take_missing`).
    announced: bool = false,
};

/// A pinned grammar that is not installed while `auto_download` is off: what the Install notice
/// names. The texts are static.
pub const Missing = struct {
    id: []const u8,
    version: []const u8,
    extensions: []const []const u8,
};

pub const Options = struct {
    gpa: Allocator,
    io: Io,
    /// The store root (`<home>/.ymir/grammars`); it outlives the store.
    root: []const u8,
    network: Network,
    compiler: Compiler,
    os: std.Target.Os.Tag = builtin.os.tag,
    /// The `auto_download` setting: off, a missing pinned grammar is not installed.
    auto_download: bool = false,
};

pub const Store = struct {
    gpa: Allocator,
    io: Io,
    root: []const u8,
    network: Network,
    compiler: Compiler,
    os: std.Target.Os.Tag,
    /// The `auto_download` setting; the runner changes it when the settings change.
    auto_download: std.atomic.Value(bool),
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
            .auto_download = .init(options.auto_download),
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

    /// The pinned grammars found missing since the last call, each once: the Install notice.
    pub fn take_missing(store: *Store, arena: Allocator) Allocator.Error![]const Missing {
        store.mutex.lockUncancelable(store.io);
        defer store.mutex.unlock(store.io);
        var out: std.ArrayList(Missing) = .empty;
        for (store.slots[0..store.slot_count]) |*slot| {
            if (slot.state != .missing or slot.announced) continue;
            try out.append(arena, .{ .id = slot.id, .version = grammars.DOWNLOADS.get(slot.download.?).rev, .extensions = slot.extensions });
            slot.announced = true;
        }
        return out.items;
    }

    /// Turns the install of missing pinned grammars on or off (the `auto_download` setting).
    pub fn set_auto_download(store: *Store, on: bool) void {
        store.auto_download.store(on, .monotonic);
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
            .missing => if (!store.auto_download.load(.monotonic)) return null,
            .unknown => {},
        }
        var scratch: std.heap.ArenaAllocator = .init(store.gpa);
        defer scratch.deinit();
        if (!slot.user) {
            if (store.auto_download.load(.monotonic)) {
                if (slot.state == .missing) slot.note = null;
            } else if (!store.library_present(scratch.allocator(), slot)) {
                // Nothing downloads or compiles: no process starts and no folder is made.
                slot.state = .missing;
                slot.note = missing_line(store.arena.allocator(), slot.id) catch null;
                return null;
            }
        }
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

    /// The library of a pinned grammar's current version is in the store.
    fn library_present(store: *Store, scratch: Allocator, slot: *const Slot) bool {
        const entry = grammars.DOWNLOADS.get(slot.download.?);
        const path = std.fs.path.join(scratch, &.{ store.root, slot.id, entry.rev, library_name(store.os) }) catch return false;
        return store.exists(path);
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
            if (try store.compile(scratch, source, library_path, local)) |reason| return reason;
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
    /// is installed in five steps: 1. every file is fetched into `<rev>.download`; 2. each file
    /// is checked against its sha256 and only then copied into `<rev>.tmp`; 3. the compiler
    /// builds the library in `<rev>.tmp`, the one folder it may write; 4. the outline query is
    /// checked against the built parser; 5. `<rev>.tmp` is renamed to `<rev>`, the store index
    /// is updated and old versions are pruned. A failed step leaves no `<rev>` folder and no
    /// `.download` or `.tmp` folder, so a later install starts clean.
    fn install(store: *Store, scratch: Allocator, slot: *Slot) Allocator.Error!?[]const u8 {
        const entry = grammars.DOWNLOADS.get(slot.download.?);
        slot.outline = entry.outline;
        const folder = try std.fs.path.join(scratch, &.{ store.root, slot.id, entry.rev });
        const library_path = try std.fs.path.join(scratch, &.{ folder, library_name(store.os) });
        if (store.exists(library_path)) return store.open(scratch, slot, library_path);

        const cwd = Io.Dir.cwd();
        const download = try std.mem.concat(scratch, u8, &.{ folder, ".download" });
        const temporary = try std.mem.concat(scratch, u8, &.{ folder, ".tmp" });
        cwd.deleteTree(store.io, download) catch {};
        cwd.deleteTree(store.io, temporary) catch {};
        defer cwd.deleteTree(store.io, download) catch {};
        defer cwd.deleteTree(store.io, temporary) catch {};
        // 1. Fetch.
        for (entry.files) |file| {
            const url = try std.fmt.allocPrint(scratch, "https://raw.githubusercontent.com/{s}/{s}/{s}", .{ entry.repo, entry.rev, file.path });
            const path = try std.fs.path.join(scratch, &.{ download, file.path });
            if (std.fs.path.dirname(path)) |parent| cwd.createDirPath(store.io, parent) catch |err|
                return try std.fmt.allocPrint(scratch, "cannot create {s}: {t}", .{ parent, err });
            if (try store.network.fetch(store.network.context, scratch, url, path, FILE_BYTES_MAX)) |reason| {
                return try std.fmt.allocPrint(scratch, "download of {s} failed: {s}", .{ file.path, reason });
            }
        }
        // 2. Check the sha256 of each file.
        for (entry.files) |file| {
            const from = try std.fs.path.join(scratch, &.{ download, file.path });
            const data = cwd.readFileAlloc(store.io, from, scratch, .limited(FILE_BYTES_MAX)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return try std.fmt.allocPrint(scratch, "cannot read the download of {s}: {t}", .{ file.path, err }),
            };
            if (!sha256_matches(data, file.sha256)) {
                return try std.fmt.allocPrint(scratch, "{s} does not match its sha256; it is not installed", .{file.path});
            }
            const path = try std.fs.path.join(scratch, &.{ temporary, file.path });
            store.write(path, data) catch |err| return try std.fmt.allocPrint(scratch, "cannot write {s}: {t}", .{ path, err });
        }
        // 3. Compile.
        const source = try std.fs.path.join(scratch, &.{ temporary, "src" });
        const temporary_library = try std.fs.path.join(scratch, &.{ temporary, library_name(store.os) });
        if (try store.compile(scratch, source, temporary_library, temporary)) |reason| return reason;
        // 4. Check the outline query against the built parser.
        if (try store.open(scratch, slot, temporary_library)) |reason| return reason;
        const query = try query_failure(scratch, slot.language.?, entry.outline);
        slot.library.?.close();
        slot.library = null;
        slot.language = null;
        if (query) |reason| return reason;
        // 5. Rename, index, prune.
        cwd.deleteTree(store.io, folder) catch {};
        Io.Dir.rename(cwd, temporary, cwd, folder, store.io) catch |err|
            return try std.fmt.allocPrint(scratch, "cannot move {s}: {t}", .{ temporary, err });
        var previous: []const u8 = "";
        if (try store.index_update(scratch, slot.id, entry.rev, &previous)) |reason| return reason;
        store.prune(scratch, slot.id, entry.rev, previous);
        return store.open(scratch, slot, library_path);
    }

    const IndexEntry = struct { version: []const u8, previous: []const u8 = "" };
    const Index = struct { langs: std.json.ArrayHashMap(IndexEntry) = .{} };

    /// Sets `id`'s version in `<root>/index.json` (written to a temporary file, then renamed);
    /// `previous` gets the version it keeps as the previous one ("" none). Null: written.
    fn index_update(store: *Store, scratch: Allocator, id: []const u8, version: []const u8, previous: *[]const u8) Allocator.Error!?[]const u8 {
        const cwd = Io.Dir.cwd();
        const path = try std.fs.path.join(scratch, &.{ store.root, INDEX_FILE });
        var index: Index = .{};
        if (cwd.readFileAlloc(store.io, path, scratch, .limited(SMALL_BYTES_MAX))) |text| {
            // An index that does not parse is replaced.
            index = std.json.parseFromSliceLeaky(Index, scratch, text, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => .{},
            };
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        }
        const old = index.langs.map.get(id) orelse IndexEntry{ .version = "" };
        previous.* = if (std.mem.eql(u8, old.version, version)) old.previous else old.version;
        try index.langs.map.put(scratch, id, .{ .version = version, .previous = previous.* });
        const text = try std.json.Stringify.valueAlloc(scratch, index, .{ .whitespace = .indent_2 });
        const temporary = try std.mem.concat(scratch, u8, &.{ path, ".tmp" });
        store.write(temporary, text) catch |err| return try std.fmt.allocPrint(scratch, "cannot write {s}: {t}", .{ temporary, err });
        Io.Dir.rename(cwd, temporary, cwd, path, store.io) catch |err|
            return try std.fmt.allocPrint(scratch, "cannot move {s}: {t}", .{ temporary, err });
        return null;
    }

    /// Removes the folders of `id` other than `keep`, `previous` and the user's `local`
    /// (stale `.tmp` and `.download` folders too).
    fn prune(store: *Store, scratch: Allocator, id: []const u8, keep: []const u8, previous: []const u8) void {
        const parent = std.fs.path.join(scratch, &.{ store.root, id }) catch return;
        var dir = Io.Dir.cwd().openDir(store.io, parent, .{ .iterate = true }) catch return;
        defer dir.close(store.io);
        var names: std.ArrayList([]const u8) = .empty;
        var iterator = dir.iterate();
        while (names.items.len < ENTRIES_MAX) {
            const entry = (iterator.next(store.io) catch break) orelse break;
            const name = entry.name;
            if (std.mem.eql(u8, name, keep) or std.mem.eql(u8, name, "local")) continue;
            if (previous.len > 0 and std.mem.eql(u8, name, previous)) continue;
            names.append(scratch, scratch.dupe(u8, name) catch return) catch return;
        }
        for (names.items) |name| dir.deleteTree(store.io, name) catch {};
    }

    /// Compiles `source/parser.c` (and `source/scanner.c` when it is there) into a shared
    /// library with the first compiler found; the compile may write only `writable`.
    fn compile(store: *Store, scratch: Allocator, source: []const u8, output: []const u8, writable: []const u8) Allocator.Error!?[]const u8 {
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
        const failure = try store.compiler.vtable.run(store.compiler.context, scratch, argv.items, writable) orelse return null;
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

/// Null when the outline query compiles against `language`; else the reason.
pub fn query_failure(scratch: Allocator, language: *const ts.Language, outline: []const u8) Allocator.Error!?[]const u8 {
    var offset: u32 = 0;
    var kind: ts.QueryError = .none;
    const query = ts.ts_query_new(language, outline.ptr, @intCast(outline.len), &offset, &kind) orelse {
        const name = std.enums.tagName(ts.QueryError, kind) orelse "unknown";
        return try std.fmt.allocPrint(scratch, "queries/outline.scm does not compile with the built parser ({s} error at byte {d}); it is not installed", .{ name, offset });
    };
    ts.ts_query_delete(query);
    return null;
}

pub fn sha256_matches(data: []const u8, expected_hex: []const u8) bool {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.ascii.eqlIgnoreCase(&hex, expected_hex);
}

/// The line of a pinned grammar that is not installed (Odin `outline_missing`, the
/// Missing_Install hint).
fn missing_line(arena: Allocator, id: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{s} grammar is not installed; fix: ask the user to press Install for {s} on the grammar notice above the composer; line-based guesses do not establish symbol absence", .{ id, id });
}

/// "grammar <id>: <reason>; the line finder reads its files", on one line.
fn note_line(arena: Allocator, id: []const u8, reason: []const u8) Allocator.Error![]const u8 {
    const first = reason[0 .. std.mem.findAny(u8, reason, "\r\n") orelse reason.len];
    const cut = first[0..@min(first.len, NOTE_BYTES_MAX)];
    return std.fmt.allocPrint(arena, "grammar {s}: {s}; the line finder reads its files", .{ id, cut });
}
