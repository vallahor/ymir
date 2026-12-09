//! Validate explicit scout handoffs and give the subagent its own recall of cloned evidence.
const std = @import("std");
const tool = @import("../scout/tool.zig");
const query = @import("../scout/query.zig");
const Store = @import("../scout/store.zig");
const Gate = @import("../runner/agent.zig").Gate;
const input_check = @import("input_check.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Result = @import("../codemode/catalog.zig").Result;
const BYTES_MAX = 8192;
const FRAME_BYTES = 256;
const ITEMS_MAX = 4;
const RECIPE_BYTES_MIN = 2048;
/// Words of a task that the disk is asked about at most.
const NAME_CHECKS_MAX = 64;
const StartError = Allocator.Error || std.Io.Writer.Error;
const Packet = union(enum) { clone: Store.Record, recipe: Value };

pub const Context = struct {
    scout: *tool.Scout,
    gate: Gate,
};

/// Whether `scout_skip` is refused when the task names files in the read root.
pub const SkipPolicy = enum {
    refuse_named_source,
    allow_named_source,
};

pub const Options = struct {
    /// Override the checkout root used to resolve named paths; null: sender's checkout.
    root: ?[]const u8 = null,
    skip_policy: SkipPolicy = .refuse_named_source,
    /// When set, a missing scout/scout_skip with no named paths returns the typed
    /// `input_check.InputRefusal.no_scout` refusal for this verb.
    verb: ?input_check.StartVerb = null,
    /// Optional `query={{clone="<qid>"}}` handoff packets composed with `scout`/`scout_skip`.
    query: ?Value = null,
};

pub fn prepare(
    arena: Allocator,
    context: ?Context,
    scout: ?Value,
    skip: ?[]const u8,
    task: []const u8,
) Allocator.Error!Result {
    return prepare_with(arena, context, scout, skip, task, .{});
}

pub fn prepare_with(
    arena: Allocator,
    context: ?Context,
    scout: ?Value,
    skip: ?[]const u8,
    task: []const u8,
    options: Options,
) Allocator.Error!Result {
    var combined_items: std.ArrayList(Value) = .empty;
    var has_query_clones = false;
    if (options.query) |qv| {
        switch (qv) {
            .object => {
                const clone_val = qv.object.get("clone") orelse
                    return refusal("a query handoff takes query={{clone=\"<qid>\"}}");
                if (clone_val != .string or clone_val.string.len == 0 or qv.object.count() != 1) {
                    return refusal("a query handoff takes query={{clone=\"<qid>\"}}");
                }
                try combined_items.append(arena, qv);
                has_query_clones = true;
            },
            .array => |arr| {
                if (arr.items.len == 0 or arr.items.len > ITEMS_MAX) {
                    return refusal("query must contain 1..4 clone objects");
                }
                const bad_q = "a query handoff takes query={{clone=\"<qid>\"}}";
                for (arr.items) |it| {
                    if (it != .object) return refusal(bad_q);
                    const clone_val = it.object.get("clone") orelse return refusal(bad_q);
                    const bad_clone = clone_val != .string or clone_val.string.len == 0;
                    if (bad_clone or it.object.count() != 1) return refusal(bad_q);
                    try combined_items.append(arena, it);
                }
                has_query_clones = true;
            },
            else => return refusal("a query handoff takes query={{clone=\"<qid>\"}}"),
        }
    }

    if (skip) |reason| {
        if (std.mem.trim(u8, reason, " \t\r\n").len == 0) {
            return refusal("scout_skip must be a nonempty reason");
        }
        if (reason.len > BYTES_MAX) return refusal("scout_skip reason is too large");
        if (scout != null) return refusal("choose scout or scout_skip, not both");
        if (!has_query_clones) {
            switch (options.skip_policy) {
                .allow_named_source => return .{ .text = "" },
                .refuse_named_source => {
                    const named = try named_paths(arena, context, task, options.root);
                    // The task names source the receiver can read: a reason does not replace it.
                    if (named.len != 0) return refusal(try arena.print(
                        "scout_skip refused: the task names checkout source. " ++
                            "Send scout={{{{{s}}}}} or scout={{{{clone=\"<scout id>\"}}}}; " ++
                            "a start with neither field runs this recipe itself",
                        .{try scope_field(arena, named)},
                    ));
                    return .{ .text = "" };
                },
            }
        }
    }

    if (scout) |sv| {
        if (sv != .array or sv.array.items.len == 0 or sv.array.items.len > ITEMS_MAX) {
            return refusal("scout must contain 1..4 scoped objects");
        }
        try combined_items.appendSlice(arena, sv.array.items);
    } else if (!has_query_clones) {
        const named = try named_paths(arena, context, task, options.root);
        if (named.len != 0) {
            const nr = try named_recipe(arena, named);
            try combined_items.appendSlice(arena, nr.array.items);
        } else if (options.verb) |verb| {
            return refusal(try input_check.refusal_text(arena, .{
                .refusal = .no_scout,
                .verb = verb,
                .field = "scout",
            }));
        } else {
            return refusal(
                "start requires receiver-local scout recipes or a nonempty scout_skip reason",
            );
        }
    }
    if (combined_items.items.len == 0 or combined_items.items.len > ITEMS_MAX) {
        return refusal("scout/query handoff must contain 1..4 items total");
    }
    var packets: [ITEMS_MAX]Packet = undefined;
    var cloned = false;
    for (combined_items.items, packets[0..combined_items.items.len]) |item, *packet| {
        if (item != .object) return refusal("each scout object needs a scoped path");
        if (item.object.get("clone")) |clone| {
            if (clone != .string or item.object.count() != 1) {
                return refusal("a scout clone takes only clone=\"<scout id>\"");
            }
            const record = try clone_record(arena, context, clone.string);
            if (record == .refused) return refusal(record.refused);
            packet.* = .{ .clone = record.ok };
            cloned = true;
        } else {
            const parsed = try recipe(arena, item);
            if (parsed == .refused) return refusal(parsed.refused);
            packet.* = .{ .recipe = parsed.ok };
        }
    }
    const slice = packets[0..combined_items.items.len];
    var data = try std.json.Stringify.valueAlloc(arena, slice, .{});
    if (data.len + FRAME_BYTES > BYTES_MAX) {
        if (!cloned) return refusal("scout selection is too large; select fewer scopes");
        if (try trim_clones(arena, slice, BYTES_MAX - FRAME_BYTES)) |trimmed| {
            data = trimmed;
        } else {
            return refusal(try arena.print(
                "scout clones encode to {d} bytes; a subagent start takes " ++
                    "at most {d}; clone a narrower result or pass a scout recipe",
                .{ data.len, BYTES_MAX - FRAME_BYTES },
            ));
        }
    }
    return .{ .text = data };
}

const CLONE_TRIM_NOTE = "\n[… trimmed to fit subagent start budget]";
const CLONE_TEXT_MIN: usize = 128;

/// Compacts oversized `.clone` packet texts at clean line/UTF-8 boundaries so normal
/// `scout={{clone="id"}}` handoffs fit within `max_bytes`. Returns null when even after
/// trimming text the packet metadata cannot fit (preserving the oversize refusal).
fn trim_clones(
    arena: Allocator,
    packets: []Packet,
    max_bytes: usize,
) Allocator.Error!?[]u8 {
    var originals: [ITEMS_MAX][]const u8 = undefined;
    var clone_count: usize = 0;
    for (packets, 0..) |*packet, i| {
        if (packet.* == .clone) {
            originals[i] = packet.clone.text;
            packet.clone.text = "";
            clone_count += 1;
        }
    }
    if (clone_count == 0) return null;
    const base_json = try std.json.Stringify.valueAlloc(arena, packets, .{});
    const min_needed = clone_count * (CLONE_TEXT_MIN + CLONE_TRIM_NOTE.len + 16);
    if (base_json.len + min_needed > max_bytes) {
        for (packets, 0..) |*packet, i| {
            if (packet.* == .clone) packet.clone.text = originals[i];
        }
        return null;
    }

    // Reserve raw JSON budget evenly across clones; small clones keep their full text.
    var remaining = max_bytes - base_json.len;
    var trimmed_flags: [ITEMS_MAX]bool = @splat(false);
    var big_count: usize = 0;
    for (packets, 0..) |*packet, i| {
        if (packet.* != .clone) continue;
        const enc_len = json_escaped_len(originals[i]);
        const fair = remaining / (clone_count -| big_count);
        if (enc_len <= fair) {
            packet.clone.text = originals[i];
            remaining -|= enc_len;
        } else {
            trimmed_flags[i] = true;
            big_count += 1;
        }
    }

    const note_enc_len = json_escaped_len(CLONE_TRIM_NOTE);
    const per_big_enc = if (big_count > 0) (remaining / big_count) -| note_enc_len else 0;
    if (big_count > 0 and per_big_enc < CLONE_TEXT_MIN) {
        for (packets, 0..) |*packet, i| {
            if (packet.* == .clone) packet.clone.text = originals[i];
        }
        return null;
    }

    for (packets, 0..) |*packet, i| {
        if (!trimmed_flags[i]) continue;
        packet.clone.text = try trim_text_to_json_budget(arena, originals[i], per_big_enc);
    }

    var encoded = try std.json.Stringify.valueAlloc(arena, packets, .{});
    if (encoded.len <= max_bytes) return encoded;

    // Tighten once if exact JSON overhead exceeded the estimate by a few bytes.
    var over = encoded.len - max_bytes;
    for (packets, 0..) |*packet, i| {
        if (!trimmed_flags[i] or over == 0) continue;
        const cur_body = if (std.mem.endsWith(u8, packet.clone.text, CLONE_TRIM_NOTE))
            packet.clone.text[0 .. packet.clone.text.len - CLONE_TRIM_NOTE.len]
        else
            packet.clone.text;
        const cur_enc = json_escaped_len(cur_body);
        if (cur_enc <= CLONE_TEXT_MIN + over) continue;
        const next_enc = cur_enc - over;
        packet.clone.text = try trim_text_to_json_budget(arena, originals[i], next_enc);
        over = 0;
    }
    encoded = try std.json.Stringify.valueAlloc(arena, packets, .{});
    if (encoded.len <= max_bytes) return encoded;

    for (packets, 0..) |*packet, i| {
        if (packet.* == .clone) packet.clone.text = originals[i];
    }
    return null;
}

fn json_escaped_len(s: []const u8) usize {
    var n: usize = 0;
    for (s) |byte| {
        n += switch (byte) {
            '"', '\\', '\n', '\r', '\t', 0x08, 0x0c => 2,
            0x00...0x07, 0x0b, 0x0e...0x1f => 6,
            else => 1,
        };
    }
    return n;
}

fn trim_text_to_json_budget(
    arena: Allocator,
    text: []const u8,
    max_enc_bytes: usize,
) Allocator.Error![]const u8 {
    var enc: usize = 0;
    var end: usize = 0;
    for (text, 0..) |byte, idx| {
        const step: usize = switch (byte) {
            '"', '\\', '\n', '\r', '\t', 0x08, 0x0c => 2,
            0x00...0x07, 0x0b, 0x0e...0x1f => 6,
            else => 1,
        };
        if (enc + step > max_enc_bytes) break;
        enc += step;
        end = idx + 1;
    }
    // Back off to a valid UTF-8 character boundary.
    while (end > 0 and end < text.len and (text[end] & 0xC0) == 0x80) end -= 1;
    // Prefer a line boundary when one sits in the second half of the kept prefix.
    if (std.mem.findScalarLast(u8, text[0..end], '\n')) |nl| {
        if (nl >= end / 2) end = nl;
    }
    return std.mem.concat(arena, u8, &.{ text[0..end], CLONE_TRIM_NOTE });
}

/// True when a start with this task and neither scout field gets a recipe from its names.
pub fn names_source(arena: Allocator, context: ?Context, task: []const u8) Allocator.Error!bool {
    return (try named_paths(arena, context, task, null)).len != 0;
}

/// The files and folders of `root_override` (else the sender's checkout) that a task names,
/// in task order, at most ITEMS_MAX. A name holds a `/` or a file extension, passes the
/// sender's read policy without an approval request before the disk is asked, and exists.
/// No context or no checkout root: none.
fn named_paths(
    arena: Allocator,
    context: ?Context,
    task: []const u8,
    root_override: ?[]const u8,
) Allocator.Error![]const []const u8 {
    const current = context orelse return &.{};
    const fallback = if (current.scout.store) |store| store.root else current.scout.tree.checkout;
    const root = if (root_override) |override|
        if (override.len > 0) override else fallback
    else
        fallback;
    if (root.len == 0) return &.{};
    var found: std.ArrayList([]const u8) = .empty;
    var checks: u32 = 0;
    var words = std.mem.tokenizeAny(u8, task, " \t\r\n`\"'()[]{}<>,;=");
    next: while (words.next()) |word| {
        if (found.items.len == ITEMS_MAX or checks == NAME_CHECKS_MAX) break;
        // `path:12-40` names the path; a sentence's last dot is not part of it.
        const head = if (std.mem.cutScalar(u8, word, ':')) |pair| pair[0] else word;
        const raw = std.mem.trimEnd(u8, head, ".");
        if (!local_scope(raw) or raw[0] == '~') continue;
        if (std.mem.findScalar(u8, raw, '/') == null and
            std.fs.path.extension(raw).len < 2) continue;
        for (raw) |c| if (c < ' ' or c == 127) continue :next;
        const path = try clean(arena, raw);
        for (found.items) |seen| if (std.mem.eql(u8, seen, path)) continue :next;
        checks += 1;
        const args = try std.json.Stringify.valueAlloc(arena, .{ .path = path }, .{});
        if (!current.gate.allows_early(.{
            .id = "subagent-scout",
            .name = "read",
            .args = args,
        })) continue;
        const full = try std.fs.path.join(arena, &.{ root, path });
        std.Io.Dir.cwd().access(current.scout.io, full, .{}) catch continue;
        try found.append(arena, path);
    }
    return found.items;
}

/// The Lua scope field of a scout item for these paths: `path="a"` or `paths={"a","b"}`.
fn scope_field(arena: Allocator, named: []const []const u8) Allocator.Error![]const u8 {
    if (named.len == 1) return arena.print("path={f}", .{std.json.fmt(named[0], .{})});
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "paths={");
    for (named, 0..) |path, index| {
        if (index != 0) try out.append(arena, ',');
        try out.print(arena, "{f}", .{std.json.fmt(path, .{})});
    }
    try out.append(arena, '}');
    return out.items;
}

