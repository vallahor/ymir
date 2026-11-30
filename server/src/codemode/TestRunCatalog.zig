//! Adds the host tool test_run (test_run_tool.zig) to the session's codemode catalog. Each call
//! runs at start, as git_state's do, and its result waits in a slot.
const TestRunCatalog = @This();
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const catalog_module = @import("catalog.zig");
const test_run_tool = @import("test_run_tool.zig");
const AgentTool = @import("agent_tool.zig");
const Catalog = catalog_module.Catalog;
const Tool = catalog_module.Tool;
const Result = catalog_module.Result;
const CallId = catalog_module.CallId;

const PENDING_MAX: u32 = 8;
pub const TEST_RUN_BIT: u32 = 1 << 22;

gpa: Allocator,
inner: Catalog,
/// The session's codemode tool: its checks, spill folder and speculative tests{}. It outlives
/// the catalog.
codemode: *AgentTool,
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
    inner: Catalog,
    codemode: *AgentTool,
) Allocator.Error!TestRunCatalog {
    const inner_tools = inner.list();
    const tools = try gpa.alloc(Tool, inner_tools.len + 1);
    @memcpy(tools[0..inner_tools.len], inner_tools);
    tools[inner_tools.len] = test_run_tool.TOOL;
    var out: TestRunCatalog = .{
        .gpa = gpa,
        .inner = inner,
        .codemode = codemode,
        .tools = tools,
        .slots = undefined,
    };
    for (&out.slots) |*slot| slot.* = .{ .memory = .init(gpa) };
    return out;
}

pub fn deinit(test_run_catalog: *TestRunCatalog) void {
    for (&test_run_catalog.slots) |*slot| slot.memory.deinit();
    test_run_catalog.gpa.free(test_run_catalog.tools);
    test_run_catalog.* = undefined;
}

pub fn catalog(test_run_catalog: *TestRunCatalog) Catalog {
    return .{ .context = test_run_catalog, .vtable = &VTABLE };
}

fn list(context: *anyopaque) []const Tool {
    const test_run_catalog: *TestRunCatalog = @ptrCast(@alignCast(context));
    return test_run_catalog.tools;
}

fn start(
    context: *anyopaque,
    name: []const u8,
    args_json: []const u8,
    options: catalog_module.StartOptions,
    stop: *const std.atomic.Value(bool),
) catalog_module.StartError!CallId {
    const test_run_catalog: *TestRunCatalog = @ptrCast(@alignCast(context));
    if (!std.mem.eql(u8, name, test_run_tool.NAME)) {
        const id = try test_run_catalog.inner.start_with(name, args_json, options, stop);
        assert(@backingInt(id) & TEST_RUN_BIT == 0);
        return id;
    }
    for (&test_run_catalog.slots, 0..) |*slot, index| {
        if (slot.used) continue;
        _ = slot.memory.reset(.retain_capacity);
        const tool = test_run_catalog.codemode;
        slot.result = if (stop.load(.acquire))
            .{ .text = "interrupted", .failed = true }
        else
            try test_run_tool.call(slot.memory.allocator(), .{
                .io = tool.io,
                .checks = tool.checks,
                .log_dir = tool.log_dir,
                .spec = tool.spec_link(),
                .root = tool.root(),
                .inner = test_run_catalog.inner,
                .stop = stop,
                .coordination = tool.coordination,
                .reuse = if (options.bash_purpose == .test_runner and
                    options.parent_call_id.len > 0) tool.test_harness else null,
                .origin = .{ .call = options.parent_call_id, .line = options.line },
                .finder = tool.explore.finder,
            }, args_json);
        slot.used = true;
        return @fromBackingInt(TEST_RUN_BIT | @as(u32, @intCast(index)));
    }
    return error.OutOfMemory;
}

fn wait(context: *anyopaque, id: CallId, arena: Allocator) error{OutOfMemory}!Result {
    const test_run_catalog: *TestRunCatalog = @ptrCast(@alignCast(context));
    const raw: u32 = @backingInt(id);
    if (raw & TEST_RUN_BIT == 0) return test_run_catalog.inner.wait(id, arena);
    const index = raw & ~TEST_RUN_BIT;
    assert(index < PENDING_MAX);
    const slot = &test_run_catalog.slots[index];
    assert(slot.used);
    slot.used = false;
    return .{
        .text = try arena.dupe(u8, slot.result.text),
        .details_json = try arena.dupe(u8, slot.result.details_json),
        .failed = slot.result.failed,
    };
}

test {
    _ = test_run_tool;
    _ = @import("test_context.zig");
}
