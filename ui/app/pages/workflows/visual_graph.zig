//! Visual Workflow Graph model, template presets, live validation, lossless `.zon` hydration,
//! and strict `WorkflowSpec` `.zon` source builder for the Workbench v2 Workflows Studio.
const std = @import("std");
const ymir_client = @import("ymir_client");
const icon_picker = @import("../settings/icon_picker.zig");
const graph_canvas = @import("graph_canvas.zig");

const wire = ymir_client.wire;
const Allocator = std.mem.Allocator;

pub const STAGES_MAX = 16;
pub const BRANCHES_MAX = 8;
pub const GATE_OPTIONS_MAX = 8;
pub const SKILLS_MAX = 4;
pub const COMMANDS_MAX = 4;
pub const EXTERNALS_MAX = 4;
pub const TAGS_MAX = 8;
pub const INPUTS_MAX = 8;
pub const DIAG_MAX = 16;
pub const ID_BYTES_MAX = 48;
pub const TEXT_BYTES_MAX = 256;
pub const MODEL_BYTES_MAX = 64;

pub const SplitMode = enum(u8) { graph, split, code };
pub const InspectorTab = enum(u8) { stage, prompt, routing, externals };
pub const ExternalToolKind = graph_canvas.ExtKind;

pub const ExternalTool = struct {
    kind: ExternalToolKind = .search,
    label: Buf(64) = .{},
    target: Buf(64) = .{},
};

pub const TemplateKind = enum(u8) {
    lane,
    fanout,
    review,
    custom,

    pub fn label(kind: TemplateKind) []const u8 {
        return switch (kind) {
            .lane => "Lane",
            .fanout => "Fanout",
            .review => "Review",
            .custom => "Custom",
        };
    }

    pub fn summary(kind: TemplateKind) []const u8 {
        return switch (kind) {
            .lane => "plan → code → check → review → merge gate",
            .fanout => "split → parallel workers → synthesize",
            .review => "diff check → audit → verdict gate",
            .custom => "single starter agent stage",
        };
    }
};

/// Closed set of stage kinds editable in the Visual Board; every tag name matches
/// `server/src/workflow/zon_workflow.zig` `StageKind`.
pub const StageKind = enum(u8) {
    agent,
    check,
    gate,
    parallel,
    workflow,

    pub fn label(kind: StageKind) []const u8 {
        return @tagName(kind);
    }

    pub fn from_wire(kind: wire.WorkflowStageKind) StageKind {
        return switch (kind) {
            .agent, .loop => .agent,
            .check, .script => .check,
            .gate => .gate,
            .parallel => .parallel,
            .workflow => .workflow,
        };
    }
};

/// Exact mirror of `server/src/subagent/run.zig` `TaskKind`.
pub const StageRole = enum(u8) {
    code,
    fix,
    review,
    investigate,
    design,
    docs,
    integrate,
    eval,
    summarize,

    pub fn label(role: StageRole) []const u8 {
        return @tagName(role);
    }

    pub fn parse(raw: []const u8) StageRole {
        return std.meta.stringToEnum(StageRole, raw) orelse .code;
    }
};

/// Exact mirror of `server/src/providers/types.zig` `Effort`.
pub const StageEffort = enum(u8) {
    low,
    medium,
    high,
    xhigh,

    pub fn label(effort: StageEffort) []const u8 {
        return @tagName(effort);
    }
};

/// Exact mirror of `server/src/workflow/zon_workflow.zig` `ParallelPolicy`.
pub const ParallelPolicy = enum(u8) {
    all_ok,
    any_ok,

    pub fn label(policy: ParallelPolicy) []const u8 {
        return @tagName(policy);
    }
};

pub fn Buf(comptime cap: usize) type {
    return struct {
        const Self = @This();
        bytes: [cap]u8 = @splat(0),
        len: u32 = 0,

        pub fn of(text: []const u8) Self {
            var out: Self = .{};
            out.set(text);
            return out;
        }

        pub fn set(self: *Self, text: []const u8) void {
            const n = @min(text.len, cap);
            @memcpy(self.bytes[0..n], text[0..n]);
            self.len = @intCast(n);
        }

        pub fn set_checked(self: *Self, text: []const u8) bool {
            self.set(text);
            return text.len <= cap;
        }

        pub fn get(self: *const Self) []const u8 {
            return self.bytes[0..self.len];
        }
    };
}

pub const VisualInput = struct {
    name: Buf(ID_BYTES_MAX) = .{},
    description: Buf(TEXT_BYTES_MAX) = .{},
    required: bool = false,
};

pub const VisualBranch = struct {
    id: Buf(ID_BYTES_MAX) = .{},
    role: StageRole = .code,
    task: Buf(TEXT_BYTES_MAX) = .{},
    workflow_ref: Buf(ID_BYTES_MAX) = .{},
    model: Buf(MODEL_BYTES_MAX) = .{},
    effort: ?StageEffort = null,
    worktree: ?bool = null,
    pos_x: f32 = 0,
    pos_y: f32 = 0,
    has_pos: bool = false,
};

