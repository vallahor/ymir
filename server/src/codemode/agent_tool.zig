//! The codemode tool as the agent sees it: one tool, `codemode{code}`, that runs a Lua script
//! over the tool catalog. Each nested call passes the agent's policy gate before it starts; a
//! script cannot ask the user, so a call the policy asks about is refused with the question.
//!
//! The codemode tool over `catalog`, gated by `gate`. Lives as long as the agent uses it;
//! `deinit` ends the streams whose call never ran.

const AgentTool = @This();

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const types = @import("../providers/types.zig");
const agent_tools = @import("../agent/tools.zig");
const seam = @import("../runner/agent.zig");
const codemode = @import("codemode.zig");
const helpers = @import("helpers.zig");
const catalog_module = @import("catalog.zig");
const Stream = @import("stream.zig");
const harness_catalog = @import("../harness/catalog.zig");
const checks_config = @import("checks_config.zig");
const trace_module = @import("trace.zig");
const cap = @import("../harness/cap.zig");
const secret_mask = @import("../agent/secret_mask.zig");
const resume_module = @import("resume.zig");
const explore_module = @import("../harness/explore.zig");
const harness_files = @import("../harness/files.zig");
const outcome_pieces = @import("../harness/outcome_pieces.zig");

gpa: Allocator,
io: std.Io,
catalog: catalog_module.Catalog,
gate: seam.Gate = .none,
prerun: ?codemode.Prerun = null,
/// What runs while the arguments stream (setting `codemode_stream`).
mode: Stream.Mode = .on,
/// Says whether a policy layer is set; null: none.
probe: ?Stream.Probe = null,
/// The coordination helpers of the run's caller; null: they raise "not available".
coordination: ?helpers.Coordination = null,
/// The test runners and the gate of checks.json; the strings outlive the tool.
checks: checks_config.Config = .{},
/// The folder where a gate runner step writes its log and exit file: the session's spill
/// folder, whose files go after SPILL_DAYS. "": a runner step has no log of its own.
/// The string outlives the tool.
log_dir: []const u8 = "",
/// The secret values masked in a spill file besides the shapes; null: the shapes only.
/// Must outlive the tool.
secrets: ?*secret_mask.Known = null,
/// The workspace a run's trace reads; null: the results have no trace.
workspace: ?trace_module.Workspace = null,
/// False: the working tree is not trusted, so its `.ymir/notes.json` gives no hint lines.
notes: bool = true,
/// A result said that its script rewrote existing files whole: once per session.
rewrite_noted: std.atomic.Value(bool) = .init(false),
/// The latest request (owned, at most REQUEST_BYTES_MAX) and whether its first search ran;
/// its finder outlives the tool.
explore: codemode.Explore = .{},
/// The calls whose arguments stream. The agent sends the deltas of one answer before it
/// runs the answer's calls, on one thread at a time: no lock.
streams: [STREAMS_MAX]Streaming = @splat(.{}),
/// Orders the streams: the oldest ends first when all are in use.
serial: u32 = 0,
/// Keeps the spill file names of one nanosecond apart.
spill_number: u64 = 0,
/// The session's kept run for a resume{} call (resume.zig). The agent runs one codemode
/// call at a time and folds between batches: no lock.
kept: resume_module.Slot = .{},
/// JSON values shared by all codemode calls in this session, including after a fold.
session_store: codemode.SessionStore = .{},
/// The outcome pieces on (`YMIR_OUTCOME`); without `resume` no run is kept.
outcome: outcome_pieces.Pieces = outcome_pieces.DEFAULT,

pub const NAME = "codemode";

pub const DESCRIPTION =
    \\Runs one Lua 5.4 script that composes the native tools. Native permissions and validation still apply; completed effects are not rolled back.
    \\Calls: tools.NAME{field=value} returns text. tools.NAME(args,{structured=true}) returns a table of the tool's fields plus text. expect="ok" (default) raises on a failure; expect="fail" or "any" returns it. A failure the script does not read (r.ok, r.exit and the other outcome fields) stops the run before the next call with an effect; reads still run.
    \\Output: text(v) and print(v) emit; return v ends with v. Syntax errors and unknown tools run no code.
