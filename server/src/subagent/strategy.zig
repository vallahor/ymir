//! Strategy resolution, baked defaults, and subagent route parsing for subagent starts.
//!
//! Every closed set (`BakedStrategy`, `ResolutionSource`, `RouteRole`, `DefinitionTier`) is a
//! Zig enum parsed once at the boundary (settings, start arguments, notices) and switched on
//! internally without string comparisons.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const run = @import("run.zig");
const sqlite = @import("../store/sqlite.zig");
const provider_types = @import("../providers/types.zig");

pub const TaskKind = run.TaskKind;
pub const Effort = provider_types.Effort;

/// Maximum skill body size returned in a `needs_skill` prompt (4 KiB).
pub const SKILL_BODY_BYTES_MAX: usize = 4 * 1024;

/// Maximum byte length of a `provider/model` string in a route entry.
pub const ROUTE_MODEL_BYTES_MAX: usize = 256;

/// Closed set of baked native strategies.
pub const BakedStrategy = enum {
    plain,
    solo,
    lane,
    lane_merge,
    review,
    review_panel,
    finding,
    finding_fan,
    design,
    docs,
    integrate,

    /// Comma-separated list of all baked strategy names for prompts and refusals.
    pub const NAMES = names: {
        const fields = std.meta.fieldNames(BakedStrategy);
        var text: []const u8 = "";
        for (fields, 0..) |name, index| {
            text = text ++ (if (index > 0) ", " else "") ++ name;
        }
        break :names text;
    };

    pub fn parse(text: []const u8) error{UnknownBakedStrategy}!BakedStrategy {
        return std.meta.stringToEnum(BakedStrategy, text) orelse error.UnknownBakedStrategy;
    }

    /// Default baked strategy for each task kind.
    pub fn default_for(kind: TaskKind) BakedStrategy {
        return switch (kind) {
            .code => .lane,
            .fix => .lane,
            .review => .review,
            .investigate => .finding,
            .design => .design,
            .docs => .docs,
            .integrate => .integrate,
            .eval => .review,
            .summarize => .plain,
        };
    }
};

/// Parsed strategy reference from a settings value or explicit `strategy=` argument.
pub const StrategyRef = union(enum) {
    baked: BakedStrategy,
    named: []const u8,
    file: []const u8,

    pub const ParseError = error{
        EmptyStrategyRef,
        EmptyFilePath,
        InvalidStrategyRef,
    };

    /// Parses a strategy reference at the edge:
    /// - `file:<path>` or `workflow:<path>` -> `.file`
    /// - any `BakedStrategy` tag -> `.baked`
    /// - any other non-empty identifier without whitespace or control bytes -> `.named`
    pub fn parse(raw: []const u8) ParseError!StrategyRef {
        if (raw.len == 0) return error.EmptyStrategyRef;
        for (raw) |byte| {
            if (byte < 0x20 or byte == 0x7f) return error.InvalidStrategyRef;
        }
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) return error.EmptyStrategyRef;

        if (std.mem.startsWith(u8, raw, "file:")) {
            const path = std.mem.trim(u8, raw["file:".len..], " \t\r\n");
            if (path.len == 0) return error.EmptyFilePath;
            return .{ .file = path };
        }
        if (std.mem.startsWith(u8, raw, "workflow:")) {
            const path = std.mem.trim(u8, raw["workflow:".len..], " \t\r\n");
            if (path.len == 0) return error.EmptyFilePath;
            return .{ .file = path };
        }

        for (raw) |byte| {
            if (byte <= ' ') return error.InvalidStrategyRef;
        }
        if (BakedStrategy.parse(raw)) |baked| {
            return .{ .baked = baked };
        } else |_| {}
        return .{ .named = raw };
    }

    /// Display name used in notices and catalog lookups.
    pub fn name(ref: StrategyRef) []const u8 {
        return switch (ref) {
            .baked => |b| @tagName(b),
            .named => |n| n,
            .file => |p| p,
        };
    }
};

