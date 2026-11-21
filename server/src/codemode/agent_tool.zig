//! The codemode tool as the agent sees it: one tool, `codemode{code}`, that runs a Lua script
//! over the tool catalog. Each nested call passes the agent's policy gate before it starts; a
//! script cannot ask the user, so a call the policy asks about is refused with the question.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const types = @import("../providers/types.zig");
const agent_tools = @import("../agent/tools.zig");
const seam = @import("../runner/agent.zig");
const codemode = @import("codemode.zig");
const catalog_module = @import("catalog.zig");

pub const NAME = "codemode";

pub const DESCRIPTION =
    \\Runs one Lua 5.4 script that composes the native tools. Native permissions and validation still apply; completed effects are not rolled back.
    \\Calls: tools.NAME{field=value} returns text. tools.NAME(args,{structured=true}) returns a table of the tool's fields plus text. expect="ok" (default) raises on a failure; expect="fail" or "any" returns it. A failure the script does not read (r.ok, r.exit and the other outcome fields) stops the run before the next call with an effect; reads still run.
    \\Output: text(v) and print(v) emit; return v ends with v. Syntax errors and unknown tools run no code.
;

pub const SCHEMA =
    \\{"type":"object","properties":{"code":{"type":"string","description":"Lua 5.4 code. Write regex, backslashes and multi-line text in long brackets: [=[usage\\.input]=]. If the text has ]=], use [==[ and ]==]."}},"required":["code"]}
;

/// The text of a call whose arguments are not `{code}`.
pub const ARGS_ERROR = "codemode takes one argument: code, the Lua source as a string";

pub const OUT_OF_MEMORY = "codemode ran out of memory; no more calls ran";

/// The codemode tool over `catalog`, gated by `gate`. Lives as long as the agent uses it.
pub const AgentTool = struct {
    gpa: Allocator,
    catalog: catalog_module.Catalog,
    gate: seam.Gate = .none,
    prerun: ?codemode.Prerun = null,

    const SCHEMAS = [_]types.ToolSchema{.{ .name = NAME, .description = DESCRIPTION, .schema = SCHEMA }};
    const VTABLE: agent_tools.Tools.VTable = .{ .schemas = schemas, .lane = lane, .run = run };

    pub fn tools(tool: *AgentTool) agent_tools.Tools {
        return .{ .context = tool, .vtable = &VTABLE };
    }

    fn schemas(_: *anyopaque) []const types.ToolSchema {
        return &SCHEMAS;
    }

    /// A script may write and run commands: it runs alone, in call order.
    fn lane(_: *anyopaque, _: []const u8) agent_tools.Lane {
        return .bash;
    }

    fn run(context: *anyopaque, arena: Allocator, call: agent_tools.Call, stop: *const std.atomic.Value(bool)) agent_tools.Result {
        const tool: *AgentTool = @ptrCast(@alignCast(context));
        if (!std.mem.eql(u8, call.name, NAME)) return .{ .text = "no such tool", .is_error = true };
        const args = std.json.parseFromSliceLeaky(struct { code: []const u8 }, arena, call.args_json, .{}) catch |e| switch (e) {
            error.OutOfMemory => return .{ .text = OUT_OF_MEMORY, .is_error = true },
            else => return .{ .text = ARGS_ERROR, .is_error = true },
        };
        const result = codemode.run(tool.gpa, arena, tool.catalog, args.code, .{
            .stop = stop,
            .prerun = tool.prerun,
            .gate = .{ .context = tool, .check = gate_check },
        }) catch return .{ .text = OUT_OF_MEMORY, .is_error = true };
        return .{ .text = result.text, .is_error = result.failed };
    }

    /// The agent's gate for one nested call: "" allows it.
    fn gate_check(context: *anyopaque, arena: Allocator, name: []const u8, args_json: []const u8) Allocator.Error![]const u8 {
        const tool: *AgentTool = @ptrCast(@alignCast(context));
        return switch (tool.gate.check(.{ .id = "", .name = name, .args = args_json })) {
            .allow => "",
            // The texts of a check live until the next check: copy them.
            .deny => |text| try arena.dupe(u8, text),
            .ask => |approval| try std.fmt.allocPrint(arena, "Blocked: the policy asks before {s} {s}, and a script cannot ask; make this call directly.", .{ name, approval.what }),
        };
    }
};

comptime {
    assert(std.mem.eql(u8, AgentTool.SCHEMAS[0].name, NAME));
}
