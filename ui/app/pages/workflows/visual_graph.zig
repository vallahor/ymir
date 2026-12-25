//! Visual Workflow Graph model, template presets, live validation, and `.zon` source builder
//! for the Workbench v2 Workflows Studio.
const std = @import("std");
const ymir_client = @import("ymir_client");
const icon_picker = @import("../settings/icon_picker.zig");

const wire = ymir_client.wire;

pub const STAGES_MAX = 16;
pub const DIAG_MAX = 16;
pub const ID_BYTES_MAX = 48;
pub const TEXT_BYTES_MAX = 192;
pub const MODEL_BYTES_MAX = 64;

pub const SplitMode = enum(u8) { graph, split, code };
pub const InspectorTab = enum(u8) { stage, prompt, routing };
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
            .lane => "plan → code → review → merge gate",
            .fanout => "split → parallel workers → synthesize",
            .review => "diff check → audit → verdict gate",
            .custom => "single starter agent stage",
        };
    }
};

pub const StageKind = enum(u8) {
    agent,
    check,
    gate,
    fanout,
    subworkflow,

    pub fn label(kind: StageKind) []const u8 {
        return @tagName(kind);
    }

    pub fn from_wire(kind: wire.WorkflowStageKind) StageKind {
        return switch (kind) {
            .agent, .loop => .agent,
            .check, .script => .check,
            .gate => .gate,
            .parallel => .fanout,
            .workflow => .subworkflow,
        };
    }
};

pub const StageRole = enum(u8) {
    code,
    review,
    plan,
    explore,
    oracle,

    pub fn label(role: StageRole) []const u8 {
        return @tagName(role);
    }

    pub fn parse(raw: []const u8) StageRole {
        return std.meta.stringToEnum(StageRole, raw) orelse .code;
    }
};

pub const StageEffort = enum(u8) {
    low,
    medium,
    high,
    xhigh,

    pub fn label(effort: StageEffort) []const u8 {
        return @tagName(effort);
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

        pub fn get(self: *const Self) []const u8 {
            return self.bytes[0..self.len];
        }
    };
}

