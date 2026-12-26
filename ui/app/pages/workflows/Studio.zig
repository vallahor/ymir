//! Workflows Studio state: the catalog, the `.zon` builder and the workflow runs. It draws nothing
//! and has no link: `take_call` gives the next request, and `receive` takes the reply to it.
const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
pub const visual_graph = @import("visual_graph.zig");

const wire = ymir_client.wire;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const TextBuffer = titan.TextField.TextBuffer;

const Studio = @This();

pub const SOURCE_BYTES_MAX = titan.Editor.BYTES_MAX;
/// The limit of the host for the name of a workflow file.
pub const NAME_BYTES_MAX = 64;
pub const RUN_ID_BYTES_MAX = 128;
pub const NOTE_BYTES_MAX = 1024;
pub const QUERY_BYTES_MAX = 128;
pub const MODEL_BYTES_MAX = 128;
pub const INPUT_BYTES_MAX = 4096;
pub const INPUTS_MAX = 32;
pub const RUNS_MAX = 64;
/// The source is checked when the typing stops for this long.
pub const VALIDATE_DELAY_MS = 300;
const NOTICE_BYTES_MAX = 512;
const BAD_REPLY = "The host sent a reply that this client cannot read";
const LOST_REPLY = "The connection to the host was lost before its reply";

pub const StudioTab = enum { catalog, builder, runs };

/// What a request is for. `workflow/get` serves two: the source of a file and the graph of a run.
pub const Op = enum(u8) {
    catalog,
    open,
    run,
    validate,
    save,
    start,
    control,

    pub fn method(op: Op) wire.WorkflowMethod {
        return switch (op) {
            .catalog => .@"workflow/catalog",
            .open, .run => .@"workflow/get",
            .validate => .@"workflow/validate",
            .save => .@"workflow/save",
            .start => .@"workflow/start",
            .control => .@"workflow/control",
        };
    }
};

pub const Call = union(Op) {
    catalog: wire.WorkflowCatalogParams,
    open: wire.WorkflowGetParams,
    run: wire.WorkflowGetParams,
    validate: wire.WorkflowValidateParams,
    save: wire.WorkflowSaveParams,
    start: wire.WorkflowStartParams,
    control: wire.WorkflowControlParams,
};

/// The project and the open session that the requests are for.
pub const Where = struct {
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
    session: ?[]const u8 = null,
};

/// A short text with its own bytes.
pub fn Text(comptime bytes_max: u32) type {
    return struct {
        bytes: [bytes_max]u8 = undefined,
        len: u32 = 0,

        const Self = @This();

        /// A longer text is cut.
        pub fn of(value: []const u8) Self {
            var next: Self = .{};
            next.len = @intCast(@min(value.len, bytes_max));
            @memcpy(next.bytes[0..next.len], value[0..next.len]);
            return next;
        }

        pub fn get(own: *const Self) []const u8 {
            return own.bytes[0..own.len];
        }
    };
}

/// A decoded value and the memory that its strings live in.
fn Kept(comptime T: type) type {
    return struct {
        arena: ArenaAllocator,
        value: T,

        fn replace(slot: *?@This(), next: ?@This()) void {
            if (slot.*) |*old| old.arena.deinit();
            slot.* = next;
        }
    };
}

pub const Notice = struct {
    color: titan.command.ColorToken = .muted,
    text: Text(NOTICE_BYTES_MAX) = .{},
};

/// The inputs and the options of the workflow that the user is about to start.
pub const Form = struct {
    arena: ArenaAllocator,
    name: []const u8,
    tier: wire.WorkflowTier,
    inputs: []const wire.WorkflowInput,
    values: []TextBuffer,
    model: Text(MODEL_BYTES_MAX) = .{},
    /// 0: the default; else the tag of `wire.SubagentEffort` plus one.
    effort: u32 = 0,

    pub fn missing_input(form: *const Form) ?[]const u8 {
        for (form.inputs, form.values) |input, *value| {
            if (is_missing(input, value.text())) return input.name;
        }
        return null;
    }
};

/// A required input with a default can stay empty: the host fills it in.
pub fn is_missing(input: wire.WorkflowInput, value: []const u8) bool {
    if (!input.required or input.default != null) return false;
    return std.mem.trim(u8, value, " \t\r\n").len == 0;
}

