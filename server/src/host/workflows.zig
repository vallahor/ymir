//! The `workflow/*` methods: the workflow files of a project and of the user, the start of a
//! workflow for a session, and what a person does to a workflow run.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const cleanup = @import("../workflow/cleanup.zig");
const codec = @import("../wire/codec.zig");
const contract_module = @import("../workflow/contract.zig");
const db_module = @import("../subagent/db.zig");
const graph = @import("../workflow/graph.zig");
const gui_ops = @import("gui_ops.zig");
const host = @import("host.zig");
const journal = @import("../workflow/journal.zig");
const library = @import("../workflow/library.zig");
const project_workflows = @import("../workflow/project_workflows.zig");
const protocol = @import("../wire/protocol.zig");
const run_module = @import("../subagent/run.zig");
const Scheduler = @import("../subagent/scheduler.zig");
const subagent_name = @import("../subagent/subagent_name.zig");
const subagents = @import("subagents.zig");
const workflow_context = @import("../subagent/workflow_context.zig");
const zon_workflow = @import("../workflow/zon_workflow.zig");

const Host = host.Host;
const Run = run_module.Run;

/// Why a request changes nothing: the kind and the text of its error reply.
const Refusal = struct {
    kind: host.ErrorKind = .conflict,
    text: []const u8,
};

const Failure = subagents.StartError || journal.Error || db_module.Error;

/// The parsed definitions of the runs that changed last, so that an update of a run does not parse
/// its source again. The key is the code of the run: a patch gives another key.
pub const Definitions = struct {
    slots: [SLOTS]Slot = @splat(.{}),
    /// The slot that the next new code replaces.
    next: u32 = 0,

    const SLOTS = 8;
    const Slot = struct {
        /// Null: the slot is free.
        memory: ?std.heap.ArenaAllocator = null,
        code_len: u32 = 0,
        code_hash: u64 = 0,
        definition: ?zon_workflow.Definition = null,
    };

    /// The definition of `code`; null: it has none. It is good until the next call.
    fn of(
        definitions: *Definitions,
        gpa: Allocator,
        code: []const u8,
    ) error{OutOfMemory}!?*const zon_workflow.Definition {
        const hash = std.hash.Wyhash.hash(0, code);
        const slot = for (&definitions.slots) |*slot| {
            if (slot.memory != null and slot.code_len == code.len and slot.code_hash == hash)
                break slot;
        } else new: {
            var memory: std.heap.ArenaAllocator = .init(gpa);
            errdefer memory.deinit();
            const definition = try zon_workflow.definition_of(memory.allocator(), code);
            const slot = &definitions.slots[definitions.next];
            definitions.next = (definitions.next + 1) % SLOTS;
            if (slot.memory) |*old| old.deinit();
            slot.* = .{
                .memory = memory,
                .code_len = @intCast(code.len),
                .code_hash = hash,
                .definition = definition,
            };
            break :new slot;
        };
        return if (slot.definition) |*definition| definition else null;
    }

    pub fn deinit(definitions: *Definitions) void {
        for (&definitions.slots) |*slot| if (slot.memory) |*memory| memory.deinit();
        definitions.* = undefined;
    }
};

/// Answers one `workflow/*` request.
pub fn serve(
    h: *Host,
    ref: host.Ref,
    id: []const u8,
    method: protocol.WorkflowMethod,
    raw: []const u8,
    known: ?u32,
) void {
    const done = switch (method) {
        .@"workflow/catalog" => serve_catalog(h, ref, id, raw, known),
        .@"workflow/get" => serve_get(h, ref, id, raw, known),
        .@"workflow/validate" => serve_validate(h, ref, id, raw, known),
        .@"workflow/save" => serve_save(h, ref, id, raw, known),
        .@"workflow/start" => serve_start(h, ref, id, raw),
        .@"workflow/control" => serve_control(h, ref, id, raw),
    };
    const refused = done catch |err| switch (err) {
        error.CleanupBusy => Refusal{ .text = Scheduler.CLEANUP_BUSY },
        else => {
            std.log.warn("workflows: {t} failed: {t}", .{ method, err });
            return host.reply_error(h, ref, id, .internal, "the workflow request failed");
        },
    };
    if (refused) |why| host.reply_error(h, ref, id, why.kind, why.text);
}