/// Where the chosen strategy reference came from.
pub const ResolutionSource = enum {
    explicit,
    session_mapping,
    project_mapping,
    skill_choice,
    trial,
    baked_default,

    pub fn label(source: ResolutionSource) []const u8 {
        return switch (source) {
            .explicit => "strategy=",
            .session_mapping => "session mapping",
            .project_mapping => "project mapping",
            .skill_choice => "skill choice",
            .trial => "trial",
            .baked_default => "baked default",
        };
    }
};

/// Closed set of subagent route roles in `subagent_routes`.
pub const RouteRole = enum {
    exec,
    think,
    urgent,

    /// Comma-separated list of valid route role names.
    pub const NAMES = names: {
        const fields = std.meta.fieldNames(RouteRole);
        var text: []const u8 = "";
        for (fields, 0..) |name, index| {
            text = text ++ (if (index > 0) ", " else "") ++ name;
        }
        break :names text;
    };

    pub fn parse(text: []const u8) error{UnknownRouteRole}!RouteRole {
        return std.meta.stringToEnum(RouteRole, text) orelse error.UnknownRouteRole;
    }

    /// Maps a `TaskKind` to its default `RouteRole`.
    pub fn default_for(kind: TaskKind) RouteRole {
        return switch (kind) {
            .code, .fix, .docs => .exec,
            .review, .investigate, .design, .eval, .summarize => .think,
            .integrate => .urgent,
        };
    }
};

/// Maximum route entries per role in `subagent_routes`.
pub const SUBAGENT_ROUTES_MAX: usize = 16;

/// Maps a `TaskKind` to its default `RouteRole`.
pub fn default_role_for(kind: TaskKind) RouteRole {
    return RouteRole.default_for(kind);
}

/// Per-role configured subagent route chains parsed from `subagent_routes` settings.
/// No provider or model ids are baked into the binary: unconfigured roles are empty slices.
pub const RouteTable = struct {
    exec: []const RouteEntry = &.{},
    think: []const RouteEntry = &.{},
    urgent: []const RouteEntry = &.{},

    pub const empty: RouteTable = .{};

    pub fn get(table: RouteTable, role: RouteRole) []const RouteEntry {
        return switch (role) {
            .exec => table.exec,
            .think => table.think,
            .urgent => table.urgent,
        };
    }

    pub fn set(table: *RouteTable, role: RouteRole, routes: []const RouteEntry) void {
        switch (role) {
            .exec => table.exec = routes,
            .think => table.think = routes,
            .urgent => table.urgent = routes,
        }
    }

    /// Applies non-empty role lists from `override` on top of `base`, per role.
    pub fn merge(base: RouteTable, override: RouteTable) RouteTable {
        var out = base;
        for (std.enums.values(RouteRole)) |role| {
            const routes = override.get(role);
            if (routes.len > 0) out.set(role, routes);
        }
        return out;
    }

    /// Merges global, project, and session route tables with session > project > global per role.
    pub fn merge_layers(global: RouteTable, project: RouteTable, session: RouteTable) RouteTable {
        return global.merge(project).merge(session);
    }
};

/// Capability tier of an available model in the user's catalog, highest first.
pub const ModelTier = enum(u8) {
    flagship = 0,
    standard = 1,
    fast = 2,

    pub fn rank(tier: ModelTier) u8 {
        return @backingInt(tier);
    }
};

/// One model currently available from the user's configured providers/catalog.
pub const AvailableModel = struct {
    /// Canonical `"provider/model"` id.
    id: []const u8,
    tier: ModelTier = .standard,
    reasoning: bool = true,
    /// Lower number means higher catalog preference within the same tier.
    priority: u16 = 0,
};

/// Default reasoning effort assigned per route role when deriving initial routes.
pub fn default_effort_for(role: RouteRole) Effort {
    return switch (role) {
        .exec => .medium,
        .think => .high,
        .urgent => .high,
    };
}

/// Returns the configured route chain for `role` (empty when unconfigured).
pub fn route_chain(role: RouteRole, configured: RouteTable) []const RouteEntry {
    return configured.get(role);
}