pub const VisualStage = struct {
    id: Buf(ID_BYTES_MAX) = .{},
    kind: StageKind = .agent,
    role: StageRole = .code,
    model: Buf(MODEL_BYTES_MAX) = .{},
    effort: StageEffort = .high,
    worktree: bool = true,
    task: Buf(TEXT_BYTES_MAX) = .{},
    question: Buf(TEXT_BYTES_MAX) = .{},
    approve: Buf(ID_BYTES_MAX) = Buf(ID_BYTES_MAX).of("approve"),
    on_ok: Buf(ID_BYTES_MAX) = Buf(ID_BYTES_MAX).of("done"),
    on_fail: Buf(ID_BYTES_MAX) = Buf(ID_BYTES_MAX).of("block"),
    icon: icon_picker.Choice = .inherit,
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
    max_revisions: u8 = 2,
    workflow_icon: icon_picker.Choice = .inherit,

    selected: usize = 0,
    split_mode: SplitMode = .split,
    inspector_tab: InspectorTab = .stage,
    zoom_pct: u16 = 100,
    pan_x: i32 = 0,
    pan_y: i32 = 0,
    sidebar_filter: Buf(64) = .{},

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

    pub fn reset_camera(g: *VisualGraph) void {
        g.zoom_pct = 100;
        g.pan_x = 0;
        g.pan_y = 0;
    }

    pub fn zoom_step(g: *VisualGraph, delta: i16) void {
        const next: i32 = @as(i32, g.zoom_pct) + delta;
        g.zoom_pct = @intCast(std.math.clamp(next, 60, 150));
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
        g.workflow_icon = wf_icon;
        g.max_revisions = 2;

        switch (template) {
            .lane => {
                g.entry = .of("plan");
                g.push_stage(.{
                    .id = .of("plan"),
                    .kind = .agent,
                    .role = .plan,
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
                    .task = .of("Implement the changes according to {prev}"),
                    .on_ok = .of("check"),
                    .on_fail = .of("block"),
                    .icon = .{ .icon = .hammer },
                });
                g.push_stage(.{
                    .id = .of("check"),
                    .kind = .check,
                    .role = .code,
                    .effort = .low,
                    .worktree = true,
                    .task = .of("zig build check"),
                    .on_ok = .of("review"),
                    .on_fail = .of("code"),
                    .icon = .{ .icon = .circle_check },
                });
                g.push_stage(.{
                    .id = .of("review"),
                    .kind = .agent,
                    .role = .review,
                    .effort = .high,
                    .worktree = true,
                    .task = .of("Review diff against brief and verify acceptance criteria"),
                    .on_ok = .of("merge_gate"),
                    .on_fail = .of("code"),
                    .icon = .{ .icon = .git_pull_request },
                });
                g.push_stage(.{
                    .id = .of("merge_gate"),
                    .kind = .gate,
                    .role = .review,
                    .effort = .low,
                    .worktree = false,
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
                    .role = .plan,
                    .effort = .medium,
                    .worktree = false,
                    .task = .of("Decompose {task} into disjoint parallel workstreams"),
                    .on_ok = .of("workers"),
                    .on_fail = .of("block"),
                    .icon = .{ .icon = .layers },
                });
                g.push_stage(.{
                    .id = .of("workers"),
                    .kind = .fanout,
                    .role = .code,
                    .effort = .high,
                    .worktree = true,
                    .task = .of("Execute workstream {item} in an isolated worktree"),
                    .on_ok = .of("synthesize"),
                    .on_fail = .of("block"),
                    .icon = .{ .icon = .zap },
                });
                g.push_stage(.{
                    .id = .of("synthesize"),
                    .kind = .agent,
                    .role = .review,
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
                    .role = .code,
                    .effort = .low,
                    .worktree = false,
                    .task = .of("zig build diff_lint"),
                    .on_ok = .of("audit"),
                    .on_fail = .of("block"),
                    .icon = .{ .icon = .circle_check },
                });
                g.push_stage(.{
                    .id = .of("audit"),
                    .kind = .agent,
                    .role = .review,
                    .effort = .xhigh,
                    .worktree = false,
                    .task = .of("Audit changes for correctness, safety, and missing tests"),
                    .on_ok = .of("verdict"),
                    .on_fail = .of("block"),
                    .icon = .{ .icon = .shield },
                });
                g.push_stage(.{
                    .id = .of("verdict"),
                    .kind = .gate,
                    .role = .review,
                    .effort = .low,
                    .worktree = false,
                    .question = .of("Accept review verdict?"),
                    .approve = .of("approve"),
                    .on_ok = .of("done"),
                    .on_fail = .of("block"),
                    .icon = .{ .icon = .lock },
                });
            },
            .custom => {
                g.entry = .of("run");
                g.push_stage(.{
                    .id = .of("run"),
                    .kind = .agent,
                    .role = .code,
                    .effort = .high,
                    .worktree = true,
                    .task = .of("Complete {task}"),
                    .on_ok = .of("done"),
                    .on_fail = .of("block"),
                    .icon = .{ .icon = .bot },
                });
            },
        }
    }

    fn push_stage(g: *VisualGraph, stage: VisualStage) void {
        if (g.stage_count >= STAGES_MAX) return;
        g.stages[g.stage_count] = stage;
        g.stage_count += 1;
    }

    pub fn sync_from_wire(g: *VisualGraph, wire_graph: *const wire.WorkflowGraph) void {
        g.stage_count = 0;
        g.entry = .of(wire_graph.entry);
        for (wire_graph.stages) |stage| {
            if (g.stage_count >= STAGES_MAX) break;
            var vs: VisualStage = .{
                .id = .of(stage.id),
                .kind = StageKind.from_wire(stage.kind),
                .role = StageRole.parse(stage.role),
                .worktree = stage.kind == .agent or stage.kind == .parallel,
            };
            // Resolve outgoing edges for this stage.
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
        if (g.stage_count > 0) {
            const prev = &g.stages[g.stage_count - 1];
            const prev_ok = prev.on_ok.get();
            if (prev_ok.len == 0 or parse_terminal(prev_ok) == .done) {
                prev.on_ok = .of(unique_id);
            }
        } else {
            g.entry = .of(unique_id);
        }
        var stage: VisualStage = .{
            .id = .of(unique_id),
            .kind = kind,
            .role = switch (kind) {
                .gate => .review,
                .agent, .fanout => .code,
                .check, .subworkflow => .code,
            },
            .effort = if (kind == .check or kind == .gate) .low else .high,
            .worktree = kind == .agent or kind == .fanout,
            .on_ok = .of("done"),
            .on_fail = .of("block"),
        };
        switch (kind) {
            .agent => stage.task = .of("Execute stage task for {task}"),
            .check => stage.task = .of("zig build check"),
            .gate => {
                stage.question = .of("Approve stage outcome?");
                stage.approve = .of("approve");
            },
            .fanout => stage.task = .of("Run parallel item {item}"),
            .subworkflow => stage.task = .of("lane"),
        }
        g.stages[g.stage_count] = stage;
        g.selected = g.stage_count;
        g.stage_count += 1;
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
            // Duplicate ID check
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

    /// Generates valid Ymir `WorkflowSpec` `.zon` source from the visual graph.
    pub fn build_zon(g: *const VisualGraph, name: []const u8, buf: []u8) []const u8 {
        var out: std.ArrayList(u8) = .initBuffer(buf);
        const wf_name = if (name.len > 0) name else "custom_workflow";
        append_str(&out, ".{\n");
        append_field_str(&out, "    .name = ", wf_name);
        if (g.description.len > 0) {
            append_field_str(&out, "    .description = ", g.description.get());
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
                    if (st.task.len > 0) {
                        append_field_str(&out, "            .task = ", st.task.get());
                    }
                    if (st.model.len > 0) {
                        append_field_str(&out, "            .model = ", st.model.get());
                    }
                    append_str(&out, "            .effort = .");
                    append_str(&out, st.effort.label());
                    append_str(&out, ",\n");
                    const wt = if (st.worktree)
                        "            .worktree = true,\n"
                    else
                        "            .worktree = false,\n";
                    append_str(&out, wt);
                },
                .check => {
                    if (st.task.len > 0) {
                        append_field_str(&out, "            .command = ", st.task.get());
                    }
                },
                .gate => {
                    if (st.question.len > 0) {
                        append_field_str(&out, "            .question = ", st.question.get());
                    }
                    const appr = if (st.approve.len > 0) st.approve.get() else "approve";
                    append_field_str(&out, "            .approve = ", appr);
                    append_str(
                        &out,
                        "            .options = .{ \"approve\", \"revise\", \"block\" },\n",
                    );
                },
                .fanout => {
                    append_str(&out, "            .role = .");
                    append_str(&out, st.role.label());
                    append_str(&out, ",\n");
                    if (st.task.len > 0) {
                        append_field_str(&out, "            .task = ", st.task.get());
                    }
                    append_str(&out, "            .worktree = true,\n");
                },
                .subworkflow => {
                    if (st.task.len > 0) {
                        append_field_str(&out, "            .workflow = ", st.task.get());
                    }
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

fn append_str(out: *std.ArrayList(u8), s: []const u8) void {
    const avail = out.capacity - out.items.len;
    out.appendSliceAssumeCapacity(s[0..@min(s.len, avail)]);
}

fn append_field_str(out: *std.ArrayList(u8), prefix: []const u8, val: []const u8) void {
    append_str(out, prefix);
    append_str(out, "\"");
    for (val) |c| {
        switch (c) {
            '"' => append_str(out, "\\\""),
            '\\' => append_str(out, "\\\\"),
            '\n' => append_str(out, "\\n"),
            '\r' => {},
            else => if (out.items.len < out.capacity) out.appendAssumeCapacity(c),
        }
    }
    append_str(out, "\",\n");
}

test "visual_graph: templates build valid zon and live validation catches dangling edges" {
    const testing = std.testing;
    var g: VisualGraph = .{};
    g.seed_template(.lane, "Test lane workflow", .{ .icon = .sparkles });
    try testing.expectEqual(@as(usize, 5), g.stage_count);

    var diags: [DIAG_MAX]Diag = undefined;
    try testing.expectEqual(@as(usize, 0), g.validate(&diags).len);

    var buf: [8192]u8 = undefined;
    const zon = g.build_zon("my_lane", &buf);
    try testing.expect(std.mem.find(u8, zon, ".name = \"my_lane\"") != null);
    try testing.expect(std.mem.find(u8, zon, ".entry = \"plan\"") != null);
    try testing.expect(std.mem.find(u8, zon, "// ui.workflow_icon = \"sparkles\"") != null);
    try testing.expect(std.mem.find(u8, zon, ".id = \"merge_gate\"") != null);

    // Introduce dangling on_ok target and verify live validation reports it
    g.stages[0].on_ok = .of("missing_stage");
    const found = g.validate(&diags);
    try testing.expectEqual(@as(usize, 1), found.len);
    try testing.expect(std.mem.find(u8, found[0].message.get(), "missing_stage") != null);

    // Add, reorder, and delete stage
    try testing.expect(g.add_stage(.fanout));
    try testing.expectEqual(@as(usize, 6), g.stage_count);
    try testing.expect(g.reorder_stage(5, -1));
    try testing.expectEqual(@as(usize, 4), g.selected);
    try testing.expect(g.delete_stage(4));
    try testing.expectEqual(@as(usize, 5), g.stage_count);
}