/// The scout of a start that gave none: the definitions of the paths its task names.
fn named_recipe(arena: Allocator, named: []const []const u8) Allocator.Error!Value {
    var paths: std.json.Array = .init(arena);
    for (named) |path| try paths.append(.{ .string = path });
    var spec: std.json.ObjectMap = .empty;
    try spec.put(arena, "id", .{ .string = "named" });
    try spec.put(arena, "op", .{ .string = "symbols" });
    var queries: std.json.Array = .init(arena);
    try queries.append(.{ .object = spec });
    var item: std.json.ObjectMap = .empty;
    try item.put(arena, "paths", .{ .array = paths });
    try item.put(arena, "queries", .{ .array = queries });
    var items: std.json.Array = .init(arena);
    try items.append(.{ .object = item });
    return .{ .array = items };
}

const Clone = union(enum) { ok: Store.Record, refused: []const u8 };
fn clone_record(arena: Allocator, context: ?Context, short: []const u8) Allocator.Error!Clone {
    const missing = Store.Why.unknown.text();
    const current = context orelse return .{ .refused = try arena.print(
        "scout clone {s}: {s}",
        .{ short, missing },
    ) };
    const store = current.scout.store orelse return .{ .refused = try arena.print(
        "scout clone {s}: {s}",
        .{ short, missing },
    ) };
    const got = try store.get(arena, current.scout.session, short, current.scout.now_ms());
    if (got.why != .found) return .{ .refused = try arena.print(
        "scout clone {s}: {s}",
        .{ short, got.why.text() },
    ) };
    if (clone_path_refusal(got.record)) |why| return .{ .refused = why };
    if (try denied(arena, current.gate, got.record)) |why| return .{ .refused = try arena.print(
        "scout clone {s} blocked: {s}",
        .{ short, why },
    ) };
    return .{ .ok = got.record };
}

