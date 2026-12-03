//! Context menu target identity, resolution, draft-eligibility checks, reference formatting,
//! and pick actions (Copy ID, Cite in Main, Ask to send message…) for sidebar rows.
const std = @import("std");
const ymui = @import("ymui");
const worker_activity = @import("worker_activity.zig");
const worker_tabs = @import("worker_tabs.zig");

const Point = ymui.metrics.Point;
const WorkerKind = worker_activity.WorkerKind;
const RunId = worker_tabs.RunId;

/// Closed set of target menu kinds opened from a sidebar row.
pub const SideTargetKind = enum(u8) { none, worker, oracle };

/// Closed set of target context menu actions.
pub const TargetAction = enum(u8) {
    copy_id,
    cite,
    ask,
    cite_disabled,
    ask_disabled,
};

/// Stable target identity held by the context menu across frames (never pointers or row indices).
pub const SideTarget = struct {
    kind: SideTargetKind = .none,
    owner: ?RunId = null,
    id: ?RunId = null,
    worker_kind: WorkerKind = .ymir,

    pub fn owner_id(t: *const SideTarget) []const u8 {
        return if (t.owner) |*id| id.get() else "";
    }

    pub fn target_id(t: *const SideTarget) []const u8 {
        return if (t.id) |*id| id.get() else "";
    }
};

/// Context menu state for sidebar Worker / Oracle targets.
pub const TargetMenu = struct {
    open: bool = false,
    at: Point = .{ .x = 0, .y = 0 },
    target: SideTarget = .{},
    /// The card of the last frame: a press outside it closes the menu.
    card: ymui.Id = .none,
    /// Keyboard-highlighted row index when navigating with arrows/Home/End.
    hi: ?u8 = null,

    /// Release the menu's target identity and close it.
    pub fn clear(menu: *TargetMenu) void {
        side_target_clear(&menu.target);
        menu.open = false;
        menu.at = .{ .x = 0, .y = 0 };
        menu.card = .none;
        menu.hi = null;
    }
};

/// Reset target identity to empty.
pub fn side_target_clear(target: *SideTarget) void {
    target.* = .{};
}

/// Open a target context menu for `owner` + `id`, replacing any active row tooltip.
pub fn ctxm_open_target(
    menu: *TargetMenu,
    ctx: *ymui.Context,
    owner: []const u8,
    kind: SideTargetKind,
    id: []const u8,
    worker_kind: WorkerKind,
    at: Point,
) void {
    if (kind == .none or owner.len == 0 or id.len == 0) return;
    const owner_run = RunId.from(owner) catch return;
    const target_run = RunId.from(id) catch return;
    menu.clear();
    ctx.tooltip_request = null;
    menu.open = true;
    menu.at = at;
    menu.target = .{
        .kind = kind,
        .owner = owner_run,
        .id = target_run,
        .worker_kind = worker_kind,
    };
}

/// Live worker fact used for stable target resolution.
pub const LiveWorker = struct {
    id: []const u8,
    name: []const u8 = "",
    kind: WorkerKind = .ymir,
    role: worker_activity.WorkerRole = .unknown,
    wanted: i32 = 0,
};

/// Live session row used for stable target resolution.
pub const LiveSession = struct {
    id: []const u8,
    is_btw: bool = false,
    oracle_id: []const u8 = "",
    workers: []const LiveWorker = &.{},
};

pub const ResolvedTarget = struct {
    owner_index: usize,
    worker_index: ?usize = null,
    worker: ?LiveWorker = null,
};

/// Resolve stable owner and target IDs against live sessions and workers.
pub fn side_target_resolve(
    target: *const SideTarget,
    sessions: []const LiveSession,
) ?ResolvedTarget {
    if (target.kind == .none) return null;
    const owner = target.owner_id();
    const id = target.target_id();
    if (owner.len == 0 or id.len == 0) return null;

    for (sessions, 0..) |session, owner_i| {
        if (session.is_btw or !std.mem.eql(u8, session.id, owner)) continue;
        if (target.kind == .oracle) {
            if (session.oracle_id.len > 0 and std.mem.eql(u8, session.oracle_id, id)) {
                return .{ .owner_index = owner_i };
            }
            return null;
        }
        for (session.workers, 0..) |w, worker_i| {
            if (std.mem.eql(u8, w.id, id) and w.kind == target.worker_kind and w.wanted <= 0) {
                return .{ .owner_index = owner_i, .worker_index = worker_i, .worker = w };
            }
        }
        return null;
    }
    return null;
}