fn invalid(text: []const u8) Refusal {
    return .{ .kind = .invalid_params, .text = text };
}

/// The folders of a request; null: it names a project that the host does not have.
fn roots_of(h: *Host, project: ?[]const u8, known: ?u32) ?library.Roots {
    const root = gui_ops.resolve_project_root(h, project, known);
    if (project != null and root == null) return null;
    return .{ .project = root orelse "", .home = h.config.home };
}

const NO_PROJECT: Refusal = .{ .kind = .not_found, .text = "no such project" };

fn serve_catalog(
    h: *Host,
    ref: host.Ref,
    id: []const u8,
    raw: []const u8,
    known: ?u32,
) Failure!?Refusal {
    const arena = h.arena.allocator();
    const params = codec.decode(protocol.WorkflowCatalogParams, arena, raw, null) catch
        return invalid("expected project or root");
    const roots = roots_of(h, params.project, known) orelse return NO_PROJECT;
    gui_ops.reply_json(protocol.WorkflowCatalogResult, h, ref, id, .{
        .workflows = try library.catalog(arena, h.io, roots),
    });
    return null;
}

fn serve_get(
    h: *Host,
    ref: host.Ref,
    id: []const u8,
    raw: []const u8,
    known: ?u32,
) Failure!?Refusal {
    const arena = h.arena.allocator();
    const params = codec.decode(protocol.WorkflowGetParams, arena, raw, null) catch
        return invalid("expected name or run_id");
    if ((params.name.len == 0) == (params.run_id.len == 0))
        return invalid("give exactly one of name and run_id");
    if (params.run_id.len > 0) {
        const found = subagents.find_run(h, params.run_id) orelse return NO_RUN;
        const project = &h.subagents[found.project];
        const run = project.scheduler.actor.get(found.index);
        if (run.role != .workflow) return NOT_A_WORKFLOW;
        const definition = try project.definitions.of(h.gpa, run.workflow_code);
        const snapshot = try snapshot_with(arena, project, run, definition);
        var result: protocol.WorkflowGetResult = .{
            .name = snapshot.workflow_name,
            .snapshot = snapshot,
        };
        if (library.Place.of(run.workflow_path)) |place| {
            result.tier = place.tier;
            result.path = place.path;
        }
        if (definition) |found_definition| {
            result.source = found_definition.source;
            result.graph = try graph.graph_of(arena, &found_definition.spec);
        }
        gui_ops.reply_json(protocol.WorkflowGetResult, h, ref, id, result);
        return null;
    }
    const roots = roots_of(h, params.project, known) orelse return NO_PROJECT;
    switch (try library.read(arena, h.io, roots, params.name, params.tier)) {
        .ok => |*source| {
            const result = try get_result(arena, source);
            gui_ops.reply_json(protocol.WorkflowGetResult, h, ref, id, result);
        },
        .not_found => return NO_WORKFLOW,
        .refused => |why| return invalid(why),
    }
    return null;
}

fn get_result(
    arena: Allocator,
    source: *const library.Source,
) error{OutOfMemory}!protocol.WorkflowGetResult {
    var result: protocol.WorkflowGetResult = .{
        .name = source.name,
        .tier = source.tier,
        .format = source.format,
        .path = source.path,
        .source = source.text,
    };
    switch (source.checked) {
        .zon => |*zon| result.graph = try graph.graph_of(arena, &zon.spec),
        .lua => {},
        .faults => |faults| result.diagnostics = faults,
    }
    return result;
}