pub const VisualStage = struct {
    id: Buf(ID_BYTES_MAX) = .{},
    kind: StageKind = .agent,
    role: StageRole = .code,
    of: Buf(ID_BYTES_MAX) = .{},
    model: Buf(MODEL_BYTES_MAX) = .{},
    effort: StageEffort = .high,
    has_effort: bool = true,
    worktree: bool = true,
    has_worktree: bool = true,
    task: Buf(TEXT_BYTES_MAX) = .{},
    workflow_ref: Buf(ID_BYTES_MAX) = .{},
    question: Buf(TEXT_BYTES_MAX) = .{},
    approve: Buf(ID_BYTES_MAX) = Buf(ID_BYTES_MAX).of("approve"),
    options: [GATE_OPTIONS_MAX]Buf(ID_BYTES_MAX) = @splat(.{}),
    option_count: usize = 0,
    policy: ParallelPolicy = .all_ok,
    branches: [BRANCHES_MAX]VisualBranch = @splat(.{}),
    branch_count: usize = 0,
    on_ok: Buf(ID_BYTES_MAX) = Buf(ID_BYTES_MAX).of("done"),
    on_fail: Buf(ID_BYTES_MAX) = Buf(ID_BYTES_MAX).of("block"),
    icon: icon_picker.Choice = .inherit,
    skills: [SKILLS_MAX]Buf(ID_BYTES_MAX) = @splat(.{}),
    skill_count: usize = 0,
    commands: [COMMANDS_MAX]Buf(MODEL_BYTES_MAX) = @splat(.{}),
    command_count: usize = 0,
    externals: [EXTERNALS_MAX]ExternalTool = @splat(.{}),
    external_count: usize = 0,
    pos_x: f32 = 0,
    pos_y: f32 = 0,
    has_pos: bool = false,

    pub fn push_branch(st: *VisualStage, br: VisualBranch) void {
        if (st.branch_count >= BRANCHES_MAX) return;
        st.branches[st.branch_count] = br;
        st.branch_count += 1;
    }

    pub fn branches_slice(st: *const VisualStage) []const VisualBranch {
        return st.branches[0..st.branch_count];
    }

    pub fn add_skill(st: *VisualStage, name: []const u8) bool {
        const trimmed = std.mem.trim(u8, name, " \t\r\n");
        if (trimmed.len == 0 or st.skill_count >= SKILLS_MAX) return false;
        st.skills[st.skill_count] = .of(trimmed);
        st.skill_count += 1;
        return true;
    }

    pub fn remove_skill(st: *VisualStage, idx: usize) bool {
        if (idx >= st.skill_count) return false;
        std.mem.copyForwards(
            Buf(ID_BYTES_MAX),
            st.skills[idx .. st.skill_count - 1],
            st.skills[idx + 1 .. st.skill_count],
        );
        st.skill_count -= 1;
        st.skills[st.skill_count] = .{};
        return true;
    }

    pub fn add_command(st: *VisualStage, cmd: []const u8) bool {
        const trimmed = std.mem.trim(u8, cmd, " \t\r\n");
        if (trimmed.len == 0 or st.command_count >= COMMANDS_MAX) return false;
        st.commands[st.command_count] = .of(trimmed);
        st.command_count += 1;
        return true;
    }

    pub fn remove_command(st: *VisualStage, idx: usize) bool {
        if (idx >= st.command_count) return false;
        std.mem.copyForwards(
            Buf(MODEL_BYTES_MAX),
            st.commands[idx .. st.command_count - 1],
            st.commands[idx + 1 .. st.command_count],
        );
        st.command_count -= 1;
        st.commands[st.command_count] = .{};
        return true;
    }

    pub fn add_external(st: *VisualStage, kind: ExternalToolKind, label: []const u8, target: []const u8) bool {
        const trimmed = std.mem.trim(u8, label, " \t\r\n");
        if (trimmed.len == 0 or st.external_count >= EXTERNALS_MAX) return false;
        st.externals[st.external_count] = .{
            .kind = kind,
            .label = .of(trimmed),
            .target = .of(std.mem.trim(u8, target, " \t\r\n")),
        };
        st.external_count += 1;
        return true;
    }

    pub fn remove_external(st: *VisualStage, idx: usize) bool {
        if (idx >= st.external_count) return false;
        std.mem.copyForwards(
            ExternalTool,
            st.externals[idx .. st.external_count - 1],
            st.externals[idx + 1 .. st.external_count],
        );
        st.external_count -= 1;
        st.externals[st.external_count] = .{};
        return true;
    }
};

pub const Diag = struct {
    stage_idx: ?usize = null,
    message: Buf(128) = .{},
};

