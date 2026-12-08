//! Strategy resolution, baked defaults, and subagent route parsing for subagent starts.
//!
//! Every closed set (`BakedStrategy`, `ResolutionSource`, `RouteRole`, `DefinitionTier`) is a
//! Zig enum parsed once at the boundary (settings, start arguments, notices) and switched on
//! internally without string comparisons.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const run = @import("run.zig");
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
            .docs => .solo,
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
    baked_default,

    pub fn label(source: ResolutionSource) []const u8 {
        return switch (source) {
            .explicit => "strategy=",
            .session_mapping => "session mapping",
            .project_mapping => "project mapping",
            .skill_choice => "skill choice",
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
};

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

/// Per-kind strategy map for a single settings layer.
pub const KindMap = std.EnumArray(TaskKind, ?StrategyRef);

pub fn empty_kind_map() KindMap {
    return .initFill(null);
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
    catalog: NameCatalog = .{},
    skill_reader: ?SkillReader = null,
};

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
/// 1. explicit `strategy=` argument
/// 2. session setting `strategies[kind]`
/// 3. project setting `strategies[kind]`
/// 4. `strategy_skill` (session, then project): returns `.needs_skill` without starting a run
/// 5. baked default `BakedStrategy.default_for(kind)`
///
/// Once a strategy reference is chosen (steps 1-3 or 5), resolves its name across
/// session -> project -> plugin -> baked, returning `.unknown_strategy` if absent.
pub fn resolve(arena: Allocator, input: ResolveInput) Allocator.Error!Resolution {
    const chosen: struct { ref: StrategyRef, source: ResolutionSource } = blk: {
        if (input.explicit) |ref| {
            break :blk .{
                .ref = ref,
                .source = if (input.from_skill_choice) .skill_choice else .explicit,
            };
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