pub const DraftState = struct {
    owner_is_current: bool = false,
    switch_blocked: bool = false,
    keys_blocked: bool = false,
    bind_ready: bool = true,
    bind_matches: bool = true,
};

/// Explain why the owning Main draft cannot be edited, or "" when editable.
pub fn side_target_draft_reason(draft: DraftState) []const u8 {
    if (!draft.owner_is_current) return "Open this target's Main conversation first.";
    if (draft.switch_blocked or draft.keys_blocked) {
        return "Main's draft is not ready. Finish the current edit or dialog first.";
    }
    if (!draft.bind_ready or !draft.bind_matches) {
        return "Main's draft is not ready. Finish the current edit or dialog first.";
    }
    return "";
}

/// Explain why a target cannot receive a draft message, or "" when allowed.
pub fn side_target_ask_reason(
    target: *const SideTarget,
    draft: DraftState,
    worker: ?LiveWorker,
) []const u8 {
    const why = side_target_draft_reason(draft);
    if (why.len > 0) return why;
    if (target.kind == .oracle) {
        return "Oracle has no separate message target. Cite its session instead.";
    }
    const w = worker orelse return "This provider agent cannot receive a ymir worker message.";
    if (w.kind != .ymir) return "This provider agent cannot receive a ymir worker message.";
    return "";
}

/// True when `id` is a valid Ymir worker reference ID (e.g. `yw_` prefix with safe characters).
pub fn is_worker_ref_id(id: []const u8) bool {
    if (!std.mem.startsWith(u8, id, "yw_") or id.len <= 3) return false;
    for (id) |byte| {
        const ok = (byte >= 'a' and byte <= 'z') or
            (byte >= 'A' and byte <= 'Z') or
            (byte >= '0' and byte <= '9') or
            byte == '_' or byte == '-';
        if (!ok) return false;
    }
    return true;
}

pub const REF_BYTES_MAX = 256;
pub const INSERT_BYTES_MAX = 512;

/// Format a typed or human-readable target reference for insertion into Main's composer.
pub fn side_target_reference(
    target: *const SideTarget,
    worker: ?LiveWorker,
    buffer: *[REF_BYTES_MAX]u8,
) []const u8 {
    if (target.kind == .oracle) {
        return std.mem.print(buffer, "Oracle (session ID: {s})", .{target.target_id()}) catch "";
    }
    const w = worker orelse return target.target_id();
    if (w.kind == .ymir and is_worker_ref_id(w.id)) {
        return std.mem.print(buffer, "@worker:{s}", .{w.id}) catch w.id;
    }
    const role = if (w.role != .unknown) w.role.tag() else "unknown";
    const label = if (w.kind == .ymir) "worker ID" else "provider agent ID";
    if (w.name.len > 0) {
        return std.mem.print(buffer, "\"{s}\" \"{s}\" ({s}: {s})", .{
            role, w.name, label, w.id,
        }) catch w.id;
    }
    return std.mem.print(buffer, "\"{s}\" ({s}: {s})", .{ role, label, w.id }) catch w.id;
}

pub const PickResult = union(enum) {
    none,
    copy: []const u8,
    insert: struct {
        text: []const u8,
        caret: usize,
        close_worker: bool,
    },
};