;

pub const SCHEMA =
    "{\"type\":\"object\",\"properties\":{\"code\":{\"type\":\"string\"," ++
    "\"description\":\"Lua 5.4 code. Write regex, backslashes a" ++
    "nd multi-line text in long brackets: [=[usage\\\\.input]=" ++
    "]. If the text has ]=], use [==[ and ]==].\"}},\"required" ++
    "\":[\"code\"]}";

/// The text of a call whose arguments are not `{code}` (with an optional `language` of "lua").
pub const ARGS_ERROR = "codemode takes one argument: code, the Lua source as a string";

/// The script languages of a call: Lua only.
const Language = enum { lua };

pub const OUT_OF_MEMORY = "codemode ran out of memory; no more calls ran";

/// Calls whose arguments stream at once at most; past it the oldest stream ends.
pub const STREAMS_MAX: u32 = 8;
/// The longest call id a stream keeps.
const CALL_ID_MAX: u32 = 128;
/// The bytes of a request the explore block reads its names from.
const REQUEST_BYTES_MAX: usize = 16 << 10;
/// The most bytes of a call id in a spill file name.
const SPILL_NAME_MAX: u32 = 64;

const Streaming = struct {
    stream: ?*Stream = null,
    rewind: ?seam.RewindCatalog = null,
    id: [CALL_ID_MAX]u8 = undefined,
    id_len: u32 = 0,
    serial: u32 = 0,
};

const SCHEMAS = [_]types.ToolSchema{.{
    .name = NAME,
    .description = DESCRIPTION,
    .schema = SCHEMA,
}};
const VTABLE: agent_tools.Tools.VTable = .{
    .schemas = schemas,
    .lane = lane,
    .run = run,
    .stream = stream,
    .folded = folded,
    .request = request,
};

pub fn tools(tool: *AgentTool) agent_tools.Tools {
    return .{ .context = tool, .vtable = &VTABLE };
}

pub fn deinit(tool: *AgentTool) void {
    for (&tool.streams) |*slot| tool.end_stream(slot);
    tool.kept.deinit();
    tool.session_store.deinit(tool.gpa);
    tool.gpa.free(tool.explore.request);
}

/// The `<start_evidence>` section of a worker's start notice for the latest request (its
/// brief); `mapped`: the notice holds a <scout_map>. It takes the request's one block, so the
/// brief's first search gets no second one. "" when there is nothing to say, or when the
/// `handoff` piece is off: the brief's first search then gets the block.
pub fn start_evidence(
    tool: *AgentTool,
    arena: Allocator,
    mapped: bool,
    stop: *const std.atomic.Value(bool),
) Allocator.Error![]const u8 {
    if (!tool.explore.pieces.contains(.handoff)) return "";
    const folder = tool.root();
    var body: []const u8 = "";
    if (folder.len > 0 and tool.explore.request.len > 0 and !tool.explore.done.swap(
        true,
        .acq_rel,
    )) {
        const context: harness_files.Context = .{
            .io = tool.io,
            .root = folder,
            .finder = tool.explore.finder,
        };
        body = try explore_module.handoff_block(arena, &context, tool.explore.request, stop);
    }
    return explore_module.start_section(arena, body, mapped);
}

/// Selects the block from the brief, without putting the notice in the brief itself.
pub fn worker_evidence(
    tool: *AgentTool,
    arena: Allocator,
    brief: []const u8,
    mapped: bool,
    stop: *const std.atomic.Value(bool),
) Allocator.Error![]const u8 {
    tool.set_request(brief);
    return tool.start_evidence(arena, mapped, stop);
}

