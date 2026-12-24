//! The contract of one workflow: what a caller must know to start it, and the admission of a call.
//!
//! `render` is the one text for the chip directive, `workflow.catalog{match=...}` with one hit and
//! the refusals of `admit`, so that no caller has to read the workflow source. `admit` runs before
//! an agent starts: it refuses arguments that the workflow does not declare and missing required
//! inputs, and it resolves the caller's `model`, `effort` and `models`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const agent_module = @import("../runner/agent.zig");
const bundled = @import("bundled.zig");
const project_workflows = @import("project_workflows.zig");
const provider_types = @import("../providers/types.zig");
const requests = @import("../subagent/requests.zig");
const run_module = @import("../subagent/run.zig");
const zon_workflow = @import("zon_workflow.zig");

/// Models that a refusal lists; the rest is a count.
const CANDIDATES_MAX: usize = 12;
/// Words in a model name.
const WORDS_MAX: usize = 32;
/// Nested bundled workflows that `effect` follows (the depth cap of the runtime).
const NEST_DEPTH_MAX: u32 = 8;

/// The caller's choice of the agents: each .zon workflow accepts it, also as a key of `args`.
const ChoiceKey = zon_workflow.ChoiceKey;
/// Why a call of a Lua workflow gets no choice.
pub const LUA_CHOICE_REFUSAL = "model, effort and models are for .zon workflows; a Lua workflow " ++
    "gets them in args when it reads them";
/// Keys that the compiled script reads in each workflow: the run label and the backlog query.
const RuntimeKey = enum { query, query_skip, name, title, label };
/// Set on the default args of a nested stage, which can hold more than the nested workflow
/// declares. Only a call of a running workflow may use it.
pub const INHERITED_KEY = "_inherited";

/// Who makes the call that `admit` checks. A `strategy` call forwards all fields of subagent{}, so
/// its args can hold more than the workflow declares; they stay in the args.
pub const Origin = enum { caller, nested, strategy };

/// What a workflow does to files.
pub const Effect = enum {
    read_only,
    own_worktree,
    nested,
    script,
    checkout,

    fn text(effect: Effect) []const u8 {
        return switch (effect) {
            .read_only => "read only",
            .own_worktree => "changes files in its own worktree",
            .nested => "changes files if a workflow that it starts does",
            .script => "a script stage can change files in your checkout",
            .checkout => "changes files in your checkout",
        };
    }

    fn worst(a: Effect, b: Effect) Effect {
        return if (@backingInt(a) > @backingInt(b)) a else b;
    }
};

/// The values of `workflow.start{model=, effort=, models=}`; null: not given.
pub const Choice = struct {
    model: ?Value = null,
    effort: ?Value = null,
    models: ?Value = null,

    pub fn from(call: std.json.ObjectMap) Choice {
        return .{
            .model = call.get("model"),
            .effort = call.get("effort"),
            .models = call.get("models"),
        };
    }

    pub fn is_empty(choice: Choice) bool {
        return choice.model == null and choice.effort == null and choice.models == null;
    }
};

/// What `admit` selects a short model name from.
pub const Available = struct {
    models: []const agent_module.Model = &.{},
    /// The model of the calling session (`provider/id`); "" when not known.
    current: []const u8 = "",
};

pub const Admission = union(enum) {
    /// The args for the run: `model` and `models` hold full ids.
    ok: Value,
    refused: []const u8,
};