fn serve_validate(
    h: *Host,
    ref: host.Ref,
    id: []const u8,
    raw: []const u8,
    known: ?u32,
) Failure!?Refusal {
    const arena = h.arena.allocator();
    const params = codec.decode(protocol.WorkflowValidateParams, arena, raw, null) catch
        return invalid("expected source");
    const roots = roots_of(h, params.project, known) orelse return NO_PROJECT;
    const checked = try library.check(arena, h.io, roots, params.tier, .zon, params.source);
    gui_ops.reply_json(protocol.WorkflowValidateResult, h, ref, id, switch (checked) {
        .zon => |*zon| .{ .ok = true, .graph = try graph.graph_of(arena, &zon.spec) },
        .lua => unreachable,
        .faults => |faults| .{ .ok = false, .diagnostics = faults },
    });
    return null;
}

fn serve_save(
    h: *Host,
    ref: host.Ref,
    id: []const u8,
    raw: []const u8,
    known: ?u32,
) Failure!?Refusal {
    const arena = h.arena.allocator();
    const params = codec.decode(protocol.WorkflowSaveParams, arena, raw, null) catch
        return invalid("expected name, tier and source");
    const roots = roots_of(h, params.project, known) orelse return NO_PROJECT;
    const saved = try library.save(arena, h.io, roots, params.name, params.tier, params.source);
    gui_ops.reply_json(protocol.WorkflowSaveResult, h, ref, id, switch (saved) {
        .ok => |path| .{ .saved = true, .path = path },
        .faults => |faults| .{ .saved = false, .diagnostics = faults },
        .refused => |why| return invalid(why),
    });
    return null;
}

const NO_WORKFLOW: Refusal = .{ .kind = .not_found, .text = "no such workflow" };
const NO_RUN: Refusal = .{ .kind = .not_found, .text = "no such workflow run" };
const NOT_A_WORKFLOW = invalid("run_id: the run is not a workflow");

fn serve_start(h: *Host, ref: host.Ref, id: []const u8, raw: []const u8) Failure!?Refusal {
    const arena = h.arena.allocator();
    const params = codec.decode(protocol.WorkflowStartParams, arena, raw, null) catch
        return invalid("expected session, and name or source");
    if ((params.name.len == 0) == (params.source.len == 0))
        return invalid("give exactly one of name and source");
    const index = subagents.project_of_session(h, params.session) orelse
        return .{ .kind = .not_found, .text = "no such session" };
    const root = h.projects.items[index].root;
    const roots: library.Roots = .{ .project = root, .home = h.config.home };

    const tier = params.tier orelse .project;
    const source: library.Source = if (params.source.len > 0) inline_source: {
        const checked = try library.check(arena, h.io, roots, tier, .zon, params.source);
        break :inline_source .{
            .name = if (checked == .zon) checked.zon.spec.name orelse "" else "",
            .tier = tier,
            .path = "",
            .text = params.source,
            .checked = checked,
        };
    } else switch (try library.read(arena, h.io, roots, params.name, params.tier)) {
        .ok => |source| source,
        .not_found => return NO_WORKFLOW,
        .refused => |why| return invalid(why),
    };
    const code = switch (source.checked) {
        .zon => |zon| zon.code,
        .lua => |code| code,
        .faults => |faults| return invalid(try library.faults_text(arena, faults)),
    };
    if (!subagents.open(h, index, .create)) return error.NoSubagents;
    const project = &h.subagents[index];
    const scheduler = &project.scheduler;

    const args = switch (try admit_args(arena, project.db, &params, &source)) {
        .ok => |args| args,
        .refused => |why| return invalid(why),
    };
    const context = switch (try context_of(arena, h.io, root, params.context)) {
        .ok => |context| context,
        .refused => |why| return invalid(why),
    };
    const task = task_of(args);
    const args_json: []const u8 = if (args == .null)
        ""
    else
        try std.json.Stringify.valueAlloc(arena, args, .{});
    var id_buffer: [19]u8 = undefined;
    const run: Run = .{
        .role = .workflow,
        .worktree = false,
        .id = subagents.new_run_id(h, &id_buffer),
        .name = try subagent_name.resolve_workflow(arena, "", source.name, task),
        .parent = try arena.print("sup:{s}", .{params.session}),
        .cwd = root,
        .task = if (task.len > 0) task else "workflow",
        .workflow_code = code,
        .workflow_path = if (source.path.len > 0) try source.run_path(arena) else "",
        .workflow_name = source.name,
        .workflow_args = args_json,
        .workflow_context = context,
    };
    try journal.ensure(project.db);
    // A workflow that fails its dry run starts nothing and creates no run.
    if (try scheduler.dry_run_workflow(arena, run.id, code, args_json, run.exec_mode)) |why|
        return .{ .text = try arena.print("the dry run failed: {s}", .{why}) };
    const commit = try scheduler.resolve_workflow_revision(arena, run.cwd);
    // The scheduler takes the run, on an error too.
    _ = scheduler.start_workflow(arena, try run.clone(h.gpa), .{
        .enqueued_commit = commit,
    }) catch |err| switch (err) {
        error.LimitRefused => return .{ .text = try arena.dupe(u8, scheduler.refused()) },
        else => |failure| return failure,
    };
    subagents.start_pending(h);
    gui_ops.reply_json(protocol.WorkflowStartResult, h, ref, id, .{ .run_id = run.id });
    return null;
}