/// A worker's start notice: `prompt` (its brief and mail), its `scout_map` (the parent's
/// selection read in this checkout, "" for none) and, after one blank line, its
/// `<start_evidence>` section. The brief alone selects the block. The notice becomes the
/// latest request with its block shown: when the agent sends it, the brief's first search
/// gets no second block.
pub fn start_notice(
    tool: *AgentTool,
    arena: Allocator,
    prompt: []const u8,
    scout_map: []const u8,
    stop: *const std.atomic.Value(bool),
) Allocator.Error![]const u8 {
    tool.set_request(prompt);
    const section = try tool.start_evidence(arena, scout_map.len > 0, stop);
    const head = try std.mem.concat(arena, u8, &.{ prompt, scout_map });
    if (section.len == 0) {
        if (scout_map.len > 0) tool.set_request(head);
        return head;
    }
    const gap = if (head.len == 0 or std.mem.endsWith(u8, head, "\n\n")) "" else "\n\n";
    const notice = try std.mem.concat(arena, u8, &.{ head, gap, section });
    tool.set_request(notice);
    tool.explore.done.store(true, .release);
    return notice;
}

/// A new request: its first grep or scout gets the explore block. The same text again
/// (a start notice that `start_notice` made) keeps its state. No memory: no block.
fn request(context: *anyopaque, text: []const u8) void {
    const tool: *AgentTool = @ptrCast(@alignCast(context));
    const kept = text[0..@min(text.len, REQUEST_BYTES_MAX)];
    if (std.mem.eql(u8, kept, tool.explore.request)) return;
    tool.set_request(kept);
}

fn set_request(tool: *AgentTool, text: []const u8) void {
    tool.gpa.free(tool.explore.request);
    tool.explore.request = tool.gpa.dupe(u8, text[0..@min(text.len, REQUEST_BYTES_MAX)]) catch "";
    tool.explore.done.store(false, .release);
}

/// A fold dropped the calls of the history: the kept run goes with them.
fn folded(context: *anyopaque) void {
    const tool: *AgentTool = @ptrCast(@alignCast(context));
    tool.kept.drop(.fold);
}

fn end_stream(tool: *AgentTool, slot: *Streaming) void {
    if (slot.rewind) |*rewind| {
        if (slot.stream) |s| s.stop.store(true, .release);
        rewind.discard();
    }
    if (slot.stream) |s| s.destroy();
    if (slot.rewind) |*rewind| rewind.deinit(tool.gpa);
    slot.* = .{};
}

fn find_stream(tool: *AgentTool, id: []const u8) ?*Streaming {
    for (&tool.streams) |*slot| {
        if (slot.stream != null and std.mem.eql(u8, slot.id[0..slot.id_len], id)) return slot;
    }
    return null;
}

/// A delta of a codemode call's arguments: its statements or its reads start early
/// (stream.zig).
fn stream(context: *anyopaque, call: agent_tools.Call) void {
    const tool: *AgentTool = @ptrCast(@alignCast(context));
    if (tool.mode == .off) return;
    if (!std.mem.eql(u8, call.name, NAME) or call.id.len > CALL_ID_MAX) return;
    const slot = tool.find_stream(call.id) orelse tool.open_stream(call) orelse return;
    // No memory for the early reads: the call still runs whole at its end.
    slot.stream.?.feed(call.args_json) catch tool.end_stream(slot);
}

fn open_stream(tool: *AgentTool, call: agent_tools.Call) ?*Streaming {
    const id = call.id;
    var pick = &tool.streams[0];
    for (&tool.streams) |*slot| {
        if (slot.stream == null) {
            pick = slot;
            break;
        }
        if (slot.serial < pick.serial) pick = slot;
    }
    tool.end_stream(pick);
    const config: Stream.Config = .{
        .mode = tool.mode,
        .gate = .{ .context = tool, .check = gate_check },
        .prerun = tool.prerun,
        .probe = tool.probe,
        .coordination = tool.coordination,
        .checks = tool.checks,
        .log_dir = tool.log_dir,
        .files = tool.files(),
        .root = tool.root(),
        .notes = tool.notes,
        .rewrite_noted = &tool.rewrite_noted,
        .session_store = &tool.session_store,
        .explore = &tool.explore,
        .outcome = tool.outcome,
    };
    if (config.mode == .on and call.rewind != null) {
        pick.rewind = seam.RewindCatalog.init(tool.gpa, tool.io, tool.catalog) catch return null;
    }
    const catalog = if (pick.rewind) |*rewind| rewind.catalog() else tool.catalog;
    // No memory for the early reads: the call still runs whole at its end.
    pick.stream = Stream.create(tool.gpa, tool.io, catalog, config) catch |err| switch (err) {
        error.OutOfMemory => {
            tool.end_stream(pick);
            return null;
        },
    };
    @memcpy(pick.id[0..id.len], id);
    pick.id_len = @intCast(id.len);
    tool.serial += 1;
    pick.serial = tool.serial;
    return pick;
}