/// Execute a target menu pick (Copy ID, Cite in Main, or Ask to send message…).
pub fn side_target_pick(
    target: *const SideTarget,
    sessions: []const LiveSession,
    draft: DraftState,
    action: TargetAction,
    composer_text: []const u8,
    caret: usize,
    viewing_worker: bool,
    out_buffer: *[INSERT_BYTES_MAX]u8,
) PickResult {
    const resolved = side_target_resolve(target, sessions) orelse return .none;
    switch (action) {
        .copy_id => return .{ .copy = target.target_id() },
        .cite_disabled, .ask_disabled => return .none,
        .cite, .ask => {},
    }
    if (side_target_draft_reason(draft).len > 0) return .none;
    if (action == .ask) {
        if (side_target_ask_reason(target, draft, resolved.worker).len > 0) return .none;
    }

    var ref_buf: [REF_BYTES_MAX]u8 = undefined;
    const ref = side_target_reference(target, resolved.worker, &ref_buf);
    var msg_buf: [REF_BYTES_MAX + 64]u8 = undefined;
    const insert_text = if (action == .ask)
        std.mem.print(
            &msg_buf,
            "Ask Main to send a message to {s}.\nMessage: [write message]",
            .{ref},
        ) catch return .none
    else
        ref;

    const at = @min(caret, composer_text.len);
    const leading: []const u8 = if (at > 0) "\n" else "";
    const joined = std.mem.print(out_buffer, "{s}{s}{s}\n{s}", .{
        composer_text[0..at],
        leading,
        insert_text,
        composer_text[at..],
    }) catch return .none;
    const next_caret = at + leading.len + insert_text.len + 1;
    return .{ .insert = .{
        .text = joined,
        .caret = next_caret,
        .close_worker = viewing_worker,
    } };
}

/// Explain target menu actions and disabled reasons.
pub fn side_target_tip(
    target: *const SideTarget,
    sessions: []const LiveSession,
    draft: DraftState,
    action: TargetAction,
) []const u8 {
    const resolved = side_target_resolve(target, sessions);
    return switch (action) {
        .copy_id => "Copy the exact identifier",
        .cite => "Insert a visible reference into Main's draft. Do not submit.",
        .ask => "Prepare an editable request in Main. Nothing is sent.",
        .cite_disabled => if (resolved != null) side_target_draft_reason(draft) else "",
        .ask_disabled => if (resolved) |r| side_target_ask_reason(target, draft, r.worker) else "",
    };
}

const testing = std.testing;

// reference: src/gui/app_sidebar_actions.odin:19
test "side_target_clear and ctxm_open_target: manage target identity and clear row tooltip" {
    const ctx = try ymui.Context.create(testing.allocator, .{});
    defer ctx.destroy(testing.allocator);
    var menu: TargetMenu = .{};
    ctxm_open_target(&menu, ctx, "sess_main", .worker, "yw_abc123", .ymir, .{ .x = 40, .y = 90 });
    try testing.expect(menu.open);
    try testing.expectEqual(SideTargetKind.worker, menu.target.kind);
    try testing.expectEqualStrings("sess_main", menu.target.owner_id());
    try testing.expectEqualStrings("yw_abc123", menu.target.target_id());
    try testing.expectEqual(null, ctx.tooltip_request);

    side_target_clear(&menu.target);
    try testing.expectEqual(SideTargetKind.none, menu.target.kind);
    try testing.expectEqualStrings("", menu.target.owner_id());
    try testing.expectEqualStrings("", menu.target.target_id());
}

// reference: src/gui/app_sidebar_actions.odin:25
test "side_target_resolve: matches stable owner and live worker or oracle, ignoring placeholders" {
    const workers = [_]LiveWorker{
        .{ .id = "yw_one", .name = "lane-1", .kind = .ymir, .wanted = 0 },
        .{ .id = "yw_placeholder", .name = "pending", .kind = .ymir, .wanted = 1 },
    };
    const sessions = [_]LiveSession{
        .{ .id = "sess_main", .oracle_id = "oracle_1", .workers = &workers },
    };
    const target_ok: SideTarget = .{
        .kind = .worker,
        .owner = try RunId.from("sess_main"),
        .id = try RunId.from("yw_one"),
        .worker_kind = .ymir,
    };
    const resolved = side_target_resolve(&target_ok, &sessions) orelse return error.NotResolved;
    try testing.expectEqual(@as(usize, 0), resolved.owner_index);
    try testing.expectEqual(@as(usize, 0), resolved.worker_index.?);

    const target_placeholder: SideTarget = .{
        .kind = .worker,
        .owner = try RunId.from("sess_main"),
        .id = try RunId.from("yw_placeholder"),
        .worker_kind = .ymir,
    };
    try testing.expectEqual(null, side_target_resolve(&target_placeholder, &sessions));

    const target_oracle: SideTarget = .{
        .kind = .oracle,
        .owner = try RunId.from("sess_main"),
        .id = try RunId.from("oracle_1"),
    };
    const resolved_oracle = side_target_resolve(&target_oracle, &sessions) orelse
        return error.NotResolved;
    try testing.expectEqual(@as(usize, 0), resolved_oracle.owner_index);
    try testing.expectEqual(null, resolved_oracle.worker_index);
}