/// Resolves the route chain for `role`:
/// 1. Configured `subagent_routes` (session > project > global) always wins when non-empty.
/// 2. Otherwise derives defaults strictly from `available_models`.
/// 3. When nothing is configured and no eligible models exist, returns `&.{}`.
pub fn resolve_routes(
    arena: Allocator,
    role: RouteRole,
    configured: RouteTable,
    available_models: []const AvailableModel,
) Allocator.Error![]const RouteEntry {
    const explicit = configured.get(role);
    if (explicit.len > 0) return explicit;
    if (available_models.len == 0) return &.{};
    const derived = try default_routes_for_available(arena, available_models);
    return derived.get(role);
}

const Candidate = struct {
    id: []const u8,
    provider: []const u8,
    tier: ModelTier,
    reasoning: bool,
    priority: u16,
    order: usize,
};

fn candidate_less_than(role: RouteRole, a: Candidate, b: Candidate) bool {
    switch (role) {
        .think, .urgent => {
            if (a.reasoning != b.reasoning) return a.reasoning;
            if (a.tier.rank() != b.tier.rank()) return a.tier.rank() < b.tier.rank();
        },
        .exec => {
            if (a.tier.rank() != b.tier.rank()) return a.tier.rank() < b.tier.rank();
            if (a.reasoning != b.reasoning) return a.reasoning;
        },
    }
    if (a.priority != b.priority) return a.priority < b.priority;
    return a.order < b.order;
}

fn build_role_routes(
    arena: Allocator,
    role: RouteRole,
    base_candidates: []const Candidate,
) Allocator.Error![]const RouteEntry {
    if (base_candidates.len == 0) return &.{};

    const sorted = try arena.dupe(Candidate, base_candidates);
    std.mem.sort(Candidate, sorted, role, candidate_less_than);

    const limit = @min(sorted.len, SUBAGENT_ROUTES_MAX);
    const out = try arena.alloc(RouteEntry, limit);
    const used = try arena.alloc(bool, sorted.len);
    @memset(used, false);
    const round_providers = try arena.alloc([]const u8, limit);

    const effort = default_effort_for(role);
    var out_len: usize = 0;

    // Diversify fallbacks across available providers: each pass takes the highest-ranked
    // remaining model from each distinct provider before taking secondary models from a
    // provider already represented in that pass.
    var pass: usize = 0;
    while (out_len < limit and pass < sorted.len) : (pass += 1) {
        var seen_count: usize = 0;
        var added_in_pass = false;
        for (sorted, 0..) |cand, idx| {
            if (out_len >= limit) break;
            if (used[idx]) continue;
            if (slice_contains(round_providers[0..seen_count], cand.provider)) continue;

            used[idx] = true;
            round_providers[seen_count] = cand.provider;
            seen_count += 1;
            out[out_len] = .{
                .model = try arena.dupe(u8, cand.id),
                .effort = effort,
            };
            out_len += 1;
            added_in_pass = true;
        }
        if (!added_in_pass) break;
    }

    assert(out_len == limit);
    return out[0..out_len];
}

/// Derives initial per-role default routes strictly from `available_models`.
/// Refuses invalid or Sonnet model ids, prefers higher-tier models, and diversifies
/// fallbacks across the user's actually available providers without inventing models.
pub fn default_routes_for_available(
    arena: Allocator,
    available_models: []const AvailableModel,
) Allocator.Error!RouteTable {
    if (available_models.len == 0) return .empty;

    var candidates: std.ArrayList(Candidate) = .empty;
    for (available_models, 0..) |m, index| {
        if (!is_valid_model(m.id)) continue;
        const slash = std.mem.findScalar(u8, m.id, '/').?;
        const model_id = m.id[slash + 1 ..];
        if (contains_sonnet_ci(model_id)) continue;

        var duplicate = false;
        for (candidates.items) |existing| {
            if (std.mem.eql(u8, existing.id, m.id)) {
                duplicate = true;
                break;
            }
        }
        if (duplicate) continue;

        try candidates.append(arena, .{
            .id = m.id,
            .provider = m.id[0..slash],
            .tier = m.tier,
            .reasoning = m.reasoning,
            .priority = m.priority,
            .order = index,
        });
    }
    if (candidates.items.len == 0) return .empty;

    var table: RouteTable = .empty;
    for (std.enums.values(RouteRole)) |role| {
        table.set(role, try build_role_routes(arena, role, candidates.items));
    }
    return table;
}