/// The args of the run after the checks of the contract of a `.zon` workflow.
fn admit_args(
    arena: Allocator,
    db: db_module.Db,
    params: *const protocol.WorkflowStartParams,
    source: *const library.Source,
) (db_module.Error || error{OutOfMemory})!contract_module.Admission {
    const args: ?std.json.Value = if (params.args) |given|
        std.json.parseFromSliceLeaky(std.json.Value, arena, given.json, .{}) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .refused = "args: not valid JSON" },
            }
    else
        null;
    if (args) |value| if (value != .object) return .{ .refused = "args: expected an object" };
    const choice: contract_module.Choice = .{
        .model = if (params.model.len > 0) .{ .string = params.model } else null,
        .effort = if (params.effort) |effort| .{ .string = @tagName(effort) } else null,
    };
    if (source.format == .lua) {
        if (!choice.is_empty()) return .{ .refused = contract_module.LUA_CHOICE_REFUSAL };
        return .{ .ok = args orelse .null };
    }
    const name = if (source.name.len > 0) source.name else "workflow";
    var contract = (try contract_module.Contract.parse(arena, name, source.text)) orelse
        return .{ .refused = "the source is not a valid workflow" };
    contract.path = source.path;
    const stored = try db_module.workflow_models_get(db, arena);
    const available: contract_module.Available = .{
        .models = try contract_module.stored_models(arena, stored),
    };
    return contract.admit(arena, .caller, args, choice, available);
}

fn task_of(args: std.json.Value) []const u8 {
    if (args != .object) return "";
    const task = args.object.get("task") orelse return "";
    return if (task == .string) task.string else "";
}

const Context = union(enum) { ok: []const u8, refused: []const u8 };