pub const VisualGraph = struct {
    stages: [STAGES_MAX]VisualStage = @splat(.{}),
    stage_count: usize = 0,
    entry: Buf(ID_BYTES_MAX) = .{},
    description: Buf(TEXT_BYTES_MAX) = .{},
    when: Buf(TEXT_BYTES_MAX) = .{},
    tags: [TAGS_MAX]Buf(ID_BYTES_MAX) = @splat(.{}),
    tag_count: usize = 0,
    inputs: [INPUTS_MAX]VisualInput = @splat(.{}),
    input_count: usize = 0,
    max_revisions: u8 = 2,
    workflow_icon: icon_picker.Choice = .inherit,

    /// True ONLY when `build_zon` can serialize this graph back to `builder.source` without
    /// dropping any fields from the opened file. False for `.lua`, wire-only graphs, or `.zon`
    /// workflows using advanced fields (callbacks, agent_defaults, script/loop, hooks, etc.).
    lossless: bool = true,

    selected: usize = 0,
    root_selected: bool = false,
    root_x: f32 = 28,
    root_y: f32 = 88,
    root_has_pos: bool = false,
    split_mode: SplitMode = .split,
    inspector_tab: InspectorTab = .stage,
    camera: graph_canvas.Camera = .{},
    zoom_pct: u16 = 100,
    pan_x: i32 = 0,
    pan_y: i32 = 0,
    sidebar_filter: Buf(64) = .{},
    skill_input: Buf(64) = .{},
    ext_kind: ExternalToolKind = .search,
    ext_label: Buf(64) = .{},
    ext_target: Buf(64) = .{},

    // `+ New Workflow` creation flow state
    create_open: bool = false,
    create_template: TemplateKind = .lane,
    create_name: Buf(ID_BYTES_MAX) = Buf(ID_BYTES_MAX).of("my_workflow"),
    create_desc: Buf(TEXT_BYTES_MAX) = Buf(TEXT_BYTES_MAX).of("Custom workflow"),
    create_tier: wire.WorkflowTier = .project,
    create_icon: icon_picker.Choice = .inherit,
    create_icon_state: icon_picker.State = .{},

    stage_icon_state: icon_picker.State = .{},
    wf_icon_state: icon_picker.State = .{},

    pub fn slice(g: *const VisualGraph) []const VisualStage {
        return g.stages[0..g.stage_count];
    }

    pub fn slice_mut(g: *VisualGraph) []VisualStage {
        return g.stages[0..g.stage_count];
    }

    pub fn selected_stage(g: *VisualGraph) ?*VisualStage {
        if (g.stage_count == 0) return null;
        if (g.selected >= g.stage_count) g.selected = g.stage_count - 1;
        return &g.stages[g.selected];
    }

    pub fn sync_camera_fields(g: *VisualGraph) void {
        g.zoom_pct = g.camera.zoom_pct();
        g.pan_x = @intFromFloat(@round(g.camera.pan_x));
        g.pan_y = @intFromFloat(@round(g.camera.pan_y));
    }

    pub fn reset_camera(g: *VisualGraph) void {
        g.camera.reset();
        g.camera.needs_fit = true;
        g.zoom_pct = 100;
        g.pan_x = 0;
        g.pan_y = 0;
    }

    pub fn zoom_step(g: *VisualGraph, delta: i16) void {
        const next: i32 = @as(i32, g.zoom_pct) + delta;
        g.zoom_pct = @intCast(std.math.clamp(next, 45, 185));
        g.camera.set_zoom_pct(g.zoom_pct);
    }

    pub fn clear_positions(g: *VisualGraph) void {
        g.root_has_pos = false;
        for (g.stages[0..g.stage_count]) |*st| {
            st.has_pos = false;
            for (st.branches[0..st.branch_count]) |*br| br.has_pos = false;
        }
        g.camera.needs_fit = true;
    }

    pub fn open_create(g: *VisualGraph) void {
        g.create_open = true;
        g.create_template = .lane;
        g.create_name = .of("feature_lane");
        g.create_desc = .of("Plan, implement, review, and merge with gate");
        g.create_tier = .project;
        g.create_icon = .inherit;
        g.create_icon_state = .{};
    }

    pub fn seed_template(
        g: *VisualGraph,
        template: TemplateKind,
        desc: []const u8,
        wf_icon: icon_picker.Choice,
    ) void {
        g.stage_count = 0;
        g.selected = 0;
        g.description = .of(desc);
        g.when = .{};
        g.tag_count = 0;
        g.input_count = 0;
        g.workflow_icon = wf_icon;
        g.max_revisions = 2;
        g.lossless = true;

        switch (template) {
            .lane => {
                g.entry = .of("plan");
                g.push_stage(.{
                    .id = .of("plan"),
                    .kind = .agent,
                    .role = .design,
                    .effort = .medium,
                    .worktree = false,
                    .task = .of("Outline the surgical implementation plan for {task}"),
                    .on_ok = .of("code"),
                    .on_fail = .of("block"),
                    .icon = .{ .icon = .list_todo },
                });
                g.push_stage(.{
                    .id = .of("code"),
                    .kind = .agent,
                    .role = .code,
                    .effort = .high,
                    .worktree = true,
                    .task = .of("Implement the changes according to {prev}\n{feedback}"),
                    .on_ok = .of("check"),
                    .on_fail = .of("block"),
                    .icon = .{ .icon = .hammer },
                });
                g.push_stage(.{
                    .id = .of("check"),
                    .kind = .check,
                    .of = .of("code"),
                    .on_ok = .of("review"),
                    .on_fail = .of("code"),
                    .icon = .{ .icon = .circle_check },
                });
                g.push_stage(.{
                    .id = .of("review"),
                    .kind = .agent,
                    .role = .review,
                    .of = .of("code"),
                    .effort = .high,
                    .worktree = false,
                    .task = .of("Review diff against brief and verify acceptance criteria"),
                    .on_ok = .of("merge_gate"),
                    .on_fail = .of("code"),
                    .icon = .{ .icon = .git_pull_request },
                });
                g.push_stage(.{
                    .id = .of("merge_gate"),
                    .kind = .gate,
                    .question = .of("Approve merge onto main?"),
                    .approve = .of("approve"),
                    .on_ok = .of("done"),
                    .on_fail = .of("code"),
                    .icon = .{ .icon = .lock },
                });
            },
            .fanout => {
                g.entry = .of("split");
                g.push_stage(.{
                    .id = .of("split"),
                    .kind = .agent,
                    .role = .design,
                    .effort = .medium,
                    .worktree = false,
                    .task = .of("Decompose {task} into disjoint parallel workstreams"),
                    .on_ok = .of("workers"),
                    .on_fail = .of("block"),
                    .icon = .{ .icon = .layers },
                });
                var parallel_stage: VisualStage = .{
                    .id = .of("workers"),
                    .kind = .parallel,
                    .policy = .all_ok,
                    .on_ok = .of("synthesize"),
                    .on_fail = .of("block"),
                    .icon = .{ .icon = .zap },
                };
                parallel_stage.push_branch(.{
                    .id = .of("worker_a"),
                    .role = .code,
                    .task = .of("Execute workstream A from {prev} for: {task}"),
                    .effort = .high,
                    .worktree = true,
                });
                parallel_stage.push_branch(.{
                    .id = .of("worker_b"),
                    .role = .code,
                    .task = .of("Execute workstream B from {prev} for: {task}"),
                    .effort = .high,
                    .worktree = true,
                });
                g.push_stage(parallel_stage);
                g.push_stage(.{
                    .id = .of("synthesize"),
                    .kind = .agent,
                    .role = .integrate,
                    .effort = .high,
                    .worktree = false,
                    .task = .of("Combine worker outputs and run final verification"),
                    .on_ok = .of("done"),
                    .on_fail = .of("block"),
                    .icon = .{ .icon = .sparkles },
                });
            },
            .review => {
                g.entry = .of("diff_check");
                g.push_stage(.{
                    .id = .of("diff_check"),
                    .kind = .check,
                    .on_ok = .of("audit"),
                    .on_fail = .of("block"),
                    .icon = .{ .icon = .terminal },
                });
                g.push_stage(.{
                    .id = .of("audit"),
                    .kind = .agent,
                    .role = .review,
                    .effort = .high,
                    .worktree = false,
                    .task = .of("Audit diff for correctness, safety, and test coverage"),
                    .on_ok = .of("verdict"),
                    .on_fail = .of("block"),
                    .icon = .{ .icon = .shield },
                });
                g.push_stage(.{
                    .id = .of("verdict"),
                    .kind = .gate,
                    .question = .of("Accept review findings?"),
                    .approve = .of("approve"),
                    .on_ok = .of("done"),
                    .on_fail = .of("block"),
                    .icon = .{ .icon = .circle_check },
                });
            },
            .custom => {
                g.entry = .of("work");
                g.push_stage(.{
                    .id = .of("work"),
                    .kind = .agent,
                    .role = .code,
                    .effort = .high,
                    .worktree = true,
                    .task = .of("Complete {task} and verify changes"),
                    .on_ok = .of("done"),
                    .on_fail = .of("block"),
                    .icon = .{ .icon = .bot },
                });
            },
        }
        g.clear_positions();
    }

    fn push_stage(g: *VisualGraph, stage: VisualStage) void {
        if (g.stage_count >= STAGES_MAX) return;
        g.stages[g.stage_count] = stage;
        g.stage_count += 1;
    }

    /// Hydrates visual state from a wire graph summary only. Marks `lossless = false` because
    /// `wire.WorkflowGraph` omits tasks, questions, branches, inputs, and callbacks.
    pub fn sync_from_wire(g: *VisualGraph, wire_graph: *const wire.WorkflowGraph) void {
        g.stage_count = 0;
        g.tag_count = 0;
        g.input_count = 0;
        g.description = .{};
        g.when = .{};
        g.entry = .of(wire_graph.entry);
        g.lossless = false;
        for (wire_graph.stages) |stage| {
            if (g.stage_count >= STAGES_MAX) break;
            var vs: VisualStage = .{
                .id = .of(stage.id),
                .kind = StageKind.from_wire(stage.kind),
                .role = StageRole.parse(stage.role),
                .worktree = stage.kind == .agent or stage.kind == .parallel,
            };
            for (wire_graph.edges) |edge| {
                if (!std.mem.eql(u8, edge.from, stage.id)) continue;
                switch (edge.label) {
                    .ok => vs.on_ok = .of(edge.to),
                    .fail => vs.on_fail = .of(edge.to),
                }
            }
            g.stages[g.stage_count] = vs;
            g.stage_count += 1;
        }
        if (g.stage_count > 0 and g.selected >= g.stage_count) {
            g.selected = 0;
        }
        if (g.entry.len == 0 and g.stage_count > 0) {
            g.entry = g.stages[0].id;
        }
        g.clear_positions();
    }

    /// Strict client-side parser mirroring `server/src/workflow/zon_workflow.zig` `WorkflowSpec`.
    /// Hydrates all stage metadata from `.zon` source and sets `g.lossless = true` ONLY when
    /// every field in the file can be faithfully serialized back by `build_zon`.
    pub fn sync_from_zon(g: *VisualGraph, gpa: Allocator, source: []const u8) bool {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const aa = arena.allocator();
        if (std.mem.findScalar(u8, source, 0) != null) return false;
        const src_z = aa.dupeSentinel(u8, source, 0) catch return false;
        var diag: std.zon.parse.Diagnostics = undefined;
        const spec = std.zon.parse.fromSlice(ZonWorkflowSpec, .{
            .gpa = aa,
            .arena = aa,
            .source = src_z,
            .diagnostics = &diag,
            .ignore_unknown_fields = false,
        }) catch return false;

        var lossless = true;
        if (spec.callbacks != null or spec.target != null or spec.@"inline") lossless = false;
        if (spec.agent_defaults.has_any()) lossless = false;
        if (spec.max_revisions > std.math.maxInt(u8)) lossless = false;
        if (spec.tags.len > TAGS_MAX or spec.inputs.len > INPUTS_MAX or
            spec.stages.len > STAGES_MAX)
        {
            lossless = false;
        }

        g.stage_count = 0;
        g.tag_count = 0;
        g.input_count = 0;
        if (!g.description.set_checked(spec.description)) lossless = false;
        if (!g.when.set_checked(spec.when)) lossless = false;
        g.max_revisions = @intCast(@min(spec.max_revisions, std.math.maxInt(u8)));
        g.entry = .{};
        if (spec.entry) |entry_id| {
            if (!g.entry.set_checked(entry_id)) lossless = false;
        }

        for (spec.tags) |tag| {
            if (g.tag_count >= TAGS_MAX) {
                lossless = false;
                break;
            }
            var tb: Buf(ID_BYTES_MAX) = .{};
            if (!tb.set_checked(tag)) lossless = false;
            g.tags[g.tag_count] = tb;
            g.tag_count += 1;
        }

        for (spec.inputs) |inp| {
            if (g.input_count >= INPUTS_MAX) {
                lossless = false;
                break;
            }
            if (inp.default != null or inp.example != null) lossless = false;
            var vi: VisualInput = .{ .required = inp.required };
            if (!vi.name.set_checked(inp.name)) lossless = false;
            if (!vi.description.set_checked(inp.description)) lossless = false;
            g.inputs[g.input_count] = vi;
            g.input_count += 1;
        }

        for (spec.stages) |st| {
            if (g.stage_count >= STAGES_MAX) {
                lossless = false;
                break;
            }
            const kind: StageKind = switch (st.kind) {
                .agent => .agent,
                .check => .check,
                .gate => .gate,
                .parallel => .parallel,
                .workflow => .workflow,
                .script, .loop => blk: {
                    lossless = false;
                    break :blk if (st.kind == .script) .check else .agent;
                },
            };
            if (st.args != null or st.target != null or st.specialization != null or
                st.instructions != null or st.prompt_mode != .append or
                st.cancel_losers or st.timeout_ms != null or
                st.script != null or st.before != null or st.validate != null or
                st.next != null or st.foreach != null or st.while_expr != null or
                st.until_expr != null or st.max_iterations != null)
            {
                lossless = false;
            }
            if (kind != .agent and (st.skills.len > 0 or st.commands.len > 0)) {
                lossless = false;
            }
            if (st.skills.len > SKILLS_MAX or st.commands.len > COMMANDS_MAX) {
                lossless = false;
            }

            var vs: VisualStage = .{
                .kind = kind,
                .role = st.role orelse .code,
                .effort = st.effort orelse .high,
                .has_effort = st.effort != null,
                .worktree = st.worktree orelse false,
                .has_worktree = st.worktree != null,
                .policy = st.policy,
            };
            if (!vs.id.set_checked(st.id)) lossless = false;
            if (st.of) |of_id| {
                if (!vs.of.set_checked(of_id)) lossless = false;
            }
            if (st.model) |m| {
                if (!vs.model.set_checked(m)) lossless = false;
            }
            if (st.task) |t| {
                if (!vs.task.set_checked(t)) lossless = false;
            }
            if (st.workflow) |wf| {
                if (!vs.workflow_ref.set_checked(wf)) lossless = false;
            }
            if (st.question) |q| {
                if (!vs.question.set_checked(q)) lossless = false;
            }
            if (st.approve) |a| {
                if (!vs.approve.set_checked(a)) lossless = false;
            }
            if (!vs.on_ok.set_checked(st.on_ok)) lossless = false;
            if (!vs.on_fail.set_checked(st.on_fail)) lossless = false;

            if (st.options.len > GATE_OPTIONS_MAX) lossless = false;
            for (st.options) |opt| {
                if (vs.option_count >= GATE_OPTIONS_MAX) break;
                if (!vs.options[vs.option_count].set_checked(opt)) lossless = false;
                vs.option_count += 1;
            }

            for (st.skills) |sk| {
                if (vs.skill_count >= SKILLS_MAX) break;
                if (!vs.skills[vs.skill_count].set_checked(sk)) lossless = false;
                vs.skill_count += 1;
            }
            for (st.commands) |cm| {
                if (vs.command_count >= COMMANDS_MAX) break;
                if (!vs.commands[vs.command_count].set_checked(cm)) lossless = false;
                vs.command_count += 1;
            }

            if (st.branches.len > BRANCHES_MAX) lossless = false;
            for (st.branches) |br| {
                if (vs.branch_count >= BRANCHES_MAX) break;
                if (br.args != null or br.target != null or br.specialization != null or
                    br.instructions != null or br.prompt_mode != .append or
                    br.commands.len > 0 or br.skills.len > 0)
                {
                    lossless = false;
                }
                var vb: VisualBranch = .{
                    .role = br.role orelse .code,
                    .effort = br.effort,
                    .worktree = br.worktree,
                };
                if (!vb.id.set_checked(br.id)) lossless = false;
                if (br.task) |t| {
                    if (!vb.task.set_checked(t)) lossless = false;
                }
                if (br.workflow) |wf| {
                    if (!vb.workflow_ref.set_checked(wf)) lossless = false;
                }
                if (br.model) |m| {
                    if (!vb.model.set_checked(m)) lossless = false;
                }
                vs.push_branch(vb);
            }

            g.stages[g.stage_count] = vs;
            g.stage_count += 1;
        }

        if (g.stage_count > 0 and g.selected >= g.stage_count) {
            g.selected = 0;
        }
        if (g.entry.len == 0 and g.stage_count > 0) {
            g.entry = g.stages[0].id;
        }
        g.lossless = lossless;
        g.clear_positions();
        return true;
    }

    pub fn add_stage(g: *VisualGraph, kind: StageKind) bool {
        if (g.stage_count >= STAGES_MAX) return false;
        var id_buf: [ID_BYTES_MAX]u8 = undefined;
        var seq: usize = g.stage_count + 1;
        var unique_id: []const u8 = kind.label();
        while (seq < STAGES_MAX + 32) : (seq += 1) {
            const candidate = std.mem.print(&id_buf, "{s}_{d}", .{ kind.label(), seq }) catch break;
            if (!g.has_stage_id(candidate)) {
                unique_id = candidate;
                break;
            }
        }
        var prev_agent_id: []const u8 = "";
        if (g.stage_count > 0) {
            const prev = &g.stages[g.stage_count - 1];
            const prev_ok = prev.on_ok.get();
            if (prev_ok.len == 0 or parse_terminal(prev_ok) == .done) {
                prev.on_ok = .of(unique_id);
            }
            if (prev.kind == .agent) prev_agent_id = prev.id.get();
        } else {
            g.entry = .of(unique_id);
        }
        var stage: VisualStage = .{
            .id = .of(unique_id),
            .kind = kind,
            .role = switch (kind) {
                .gate => .review,
                .agent, .parallel, .check, .workflow => .code,
            },
            .effort = if (kind == .check or kind == .gate) .low else .high,
            .worktree = kind == .agent or kind == .parallel,
            .on_ok = .of("done"),
            .on_fail = .of("block"),
        };
        switch (kind) {
            .agent => stage.task = .of("Execute stage task for {task}"),
            .check => if (prev_agent_id.len > 0) {
                stage.of = .of(prev_agent_id);
            },
            .gate => {
                stage.question = .of("Approve stage outcome?");
                stage.approve = .of("approve");
            },
            .parallel => {
                stage.policy = .all_ok;
                stage.push_branch(.{
                    .id = .of("worker_a"),
                    .role = .code,
                    .task = .of("Run parallel branch A for {task}"),
                    .effort = .high,
                    .worktree = true,
                });
                stage.push_branch(.{
                    .id = .of("worker_b"),
                    .role = .review,
                    .task = .of("Run parallel branch B for {task}"),
                    .effort = .high,
                    .worktree = false,
                });
            },
            .workflow => stage.workflow_ref = .of("zig_lane"),
        }
        g.stages[g.stage_count] = stage;
        g.selected = g.stage_count;
        g.root_selected = false;
        g.stage_count += 1;
        g.clear_positions();
        return true;
    }

    /// Adds a rework check/loop stage routing `.on_fail` back to the selected (or first) stage.
    pub fn add_loop_stage(g: *VisualGraph) bool {
        if (g.stage_count == 0) return g.add_stage(.agent);
        const target_idx = if (g.selected < g.stage_count) g.selected else 0;
        const target_id = g.stages[target_idx].id;
        if (!g.add_stage(.check)) return false;
        const added = &g.stages[g.stage_count - 1];
        added.of = target_id;
        added.on_fail = target_id;
        added.on_ok = .of("done");
        return true;
    }

    pub fn delete_stage(g: *VisualGraph, idx: usize) bool {
        if (idx >= g.stage_count or g.stage_count <= 1) return false;
        std.mem.copyForwards(
            VisualStage,
            g.stages[idx .. g.stage_count - 1],
            g.stages[idx + 1 .. g.stage_count],
        );
        g.stage_count -= 1;
        if (g.selected >= g.stage_count) g.selected = g.stage_count - 1;
        if (!g.has_stage_id(g.entry.get()) and g.stage_count > 0) {
            g.entry = g.stages[0].id;
        }
        return true;
    }

    pub fn reorder_stage(g: *VisualGraph, idx: usize, dir: i8) bool {
        if (idx >= g.stage_count) return false;
        if (dir < 0 and idx > 0) {
            std.mem.swap(VisualStage, &g.stages[idx - 1], &g.stages[idx]);
            if (g.selected == idx) {
                g.selected = idx - 1;
            } else if (g.selected == idx - 1) {
                g.selected = idx;
            }
            return true;
        }
        if (dir > 0 and idx + 1 < g.stage_count) {
            std.mem.swap(VisualStage, &g.stages[idx], &g.stages[idx + 1]);
            if (g.selected == idx) {
                g.selected = idx + 1;
            } else if (g.selected == idx + 1) {
                g.selected = idx;
            }
            return true;
        }
        return false;
    }

    pub fn has_stage_id(g: *const VisualGraph, target: []const u8) bool {
        for (g.slice()) |*st| {
            if (std.mem.eql(u8, st.id.get(), target)) return true;
        }
        return false;
    }

    const Terminal = enum { done, block };

    fn parse_terminal(target: []const u8) ?Terminal {
        return std.meta.stringToEnum(Terminal, target);
    }

    pub fn is_terminal(target: []const u8) bool {
        return target.len == 0 or parse_terminal(target) != null;
    }

    /// Live graph validation matching `validateWorkflowGraph` in ymir-workbench-v2.html.
    pub fn validate(g: *const VisualGraph, out: *[DIAG_MAX]Diag) []const Diag {
        var count: usize = 0;
        if (g.stage_count == 0) {
            out[0] = .{ .message = .of("Workflow has no stages") };
            return out[0..1];
        }
        const entry = g.entry.get();
        if (entry.len > 0 and !g.has_stage_id(entry) and count < DIAG_MAX) {
            var buf: [128]u8 = undefined;
            const msg = std.mem.print(
                &buf,
                "Dangling .entry = \"{s}\" (stage not found)",
                .{entry},
            ) catch "Dangling .entry";
            out[count] = .{ .stage_idx = 0, .message = .of(msg) };
            count += 1;
        }
        for (g.slice(), 0..) |*st, idx| {
            const sid = st.id.get();
            if (sid.len == 0 and count < DIAG_MAX) {
                out[count] = .{ .stage_idx = idx, .message = .of("Stage has an empty .id") };
                count += 1;
            }
            for (g.slice()[0..idx]) |*earlier| {
                if (sid.len > 0 and std.mem.eql(u8, earlier.id.get(), sid) and count < DIAG_MAX) {
                    var buf: [128]u8 = undefined;
                    const msg = std.mem.print(
                        &buf,
                        "Duplicate stage .id = \"{s}\"",
                        .{sid},
                    ) catch "Duplicate stage id";
                    out[count] = .{ .stage_idx = idx, .message = .of(msg) };
                    count += 1;
                    break;
                }
            }
            const ok_to = st.on_ok.get();
            if (!is_terminal(ok_to) and !g.has_stage_id(ok_to) and count < DIAG_MAX) {
                var buf: [128]u8 = undefined;
                const msg = std.mem.print(
                    &buf,
                    "Stage \"{s}\" has dangling .on_ok = \"{s}\"",
                    .{ sid, ok_to },
                ) catch "Dangling .on_ok";
                out[count] = .{ .stage_idx = idx, .message = .of(msg) };
                count += 1;
            }
            const fail_to = st.on_fail.get();
            if (!is_terminal(fail_to) and !g.has_stage_id(fail_to) and count < DIAG_MAX) {
                var buf: [128]u8 = undefined;
                const msg = std.mem.print(
                    &buf,
                    "Stage \"{s}\" has dangling .on_fail = \"{s}\"",
                    .{ sid, fail_to },
                ) catch "Dangling .on_fail";
                out[count] = .{ .stage_idx = idx, .message = .of(msg) };
                count += 1;
            }
        }
        return out[0..count];
    }

    /// Generates strict, server-valid Ymir `WorkflowSpec` `.zon` source from the visual graph.
    pub fn build_zon(g: *const VisualGraph, name: []const u8, buf: []u8) []const u8 {
        var out: std.ArrayList(u8) = .initBuffer(buf);
        const wf_name = if (name.len > 0) name else "custom_workflow";
        append_str(&out, ".{\n");
        append_field_str(&out, "    .name = ", wf_name);
        if (g.description.len > 0) {
            append_field_str(&out, "    .description = ", g.description.get());
        }
        if (g.when.len > 0) {
            append_field_str(&out, "    .when = ", g.when.get());
        }
        if (g.tag_count > 0) {
            append_str(&out, "    .tags = .{");
            for (g.tags[0..g.tag_count], 0..) |*tag, ti| {
                append_str(&out, if (ti == 0) " " else ", ");
                append_quoted(&out, tag.get());
            }
            append_str(&out, " },\n");
        }
        if (g.input_count > 0) {
            append_str(&out, "    .inputs = .{\n");
            for (g.inputs[0..g.input_count]) |*inp| {
                append_str(&out, "        .{ .name = ");
                append_quoted(&out, inp.name.get());
                if (inp.description.len > 0) {
                    append_str(&out, ", .description = ");
                    append_quoted(&out, inp.description.get());
                }
                if (inp.required) {
                    append_str(&out, ", .required = true");
                }
                append_str(&out, " },\n");
            }
            append_str(&out, "    },\n");
        }
        var rev_buf: [40]u8 = undefined;
        const rev_line = std.mem.print(
            &rev_buf,
            "    .max_revisions = {d},\n",
            .{g.max_revisions},
        ) catch "";
        append_str(&out, rev_line);
        if (g.entry.len > 0) {
            append_field_str(&out, "    .entry = ", g.entry.get());
        } else if (g.stage_count > 0) {
            append_field_str(&out, "    .entry = ", g.stages[0].id.get());
        }
        if (!g.workflow_icon.eql(.inherit)) {
            append_str(&out, "    // ui.workflow_icon = \"");
            append_str(&out, g.workflow_icon.id());
            append_str(&out, "\"\n");
        }
        append_str(&out, "    .stages = .{\n");
        for (g.slice()) |*st| {
            append_str(&out, "        .{\n");
            const sid = if (st.id.len > 0) st.id.get() else "stage";
            append_field_str(&out, "            .id = ", sid);
            append_str(&out, "            .kind = .");
            append_str(&out, st.kind.label());
            append_str(&out, ",\n");
            if (!st.icon.eql(.inherit)) {
                append_str(&out, "            // ui.icon = \"");
                append_str(&out, st.icon.id());
                append_str(&out, "\"\n");
            }
            switch (st.kind) {
                .agent => {
                    append_str(&out, "            .role = .");
                    append_str(&out, st.role.label());
                    append_str(&out, ",\n");
                    const task_text = if (st.task.len > 0)
                        st.task.get()
                    else
                        "Execute stage task for {task}";
                    append_field_str(&out, "            .task = ", task_text);
                    if (st.of.len > 0) {
                        append_field_str(&out, "            .of = ", st.of.get());
                    }
                    if (st.model.len > 0) {
                        append_field_str(&out, "            .model = ", st.model.get());
                    }
                    if (st.has_effort) {
                        append_str(&out, "            .effort = .");
                        append_str(&out, st.effort.label());
                        append_str(&out, ",\n");
                    }
                    if (st.has_worktree) {
                        const wt = if (st.worktree)
                            "            .worktree = true,\n"
                        else
                            "            .worktree = false,\n";
                        append_str(&out, wt);
                    }
                    if (st.skill_count > 0) {
                        append_str(&out, "            .skills = .{");
                        for (st.skills[0..st.skill_count], 0..) |*sk, si| {
                            append_str(&out, if (si == 0) " " else ", ");
                            append_quoted(&out, sk.get());
                        }
                        append_str(&out, " },\n");
                    }
                    if (st.command_count > 0) {
                        append_str(&out, "            .commands = .{");
                        for (st.commands[0..st.command_count], 0..) |*cm, ci| {
                            append_str(&out, if (ci == 0) " " else ", ");
                            append_quoted(&out, cm.get());
                        }
                        append_str(&out, " },\n");
                    }
                },
                .check => {
                    if (st.of.len > 0) {
                        append_field_str(&out, "            .of = ", st.of.get());
                    }
                },
                .gate => {
                    const q_text = if (st.question.len > 0)
                        st.question.get()
                    else
                        "Approve stage outcome?";
                    append_field_str(&out, "            .question = ", q_text);
                    const appr = if (st.approve.len > 0) st.approve.get() else "approve";
                    append_field_str(&out, "            .approve = ", appr);
                    if (st.option_count > 0) {
                        append_str(&out, "            .options = .{");
                        for (st.options[0..st.option_count], 0..) |*opt, oi| {
                            append_str(&out, if (oi == 0) " " else ", ");
                            append_quoted(&out, opt.get());
                        }
                        append_str(&out, " },\n");
                    } else {
                        append_str(
                            &out,
                            "            .options = .{ \"approve\", \"revise\", \"block\" },\n",
                        );
                    }
                },
                .parallel => {
                    append_str(&out, "            .policy = .");
                    append_str(&out, st.policy.label());
                    append_str(&out, ",\n");
                    append_str(&out, "            .branches = .{\n");
                    if (st.branch_count > 0) {
                        for (st.branches_slice()) |*br| {
                            append_branch(&out, br);
                        }
                    } else {
                        const fallback: VisualBranch = .{
                            .id = .of("worker_a"),
                            .role = st.role,
                            .task = if (st.task.len > 0)
                                st.task
                            else
                                Buf(TEXT_BYTES_MAX).of("Execute parallel task for {task}"),
                            .effort = .high,
                            .worktree = true,
                        };
                        append_branch(&out, &fallback);
                    }
                    append_str(&out, "            },\n");
                },
                .workflow => {
                    const wf_ref = if (st.workflow_ref.len > 0)
                        st.workflow_ref.get()
                    else if (st.task.len > 0)
                        st.task.get()
                    else
                        "zig_lane";
                    append_field_str(&out, "            .workflow = ", wf_ref);
                },
            }
            if (st.on_ok.len > 0) {
                append_field_str(&out, "            .on_ok = ", st.on_ok.get());
            }
            if (st.on_fail.len > 0) {
                append_field_str(&out, "            .on_fail = ", st.on_fail.get());
            }
            append_str(&out, "        },\n");
        }
        append_str(&out, "    },\n");
        append_str(&out, "}\n");
        return out.items;
    }
};