pub const Builder = struct {
    /// Its bytes are allocated when the first file opens, and stay until `deinit`.
    source: TextBuffer = .{ .bytes = &.{} },
    name: Text(NAME_BYTES_MAX) = .{},
    /// The file that `source` came from or was saved to.
    opened: Text(NAME_BYTES_MAX) = .{},
    tier: wire.WorkflowTier = .project,
    format: wire.WorkflowFormat = .zon,
    loaded: bool = false,
    /// Seeds the starter template on the very first fresh open before any file is loaded or closed.
    auto_seed_starter: bool = true,
    saved_version: u64 = 0,
    validated_version: u64 = 0,
    validate_at_ms: u64 = 0,
    /// The last result with a graph.
    valid: ?Kept(wire.WorkflowValidateResult) = null,
    /// The result of a later source that has no graph.
    broken: ?Kept(wire.WorkflowValidateResult) = null,
    /// The file that the next `open` request reads.
    want_name: Text(NAME_BYTES_MAX) = .{},
    want_tier: wire.WorkflowTier = .project,
    save_name: Text(NAME_BYTES_MAX) = .{},
    save_tier: wire.WorkflowTier = .project,
    save_version: u64 = 0,
    /// The tier whose file the user was told that a save replaces.
    replace_tier: ?wire.WorkflowTier = null,
    focus_source: bool = false,
    /// The page size of the last drawn source. After a change its pane is measured again.
    drawn_size: titan.metrics.Size = .{ .width = 0, .height = 0 },

    pub fn dirty(builder: *const Builder) bool {
        return builder.loaded and builder.source.version != builder.saved_version;
    }

    pub fn read_only(builder: *const Builder) bool {
        return builder.tier == .bundled or builder.format == .lua;
    }

    pub fn graph(builder: *const Builder) ?*const wire.WorkflowGraph {
        const kept = if (builder.valid) |*valid| valid else return null;
        return if (kept.value.graph) |*found| found else null;
    }

    /// The result for the newest source that the host checked.
    pub fn result(builder: *const Builder) ?*const wire.WorkflowValidateResult {
        if (builder.broken) |*broken| return &broken.value;
        return if (builder.valid) |*valid| &valid.value else null;
    }

    fn take_result(builder: *Builder, next: Kept(wire.WorkflowValidateResult)) void {
        if (next.value.graph == null) {
            return Kept(wire.WorkflowValidateResult).replace(&builder.broken, next);
        }
        Kept(wire.WorkflowValidateResult).replace(&builder.broken, null);
        Kept(wire.WorkflowValidateResult).replace(&builder.valid, next);
    }

    /// Moves the caret to the place of a diagnostic.
    pub fn go_to(builder: *Builder, line: u32, col: u32) void {
        if (line == 0) return;
        builder.source.caret_to = offset_of(builder.source.text(), line, col);
        builder.focus_source = true;
    }
};

/// The byte offset of a place that starts at line 1 and column 1, inside `source`.
pub fn offset_of(source: []const u8, line: u32, col: u32) u32 {
    var start: usize = 0;
    var current: u32 = 1;
    while (current < line) : (current += 1) {
        start = (std.mem.findScalarPos(u8, source, start, '\n') orelse break) + 1;
    }
    const end = std.mem.findScalarPos(u8, source, start, '\n') orelse source.len;
    var at = @min(start + (@max(col, 1) - 1), end);
    while (at > start and at < source.len and source[at] & 0xc0 == 0x80) at -= 1;
    return @intCast(at);
}

pub const Run = struct {
    id: Text(RUN_ID_BYTES_MAX),
    name: Text(NAME_BYTES_MAX) = .{},
    /// Null: a state that this client does not know.
    state: ?wire.WorkflowRunState = null,
    started_ms: i64 = 0,
    ended_ms: i64 = 0,
    graph: ?Kept(wire.WorkflowGraphSnapshot) = null,
    /// When `graph` came, on the wall clock.
    graph_ms: i64 = 0,

    pub fn snapshot(run: *const Run) ?*const wire.WorkflowGraphSnapshot {
        return if (run.graph) |*kept| &kept.value else null;
    }

    pub fn active(run: *const Run) bool {
        return is_active(run.state orelse return false);
    }

    /// The time from the start; it goes on between two snapshots of a run that works.
    pub fn elapsed_ms(run: *const Run, now_ms: i64) ?i64 {
        if (run.snapshot()) |graph| return graph.elapsed_ms + run.since_graph_ms(now_ms);
        if (run.started_ms <= 0) return null;
        if (run.ended_ms > 0) return @max(0, run.ended_ms - run.started_ms);
        return if (run.active()) @max(0, now_ms - run.started_ms) else null;
    }

    pub fn since_graph_ms(run: *const Run, now_ms: i64) i64 {
        if (!run.active() or run.state == .paused) return 0;
        return @max(0, now_ms - run.graph_ms);
    }

    fn set_graph(run: *Run, kept: Kept(wire.WorkflowGraphSnapshot), now_ms: i64) void {
        Kept(wire.WorkflowGraphSnapshot).replace(&run.graph, kept);
        run.graph_ms = now_ms;
        run.state = kept.value.state;
        if (kept.value.workflow_name.len > 0) run.name = .of(kept.value.workflow_name);
    }

    fn newer(_: void, a: Run, b: Run) bool {
        return a.started_ms > b.started_ms;
    }
};

pub fn is_active(state: wire.WorkflowRunState) bool {
    return switch (state) {
        .queued, .running, .sleeping, .paused => true,
        .done, .failed, .cancelled, .died => false,
    };
}

