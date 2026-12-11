//! Deterministic fuzzy model matcher and `spec[:thinking]` parser over `[]wire.ModelInfo`.

const std = @import("std");
const ymir_client = @import("ymir_client");

const wire = ymir_client.wire;
const status = ymir_client.status;
pub const Thinking = status.Thinking;
const Writer = std.Io.Writer;

pub const CANDIDATES_MAX: usize = 8;
const MODELS_SCAN_MAX: usize = 65_536;
const FULL_NAME_BYTES_MAX: usize = 256;

pub const Spec = struct {
    query: []const u8,
    thinking: ?Thinking = null,
};

pub const SpecError = error{BadModel};

pub const Ambiguous = struct {
    items: [CANDIDATES_MAX]wire.ModelInfo = undefined,
    len: usize = 0,
    total: usize = 0,

    pub fn slice(self: *const Ambiguous) []const wire.ModelInfo {
        return self.items[0..self.len];
    }

    fn push(self: *Ambiguous, model: wire.ModelInfo) void {
        if (self.len < CANDIDATES_MAX) {
            self.items[self.len] = model;
            self.len += 1;
        }
        self.total += 1;
    }
};

pub const Match = union(enum) {
    unique: wire.ModelInfo,
    ambiguous: Ambiguous,
    none,
};

/// Parses `<model>[:<thinking>]`. Validates that the model query is non-empty and does not have
/// an empty provider or id around `/`. A trailing `:<level>` matching `Thinking` is split off.
pub fn parse_spec(raw: []const u8) SpecError!Spec {
    if (raw.len == 0) return error.BadModel;
    var query = raw;
    var thinking: ?Thinking = null;
    if (std.mem.findScalarLast(u8, raw, ':')) |colon| {
        const suffix = raw[colon + 1 ..];
        if (suffix.len == 0) return error.BadModel;
        if (std.meta.stringToEnum(Thinking, suffix)) |level| {
            query = raw[0..colon];
            thinking = level;
        }
    }
    if (query.len == 0) return error.BadModel;
    if (std.mem.findScalar(u8, query, '/')) |slash| {
        if (slash == 0 or slash + 1 == query.len) return error.BadModel;
    }
    return .{ .query = query, .thinking = thinking };
}

/// Matches `query` against `models` using deterministic tiers:
/// 1. Exact `provider/id` (exact case, then ASCII case-insensitive).
/// 2. Exact `id` (ASCII case-insensitive).
/// 3. Case-insensitive substring of `provider/id` or `name`.
/// 4. Case-insensitive subsequence (fuzzy) of `provider/id`.
pub fn match(models: []const wire.ModelInfo, query: []const u8) Match {
    if (query.len == 0) return .none;
    const bounded = models[0..@min(models.len, MODELS_SCAN_MAX)];

    // Tier 1a: exact case `provider/id`.
    if (collect_tier(bounded, query, .exact_full)) |res| return res;
    // Tier 1b: case-insensitive `provider/id`.
    if (collect_tier(bounded, query, .exact_full_ci)) |res| return res;
    // Tier 2: case-insensitive exact `id`.
    if (collect_tier(bounded, query, .exact_id_ci)) |res| return res;
    // Tier 3: case-insensitive substring of `provider/id` or `name`.
    if (collect_tier(bounded, query, .substring_ci)) |res| return res;
    // Tier 4: case-insensitive subsequence of `provider/id`.
    if (collect_tier(bounded, query, .subsequence_ci)) |res| return res;

    return .none;
}

const Tier = enum {
    exact_full,
    exact_full_ci,
    exact_id_ci,
    substring_ci,
    subsequence_ci,
};

fn collect_tier(models: []const wire.ModelInfo, query: []const u8, tier: Tier) ?Match {
    var amb: Ambiguous = .{};
    var first: ?wire.ModelInfo = null;
    for (models) |model| {
        if (!matches_tier(model, query, tier)) continue;
        if (first == null) first = model;
        amb.push(model);
    }
    return switch (amb.total) {
        0 => null,
        1 => .{ .unique = first.? },
        else => .{ .ambiguous = amb },
    };
}