/// Serializes `table` as a canonical `subagent_routes` JSON object suitable for
/// seeding or writing settings (`global`, `project`, or `session`). Empty roles are omitted.
pub fn format_routes_json(arena: Allocator, table: RouteTable) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    jw.beginObject() catch return error.OutOfMemory;
    for (std.enums.values(RouteRole)) |role| {
        const routes = table.get(role);
        if (routes.len == 0) continue;
        jw.objectField(@tagName(role)) catch return error.OutOfMemory;
        jw.beginArray() catch return error.OutOfMemory;
        for (routes) |entry| {
            const formatted = try std.fmt.allocPrint(
                arena,
                "{s}@{t}",
                .{ entry.model, entry.effort },
            );
            jw.write(formatted) catch return error.OutOfMemory;
        }
        jw.endArray() catch return error.OutOfMemory;
    }
    jw.endObject() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

pub const ParseSubagentRoutesError = RouteEntry.ParseError || error{
    OutOfMemory,
    InvalidSubagentRoutes,
    UnknownRouteRole,
    EmptyRouteList,
    TooManyRoutes,
};

/// Parses a `subagent_routes` JSON object into a typed `RouteTable`.
/// Refuses unknown roles, empty or oversized lists, malformed entries, and Sonnet model ids.
pub fn parse_subagent_routes(
    arena: Allocator,
    json_bytes: []const u8,
) ParseSubagentRoutesError!RouteTable {
    const parsed_value = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        json_bytes,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidSubagentRoutes,
    };
    const obj = switch (parsed_value) {
        .object => |o| o,
        else => return error.InvalidSubagentRoutes,
    };

    var table: RouteTable = .empty;
    var iter = obj.iterator();
    while (iter.next()) |entry| {
        const role = try RouteRole.parse(entry.key_ptr.*);
        const items = switch (entry.value_ptr.*) {
            .array => |arr| arr.items,
            else => return error.InvalidSubagentRoutes,
        };
        if (items.len == 0) return error.EmptyRouteList;
        if (items.len > SUBAGENT_ROUTES_MAX) return error.TooManyRoutes;

        const routes = try arena.alloc(RouteEntry, items.len);
        for (items, routes) |item, *slot| {
            const raw = switch (item) {
                .string => |s| s,
                else => return error.InvalidSubagentRoutes,
            };
            const parsed = try RouteEntry.parse(raw);
            slot.* = .{
                .model = try arena.dupe(u8, parsed.model),
                .effort = parsed.effort,
            };
        }
        table.set(role, routes);
    }
    return table;
}

/// One `provider/model@effort` entry in `subagent_routes`.
pub const RouteEntry = struct {
    model: []const u8,
    effort: Effort,

    pub const ParseError = error{
        InvalidRouteFormat,
        InvalidModel,
        UnknownEffort,
        SonnetModelRefused,
    };

    /// Parses `"provider/model@effort"`. Refuses malformed models, unknown efforts, and
    /// any model id containing `"sonnet"` (ASCII case-insensitive).
    pub fn parse(text: []const u8) ParseError!RouteEntry {
        if (text.len == 0 or text.len > ROUTE_MODEL_BYTES_MAX + 16) return error.InvalidRouteFormat;
        for (text) |byte| {
            if (byte <= ' ' or byte == 0x7f) return error.InvalidRouteFormat;
        }
        const at = std.mem.findScalarLast(u8, text, '@') orelse return error.InvalidRouteFormat;
        if (std.mem.findScalar(u8, text[0..at], '@') != null) return error.InvalidRouteFormat;
        const model = text[0..at];
        const effort_text = text[at + 1 ..];
        if (!is_valid_model(model)) return error.InvalidModel;
        const slash = std.mem.findScalar(u8, model, '/').?;
        const model_id = model[slash + 1 ..];
        if (contains_sonnet_ci(model_id)) return error.SonnetModelRefused;
        const effort = std.meta.stringToEnum(Effort, effort_text) orelse return error.UnknownEffort;
        return .{ .model = model, .effort = effort };
    }
};