open: bool = false,
popped: bool = false,
tab: StudioTab = .builder,
notice: Notice = .{},
wanted: std.EnumSet(Op) = .empty,
/// The request id of each operation that waits for its reply; 0: none.
in_flight: std.EnumArray(Op, i64) = .initFill(0),

catalog: ?Kept(wire.WorkflowCatalogResult) = null,
/// Workflow name waiting for the next `.catalog` reply to resolve its tier and open it.
pending_open: Text(NAME_BYTES_MAX) = .{},
query: Text(QUERY_BYTES_MAX) = .{},
/// 0: every tier; else the tag of `wire.WorkflowTier` plus one.
tier_filter: u32 = 0,
form: ?Form = null,

builder: Builder = .{},
visual: visual_graph.VisualGraph = .{},
/// Last `builder.source.version` written by `apply_visual_to_source`; null after open/manual edits.
visual_source_version: ?u64 = null,

/// The newest first.
runs: std.ArrayList(Run) = .empty,
selected_run: Text(RUN_ID_BYTES_MAX) = .{},
gate_note: Text(NOTE_BYTES_MAX) = .{},
control_run: Text(RUN_ID_BYTES_MAX) = .{},
control_action: wire.WorkflowControlAction = .pause,
/// The action that waits for a second press.
confirm: ?wire.WorkflowControlAction = null,

pub fn deinit(studio: *Studio, gpa: Allocator) void {
    Kept(wire.WorkflowCatalogResult).replace(&studio.catalog, null);
    studio.close_form();
    Kept(wire.WorkflowValidateResult).replace(&studio.builder.valid, null);
    Kept(wire.WorkflowValidateResult).replace(&studio.builder.broken, null);
    gpa.free(studio.builder.source.bytes);
    for (studio.runs.items) |*run| {
        Kept(wire.WorkflowGraphSnapshot).replace(&run.graph, null);
    }
    studio.runs.deinit(gpa);
    studio.* = undefined;
}

/// Opens the studio directly into the Builder shell and refreshes the catalog.
pub fn show(studio: *Studio) void {
    studio.open = true;
    studio.tab = .builder;
    studio.wanted.insert(.catalog);
}
/// Wave 3 hook: opens Workflows Studio directly on the `+ New Workflow` creation flow.
pub fn open_new_workflow(studio: *Studio) void {
    studio.show();
    studio.visual.open_create();
}

/// Writes the current `visual` graph as valid `.zon` into `builder.source`.
pub fn apply_visual_to_source(studio: *Studio, gpa: Allocator) error{OutOfMemory}!void {
    const builder = &studio.builder;
    if (builder.source.bytes.len == 0) {
        builder.source.bytes = try gpa.alloc(u8, SOURCE_BYTES_MAX);
    }
    const zon_buf = try gpa.alloc(u8, SOURCE_BYTES_MAX);
    defer gpa.free(zon_buf);
    const zon = studio.visual.build_zon(builder.name.get(), zon_buf);
    builder.source.set(zon) catch return;
    builder.source.caret_to = 0;
    builder.loaded = true;
    builder.format = .zon;
    builder.replace_tier = null;
    studio.visual_source_version = builder.source.version;
}

/// Syncs `visual` immediately after a manual `.zon` edit so visual controls never overwrite
/// unsynced code changes or unmodeled fields before the delayed server `.validate` arrives.
pub fn sync_visual_from_source(studio: *Studio, gpa: Allocator) void {
    studio.visual_source_version = null;
    if (studio.builder.format == .zon) {
        if (!studio.visual.sync_from_zon(gpa, studio.builder.source.text())) {
            studio.visual.lossless = false;
        }
    } else {
        studio.visual.lossless = false;
    }
}

/// Creates a new workflow from the `+ New Workflow` creation flow and opens it in Builder.
pub fn create_from_template(studio: *Studio, gpa: Allocator) error{OutOfMemory}!bool {
    const raw_name = std.mem.trim(u8, studio.visual.create_name.get(), " \t");
    if (!valid_name(raw_name)) {
        studio.say(.danger, "Use letters, digits, _ and - (not starting with -) for the name", .{});
        return false;
    }
    studio.visual.seed_template(
        studio.visual.create_template,
        studio.visual.create_desc.get(),
        studio.visual.create_icon,
    );
    const builder = &studio.builder;
    studio.pending_open = .{};
    builder.auto_seed_starter = false;
    builder.name = .of(raw_name);
    builder.opened = .of(raw_name);
    builder.tier = if (studio.visual.create_tier == .bundled)
        .project
    else
        studio.visual.create_tier;
    builder.format = .zon;
    builder.saved_version = 0;
    try studio.apply_visual_to_source(gpa);
    builder.validated_version = 0;
    builder.validate_at_ms = 0;
    studio.visual.create_open = false;
    studio.select_tab(.builder);
    studio.say(.success, "Created {s}.zon from {s} template", .{
        raw_name,
        studio.visual.create_template.label(),
    });
    return true;
}

