//! Adds the host tool git_state (state_tool.zig) to the session's codemode catalog. Each call
//! runs at start, as the check layer's do, and its result waits in a slot.
const StateCatalog = @This();
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const catalog_module = @import("../codemode/catalog.zig");
const state_tool = @import("state_tool.zig");
const Catalog = catalog_module.Catalog;
const Tool = catalog_module.Tool;
const Result = catalog_module.Result;
const CallId = catalog_module.CallId;

const PENDING_MAX: u32 = 8;
pub const STATE_BIT: u32 = 1 << 23;

gpa: Allocator,
io: std.Io,
inner: Catalog,
/// The session's folder; it outlives the catalog.
root: []const u8,
/// The runner environment of the session's codemode tool, set after start; git gets it
/// cleaned (run.zig). The tool owns it and outlives the catalog.
env: *const ?std.process.Environ.Map,
tools: []const Tool,
slots: [PENDING_MAX]Slot,

const Slot = struct {
    used: bool = false,
    memory: std.heap.ArenaAllocator,
    result: Result = .{ .text = "" },
};

const VTABLE: Catalog.VTable = .{ .list = list, .start = start, .wait = wait };

pub fn init(
    gpa: Allocator,
    io: std.Io,
    inner: Catalog,
    root: []const u8,
    env: *const ?std.process.Environ.Map,
) Allocator.Error!StateCatalog {
    const inner_tools = inner.list();
    const tools = try gpa.alloc(Tool, inner_tools.len + 1);
    @memcpy(tools[0..inner_tools.len], inner_tools);
    tools[inner_tools.len] = state_tool.TOOL;
    var out: StateCatalog = .{
        .gpa = gpa,
        .io = io,
        .inner = inner,
        .root = root,
        .env = env,
        .tools = tools,
        .slots = undefined,
    };
    for (&out.slots) |*slot| slot.* = .{ .memory = .init(gpa) };
    return out;
}

pub fn deinit(state_catalog: *StateCatalog) void {
    for (&state_catalog.slots) |*slot| slot.memory.deinit();
    state_catalog.gpa.free(state_catalog.tools);
    state_catalog.* = undefined;
}

pub fn catalog(state_catalog: *StateCatalog) Catalog {
    return .{ .context = state_catalog, .vtable = &VTABLE };
}

fn list(context: *anyopaque) []const Tool {
    const state_catalog: *StateCatalog = @ptrCast(@alignCast(context));
    return state_catalog.tools;
}

fn start(
    context: *anyopaque,
    name: []const u8,
    args_json: []const u8,
    options: catalog_module.StartOptions,
    stop: *const std.atomic.Value(bool),
) catalog_module.StartError!CallId {
    const state_catalog: *StateCatalog = @ptrCast(@alignCast(context));
    if (!std.mem.eql(u8, name, state_tool.NAME)) {
        const id = try state_catalog.inner.start_with(name, args_json, options, stop);
        assert(@backingInt(id) & STATE_BIT == 0);
        return id;
    }
    for (&state_catalog.slots, 0..) |*slot, index| {
        if (slot.used) continue;
        _ = slot.memory.reset(.retain_capacity);
        const parent: ?*const std.process.Environ.Map = if (state_catalog.env.*) |*env|
            env
        else
            null;
        slot.result = if (stop.load(.acquire))
            .{ .text = "interrupted", .failed = true }
        else
            try state_tool.call(
                slot.memory.allocator(),
                state_catalog.io,
                parent,
                state_catalog.root,
                args_json,
            );
        slot.used = true;
        return @fromBackingInt(STATE_BIT | @as(u32, @intCast(index)));
    }
    return error.OutOfMemory;
}

fn wait(context: *anyopaque, id: CallId, arena: Allocator) error{OutOfMemory}!Result {
    const state_catalog: *StateCatalog = @ptrCast(@alignCast(context));
    const raw: u32 = @backingInt(id);
    if (raw & STATE_BIT == 0) return state_catalog.inner.wait(id, arena);
    const index = raw & ~STATE_BIT;
    assert(index < PENDING_MAX);
    const slot = &state_catalog.slots[index];
    assert(slot.used);
    slot.used = false;
    return .{
        .text = try arena.dupe(u8, slot.result.text),
        .details_json = try arena.dupe(u8, slot.result.details_json),
        .failed = slot.result.failed,
    };
}

test {
    _ = state_tool;
}
