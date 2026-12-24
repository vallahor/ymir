//! The grammar store (`~/.ymir/grammars`): the grammars that are not built in. A pinned grammar
//! (grammars.DOWNLOADS) is downloaded file by file, each file checked against its sha256, and
//! compiled into a shared library with the first C compiler found; the library is loaded at run
//! time. A user's own grammar (`<id>/local/`) needs no download and no hash, and it wins over
//! every other grammar of the same id. Each failure gives one line (`note_of`) and the line
//! finder reads the files.
//!
//! The network and the compiler are passed in. In the server the server runs them itself, not
//! the agent's bash (`InstallTools`): a download goes only to a host the `net` policy rules
//! and the network allowlist allow, and the compiler runs in the OS sandbox with the network off
//! and only the install's `<version>.tmp` folder writable. With `auto_download` off (the default)
//! nothing downloads or compiles by itself: a pinned grammar that is not installed stays missing,
//! and its files get the line finder.

const Store = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ts = @import("ts.zig");
const grammars = @import("grammars.zig");

const Grammar = grammars.Grammar;
const Download = grammars.Download;

gpa: Allocator,
io: Io,
root: []const u8,
network: Network,
compiler: Compiler,
os: std.Target.Os.Tag,
downloads: *const grammars.DownloadTable,
/// The `auto_download` setting; the runner changes it when the settings change.
auto_download: std.atomic.Value(bool),
/// Slot texts, outlines and notes: they live as long as the store.
arena: std.heap.ArenaAllocator,
mutex: Io.Mutex = .init,
slots: [SLOTS_MAX]Slot = undefined,
slot_count: u32 = 0,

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

/// A download or a compile that failed. The one-line reason goes in `ToolDiagnostics.line`.
pub const ToolError = error{
    /// The session's network refuses the host.
    Refused,
    /// The process did not start or could not run.
    NotRun,
    /// The process ended with a failure, a signal, a crash or a timeout.
    Failed,
};
pub const ToolCallError = ToolError || Allocator.Error;

pub const ToolDiagnostics = struct {
    /// The one-line reason of the failure.
    line: []const u8 = "",
};

/// The network: one URL into one file.
pub const Network = struct {
    context: *anyopaque,
    /// Writes the bytes of `url` (at most `bytes_max`) into `path`.
    fetch: *const fn (
        context: *anyopaque,
        arena: Allocator,
        url: []const u8,
        path: []const u8,
        bytes_max: u32,
        diagnostics: ?*ToolDiagnostics,
    ) ToolCallError!void,
};

/// The compiler side: whether a program is on the PATH, and one command run to its end.
pub const Compiler = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        found: *const fn (
            context: *anyopaque,
            arena: Allocator,
            program: []const u8,
        ) Allocator.Error!bool,
        /// Runs the command; it must end with exit 0. `writable` is the one folder the compile
        /// may write; the output is in it.
        run: *const fn (
            context: *anyopaque,
            arena: Allocator,
            argv: []const []const u8,
            writable: []const u8,
            diagnostics: ?*ToolDiagnostics,
        ) ToolCallError!void,
    };
};

/// Why a grammar did not install or load. The detail is in `Diagnostics`; `describe` gives
/// the line.
pub const InstallError = error{
    /// A user grammar has no library and no src/parser.c.
    NoSource,
    /// A user grammar has no outline query, and ymir has none for its id.
    NoOutlineQuery,
    CreateFailed,
    DownloadFailed,
    ReadFailed,
    HashMismatch,
    WriteFailed,
    NoCompiler,
    CompileFailed,
    LoadFailed,
    /// The library does not export `tree_sitter_<grammar>`.
    NoSymbol,
    /// The language's ABI version is outside the range this tree-sitter reads.
    AbiOutside,
    /// The outline query does not compile against the built parser.
    QueryFailed,
    MoveFailed,
};
const LoadError = InstallError || Allocator.Error;

pub const Diagnostics = struct {
    /// The path, file, library name, compiler names or program the failure names.
    subject: []const u8 = "",
    /// The error name, the query error kind, the missing symbol, or the line of the network
    /// or the compiler.
    cause: []const u8 = "",
    /// The ABI version, or the byte of a query error.
    number: u32 = 0,
};