/// Duplicates the currently loaded workflow as `<name>_copy` in the Project tier.
pub fn duplicate_current(studio: *Studio, gpa: Allocator) error{OutOfMemory}!void {
    const builder = &studio.builder;
    if (!builder.loaded) return;
    var name_buf: [NAME_BYTES_MAX]u8 = undefined;
    const base = builder.name.get();
    const copy_name = std.mem.print(&name_buf, "{s}_copy", .{
        base[0..@min(base.len, NAME_BYTES_MAX - 5)],
    }) catch "workflow_copy";
    studio.pending_open = .{};
    builder.name = .of(copy_name);
    builder.opened = .of(copy_name);
    builder.tier = .project;
    builder.saved_version = 0;
    if (studio.visual.stage_count > 0 and studio.visual.lossless) {
        try studio.apply_visual_to_source(gpa);
    } else {
        builder.source.version +%= 1;
        studio.visual_source_version = null;
    }
    studio.say(.success, "Duplicated as {s}.zon (unsaved)", .{copy_name});
}

pub fn select_tab(studio: *Studio, tab: StudioTab) void {
    studio.tab = tab;
    studio.notice = .{};
}

pub fn busy(studio: *const Studio, op: Op) bool {
    return studio.wanted.contains(op) or studio.in_flight.get(op) != 0;
}

pub fn say(
    studio: *Studio,
    color: titan.command.ColorToken,
    comptime format: []const u8,
    args: anytype,
) void {
    studio.notice.color = color;
    const text = &studio.notice.text;
    // A longer notice keeps its start.
    const shown = std.mem.print(&text.bytes, format, args) catch &text.bytes;
    text.len = @intCast(shown.len);
}

// The catalog.

pub fn entries(studio: *const Studio) []const wire.WorkflowCatalogEntry {
    return if (studio.catalog) |*kept| kept.value.workflows else &.{};
}

pub fn shows(studio: *const Studio, entry: *const wire.WorkflowCatalogEntry) bool {
    if (studio.tier_filter > 0 and @backingInt(entry.tier) != studio.tier_filter - 1) return false;
    const query = std.mem.trim(u8, studio.query.get(), " ");
    if (query.len == 0) return true;
    if (std.ascii.findIgnoreCase(entry.name, query) != null) return true;
    if (std.ascii.findIgnoreCase(entry.description, query) != null) return true;
    for (entry.tags) |tag| if (std.ascii.findIgnoreCase(tag, query) != null) return true;
    return false;
}

fn has_file(studio: *const Studio, name: []const u8, tier: wire.WorkflowTier) bool {
    for (studio.entries()) |*entry| {
        if (entry.tier == tier and std.mem.eql(u8, entry.name, name)) return true;
    }
    return false;
}

pub fn close_form(studio: *Studio) void {
    if (studio.form) |*form| form.arena.deinit();
    studio.form = null;
}

pub fn open_form(
    studio: *Studio,
    gpa: Allocator,
    entry: *const wire.WorkflowCatalogEntry,
) error{OutOfMemory}!void {
    if (entry.inputs.len > INPUTS_MAX) {
        return studio.say(.danger, "{s} has more than {d} inputs: start it from the chat", .{
            entry.name, INPUTS_MAX,
        });
    }
    var arena: ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const name = try a.dupe(u8, entry.name);
    const inputs = try a.alloc(wire.WorkflowInput, entry.inputs.len);
    const values = try a.alloc(TextBuffer, entry.inputs.len);
    for (inputs, values, entry.inputs) |*input, *value, source| {
        input.* = .{
            .name = try a.dupe(u8, source.name),
            .description = try a.dupe(u8, source.description),
            .required = source.required,
            .default = if (source.default) |text| try a.dupe(u8, text) else null,
        };
        value.* = .init(try a.alloc(u8, INPUT_BYTES_MAX));
    }
    studio.close_form();
    studio.notice = .{};
    studio.form = .{
        .arena = arena,
        .name = name,
        .tier = entry.tier,
        .inputs = inputs,
        .values = values,
    };
}

pub fn request_start(studio: *Studio) void {
    const form = if (studio.form) |*form| form else return;
    if (studio.busy(.start)) return;
    if (form.missing_input()) |name| {
        return studio.say(.danger, "Missing required input: {s}", .{name});
    }
    studio.wanted.insert(.start);
}

fn start_params(
    studio: *Studio,
    arena: Allocator,
    session: []const u8,
) error{OutOfMemory}!?wire.WorkflowStartParams {
    const form = if (studio.form) |*form| form else return null;
    var args: std.json.ObjectMap = .empty;
    for (form.inputs, form.values) |input, *value| {
        const text = value.text();
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) continue;
        try args.put(arena, input.name, .{ .string = text });
    }
    return .{
        .session = session,
        .name = form.name,
        .tier = form.tier,
        .args = .{ .object = args },
        .model = std.mem.trim(u8, form.model.get(), " "),
        .effort = if (form.effort == 0) null else @fromBackingInt(@intCast(form.effort - 1)),
    };
}

