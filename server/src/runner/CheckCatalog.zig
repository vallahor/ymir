//! Adds the process-backed check tool to the session's codemode catalog.
const CheckCatalog = @This();
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const catalog_module = @import("../codemode/catalog.zig");
const Check = @import("../checks/Check.zig");
const Catalog = catalog_module.Catalog;
const Tool = catalog_module.Tool;
const Result = catalog_module.Result;
const CallId = catalog_module.CallId;
const NAME = Check.TOOL.name;
const TOOL = Check.TOOL;

const PENDING_MAX: u32 = 8;
pub const CHECK_BIT: u32 = 1 << 24;

gpa: Allocator,
inner: Catalog,
tool: *Check,
admission: *const Admission,
tools: []const Tool,
slots: [PENDING_MAX]Slot,

const Slot = struct {
    used: bool = false,
    memory: std.heap.ArenaAllocator,
    result: Result = .{ .text = "" },
};

const VTABLE: Catalog.VTable = .{ .list = list, .start = start, .wait = wait };

const Admission = @import("../harness/procs.zig").ChildAdmission;

pub fn init(
    gpa: Allocator,
    inner: Catalog,
    tool: *Check,
    admission: *const Admission,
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
        return id;
    }
    for (&check_catalog.slots, 0..) |*slot, index| {
        if (slot.used) continue;
        _ = slot.memory.reset(.retain_capacity);
        slot.result = if (stop.load(.acquire))
            .{ .text = "interrupted", .failed = true }
        else
            try check_catalog.tool.call(
                slot.memory.allocator(),
                args_json,
                options.structured,
                stop,
                check_catalog.admission,
            );
        slot.used = true;
        return @fromBackingInt(CHECK_BIT | @as(u32, @intCast(index)));
    }
    return error.OutOfMemory;
}

fn wait(context: *anyopaque, id: CallId, arena: Allocator) error{OutOfMemory}!Result {
    const check_catalog: *CheckCatalog = @ptrCast(@alignCast(context));
    const raw: u32 = @backingInt(id);
    if (raw & CHECK_BIT == 0) return check_catalog.inner.wait(id, arena);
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