// Strict mirror of `server/src/workflow/zon_workflow.zig` for client-side `.zon` parsing & tests.
const ZonStageKind = enum { agent, workflow, check, gate, parallel, script, loop };
const ZonPromptMode = enum { append, replace };

const ZonInputSpec = struct {
    name: []const u8,
    description: []const u8 = "",
    required: bool = false,
    default: ?[]const u8 = null,
    example: ?[]const u8 = null,
};

const ZonAgentDefaults = struct {
    model: ?[]const u8 = null,
    effort: ?StageEffort = null,
    worktree: ?bool = null,
    specialization: ?[]const u8 = null,
    instructions: ?[]const u8 = null,
    commands: []const []const u8 = &.{},
    skills: []const []const u8 = &.{},

    fn has_any(d: ZonAgentDefaults) bool {
        return d.model != null or d.effort != null or d.worktree != null or
            d.specialization != null or d.instructions != null or
            d.commands.len > 0 or d.skills.len > 0;
    }
};

const ZonParallelBranch = struct {
    id: []const u8,
    role: ?StageRole = null,
    task: ?[]const u8 = null,
    workflow: ?[]const u8 = null,
    args: ?[]const u8 = null,
    model: ?[]const u8 = null,
    effort: ?StageEffort = null,
    worktree: ?bool = null,
    target: ?[]const u8 = null,
    specialization: ?[]const u8 = null,
    instructions: ?[]const u8 = null,
    prompt_mode: ZonPromptMode = .append,
    commands: []const []const u8 = &.{},
    skills: []const []const u8 = &.{},
};