// The builder.

/// Reads a file into the builder. Unsaved changes stay, and the notice names the way out.
pub fn request_open(studio: *Studio, name: []const u8, tier: wire.WorkflowTier) void {
    studio.select_tab(.builder);
    studio.pending_open = .{};
    const builder = &studio.builder;
    if (builder.dirty()) {
        return studio.say(.warning, "Save or discard the changes of {s} first", .{
            builder.opened.get(),
        });
    }
    if (name.len > NAME_BYTES_MAX) {
        return studio.say(.danger, "The name of this workflow is too long to edit here", .{});
    }
    builder.want_name = .of(name);
    builder.want_tier = tier;
    studio.wanted.insert(.open);
}

/// Opens a workflow by name: immediately when present in the loaded catalog, otherwise queues a
/// `.catalog` refresh and opens it when the catalog reply arrives.
pub fn request_open_by_name(studio: *Studio, name: []const u8) void {
    studio.select_tab(.builder);
    if (name.len == 0) return;
    if (name.len > NAME_BYTES_MAX) {
        return studio.say(.danger, "The name of this workflow is too long to edit here", .{});
    }
    for (studio.entries()) |*entry| {
        if (std.mem.eql(u8, entry.name, name)) {
            studio.pending_open = .{};
            studio.request_open(entry.name, entry.tier);
            return;
        }
    }
    studio.pending_open = .of(name);
    studio.wanted.insert(.catalog);
}

fn resolve_pending_open(studio: *Studio) void {
    if (studio.pending_open.len == 0) return;
    const target = studio.pending_open;
    studio.pending_open = .{};
    for (studio.entries()) |*entry| {
        if (std.mem.eql(u8, entry.name, target.get())) {
            studio.request_open(entry.name, entry.tier);
            return;
        }
    }
    studio.say(.warning, "Workflow {s} was not found in the catalog", .{target.get()});
}

/// Reads the open file again in place of the changes, or closes an unsaved draft with no file.
pub fn discard(studio: *Studio) void {
    const builder = &studio.builder;
    if (builder.opened.len == 0) {
        studio.close_draft();
        return;
    }
    builder.want_name = builder.opened;
    builder.want_tier = builder.tier;
    studio.notice = .{};
    studio.wanted.insert(.open);
}

/// Closes the active workflow draft/file from the builder without queuing a reopen RPC.
pub fn close_draft(studio: *Studio) void {
    const builder = &studio.builder;
    const was_disk = builder.opened.len > 0 and studio.has_file(builder.opened.get(), builder.tier);
    const closed_name = builder.name;

    studio.wanted.remove(.open);
    studio.wanted.remove(.validate);
    studio.wanted.remove(.save);
    studio.pending_open = .{};

    if (builder.source.bytes.len > 0) {
        builder.source.set("") catch unreachable;
        builder.source.caret_to = 0;
    }
    builder.name = .{};
    builder.opened = .{};
    builder.loaded = false;
    builder.auto_seed_starter = false;
    builder.saved_version = builder.source.version;
    builder.validated_version = builder.source.version;
    builder.validate_at_ms = 0;
    builder.replace_tier = null;
    Kept(wire.WorkflowValidateResult).replace(&builder.valid, null);
    Kept(wire.WorkflowValidateResult).replace(&builder.broken, null);

    studio.visual_source_version = null;
    studio.visual.stage_count = 0;
    studio.visual.root_selected = true;
    studio.visual.lossless = true;

    if (was_disk and closed_name.len > 0) {
        studio.say(.warning, "Closed {s}.zon from builder (delete on disk to remove)", .{
            closed_name.get(),
        });
    } else {
        studio.say(.warning, "Closed workflow draft", .{});
    }
}

/// Asks for a check when the source changed and the typing stopped. Returns the time of the
/// check while it waits.
pub fn validate_due(studio: *Studio, now_ms: u64, changed: bool) ?u64 {
    const builder = &studio.builder;
    if (!builder.loaded or builder.format == .lua) return null;
    if (builder.validated_version == builder.source.version) return null;
    if (changed or builder.validate_at_ms == 0) {
        builder.validate_at_ms = now_ms + VALIDATE_DELAY_MS;
    }
    if (now_ms < builder.validate_at_ms) return builder.validate_at_ms;
    builder.validate_at_ms = 0;
    builder.validated_version = builder.source.version;
    studio.wanted.insert(.validate);
    return null;
}

/// The rule of the host for the name of a workflow file.
pub fn valid_name(name: []const u8) bool {
    if (name.len == 0 or name.len > NAME_BYTES_MAX or name[0] == '-') return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    return true;
}