/// The stored context of the refs: a `path` is read now, and only from inside the project.
fn context_of(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    refs: []const protocol.WorkflowContextRef,
) error{OutOfMemory}!Context {
    if (refs.len == 0) return .{ .ok = "" };
    if (refs.len > workflow_context.ITEMS_MAX) return .{ .refused = try arena.print(
        "context: at most {d} items",
        .{workflow_context.ITEMS_MAX},
    ) };
    const items = try arena.alloc(workflow_context.Item, refs.len);
    var bytes: usize = 0;
    for (items, refs, 0..) |*item, ref, index| {
        if (ref.key.len == 0 or ref.key.len > workflow_context.KEY_BYTES_MAX)
            return .{ .refused = try arena.print(
                "context: a key has 1 to {d} bytes",
                .{workflow_context.KEY_BYTES_MAX},
            ) };
        for (refs[0..index]) |before| if (std.mem.eql(u8, before.key, ref.key))
            return .{ .refused = try arena.print("context: \"{s}\" is given twice", .{ref.key}) };
        if ((ref.path.len > 0) == (ref.value != null)) return .{ .refused = try arena.print(
            "context \"{s}\": give exactly one of path and value",
            .{ref.key},
        ) };
        const value = if (ref.value) |given|
            given.json
        else
            read_file(arena, io, root, ref.path) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.OutsideRoot => return .{ .refused = try arena.print(
                    "context \"{s}\": the path is outside the project",
                    .{ref.key},
                ) },
                error.NotText => return .{ .refused = try arena.print(
                    "context \"{s}\": the file is not UTF-8 text",
                    .{ref.key},
                ) },
                else => |failure| return .{ .refused = try arena.print(
                    "context \"{s}\": cannot read the file: {t}",
                    .{ ref.key, failure },
                ) },
            };
        bytes += value.len;
        if (bytes > workflow_context.DATA_BYTES_MAX) return .{ .refused = try arena.print(
            "context: more than {d} bytes",
            .{workflow_context.DATA_BYTES_MAX},
        ) };
        item.* = .{ .key = ref.key, .value = value };
    }
    return .{ .ok = try workflow_context.encode(arena, items) };
}

/// The text of a project file as a JSON string.
fn read_file(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    path: []const u8,
) (std.Io.Dir.RealPathFileAllocError || std.Io.Dir.ReadFileAllocError ||
    error{ OutsideRoot, NotText })![]const u8 {
    const cwd = std.Io.Dir.cwd();
    const real_root = try cwd.realPathFileAlloc(io, root, arena);
    const joined = try std.fs.path.resolve(arena, &.{ real_root, path });
    if (!project_workflows.is_strictly_inside(joined, real_root)) return error.OutsideRoot;
    const real = try cwd.realPathFileAlloc(io, joined, arena);
    if (!project_workflows.is_strictly_inside(real, real_root)) return error.OutsideRoot;
    const limit: std.Io.Limit = .limited(workflow_context.DATA_BYTES_MAX);
    const text = try cwd.readFileAlloc(io, real, arena, limit);
    if (!std.unicode.utf8ValidateSlice(text)) return error.NotText;
    return std.json.Stringify.valueAlloc(arena, text, .{});
}

fn serve_control(h: *Host, ref: host.Ref, id: []const u8, raw: []const u8) Failure!?Refusal {
    const arena = h.arena.allocator();
    const params = codec.decode(protocol.WorkflowControlParams, arena, raw, null) catch
        return invalid("expected run_id and action");
    if ((params.code.len > 0) != (params.action == .patch))
        return invalid("code: patch needs it, and no other action takes it");
    const found = switch (params.action) {
        .@"resume", .patch => subagents.find_run_for_resume(h, params.run_id),
        .cleanup => subagents.find_run_for_cleanup(h, params.run_id),
        .pause, .cancel, .approve_gate, .reject_gate => subagents.find_run(h, params.run_id),
    } orelse return NO_RUN;
    const project = &h.subagents[found.project];
    const scheduler = &project.scheduler;
    if (scheduler.actor.get(found.index).role != .workflow) return NOT_A_WORKFLOW;
    var held = false;
    const refused: ?Refusal = switch (params.action) {
        .pause => paused: {
            const why = try subagents.act(project, found.index, .pause);
            held = scheduler.actor.get(found.index).state == .running;
            break :paused if (why) |text| .{ .text = text } else null;
        },
        .@"resume" => resumed: {
            const why = try subagents.act(project, found.index, .@"resume");
            held = scheduler.resume_waits(found.index);
            break :resumed if (why) |text| .{ .text = text } else null;
        },
        .cancel => if (try subagents.act(project, found.index, .cancel)) |text|
            .{ .text = text }
        else
            null,
        .patch => try patch(h, project, found.index, &params, &held),
        .cleanup => try clean(h, project, found.index),
        .approve_gate => try answer_gate(h, project, found.index, .approve, params.note),
        .reject_gate => try answer_gate(h, project, found.index, .reject, params.note),
    };
    subagents.start_pending(h);
    if (refused) |why| return why;
    gui_ops.reply_json(protocol.WorkflowControlResult, h, ref, id, .{
        .run_id = params.run_id,
        .action = params.action,
        .held = held,
    });
    return null;
}