/// The one-line reason of an install failure.
pub fn describe(
    arena: Allocator,
    err: InstallError,
    diagnostics: Diagnostics,
) Allocator.Error![]const u8 {
    const subject = diagnostics.subject;
    const cause = diagnostics.cause;
    switch (err) {
        error.NoSource => return arena.print("local/ has no {s} and no src/parser.c", .{subject}),
        error.NoOutlineQuery => return "no outline query: add local/queries/outline.scm",
        error.CreateFailed => return arena.print("cannot create {s}: {s}", .{ subject, cause }),
        error.DownloadFailed => return arena.print(
            "download of {s} failed: {s}",
            .{ subject, cause },
        ),
        error.ReadFailed => return arena.print(
            "cannot read the download of {s}: {s}",
            .{ subject, cause },
        ),
        error.HashMismatch => return arena.print(
            "{s} does not match its sha256; it is not installed",
            .{subject},
        ),
        error.WriteFailed => return arena.print("cannot write {s}: {s}", .{ subject, cause }),
        error.NoCompiler => return arena.print(
            "no C compiler found ({s}); install one to read these files with the grammar",
            .{subject},
        ),
        error.CompileFailed => return arena.print(
            "compile with {s} failed: {s}",
            .{ subject, cause },
        ),
        error.LoadFailed => return arena.print("cannot load {s}: {s}", .{ subject, cause }),
        error.NoSymbol => return arena.print("{s} has no {s}", .{ subject, cause }),
        error.AbiOutside => return arena.print(
            "ABI {d} is outside {d} to {d}",
            .{ diagnostics.number, ts.LANGUAGE_VERSION_MIN, ts.LANGUAGE_VERSION_MAX },
        ),
        error.QueryFailed => return arena.print(
            "queries/outline.scm does not compile with the built parser ({s} error at byte " ++
                "{d}); it is not installed",
            .{ cause, diagnostics.number },
        ),
        error.MoveFailed => return arena.print("cannot move {s}: {s}", .{ subject, cause }),
    }
}

/// Records the detail of a failure and gives its error.
fn failure(
    diagnostics: *Diagnostics,
    subject: []const u8,
    cause: []const u8,
    err: InstallError,
) InstallError {
    diagnostics.* = .{ .subject = subject, .cause = cause };
    return err;
}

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
    extern "kernel32" fn GetProcAddress(
        module: *anyopaque,
        name: [*:0]const u8,
    ) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn FreeLibrary(module: *anyopaque) callconv(.winapi) c_int;

    fn open(arena: Allocator, path: []const u8) !@This() {
        const wide = try std.unicode.wtf8ToWtf16LeAllocZ(arena, path);
        return .{ .handle = LoadLibraryW(wide.ptr) orelse return error.FileNotFound };
    }

    fn lookup(library: *@This(), comptime T: type, name: [:0]const u8) ?T {
        // A function pointer has a wider alignment than *anyopaque on aarch64.
        return @ptrCast(@alignCast(GetProcAddress(library.handle, name.ptr) orelse return null));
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

/// install: a grammar may download and compile (as `auto_download` allows); present: only a
/// library already in the store loads.
const LoadMode = enum { install, present, asked };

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
    invalid_custom_outline: bool = false,
    /// The highlight query; "": none, so the grammar's text gets no span.
    highlights: []const u8 = "",
    precedence: grammars.Precedence = .first,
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
    /// The pinned grammar catalog; defaults to `grammars.DOWNLOADS`.
    downloads: *const grammars.DownloadTable = &grammars.DOWNLOADS,
    /// The `auto_download` setting: off, a missing pinned grammar is not installed.
    auto_download: bool = false,
};