pub const Contract = struct {
    name: []const u8,
    /// The `path` of the call that gave the source; "" for a workflow that starts by name.
    path: []const u8 = "",
    spec: zon_workflow.WorkflowSpec,
    /// The source uses `task` and does not declare it.
    implicit_task: bool,

    /// Reads a `.zon` source that the loader accepted; null when it does not parse.
    pub fn parse(
        arena: Allocator,
        name: []const u8,
        source: []const u8,
    ) error{OutOfMemory}!?Contract {
        const spec = switch (try zon_workflow.parse_spec(arena, arena, source, name)) {
            .ok => |spec| spec,
            .invalid => return null,
        };
        const uses_task = for ([_][]const u8{ "{task}", "args.task", "ctx.task" }) |use| {
            if (std.mem.find(u8, source, use) != null) break true;
        } else for (spec.stages) |stage| {
            if (stage.workflow != null and stage.args == null) break true;
            for (stage.branches) |branch| {
                if (branch.workflow != null and branch.args == null) break;
            } else continue;
            break true;
        } else false;
        return .{
            .name = name,
            .spec = spec,
            .implicit_task = uses_task and !declared(spec, "task"),
        };
    }

    /// The text that is sufficient to start the workflow.
    pub fn render(contract: Contract, arena: Allocator) error{OutOfMemory}![]const u8 {
        var out: std.Io.Writer.Allocating = .init(arena);
        contract.write(arena, &out.writer) catch return error.OutOfMemory;
        return out.written();
    }

    fn write(contract: Contract, arena: Allocator, w: *std.Io.Writer) !void {
        const spec = contract.spec;
        try w.print("workflow {s}: {s}\ninputs:\n", .{ contract.name, one_line(spec.description) });
        for ([_]bool{ true, false }) |required| {
            for (spec.inputs) |input| {
                if (input.required != required) continue;
                try w.print("- {s} ({s}): {s}\n", .{
                    input.name,
                    if (required) "required" else "optional",
                    one_line(input.description),
                });
            }
        }
        if (contract.implicit_task) {
            try w.writeAll("- task (optional): the text for its stages\n");
        } else if (spec.inputs.len == 0) try w.writeAll("- none\n");
        // One rule for each workflow: a caller that has to ask searches for it.
        try w.writeAll("model and effort (optional): next to args, model=\"opus 5.6\" " ++
            "(short name or full id), effort=\"low|medium|high|xhigh\"");
        const stages = try contract.model_stages(arena);
        if (stages.len > 1) {
            try w.writeAll("; for one stage models={<stage>=\"...\"}: ");
            for (stages, 0..) |stage, i| {
                if (i > 0) try w.writeAll(", ");
                try w.writeAll(stage);
            }
        }
        try w.writeByte('\n');
        try w.print("files: {s}\ncall: ", .{effect_of(arena, spec, 0).text()});
        try contract.write_call(w);
    }

    /// One call that starts with no error; the caller replaces the `...` texts.
    fn write_call(contract: Contract, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const by_path = contract.path.len > 0;
        try w.print("workflow.start{{{s}=\"{s}\", args={{", .{
            if (by_path) "path" else "name",
            if (by_path) contract.path else contract.name,
        });
        var count: usize = 0;
        for (contract.spec.inputs) |input| {
            if (!input.required and !std.mem.eql(u8, input.name, "task")) continue;
            if (count > 0) try w.writeAll(", ");
            count += 1;
            try w.print("{s}={s}", .{ input.name, input.example orelse "\"...\"" });
        }
        if (contract.implicit_task) {
            if (count > 0) try w.writeAll(", ");
            try w.writeAll("task=\"...\"");
        }
        try w.writeAll("}}");
    }

    /// Ids for `models`: the stages, loops and parallel branches that run an agent or a workflow.
    fn model_stages(contract: Contract, arena: Allocator) error{OutOfMemory}![]const []const u8 {
        var ids: std.ArrayList([]const u8) = .empty;
        for (contract.spec.stages) |stage| switch (stage.kind) {
            .agent, .workflow => try ids.append(arena, stage.id),
            .loop => if (stage.role != null or stage.workflow != null) {
                try ids.append(arena, stage.id);
            },
            .parallel => for (stage.branches) |branch| try ids.append(arena, branch.id),
            .check, .gate, .script => {},
        };
        return ids.items;
    }

    /// Checks the args of a call and resolves the caller's models against `available`.
    pub fn admit(
        contract: Contract,
        arena: Allocator,
        origin: Origin,
        args: ?Value,
        choice: Choice,
        available: Available,
    ) error{OutOfMemory}!Admission {
        const given: std.json.ObjectMap = if (args) |value| switch (value) {
            .object => |object| object,
            .null => .empty,
            // An empty Lua table is an empty JSON list.
            .array => |list| if (list.items.len == 0) .empty else return contract.refuse(
                arena,
                "args must be a table with named inputs",
            ),
            else => return contract.refuse(arena, "args must be a table with named inputs"),
        } else .empty;
        const inherited = origin == .nested and given.contains(INHERITED_KEY);
        var merged = choice;
        var out: std.json.ObjectMap = .empty;
        for (given.keys(), given.values()) |key, value| {
            if (declared(contract.spec, key) or
                (contract.implicit_task and std.mem.eql(u8, key, "task")) or
                std.meta.stringToEnum(RuntimeKey, key) != null or
                (origin == .strategy and std.meta.stringToEnum(ChoiceKey, key) == null))
            {
                try out.put(arena, key, value);
            }
            if (std.meta.stringToEnum(ChoiceKey, key)) |chosen| switch (chosen) {
                .model => if (merged.model == null) {
                    merged.model = value;
                },
                .effort => if (merged.effort == null) {
                    merged.effort = value;
                },
                .models => if (merged.models == null) {
                    merged.models = value;
                },
            } else if (!inherited and !out.contains(key)) {
                return contract.refuse(arena, try contract.undeclared(arena, key));
            }
        }
        for (contract.spec.inputs) |input| {
            if (!input.required or input.default != null) continue;
            const value: Value = out.get(input.name) orelse .null;
            if (value == .null or (value == .string and value.string.len == 0)) {
                return contract.refuse(
                    arena,
                    try arena.print("missing required input \"{s}\"", .{input.name}),
                );
            }
        }
        if (try contract.put_choice(arena, &out, merged, available)) |why| {
            return .{ .refused = try arena.print("{s}; nothing started", .{why}) };
        }
        return .{ .ok = .{ .object = out } };
    }

    /// Writes the resolved choice to `out`; returns the reason of a refusal.
    fn put_choice(
        contract: Contract,
        arena: Allocator,
        out: *std.json.ObjectMap,
        choice: Choice,
        available: Available,
    ) error{OutOfMemory}!?[]const u8 {
        if (choice.model) |value| switch (try resolve_model(arena, value, available)) {
            .id => |id| try out.put(arena, "model", .{ .string = id }),
            .refused => |why| return why,
        };
        if (choice.effort) |value| {
            const effort = if (value == .string)
                std.meta.stringToEnum(provider_types.Effort, value.string)
            else
                null;
            if (effort == null) return "effort must be low, medium, high or xhigh";
            try out.put(arena, "effort", value);
        }
        const models = choice.models orelse return null;
        if (models != .object) return "models must be a table: models={<stage>=\"<model>\"}";
        const stages = try contract.model_stages(arena);
        var resolved: std.json.ObjectMap = .empty;
        for (models.object.keys(), models.object.values()) |id, value| {
            for (stages) |stage| {
                if (std.mem.eql(u8, stage, id)) break;
            } else return try arena.print(
                "models: {s} has no agent stage \"{s}\" (stages: {s})",
                .{ contract.name, id, try std.mem.join(arena, ", ", stages) },
            );
            switch (try resolve_model(arena, value, available)) {
                .id => |full| try resolved.put(arena, id, .{ .string = full }),
                .refused => |why| return why,
            }
        }
        try out.put(arena, "models", .{ .object = resolved });
        return null;
    }

    fn undeclared(
        contract: Contract,
        arena: Allocator,
        key: []const u8,
    ) error{OutOfMemory}![]const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        for (contract.spec.inputs) |input| try names.append(arena, input.name);
        if (contract.implicit_task) try names.append(arena, "task");
        return arena.print("undeclared argument \"{s}\" (declared: {s})", .{
            key,
            if (names.items.len == 0) "none" else try std.mem.join(arena, ", ", names.items),
        });
    }

    fn refuse(
        contract: Contract,
        arena: Allocator,
        why: []const u8,
    ) error{OutOfMemory}!Admission {
        return .{ .refused = try arena.print(
            "{s}; nothing started\n{s}",
            .{ why, try contract.render(arena) },
        ) };
    }
};

