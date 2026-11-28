//! Adds the process-backed check tool to the session's codemode catalog.
const CheckCatalog = @This();
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const catalog_module = @import("../codemode/catalog.zig");
const Check = @import("../checks/Check.zig");
const format_note = @import("../checks/format_note.zig");
const Catalog = catalog_module.Catalog;
const Tool = catalog_module.Tool;
const Result = catalog_module.Result;
const CallId = catalog_module.CallId;
const NAME = Check.TOOL.name;
const TOOL = Check.TOOL;

const PENDING_MAX: u32 = 8;
/// The most files with a format-on-edit note; a check past it keeps the older notes only.
const NOTES_MAX: u32 = 2048;
/// The most edit, write and read calls in flight whose result the notes watch.
const WATCHED_MAX: u32 = 64;
pub const CHECK_BIT: u32 = 1 << 24;

gpa: Allocator,
inner: Catalog,
tool: *Check,
admission: *Admission,
tools: []const Tool,
slots: [PENDING_MAX]Slot,
/// Serializes checks and known LSP writes, but never file reads.
check_mutex: std.Io.Mutex = .init,
/// Notes and watched calls have a separate lock: a checker may run for minutes.
notes_mutex: std.Io.Mutex = .init,
/// Absolute path -> the format-on-edit note of its last check (`checks/format_note.zig`).
/// Keys and values are owned by gpa.
notes: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
watched: [WATCHED_MAX]Watched = @splat(.{}),

/// The tools whose result reads or clears a note.
const WatchedTool = enum { edit, write, read };

/// A call in flight of a watched tool: `file` (owned by gpa) is its absolute path.
const Watched = struct {
    used: bool = false,
    id: CallId = undefined,
    tool: WatchedTool = .read,
    file: []const u8 = "",
};

const Slot = struct {
    used: bool = false,
    memory: std.heap.ArenaAllocator,
    result: Result = .{ .text = "" },
};

const VTABLE: Catalog.VTable = .{ .list = list, .start = start, .wait = wait };

const Admission = @import("../sandbox/admission.zig");

pub fn init(
    gpa: Allocator,
    inner: Catalog,
    tool: *Check,
    admission: *Admission,
) Allocator.Error!CheckCatalog {
    const inner_tools = inner.list();
    const tools = try gpa.alloc(Tool, inner_tools.len + 1);
    @memcpy(tools[0..inner_tools.len], inner_tools);
    tools[inner_tools.len] = TOOL;
    var out: CheckCatalog = .{
        .gpa = gpa,
        .inner = inner,
        .tool = tool,
        .admission = admission,
        .tools = tools,
        .slots = undefined,
    };
    for (&out.slots) |*slot| slot.* = .{ .memory = .init(gpa) };
    return out;
}

pub fn deinit(check_catalog: *CheckCatalog) void {
    for (&check_catalog.slots) |*slot| slot.memory.deinit();
    for (&check_catalog.watched) |*watched| {
        if (watched.used) check_catalog.gpa.free(watched.file);
    }
    var entries = check_catalog.notes.iterator();
    while (entries.next()) |entry| {
        check_catalog.gpa.free(entry.key_ptr.*);
        check_catalog.gpa.free(entry.value_ptr.*);
    }
    check_catalog.notes.deinit(check_catalog.gpa);
    check_catalog.gpa.free(check_catalog.tools);
    check_catalog.* = undefined;
}

pub fn catalog(check_catalog: *CheckCatalog) Catalog {
    return .{ .context = check_catalog, .vtable = &VTABLE };
}

fn list(context: *anyopaque) []const Tool {
    const check_catalog: *CheckCatalog = @ptrCast(@alignCast(context));
    return check_catalog.tools;
}

fn start(
    context: *anyopaque,
    name: []const u8,
    args_json: []const u8,
    options: catalog_module.StartOptions,
    stop: *const std.atomic.Value(bool),
) catalog_module.StartError!CallId {
    const check_catalog: *CheckCatalog = @ptrCast(@alignCast(context));
    if (!std.mem.eql(u8, name, NAME)) {
        const id = try check_catalog.inner.start_with(name, args_json, options, stop);
        assert(@backingInt(id) & CHECK_BIT == 0);
        try check_catalog.watch(id, name, args_json);
        return id;
    }
    const io = check_catalog.tool.io;
    check_catalog.check_mutex.lockUncancelable(io);
    defer check_catalog.check_mutex.unlock(io);
    var notes: []const Check.Note = &.{};
    for (&check_catalog.slots, 0..) |*slot, index| {
        if (slot.used) continue;
        _ = slot.memory.reset(.retain_capacity);
        slot.result = if (stop.load(.acquire))
            .{ .text = "interrupted", .failed = true }
        else
            try check_catalog.tool.call_noted(
                slot.memory.allocator(),
                args_json,
                options.structured,
                stop,
                check_catalog.admission,
                &notes,
            );
        try check_catalog.keep_notes(notes);
        slot.used = true;
        return @fromBackingInt(CHECK_BIT | @as(u32, @intCast(index)));
    }
    return error.OutOfMemory;
}