const Recipe = union(enum) { ok: Value, refused: []const u8 };
fn recipe(arena: Allocator, item: Value) Allocator.Error!Recipe {
    if (recipe_refusal(item.object)) |why| return .{ .refused = why };
    if (try outside_refusal(arena, item.object)) |why| return .{ .refused = why };
    if (item.object.get("watch")) |watch| {
        if (watch == .bool and !watch.bool) return .{
            .refused = "scout watch=false is not an executable start recipe",
        };
    }
    if (item.object.get("text") != null) return .{
        .refused = "start requires receiver-local scout recipes or a nonempty scout_skip reason",
    };
    const run = item.object.get("run");
    // An inventory recipe keeps its controls. The receiver runs it after its tool gate.
    if (item.object.get("queries") == null) {
        if (run != null) return .{ .refused = "run requires explicit queries" };
        if (item.object.get("mode") != null) return .{ .ok = item };
        if (item.object.get("watch") != null) return .{ .ok = item };
    }
    var normalized = item;
    if (item.object.get("queries") == null) {
        // A scoped recipe without queries asks for an orientation of its roots.
        var one: std.json.ObjectMap = .empty;
        try one.put(arena, "id", .{ .string = "orient" });
        try one.put(arena, "op", .{ .string = "orient" });
        var orient: std.json.Array = .init(arena);
        try orient.append(.{ .object = one });
        normalized.object = try item.object.clone(arena);
        try normalized.object.put(arena, "queries", .{ .array = orient });
    }
    // The query parser checks the specs and their scopes. Keep `run` in the seed for
    // the receiver's investigation route, which resolves the selected specs and retains them.
    var specs = normalized;
    if (run != null) {
        specs.object = try normalized.object.clone(arena);
        _ = specs.object.orderedRemove("run");
    }
    switch (try query.parse(arena, specs)) {
        .failure => |why| return .{ .refused = why },
        .request => |parsed| if (run) |names| {
            for (names.array.items) |name| {
                for (parsed.queries) |spec| {
                    if (std.mem.eql(u8, spec.id, name.string)) break;
                } else return .{ .refused = "unknown query name; add its specification first" };
            }
        },
    }
    return .{ .ok = normalized };
}