/// The models that admitted `args` select, for the receipt of a start: ", model <id>" and
/// ", <stage>=<id>"; "" when the caller selected none.
pub fn selected_text(arena: Allocator, args: Value) error{OutOfMemory}![]const u8 {
    if (args != .object) return "";
    var out: std.ArrayList(u8) = .empty;
    if (args.object.get("model")) |model| if (model == .string) {
        try out.appendSlice(arena, try arena.print(", model {s}", .{model.string}));
    };
    if (args.object.get("models")) |models| if (models == .object) {
        for (models.object.keys(), models.object.values()) |stage, model| {
            if (model != .string) continue;
            try out.appendSlice(arena, try arena.print(", {s}={s}", .{ stage, model.string }));
        }
    };
    return out.items;
}

/// Models that a start keeps for the nested starts of its script.
const STORED_MODELS_MAX: usize = 1024;
const StoredModel = struct {
    provider: []const u8,
    id: []const u8,
    login: bool = false,
    discovery_pending: bool = false,
};

/// The JSON of the first `STORED_MODELS_MAX` of `offered` for `stored_models`.
pub fn models_json(
    arena: Allocator,
    offered: []const agent_module.Model,
) error{OutOfMemory}![]const u8 {
    const models = offered[0..@min(offered.len, STORED_MODELS_MAX)];
    const rows = try arena.alloc(StoredModel, models.len);
    for (rows, models) |*row, model| {
        row.* = .{
            .provider = model.provider,
            .id = model.id,
            .login = model.login,
            .discovery_pending = model.discovery_pending,
        };
    }
    return std.json.Stringify.valueAlloc(arena, rows, .{});
}