fn files(tool: *AgentTool) ?trace_module.Files {
    if (tool.workspace) |*workspace| return workspace.files();
    return null;
}

/// The workspace folder: its `.ymir/notes.json` gives the hint lines; "": none.
fn root(tool: *const AgentTool) []const u8 {
    if (tool.workspace) |workspace| return workspace.root;
    return "";
}

fn schemas(_: *anyopaque) []const types.ToolSchema {
    return &SCHEMAS;
}

/// A script may write and run commands: it runs alone, in call order. The agent gives
/// "codemode", a name outside the harness catalog, the bash lane without this call.
fn lane(_: *anyopaque, _: harness_catalog.Kind) agent_tools.Lane {
    return .bash;
}

fn run(
    context: *anyopaque,
    arena: Allocator,
    call: agent_tools.Call,
    stop: *const std.atomic.Value(bool),
) agent_tools.Result {
    const tool: *AgentTool = @ptrCast(@alignCast(context));
    if (!std.mem.eql(u8, call.name, NAME)) return .{ .text = "no such tool", .is_error = true };
    const Args = struct { code: []const u8, language: Language = .lua };
    const args = std.json.parseFromSliceLeaky(
        Args,
        arena,
        call.args_json,
        .{},
    ) catch |e| switch (e) {
        error.OutOfMemory => return .{ .text = OUT_OF_MEMORY, .is_error = true },
        else => return .{ .text = ARGS_ERROR, .is_error = true },
    };
    const streamed = tool.find_stream(call.id);
    defer if (streamed) |slot| tool.end_stream(slot);
    // A resume call never runs while it streams (stream.zig): it runs whole here.
    const resume_call = resume_module.is_resume(args.code);
    if (streamed) |slot| {
        const s = slot.stream.?;
        // `on` mode: the statements ran while the arguments streamed; take that run.
        if (s.config.mode == .on and !resume_call) {
            // A different final script must not admit the streamed script's owner calls.
            if (slot.rewind) |*rewind| {
                const same = s.decoder.state == .done and std.mem.eql(u8, s.code.items, args.code);
                rewind.admit(if (same) call.rewind else null, stop);
            }
            const done = s.finish(arena, args.code, stop) catch return .{
                .text = OUT_OF_MEMORY,
                .is_error = true,
            };
            if (done) |result| {
                // The streamed run was another codemode call: the kept run goes.
                tool.kept.drop(.call);
                // The calls ran before the call's item started: the observer sees them now,
                // in run order, with their output, so a client shows them under the call as
                // after a whole run.
                if (call.observer) |observer| {
                    const target = observer.context;
                    for (s.recorded_calls()) |recorded| {
                        const number = recorded.number;
                        observer.started(target, number, recorded.name, recorded.args_json);
                        if (!recorded.ended) continue;
                        const details = recorded.details_json;
                        observer.ended(target, number, recorded.text, details, recorded.failed);
                    }
                }
                const text = tool.capped(arena, call.id, result.text) catch return .{
                    .text = OUT_OF_MEMORY,
                    .is_error = true,
                };
                return .{
                    .text = text,
                    .is_error = result.failed,
                    .details = result.details_json,
                    .nested = result.nested,
                };
            }
        }
    }
    var rewind: seam.RewindCatalog = undefined;
    const catalog = if (call.rewind) |owner| joined: {
        rewind = seam.RewindCatalog.init(tool.gpa, tool.io, tool.catalog) catch return .{
            .text = OUT_OF_MEMORY,
            .is_error = true,
        };
        rewind.admit(owner, stop);
        break :joined rewind.catalog();
    } else tool.catalog;
    defer if (call.rewind != null) rewind.deinit(tool.gpa);
    const result = codemode.run(tool.gpa, arena, catalog, args.code, .{
        .stop = stop,
        .steered = call.steered,
        .observer = call.observer,
        .io = tool.io,
        .prerun = tool.prerun,
        .gate = .{ .context = tool, .check = gate_check },
        .coordination = tool.coordination,
        .checks = tool.checks,
        .log_dir = tool.log_dir,
        .prefetched = if (streamed) |slot| slot.stream.?.reads() else &.{},
        .files = tool.files(),
        .root = tool.root(),
        .notes = tool.notes,
        .rewrite_noted = &tool.rewrite_noted,
        .session_store = &tool.session_store,
        .store_allocator = tool.gpa,
        .kept = if (tool.outcome.contains(.@"resume")) &tool.kept else null,
        .explore = &tool.explore,
        .outcome = tool.outcome,
    }) catch return .{ .text = OUT_OF_MEMORY, .is_error = true };
    const text = tool.capped(arena, call.id, result.text) catch return .{
        .text = OUT_OF_MEMORY,
        .is_error = true,
    };
    return .{
        .text = text,
        .is_error = result.failed,
        .details = result.details_json,
        .nested = result.nested,
    };
}