pub fn request_save(studio: *Studio, tier: wire.WorkflowTier) void {
    const builder = &studio.builder;
    if (!builder.loaded or studio.busy(.save) or studio.busy(.open)) return;
    if (tier == .bundled) {
        return studio.say(.danger, "A bundled workflow is read-only: " ++
            "fork it to Project or User", .{});
    }
    if (builder.format == .lua) {
        return studio.say(.danger, "The studio saves only .zon workflows", .{});
    }
    const name = builder.name.get();
    if (!valid_name(name)) {
        return studio.say(.danger, "Use only letters, digits, _ and - in the name, " ++
            "and do not start it with -", .{});
    }
    const own_file = tier == builder.tier and std.mem.eql(u8, name, builder.opened.get());
    if (!own_file and builder.replace_tier != tier and studio.has_file(name, tier)) {
        builder.replace_tier = tier;
        return studio.say(.warning, "The {s} folder already has {s}: save again to replace it", .{
            @tagName(tier), name,
        });
    }
    builder.replace_tier = null;
    builder.save_name = builder.name;
    builder.save_tier = tier;
    studio.notice = .{};
    studio.wanted.insert(.save);
}

// The runs.

pub fn find_run(studio: *const Studio, id: []const u8) ?*Run {
    for (studio.runs.items) |*run| if (std.mem.eql(u8, run.id.get(), id)) return run;
    return null;
}

pub fn selected(studio: *const Studio) ?*const Run {
    return studio.find_run(studio.selected_run.get());
}

/// The record of `id`, a new one when there is none. Null: every record is a run that works.
fn run_slot(studio: *Studio, gpa: Allocator, id: []const u8) error{OutOfMemory}!?*Run {
    if (id.len == 0 or id.len > RUN_ID_BYTES_MAX) return null;
    if (studio.find_run(id)) |run| return run;
    if (studio.runs.items.len == RUNS_MAX) {
        var index = studio.runs.items.len;
        while (index > 0) {
            index -= 1;
            if (!studio.runs.items[index].active()) break;
        } else return null;
        var old = studio.runs.orderedRemove(index);
        Kept(wire.WorkflowGraphSnapshot).replace(&old.graph, null);
    }
    try studio.runs.append(gpa, .{ .id = .of(id) });
    return &studio.runs.items[studio.runs.items.len - 1];
}

/// Keeps what a subagent record says about a workflow run. Other records change nothing.
pub fn note_row(
    studio: *Studio,
    gpa: Allocator,
    row: *const wire.SubagentInfo,
    now_ms: i64,
) error{OutOfMemory}!void {
    const workflow = if (row.workflow) |*found| found else return;
    var copy: ?Kept(wire.WorkflowGraphSnapshot) = null;
    if (workflow.graph) |*graph| copy = try copy_graph(gpa, graph);
    errdefer if (copy) |*kept| kept.arena.deinit();
    const run = try studio.run_slot(gpa, row.session) orelse {
        if (copy) |*kept| kept.arena.deinit();
        return;
    };
    if (workflow.name.len > 0) run.name = .of(workflow.name);
    run.state = std.meta.stringToEnum(wire.WorkflowRunState, row.state);
    run.started_ms = row.started_ms;
    run.ended_ms = row.ended_ms;
    if (copy) |kept| run.set_graph(kept, now_ms);
    std.mem.sort(Run, studio.runs.items, {}, Run.newer);
}

pub fn select_run(studio: *Studio, id: []const u8) void {
    studio.selected_run = .of(id);
    studio.confirm = null;
    studio.gate_note = .{};
    studio.notice = .{};
    studio.wanted.insert(.run);
}

pub fn request_control(studio: *Studio, action: wire.WorkflowControlAction) void {
    if (studio.busy(.control) or studio.selected_run.len == 0) return;
    studio.control_run = studio.selected_run;
    studio.control_action = action;
    studio.confirm = null;
    studio.notice = .{};
    studio.wanted.insert(.control);
}

// The requests.

/// The next request to send. Its strings point into the studio and into `arena`.
pub fn take_call(studio: *Studio, arena: Allocator, where: Where) error{OutOfMemory}!?Call {
    for (std.enums.values(Op)) |op| {
        if (!studio.wanted.contains(op)) continue;
        studio.wanted.remove(op);
        const builder = &studio.builder;
        switch (op) {
            .catalog => return .{ .catalog = .{ .project = where.project, .root = where.root } },
            .open => return .{ .open = .{
                .project = where.project,
                .root = where.root,
                .name = builder.want_name.get(),
                .tier = builder.want_tier,
            } },
            .run => return .{ .run = .{
                .project = where.project,
                .root = where.root,
                .run_id = studio.selected_run.get(),
            } },
            .validate => return .{ .validate = .{
                .project = where.project,
                .root = where.root,
                .source = builder.source.text(),
                .tier = builder.tier,
            } },
            .save => {
                builder.save_version = builder.source.version;
                return .{ .save = .{
                    .project = where.project,
                    .root = where.root,
                    .name = builder.save_name.get(),
                    .tier = builder.save_tier,
                    .source = builder.source.text(),
                } };
            },
            .start => {
                const session = where.session orelse {
                    studio.say(.danger, "Open a session first: it owns the run", .{});
                    continue;
                };
                const params = try studio.start_params(arena, session) orelse continue;
                return .{ .start = params };
            },
            .control => return .{ .control = .{
                .run_id = studio.control_run.get(),
                .action = studio.control_action,
                .note = switch (studio.control_action) {
                    .approve_gate, .reject_gate => std.mem.trim(u8, studio.gate_note.get(), " "),
                    .pause, .@"resume", .cancel, .patch, .cleanup => "",
                },
            } },
        }
    }
    return null;
}