/// The models of a `models_json` text; none when it does not parse.
pub fn stored_models(
    arena: Allocator,
    text: []const u8,
) error{OutOfMemory}![]const agent_module.Model {
    if (text.len == 0) return &.{};
    const rows = std.json.parseFromSliceLeaky([]StoredModel, arena, text, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    const models = try arena.alloc(agent_module.Model, rows.len);
    for (models, rows) |*model, row| {
        model.* = .{
            .provider = row.provider,
            .id = row.id,
            .login = row.login,
            .discovery_pending = row.discovery_pending,
        };
    }
    return models;
}

/// The contract of a catalog entry; a Lua workflow reads its own args and declares none.
pub fn of_entry(
    arena: Allocator,
    entry: project_workflows.CatalogEntry,
) error{OutOfMemory}![]const u8 {
    if (entry.zon_source) |source| {
        if (try Contract.parse(arena, entry.name, source)) |contract| {
            return contract.render(arena);
        }
    }
    return arena.print("workflow {s}: {s}\ninputs: a Lua workflow declares none; it reads " ++
        "args\ncall: workflow.start{{name=\"{s}\", args={{task=\"...\"}}}}", .{
        entry.name,
        one_line(entry.description),
        entry.name,
    });
}

fn declared(spec: zon_workflow.WorkflowSpec, name: []const u8) bool {
    for (spec.inputs) |input| {
        if (std.mem.eql(u8, input.name, name)) return true;
    }
    return false;
}

fn one_line(text: []const u8) []const u8 {
    const line = std.mem.trim(u8, text, " \t\r\n");
    return line[0 .. std.mem.findScalar(u8, line, '\n') orelse line.len];
}

fn effect_of(arena: Allocator, spec: zon_workflow.WorkflowSpec, depth: u32) Effect {
    var effect: Effect = .read_only;
    for (spec.stages) |stage| {
        effect = effect.worst(agent_effect(spec, stage.role, stage.worktree));
        if (stage.workflow) |name| effect = effect.worst(nested_effect(arena, name, depth));
        for (stage.branches) |branch| {
            effect = effect.worst(agent_effect(spec, branch.role, branch.worktree));
            if (branch.workflow) |name| effect = effect.worst(nested_effect(arena, name, depth));
        }
        const script = stage.script orelse continue;
        if (changes_files(script)) effect = effect.worst(.script);
        for ([_][]const u8{ "workflow.start", "subagent." }) |start| {
            if (std.mem.find(u8, script, start) != null) effect = effect.worst(.nested);
        }
    }
    return effect;
}

/// The script calls `run`, `git`, `edit` or `write` as a bare global.
fn changes_files(script: []const u8) bool {
    for ([_][]const u8{ "run", "git", "edit", "write" }) |name| {
        var at: usize = 0;
        while (std.mem.findPos(u8, script, at, name)) |start| {
            at = start + name.len;
            if (start > 0 and (std.ascii.isAlphanumeric(script[start - 1]) or
                std.mem.findScalar(u8, "_.:", script[start - 1]) != null)) continue;
            const rest = std.mem.trimStart(u8, script[at..], " \t\r\n");
            if (rest.len > 0 and (rest[0] == '{' or rest[0] == '(')) return true;
        }
    }
    return false;
}

fn agent_effect(
    spec: zon_workflow.WorkflowSpec,
    role: ?run_module.TaskKind,
    worktree: ?bool,
) Effect {
    return switch (role orelse return .read_only) {
        .code, .fix, .docs, .integrate => if (worktree orelse spec.agent_defaults.worktree orelse
            true) .own_worktree else .checkout,
        .review, .investigate, .design, .eval, .summarize => .read_only,
    };
}

/// A project or user workflow can hide a bundled name, so only a bundled one is followed.
fn nested_effect(arena: Allocator, name: []const u8, depth: u32) Effect {
    if (depth >= NEST_DEPTH_MAX) return .nested;
    const entry = bundled.lookup(name) orelse return .nested;
    const parsed = zon_workflow.parse_spec(arena, arena, entry.source, name) catch return .nested;
    return switch (parsed) {
        .ok => |spec| effect_of(arena, spec, depth + 1),
        .invalid => .nested,
    };
}

const Resolved = union(enum) { id: []const u8, refused: []const u8 };

/// One model id that more than one provider offers: the provider of the calling session, else the
/// only one with a login; null when the user must select. A login that ymir itself uses counts
/// before an agent program: Claude Code offers the models of the same subscription.
fn same_model(same: []const agent_module.Model, current: []const u8) ?agent_module.Model {
    const provider = current[0 .. std.mem.findScalar(u8, current, '/') orelse 0];
    for (same) |model| if (std.mem.eql(u8, model.provider, provider)) return model;
    for ([_]bool{ false, true }) |program| {
        var login: ?agent_module.Model = null;
        for (same) |model| {
            if (!model.login or is_agent_program(model.provider) != program) continue;
            if (login != null) return null;
            login = model;
        }
        if (login) |model| return model;
    }
    return null;
}

fn is_agent_program(provider: []const u8) bool {
    const backend = std.meta.stringToEnum(agent_module.Backend, provider) orelse return false;
    return switch (backend) {
        .@"claude-code", .antigravity, .codex => true,
        .ymir, .fake => false,
    };
}

fn incomplete_discovery_refusal(
    arena: Allocator,
    text: []const u8,
    available: []const agent_module.Model,
) error{OutOfMemory}!?[]const u8 {
    var pending: std.ArrayList([]const u8) = .empty;
    for (available) |row| {
        if (row.discovery_pending) try append_new(arena, &pending, row.provider);
    }
    if (pending.items.len == 0) return null;
    return try arena.print(
        "model \"{s}\" cannot be resolved from a short name while model discovery " ++
            "for {s} is incomplete; pass a full \"provider/model\" id",
        .{ text, try std.mem.join(arena, ", ", pending.items) },
    );
}
/// A full id (`provider/model`), or a short name that fits exactly one available model.
fn resolve_model(
    arena: Allocator,
    value: Value,
    offered: Available,
) error{OutOfMemory}!Resolved {
    const available = offered.models;
    if (value != .string or value.string.len == 0 or
        value.string.len > requests.MODEL_BYTES_MAX)
    {
        return .{ .refused = "model must be a full id (\"provider/model\") or a short name" };
    }
    const text = value.string;
    if (requests.valid_model(text)) {
        // A provider that lists no model here is left to the check at the start of the agent.
        const provider = text[0..std.mem.findScalar(u8, text, '/').?];
        var listed = false;
        for (available) |model| {
            if (!std.mem.eql(u8, model.provider, provider)) continue;
            if (std.mem.eql(u8, model.id, text[provider.len + 1 ..])) return .{ .id = text };
            if (!model.discovery_pending) listed = true;
        }
        if (!listed) return .{ .id = text };
    }
    var fits: std.ArrayList([]const u8) = .empty;
    var exact: std.ArrayList(agent_module.Model) = .empty;
    var fitting: std.ArrayList(agent_module.Model) = .empty;
    if (!requests.valid_model(text)) for (available) |model| {
        const id = try arena.print("{s}/{s}", .{ model.provider, model.id });
        if (std.ascii.eqlIgnoreCase(model.id, text)) try append_model(arena, &exact, model);
        if (name_fits(id, text) or name_fits(model.id, text)) {
            try append_new(arena, &fits, id);
            try append_model(arena, &fitting, model);
        }
    };
    const found = if (exact.items.len > 0) exact.items else fitting.items;
    const same = for (found) |model| {
        if (!std.ascii.eqlIgnoreCase(model.id, found[0].id)) break false;
    } else found.len > 0;
    if (same) {
        const one: ?agent_module.Model =
            if (found.len == 1) found[0] else same_model(found, offered.current);
        if (one) |model| {
            if (try incomplete_discovery_refusal(arena, text, available)) |why| {
                return .{ .refused = why };
            }
            return .{ .id = try arena.print("{s}/{s}", .{ model.provider, model.id }) };
        }
        var ids: std.ArrayList([]const u8) = .empty;
        for (found[0..@min(found.len, CANDIDATES_MAX)]) |model| {
            try ids.append(arena, try arena.print("{s}/{s}", .{ model.provider, model.id }));
        }
        return .{ .refused = try arena.print(
            "model \"{s}\" has more than one provider: {s}; ask the user which provider to use, " ++
                "then give that full id",
            .{ text, try std.mem.join(arena, ", ", ids.items) },
        ) };
    }
    if (!requests.valid_model(text) and fits.items.len == 0) {
        if (try incomplete_discovery_refusal(arena, text, available)) |why| {
            return .{ .refused = why };
        }
    }
    var near = fits;
    if (near.items.len == 0) for (available) |model| {
        const id = try arena.print("{s}/{s}", .{ model.provider, model.id });
        if (shares_word(id, text)) try append_new(arena, &near, id);
    };
    if (near.items.len == 0) for (available) |model| {
        const id = try arena.print("{s}/{s}", .{ model.provider, model.id });
        try append_new(arena, &near, id);
    };
    const shown = near.items[0..@min(near.items.len, CANDIDATES_MAX)];
    const more = near.items.len - shown.len;
    return .{ .refused = try arena.print(
        "model \"{s}\" matches {s}; give one full id: {s}{s}",
        .{
            text,
            if (fits.items.len == 0) "no available model" else "more than one model",
            if (shown.len == 0) "provider/model" else try std.mem.join(arena, ", ", shown),
            if (more == 0) "" else try arena.print(" (+{d} more)", .{more}),
        },
    ) };
}

fn append_model(
    arena: Allocator,
    list: *std.ArrayList(agent_module.Model),
    model: agent_module.Model,
) error{OutOfMemory}!void {
    for (list.items) |item| {
        if (std.mem.eql(u8, item.provider, model.provider) and
            std.mem.eql(u8, item.id, model.id)) return;
    }
    try list.append(arena, model);
}

fn append_new(
    arena: Allocator,
    list: *std.ArrayList([]const u8),
    text: []const u8,
) error{OutOfMemory}!void {
    for (list.items) |item| if (std.mem.eql(u8, item, text)) return;
    try list.append(arena, text);
}

/// Splits a model name in words and numbers: "Opus 5.6" and "claude-opus-5-6" share [opus 5 6].
const Words = struct {
    text: []const u8,
    at: usize = 0,

    fn next(words: *Words) ?[]const u8 {
        while (words.at < words.text.len and
            !std.ascii.isAlphanumeric(words.text[words.at])) words.at += 1;
        if (words.at == words.text.len) return null;
        const start = words.at;
        const digits = std.ascii.isDigit(words.text[start]);
        while (words.at < words.text.len and
            std.ascii.isAlphanumeric(words.text[words.at]) and
            std.ascii.isDigit(words.text[words.at]) == digits) words.at += 1;
        return words.text[start..words.at];
    }

    fn collect(text: []const u8, buffer: *[WORDS_MAX][]const u8) ?[]const []const u8 {
        var words: Words = .{ .text = text };
        var count: usize = 0;
        while (words.next()) |word| {
            if (count == buffer.len) return null;
            buffer[count] = word;
            count += 1;
        }
        return buffer[0..count];
    }
};

fn is_number(word: []const u8) bool {
    assert(word.len > 0);
    return std.ascii.isDigit(word[0]);
}

/// The words of `text` are in `id` in this order. A version must agree in full: "opus 5" does not
/// fit "claude-opus-5-6", and "opus 5" does not fit "claude-opus-4-5".
fn name_fits(id: []const u8, text: []const u8) bool {
    var id_buffer: [WORDS_MAX][]const u8 = undefined;
    var text_buffer: [WORDS_MAX][]const u8 = undefined;
    const have = Words.collect(id, &id_buffer) orelse return false;
    const want = Words.collect(text, &text_buffer) orelse return false;
    if (want.len == 0) return false;
    var at: usize = 0;
    for (want, 0..) |word, i| {
        const start = at;
        while (at < have.len and !std.ascii.eqlIgnoreCase(have[at], word)) at += 1;
        if (at == have.len) return false;
        if (is_number(word) and i > 0 and at != start) return false;
        at += 1;
        const version_ends = is_number(word) and (i + 1 == want.len or !is_number(want[i + 1]));
        // A longer number is a release date, not a part of the version.
        if (version_ends and at < have.len and is_number(have[at]) and have[at].len <= 2) {
            return false;
        }
    }
    return true;
}

fn shares_word(id: []const u8, text: []const u8) bool {
    var wanted: Words = .{ .text = text };
    while (wanted.next()) |word| {
        if (is_number(word)) continue;
        var words: Words = .{ .text = id };
        while (words.next()) |have| if (std.ascii.eqlIgnoreCase(have, word)) return true;
    }
    return false;
}

const testing = std.testing;

const TEST_MODELS = [_]agent_module.Model{
    .{ .provider = "claude-code", .id = "claude-opus-5-6", .login = true },
    .{ .provider = "claude-subscription", .id = "claude-opus-5-6", .login = true },
    .{ .provider = "anthropic", .id = "claude-opus-5-6" },
    .{ .provider = "claude-subscription", .id = "claude-opus-4-5-20251101" },
    .{ .provider = "claude-subscription", .id = "claude-fable-5-2" },
    .{ .provider = "antigravity", .id = "gemini-4-neon", .login = true },
    .{ .provider = "gemini", .id = "gemini-4-neon" },
    .{ .provider = "openai", .id = "gpt-6.2" },
    .{ .provider = "gateway", .id = "gpt-6.2" },
    .{ .provider = "kimi", .id = "team-one", .login = true },
    .{ .provider = "openai-codex", .id = "team-one", .login = true },
};

test "workflow contract: a short model name resolves to one model or lists the candidates" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct {
        text: []const u8,
        current: []const u8 = "",
        id: []const u8 = "",
        why: []const u8 = "",
    };
    const cases = [_]Case{
        .{ .text = "opus 5.6", .id = "claude-subscription/claude-opus-5-6" },
        .{
            .text = "opus 5.6",
            .current = "antigravity/gemini-4-neon",
            .id = "claude-subscription/claude-opus-5-6",
        },
        .{ .text = "opus 5.6", .current = "claude-code/x", .id = "claude-code/claude-opus-5-6" },
        .{ .text = "opus 5.6", .current = "anthropic/x", .id = "anthropic/claude-opus-5-6" },
        .{ .text = "team one", .why = "has more than one provider: kimi/team-one, " ++
            "openai-codex/team-one; ask the user which provider to use, then give that full id" },
        .{ .text = "Opus-5.6", .id = "claude-subscription/claude-opus-5-6" },
        .{ .text = "opus 4.5", .id = "claude-subscription/claude-opus-4-5-20251101" },
        .{ .text = "antigravity neon", .id = "antigravity/gemini-4-neon" },
        .{ .text = "antigravity/gemini-4-neon", .id = "antigravity/gemini-4-neon" },
        .{ .text = "other/model", .id = "other/model" },
        .{ .text = "opus 5", .why = "matches no available model; give one full id: " ++
            "claude-code/claude-opus-5-6, claude-subscription/claude-opus-5-6, " ++
            "anthropic/claude-opus-5-6, claude-subscription/claude-opus-4-5-20251101" },
        .{ .text = "gemini 4 neon", .id = "antigravity/gemini-4-neon" },
        .{ .text = "gemini 4 neon", .current = "gemini/x", .id = "gemini/gemini-4-neon" },
        .{ .text = "gpt 6.2", .current = "gateway/x", .id = "gateway/gpt-6.2" },
        .{ .text = "gpt 6.2", .current = "gemini/x", .why = "has more than one provider: " ++
            "openai/gpt-6.2, gateway/gpt-6.2; ask the user which provider to use, then give " ++
            "that full id" },
        .{ .text = "claude", .why = "matches more than one model; give one full id: " ++
            "claude-code/claude-opus-5-6, claude-subscription/claude-opus-5-6, " ++
            "anthropic/claude-opus-5-6, claude-subscription/claude-opus-4-5-20251101, " ++
            "claude-subscription/claude-fable-5-2" },
        .{ .text = "antigravity/none", .why = "matches no available model; give one full id: " ++
            "antigravity/gemini-4-neon" },
    };
    for (cases) |case| {
        // The host resolves nested names from the stored list: it must give the same result.
        const stored = try stored_models(arena, try models_json(arena, &TEST_MODELS));
        switch (try resolve_model(arena, .{ .string = case.text }, .{
            .models = stored,
            .current = case.current,
        })) {
            .id => |id| try testing.expectEqualStrings(case.id, id),
            .refused => |why| {
                try testing.expect(case.why.len > 0);
                try testing.expectEqualStrings(
                    try arena.print("model \"{s}\" {s}", .{ case.text, case.why }),
                    why,
                );
            },
        }
    }
}