/// Reads the user grammars of the store root (a missing root has none).
pub fn init(store: *Store, options: Options) Allocator.Error!void {
    store.* = .{
        .gpa = options.gpa,
        .io = options.io,
        .root = options.root,
        .network = options.network,
        .compiler = options.compiler,
        .os = options.os,
        .downloads = options.downloads,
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
    assert(store.slot_count <= SLOTS_MAX);
    for (store.slots[0..store.slot_count]) |*slot| {
        if (slot.state != .missing or slot.announced) continue;
        // only a pinned grammar can be missing
        assert(!slot.user);
        try out.append(arena, .{
            .id = slot.id,
            .version = store.downloads.get(slot.download.?).rev,
            .extensions = slot.extensions,
        });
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
    return store.ready(index, .install);
}

/// The grammar of `extension` that the store has already: a user grammar with its library
/// built, else a pinned grammar whose library is installed. Nothing downloads or compiles,
/// and a missing grammar makes no Install notice. Null: none, it failed, or an install holds
/// the store (the caller does not wait for a download or a compile).
pub fn present_grammar(store: *Store, extension: []const u8) ?Grammar {
    if (extension.len == 0) return null;
    if (!store.mutex.tryLock()) return null;
    defer store.mutex.unlock(store.io);
    if (store.find_user(extension)) |index| return store.ready(index, .present);
    const known = grammars.known_of_extension(extension) orelse return null;
    const download = switch (known) {
        .download => |download| download,
        .builtin => return null,
    };
    const index = store.find_download(download) orelse return null;
    return store.ready(index, .present);
}

/// Whether an installed grammar with an outline query reads `extension`: a user grammar
/// with its own or ymir's query, or a pinned grammar whose library is in the store. A
/// grammar that can be downloaded but is not installed does not count. Nothing is loaded.
pub fn has_installed(store: *Store, extension: []const u8) bool {
    if (extension.len == 0) return false;
    store.mutex.lockUncancelable(store.io);
    defer store.mutex.unlock(store.io);
    return store.has_installed_locked(extension);
}

/// Same as `has_installed`; the caller holds `store.mutex`.
pub fn has_installed_locked(store: *Store, extension: []const u8) bool {
    if (extension.len == 0) return false;
    var buffer: [4096]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    const scratch = fixed.allocator();
    if (store.find_user(extension)) |index| {
        const slot = store.slots[index];
        // A user grammar with no parser of its own, or one that failed, reads no file.
        const facts = store.user_slot_facts(slot);
        if (!facts.parser) return false;
        if (grammars.known_of_id(slot.id)) |known| {
            if (grammars.outline_of(known).len > 0) return true;
        }
        return facts.custom_outline;
    }
    const known = grammars.known_of_extension(extension) orelse return false;
    const download = switch (known) {
        .download => |download| download,
        .builtin => return false,
    };
    if (store.download_failed(download)) return false;
    const entry = store.downloads.get(download);
    if (entry.outline.len == 0) return false;
    const library_path = std.fs.path.join(scratch, &.{
        store.root,
        @tagName(download),
        entry.rev,
        library_name(store.os),
    }) catch |err| switch (err) {
        error.OutOfMemory => return false,
    };
    return store.exists(library_path);
}

/// What the user's own grammar for an extension (`<id>/local/`) gives.
pub const UserFacts = struct {
    /// The folder name: the grammar's name in the import rules. It lives as long as the store.
    id: []const u8,
    /// The user's own parser reads the files: a library, or a `src/parser.c` to compile.
    parser: bool,
    /// The user's own outline query is there, and no load found it invalid.
    custom_outline: bool,
};

/// The facts of the user's own grammar for `extension`; null: no user grammar has it.
pub fn user_facts(store: *Store, extension: []const u8) ?UserFacts {
    if (extension.len == 0) return null;
    store.mutex.lockUncancelable(store.io);
    defer store.mutex.unlock(store.io);
    return store.user_facts_locked(extension);
}

/// Same as `user_facts`; the caller holds `store.mutex`.
pub fn user_facts_locked(store: *Store, extension: []const u8) ?UserFacts {
    if (extension.len == 0) return null;
    const index = store.find_user(extension) orelse return null;
    return store.user_slot_facts(store.slots[index]);
}

/// Whether the slot of `download` failed to load; the caller holds `store.mutex`.
fn download_failed(store: *Store, download: Download) bool {
    assert(store.slot_count <= SLOTS_MAX);
    for (store.slots[0..store.slot_count]) |slot| {
        const same = if (slot.download) |own| own == download else false;
        if (same and slot.state == .failed) return true;
    }
    return false;
}

/// The facts of a user slot; the caller holds `store.mutex`. A slot that failed to load has no
/// parser and no custom outline of its own.
fn user_slot_facts(store: *Store, slot: Slot) UserFacts {
    const none: UserFacts = .{ .id = slot.id, .parser = false, .custom_outline = false };
    var buffer: [4096]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    const scratch = fixed.allocator();
    // A path longer than the buffer names no file the store made.
    const local = std.fs.path.join(scratch, &.{ store.root, slot.id, "local" }) catch |err|
        switch (err) {
            error.OutOfMemory => return none,
        };
    const library = std.fs.path.join(scratch, &.{ local, library_name(store.os) }) catch |err|
        switch (err) {
            error.OutOfMemory => return none,
        };
    const source = std.fs.path.join(scratch, &.{ local, "src", "parser.c" }) catch |err|
        switch (err) {
            error.OutOfMemory => return none,
        };
    const query = std.fs.path.join(scratch, &.{ local, "queries", "outline.scm" }) catch |err|
        switch (err) {
            error.OutOfMemory => return none,
        };
    const failed = switch (slot.state) {
        .failed => true,
        .unknown, .ready, .missing => false,
    };
    if (failed) return none;
    const parser = store.exists(library) or store.exists(source);
    // A built-in id with no parser of the user's reads with the built-in parser.
    const builtin_parser = if (grammars.known_of_id(slot.id)) |known| known == .builtin else false;
    const reads = parser or builtin_parser;
    return .{
        .id = slot.id,
        .parser = parser,
        .custom_outline = reads and !slot.invalid_custom_outline and store.exists(query),
    };
}

/// Whether the library of a pinned grammar's current version is in the store, with an outline
/// query or not. Nothing is loaded.
pub fn has_library(store: *Store, download: Download) bool {
    store.mutex.lockUncancelable(store.io);
    defer store.mutex.unlock(store.io);
    return store.has_library_locked(download);
}

/// Same as `has_library`; the caller holds `store.mutex`.
pub fn has_library_locked(store: *Store, download: Download) bool {
    // A slot that failed to load reads no file, with its library or not.
    if (store.download_failed(download)) return false;
    var buffer: [4096]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    const entry = store.downloads.get(download);
    // A path longer than the buffer names no file the store made.
    const library_path = std.fs.path.join(fixed.allocator(), &.{
        store.root,
        @tagName(download),
        entry.rev,
        library_name(store.os),
    }) catch |err| switch (err) {
        error.OutOfMemory => return false,
    };
    return store.exists(library_path);
}

/// A pinned grammar, installed on its first use; null: the install or the load failed.
pub fn download_grammar(store: *Store, download: Download) ?Grammar {
    store.mutex.lockUncancelable(store.io);
    defer store.mutex.unlock(store.io);
    const index = store.find_download(download) orelse return null;
    return store.ready(index, .install);
}

pub const InstallOutcome = union(enum) {
    installed,
    /// Its one line; it lives as long as the store.
    failed: []const u8,
};

/// The user's install of a pinned grammar: it runs whatever `auto_download` says, and an
/// earlier failure is tried again. The network and the compiler keep their own checks.
pub fn install_now(store: *Store, download: Download) InstallOutcome {
    store.mutex.lockUncancelable(store.io);
    defer store.mutex.unlock(store.io);
    const index = store.find_download(download) orelse
        return .{ .failed = "the grammar store is full" };
    const slot = &store.slots[index];
    if (slot.state != .ready) {
        slot.state = .unknown;
        slot.note = null;
        slot.announced = false;
    }
    if (store.ready(index, .asked) != null) return .installed;
    return .{ .failed = slot.note orelse "the install failed" };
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
    const entry = store.downloads.get(download);
    store.slots[store.slot_count] = .{
        .id = @tagName(download),
        .user = false,
        .download = download,
        .grammar = entry.grammar,
        .extensions = entry.extensions,
    };
    store.slot_count += 1;
    assert(store.slot_count <= SLOTS_MAX);
    return store.slot_count - 1;
}

/// The grammar of a slot, loaded on its first use. A failure is kept: the next call gets
/// null at once. `present`: only a library already in the store loads (no download, no
/// compile, no state change when it is not there). `asked`: the user asked for the install,
/// so `auto_download` does not apply.
fn ready(store: *Store, index: u32, mode: LoadMode) ?Grammar {
    const slot = &store.slots[index];
    const may_install = store.install_allowed(mode);
    switch (slot.state) {
        .ready => return grammar_of_slot(slot),
        .failed => return null,
        .missing => if (!may_install) return null,
        .unknown => {},
    }
    var scratch: std.heap.ArenaAllocator = .init(store.gpa);
    defer scratch.deinit();
    if (mode == .present and !store.library_built(scratch.allocator(), slot)) return null;
    if (!slot.user) {
        if (may_install) {
            if (slot.state == .missing) slot.note = null;
        } else if (!store.library_present(scratch.allocator(), slot)) {
            // Nothing downloads or compiles: no process starts and no folder is made.
            slot.state = .missing;
            // With no memory for the note the grammar is still missing.
            slot.note = missing_line(store.arena.allocator(), slot.id) catch |err| switch (err) {
                error.OutOfMemory => null,
            };
            return null;
        }
    }
    var diagnostics: Diagnostics = .{};
    const loaded = if (slot.user)
        store.load_user(scratch.allocator(), slot, &diagnostics)
    else
        store.install(scratch.allocator(), slot, mode, &diagnostics);
    loaded catch |err| {
        slot.state = .failed;
        const reason = switch (err) {
            error.OutOfMemory => "out of memory",
            else => |refusal| describe(
                scratch.allocator(),
                refusal,
                diagnostics,
            ) catch |describe_err| switch (describe_err) {
                error.OutOfMemory => "out of memory",
            },
        };
        // With no memory for the note the grammar still failed.
        slot.note = note_line(
            store.arena.allocator(),
            slot.id,
            reason,
        ) catch |note_err| switch (note_err) {
            error.OutOfMemory => null,
        };
        return null;
    };
    slot.state = .ready;
    return grammar_of_slot(slot);
}

/// A missing grammar may download and compile: the user asked, or `auto_download` is on.
fn install_allowed(store: *Store, mode: LoadMode) bool {
    return switch (mode) {
        .asked => true,
        .install => store.auto_download.load(.monotonic),
        .present => false,
    };
}

fn grammar_of_slot(slot: *const Slot) Grammar {
    return .{
        .name = slot.id,
        .language = slot.language.?,
        .outline = slot.outline,
        .highlights = slot.highlights,
        .precedence = slot.precedence,
        .invalid_custom_outline = slot.invalid_custom_outline,
    };
}

/// The slot's library is in the store: a user grammar's built library, or a pinned
/// grammar's current version.
fn library_built(store: *Store, scratch: Allocator, slot: *const Slot) bool {
    if (!slot.user) return store.library_present(scratch, slot);
    // With no memory the library counts as absent.
    const parts = [_][]const u8{ store.root, slot.id, "local", library_name(store.os) };
    const path = std.fs.path.join(scratch, &parts) catch |err| switch (err) {
        error.OutOfMemory => return false,
    };
    return store.exists(path);
}

/// The highlight query at `path`, kept in the store arena; "": none or unreadable (the
/// grammar's text gets no span).
fn read_highlights(store: *Store, path: []const u8) Allocator.Error![]const u8 {
    const arena = store.arena.allocator();
    const limit: Io.Limit = .limited(SMALL_BYTES_MAX);
    return Io.Dir.cwd().readFileAlloc(store.io, path, arena, limit) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => "",
    };
}

/// The highlight query of a pinned version installed before the query was a pinned file:
/// fetched alone into `<folder>.download`, checked against its sha256, then put in
/// `<folder>/queries/`. A failure leaves the grammar without spans.
fn fetch_highlights(
    store: *Store,
    scratch: Allocator,
    entry: grammars.DownloadEntry,
    folder: []const u8,
) Allocator.Error!void {
    const sha256 = for (entry.queries) |file| {
        if (std.mem.eql(u8, file.path, grammars.HIGHLIGHTS_PATH)) break file.sha256;
    } else return;
    const download = try std.mem.concat(scratch, u8, &.{ folder, ".download" });
    store.remove_tree(download);
    defer store.remove_tree(download);
    const url_format = "https://raw.githubusercontent.com/{s}/{s}/{s}";
    const url = try scratch.print(url_format, .{
        entry.repo,
        entry.rev,
        grammars.HIGHLIGHTS_PATH,
    });
    const fetched = try std.fs.path.join(scratch, &.{ download, grammars.HIGHLIGHTS_PATH });
    Io.Dir.cwd().createDirPath(store.io, std.fs.path.dirname(fetched).?) catch return;
    var tool: ToolDiagnostics = .{};
    store.network.fetch(
        store.network.context,
        scratch,
        url,
        fetched,
        FILE_BYTES_MAX,
        &tool,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Refused, error.NotRun, error.Failed => return,
    };
    const limit: Io.Limit = .limited(FILE_BYTES_MAX);
    const cwd = Io.Dir.cwd();
    const data = cwd.readFileAlloc(store.io, fetched, scratch, limit) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    if (!sha256_matches(data, sha256)) return;
    const path = try std.fs.path.join(scratch, &.{ folder, grammars.HIGHLIGHTS_PATH });
    store.write(path, data) catch |err| {
        std.log.debug("grammar store: write {s}: {t}", .{ path, err });
    };
}

/// The library of a pinned grammar's current version is in the store.
fn library_present(store: *Store, scratch: Allocator, slot: *const Slot) bool {
    const entry = store.downloads.get(slot.download.?);
    // With no memory the library counts as absent: the grammar stays missing.
    const path = std.fs.path.join(scratch, &.{
        store.root,
        slot.id,
        entry.rev,
        library_name(store.os),
    }) catch |err| switch (err) {
        error.OutOfMemory => return false,
    };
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
            if (known == .download) slot.grammar = store.downloads.get(known.download).grammar;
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
    const text = Io.Dir.cwd().readFileAlloc(
        store.io,
        path,
        arena,
        .limited(SMALL_BYTES_MAX),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    const meta = std.json.parseFromSliceLeaky(
        Meta,
        arena,
        text,
        .{ .ignore_unknown_fields = true },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            slot.note = try note_line(arena, slot.id, "local/meta.json is not valid JSON");
            return;
        },
    };
    if (meta.grammar) |grammar| slot.grammar = grammar;
    if (meta.extensions) |extensions| slot.extensions = extensions[0..@min(
        extensions.len,
        EXTENSIONS_MAX,
    )];
}

/// A user grammar: `local/grammar.<so|dylib|dll>`, else `local/src/parser.c` compiled there
/// (no hash). A local outline alone can use the built-in parser. If the query is invalid,
/// keep the product outline instead.
fn load_user(
    store: *Store,
    scratch: Allocator,
    slot: *Slot,
    diagnostics: *Diagnostics,
) LoadError!void {
    const local = try std.fs.path.join(scratch, &.{ store.root, slot.id, "local" });
    const library_path = try std.fs.path.join(scratch, &.{ local, library_name(store.os) });
    const query_path = try std.fs.path.join(scratch, &.{ local, "queries", "outline.scm" });
    const known = grammars.known_of_id(slot.id);
    const custom = Io.Dir.cwd().readFileAlloc(
        store.io,
        query_path,
        store.arena.allocator(),
        .limited(SMALL_BYTES_MAX),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => null,
        else => invalid: {
            slot.invalid_custom_outline = true;
            break :invalid null;
        },
    };
    if (!store.exists(library_path)) {
        const source = try std.fs.path.join(scratch, &.{ local, "src" });
        if (store.exists(try std.fs.path.join(scratch, &.{ source, "parser.c" }))) {
            try store.compile(scratch, source, library_path, local, diagnostics);
        } else if (known != null and known.? == .builtin and
            (custom != null or slot.invalid_custom_outline))
        {
            slot.language = grammars.builtin_grammar(known.?.builtin).language;
        } else {
            return failure(diagnostics, library_name(store.os), "", error.NoSource);
        }
    }
    if (known) |entry| slot.precedence = grammars.precedence_of(entry);
    const local_highlights =
        try std.fs.path.join(scratch, &.{ local, grammars.HIGHLIGHTS_PATH });
    slot.highlights = try store.read_highlights(local_highlights);
    if (slot.highlights.len == 0) {
        if (known) |entry| switch (entry) {
            .builtin => |known_builtin| {
                slot.highlights = grammars.BUILTINS.get(known_builtin).highlights;
            },
            .download => |download| {
                const rev = store.downloads.get(download).rev;
                const version = try std.fs.path.join(scratch, &.{ store.root, slot.id, rev });
                slot.highlights = try store.read_highlights(
                    try std.fs.path.join(scratch, &.{ version, grammars.HIGHLIGHTS_PATH }),
                );
            },
        };
    }
    if (custom == null and !slot.invalid_custom_outline and known == null)
        return error.NoOutlineQuery;
    if (slot.language == null) try store.open(scratch, slot, library_path, diagnostics);
    slot.outline = if (known) |entry| grammars.outline_of(entry) else "";
    if (custom) |query| {
        check_query(slot.language.?, query, null) catch |err| switch (err) {
            error.QueryFailed => {
                slot.invalid_custom_outline = true;
                return;
            },
        };
        slot.outline = query;
    }
}

/// A pinned grammar: `<root>/<id>/<rev>/` holds its files, its queries (`queries/*.scm`) and
/// its library. A missing library is installed in five steps: 1. every file and query is
/// fetched into `<rev>.download`; 2. each file
/// is checked against its sha256 and only then copied into `<rev>.tmp`; 3. the compiler
/// builds the library in `<rev>.tmp`, the one folder it may write; 4. the outline query is
/// checked against the built parser; 5. `<rev>.tmp` is renamed to `<rev>`, the store index
/// is updated and old versions are pruned. A failed step leaves no `<rev>` folder and no
/// `.download` or `.tmp` folder, so a later install starts clean.
fn install(
    store: *Store,
    scratch: Allocator,
    slot: *Slot,
    mode: LoadMode,
    diagnostics: *Diagnostics,
) LoadError!void {
    const entry = store.downloads.get(slot.download.?);
    slot.outline = entry.outline;
    slot.precedence = entry.precedence;
    const folder = try std.fs.path.join(scratch, &.{ store.root, slot.id, entry.rev });
    const library_path = try std.fs.path.join(scratch, &.{ folder, library_name(store.os) });
    const highlights_path =
        try std.fs.path.join(scratch, &.{ folder, grammars.HIGHLIGHTS_PATH });
    if (store.exists(library_path)) {
        if (store.install_allowed(mode) and !store.exists(highlights_path)) {
            try store.fetch_highlights(scratch, entry, folder);
        }
        slot.highlights = try store.read_highlights(highlights_path);
        return store.open(scratch, slot, library_path, diagnostics);
    }

    const cwd = Io.Dir.cwd();
    const download = try std.mem.concat(scratch, u8, &.{ folder, ".download" });
    const temporary = try std.mem.concat(scratch, u8, &.{ folder, ".tmp" });
    store.remove_tree(download);
    store.remove_tree(temporary);
    defer store.remove_tree(download);
    defer store.remove_tree(temporary);
    const lists = [_][]const grammars.PinnedFile{ entry.files, entry.queries };
    // 1. Fetch the sources and the queries.
    for (lists) |list| for (list) |file| {
        const url = try scratch.print(
            "https://raw.githubusercontent.com/{s}/{s}/{s}",
            .{ entry.repo, entry.rev, file.path },
        );
        const path = try std.fs.path.join(scratch, &.{ download, file.path });
        if (std.fs.path.dirname(path)) |parent| cwd.createDirPath(store.io, parent) catch |err|
            return failure(diagnostics, parent, @errorName(err), error.CreateFailed);
        var tool: ToolDiagnostics = .{};
        store.network.fetch(
            store.network.context,
            scratch,
            url,
            path,
            FILE_BYTES_MAX,
            &tool,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Refused, error.NotRun, error.Failed => return failure(
                diagnostics,
                file.path,
                tool.line,
                error.DownloadFailed,
            ),
        };
    };
    // 2. Check the sha256 of each file.
    for (lists) |list| for (list) |file| {
        const from = try std.fs.path.join(scratch, &.{ download, file.path });
        const data = cwd.readFileAlloc(
            store.io,
            from,
            scratch,
            .limited(FILE_BYTES_MAX),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return failure(diagnostics, file.path, @errorName(err), error.ReadFailed),
        };
        if (!sha256_matches(data, file.sha256)) return failure(
            diagnostics,
            file.path,
            "",
            error.HashMismatch,
        );
        const path = try std.fs.path.join(scratch, &.{ temporary, file.path });
        store.write(path, data) catch |err| return failure(
            diagnostics,
            path,
            @errorName(err),
            error.WriteFailed,
        );
    };
    // 3. Compile.
    const source = try std.fs.path.join(scratch, &.{ temporary, "src" });
    const temporary_library = try std.fs.path.join(
        scratch,
        &.{ temporary, library_name(store.os) },
    );
    try store.compile(scratch, source, temporary_library, temporary, diagnostics);
    // 4. Check the outline query against the built parser.
    try store.open(scratch, slot, temporary_library, diagnostics);
    const query = check_query(slot.language.?, entry.outline, diagnostics);
    slot.library.?.close();
    slot.library = null;
    slot.language = null;
    try query;
    // 5. Rename, index, prune.
    store.remove_tree(folder);
    Io.Dir.rename(cwd, temporary, cwd, folder, store.io) catch |err|
        return failure(diagnostics, temporary, @errorName(err), error.MoveFailed);
    var previous: []const u8 = "";
    try store.index_update(scratch, slot.id, entry.rev, &previous, diagnostics);
    store.prune(scratch, slot.id, entry.rev, previous);
    slot.highlights = try store.read_highlights(highlights_path);
    return store.open(scratch, slot, library_path, diagnostics);
}

const IndexEntry = struct { version: []const u8, previous: []const u8 = "" };
const Index = struct { langs: std.json.ArrayHashMap(IndexEntry) = .{} };

/// Sets `id`'s version in `<root>/index.json` (written to a temporary file, then renamed);
/// `previous` gets the version it keeps as the previous one ("" none).
fn index_update(
    store: *Store,
    scratch: Allocator,
    id: []const u8,
    version: []const u8,
    previous: *[]const u8,
    diagnostics: *Diagnostics,
) LoadError!void {
    const cwd = Io.Dir.cwd();
    const path = try std.fs.path.join(scratch, &.{ store.root, INDEX_FILE });
    var index: Index = .{};
    if (cwd.readFileAlloc(store.io, path, scratch, .limited(SMALL_BYTES_MAX))) |text| {
        // An index that does not parse is replaced.
        index = std.json.parseFromSliceLeaky(
            Index,
            scratch,
            text,
            .{ .ignore_unknown_fields = true },
        ) catch |err| switch (err) {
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
    store.write(temporary, text) catch |err| return failure(
        diagnostics,
        temporary,
        @errorName(err),
        error.WriteFailed,
    );
    Io.Dir.rename(cwd, temporary, cwd, path, store.io) catch |err|
        return failure(diagnostics, temporary, @errorName(err), error.MoveFailed);
}

/// Removes the folders of `id` other than `keep`, `previous` and the user's `local`
/// (stale `.tmp` and `.download` folders too).
fn prune(
    store: *Store,
    scratch: Allocator,
    id: []const u8,
    keep: []const u8,
    previous: []const u8,
) void {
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
    for (names.items) |name| {
        dir.deleteTree(store.io, name) catch |err| std.log.debug(
            "grammar store: remove {s}: {t}",
            .{ name, err },
        );
    }
}

/// Compiles `source/parser.c` (and `source/scanner.c` when it is there) into a shared
/// library with the first compiler found; the compile may write only `writable`.
fn compile(
    store: *Store,
    scratch: Allocator,
    source: []const u8,
    output: []const u8,
    writable: []const u8,
    diagnostics: *Diagnostics,
) LoadError!void {
    const toolchain = for (toolchains(store.os)) |candidate| {
        if (try store.compiler.vtable.found(
            store.compiler.context,
            scratch,
            candidate.program,
        )) break candidate;
    } else {
        const names = if (store.os == .windows) "zig cc, clang" else "zig cc, clang, cc";
        return failure(diagnostics, names, "", error.NoCompiler);
    };
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(scratch, toolchain.prefix);
    try argv.appendSlice(scratch, &.{ "-shared", "-O2", "-std=c11" });
    if (store.os != .windows) try argv.append(scratch, "-fPIC");
    try argv.appendSlice(scratch, &.{ "-I", source, "-o", output });
    try argv.append(scratch, try std.fs.path.join(scratch, &.{ source, "parser.c" }));
    const scanner = try std.fs.path.join(scratch, &.{ source, "scanner.c" });
    if (store.exists(scanner)) try argv.append(scratch, scanner);
    var tool: ToolDiagnostics = .{};
    store.compiler.vtable.run(
        store.compiler.context,
        scratch,
        argv.items,
        writable,
        &tool,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Refused, error.NotRun, error.Failed => return failure(
            diagnostics,
            toolchain.program,
            tool.line,
            error.CompileFailed,
        ),
    };
}

/// Loads the library and checks its language's ABI.
fn open(
    store: *Store,
    scratch: Allocator,
    slot: *Slot,
    path: []const u8,
    diagnostics: *Diagnostics,
) LoadError!void {
    var library = Library.open(scratch, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return failure(diagnostics, path, @errorName(err), error.LoadFailed),
    };
    const symbol = try scratch.printSentinel("tree_sitter_{s}", .{slot.grammar}, 0);
    const language_fn = library.lookup(LanguageFn, symbol) orelse {
        library.close();
        return failure(diagnostics, path, symbol, error.NoSymbol);
    };
    const language = language_fn();
    const version = ts.ts_language_abi_version(language);
    if (version < ts.LANGUAGE_VERSION_MIN or version > ts.LANGUAGE_VERSION_MAX) {
        library.close();
        diagnostics.* = .{ .number = version };
        return error.AbiOutside;
    }
    _ = store;
    slot.library = library;
    slot.language = language;
}

/// A cleanup: a folder that stays is logged, and a later install removes it first.
fn remove_tree(store: *Store, path: []const u8) void {
    Io.Dir.cwd().deleteTree(store.io, path) catch |err| std.log.debug(
        "grammar store: remove {s}: {t}",
        .{ path, err },
    );
}

fn exists(store: *Store, path: []const u8) bool {
    Io.Dir.cwd().access(store.io, path, .{}) catch return false;
    return true;
}

fn write(store: *Store, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try Io.Dir.cwd().createDirPath(store.io, parent);
    try Io.Dir.cwd().writeFile(store.io, .{ .sub_path = path, .data = data });
}

fn has_extension(extensions: []const []const u8, extension: []const u8) bool {
    for (extensions) |candidate| {
        if (std.ascii.eqlIgnoreCase(candidate, extension)) return true;
    }
    return false;
}

/// Checks that the outline query compiles against `language`. A failure puts the query error
/// kind and its byte in `diagnostics`.
pub fn check_query(
    language: *const ts.Language,
    outline: []const u8,
    diagnostics: ?*Diagnostics,
) error{QueryFailed}!void {
    var offset: u32 = 0;
    var kind: ts.QueryError = .none;
    const query = ts.ts_query_new(
        language,
        outline.ptr,
        @intCast(outline.len),
        &offset,
        &kind,
    ) orelse {
        if (diagnostics) |detail| detail.* = .{
            .cause = std.enums.tagName(ts.QueryError, kind) orelse "unknown",
            .number = offset,
        };
        return error.QueryFailed;
    };
    ts.ts_query_delete(query);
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
    return arena.print(
        "{s} grammar is not installed; fix: ask the user to press Install for {s} on the " ++
            "grammar notice above the composer; line-based guesses do not establish symbol absence",
        .{ id, id },
    );
}

/// "grammar <id>: <reason>; the line finder reads its files", on one line.
fn note_line(arena: Allocator, id: []const u8, reason: []const u8) Allocator.Error![]const u8 {
    const first = reason[0 .. std.mem.findAny(u8, reason, "\r\n") orelse reason.len];
    const cut = first[0..@min(first.len, NOTE_BYTES_MAX)];
    return arena.print("grammar {s}: {s}; the line finder reads its files", .{ id, cut });
}