fn wait(context: *anyopaque, id: CallId, arena: Allocator) error{OutOfMemory}!Result {
    const check_catalog: *CheckCatalog = @ptrCast(@alignCast(context));
    const raw: u32 = @backingInt(id);
    if (raw & CHECK_BIT == 0) {
        var out = try check_catalog.inner.wait(id, arena);
        try check_catalog.noted(id, arena, &out);
        return out;
    }
    const io = check_catalog.tool.io;
    check_catalog.check_mutex.lockUncancelable(io);
    defer check_catalog.check_mutex.unlock(io);
    const index = raw & ~CHECK_BIT;
    assert(index < PENDING_MAX);
    const slot = &check_catalog.slots[index];
    assert(slot.used);
    slot.used = false;
    return .{
        .text = try arena.dupe(u8, slot.result.text),
        .details_json = try arena.dupe(u8, slot.result.details_json),
        .failed = slot.result.failed,
    };
}
/// Stores the notes of a check: a file's note replaces its older one.
fn keep_notes(check_catalog: *CheckCatalog, notes: []const Check.Note) Allocator.Error!void {
    if (notes.len == 0) return;
    const io = check_catalog.tool.io;
    check_catalog.notes_mutex.lockUncancelable(io);
    defer check_catalog.notes_mutex.unlock(io);
    const gpa = check_catalog.gpa;
    for (notes) |note| {
        if (check_catalog.notes.getEntry(note.file)) |entry| {
            const text = try gpa.dupe(u8, note.text);
            gpa.free(entry.value_ptr.*);
            entry.value_ptr.* = text;
            continue;
        }
        if (check_catalog.notes.count() >= NOTES_MAX) continue;
        const file = try gpa.dupe(u8, note.file);
        errdefer gpa.free(file);
        const text = try gpa.dupe(u8, note.text);
        errdefer gpa.free(text);
        try check_catalog.notes.put(gpa, file, text);
    }
}