fn patch(
    h: *Host,
    project: *subagents.Project,
    index: u32,
    params: *const protocol.WorkflowControlParams,
    held: *bool,
) Failure!?Refusal {
    const arena = h.arena.allocator();
    const run = project.scheduler.actor.get(index);
    const roots: library.Roots = .{
        .project = try arena.dupe(u8, run.cwd),
        .home = h.config.home,
    };
    const code = switch (try library.check(
        arena,
        h.io,
        roots,
        .project,
        params.format,
        params.code,
    )) {
        .zon => |zon| zon.code,
        .lua => |code| code,
        .faults => |faults| return invalid(try library.faults_text(arena, faults)),
    };
    switch (try project.scheduler.patch_workflow(arena, index, code)) {
        .resumed => {},
        .held => held.* = true,
        .refused => |why| return .{ .text = why },
        .save_failed => |err| return err,
        .resume_failed => |err| return err,
    }
    return null;
}

/// Removes the merged or abandoned worktrees of the stage runs of an ended workflow. A tree with
/// work that nothing else has stays, and the reply says why.
fn clean(h: *Host, project: *subagents.Project, index: u32) Failure!?Refusal {
    const arena = h.arena.allocator();
    const run = project.scheduler.actor.get(index);
    if (run.state.live()) return .{ .text = "the workflow is live: cancel it first" };
    const owner = try arena.dupe(u8, run.id);
    const context: cleanup.Context = .{
        .scheduler = &project.scheduler,
        .owner = owner,
        .project_root = h.projects.items[project.index].root,
    };
    var kept: std.ArrayList(u8) = .empty;
    for (try db_module.run_load_children(project.db, arena, owner)) |child| {
        if (child.wt_path.len == 0 and child.wt_branch.len == 0) continue;
        const input = try std.json.Stringify.valueAlloc(arena, .{ .run = child.id }, .{});
        const outcome = cleanup.run_cleanup(context, arena, input) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => journal.Outcome{ .failed = .{ .cause = .refused, .result = "" } },
        };
        if (outcome == .done) continue;
        const why = try cleanup_reason(arena, outcome);
        if (kept.items.len > 0) try kept.append(arena, '\n');
        try kept.print(arena, "{s}: {s}", .{ child.id, why });
    }
    return if (kept.items.len > 0) .{ .text = kept.items } else null;
}

fn cleanup_reason(arena: Allocator, outcome: journal.Outcome) error{OutOfMemory}![]const u8 {
    const unknown = "cleanup failed";
    if (outcome != .failed) return unknown;
    const Reply = struct { reason: []const u8 = unknown };
    const reply = std.json.parseFromSliceLeaky(Reply, arena, outcome.failed.result, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return unknown,
    };
    return reply.reason;
}

/// Sends the answer of a person to the open question of run `index`, then wakes the run.
fn answer_gate(
    h: *Host,
    project: *subagents.Project,
    index: u32,
    answer: graph.GateAnswer,
    note: []const u8,
) Failure!?Refusal {
    const arena = h.arena.allocator();
    const run = project.scheduler.actor.get(index);
    if (!run.state.live()) return .{ .text = "the workflow ended" };
    const steps = try journal_of(arena, project, run.id);
    const gate = (try graph.open_gate(arena, steps)) orelse
        return .{ .text = "no gate waits for an answer" };
    if (try db_module.answer_of(project.db, gate.call_id) != null)
        return .{ .text = "the gate has an answer" };
    const definition = try project.definitions.of(h.gpa, run.workflow_code);
    const asked: ?zon_workflow.StageSpec = if (definition) |found|
        try graph.gate_stage(arena, &found.spec, steps, &gate)
    else
        null;
    const text = if (asked) |*stage| known: {
        const accepted = graph.gate_answer(.approve, stage);
        if (note.len > 0 and graph.approves(stage, note) != (answer == .approve))
            return invalid(switch (answer) {
                .approve => try arena.print(
                    "note: this gate accepts only \"{s}\"",
                    .{accepted},
                ),
                .reject => try arena.print("note: \"{s}\" approves this gate", .{note}),
            });
        break :known if (note.len > 0) note else graph.gate_answer(answer, stage);
    } else note;
    // Which answer approves is not known, or it is the empty text, which no reply can have.
    if (text.len == 0) return invalid(
        "note: give the answer as the note; the workflow does not tell which answer this is",
    );
    _ = try db_module.mail_send(project.db, .{
        .event_kind = .reply,
        .sender = run.parent,
        .recipient = run.id,
        .text = text,
        .reply_to = gate.call_id,
    }, project.scheduler.clock.wall_ms());
    // The owner of the run does not get the question any more.
    try db_module.mail_mark(project.db, gate.call_id);
    subagents.serve(project);
    return null;
}