// reference: src/gui/app_sidebar_actions.odin:50
test "side_target_draft_reason, ask_reason, reference, pick, and tip match reference texts" {
    const workers = [_]LiveWorker{
        .{ .id = "yw_row1", .name = "alpha", .kind = .ymir },
        .{ .id = "sub_99", .name = "helper", .kind = .subagent },
    };
    const sessions = [_]LiveSession{
        .{ .id = "sess_main", .oracle_id = "oracle_9", .workers = &workers },
    };
    const ready: DraftState = .{ .owner_is_current = true };
    const other: DraftState = .{ .owner_is_current = false };
    const busy: DraftState = .{ .owner_is_current = true, .keys_blocked = true };

    try testing.expectEqualStrings(
        "Open this target's Main conversation first.",
        side_target_draft_reason(other),
    );
    try testing.expectEqualStrings(
        "Main's draft is not ready. Finish the current edit or dialog first.",
        side_target_draft_reason(busy),
    );
    try testing.expectEqualStrings("", side_target_draft_reason(ready));

    const oracle_target: SideTarget = .{
        .kind = .oracle,
        .owner = try RunId.from("sess_main"),
        .id = try RunId.from("oracle_9"),
    };
    try testing.expectEqualStrings(
        "Oracle has no separate message target. Cite its session instead.",
        side_target_ask_reason(&oracle_target, ready, null),
    );
    var ref_buf: [REF_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings(
        "Oracle (session ID: oracle_9)",
        side_target_reference(&oracle_target, null, &ref_buf),
    );

    const sub_target: SideTarget = .{
        .kind = .worker,
        .owner = try RunId.from("sess_main"),
        .id = try RunId.from("sub_99"),
        .worker_kind = .subagent,
    };
    try testing.expectEqualStrings(
        "This provider agent cannot receive a ymir worker message.",
        side_target_ask_reason(&sub_target, ready, workers[1]),
    );
    try testing.expectEqualStrings(
        "\"unknown\" \"helper\" (provider agent ID: sub_99)",
        side_target_reference(&sub_target, workers[1], &ref_buf),
    );

    const yw_target: SideTarget = .{
        .kind = .worker,
        .owner = try RunId.from("sess_main"),
        .id = try RunId.from("yw_row1"),
        .worker_kind = .ymir,
    };
    var out_buf: [INSERT_BYTES_MAX]u8 = undefined;
    const copy = side_target_pick(&yw_target, &sessions, other, .copy_id, "", 0, false, &out_buf);
    try testing.expectEqualStrings("yw_row1", copy.copy);

    const cite = side_target_pick(&yw_target, &sessions, ready, .cite, "hello", 5, true, &out_buf);
    try testing.expectEqualStrings("hello\n@worker:yw_row1\n", cite.insert.text);
    try testing.expect(cite.insert.close_worker);

    const ask = side_target_pick(&yw_target, &sessions, ready, .ask, "", 0, false, &out_buf);
    try testing.expectEqualStrings(
        "Ask Main to send a message to @worker:yw_row1.\nMessage: [write message]\n",
        ask.insert.text,
    );

    try testing.expectEqualStrings(
        "Copy the exact identifier",
        side_target_tip(&yw_target, &sessions, ready, .copy_id),
    );
    try testing.expectEqualStrings(
        "Insert a visible reference into Main's draft. Do not submit.",
        side_target_tip(&yw_target, &sessions, ready, .cite),
    );
    try testing.expectEqualStrings(
        "Prepare an editable request in Main. Nothing is sent.",
        side_target_tip(&yw_target, &sessions, ready, .ask),
    );
    try testing.expectEqualStrings(
        "Open this target's Main conversation first.",
        side_target_tip(&yw_target, &sessions, other, .cite_disabled),
    );
    try testing.expectEqualStrings(
        "Oracle has no separate message target. Cite its session instead.",
        side_target_tip(&oracle_target, &sessions, ready, .ask_disabled),
    );
}