/// `provider/id`: both parts non-empty, within `ROUTE_MODEL_BYTES_MAX`, no spaces or control bytes.
pub fn is_valid_model(text: []const u8) bool {
    if (text.len == 0 or text.len > ROUTE_MODEL_BYTES_MAX) return false;
    for (text) |byte| {
        if (byte <= ' ' or byte == 0x7f) return false;
    }
    const slash = std.mem.findScalar(u8, text, '/') orelse return false;
    return slash > 0 and slash < text.len - 1;
}

fn contains_sonnet_ci(text: []const u8) bool {
    const needle = "sonnet";
    if (text.len < needle.len) return false;
    var index: usize = 0;
    while (index + needle.len <= text.len) : (index += 1) {
        if (std.ascii.eqlIgnoreCase(text[index .. index + needle.len], needle)) return true;
    }
    return false;
}

/// Per-kind strategy map from one settings layer.
pub const KindMap = std.EnumArray(TaskKind, ?StrategyRef);

pub fn empty_kind_map() KindMap {
    return .initFill(null);
}

/// One per-kind entry of the project-only `strategy_trial` setting.
pub const TrialConfig = struct {
    candidate: StrategyRef,
    /// Positive cadence (>= 1): every Nth start without explicit `strategy=` runs `candidate`.
    every: u32,
};

/// Per-kind trial configuration map from the `.project` settings layer.
pub const TrialMap = std.EnumArray(TaskKind, ?TrialConfig);

pub fn empty_trial_map() TrialMap {
    return .initFill(null);
}

/// Maximum byte length of a persisted trial counter key in `kv`.
pub const TRIAL_KEY_BYTES_MAX: usize = 512;

pub const TrialCounterError = sqlite.Error || error{KeyTooLong};

/// Atomically increments and persists the per-`(project_id, kind)` start counter in SQLite `kv`.
/// Returns the new 1-based start count so restarts preserve the trial cadence.
pub fn next_trial_count(
    db: sqlite.Db,
    project_id: []const u8,
    kind: TaskKind,
) TrialCounterError!u64 {
    var key_buf: [TRIAL_KEY_BYTES_MAX]u8 = undefined;
    const key = std.fmt.bufPrint(
        &key_buf,
        "strategy_trial:{s}:{t}",
        .{ project_id, kind },
    ) catch return error.KeyTooLong;
    var stmt = try db.prepare(
        "INSERT INTO kv (key, value) VALUES (?1, '1') " ++
            "ON CONFLICT(key) DO UPDATE SET " ++
            "value = CAST(MAX(0, CAST(value AS INTEGER)) + 1 AS TEXT) " ++
            "RETURNING CAST(value AS INTEGER)",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, key);
    if (!try stmt.step()) return error.Sqlite;
    const raw = stmt.column_int(0);
    assert(raw >= 1);
    return @intCast(raw);
}

/// Where a strategy name's definition lives, in lookup order.
pub const DefinitionTier = enum {
    session,
    project,
    plugin,
    baked,
    file,

    pub const LOOKUP_ORDER = "session, project, plugin, baked";
};

/// Known custom workflow names per lookup tier, searched in order:
/// session -> project -> plugin -> baked.
pub const NameCatalog = struct {
    session: []const []const u8 = &.{},
    project: []const []const u8 = &.{},
    plugin: []const []const u8 = &.{},

    /// Resolves `strategy_name` through session, project, plugin, then baked strategies.
    pub fn lookup_tier(catalog: NameCatalog, strategy_name: []const u8) ?DefinitionTier {
        if (slice_contains(catalog.session, strategy_name)) return .session;
        if (slice_contains(catalog.project, strategy_name)) return .project;
        if (slice_contains(catalog.plugin, strategy_name)) return .plugin;
        if (BakedStrategy.parse(strategy_name)) |_| return .baked else |_| {}
        return null;
    }

    /// Deduplicated list of allowed strategy names (baked first, then session, project, plugin).
    pub fn allowed_names(
        catalog: NameCatalog,
        arena: Allocator,
    ) Allocator.Error![]const []const u8 {
        var list: std.ArrayList([]const u8) = .empty;
        for (std.meta.fieldNames(BakedStrategy)) |baked_name| {
            try list.append(arena, baked_name);
        }
        const tiers = [_][]const []const u8{ catalog.session, catalog.project, catalog.plugin };
        for (tiers) |tier_names| {
            for (tier_names) |candidate| {
                if (slice_contains(list.items, candidate)) continue;
                try list.append(arena, candidate);
            }
        }
        return list.items;
    }
};