const ZonStageSpec = struct {
    id: []const u8,
    kind: ZonStageKind,
    role: ?StageRole = null,
    task: ?[]const u8 = null,
    of: ?[]const u8 = null,
    model: ?[]const u8 = null,
    effort: ?StageEffort = null,
    worktree: ?bool = null,
    workflow: ?[]const u8 = null,
    args: ?[]const u8 = null,
    target: ?[]const u8 = null,
    specialization: ?[]const u8 = null,
    instructions: ?[]const u8 = null,
    prompt_mode: ZonPromptMode = .append,
    commands: []const []const u8 = &.{},
    skills: []const []const u8 = &.{},
    question: ?[]const u8 = null,
    options: []const []const u8 = &.{},
    approve: ?[]const u8 = null,
    branches: []const ZonParallelBranch = &.{},
    policy: ParallelPolicy = .all_ok,
    cancel_losers: bool = false,
    timeout_ms: ?u64 = null,
    script: ?[]const u8 = null,
    before: ?[]const u8 = null,
    validate: ?[]const u8 = null,
    next: ?[]const u8 = null,
    foreach: ?[]const u8 = null,
    while_expr: ?[]const u8 = null,
    until_expr: ?[]const u8 = null,
    max_iterations: ?u32 = null,
    on_ok: []const u8 = "done",
    on_fail: []const u8 = "block",
};