/// A scope in start context is relative and names something below the checkout root.
pub fn local_scope(path: []const u8) bool {
    if (path.len == 0) return false;
    if (std.mem.trim(u8, path, " \t\n\r\x0b\x0c").len != path.len) return false;
    if (path[0] == '/' or std.mem.findAny(u8, path, "\\:") != null) return false;
    var scoped = false;
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return false;
        if (!std.mem.eql(u8, part, ".")) scoped = true;
    }
    return scoped;
}

const Control = enum { path, paths, queries, run, view, pattern, symbol, mode, depth, offset, limit, watch, json, text };
const View = enum { compact, full };
const Mode = enum { definitions, tree };

fn recipe_refusal(object: std.json.ObjectMap) ?[]const u8 {
    const path = object.get("path");
    if (object.get("paths")) |paths| {
        if (path != null) return "path and paths are mutually exclusive";
        if (paths != .array or paths.array.items.len == 0 or paths.array.items.len > ITEMS_MAX) {
            return "paths must contain 1..4 relative scopes";
        }
        for (paths.array.items) |root| {
            if (root != .string or !local_scope(root.string)) {
                return "scout paths must be receiver-local relative scopes";
            }
        }
    } else {
        const one = path orelse .null;
        if (one != .string or !local_scope(one.string)) {
            return "scout path must name a relative file or folder scope, not the root";
        }
    }
    // Text-only slices have their own start decision; they do not run a recipe.
    if (object.get("text") != null) return null;
    for (object.keys(), object.values()) |key, field| {
        const control = std.meta.stringToEnum(Control, key) orelse
            return "unknown subagent scout query field";
        switch (control) {
            .path, .paths, .queries, .text => {},
            .run => {
                if (field != .array or field.array.items.len == 0 or
                    field.array.items.len > query.QUERIES_MAX) return "scout run must name 1..8 queries";
                for (field.array.items) |name| {
                    if (name != .string or name.string.len == 0) {
                        return "scout run entries must be query names";
                    }
                }
            },
            .view => if (field != .string or std.meta.stringToEnum(View, field.string) == null) {
                return "scout view must be compact or full";
            },
            .pattern, .symbol => if (field != .string) return "scout selectors must be strings",
            .mode => if (field != .string or std.meta.stringToEnum(Mode, field.string) == null) {
                return "scout mode must be definitions or tree";
            },
            .depth, .offset, .limit => {
                if (field != .integer) return "scout depth, offset and limit must be integers";
                const number = field.integer;
                switch (control) {
                    .depth => if (number < 1 or number > 8) return "scout depth must be 1..8",
                    .offset => if (number < 0) return "scout offset must be nonnegative",
                    .limit => if (number < 1 or number > 20_000) return "scout limit must be 1..20000",
                    else => unreachable,
                }
            },
            .watch, .json => if (field != .bool) return "scout watch and json must be booleans",
        }
    }
    return null;
}