test "workflow contract: only a script that calls a file or run global changes the checkout" {
    for ([_][]const u8{ "run{cmd=\"x\"}", "local r = git {\"add\"}", "edit(t)" }) |script| {
        try testing.expect(changes_files(script));
    }
    for ([_][]const u8{ "", "ctx.run{}", "local run = 1", "dry_run{}", "rewrite{}" }) |script| {
        try testing.expect(!changes_files(script));
    }
}

test "workflow contract: admit refuses undeclared and missing inputs and keeps the choice" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const contract = (try Contract.parse(arena, "judge", bundled.lookup("judge").?.source)).?;
    const Case = struct {
        args: []const u8,
        choice: []const u8 = "{}",
        origin: Origin = .caller,
        want: []const u8,
    };
    const cases = [_]Case{
        .{ .args = "{\"task\":\"x\"}", .want = "{\"task\":\"x\"}" },
        .{
            .args = "{\"task\":\"x\",\"model\":\"neon antigravity\",\"effort\":\"low\"}",
            .choice = "{\"model\":\"opus 5.6\",\"models\":{\"score\":\"fable 5.2\"}}",
            .want = "{\"task\":\"x\",\"model\":\"claude-subscription/claude-opus-5-6\"," ++
                "\"effort\":\"low\",\"models\":" ++
                "{\"score\":\"claude-subscription/claude-fable-5-2\"}}",
        },
        .{
            .args = "{\"task\":\"x\",\"item\":1,\"_inherited\":true}",
            .origin = .nested,
            .want = "{\"task\":\"x\"}",
        },
        .{
            .args = "{\"task\":\"x\",\"_inherited\":true}",
            .want = "undeclared argument \"_inherited\" (declared: task); nothing started\n",
        },
        .{
            .args = "{\"_inherited\":true,\"task\":\"x\",\"item\":1}",
            .want = "undeclared argument \"_inherited\" (declared: task); nothing started\n",
        },
        .{
            .args = "{\"task\":\"x\",\"item\":1}",
            .origin = .nested,
            .want = "undeclared argument \"item\" (declared: task); nothing started\n",
        },
        .{ .args = "{\"task\":\"x\",\"of\":\"y\"}", .want = "undeclared argument \"of\" " ++
            "(declared: task); nothing started\nworkflow judge: " },
        .{ .args = "[]", .want = "missing required input \"task\"; nothing started\nworkflow " },
        .{ .args = "{\"task\":\"x\"}", .choice = "{\"effort\":\"max\"}", .want = "effort must" },
        .{
            .args = "{\"task\":\"x\"}",
            .choice = "{\"models\":{\"verify\":\"opus 5.6\"}}",
            .want = "models: judge has no agent stage \"verify\" (stages: implement, score)",
        },
    };
    for (cases) |case| {
        const args = try std.json.parseFromSliceLeaky(Value, arena, case.args, .{});
        const choice = try std.json.parseFromSliceLeaky(Value, arena, case.choice, .{});
        const got = try contract.admit(
            arena,
            case.origin,
            args,
            .from(choice.object),
            .{ .models = &TEST_MODELS },
        );
        switch (got) {
            .ok => |value| try testing.expectEqualStrings(
                case.want,
                try std.json.Stringify.valueAlloc(arena, value, .{}),
            ),
            .refused => |why| try testing.expect(std.mem.startsWith(u8, why, case.want)),
        }
    }
}
test "workflow contract: pending discovery refuses short names and allows full ids" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const contract = (try Contract.parse(arena, "judge", bundled.lookup("judge").?.source)).?;
    const cold_models = [_]agent_module.Model{
        .{ .provider = "anthropic", .id = "claude-sonnet-4-6", .origin = .seed },
        .{
            .provider = "claude-code",
            .id = "sonnet",
            .origin = .seed,
            .discovery_pending = true,
        },
    };
    const static_seed_models = [_]agent_module.Model{
        .{ .provider = "anthropic", .id = "claude-sonnet-4-6", .origin = .seed },
        .{ .provider = "zai", .id = "glm-5", .origin = .seed },
    };
    const settled_models = [_]agent_module.Model{
        .{ .provider = "anthropic", .id = "claude-sonnet-4-6", .origin = .seed },
        .{ .provider = "claude-code", .id = "claude-sonnet-4-6", .origin = .live },
        .{ .provider = "claude-code", .id = "claude-opus-4-6", .origin = .live },
    };
    const base_args = try std.json.parseFromSliceLeaky(Value, arena, "{\"task\":\"x\"}", .{});

    // Pending discovery: short names (matched or unmatched) are refused with guidance.
    const cold_short = try std.json.parseFromSliceLeaky(
        Value,
        arena,
        "{\"model\":\"sonnet\"}",
        .{},
    );
    const r_short = try contract.admit(
        arena,
        .caller,
        base_args,
        .from(cold_short.object),
        .{ .models = &cold_models },
    );
    switch (r_short) {
        .ok => return error.UnexpectedOk,
        .refused => |why| {
            try testing.expect(std.mem.find(u8, why, "claude-code is incomplete") != null);
            try testing.expect(std.mem.find(u8, why, "provider/model") != null);
        },
    }
    const cold_other = try std.json.parseFromSliceLeaky(
        Value,
        arena,
        "{\"model\":\"claude-sonnet-4-6\"}",
        .{},
    );
    const r_other = try contract.admit(
        arena,
        .caller,
        base_args,
        .from(cold_other.object),
        .{ .models = &cold_models },
    );
    switch (r_other) {
        .ok => return error.UnexpectedOk,
        .refused => |why| try testing.expect(
            std.mem.find(u8, why, "claude-code is incomplete") != null,
        ),
    }
    const cold_missing = try std.json.parseFromSliceLeaky(
        Value,
        arena,
        "{\"model\":\"claude-opus-4-6\"}",
        .{},
    );
    const r_missing = try contract.admit(
        arena,
        .caller,
        base_args,
        .from(cold_missing.object),
        .{ .models = &cold_models },
    );
    switch (r_missing) {
        .ok => return error.UnexpectedOk,
        .refused => |why| try testing.expect(
            std.mem.find(u8, why, "claude-code is incomplete") != null,
        ),
    }

    // Stored models JSON preserves discovery_pending for nested workflows.
    const json_text = try models_json(arena, &cold_models);
    const roundtrip = try stored_models(arena, json_text);
    try testing.expectEqual(@as(usize, 2), roundtrip.len);
    try testing.expect(!roundtrip[0].discovery_pending);
    try testing.expect(roundtrip[1].discovery_pending);

    // Static built-in .seed catalogs (discovery_pending=false) do NOT block short names.
    const r_static = try contract.admit(
        arena,
        .caller,
        base_args,
        .from(cold_other.object),
        .{ .models = &static_seed_models },
    );
    switch (r_static) {
        .ok => |val| try testing.expectEqualStrings(
            "anthropic/claude-sonnet-4-6",
            val.object.get("model").?.string,
        ),
        .refused => return error.UnexpectedRefusal,
    }

    // Pending discovery: explicit full provider/model ids still pass.
    const cold_full = try std.json.parseFromSliceLeaky(
        Value,
        arena,
        "{\"model\":\"claude-code/claude-sonnet-4-6\"}",
        .{},
    );
    const r_full = try contract.admit(
        arena,
        .caller,
        base_args,
        .from(cold_full.object),
        .{ .models = &cold_models },
    );
    switch (r_full) {
        .ok => |val| try testing.expectEqualStrings(
            "claude-code/claude-sonnet-4-6",
            val.object.get("model").?.string,
        ),
        .refused => return error.UnexpectedRefusal,
    }

    // Settled: multi-provider ambiguity is caught; unique short name resolves cleanly.
    const r_ambig = try contract.admit(
        arena,
        .caller,
        base_args,
        .from(cold_other.object),
        .{ .models = &settled_models },
    );
    switch (r_ambig) {
        .ok => return error.UnexpectedOk,
        .refused => |why| try testing.expect(
            std.mem.find(u8, why, "more than one provider") != null,
        ),
    }
    const r_unique = try contract.admit(
        arena,
        .caller,
        base_args,
        .from(cold_missing.object),
        .{ .models = &settled_models },
    );
    switch (r_unique) {
        .ok => |val| try testing.expectEqualStrings(
            "claude-code/claude-opus-4-6",
            val.object.get("model").?.string,
        ),
        .refused => return error.UnexpectedRefusal,
    }
}