const ZonWorkflowSpec = struct {
    name: ?[]const u8 = null,
    description: []const u8 = "",
    when: []const u8 = "",
    tags: []const []const u8 = &.{},
    inputs: []const ZonInputSpec = &.{},
    agent_defaults: ZonAgentDefaults = .{},
    callbacks: ?[]const u8 = null,
    target: ?[]const u8 = null,
    @"inline": bool = false,
    max_revisions: u32 = 2,
    entry: ?[]const u8 = null,
    stages: []const ZonStageSpec,
};

fn append_branch(out: *std.ArrayList(u8), br: *const VisualBranch) void {
    append_str(out, "                .{\n");
    const bid = if (br.id.len > 0) br.id.get() else "worker";
    append_field_str(out, "                    .id = ", bid);
    if (br.workflow_ref.len > 0) {
        append_field_str(out, "                    .workflow = ", br.workflow_ref.get());
    } else {
        append_str(out, "                    .role = .");
        append_str(out, br.role.label());
        append_str(out, ",\n");
        const btask = if (br.task.len > 0)
            br.task.get()
        else
            "Execute parallel task for {task}";
        append_field_str(out, "                    .task = ", btask);
    }
    if (br.model.len > 0) {
        append_field_str(out, "                    .model = ", br.model.get());
    }
    if (br.effort) |eff| {
        append_str(out, "                    .effort = .");
        append_str(out, eff.label());
        append_str(out, ",\n");
    }
    if (br.worktree) |wt| {
        append_str(out, if (wt)
            "                    .worktree = true,\n"
        else
            "                    .worktree = false,\n");
    }
    append_str(out, "                },\n");
}