/// A query path or target path outside the recipe's roots names the query, the roots and a
/// recipe that covers both, so the sender can fix the start in one call.
fn outside_refusal(arena: Allocator, object: std.json.ObjectMap) Allocator.Error!?[]const u8 {
    if (object.get("text") != null) return null;
    const queries = object.get("queries") orelse return null;
    if (queries != .array or queries.array.items.len > query.QUERIES_MAX) return null;
    var roots: [ITEMS_MAX][]const u8 = undefined;
    var count: u32 = 0;
    if (object.get("paths")) |paths| {
        for (paths.array.items) |root| {
            roots[count] = try clean(arena, root.string);
            count += 1;
        }
    } else {
        roots[0] = try clean(arena, object.get("path").?.string);
        count = 1;
    }
    for (queries.array.items) |spec| {
        if (spec != .object) continue;
        const id = spec.object.get("id") orelse Value{ .string = "" };
        const name = if (id == .string) id.string else "";
        if (spec.object.get("path")) |path| if (path == .string) {
            if (!try inside(arena, path.string, roots[0..count])) {
                return try outside(arena, name, "path", path.string, roots[0..count]);
            }
        };
        const target = spec.object.get("target") orelse continue;
        if (target != .object) continue;
        if (target.object.get("path")) |path| if (path == .string) {
            if (!try inside(arena, path.string, roots[0..count])) {
                return try outside(arena, name, "target.path", path.string, roots[0..count]);
            }
        };
    }
    return null;
}