/// The steps of a run. The first read of an open project makes the tables.
fn journal_of(
    arena: Allocator,
    project: *subagents.Project,
    run_id: []const u8,
) Failure![]journal.Step {
    if (!project.journal_ready) {
        try journal.ensure(project.db);
        project.journal_ready = true;
    }
    return journal.journal_read(project.db, arena, run_id);
}

/// The live graph of a workflow run; its texts live in `arena` or in `run`.
pub fn snapshot_of(
    arena: Allocator,
    project: *subagents.Project,
    run: *const Run,
) Failure!protocol.WorkflowGraphSnapshot {
    const definition = try project.definitions.of(project.h.gpa, run.workflow_code);
    return snapshot_with(arena, project, run, definition);
}

fn snapshot_with(
    arena: Allocator,
    project: *subagents.Project,
    run: *const Run,
    definition: ?*const zon_workflow.Definition,
) Failure!protocol.WorkflowGraphSnapshot {
    assert(run.role == .workflow);
    const steps = try journal_of(arena, project, run.id);
    const usage: run_module.Usage = if (project.scheduler.actor.find(run.id)) |index|
        project.scheduler.actor.subtree_usage(index)
    else
        .{ .cost = run.cost, .cost_estimate = run.cost_estimate };
    // The estimate has every priced call; the reported cost has only what the providers told.
    const cost = @max(usage.cost, usage.cost_estimate orelse 0);
    var snapshot = try graph.snapshot(
        arena,
        if (definition) |found| &found.spec else null,
        run,
        steps,
        cost,
        project.scheduler.clock.wall_ms(),
    );
    if (snapshot.workflow_name.len == 0) snapshot.workflow_name = run.name;
    return snapshot;
}

test "workflow definitions: the same code is parsed once, and old code gives its slot back" {
    const testing = std.testing;
    var definitions: Definitions = .{};
    defer definitions.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var codes: [Definitions.SLOTS + 1][]const u8 = undefined;
    for (&codes, 0..) |*code, i| {
        const source = try arena.print(
            ".{{ .stages = .{{.{{ .id = \"s{d}\", .kind = .gate, .question = \"?\" }}}} }}",
            .{i},
        );
        code.* = (try zon_workflow.parse_and_compile(arena, source, "ask.zon")).ok;
    }
    const first = (try definitions.of(testing.allocator, codes[0])) orelse
        return error.NoDefinition;
    try testing.expectEqual(first, try definitions.of(testing.allocator, codes[0]));
    for (codes, 0..) |code, i| {
        const found = (try definitions.of(testing.allocator, code)) orelse
            return error.NoDefinition;
        try testing.expectEqualStrings(
            try arena.print("s{d}", .{i}),
            found.spec.stages[0].id,
        );
    }
    const again = (try definitions.of(testing.allocator, codes[0])) orelse
        return error.NoDefinition;
    try testing.expectEqualStrings("s0", again.spec.stages[0].id);
    try testing.expectEqual(null, try definitions.of(testing.allocator, "return 1"));
}