fn matches_tier(model: wire.ModelInfo, query: []const u8, tier: Tier) bool {
    var full_buf: [FULL_NAME_BYTES_MAX]u8 = undefined;
    const full = format_full_name(&full_buf, model);
    return switch (tier) {
        .exact_full => std.mem.eql(u8, full, query),
        .exact_full_ci => std.ascii.eqlIgnoreCase(full, query),
        .exact_id_ci => std.ascii.eqlIgnoreCase(model.id, query),
        .substring_ci => contains_ci(full, query) or
            (model.name.len > 0 and contains_ci(model.name, query)),
        .subsequence_ci => is_subsequence_ci(full, query),
    };
}

/// Filter predicate for `--list-models [query]`.
pub fn matches_query(model: wire.ModelInfo, query: []const u8) bool {
    if (query.len == 0) return true;
    var full_buf: [FULL_NAME_BYTES_MAX]u8 = undefined;
    const full = format_full_name(&full_buf, model);
    return contains_ci(full, query) or
        (model.name.len > 0 and contains_ci(model.name, query)) or
        is_subsequence_ci(full, query);
}

fn format_full_name(buf: *[FULL_NAME_BYTES_MAX]u8, model: wire.ModelInfo) []const u8 {
    return std.mem.print(buf, "{s}/{s}", .{ model.provider, model.id }) catch buf[0..0];
}

fn contains_ci(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    const last = haystack.len - needle.len + 1;
    for (0..last) |start| {
        if (std.ascii.eqlIgnoreCase(haystack[start .. start + needle.len], needle)) return true;
    }
    return false;
}

fn is_subsequence_ci(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    var ni: usize = 0;
    for (haystack) |ch| {
        if (std.ascii.toLower(ch) == std.ascii.toLower(needle[ni])) {
            ni += 1;
            if (ni == needle.len) return true;
        }
    }
    return false;
}

/// Formats an ambiguity diagnostic listing top candidate `provider/id` names.
pub fn format_ambiguous(w: *Writer, query: []const u8, amb: Ambiguous) Writer.Error!void {
    try w.print("ambiguous model \"{s}\" ({d} matches):", .{ query, amb.total });
    for (amb.slice(), 0..) |model, idx| {
        const sep: []const u8 = if (idx == 0) " " else ", ";
        try w.print("{s}{s}/{s}", .{ sep, model.provider, model.id });
    }
    if (amb.total > amb.len) {
        try w.print(" (+{d} more)", .{amb.total - amb.len});
    }
    try w.writeByte('\n');
}

/// Formats filtered models for `--list-models [query]`: `provider/id`, context window, efforts.
pub fn format_model_list(
    w: *Writer,
    models: []const wire.ModelInfo,
    query: ?[]const u8,
) Writer.Error!void {
    const filter = query orelse "";
    const bounded = models[0..@min(models.len, MODELS_SCAN_MAX)];
    var max_name: usize = 0;
    for (bounded) |model| {
        if (!matches_query(model, filter)) continue;
        max_name = @max(max_name, model.provider.len + 1 + model.id.len);
    }
    const col_width = @min(max_name, 56);
    for (bounded) |model| {
        if (!matches_query(model, filter)) continue;
        const name_len = model.provider.len + 1 + model.id.len;
        try w.print("{s}/{s}", .{ model.provider, model.id });
        const pad = if (name_len < col_width) col_width - name_len + 2 else 2;
        try w.splatByteAll(' ', pad);

        var win_buf: [24]u8 = undefined;
        const win_text = format_window(&win_buf, model.context_window);
        try w.writeAll(win_text);
        const win_pad = if (win_text.len < 8) 8 - win_text.len else 2;
        try w.splatByteAll(' ', win_pad);

        var efforts = status.thinking_options_for(model.provider, model.id).iterator();
        var first = true;
        while (efforts.next()) |level| {
            if (!first) try w.writeByte(',');
            first = false;
            try w.writeAll(@tagName(level));
        }
        try w.writeByte('\n');
    }
}

fn format_window(buf: *[24]u8, tokens: i64) []const u8 {
    if (tokens <= 0) return "-";
    if (tokens >= 1_000_000 and @rem(tokens, 1_000_000) == 0) {
        return std.mem.print(buf, "{d}M", .{@divTrunc(tokens, 1_000_000)}) catch "-";
    }
    if (tokens >= 1_000 and @rem(tokens, 1_000) == 0) {
        return std.mem.print(buf, "{d}k", .{@divTrunc(tokens, 1_000)}) catch "-";
    }
    return std.mem.print(buf, "{d}", .{tokens}) catch "-";
}