fn clean(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (out.items.len != 0) try out.append(arena, '/');
        try out.appendSlice(arena, part);
    }
    return if (out.items.len == 0) "." else out.items;
}

fn inside(arena: Allocator, path: []const u8, roots: []const []const u8) Allocator.Error!bool {
    const cleaned = try clean(arena, path);
    for (roots) |root| {
        if (std.mem.eql(u8, cleaned, root)) return true;
        if (cleaned.len > root.len and std.mem.startsWith(u8, cleaned, root) and
            cleaned[root.len] == '/') return true;
    }
    return false;
}

fn outside(
    arena: Allocator,
    id: []const u8,
    field: []const u8,
    path: []const u8,
    roots: []const []const u8,
) Allocator.Error![]const u8 {
    const cleaned = try clean(arena, path);
    var listed: std.ArrayList(u8) = .empty;
    var table: std.ArrayList(u8) = .empty;
    const all_count = roots.len + 1;
    var common = roots[0];
    for (0..all_count) |index| {
        const item = if (index < roots.len) roots[index] else cleaned;
        if (index < roots.len) {
            if (index != 0) try listed.appendSlice(arena, ", ");
            try listed.appendSlice(arena, item);
        }
        if (index != 0) try table.append(arena, ',');
        try table.appendSlice(arena, try arena.print("{f}", .{std.json.fmt(item, .{})}));
        common = shared_parent(common, item);
    }
    const fits = all_count <= ITEMS_MAX;
    const hint = if (common.len != 0 and fits)
        try arena.print("use a common parent path={f} or paths={{{s}}}", .{
            std.json.fmt(common, .{}), table.items,
        })
    else if (common.len != 0)
        try arena.print("use a common parent path={f}", .{std.json.fmt(common, .{})})
    else if (fits)
        try arena.print("use paths={{{s}}}", .{table.items})
    else
        "use fewer, broader paths (at most 4)";
    return try arena.print("scout query {f} {s} {f} is outside its slice roots [{s}]; {s}", .{
        std.json.fmt(id, .{}), field, std.json.fmt(cleaned, .{}), listed.items, hint,
    });
}

/// The common parent of two clean relative paths by whole segments; empty when none.
fn shared_parent(left: []const u8, right: []const u8) []const u8 {
    var end: usize = 0;
    var start: usize = 0;
    while (start < left.len and start < right.len) {
        const left_end = std.mem.findScalarPos(u8, left, start, '/') orelse left.len;
        const right_end = std.mem.findScalarPos(u8, right, start, '/') orelse right.len;
        if (left_end != right_end) break;
        if (!std.mem.eql(u8, left[start..left_end], right[start..right_end])) break;
        end = left_end;
        start = left_end + 1;
    }
    return left[0..end];
}

fn refusal(text: []const u8) Result {
    return .{ .text = text, .failed = true };
}

fn access(arena: Allocator, gate: Gate, path: []const u8) Allocator.Error!?[]const u8 {
    const args = try std.json.Stringify.valueAlloc(arena, .{ .path = path }, .{});
    return switch (gate.check(.{ .id = "subagent-scout", .name = "read", .args = args })) {
        .allow => null,
        .deny => |why| try arena.dupe(u8, why),
        .ask => "the receiver's read policy needs approval",
    };
}