fn op_of(studio: *const Studio, id: i64) ?Op {
    for (std.enums.values(Op)) |op| if (studio.in_flight.get(op) == id) return op;
    return null;
}

pub fn fail(studio: *Studio, op: Op, message: []const u8) void {
    studio.in_flight.set(op, 0);
    if (op == .catalog) studio.pending_open = .{};
    const action = switch (op) {
        .catalog => "read the catalog",
        .open => "open the workflow",
        .run => "read the run",
        .validate => "check the source",
        .save => "save the workflow",
        .start => "start the workflow",
        .control => "change the run",
    };
    studio.say(.danger, "Could not {s}: {s}", .{ action, message });
}

/// The link lost the request with `id`.
pub fn lose(studio: *Studio, id: i64) void {
    studio.fail(studio.op_of(id) orelse return, LOST_REPLY);
}

pub fn time_out(studio: *Studio, id: i64) void {
    studio.fail(studio.op_of(id) orelse return, "the host did not answer in time");
}

/// Takes the JSON-RPC reply `line` of the request `id`. A reply that nothing waits for is dropped.
pub fn receive(
    studio: *Studio,
    gpa: Allocator,
    id: i64,
    line: []const u8,
    now_ms: i64,
) error{OutOfMemory}!void {
    switch (studio.op_of(id) orelse return) {
        inline else => |op| {
            studio.in_flight.set(op, 0);
            const kept = try studio.decode(op, gpa, line) orelse return;
            switch (op) {
                .catalog => {
                    Kept(wire.WorkflowCatalogResult).replace(&studio.catalog, kept);
                    studio.resolve_pending_open();
                },
                .open => try studio.finish_open(gpa, kept),
                .run => try studio.finish_run(gpa, kept, now_ms),
                .validate => {
                    studio.builder.take_result(kept);
                    if (studio.visual_source_version != studio.builder.source.version) {
                        if (studio.builder.format == .zon and
                            studio.visual.sync_from_zon(gpa, studio.builder.source.text()))
                        {} else if (studio.builder.graph()) |g| {
                            studio.visual.sync_from_wire(g);
                        } else {
                            studio.visual.lossless = false;
                        }
                    }
                },
                .save => studio.finish_save(kept),
                .start => studio.finish_start(kept),
                .control => studio.finish_control(kept),
            }
        },
    }
}

fn decode(
    studio: *Studio,
    comptime op: Op,
    gpa: Allocator,
    line: []const u8,
) error{OutOfMemory}!?Kept(wire.WorkflowResult(op.method())) {
    const Reply = struct {
        result: ?wire.WorkflowResult(op.method()) = null,
        @"error": ?struct { message: []const u8 = "" } = null,
    };
    var arena: ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const reply = std.json.parseFromSliceLeaky(Reply, arena.allocator(), line, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => |oom| return oom,
        else => {
            studio.fail(op, BAD_REPLY);
            arena.deinit();
            return null;
        },
    };
    const result = reply.result orelse {
        studio.fail(op, if (reply.@"error") |refusal| refusal.message else BAD_REPLY);
        arena.deinit();
        return null;
    };
    return .{ .arena = arena, .value = result };
}

fn finish_open(
    studio: *Studio,
    gpa: Allocator,
    kept: Kept(wire.WorkflowGetResult),
) error{OutOfMemory}!void {
    var owned = kept;
    const file = owned.value;
    const builder = &studio.builder;
    if (file.source.len > SOURCE_BYTES_MAX) {
        owned.arena.deinit();
        return studio.say(.danger, "{s} is larger than {d} KiB: edit it in Files", .{
            builder.want_name.get(), SOURCE_BYTES_MAX / 1024,
        });
    }
    if (builder.source.bytes.len == 0) {
        errdefer owned.arena.deinit();
        builder.source.bytes = try gpa.alloc(u8, SOURCE_BYTES_MAX);
    }
    builder.source.set(file.source) catch unreachable;
    builder.source.caret_to = 0;
    builder.name = builder.want_name;
    builder.opened = builder.want_name;
    builder.tier = file.tier orelse builder.want_tier;
    builder.format = file.format;
    builder.loaded = true;
    builder.saved_version = builder.source.version;
    builder.validated_version = builder.source.version;
    builder.validate_at_ms = 0;
    builder.replace_tier = null;
    // A check of the file before this one says nothing about it.
    studio.wanted.remove(.validate);
    studio.in_flight.set(.validate, 0);
    Kept(wire.WorkflowValidateResult).replace(&builder.valid, null);
    builder.take_result(.{ .arena = owned.arena, .value = .{
        .ok = file.diagnostics.len == 0,
        .diagnostics = file.diagnostics,
        .graph = file.graph,
    } });
    studio.visual_source_version = null;
    if (file.format == .zon and studio.visual.sync_from_zon(gpa, file.source)) {
        // Hydrated directly from .zon source (lossless flag accurately reflects unmodeled fields).
    } else if (builder.graph()) |g| {
        studio.visual.sync_from_wire(g);
    } else {
        studio.visual.stage_count = 0;
        studio.visual.lossless = false;
    }
}

