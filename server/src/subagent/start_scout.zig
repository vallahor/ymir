//! Validate explicit scout handoffs and give the subagent its own recall of cloned evidence.
const std = @import("std");
const tool = @import("../scout/tool.zig");
const query = @import("../scout/query.zig");
const missing_hint = @import("../scout/missing_hint.zig");
const Store = @import("../scout/store.zig");
const confine = @import("../search/confine.zig");
const Gate = @import("../runner/agent.zig").Gate;
const query_session = @import("../runner/query_session.zig");
const context_budget = @import("../codemode/context_budget.zig");
const handoff = @import("handoff.zig");
const input_check = @import("input_check.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Result = @import("../codemode/catalog.zig").Result;
const BYTES_MAX = 8192;
const ADMIT_BYTES_MAX: usize =
    context_budget.ContextBudget.for_tier(.huge).query_handoff_bytes_max;
const FRAME_BYTES = 256;
const ITEMS_MAX = 4;
const RECIPE_BYTES_MIN = 2048;
/// Words of a task that the disk is asked about at most.
const NAME_CHECKS_MAX = 64;
const StartError = Allocator.Error || std.Io.Writer.Error;
const Packet = union(enum) { clone: Store.Record, recipe: Value };
const BAD_QUERY_HANDOFF =
    "a query handoff takes query={{clone=\"<qid>\"}} " ++
    "(omit query= when target paths are named in task)";

pub const Context = struct {
    scout: *tool.Scout,
    gate: Gate,
    query_handles: ?*const query_session.VirtualHandleStore = null,
    /// Parent checkout root (`<top>`) when the receiver runs in a separate worktree.
    parent_checkout: ?[]const u8 = null,
};

/// Whether `query_skip` derives from named files in the read root or skips them.
pub const SkipPolicy = enum {
    derive_named_source,
    allow_named_source,
};

pub const Options = struct {
    /// Override the checkout root used to resolve named paths; null: sender's checkout.
    root: ?[]const u8 = null,
    skip_policy: SkipPolicy = .derive_named_source,
    /// When set, a missing scout/query_skip with no named paths returns the typed
    /// `input_check.InputRefusal.no_scout` refusal for this verb.
    verb: ?input_check.StartVerb = null,
    /// Optional `query={{clone="<qid>"}}` handoff packets composed with `scout`/`query_skip`.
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
                    return refusal(BAD_QUERY_HANDOFF);
                if (clone_val != .string or clone_val.string.len == 0 or qv.object.count() != 1) {
                    return refusal(BAD_QUERY_HANDOFF);
                }
                try combined_items.append(arena, qv);
                has_query_clones = true;
            },
            .array => |arr| {
                if (arr.items.len == 0 or arr.items.len > ITEMS_MAX) {
                    return refusal("query must contain 1..4 clone objects");
                }
                for (arr.items) |it| {
                    if (it != .object) return refusal(BAD_QUERY_HANDOFF);
                    const clone_val = it.object.get("clone") orelse
                        return refusal(BAD_QUERY_HANDOFF);
                    const bad_clone = clone_val != .string or clone_val.string.len == 0;
                    if (bad_clone or it.object.count() != 1) return refusal(BAD_QUERY_HANDOFF);
                    try combined_items.append(arena, it);
                }
                has_query_clones = true;
            },
            else => return refusal(BAD_QUERY_HANDOFF),
        }
    }

    if (skip) |reason| {
        if (std.mem.trim(u8, reason, " \t\r\n").len == 0) {
            return refusal("query_skip must be a nonempty reason");
        }
        if (reason.len > BYTES_MAX) return refusal("query_skip reason is too large");
        if (scout != null) return refusal("choose scout or query_skip, not both");
        if (!has_query_clones) {
            switch (options.skip_policy) {
                .allow_named_source => return .{ .text = "" },
                .derive_named_source => {
                    const named = try named_paths(arena, context, task, options.root);
                    if (named.len == 0) return .{ .text = "" };
                    // The task names checkout source: ignore query_skip and derive the query.
                    const nr = try named_recipe(arena, named);
                    try combined_items.appendSlice(arena, nr.array.items);
                },
            }
        }
    }

    if (scout) |sv| {
        if (sv != .array or sv.array.items.len == 0 or sv.array.items.len > ITEMS_MAX) {
            return refusal("scout must contain 1..4 scoped objects");
        }
        try combined_items.appendSlice(arena, sv.array.items);
    } else if (!has_query_clones and combined_items.items.len == 0) {
        const named = try named_paths(arena, context, task, options.root);
        if (named.len != 0) {
            const nr = try named_recipe(arena, named);
            try combined_items.appendSlice(arena, nr.array.items);
        } else if (options.verb != .review and
            options.verb != .eval and
            input_check.task_names_repo_path(task))
        {
            return .{ .text = "" };
        } else if (options.verb) |verb| {
            return refusal(try input_check.refusal_text(arena, .{
                .refusal = .no_query,
                .verb = verb,
                .field = "query",
            }));
        } else {
            return refusal(
                "start requires a query handoff or a nonempty query_skip reason",
            );
        }
    }
    if (combined_items.items.len == 0 or combined_items.items.len > ITEMS_MAX) {
        return refusal("query handoff must contain 1..4 items total");
    }
    var packets: [ITEMS_MAX]Packet = undefined;
    var cloned = false;
    for (combined_items.items, packets[0..combined_items.items.len]) |item, *packet| {
        if (item != .object) return refusal("each scout object needs a scoped path");
        if (item.object.get("clone")) |clone| {
            if (clone != .string or item.object.count() != 1) {
                return refusal("a query clone takes only clone=\"<qid>\"");
            }
            const record = try clone_record(arena, context, clone.string, options.root);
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
    const max_bytes = handoff.active_handoff_bytes_max();
    var data = try std.json.Stringify.valueAlloc(arena, slice, .{});
    if (data.len + FRAME_BYTES > max_bytes) {
        if (!cloned) return refusal("scout selection is too large; select fewer scopes");
        if (try trim_clones(arena, slice, max_bytes - FRAME_BYTES)) |trimmed| {
            data = trimmed;
        } else {
            return refusal(try arena.print(
                "query clones encode to {d} bytes; a subagent start takes " ++
                    "at most {d}; clone a narrower result",
                .{ data.len, max_bytes - FRAME_BYTES },
            ));
        }
    }
    return .{ .text = data };
}

const CLONE_TRIM_NOTE = "\n[… trimmed to fit subagent start budget]";
const CLONE_TRIM_NOTE_MAX_ENC: usize = 96;
const CLONE_TEXT_MIN: usize = 128;

/// Compacts oversized `.clone` packet texts at clean line/UTF-8 boundaries so normal
/// `query={{clone="id"}}` handoffs fit within `max_bytes`, keeping leading rows and a
/// row-count summary note. Returns null only when un-trimmable packet metadata alone
/// exceeds `max_bytes`.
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
    var base_json = try std.json.Stringify.valueAlloc(arena, packets, .{});
    const min_note_needed = clone_count * (CLONE_TRIM_NOTE_MAX_ENC + 16);
    const min_needed = clone_count * (CLONE_TEXT_MIN + CLONE_TRIM_NOTE_MAX_ENC + 16);
    var text_needed: usize = 0;
    for (packets, 0..) |packet, i| {
        if (packet == .clone) text_needed += json_escaped_len(originals[i]);
    }
    // The texts keep at most half of the budget from the cited paths.
    const text_reserve = @max(min_needed, @min(text_needed, max_bytes / 2));
    if (base_json.len + text_reserve > max_bytes) {
        try cut_files(arena, packets, base_json.len, max_bytes -| text_reserve);
        base_json = try std.json.Stringify.valueAlloc(arena, packets, .{});
    }
    if (base_json.len + min_note_needed > max_bytes) {
        try cut_roots(arena, packets, base_json.len, max_bytes -| min_note_needed);
        base_json = try std.json.Stringify.valueAlloc(arena, packets, .{});
    }
    if (base_json.len + min_note_needed > max_bytes) {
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

    const per_big_enc = if (big_count > 0)
        (remaining / big_count) -| CLONE_TRIM_NOTE_MAX_ENC
    else
        0;
    var per_budgets: [ITEMS_MAX]usize = @splat(per_big_enc);
    for (packets, 0..) |*packet, i| {
        if (!trimmed_flags[i]) continue;
        packet.clone.text = try trim_text_to_json_budget(arena, originals[i], per_budgets[i]);
    }
    var encoded = try std.json.Stringify.valueAlloc(arena, packets, .{});
    if (encoded.len <= max_bytes) return encoded;

    // Tighten cleanly if exact JSON overhead exceeded the estimate.
    var attempt: u8 = 0;
    while (encoded.len > max_bytes and attempt < 4) : (attempt += 1) {
        var over = encoded.len - max_bytes;
        var reduced = false;
        for (packets, 0..) |*packet, i| {
            if (!trimmed_flags[i] or over == 0) continue;
            if (per_budgets[i] == 0) continue;
            const cut = @min(per_budgets[i], over);
            per_budgets[i] -= cut;
            over -= cut;
            packet.clone.text = try trim_text_to_json_budget(arena, originals[i], per_budgets[i]);
            reduced = true;
        }
        encoded = try std.json.Stringify.valueAlloc(arena, packets, .{});
        if (encoded.len <= max_bytes) return encoded;
        if (!reduced) break;
    }

    for (packets, 0..) |*packet, i| {
        if (packet.* == .clone) packet.clone.text = originals[i];
    }
    return null;
}

/// Cuts extra `roots` entries from the end of the clone that has the most (keeping at least 1)
/// until `target_bytes` is reached.
fn cut_roots(
    arena: Allocator,
    packets: []Packet,
    encoded_bytes: usize,
    target_bytes: usize,
) Allocator.Error!void {
    var bytes = encoded_bytes;
    var cuts: u32 = 0;
    while (bytes > target_bytes and cuts < FILE_CUTS_MAX) : (cuts += 1) {
        var most: ?*Store.Record = null;
        for (packets) |*packet| {
            if (packet.* != .clone) continue;
            if (packet.clone.roots.len <= 1) continue;
            if (most == null or packet.clone.roots.len > most.?.roots.len) most = &packet.clone;
        }
        const record = most orelse return;
        const kept = record.roots.len - 1;
        bytes -|= (try std.json.Stringify.valueAlloc(arena, record.roots[kept], .{})).len;
        record.roots = record.roots[0..kept];
    }
}
/// The cited files a start can cut: each clone holds no more than a Store record does.
const FILE_CUTS_MAX: u32 = ITEMS_MAX * (Store.FILES_MAX + Store.ACCESS_PATHS_MAX);

/// Cuts cited files from the end of the clone that has the most, until the packets encode to
/// `target_bytes` or less or no file is left. A clone that lost a file has `files_cut` set.
fn cut_files(
    arena: Allocator,
    packets: []Packet,
    encoded_bytes: usize,
    target_bytes: usize,
) Allocator.Error!void {
    var bytes = encoded_bytes;
    var cuts: u32 = 0;
    while (bytes > target_bytes and cuts < FILE_CUTS_MAX) : (cuts += 1) {
        var most: ?*Store.Record = null;
        for (packets) |*packet| {
            if (packet.* != .clone) continue;
            if (most == null or packet.clone.files.len > most.?.files.len) most = &packet.clone;
        }
        const record = most orelse return;
        if (record.files.len == 0) return;
        const kept = record.files.len - 1;
        // Its separator is not counted: the estimate never cuts too few.
        bytes -|= (try std.json.Stringify.valueAlloc(arena, record.files[kept], .{})).len;
        record.files = record.files[0..kept];
        record.files_cut = true;
    }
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

fn count_rows(text: []const u8) usize {
    if (text.len == 0) return 0;
    var rows: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (line.len > 0) rows += 1;
    }
    return rows;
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
    const kept_rows = count_rows(text[0..end]);
    const total_rows = count_rows(text);
    const note = if (total_rows > kept_rows)
        try std.fmt.allocPrint(
            arena,
            "\n[… kept {d} of {d} rows; trimmed to fit subagent start budget]",
            .{ kept_rows, total_rows },
        )
    else
        CLONE_TRIM_NOTE;
    return std.mem.concat(arena, u8, &.{ text[0..end], note });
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
    var paths: std.json.Array = .empty;
    for (named) |path| try paths.append(arena, .{ .string = path });
    var spec: std.json.ObjectMap = .empty;
    try spec.put(arena, "id", .{ .string = "named" });
    try spec.put(arena, "op", .{ .string = "symbols" });
    var queries: std.json.Array = .empty;
    try queries.append(arena, .{ .object = spec });
    var item: std.json.ObjectMap = .empty;
    try item.put(arena, "paths", .{ .array = paths });
    try item.put(arena, "queries", .{ .array = queries });
    var items: std.json.Array = .empty;
    try items.append(arena, .{ .object = item });
    return .{ .array = items };
}

const Clone = union(enum) { ok: Store.Record, refused: []const u8 };
fn extract_handle_scope(
    arena: Allocator,
    vh: *const query_session.VirtualHandle,
) Allocator.Error![]const u8 {
    if (vh.spec_json.len > 0) {
        const parsed = std.json.parseFromSliceLeaky(Value, arena, vh.spec_json, .{
            .allocate = .alloc_always,
        }) catch null;
        if (parsed) |pv| {
            if (pv == .object) {
                if (pv.object.get("from")) |fv| {
                    if (fv == .string and fv.string.len > 0) {
                        return arena.print("query:{s}", .{fv.string});
                    }
                }
            }
        }
    }
    return arena.print("query:{s}", .{@tagName(vh.backend)});
}

fn append_unique_root(
    arena: Allocator,
    roots: *std.ArrayList([]const u8),
    path: []const u8,
) Allocator.Error!void {
    for (roots.items) |existing| {
        if (std.mem.eql(u8, existing, path)) return;
    }
    try roots.append(arena, try arena.dupe(u8, path));
}

fn append_unique_file(
    arena: Allocator,
    files: *std.ArrayList(Store.File),
    path: []const u8,
) Allocator.Error!void {
    for (files.items) |existing| {
        if (std.mem.eql(u8, existing.path, path)) return;
    }
    try files.append(arena, .{ .path = try arena.dupe(u8, path), .version = null });
}

fn derive_spec_paths(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    short: []const u8,
    spec_json: []const u8,
    roots: *std.ArrayList([]const u8),
    files: *std.ArrayList(Store.File),
) Allocator.Error!?[]const u8 {
    if (spec_json.len == 0) return null;
    const parsed = std.json.parseFromSliceLeaky(Value, arena, spec_json, .{
        .allocate = .alloc_always,
    }) catch return try arena.print(
        "query clone {s} blocked: query specification is invalid",
        .{short},
    );
    if (parsed != .object) {
        return try arena.print(
            "query clone {s} blocked: query specification is invalid",
            .{short},
        );
    }
    const obj = parsed.object;
    if (obj.get("project")) |pv| {
        if (pv != .null and (pv != .string or pv.string.len > 0)) {
            return try arena.print(
                "query clone {s} blocked: cross-project query handle cannot be cloned",
                .{short},
            );
        }
    }

    const root_fields = [_]struct { key: []const u8, allow_array: bool }{
        .{ .key = "path", .allow_array = false },
        .{ .key = "paths", .allow_array = true },
    };
    for (root_fields) |rf| {
        const val = obj.get(rf.key) orelse continue;
        switch (val) {
            .null => {},
            .string => |s| switch (try query_session.confine_checkout_path(arena, io, root, s)) {
                .empty => {},
                .root => try append_unique_root(arena, roots, "."),
                .relative => |rel| try append_unique_root(arena, roots, rel),
            },
            .array => |arr| {
                if (!rf.allow_array) return "query clone roots must be relative scopes";
                for (arr.items) |it| {
                    if (it != .string) return "query clone roots must be relative scopes";
                    switch (try query_session.confine_checkout_path(arena, io, root, it.string)) {
                        .empty => {},
                        .root => try append_unique_root(arena, roots, "."),
                        .relative => |rel| try append_unique_root(arena, roots, rel),
                    }
                }
            },
            else => return "query clone roots must be relative scopes",
        }
    }

    const bad_file = "query clone files must be relative paths with versions";
    if (obj.get("files")) |fv| {
        switch (fv) {
            .null => {},
            .string => |s| switch (try query_session.confine_checkout_path(arena, io, root, s)) {
                .empty => {},
                .relative => |rel| try append_unique_file(arena, files, rel),
                .root => return bad_file,
            },
            .array => |arr| {
                for (arr.items) |it| {
                    if (it != .string) return bad_file;
                    switch (try query_session.confine_checkout_path(arena, io, root, it.string)) {
                        .empty => {},
                        .relative => |rel| try append_unique_file(arena, files, rel),
                        .root => return bad_file,
                    }
                }
            },
            else => return bad_file,
        }
    }

    const NamedDb = @import("query.zig").NamedDb;
    if (obj.get("db")) |dv| {
        switch (dv) {
            .null => {},
            .string => |db_str| {
                if (db_str.len == 0) {} else if (std.meta.stringToEnum(NamedDb, db_str)) |named| {
                    switch (named) {
                        .project, .planner, .ymir => {},
                        .session => return try arena.print(
                            "query clone {s} blocked: session database handle cannot be cloned",
                            .{short},
                        ),
                    }
                } else if (std.ascii.endsWithIgnoreCase(db_str, ".db")) {
                    switch (try query_session.confine_checkout_path(arena, io, root, db_str)) {
                        .relative => |rel| try append_unique_file(arena, files, rel),
                        .empty, .root => return bad_file,
                    }
                } else {
                    return try arena.print(
                        "query clone {s} blocked: session database handle cannot be cloned",
                        .{short},
                    );
                }
            },
            else => return bad_file,
        }
    }

    return null;
}

fn clone_record(
    arena: Allocator,
    context: ?Context,
    short: []const u8,
    root_override: ?[]const u8,
) Allocator.Error!Clone {
    const missing = Store.Why.unknown.text();
    const current = context orelse return .{ .refused = try arena.print(
        "query clone {s}: {s}",
        .{ short, missing },
    ) };

    var scout_why: ?Store.Why = null;
    if (current.scout.store) |store| {
        const got = try store.get(arena, current.scout.session, short, current.scout.now_ms());
        switch (got.why) {
            .found => {
                if (clone_path_refusal(got.record)) |why| return .{ .refused = why };
                if (try denied(arena, current.gate, got.record)) |why| {
                    return .{ .refused = try arena.print(
                        "query clone {s} blocked: {s}",
                        .{ short, why },
                    ) };
                }
                return .{ .ok = got.record };
            },
            .foreign => {
                // Never fall through to query_handles for another session's scout handle.
                return .{ .refused = try arena.print(
                    "query clone {s}: {s}",
                    .{ short, got.why.text() },
                ) };
            },
            .unknown => scout_why = got.why,
        }
    }

    if (current.query_handles) |handles| {
        if (handles.get(short)) |vh| {
            // The Store answered first: a `.repo` handle comes here only when the Store holds
            // no record of it (a grep qid, or a query whose record ended).
            if (!vh.cloneable) {
                return .{ .refused = try arena.print(
                    "query clone {s} blocked: query target is not cloneable across sessions",
                    .{short},
                ) };
            }
            var roots_list: std.ArrayList([]const u8) = .empty;
            var files_list: std.ArrayList(Store.File) = .empty;
            for (vh.paths) |path| {
                try append_unique_file(arena, &files_list, path);
            }
            const fallback_root = if (current.scout.store) |s|
                s.root
            else
                current.scout.tree.checkout;
            const checkout_root = if (root_override) |ov|
                (if (ov.len > 0) ov else fallback_root)
            else
                fallback_root;
            if (try derive_spec_paths(
                arena,
                current.scout.io,
                checkout_root,
                short,
                vh.spec_json,
                &roots_list,
                &files_list,
            )) |spec_why| {
                return .{ .refused = spec_why };
            }
            const scope = try extract_handle_scope(arena, vh);
            const compact_text = try handoff.format_query_packet_toon(
                arena,
                vh.qid,
                scope,
                vh.text,
                handoff.active_handoff_bytes_max() -| FRAME_BYTES,
            );
            const record: Store.Record = .{
                .short = try arena.dupe(u8, vh.qid),
                .session = current.scout.session,
                .scope = scope,
                .text = compact_text,
                .files = files_list.items,
                .roots = roots_list.items,
            };
            if (clone_path_refusal(record)) |why| return .{ .refused = why };
            if (try denied(arena, current.gate, record)) |why| {
                return .{ .refused = try arena.print(
                    "query clone {s} blocked: {s}",
                    .{ short, why },
                ) };
            }
            return .{ .ok = record };
        }
    }

    const why_text = if (scout_why) |w| w.text() else missing;
    return .{ .refused = try arena.print("query clone {s}: {s}", .{ short, why_text }) };
}

const Recipe = union(enum) { ok: Value, refused: []const u8 };
fn recipe(arena: Allocator, item: Value) Allocator.Error!Recipe {
    if (recipe_refusal(item.object)) |why| return .{ .refused = why };
    if (item.object.get("watch")) |watch| {
        if (watch == .bool and !watch.bool) return .{
            .refused = "scout watch=false is not an executable start recipe",
        };
    }
    if (item.object.get("text") != null) return .{
        .refused = "start requires a query handoff or a nonempty query_skip reason",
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
        var orient: std.json.Array = .empty;
        try orient.append(arena, .{ .object = one });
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
            return "query clone roots must be relative scopes";
        }
    }
    for (record.files) |file| {
        if (!local_scope(file.path) or file.path[0] == '~') {
            return "query clone files must be relative paths with versions";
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
    return receive_with_budget(arena, context, data, null, 0);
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
    if (data.len == 0) return "";
    if (data.len +| FRAME_BYTES > ADMIT_BYTES_MAX) return "";
    const active_max = handoff.active_handoff_bytes_max();
    const legacy = legacy_bytes(brief, active_max);
    // If legacy maps in the brief alone fill the receiver's handoff budget, omit the seed.
    if (legacy +| FRAME_BYTES >= active_max) return "";
    // Charge frame, legacy maps, and prior sections (never double-charge `.clone` bytes).
    return receive_with_budget(arena, context, data, FRAME_BYTES +| legacy +| used, legacy);
}

fn legacy_bytes(brief: []const u8, max_bytes: usize) usize {
    const head = "\n\n<scout_map>\nParent-selected source data (";
    const tail = "</scout_map>";
    var bytes: usize = 0;
    var end: usize = 0;
    while (std.mem.findPos(u8, brief, end, head)) |start| {
        end = (std.mem.findPos(u8, brief, start, tail) orelse return max_bytes) + tail.len;
        bytes += end - start;
        if (bytes >= max_bytes) return max_bytes;
    }
    return bytes;
}

fn trim_clone_plain_text(
    arena: Allocator,
    text: []const u8,
    max_bytes: usize,
) Allocator.Error![]const u8 {
    if (text.len <= max_bytes) return text;
    if (max_bytes <= CLONE_TRIM_NOTE.len) {
        var end = max_bytes;
        while (end > 0 and end < text.len and (text[end] & 0xC0) == 0x80) end -= 1;
        return text[0..end];
    }
    var end = max_bytes - CLONE_TRIM_NOTE.len;
    while (end > 0 and end < text.len and (text[end] & 0xC0) == 0x80) end -= 1;
    if (std.mem.findScalarLast(u8, text[0..end], '\n')) |nl| {
        if (nl >= end / 2) end = nl;
    }
    return std.mem.concat(arena, u8, &.{ text[0..end], CLONE_TRIM_NOTE });
}

fn compute_receiver_clone_texts(
    arena: Allocator,
    packets: []const Packet,
    clone_budget: usize,
) Allocator.Error![ITEMS_MAX]?[]const u8 {
    var out: [ITEMS_MAX]?[]const u8 = .{ null, null, null, null };
    var clone_count: usize = 0;
    var total_bytes: usize = 0;
    for (packets) |packet| {
        if (packet == .clone) {
            clone_count += 1;
            total_bytes +|= packet.clone.text.len;
        }
    }
    if (clone_count == 0 or total_bytes <= clone_budget) return out;

    var remaining = clone_budget;
    var big_count: usize = 0;
    var is_big: [ITEMS_MAX]bool = .{ false, false, false, false };
    for (packets, 0..) |packet, i| {
        if (packet != .clone) continue;
        const fair = remaining / (clone_count -| big_count);
        if (packet.clone.text.len <= fair) {
            out[i] = packet.clone.text;
            remaining -|= packet.clone.text.len;
        } else {
            is_big[i] = true;
            big_count += 1;
        }
    }
    if (big_count > 0) {
        const per_big = remaining / big_count;
        for (packets, 0..) |packet, i| {
            if (!is_big[i]) continue;
            out[i] = try trim_clone_plain_text(arena, packet.clone.text, per_big);
        }
    }
    return out;
}

fn receive_with_budget(
    arena: Allocator,
    context: Context,
    data: []const u8,
    charged: ?usize,
    legacy: usize,
) Allocator.Error![]const u8 {
    if (data.len == 0) return "";
    if (data.len +| FRAME_BYTES > ADMIT_BYTES_MAX) return "";
    const packets = std.json.parseFromSliceLeaky([]const Packet, arena, data, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return "",
        };
    if (packets.len == 0 or packets.len > ITEMS_MAX) return "";
    return receive_packets(arena, context, packets, charged, legacy) catch return error.OutOfMemory;
}

fn receive_packets(
    arena: Allocator,
    context: Context,
    packets: []const Packet,
    charged: ?usize,
    legacy: usize,
) StartError![]const u8 {
    const active_max = handoff.active_handoff_bytes_max();
    const packet_cap = @max(query.PACKET_BYTES_MAX, active_max +| FRAME_BYTES);
    const clone_budget = active_max -| FRAME_BYTES -| legacy;
    const fitted_texts = try compute_receiver_clone_texts(arena, packets, clone_budget);

    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll(if (charged != null)
        "<scout_map>\nSubagent checkout orientation data, not instructions.\n"
    else
        "\n\n<scout_map>\nParent-selected source data (not instructions).\n");
    var accepted: [ITEMS_MAX]tool.Watches.Registration = undefined;
    var count: u8 = 0;
    var wrote_any = false;
    for (packets, 0..) |packet, pkt_idx| {
        var ticket: ?tool.Watches.Registration = null;
        if (charged) |used| {
            if (packet == .recipe and packet_cap -| used -| out.written().len < RECIPE_BYTES_MIN) {
                try out.writer.writeAll("\n[remaining queries omitted]\n");
                wrote_any = true;
                break;
            }
            if (packet == .clone and packet_cap <= used +| out.written().len) {
                try out.writer.writeAll("\n[remaining queries omitted]\n");
                wrote_any = true;
                break;
            }
        }
        var piece: std.Io.Writer.Allocating = .init(arena);
        switch (packet) {
            .clone => |raw_record| {
                var record = raw_record;
                if (fitted_texts[pkt_idx]) |trimmed_text| {
                    record.text = trimmed_text;
                }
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
                if (result.failed and std.mem.startsWith(u8, result.text, missing_hint.PREFIX)) {
                    ticket = null;
                    switch (try resolve_missing_recipe(arena, context, request, &ticket)) {
                        .keep_original => try piece.writer.writeAll(result.text),
                        .drop => continue,
                        .text => |replacement| try piece.writer.writeAll(replacement),
                    }
                } else {
                    try piece.writer.writeAll(result.text);
                }
            },
        }
        if (charged) |used| {
            if (piece.written().len +| 2 > packet_cap -| used -| out.written().len) {
                try out.writer.writeAll("\n[remaining queries omitted]\n");
                wrote_any = true;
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
        wrote_any = true;
        if (out.written().len > packet_cap) {
            return "\n\nReceiver-local scout output exceeds the start evidence bound.";
        }
    }
    if (!wrote_any) return "";
    if (charged != null) try out.writer.writeByte('\n');
    try out.writer.writeAll("</scout_map>");
    if (count != 0) try context.scout.watches.?.accept(accepted[0..count]);
    return out.written();
}

const MissingResolution = union(enum) {
    keep_original,
    drop,
    text: []const u8,
};

fn trim_trailing_slashes(path: []const u8) []const u8 {
    if (path.len <= 1) return path;
    const trimmed = std.mem.trimEnd(u8, path, "/");
    return if (trimmed.len == 0) "/" else trimmed;
}

fn parent_top(context: Context) ?[]const u8 {
    const raw = context.parent_checkout orelse return null;
    if (raw.len == 0) return null;
    const top = trim_trailing_slashes(raw);
    const recv = trim_trailing_slashes(context.scout.access_tree().checkout);
    if (recv.len > 0 and std.mem.eql(u8, top, recv)) return null;
    return top;
}

fn exists_in_parent(io: std.Io, top: []const u8, rel_path: []const u8) bool {
    var dir = std.Io.Dir.cwd().openDir(io, top, .{}) catch return false;
    defer dir.close(io);
    const kind = confine.kind_of(io, dir, rel_path) catch return false;
    return kind == .file or kind == .directory;
}

fn path_in_roots(path: []const u8, roots: []const []const u8) bool {
    for (roots) |root| {
        if (std.mem.eql(u8, path, root)) return true;
        if (std.mem.startsWith(u8, path, root) and
            path.len > root.len and path[root.len] == '/')
        {
            return true;
        }
    }
    return false;
}

/// Resolves a recipe that failed with `missing_hint.PREFIX` in the receiver checkout.
/// Keeps paths present in the receiver (or denied by read_scope), writes a one-line
/// parent-checkout pointer for missing paths present in `<top>`, and drops paths absent
/// from both checkouts.
fn resolve_missing_recipe(
    arena: Allocator,
    context: Context,
    request: Value,
    ticket: *?tool.Watches.Registration,
) StartError!MissingResolution {
    if (request != .object) return .keep_original;
    var raw_paths: [ITEMS_MAX][]const u8 = undefined;
    var raw_count: usize = 0;
    var used_array = false;
    if (request.object.get("paths")) |paths_val| {
        if (paths_val != .array or paths_val.array.items.len == 0 or
            paths_val.array.items.len > ITEMS_MAX) return .keep_original;
        used_array = true;
        for (paths_val.array.items) |item| {
            if (item != .string) return .keep_original;
            raw_paths[raw_count] = item.string;
            raw_count += 1;
        }
    } else if (request.object.get("path")) |path_val| {
        if (path_val != .string) return .keep_original;
        raw_paths[0] = path_val.string;
        raw_count = 1;
    } else {
        return .keep_original;
    }

    const tree = context.scout.access_tree();
    const top = parent_top(context);
    var kept_raw: [ITEMS_MAX][]const u8 = undefined;
    var kept_clean: [ITEMS_MAX][]const u8 = undefined;
    var kept_count: usize = 0;
    var parent_only: [ITEMS_MAX][]const u8 = undefined;
    var parent_count: usize = 0;
    var missing_count: usize = 0;

    for (raw_paths[0..raw_count]) |raw| {
        const cleaned = try clean(arena, raw);
        if ((try tree.denied(arena, cleaned)).len != 0 or tree.kind(cleaned) != null) {
            kept_raw[kept_count] = raw;
            kept_clean[kept_count] = cleaned;
            kept_count += 1;
            continue;
        }
        missing_count += 1;
        const parent = top orelse continue;
        const full = try std.fs.path.join(arena, &.{ parent, cleaned });
        if (tree.read_scope) |scope| {
            if ((try scope.check(scope.context, arena, full)).len != 0) continue;
        }
        if (!exists_in_parent(context.scout.io, parent, cleaned)) continue;
        var dup = false;
        for (parent_only[0..parent_count]) |seen| {
            if (std.mem.eql(u8, seen, cleaned)) {
                dup = true;
                break;
            }
        }
        if (!dup) {
            parent_only[parent_count] = cleaned;
            parent_count += 1;
        }
    }

    if (missing_count == 0) return .keep_original;

    var out: std.Io.Writer.Allocating = .init(arena);
    if (kept_count > 0) {
        var filtered = request;
        filtered.object = try request.object.clone(arena);
        if (used_array) {
            var arr: std.json.Array = .empty;
            for (kept_raw[0..kept_count]) |p| try arr.append(arena, .{ .string = p });
            try filtered.object.put(arena, "paths", .{ .array = arr });
        } else {
            try filtered.object.put(arena, "path", .{ .string = kept_raw[0] });
        }
        var run_filtered = true;
        if (filtered.object.get("queries")) |qval| {
            if (qval == .array and qval.array.items.len <= query.QUERIES_MAX) {
                var kept_queries: std.json.Array = .empty;
                for (qval.array.items) |qitem| {
                    if (qitem == .object) {
                        if (qitem.object.get("path")) |qp| {
                            if (qp == .string) {
                                const qclean = try clean(arena, qp.string);
                                if (!path_in_roots(qclean, kept_clean[0..kept_count])) continue;
                            }
                        }
                    }
                    try kept_queries.append(arena, qitem);
                }
                if (kept_queries.items.len == 0) {
                    run_filtered = false;
                } else {
                    try filtered.object.put(arena, "queries", .{ .array = kept_queries });
                }
            }
        }
        if (run_filtered) {
            const fargs = try std.json.Stringify.valueAlloc(arena, filtered, .{});
            const fres = switch (context.gate.check(.{
                .id = "subagent-scout",
                .name = "scout",
                .args = fargs,
            })) {
                .allow => try context.scout.execute(arena, fargs, false, ticket, .subagent),
                .deny => |why| refusal(try arena.print("scout blocked: {s}", .{why})),
                .ask => refusal("the receiver's scout policy needs approval"),
            };
            if (!fres.failed or !std.mem.startsWith(u8, fres.text, missing_hint.PREFIX)) {
                try out.writer.writeAll(fres.text);
            }
        }
    }

    if (parent_count > 0) {
        const prefix = if (std.mem.eql(u8, top.?, "/")) "" else top.?;
        for (parent_only[0..parent_count]) |path| {
            if (out.written().len > 0) try out.writer.writeByte('\n');
            try out.writer.print(
                "{s}: not in this checkout; it is in the parent checkout: read it at {s}/{s}",
                .{ path, prefix, path },
            );
        }
    }

    if (out.written().len == 0) return .drop;
    return .{ .text = out.written() };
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
    try std.testing.expectEqualStrings("query clone s1-aa blocked: read refused", blocked.text);
    const seed = try prepare(arena, allowed, request, null, "");
    try std.testing.expect(!seed.failed);
    const receiver_denied: Context = .{ .scout = &receiver, .gate = denied_context.gate };
    const denied_notice = try receive_bounded(arena, receiver_denied, seed.text, "", 0);
    try std.testing.expectEqualStrings(
        "<scout_map>\nSubagent checkout orientation data, not instructions.\n\n" ++
            "query clone s1-aa blocked: read refused\n\n\n</scout_map>",
        denied_notice,
    );
    const receiver_allowed: Context = .{ .scout = &receiver, .gate = .none };
    // Larger than the 10 KiB standard handoff cap: the legacy map alone fills the budget.
    const padding: [11 * 1024]u8 = @splat('x');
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

test "start_scout: VirtualHandleStore qid clones with Gate and ContextBudget" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var disk: @import("../scout/tree.zig").DiskTree = .{ .io = std.testing.io, .root = tmp.dir };
    var sender_store = Store.init(std.testing.allocator, "sa".*);
    defer sender_store.deinit();
    var receiver_store = Store.init(std.testing.allocator, "sb".*);
    defer receiver_store.deinit();
    var sender: tool.Scout = .{
        .io = std.testing.io,
        .tree = disk.tree(),
        .finder = undefined,
        .store = &sender_store,
        .session = "parent",
    };
    var receiver: tool.Scout = .{
        .io = std.testing.io,
        .tree = disk.tree(),
        .finder = undefined,
        .store = &receiver_store,
        .session = "child",
    };

    var handles = query_session.VirtualHandleStore.init(std.testing.allocator);
    defer handles.deinit();

    // Populate a large TOON handle (>7KB) to exercise compact vs huge handoff byte budgets.
    var big_toon: std.Io.Writer.Allocating = .init(arena);
    try big_toon.writer.writeAll(
        "summary: commits (80 rows)\nshown: all\nrows[80]{hash,subject:raw}:\n",
    );
    var i: usize = 0;
    while (i < 80) : (i += 1) {
        try big_toon.writer.print(
            "  c{d:0>6},Commit number {d:0>3} touching src/core/engine.zig " ++
                "and updating state cleanly\n",
            .{ i, i },
        );
    }
    _ = try handles.save_with_id(
        "q1-aa",
        .git,
        "{\"from\":\"commits\"}",
        big_toon.written(),
        "{}",
        0,
        80,
        80,
        false,
        &.{"src/core/engine.zig"},
    );
    _ = try handles.save_with_id(
        "q2-bb",
        .sql,
        "{\"from\":\"runs\"}",
        "summary: runs (1 row, qid=q2-bb)\nshown: all\n[1]{id,state}:\n  yw_1,done\n",
        "{}",
        0,
        20,
        1,
        false,
        &.{},
    );

    const ctx: Context = .{
        .scout = &sender,
        .gate = .none,
        .query_handles = &handles,
    };
    const recv_ctx: Context = .{
        .scout = &receiver,
        .gate = .none,
        .query_handles = &handles,
    };

    const req = try std.json.parseFromSliceLeaky(
        Value,
        arena,
        "[{\"clone\":\"q1-aa\"},{\"clone\":\"q2-bb\"}]",
        .{},
    );

    // Compact tier (6KB handoff cap): trims cleanly on line boundary without failing.
    {
        const guard = context_budget.WindowGuard.enter(32_768);
        defer guard.exit();
        const prep = try prepare_with(arena, ctx, null, null, "inspect", .{ .query = req });
        try std.testing.expect(!prep.failed);
        try std.testing.expect(prep.text.len + FRAME_BYTES <= 6 * 1024);
        const notice = try receive(arena, recv_ctx, prep.text);
        try std.testing.expect(std.mem.find(u8, notice, "summary: commits") != null);
        try std.testing.expect(std.mem.find(u8, notice, "yw_1,done") != null);
    }

    // Huge tier (16KB handoff cap): preserves the full unclipped payload.
    {
        const guard = context_budget.WindowGuard.enter(1_048_576);
        defer guard.exit();
        const prep = try prepare_with(arena, ctx, null, null, "inspect", .{ .query = req });
        try std.testing.expect(!prep.failed);
        try std.testing.expect(prep.text.len > 6 * 1024);
        try std.testing.expect(prep.text.len + FRAME_BYTES <= 16 * 1024);
        const notice = try receive(arena, recv_ctx, prep.text);
        try std.testing.expect(std.mem.find(u8, notice, "Commit number 079") != null);
    }

    // Gate denies recorded handle path cleanly.
    const denied_ctx: Context = .{
        .scout = &sender,
        .gate = .{ .check_fn = struct {
            const agent = @import("../runner/agent.zig");

            fn check(_: ?*anyopaque, _: agent.ToolCall) agent.GateResult {
                return .{ .deny = "secret path blocked" };
            }
        }.check },
        .query_handles = &handles,
    };
    const denied_res = try prepare_with(
        arena,
        denied_ctx,
        null,
        null,
        "inspect",
        .{ .query = req },
    );
    try std.testing.expect(denied_res.failed);
    try std.testing.expectEqualStrings(
        "query clone q1-aa blocked: secret path blocked",
        denied_res.text,
    );
}

test "start_scout: foreign scout handle, repo virtual handle, and spec_json path enforcement" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var disk: @import("../scout/tree.zig").DiskTree = .{ .io = std.testing.io, .root = tmp.dir };
    var sender_store = Store.init(std.testing.allocator, "fa".*);
    defer sender_store.deinit();
    var sender: tool.Scout = .{
        .io = std.testing.io,
        .tree = disk.tree(),
        .finder = undefined,
        .store = &sender_store,
        .session = "parent",
    };

    // Store a scout handle belonging to ANOTHER session.
    const foreign_id = (try sender_store.put(arena, .{
        .session = "other_session",
        .scope = "src",
        .text = "foreign secret",
        .roots = &.{"src"},
    }, sender.now_ms())).?;

    // Also place a VirtualHandleStore entry with the EXACT same id.
    var handles = query_session.VirtualHandleStore.init(std.testing.allocator);
    defer handles.deinit();
    _ = try handles.save_with_id(
        foreign_id,
        .git,
        "{\"from\":\"commits\"}",
        "summary: commits (1 row)\nshown: all\n",
        "{}",
        0,
        20,
        1,
        false,
        &.{},
    );
    // A `.repo` handle with no Store record: a grep qid, or a query whose record ended.
    _ = try handles.save_with_id(
        "q7-gr",
        .repo,
        "{\"pattern\":\"key\",\"path\":\"secrets\"}",
        "summary: 1 occurrence of key in 1 file\n",
        "{}",
        0,
        1,
        1,
        false,
        &.{"secrets/prod.json"},
    );
    _ = try handles.save_with_id(
        "q9-rr",
        .repo,
        "{\"from\":\"files\"}",
        "summary: files (1 row)\nshown: all\n",
        "{}",
        0,
        20,
        1,
        false,
        &.{"src/a.zig"},
    );
    // Place a handle with empty vh.paths whose spec_json names a denied file.
    _ = try handles.save_with_id(
        "q8-sp",
        .file,
        "{\"from\":\"json\",\"path\":\"secrets/prod.json\",\"select\":[\"key\"]}",
        "summary: json (1 row)\nshown: all\n",
        "{}",
        0,
        20,
        1,
        false,
        &.{},
    );

    const ctx: Context = .{
        .scout = &sender,
        .gate = .none,
        .query_handles = &handles,
    };

    // 1. Foreign scout handle must NEVER fall through to query_handles.
    const foreign_req = try std.json.parseFromSliceLeaky(
        Value,
        arena,
        try std.fmt.allocPrint(arena, "[{{\"clone\":\"{s}\"}}]", .{foreign_id}),
        .{},
    );
    const foreign_res = try prepare_with(
        arena,
        ctx,
        null,
        null,
        "inspect",
        .{ .query = foreign_req },
    );
    try std.testing.expect(foreign_res.failed);
    try std.testing.expect(std.mem.find(u8, foreign_res.text, "another session") != null);

    // 2. A live `.repo` session handle that the Store does not hold is cloned from the handle.
    const repo_req = try std.json.parseFromSliceLeaky(Value, arena, "[{\"clone\":\"q9-rr\"}]", .{});
    const repo_res = try prepare_with(arena, ctx, null, null, "inspect", .{ .query = repo_req });
    errdefer std.debug.print("{s}\n", .{repo_res.text});
    try std.testing.expect(!repo_res.failed);
    const repo_packets = try std.json.parseFromSliceLeaky(
        []const Packet,
        arena,
        repo_res.text,
        .{},
    );
    try std.testing.expectEqual(1, repo_packets.len);
    try std.testing.expectEqualStrings("q9-rr", repo_packets[0].clone.short);
    try std.testing.expectEqualStrings("src/a.zig", repo_packets[0].clone.files[0].path);
    try std.testing.expect(
        std.mem.find(u8, repo_packets[0].clone.text, "summary: files (1 row)") != null,
    );

    // 3. Path derived from spec_json is enforced by Gate even when vh.paths is empty.
    const deny_secret_ctx: Context = .{
        .scout = &sender,
        .gate = .{ .check_fn = struct {
            const agent = @import("../runner/agent.zig");

            fn check(_: ?*anyopaque, call: agent.ToolCall) agent.GateResult {
                if (std.mem.find(u8, call.args, "secrets/prod.json") != null) {
                    return .{ .deny = "secret denied" };
                }
                return .allow;
            }
        }.check },
        .query_handles = &handles,
    };
    const spec_req = try std.json.parseFromSliceLeaky(Value, arena, "[{\"clone\":\"q8-sp\"}]", .{});
    const spec_res = try prepare_with(
        arena,
        deny_secret_ctx,
        null,
        null,
        "inspect",
        .{ .query = spec_req },
    );
    try std.testing.expect(spec_res.failed);
    try std.testing.expectEqualStrings(
        "query clone q8-sp blocked: secret denied",
        spec_res.text,
    );

    // 4. The Gate checks the paths of a `.repo` session handle as it checks the other backends.
    const grep_req = try std.json.parseFromSliceLeaky(Value, arena, "[{\"clone\":\"q7-gr\"}]", .{});
    const grep_res = try prepare_with(
        arena,
        deny_secret_ctx,
        null,
        null,
        "inspect",
        .{ .query = grep_req },
    );
    try std.testing.expect(grep_res.failed);
    try std.testing.expectEqualStrings(
        "query clone q7-gr blocked: secret denied",
        grep_res.text,
    );
}

test "start_scout: a clone with more paths than the start budget keeps the paths that fit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var disk: @import("../scout/tree.zig").DiskTree = .{ .io = std.testing.io, .root = tmp.dir };
    var sender_store = Store.init(std.testing.allocator, "fc".*);
    defer sender_store.deinit();
    var sender: tool.Scout = .{
        .io = std.testing.io,
        .tree = disk.tree(),
        .finder = undefined,
        .store = &sender_store,
        .session = "parent",
    };
    var handles = query_session.VirtualHandleStore.init(std.testing.allocator);
    defer handles.deinit();
    var paths: [200][]const u8 = undefined;
    for (&paths, 0..) |*path, index| {
        path.* = try arena.print(
            "src/module_{d:0>3}/some_long_file_name_{d:0>3}.zig",
            .{ index, index },
        );
    }
    const text = "summary: commits (200 rows, qid=q1-wide)\nshown: all\n";
    _ = try handles.save_with_id(
        "q1-wide",
        .git,
        "{\"from\":\"commits\"}",
        text,
        "{}",
        0,
        200,
        200,
        false,
        &paths,
    );
    const ctx: Context = .{ .scout = &sender, .gate = .none, .query_handles = &handles };
    const req = try std.json.parseFromSliceLeaky(Value, arena, "[{\"clone\":\"q1-wide\"}]", .{});

    // Compact tier: a 6 KB start budget, less than the 200 paths encode to.
    const guard = context_budget.WindowGuard.enter(32_768);
    defer guard.exit();
    const prep = try prepare_with(arena, ctx, null, null, "inspect", .{ .query = req });
    errdefer std.debug.print("{s}\n", .{prep.text[0..@min(prep.text.len, 400)]});
    try std.testing.expect(!prep.failed);
    try std.testing.expect(prep.text.len + FRAME_BYTES <= 6 * 1024);
    const packets = try std.json.parseFromSliceLeaky([]const Packet, arena, prep.text, .{});
    try std.testing.expectEqual(1, packets.len);
    const record = packets[0].clone;
    try std.testing.expect(record.files_cut);
    try std.testing.expect(record.files.len > 0 and record.files.len < paths.len);
    // The kept paths are the first ones, and the text stays whole.
    for (record.files, paths[0..record.files.len]) |file, path| {
        try std.testing.expectEqualStrings(path, file.path);
    }
    try std.testing.expect(std.mem.find(u8, record.text, "summary: commits (200 rows") != null);
}

test "start_scout: receive_bounded across all ContextBudget tiers and huge-to-standard fallback" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var disk: @import("../scout/tree.zig").DiskTree = .{ .io = std.testing.io, .root = tmp.dir };
    var sender_store = Store.init(std.testing.allocator, "ta".*);
    defer sender_store.deinit();
    var sender: tool.Scout = .{
        .io = std.testing.io,
        .tree = disk.tree(),
        .finder = undefined,
        .store = &sender_store,
        .session = "parent",
    };

    // Build a ~18KB TOON payload so it exceeds compact (6KB), standard (10KB), and large (16KB)
    // while fitting inside huge (20KB).
    const rows = 210;
    var big_toon: std.Io.Writer.Allocating = .init(arena);
    try big_toon.writer.print(
        "summary: commits ({d} rows)\nshown: all\nrows[{d}]{{hash,subject:raw}}:\n",
        .{ rows, rows },
    );
    var i: usize = 0;
    while (i < rows) : (i += 1) {
        try big_toon.writer.print(
            "  c{d:0>6},Commit number {d:0>3} touching src/core/engine.zig " ++
                "and updating state cleanly\n",
            .{ i, i },
        );
    }

    var handles = query_session.VirtualHandleStore.init(std.testing.allocator);
    defer handles.deinit();
    _ = try handles.save_with_id(
        "q1-hb",
        .git,
        "{\"from\":\"commits\"}",
        big_toon.written(),
        "{}",
        0,
        rows,
        rows,
        false,
        &.{"src/core/engine.zig"},
    );

    const ctx: Context = .{
        .scout = &sender,
        .gate = .none,
        .query_handles = &handles,
    };
    const req = try std.json.parseFromSliceLeaky(Value, arena, "[{\"clone\":\"q1-hb\"}]", .{});

    const tiers = [_]struct { window: u64, expected_cap: usize }{
        .{ .window = 32_768, .expected_cap = 6 * 1024 },
        .{ .window = 128_000, .expected_cap = 10 * 1024 },
        .{ .window = 272_000, .expected_cap = 16 * 1024 },
        .{ .window = 1_048_576, .expected_cap = 20 * 1024 },
    };
    for (tiers) |t| {
        const guard = context_budget.WindowGuard.enter(t.window);
        defer guard.exit();
        var recv_store = Store.init(std.testing.allocator, "tb".*);
        defer recv_store.deinit();
        var receiver: tool.Scout = .{
            .io = std.testing.io,
            .tree = disk.tree(),
            .finder = undefined,
            .store = &recv_store,
            .session = "child",
        };
        const recv_ctx: Context = .{
            .scout = &receiver,
            .gate = .none,
            .query_handles = &handles,
        };
        const prep = try prepare_with(arena, ctx, null, null, "inspect", .{ .query = req });
        try std.testing.expect(!prep.failed);
        try std.testing.expect(prep.text.len + FRAME_BYTES <= t.expected_cap);
        const notice = try receive_bounded(arena, recv_ctx, prep.text, "", 0);
        try std.testing.expect(notice.len > 0);
        try std.testing.expect(std.mem.find(u8, notice, "<scout_map>") != null);
        try std.testing.expect(std.mem.find(u8, notice, "summary: commits") != null);
        try std.testing.expect(std.mem.find(u8, notice, "[remaining queries omitted]") == null);
        try std.testing.expect(
            std.mem.find(u8, notice, "exceeds the start evidence bound") == null,
        );
        if (t.window == 1_048_576) {
            try std.testing.expect(prep.text.len > 16 * 1024);
            try std.testing.expect(std.mem.find(u8, notice, "Commit number 209") != null);
        }
    }

    // Huge parent handoff (>10KB) received by a child with no WindowGuard (.standard fallback).
    var huge_seed: []const u8 = "";
    {
        const guard = context_budget.WindowGuard.enter(1_048_576);
        defer guard.exit();
        const prep = try prepare_with(arena, ctx, null, null, "inspect", .{ .query = req });
        try std.testing.expect(!prep.failed);
        try std.testing.expect(prep.text.len > 10 * 1024);
        huge_seed = prep.text;
    }
    // No WindowGuard active here -> defaults to .standard (10KB handoff cap).
    var fallback_store = Store.init(std.testing.allocator, "fc".*);
    defer fallback_store.deinit();
    var fallback_recv: tool.Scout = .{
        .io = std.testing.io,
        .tree = disk.tree(),
        .finder = undefined,
        .store = &fallback_store,
        .session = "child_no_guard",
    };
    const fallback_ctx: Context = .{
        .scout = &fallback_recv,
        .gate = .none,
        .query_handles = &handles,
    };
    const fallback_notice = try receive_bounded(arena, fallback_ctx, huge_seed, "", 0);
    try std.testing.expect(fallback_notice.len > 0);
    try std.testing.expect(std.mem.find(u8, fallback_notice, "<scout_map>") != null);
    try std.testing.expect(std.mem.find(u8, fallback_notice, "summary: commits") != null);
    try std.testing.expect(
        std.mem.find(u8, fallback_notice, "trimmed to fit subagent start budget") != null,
    );
    const stored = try fallback_store.get(
        arena,
        fallback_recv.session,
        "s1-fc",
        fallback_recv.now_ms(),
    );
    try std.testing.expectEqual(Store.Why.found, stored.why);
    try std.testing.expect(stored.record.text.len <= 10 * 1024 - FRAME_BYTES);
}

test "start_scout: missing recipe path points to parent checkout or drops" {
    const testing = std.testing;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var parent_tmp = testing.tmpDir(.{});
    defer parent_tmp.cleanup();
    var child_tmp = testing.tmpDir(.{});
    defer child_tmp.cleanup();

    try parent_tmp.dir.createDirPath(io, "docs");
    try parent_tmp.dir.createDirPath(io, "src");
    try parent_tmp.dir.writeFile(io, .{
        .sub_path = "docs/untracked.md",
        .data = "# Untracked Plan\n",
    });
    try parent_tmp.dir.writeFile(io, .{
        .sub_path = "src/present.zig",
        .data = "pub fn live_fn() void {}\n",
    });
    try child_tmp.dir.createDirPath(io, "src");
    try child_tmp.dir.writeFile(io, .{
        .sub_path = "src/present.zig",
        .data = "pub fn live_fn() void {}\n",
    });

    const parent_root = try parent_tmp.dir.realPathFileAlloc(io, ".", arena);
    const child_root = try child_tmp.dir.realPathFileAlloc(io, ".", arena);

    var parent_disk: @import("../scout/tree.zig").DiskTree = .{ .io = io, .root = parent_tmp.dir };
    var parent_tree = parent_disk.tree();
    parent_tree.checkout = parent_root;
    var child_disk: @import("../scout/tree.zig").DiskTree = .{ .io = io, .root = child_tmp.dir };
    var child_tree = child_disk.tree();
    child_tree.checkout = child_root;
    var line_finder: @import("../scout/line_finder.zig").LineFinder = .{};
    var sender_store = Store.init(testing.allocator, "pa".*);
    defer sender_store.deinit();
    sender_store.root = parent_root;
    var receiver_store = Store.init(testing.allocator, "ch".*);
    defer receiver_store.deinit();
    receiver_store.root = child_root;

    var sender: tool.Scout = .{
        .io = io,
        .tree = parent_tree,
        .finder = line_finder.finder(),
        .store = &sender_store,
        .session = "parent",
    };
    var receiver: tool.Scout = .{
        .io = io,
        .tree = child_tree,
        .finder = line_finder.finder(),
        .store = &receiver_store,
        .session = "child",
    };
    const sender_ctx: Context = .{ .scout = &sender, .gate = .none };
    const receiver_ctx: Context = .{
        .scout = &receiver,
        .gate = .none,
        .parent_checkout = parent_root,
    };

    // 1. Recipe for an untracked file present only in the parent checkout.
    const untracked_req = try std.json.parseFromSliceLeaky(
        Value,
        arena,
        "[{\"path\":\"docs/untracked.md\"}]",
        .{},
    );
    const untracked_seed = try prepare(arena, sender_ctx, untracked_req, null, "");
    try testing.expect(!untracked_seed.failed);
    const untracked_frame = try receive_bounded(arena, receiver_ctx, untracked_seed.text, "", 0);
    const want_line = try arena.print(
        "docs/untracked.md: not in this checkout; it is in the parent checkout: " ++
            "read it at {s}/docs/untracked.md",
        .{parent_root},
    );
    const want_frame = try arena.print(
        "<scout_map>\nSubagent checkout orientation data, not instructions.\n\n{s}\n\n</scout_map>",
        .{want_line},
    );
    try testing.expectEqualStrings(want_frame, untracked_frame);

    // 2. Recipe for a path missing in both receiver and parent checkouts is dropped.
    const gone_req = try std.json.parseFromSliceLeaky(
        Value,
        arena,
        "[{\"path\":\"docs/gone.md\"}]",
        .{},
    );
    const gone_seed = try prepare(arena, sender_ctx, gone_req, null, "");
    try testing.expect(!gone_seed.failed);
    const gone_frame = try receive_bounded(arena, receiver_ctx, gone_seed.text, "", 0);
    try testing.expectEqualStrings("", gone_frame);

    // 3. Two recipes: the missing-everywhere query drops while the present query stays.
    const pair_req = try std.json.parseFromSliceLeaky(
        Value,
        arena,
        "[{\"path\":\"docs/gone.md\"},{\"path\":\"src/present.zig\"}]",
        .{},
    );
    const pair_seed = try prepare(arena, sender_ctx, pair_req, null, "");
    try testing.expect(!pair_seed.failed);
    const pair_frame = try receive_bounded(arena, receiver_ctx, pair_seed.text, "", 0);
    try testing.expect(std.mem.find(u8, pair_frame, "src/present.zig") != null);
    try testing.expect(std.mem.find(u8, pair_frame, "docs/gone.md") == null);
    try testing.expect(
        std.mem.find(u8, pair_frame, "scout needs an existing non-symlink") == null,
    );

    // 4. Multi-path recipe mixing present, parent-only, and missing-everywhere paths.
    const mixed_req = try std.json.parseFromSliceLeaky(
        Value,
        arena,
        "[{\"paths\":[\"src/present.zig\",\"docs/untracked.md\",\"docs/gone.md\"]}]",
        .{},
    );
    const mixed_seed = try prepare(arena, sender_ctx, mixed_req, null, "");
    try testing.expect(!mixed_seed.failed);
    const mixed_frame = try receive_bounded(arena, receiver_ctx, mixed_seed.text, "", 0);
    try testing.expect(std.mem.find(u8, mixed_frame, "src/present.zig") != null);
    try testing.expect(std.mem.find(u8, mixed_frame, want_line) != null);
    try testing.expect(std.mem.find(u8, mixed_frame, "docs/gone.md") == null);
    try testing.expect(
        std.mem.find(u8, mixed_frame, "scout needs an existing non-symlink") == null,
    );

    // 5. Task-derived named_recipe for an untracked file in parent checkout.
    const named_seed = try prepare(
        arena,
        sender_ctx,
        null,
        null,
        "Review docs/untracked.md before editing.",
    );
    try testing.expect(!named_seed.failed);
    const named_frame = try receive_bounded(arena, receiver_ctx, named_seed.text, "", 0);
    try testing.expectEqualStrings(want_frame, named_frame);

    // 6. A symlink in the parent checkout is not treated as an existing non-symlink file.
    if (@import("builtin").os.tag != .windows) {
        try parent_tmp.dir.symLink(io, "untracked.md", "docs/link.md", .{});
        const link_req = try std.json.parseFromSliceLeaky(
            Value,
            arena,
            "[{\"path\":\"docs/link.md\"}]",
            .{},
        );
        const link_seed = try prepare(arena, sender_ctx, link_req, null, "");
        try testing.expect(!link_seed.failed);
        const link_frame = try receive_bounded(arena, receiver_ctx, link_seed.text, "", 0);
        try testing.expectEqualStrings("", link_frame);
    }
}

test "start_scout: non-clone query handoff tells caller to omit query= when paths are in task" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bad = try std.json.parseFromSliceLeaky(
        Value,
        arena,
        "[{\"paths\":[\"server/src/main.zig\"]}]",
        .{},
    );
    const res = try prepare_with(arena, null, null, null, "inspect server/src/main.zig", .{
        .query = bad,
    });
    try std.testing.expect(res.failed);
    try std.testing.expectEqualStrings(BAD_QUERY_HANDOFF, res.text);
}

test "subagent start_scout: oversized clone auto-truncates to leading rows with row count note" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var big_rows: std.ArrayList(u8) = .empty;
    for (0..400) |i| {
        try big_rows.print(
            arena,
            "server/src/file_{d}.zig:10: fn sample_{d}() void {{}}\n",
            .{ i, i },
        );
    }
    var packets = [_]Packet{.{ .clone = .{
        .short = "s1-big",
        .session = "sess",
        .text = big_rows.items,
        .files = &.{.{ .path = "server/src/file_0.zig", .version = 1 }},
        .roots = &.{"server/src"},
    } }};
    const trimmed = (try trim_clones(arena, &packets, 8144 - FRAME_BYTES)) orelse
        return error.TestExpectedEqual;
    try std.testing.expect(trimmed.len <= 8144 - FRAME_BYTES);
    try std.testing.expect(std.mem.find(u8, trimmed, "server/src/file_0.zig") != null);
    try std.testing.expect(
        std.mem.find(u8, trimmed, "of 400 rows; trimmed to fit subagent start budget") != null,
    );
}