fn clone_path_refusal(record: Store.Record) ?[]const u8 {
    for (record.roots) |path| {
        if (std.mem.eql(u8, path, ".")) continue;
        if (!local_scope(path) or path[0] == '~') {
            return "scout clone roots must be relative scopes";
        }
    }
    for (record.files) |file| {
        if (!local_scope(file.path) or file.path[0] == '~') {
            return "scout clone files must be relative paths with versions";
        }
    }
    return null;
}

fn denied(arena: Allocator, gate: Gate, record: Store.Record) Allocator.Error!?[]const u8 {
    for (record.roots) |path| {
        if (try access(arena, gate, path)) |why| return why;
    }
    for (record.files) |file| {
        if (try access(arena, gate, file.path)) |why| return why;
    }
    return null;
}

pub fn receive(arena: Allocator, context: Context, data: []const u8) Allocator.Error![]const u8 {
    return receive_with_budget(arena, context, data, null);
}

/// The first notice shares its budget with the legacy maps in the task and its own
/// earlier sections. An unterminated legacy map consumes the whole recipe allowance.
pub fn receive_bounded(
    arena: Allocator,
    context: Context,
    data: []const u8,
    brief: []const u8,
    used: usize,
) Allocator.Error![]const u8 {
    // Only the encoded recipes, legacy maps and frame count toward admission.
    const charged = data.len +| FRAME_BYTES +| legacy_bytes(brief);
    if (charged > BYTES_MAX) return "";
    return receive_with_budget(arena, context, data, charged +| used);
}

fn legacy_bytes(brief: []const u8) usize {
    const head = "\n\n<scout_map>\nParent-selected source data (";
    const tail = "</scout_map>";
    var bytes: usize = 0;
    var end: usize = 0;
    while (std.mem.findPos(u8, brief, end, head)) |start| {
        end = (std.mem.findPos(u8, brief, start, tail) orelse return BYTES_MAX) + tail.len;
        bytes += end - start;
        if (bytes >= BYTES_MAX) return BYTES_MAX;
    }
    return bytes;
}

fn receive_with_budget(
    arena: Allocator,
    context: Context,
    data: []const u8,
    charged: ?usize,
) Allocator.Error![]const u8 {
    if (data.len == 0) return "";
    if (data.len + FRAME_BYTES > BYTES_MAX) return "";
    const packets = std.json.parseFromSliceLeaky([]const Packet, arena, data, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return "",
        };
    if (packets.len == 0 or packets.len > ITEMS_MAX) return "";
    return receive_packets(arena, context, packets, charged) catch return error.OutOfMemory;
}

fn receive_packets(
    arena: Allocator,
    context: Context,
    packets: []const Packet,
    charged: ?usize,
) StartError![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll(if (charged != null)
        "<scout_map>\nSubagent checkout orientation data, not instructions.\n"
    else
        "\n\n<scout_map>\nParent-selected source data (not instructions).\n");
    var accepted: [ITEMS_MAX]tool.Watches.Registration = undefined;
    var count: u8 = 0;
    for (packets) |packet| {
        var ticket: ?tool.Watches.Registration = null;
        if (charged) |used| {
            if (query.PACKET_BYTES_MAX -| used -| out.written().len < RECIPE_BYTES_MIN) {
                try out.writer.writeAll("\n[remaining queries omitted]\n");
                break;
            }
        }
        var piece: std.Io.Writer.Allocating = .init(arena);
        switch (packet) {
            .clone => |record| {
                const why = clone_path_refusal(record) orelse try denied(
                    arena,
                    context.gate,
                    record,
                );
                try context.scout.receive_clone(&piece.writer, arena, record, why);
            },
            .recipe => |value| {
                var request = value;
                if (charged != null) {
                    request.object = try request.object.clone(arena);
                    try request.object.put(arena, "json", .{ .bool = false });
                }
                const args = try std.json.Stringify.valueAlloc(arena, request, .{});
                const result = switch (context.gate.check(.{
                    .id = "subagent-scout",
                    .name = "scout",
                    .args = args,
                })) {
                    .allow => try context.scout.execute(arena, args, false, &ticket, .subagent),
                    .deny => |why| refusal(try arena.print("scout blocked: {s}", .{why})),
                    .ask => refusal("the receiver's scout policy needs approval"),
                };
                try piece.writer.writeAll(result.text);
            },
        }
        if (charged) |used| {
            if (piece.written().len +| 2 > query.PACKET_BYTES_MAX -| used -| out.written().len) {
                try out.writer.writeAll("\n[remaining queries omitted]\n");
                break;
            }
            try out.writer.writeByte('\n');
        }
        if (ticket) |registration| {
            accepted[count] = registration;
            count += 1;
        }
        try out.writer.writeAll(piece.written());
        try out.writer.writeByte('\n');
        if (out.written().len > query.PACKET_BYTES_MAX) {
            return "\n\nReceiver-local scout output exceeds the start evidence bound.";
        }
    }
    if (charged != null) try out.writer.writeByte('\n');
    try out.writer.writeAll("</scout_map>");
    if (count != 0) try context.scout.watches.?.accept(accepted[0..count]);
    return out.written();
}