fn slice_contains(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

/// Optional callback that reads a skill's body text only when resolution reaches step 4.
pub const SkillReader = struct {
    pub const ReadFn = *const fn (
        ctx: *anyopaque,
        arena: Allocator,
        skill_name: []const u8,
    ) Allocator.Error!?[]const u8;

    ctx: *anyopaque,
    read_fn: ReadFn,

    pub fn read(
        self: SkillReader,
        arena: Allocator,
        skill_name: []const u8,
    ) Allocator.Error!?[]const u8 {
        return self.read_fn(self.ctx, arena, skill_name);
    }
};

/// Inputs to `resolve`.
pub const ResolveInput = struct {
    kind: TaskKind,
    explicit: ?StrategyRef = null,
    /// True when `explicit` came from a `strategy_skill` decision rather than a direct `strategy=`.
    from_skill_choice: bool = false,
    session_strategies: KindMap = empty_kind_map(),
    project_strategies: KindMap = empty_kind_map(),
    session_strategy_skill: ?[]const u8 = null,
    project_strategy_skill: ?[]const u8 = null,
    project_trials: TrialMap = empty_trial_map(),
    /// Project SQLite handle used to persist per-`(project_id, kind)` trial counters in `kv`.
    trial_db: ?sqlite.Db = null,
    /// Project identifier scoping the persisted trial counter key.
    project_id: []const u8 = "",
    /// Optional caller-supplied 1-based start count when no `trial_db` is attached.
    trial_count: ?u64 = null,
    catalog: NameCatalog = .{},
    skill_reader: ?SkillReader = null,
};

pub const ResolveError = Allocator.Error || TrialCounterError;

/// A resolved strategy ready to run.
pub const Resolved = struct {
    ref: StrategyRef,
    kind: TaskKind,
    source: ResolutionSource,
    tier: DefinitionTier,
};

/// Returned when `strategy_skill` is configured and no explicit arg or mapping matched.
pub const SkillPrompt = struct {
    kind: TaskKind,
    skill: []const u8,
    message: []const u8,
    /// Skill body text capped at `SKILL_BODY_BYTES_MAX` bytes on a valid UTF-8 boundary.
    body: []const u8,
    allowed: []const []const u8,
};

/// Returned when a `named` strategy ref does not match any tier in `NameCatalog`.
pub const UnknownStrategy = struct {
    name: []const u8,
    kind: TaskKind,
    source: ResolutionSource,
    lookup_order: []const u8 = DefinitionTier.LOOKUP_ORDER,

    pub fn format_refusal(self: UnknownStrategy, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print(
            "unknown strategy \"{s}\" for kind {t} (from {s}; lookup order: {s})",
            .{ self.name, self.kind, self.source.label(), self.lookup_order },
        );
    }
};

/// Result of resolving a subagent start's strategy.
pub const Resolution = union(enum) {
    resolved: Resolved,
    needs_skill: SkillPrompt,
    unknown_strategy: UnknownStrategy,
};

/// Resolves the strategy for a start in the canonical lookup order:
/// 1. explicit `strategy=` argument (never increments or runs `strategy_trial`)
/// 2. project `strategy_trial[kind]` on every `every`-th start (`.trial`, `from trial`)
/// 3. session setting `strategies[kind]`
/// 4. project setting `strategies[kind]`
/// 5. `strategy_skill` (session, then project): returns `.needs_skill` without starting a run
/// 6. baked default `BakedStrategy.default_for(kind)`
///
/// Once a strategy reference is chosen, resolves its name across
/// session -> project -> plugin -> baked, returning `.unknown_strategy` if absent.
pub fn resolve(arena: Allocator, input: ResolveInput) ResolveError!Resolution {
    const chosen: struct { ref: StrategyRef, source: ResolutionSource } = blk: {
        if (input.explicit) |ref| {
            break :blk .{
                .ref = ref,
                .source = if (input.from_skill_choice) .skill_choice else .explicit,
            };
        }
        if (input.project_trials.get(input.kind)) |trial| {
            if (trial.every >= 1) {
                const count: ?u64 = if (input.trial_count) |c|
                    c
                else if (input.trial_db) |db|
                    try next_trial_count(db, input.project_id, input.kind)
                else
                    null;
                if (count) |n| {
                    if (n > 0 and (n % trial.every == 0)) {
                        break :blk .{ .ref = trial.candidate, .source = .trial };
                    }
                }
            }
        }
        if (input.session_strategies.get(input.kind)) |ref| {
            break :blk .{ .ref = ref, .source = .session_mapping };
        }
        if (input.project_strategies.get(input.kind)) |ref| {
            break :blk .{ .ref = ref, .source = .project_mapping };
        }
        const skill_name = non_empty(input.session_strategy_skill) orelse
            non_empty(input.project_strategy_skill);
        if (skill_name) |skill| {
            const raw_body: []const u8 = if (input.skill_reader) |reader|
                (try reader.read(arena, skill)) orelse ""
            else
                "";
            const capped_body = cap_utf8(raw_body, SKILL_BODY_BYTES_MAX);
            const message = try std.fmt.allocPrint(
                arena,
                "strategy needed: kind {t} has no mapping; skill {s} says how to choose",
                .{ input.kind, skill },
            );
            const allowed = try input.catalog.allowed_names(arena);
            return .{ .needs_skill = .{
                .kind = input.kind,
                .skill = skill,
                .message = message,
                .body = capped_body,
                .allowed = allowed,
            } };
        }
        break :blk .{
            .ref = .{ .baked = BakedStrategy.default_for(input.kind) },
            .source = .baked_default,
        };
    };

    const tier: DefinitionTier = switch (chosen.ref) {
        .file => .file,
        .baked, .named => input.catalog.lookup_tier(chosen.ref.name()) orelse {
            return .{ .unknown_strategy = .{
                .name = chosen.ref.name(),
                .kind = input.kind,
                .source = chosen.source,
                .lookup_order = DefinitionTier.LOOKUP_ORDER,
            } };
        },
    };

    return .{ .resolved = .{
        .ref = chosen.ref,
        .kind = input.kind,
        .source = chosen.source,
        .tier = tier,
    } };
}

fn non_empty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    if (text.len == 0) return null;
    return text;
}

/// Truncates `text` to at most `max_bytes` bytes without splitting a UTF-8 codepoint.
pub fn cap_utf8(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    var end = max_bytes;
    while (end > 0 and (text[end] & 0xc0) == 0x80) {
        end -= 1;
    }
    assert(end <= max_bytes);
    return text[0..end];
}

/// Writes the model-visible start line:
/// `strategy <name> · kind <kind> · from <source>`
pub fn format_line(w: *std.Io.Writer, resolved: Resolved) std.Io.Writer.Error!void {
    try w.print("strategy {s} \xc2\xb7 kind {t} \xc2\xb7 from {s}", .{
        resolved.ref.name(),
        resolved.kind,
        resolved.source.label(),
    });
}

test "strategy: BakedStrategy includes docs and defaults docs kind to docs" {
    const testing = std.testing;
    try testing.expectEqual(BakedStrategy.docs, try BakedStrategy.parse("docs"));
    try testing.expectEqual(BakedStrategy.docs, BakedStrategy.default_for(.docs));
    try testing.expectEqual(StrategyRef{ .baked = .docs }, try StrategyRef.parse("docs"));
    try testing.expect(std.mem.find(u8, BakedStrategy.NAMES, "docs") != null);
}