fn finish_save(studio: *Studio, kept: Kept(wire.WorkflowSaveResult)) void {
    var owned = kept;
    const builder = &studio.builder;
    if (!owned.value.saved) {
        const count = owned.value.diagnostics.len;
        studio.say(.danger, "Not saved: the source has {d} problem{s}", .{
            count, if (count == 1) "" else "s",
        });
        return builder.take_result(.{ .arena = owned.arena, .value = .{
            .ok = false,
            .diagnostics = owned.value.diagnostics,
        } });
    }
    builder.tier = builder.save_tier;
    builder.opened = builder.save_name;
    builder.saved_version = builder.save_version;
    studio.say(.success, "Saved {s}", .{owned.value.path});
    owned.arena.deinit();
    studio.wanted.insert(.catalog);
}

fn finish_start(studio: *Studio, kept: Kept(wire.WorkflowStartResult)) void {
    var owned = kept;
    defer owned.arena.deinit();
    studio.close_form();
    studio.select_tab(.runs);
    studio.select_run(owned.value.run_id);
    studio.say(.success, "Started {s}", .{owned.value.run_id});
}

fn finish_run(
    studio: *Studio,
    gpa: Allocator,
    kept: Kept(wire.WorkflowGetResult),
    now_ms: i64,
) error{OutOfMemory}!void {
    var owned = kept;
    errdefer owned.arena.deinit();
    const snapshot = owned.value.snapshot orelse return owned.arena.deinit();
    const run = try studio.run_slot(gpa, snapshot.run_id) orelse return owned.arena.deinit();
    if (run.started_ms == 0) run.started_ms = now_ms - snapshot.elapsed_ms;
    run.set_graph(.{ .arena = owned.arena, .value = snapshot }, now_ms);
    std.mem.sort(Run, studio.runs.items, {}, Run.newer);
}

fn finish_control(studio: *Studio, kept: Kept(wire.WorkflowControlResult)) void {
    var owned = kept;
    defer owned.arena.deinit();
    const held = owned.value.held;
    studio.say(.success, "{s}", .{switch (owned.value.action) {
        .pause => if (held) "The run pauses at the end of its turn" else "Paused",
        .@"resume" => if (held) "Resumed, but a hold keeps the run" else "Resumed",
        .cancel => "Cancelled",
        .patch => "Patched",
        .cleanup => "Cleaned up",
        .approve_gate => "Gate approved",
        .reject_gate => "Gate rejected",
    }});
    switch (owned.value.action) {
        .approve_gate, .reject_gate => studio.gate_note = .{},
        .pause, .@"resume", .cancel, .patch, .cleanup => {},
    }
    if (studio.selected_run.len > 0) studio.wanted.insert(.run);
}

/// The strings of an event live only in its pass: the record gets a copy.
fn copy_graph(
    gpa: Allocator,
    graph: *const wire.WorkflowGraphSnapshot,
) error{OutOfMemory}!Kept(wire.WorkflowGraphSnapshot) {
    var arena: ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var copy = graph.*;
    copy.run_id = try a.dupe(u8, graph.run_id);
    copy.workflow_name = try a.dupe(u8, graph.workflow_name);
    copy.active_stage = try a.dupe(u8, graph.active_stage);
    const stages = try a.dupe(wire.WorkflowStageStatus, graph.stages);
    for (stages) |*stage| {
        stage.id = try a.dupe(u8, stage.id);
        stage.role = try a.dupe(u8, stage.role);
        if (stage.run_id) |id| stage.run_id = try a.dupe(u8, id);
    }
    copy.stages = stages;
    const edges = try a.dupe(wire.WorkflowEdge, graph.edges);
    for (edges) |*edge| {
        edge.from = try a.dupe(u8, edge.from);
        edge.to = try a.dupe(u8, edge.to);
    }
    copy.edges = edges;
    if (graph.pending_gate) |gate| {
        const options = try a.dupe([]const u8, gate.options);
        for (options) |*option| option.* = try a.dupe(u8, option.*);
        copy.pending_gate = .{
            .stage_id = try a.dupe(u8, gate.stage_id),
            .question = try a.dupe(u8, gate.question),
            .options = options,
        };
    }
    return .{ .arena = arena, .value = copy };
}