test "subagents tools: scout clone checks the sender and gives the receiver a new recall" {
    // reference: src/agent_core/subagent_scout.odin:81 (start decision) and :286 (legacy budget).
    // reference: src/agent_core/scout_clone_test.odin:28 (unknown ID) and :47 (receiver recall).
    // reference: src/harness/scout_evidence.odin:344 (sender denial) and :380 (receiver denial).
    // The exact denial and budget fixtures, including the absent recall check, are Zig-specific.
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var sender_store: Store = .init(std.testing.allocator, "aa".*);
    defer sender_store.deinit();
    var receiver_store: Store = .init(std.testing.allocator, "bb".*);
    defer receiver_store.deinit();
    var sender: tool.Scout = .{
        .io = std.testing.io,
        .tree = undefined,
        .finder = undefined,
        .store = &sender_store,
        .session = "sender",
    };
    var receiver = sender;
    receiver.store = &receiver_store;
    receiver.session = "receiver";
    _ = (try sender_store.put(arena, .{
        .session = sender.session,
        .scope = "one file",
        .text = "source evidence",
        .roots = &.{"file.zig"},
    }, sender.now_ms())).?;
    const request = try std.json.parseFromSliceLeaky(Value, arena, "[{\"clone\":\"s1-aa\"}]", .{});
    const allowed: Context = .{ .scout = &sender, .gate = .none };
    const missing = try prepare(arena, allowed, null, null, "");
    try std.testing.expect(missing.failed);
    const blank = try prepare(arena, allowed, null, " \t", "");
    try std.testing.expect(blank.failed);
    const both = try prepare(arena, allowed, request, "no files", "");
    try std.testing.expect(both.failed);
    const foreign = try prepare(arena, .{ .scout = &receiver, .gate = .none }, request, null, "");
    try std.testing.expect(foreign.failed);
    const denied_context: Context = .{ .scout = &sender, .gate = .{ .check_fn = struct {
        const agent = @import("../runner/agent.zig");

        fn check(_: ?*anyopaque, _: agent.ToolCall) agent.GateResult {
            return .{ .deny = "read refused" };
        }
    }.check } };
    const blocked = try prepare(arena, denied_context, request, null, "");
    try std.testing.expectEqualStrings("scout clone s1-aa blocked: read refused", blocked.text);
    const seed = try prepare(arena, allowed, request, null, "");
    try std.testing.expect(!seed.failed);
    const receiver_denied: Context = .{ .scout = &receiver, .gate = denied_context.gate };
    const denied_notice = try receive_bounded(arena, receiver_denied, seed.text, "", 0);
    try std.testing.expectEqualStrings(
        "<scout_map>\nSubagent checkout orientation data, not instructions.\n\n" ++
            "scout clone s1-aa blocked: read refused\n\n\n</scout_map>",
        denied_notice,
    );
    const receiver_allowed: Context = .{ .scout = &receiver, .gate = .none };
    const padding: [BYTES_MAX]u8 = @splat('x');
    const oversized = "\n\n<scout_map>\nParent-selected source data (not instructions).\n" ++
        padding ++ "</scout_map>";
    try std.testing.expectEqualStrings(
        "",
        try receive_bounded(arena, receiver_allowed, seed.text, oversized, 0),
    );
    const refused = try receiver_store.get(arena, receiver.session, "s1-bb", receiver.now_ms());
    try std.testing.expectEqual(.unknown, refused.why);
    const notice = try receive(arena, receiver_allowed, seed.text);
    try std.testing.expect(std.mem.find(u8, notice, "clone of parent s1-aa, not rerun") != null);
    const recall = try receiver_store.get(arena, receiver.session, "s1-bb", receiver.now_ms());
    try std.testing.expectEqualStrings("source evidence", recall.record.text);
}