/// Remembers an edit, write or read call while a note exists: its result reads or clears it.
fn watch(
    check_catalog: *CheckCatalog,
    id: CallId,
    name: []const u8,
    args_json: []const u8,
) Allocator.Error!void {
    const tool = std.meta.stringToEnum(WatchedTool, name) orelse return;
    const io = check_catalog.tool.io;
    check_catalog.notes_mutex.lockUncancelable(io);
    defer check_catalog.notes_mutex.unlock(io);
    if (check_catalog.notes.count() == 0) return;
    const slot = for (&check_catalog.watched) |*slot| {
        if (!slot.used) break slot;
    } else return;
    var memory: std.heap.ArenaAllocator = .init(check_catalog.gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    const file = try check_catalog.note_path(arena, args_json) orelse return;
    const owned = try check_catalog.gpa.dupe(u8, file);
    slot.* = .{ .used = true, .id = id, .tool = tool, .file = owned };
}

fn note_path(
    check_catalog: *const CheckCatalog,
    arena: Allocator,
    args_json: []const u8,
) Allocator.Error!?[]const u8 {
    const Args = struct { path: []const u8 = "" };
    const args = std.json.parseFromSliceLeaky(Args, arena, args_json, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return try std.fs.path.resolve(arena, &.{ check_catalog.tool.root, args.path });
}

/// A successful direct read did not pass through watch/wait. It clears the same note.
pub fn read_completed(
    check_catalog: *CheckCatalog,
    arena: Allocator,
    args_json: []const u8,
) Allocator.Error!void {
    const io = check_catalog.tool.io;
    check_catalog.notes_mutex.lockUncancelable(io);
    defer check_catalog.notes_mutex.unlock(io);
    if (check_catalog.notes.count() == 0) return;
    const path = try check_catalog.note_path(arena, args_json) orelse return;
    const file = try format_note.real(arena, io, path);
    const index = check_catalog.notes.getIndex(file) orelse return;
    check_catalog.forget(index);
}

/// The note of a failed edit's file goes after its "oldText not found" text; a call that
/// succeeds on the file clears its note.
fn noted(
    check_catalog: *CheckCatalog,
    id: CallId,
    arena: Allocator,
    out: *Result,
) Allocator.Error!void {
    const io = check_catalog.tool.io;
    check_catalog.notes_mutex.lockUncancelable(io);
    defer check_catalog.notes_mutex.unlock(io);
    const slot = for (&check_catalog.watched) |*slot| {
        if (slot.used and slot.id == id) break slot;
    } else return;
    defer {
        check_catalog.gpa.free(slot.file);
        slot.* = .{};
    }
    const file = try format_note.real(arena, check_catalog.tool.io, slot.file);
    const index = check_catalog.notes.getIndex(file) orelse return;
    const note = check_catalog.notes.values()[index];
    const miss = std.mem.find(u8, out.text, "oldText not found") != null and
        std.mem.find(u8, out.text, "applied already") == null;
    if (slot.tool == .edit and out.failed and miss) {
        out.text = try arena.print("{s}\nnote: {s}", .{ out.text, note });
    }
    if (out.failed) return;
    check_catalog.forget(index);
}

fn forget(check_catalog: *CheckCatalog, index: usize) void {
    check_catalog.gpa.free(check_catalog.notes.keys()[index]);
    check_catalog.gpa.free(check_catalog.notes.values()[index]);
    check_catalog.notes.swapRemoveAt(index);
}
const testing = std.testing;

/// The inner catalog of the note test: every call ends with `result`.
const NoteStub = struct {
    result: Result,

    fn list(context: *anyopaque) []const Tool {
        _ = context;
        return &.{};
    }

    fn start(
        context: *anyopaque,
        name: []const u8,
        args_json: []const u8,
        options: catalog_module.StartOptions,
        stop: *const std.atomic.Value(bool),
    ) catalog_module.StartError!CallId {
        _ = .{ context, name, args_json, options, stop };
        return @fromBackingInt(1);
    }

    fn wait(context: *anyopaque, id: CallId, arena: Allocator) error{OutOfMemory}!Result {
        _ = id;
        const stub: *NoteStub = @ptrCast(@alignCast(context));
        return .{ .text = try arena.dupe(u8, stub.result.text), .failed = stub.result.failed };
    }
};

// reference: src/agent_core/code_test.odin:73
test "reference: a failed edit gets the format note until a read clears it" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var fixture = testing.tmpDir(.{});
    defer fixture.cleanup();
    const root = try fixture.dir.realPathFileAlloc(testing.io, ".", arena);
    const file = try std.fs.path.join(arena, &.{ root, "a.go" });
    const miss = try arena.print(
        "edit 1: oldText not found in {s} (it must match exactly)",
        .{file},
    );
    var stub: NoteStub = .{ .result = .{ .text = miss, .failed = true } };
    const vtable: Catalog.VTable = .{
        .list = NoteStub.list,
        .start = NoteStub.start,
        .wait = NoteStub.wait,
    };
    var check: Check = undefined;
    check.io = testing.io;
    check.root = root;
    var admission: Admission = undefined;
    var catalog_view: CheckCatalog = try .init(
        testing.allocator,
        .{ .context = &stub, .vtable = &vtable },
        &check,
        &admission,
    );
    defer catalog_view.deinit();
    try catalog_view.keep_notes(&.{.{ .file = file, .text = "gofmt reformatted lines 2 of a.go" }});
    const calls = catalog_view.catalog();
    const stop: std.atomic.Value(bool) = .init(false);
    const args = "{\"path\":\"a.go\",\"oldText\":\"x\",\"newText\":\"y\"}";
    const edit = try calls.start("edit", args, false, &stop);
    const failed = try calls.wait(edit, arena);
    const suffix = "\nnote: gofmt reformatted lines 2 of a.go";
    try testing.expectEqualStrings(suffix, failed.text[failed.text.len -| suffix.len..]);
    try testing.expectEqual(1, catalog_view.notes.count());
    stub.result = .{ .text = "1\tpackage a" };
    const read = try calls.start("read", "{\"path\":\"a.go\"}", false, &stop);
    _ = try calls.wait(read, arena);
    try testing.expectEqual(0, catalog_view.notes.count());
}

// A failed edit of a file the last check formatted gets the note once; a read clears it.
test "checks format note: a failed edit gets the note; a read clears it" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    const miss = "edit 1: oldText not found in a.go (it must match exactly)";
    var stub: NoteStub = .{ .result = .{ .text = miss, .failed = true } };
    const vtable: Catalog.VTable = .{
        .list = NoteStub.list,
        .start = NoteStub.start,
        .wait = NoteStub.wait,
    };
    var check: Check = undefined;
    check.io = testing.io;
    check.root = root;
    var admission: Admission = undefined;
    const inner: Catalog = .{ .context = &stub, .vtable = &vtable };
    var check_catalog: CheckCatalog = try .init(testing.allocator, inner, &check, &admission);
    defer check_catalog.deinit();
    const file = try std.fs.path.join(arena, &.{ root, "a.go" });
    const note = "gofmt reformatted lines 2 of a.go";
    try check_catalog.keep_notes(&.{.{ .file = file, .text = note }});
    const calls = check_catalog.catalog();
    var stop: std.atomic.Value(bool) = .init(false);
    const edit_args = "{\"path\":\"a.go\",\"oldText\":\"x\",\"newText\":\"y\"}";
    const edit = try calls.start("edit", edit_args, false, &stop);
    const missed = try calls.wait(edit, arena);
    try testing.expectEqualStrings(miss ++ "\nnote: " ++ note, missed.text);
    try testing.expectEqual(1, check_catalog.notes.count());
    stub.result = .{ .text = "1\tpackage a" };
    const read = try calls.start("read", "{\"path\":\"a.go\"}", false, &stop);
    const shown = try calls.wait(read, arena);
    try testing.expectEqualStrings("1\tpackage a", shown.text);
    try testing.expectEqual(0, check_catalog.notes.count());
}