fn append_str(out: *std.ArrayList(u8), s: []const u8) void {
    const avail = out.capacity - out.items.len;
    out.appendSliceAssumeCapacity(s[0..@min(s.len, avail)]);
}

fn append_quoted(out: *std.ArrayList(u8), val: []const u8) void {
    append_str(out, "\"");
    for (val) |c| {
        switch (c) {
            '"' => append_str(out, "\\\""),
            '\\' => append_str(out, "\\\\"),
            '\n' => append_str(out, "\\n"),
            '\t' => append_str(out, "\\t"),
            '\r' => {},
            0x00...0x08, 0x0b...0x0c, 0x0e...0x1f, 0x7f => {
                var esc: [4]u8 = undefined;
                if (std.mem.print(&esc, "\\x{x:0>2}", .{c})) |s| {
                    append_str(out, s);
                } else |_| {}
            },
            else => if (out.items.len < out.capacity) out.appendAssumeCapacity(c),
        }
    }
    append_str(out, "\"");
}

fn append_field_str(out: *std.ArrayList(u8), prefix: []const u8, val: []const u8) void {
    append_str(out, prefix);
    append_quoted(out, val);
    append_str(out, ",\n");
}

test "visual_graph: all templates build strict server-valid WorkflowSpec zon" {
    const testing = std.testing;
    const gpa = testing.allocator;

    for (std.enums.values(TemplateKind)) |tpl| {
        var g: VisualGraph = .{};
        g.seed_template(tpl, "Template test", .{ .icon = .sparkles });
        try testing.expect(g.lossless);

        var diags: [DIAG_MAX]Diag = undefined;
        try testing.expectEqual(@as(usize, 0), g.validate(&diags).len);

        var buf: [16384]u8 = undefined;
        const zon = g.build_zon("tpl_test", &buf);

        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const aa = arena.allocator();
        const src_z = try aa.dupeSentinel(u8, zon, 0);
        var diag: std.zon.parse.Diagnostics = undefined;
        const parsed = try std.zon.parse.fromSlice(ZonWorkflowSpec, .{
            .gpa = aa,
            .arena = aa,
            .source = src_z,
            .diagnostics = &diag,
            .ignore_unknown_fields = false,
        });
        try testing.expectEqual(g.stage_count, parsed.stages.len);
        for (parsed.stages) |st| {
            switch (st.kind) {
                .agent => {
                    try testing.expect(st.role != null);
                    try testing.expect(st.task != null and st.task.?.len > 0);
                },
                .check => {
                    try testing.expect(st.role == null and st.task == null);
                    try testing.expect(st.model == null and st.effort == null);
                },
                .gate => {
                    try testing.expect(st.question != null and st.question.?.len > 0);
                    try testing.expect(st.role == null and st.task == null);
                },
                .parallel => {
                    try testing.expect(st.branches.len >= 1);
                    try testing.expect(st.role == null and st.task == null and st.worktree == null);
                },
                .workflow => {
                    try testing.expect(st.workflow != null and st.workflow.?.len > 0);
                    try testing.expect(st.role == null and st.task == null);
                },
                .script, .loop => return error.UnexpectedStageKind,
            }
        }
    }

    // Dangling transition check still catches broken edges
    var g: VisualGraph = .{};
    g.seed_template(.lane, "Test lane workflow", .{ .icon = .sparkles });
    g.stages[0].on_ok = .of("missing_stage");
    var diags: [DIAG_MAX]Diag = undefined;
    try testing.expectEqual(@as(usize, 1), g.validate(&diags).len);
}