/// The result text cut to the tool limit (cap.zig): a quarter from the head, the rest from
/// the end. The whole text, its secrets masked, goes to a spill file in `log_dir`, which the
/// cut line names; with no folder or a failed write the line names no file. The cut text
/// itself is masked with the other results, by the agent.
fn capped(
    tool: *AgentTool,
    arena: Allocator,
    id: []const u8,
    text: []const u8,
) Allocator.Error![]const u8 {
    if (!cap.over(.of_text(text), cap.CAP, cap.OUT_LINES)) return text;
    const path = try tool.write_spill(arena, id, text);
    return cap.cap_text(arena, text, path);
}

/// Writes `text` to `<log_dir>/<call id>-<hex>.txt`. The path, in `arena`; "" when there is
/// no folder or the write failed.
fn write_spill(
    tool: *AgentTool,
    arena: Allocator,
    id: []const u8,
    text: []const u8,
) Allocator.Error![]const u8 {
    if (tool.log_dir.len == 0) return "";
    var name: std.ArrayList(u8) = .empty;
    for (id) |byte| {
        if (name.items.len >= SPILL_NAME_MAX) break;
        const keep = std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-';
        try name.append(arena, if (keep) byte else '_');
    }
    if (name.items.len == 0) try name.appendSlice(arena, "call");
    tool.spill_number += 1;
    const now: u64 = @intCast(@max(0, std.Io.Timestamp.now(tool.io, .real).nanoseconds));
    const path = try arena.print(
        "{s}{c}{s}-{x}.txt",
        .{ tool.log_dir, std.fs.path.sep, name.items, now +% tool.spill_number },
    );
    std.Io.Dir.cwd().createDirPath(tool.io, tool.log_dir) catch return "";
    const masked = try secret_mask.replace(arena, text, tool.secrets);
    std.Io.Dir.cwd().writeFile(tool.io, .{ .sub_path = path, .data = masked.text }) catch return "";
    return path;
}

/// The agent's gate for one nested call: "" allows it.
fn gate_check(
    context: *anyopaque,
    arena: Allocator,
    name: []const u8,
    args_json: []const u8,
) Allocator.Error![]const u8 {
    const tool: *AgentTool = @ptrCast(@alignCast(context));
    return switch (tool.gate.check(.{ .id = "", .name = name, .args = args_json })) {
        .allow => "",
        // The texts of a check live until the next check: copy them.
        .deny => |text| try arena.dupe(u8, text),
        .ask => |approval| try arena.print(
            "Blocked: the policy asks before {s} {s}, and a script cannot ask; make this call " ++
                "directly.",
            .{ name, approval.what },
        ),
    };
}

comptime {
    assert(std.mem.eql(u8, AgentTool.SCHEMAS[0].name, NAME));
}