test "visual_graph: sync_from_zon preserves fields losslessly and locks unmodeled workflows" {
    const testing = std.testing;
    const gpa = testing.allocator;

    const zig_lane_src =
        \\.{
        \\    .name = "zig_lane",
        \\    .description = "Zig feature lane",
        \\    .when = "Implement a Zig change",
        \\    .tags = .{ "zig", "lane" },
        \\    .inputs = .{
        \\        .{ .name = "task", .description = "Scoped brief", .required = true },
        \\    },
        \\    .max_revisions = 2,
        \\    .entry = "implement",
        \\    .stages = .{
        \\        .{
        \\            .id = "implement",
        \\            .kind = .agent,
        \\            .role = .code,
        \\            .worktree = true,
        \\            .task = "Implement surgically: {task}",
        \\            .on_ok = "verify",
        \\            .on_fail = "block",
        \\        },
        \\        .{
        \\            .id = "verify",
        \\            .kind = .check,
        \\            .of = "implement",
        \\            .on_ok = "done",
        \\            .on_fail = "implement",
        \\        },
        \\    },
        \\}
    ;

    var g: VisualGraph = .{};
    try testing.expect(g.sync_from_zon(gpa, zig_lane_src));
    try testing.expect(g.lossless);
    try testing.expectEqualStrings("Zig feature lane", g.description.get());
    try testing.expectEqualStrings("Implement a Zig change", g.when.get());
    try testing.expectEqual(@as(usize, 2), g.tag_count);
    try testing.expectEqual(@as(usize, 1), g.input_count);
    try testing.expectEqualStrings("Implement surgically: {task}", g.stages[0].task.get());
    try testing.expectEqualStrings("implement", g.stages[1].of.get());

    var buf: [16384]u8 = undefined;
    const rebuilt = g.build_zon("zig_lane", &buf);
    try testing.expect(std.mem.find(u8, rebuilt, "Implement surgically: {task}") != null);
    try testing.expect(std.mem.find(u8, rebuilt, ".of = \"implement\"") != null);
    try testing.expect(std.mem.find(u8, rebuilt, ".tags = .{ \"zig\", \"lane\" }") != null);
    try testing.expect(std.mem.find(u8, rebuilt, ".when = \"Implement a Zig change\"") != null);

    // Advanced workflow with callbacks marks lossless=false so visual board cannot wipe it
    const with_cb =
        \\.{
        \\    .name = "advanced",
        \\    .callbacks = "advanced_cb.lua",
        \\    .entry = "work",
        \\    .stages = .{
        \\        .{
        \\            .id = "work",
        \\            .kind = .agent,
        \\            .role = .code,
        \\            .task = "Run task",
        \\        },
        \\    },
        \\}
    ;
    var g2: VisualGraph = .{};
    try testing.expect(g2.sync_from_zon(gpa, with_cb));
    try testing.expect(!g2.lossless);
}
