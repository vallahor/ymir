//! The session sidebar: the search row (the Search field; the eye that lists only the open and
//! the busy sessions; open a folder; a new session), the Pinned sessions, a group per project
//! (its name and branch, its newest sessions, "Show N more", a fold), No Project section for
//! loose folders, each session row with its status icon, optional reason line, inline rename,
//! title cut with "…" and age/pin/Cmd+N slot, nested subagents, /btw/Oracle rows, drag reorder,
//! deferred hover cards, and the settings gear at the bottom.

const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const view_key = @import("../../state/view_key.zig");
const app_file = @import("../../app.zig");
const ask_file = @import("../../pages/chat/ask/ask.zig");
const markdown = titan.markdown;
const subagents = @import("../../pages/chat/subagents/subagent_tabs.zig");
const subagent_activity = @import("../../pages/chat/subagents/subagent_activity.zig");
const Anchors = @import("Anchors.zig");
const sidebar_card = @import("sidebar_card.zig");
const sidebar_detail = @import("sidebar_detail.zig");

pub const WaitingKind = sidebar_detail.WaitingKind;
pub const WaitingItem = sidebar_detail.WaitingItem;
pub const WaitingList = sidebar_detail.WaitingList;
pub const AssociationKind = sidebar_card.AssociationKind;
pub const AssociationState = sidebar_card.AssociationState;
pub const Association = sidebar_card.Association;
pub const AssociationList = sidebar_card.AssociationList;
const sidebar_actions = @import("sidebar_actions.zig");
const sidebar_plan = @import("sidebar_plan.zig");
const ctx_menu_file = @import("../overlays/ctx_menu.zig");
const CleanupDialog = @import("../overlays/CleanupDialog.zig");
const PinRead = @import("../../state/PinRead.zig");
const state_file = @import("../../state/state.zig");
pub const SidebarSort = state_file.SidebarSort;
pub const SidebarFilter = state_file.SidebarFilter;
pub const ProjectPathIndex = sidebar_plan.ProjectPathIndex;
const Spacing = @import("../shell/spacing.zig");
const toasts_file = @import("../shell/toasts.zig");
const Context = titan.Context;
const elements = titan.elements;
const kit = titan.components;
const Element = elements.Element;
const div = elements.div;
const ColorToken = titan.command.ColorToken;
const Icon = titan.command.Icon;
const Rect = titan.metrics.Rect;
const SourceLocation = std.lang.SourceLocation;
const App = app_file.App;
const Error = app_file.Error;
const assert = std.debug.assert;

/// A project lists its newest sessions; the rest wait behind "Show N more".
pub const PROJECT_ROWS: u32 = 5;
/// The rows each "Show more" adds.
pub const PROJECT_MORE: u32 = 10;
/// A session lists all active subagents and up to this many rows initially; older completed
/// subagents wait behind "+N more".
pub const SUBAGENT_ROWS: u32 = 16;
/// The subagent rows each "+N more" click adds.
pub const SUBAGENT_MORE: u32 = 16;
pub const PROJECTS_MAX: u32 = 32;
/// A longer project name or branch shows its start.
pub const NAME_BYTES_MAX: u32 = 64;
/// The bytes of a cut title.
pub const TEXT_BYTES_MAX = app_file.TITLE_BYTES_MAX + "…".len;
/// The bytes of a test tag (`session_N`, `project_N`) or of a short number text.
pub const TAG_BYTES_MAX = 24;
/// The wire cursor has up to 20 time digits, a colon and a session id.
pub const CURSOR_BYTES_MAX = 21 + app_file.SESSION_ID_BYTES_MAX;
/// Pointer drag threshold in logical pixels (DRAG_PX, src/gui/app_sidebar.odin:669).
pub const DRAG_PX: f32 = 4;
/// Extra height added to a session row when it shows a waiting/failed reason line.
pub const REASON_H: f32 = 16;
/// Height of the divider above the No Project section.
pub const DIVIDER_H: f32 = 12;
/// Horizontal nesting indent per subagent depth level in logical pixels.
pub const SUBAGENT_INDENT: f32 = 14;
/// The deepest indent: a subagent below the fourth level keeps the fourth level's indent, so its
/// label stays in the sidebar. The server starts no subagent past the fourth level.
pub const SUBAGENT_INDENT_DEPTH_MAX: u32 = 3;
comptime {
    // TreeLines.rails holds one bit per ancestor level.
    assert(SUBAGENT_INDENT_DEPTH_MAX <= 4);
}
/// Maximum collapsed session IDs tracked across listing refreshes.
const COLLAPSED_MAX: usize = 64;

/// The line height of the pixel metrics at the ui scale 1: the metrics give the scale by it.
const PIXEL_LINE: f32 = 20;

/// The sizes of the sidebar in the unit of the metrics.
const Sizes = struct {
    search: f32,
    action_button: f32,
    icon_tile: f32,
    subagent: f32,
    /// A project's header and the Pinned header.
    folder: f32,
    row: f32,
    reason: f32,
    divider: f32,
    more: f32,
    /// Above an open project's card, and between two folded projects.
    folder_gap: f32,
    folded_gap: f32,
    /// The room under a card's last row.
    card_pad: f32,
    foot: f32,
    /// A row's room before its icon, a card row's more, and the room after its age.
    row_left: f32,
    card_indent: f32,
    row_right: f32,
    /// The age's place at the right of a row.
    age: f32,
    /// Where "Show N more" starts: under the titles.
    more_left: f32,
    /// A subagent row's room before its arrow, the arrow's slot, and the room from the arrow to
    /// the title (a 4 px gap and the title's 2 px padding: src/gui/app_sidebar.odin:855-868).
    subagent_left: f32,
    subagent_arrow: f32,
    subagent_title_left: f32,
    subagent_indent: f32,
    /// Sidebar icon em sizes at UI scale 1 (for `UserData.icon_pixels`; 0 in cells).
    session_icon_em: f32,
    child_icon_em: f32,
    /// Rendered sidebar icon em sizes in logical pixels (snapped to device pixels; 0 in cells).
    session_icon: f32,
    child_icon: f32,
    /// The width of a tree line; cells draw none.
    tree_line: f32,
    /// The gap between two adjacent row fills, so they never touch (rule A11, user decision
    /// 2026-12-05): `Space.menu_row_gap`, which `of` sets.
    row_gap: f32,
    /// In logical pixels at the ui scale 1.
    const PIXELS: Sizes = .{
        .search = 28,
        .action_button = kit.IconButton.DEFAULT_SIDE,
        .icon_tile = 16,
        .subagent = 40,
        .folder = 32,
        .row = 28,
        .reason = REASON_H,
        .divider = DIVIDER_H,
        .more = 30,
        .folder_gap = 8,
        .folded_gap = 2,
        .card_pad = 4,
        .foot = 42,
        .row_left = 10,
        .card_indent = 8,
        .row_right = 8,
        .age = 24,
        .more_left = 30,
        .subagent_left = 12,
        .subagent_arrow = 14,
        .subagent_title_left = 6,
        .subagent_indent = SUBAGENT_INDENT,
        .session_icon_em = 14,
        .child_icon_em = 12,
        .session_icon = 14,
        .child_icon = 12,
        .tree_line = 1,
        .row_gap = 0,
    };

    /// In cells: one line per row, a line between two open projects.
    const CELLS: Sizes = .{
        .search = 1,
        .action_button = 1,
        .icon_tile = 1,
        .subagent = 2,
        .folder = 1,
        .row = 1,
        .reason = 1,
        .divider = 1,
        .more = 1,
        .folder_gap = 1,
        .folded_gap = 0,
        .card_pad = 0,
        .foot = 1,
        .row_left = 0,
        .card_indent = 1,
        .row_right = 0,
        .age = 3,
        .more_left = 2,
        .subagent_left = 1,
        .subagent_arrow = 1,
        .subagent_title_left = 1,
        .subagent_indent = 2,
        .session_icon_em = 0,
        .child_icon_em = 0,
        .session_icon = 0,
        .child_icon = 0,
        .tree_line = 0,
        .row_gap = 0,
    };

    fn of(frame_metrics: *const titan.Metrics, spacing: Spacing) Sizes {
        var sizes = switch (frame_metrics.unit) {
            .cell => CELLS,
            .pixel => blk: {
                const scale = frame_metrics.line / PIXEL_LINE;
                const density = if (frame_metrics.density > 0) frame_metrics.density else 1;
                var s = scaled(scale);
                s.subagent = spacing.subagent_height(frame_metrics, s.subagent);
                const icon_px: f32 = @floatFromInt(std.math.clamp(
                    spacing.sidebar_icon,
                    Spacing.SIDEBAR_ICON_MIN,
                    Spacing.SIDEBAR_ICON_MAX,
                ));
                s.session_icon_em = icon_px;
                s.child_icon_em = icon_px - 2;
                s.session_icon = @round(s.session_icon_em * scale * density) / density;
                s.child_icon = @round(s.child_icon_em * scale * density) / density;
                s.icon_tile = @max(14, icon_px + 2) * scale;
                s.subagent_arrow = @max(12, icon_px) * scale;
                s.subagent_indent = (icon_px + 2) * scale;
                s.tree_line = @max(1, @round(PIXELS.tree_line * density)) / density;
                break :blk s;
            },
        };
        sizes.row_gap = frame_metrics.gap(.menu_row_gap);
        return sizes;
    }

    fn scaled(scale: f32) Sizes {
        assert(scale > 0);
        var sizes = PIXELS;
        inline for (@typeInfo(Sizes).@"struct".field_names) |name| {
            @field(sizes, name) = @field(PIXELS, name) * scale;
        }
        return sizes;
    }
};
/// A short text kept in place: a project's name or its branch.
pub const Name = struct {
    bytes: [NAME_BYTES_MAX]u8 = undefined,
    len: u8 = 0,

    /// Keeps the start of `text` that fits, at a grapheme cluster end.
    pub fn set(name: *Name, text: []const u8) void {
        const clipped = sidebar_card.clip_grapheme_safe(text, NAME_BYTES_MAX);
        @memcpy(name.bytes[0..clipped.len], clipped);
        name.len = @intCast(clipped.len);
    }

    pub fn get(name: *const Name) []const u8 {
        return name.bytes[0..name.len];
    }
};

/// A project's folder, kept whole so it matches the app's root.
pub const Root = struct {
    bytes: [std.fs.max_path_bytes]u8 = undefined,
    len: u16 = 0,

    /// Keeps the start of `text` that fits, at a grapheme cluster end.
    pub fn set(root: *Root, text: []const u8) void {
        const clipped = sidebar_card.clip_grapheme_safe(text, root.bytes.len);
        @memcpy(root.bytes[0..clipped.len], clipped);
        root.len = @intCast(clipped.len);
    }

    pub fn get(root: *const Root) []const u8 {
        return root.bytes[0..root.len];
    }
};

pub const Project = struct {
    name: Name = .{},
    branch: Name = .{},
    cwd: Root = .{},
    pinned: bool = false,
    /// Active credential profile label for this project (empty = default/unscoped).
    profile_name: Name = .{},
    /// True when the project is strictly isolated to its credential profile.
    strict_isolation: bool = false,
    /// True when the folder has no `.git` and belongs in the No Project section.
    loose: bool = false,
    /// Worktree indentation depth (0 = main project, 1 = worktree).
    depth: u8 = 0,
    /// Folded the other way than its default (a project with no session is folded).
    toggled: bool = false,
    /// The rows it lists after "Show more"; 0: `PROJECT_ROWS`, and no "Show less".
    shown: u32 = 0,
    paging: Paging = .{},

    pub fn set_profile(project: *Project, label: []const u8, strict: bool) void {
        project.profile_name.set(label);
        project.strict_isolation = strict;
    }
};
/// The older pages of one project's list: the cursor of the next one and its request.
pub const Paging = struct {
    /// `wanted` and `failed` have no request; the link sends one for `wanted`, and only a click
    /// asks again after `failed`.
    pub const Request = enum { idle, wanted, loading, failed };

    bytes: [CURSOR_BYTES_MAX]u8 = undefined,
    len: u16 = 0,
    request: Request = .idle,
    /// The newest page came; `cursor` null then means that every row is loaded.
    listed: bool = false,
    /// The rows of the pins that no page has.
    pins: PinRead = .start,

    pub fn cursor(paging: *const Paging) ?[]const u8 {
        return if (paging.len == 0) null else paging.bytes[0..paging.len];
    }

    pub fn set_cursor(paging: *Paging, next: ?[]const u8) void {
        const text = next orelse "";
        assert(text.len <= CURSOR_BYTES_MAX);
        @memcpy(paging.bytes[0..text.len], text);
        paging.len = @intCast(text.len);
    }

    /// The time of the cursor (`<ms>:<id>`), at or before the oldest loaded page row.
    pub fn cursor_seconds(paging: *const Paging) i64 {
        const text = paging.cursor() orelse return std.math.minInt(i64);
        const digits, _ = std.mem.cutScalar(u8, text, ':') orelse return std.math.maxInt(i64);
        const ms = std.fmt.parseInt(i64, digits, 10) catch return std.math.maxInt(i64);
        return @divFloor(ms, 1000);
    }
};

/// A session's status as its row shows it: the color of its role icon
/// (Row_Status, src/gui/app_sidebar.odin:127-190).
pub const RowStatus = enum(u8) { idle, unread, running, waiting, failed };

/// Icon and color token for a sidebar session row (status_icon, src/gui/app_sidebar.odin:136).
/// The pyramid of every session row; the status changes only its color (lesson 205).
pub const StatusMark = struct {
    icon: Icon = .pyramid,
    color: ColorToken,
};

pub fn status_icon(status: RowStatus) StatusMark {
    return .{
        .icon = .pyramid,
        .color = status_color(status),
    };
}

/// Non-idle status label for tooltips and Oracle cards
/// (status_label, src/gui/app_sidebar.odin:150).
pub fn status_label(status: RowStatus) []const u8 {
    return switch (status) {
        .idle => "",
        .unread => "Unread",
        .running => "Running",
        .waiting => "Waiting",
        .failed => "Failed",
    };
}

pub const ProjectHead = struct {
    project: u8,
    folded: bool,
    /// Its sessions, for the count of a folded project.
    sessions: u32,
    /// The most urgent status of its sessions that do not show (a folded project's dot).
    status: RowStatus,
    depth: u8 = 0,
    pinned: bool = false,
};

pub const LooseHead = struct {
    folded: bool,
    sessions: u32,
    status: RowStatus,
};

pub const SessionLine = struct {
    /// The session's index in `App.sessions`.
    index: u32,
    /// A pinned or No Project row names its project.
    show_project: bool,
    /// True only for rows drawn in the Pinned section (permanent ⌘1–⌘9 hints).
    pinned: bool = false,
    /// 1-based Cmd+N jump number in drawn order.
    jump_n: u32 = 0,
    /// True when a waiting/failed reason second line is shown.
    has_reason: bool = false,
    /// A tree row follows: a line leaves the pyramid's bottom (`link_tree`).
    tree_children: bool = false,
};

pub const More = struct {
    project: u8,
    loose: bool = false,
    /// The sessions left out.
    count: u32,
    next_page: bool,
    request: Paging.Request = .idle,
    /// The line of the Pinned section: some pins did not load.
    pins: bool = false,
};

pub const Child = struct {
    owner: u32,
    index: u32,
    depth: u8 = 0,
    has_detail: bool = false,
    tree: TreeLines = .{},
};

pub const SideChild = struct {
    owner: u32,
    oracle: bool,
    /// The `/btw` row's lines; an Oracle row is no tree row and has none.
    tree: TreeLines = .{},
};

/// The tree lines of a subagent or `/btw` row under its session (user decision 2026-12-04,
/// lesson 205): a line from the parent's icon down to each child, with an elbow into the
/// child's icon. `link_tree` fills them from the rows below.
pub const TreeLines = bitpack struct(u8) {
    /// A later sibling follows: the parent's line goes on below this row's elbow.
    more: bool = false,
    /// A child row follows: a line leaves this row's icon at its bottom.
    children: bool = false,
    /// One bit per ancestor level: that level's line passes this row to a later sibling.
    rails: u4 = 0,
    _: u2 = 0,
};

/// An owner's subagents with no row each, as one count row below its subagent rows.
pub const SubagentRest = struct {
    owner: u32,
    kind: enum(u8) {
        /// Hidden loaded subagents and/or runs past the 64-slot roster cap.
        more,
        /// Subagents whose cleanup waits for a person.
        need_you,
    },
    /// Total hidden subagents (paginated loaded rows + overflow past `SUBAGENTS_MAX`).
    count: u32,
    /// Loaded subagents hidden behind sidebar pagination (expanding reveals them).
    hidden_loaded: u32 = 0,
    /// Subagents currently shown for this owner (used to advance pagination on click).
    shown_rows: u32 = 0,
    /// True when expanded past the default slice so "Show less" collapses rows.
    can_collapse: bool = false,
};

pub const Gap = enum(u8) { folder, folded };

/// One line of the list.
pub const Line = union(enum) {
    pinned_head: u32,
    project: ProjectHead,
    loose: LooseHead,
    session: SessionLine,
    child: Child,
    btw: SideChild,
    rest: SubagentRest,
    more: More,
    gap: Gap,
    divider,
};

pub const Item = struct {
    line: Line,
    /// In an open project's card.
    card: bool = false,
    /// The card's last line: the card's bottom room follows it.
    card_last: bool = false,
    /// A row with a fill follows this row with a fill: the row gap parts them (`mark_row_gaps`).
    gap_after: bool = false,
};

/// Ordered nested subagent entry returned by `side_subagents` and `nest_reviews`
/// (Side_Subagent, src/gui/app_sidebar.odin:373).
pub const SideSubagent = struct {
    index: u32,
    depth: u8 = 0,
};

/// Cached forest of nested subagent rows (src/gui/app_sidebar.odin:410-505).
pub const SubagentForestCache = struct {
    rows: std.ArrayList(SideSubagent) = .empty,
    inputs: std.ArrayList(u32) = .empty,
    split: u32 = 0,
    view: ?u32 = null,
    hash: u64 = 0,
    valid: bool = false,

    pub fn deinit(self: *SubagentForestCache, gpa: std.mem.Allocator) void {
        self.rows.deinit(gpa);
        self.inputs.deinit(gpa);
        self.* = .{};
    }

    pub fn invalidate(self: *SubagentForestCache) void {
        self.valid = false;
    }

    pub fn slice(self: *const SubagentForestCache) []const SideSubagent {
        return self.rows.items;
    }
};

/// Deferred hover card state drawn after the main columns in `sidebar_post`
/// (src/gui/app_sidebar.odin:1242-1260).
pub const HoverCard = struct {
    active: bool = false,
    kind: sidebar_card.CardKind = .subagent,
    row: Rect = .{},
    owner: u32 = 0,
    subagent_index: u32 = 0,
};

/// Project header drag state (side_drag, src/gui/app_sidebar.odin:671-710).
pub const DragState = struct {
    project: ?u8 = null,
    drag_y: f32 = 0,
    dragging: bool = false,
    drop_target: ?u8 = null,
    drop_at_end: bool = false,
    dropped: bool = false,
};

/// Inline session rename state (rename_start, rename_end, side_rename_field).
pub const RenameState = struct {
    target: ?subagents.RunId = null,
    bytes: [app_file.TITLE_BYTES_MAX]u8 = undefined,
    name: kit.TextField.TextBuffer = .{ .bytes = &.{} },
    original: [app_file.TITLE_BYTES_MAX]u8 = undefined,
    original_len: u32 = 0,
    /// The field is in this frame: it holds the typed keys, not the composer.
    drawn: bool = false,

    pub fn active_for(self: *const RenameState, session_id: []const u8) bool {
        const t = self.target orelse return false;
        return std.mem.eql(u8, t.get(), session_id);
    }

    /// The text of the field; its bytes are those of this state, wherever it now is.
    pub fn buffer(self: *RenameState) *kit.TextField.TextBuffer {
        self.name.bytes = &self.bytes;
        return &self.name;
    }

    pub fn text(self: *const RenameState) []const u8 {
        return self.bytes[0..self.name.len];
    }

    pub fn set_text(self: *RenameState, value: []const u8) void {
        const clipped = sidebar_card.clip_grapheme_safe(value, self.bytes.len);
        self.buffer().set(clipped) catch unreachable;
        @memcpy(self.original[0..clipped.len], clipped);
        self.original_len = @intCast(clipped.len);
    }

    /// The user changed the text that the field opened with.
    pub fn edited(self: *const RenameState) bool {
        return !std.mem.eql(u8, self.text(), self.original[0..self.original_len]);
    }
    pub fn take_drawn(self: *RenameState) bool {
        defer self.drawn = false;
        return self.drawn;
    }
};

/// Deferred association hover popover state drawn above all sidebar rows in `sidebar_post`.
pub const AssocPopover = struct {
    open: bool = false,
    pinned: bool = false,
    chip_hovered: bool = false,
    chip_id: titan.Id = .none,
    overlay_id: titan.Id = .none,
    anchor: Rect = .{},
    owner: u32 = 0,
    subagent_index: ?u32 = null,
    list: AssociationList = .{},

    pub fn close(self: *AssocPopover) void {
        self.open = false;
        self.pinned = false;
        self.chip_hovered = false;
        self.overlay_id = .none;
    }
};

/// Per-session subagent pagination state, keyed by session ID so listing refreshes keep it.
pub const SubagentPage = struct {
    id: subagents.RunId,
    /// Visible subagent row budget after "+N more" (0: default `SUBAGENT_ROWS`).
    shown: u32 = 0,
};

/// The sidebar's state: the projects, the filter, collapse/rename/drag/hover state,
/// the list's lines and its scroll.
pub const UpdateStatus = enum(u8) {
    none,
    available,
    downloading,
    ready,
    applied,
};

pub const UpdateNotice = struct {
    status: UpdateStatus = .none,
    progress_pct: u8 = 0,
    popover_open: bool = false,
    dismissed: bool = false,
    changelog_requested: bool = false,
    install_requested: bool = false,
    button_id: titan.Id = .none,
    overlay_id: titan.Id = .none,
    version_bytes: [32]u8 = undefined,
    version_len: u8 = 0,
    age_bytes: [32]u8 = undefined,
    age_len: u8 = 0,
    notes_bytes: [384]u8 = undefined,
    notes_len: u16 = 0,

    pub fn visible(self: *const UpdateNotice) bool {
        return self.status != .none and !self.dismissed;
    }

    pub fn version(self: *const UpdateNotice) []const u8 {
        return self.version_bytes[0..self.version_len];
    }

    pub fn age(self: *const UpdateNotice) []const u8 {
        return self.age_bytes[0..self.age_len];
    }

    pub fn notes(self: *const UpdateNotice) []const u8 {
        return self.notes_bytes[0..self.notes_len];
    }

    pub fn set(
        self: *UpdateNotice,
        status: UpdateStatus,
        ver: []const u8,
        age_text: []const u8,
        notes_text: []const u8,
    ) void {
        self.status = status;
        self.dismissed = false;
        const v_clip = sidebar_card.clip_grapheme_safe(ver, self.version_bytes.len);
        @memcpy(self.version_bytes[0..v_clip.len], v_clip);
        self.version_len = @intCast(v_clip.len);
        const a_clip = sidebar_card.clip_grapheme_safe(age_text, self.age_bytes.len);
        @memcpy(self.age_bytes[0..a_clip.len], a_clip);
        self.age_len = @intCast(a_clip.len);
        const n_clip = sidebar_card.clip_grapheme_safe(notes_text, self.notes_bytes.len);
        @memcpy(self.notes_bytes[0..n_clip.len], n_clip);
        self.notes_len = @intCast(n_clip.len);
    }

    pub fn dismiss(self: *UpdateNotice) void {
        self.popover_open = false;
        self.dismissed = true;
    }

    pub fn take_install_request(self: *UpdateNotice) bool {
        const was = self.install_requested;
        self.install_requested = false;
        return was;
    }

    pub fn take_changelog_request(self: *UpdateNotice) bool {
        const was = self.changelog_requested;
        self.changelog_requested = false;
        return was;
    }
};

pub const SESSION_META_MAX: usize = 64;

/// Optional per-session Calm Rail display metadata (model label and diff counts).
pub const SessionMeta = struct {
    id_bytes: [app_file.SESSION_ID_BYTES_MAX]u8 = undefined,
    id_len: u16 = 0,
    model_bytes: [24]u8 = undefined,
    model_len: u8 = 0,
    diff_add: i32 = 0,
    diff_del: i32 = 0,

    pub fn id(self: *const SessionMeta) []const u8 {
        return self.id_bytes[0..self.id_len];
    }

    pub fn model(self: *const SessionMeta) []const u8 {
        return self.model_bytes[0..self.model_len];
    }
};

pub const Side = struct {
    /// Project 0 is the app's project; its name is the app's when the fixture gives none.
    projects: [PROJECTS_MAX]Project = @splat(.{}),
    project_count: u8 = 1,
    /// Fold toggle for the separate No Project section.
    loose_folded: bool = false,
    loose_shown: u32 = 0,
    /// Collapse toggle for the Pinned section header.
    pinned_collapsed: bool = false,
    /// Project index whose settings Gear button was clicked (Wave 3 settings scope hook).
    requested_project_settings: ?u8 = null,
    /// Footer update badge and interactive update popover state.
    update: UpdateNotice = .{},
    /// Optional per-session Calm Rail metadata (short model label, +add -del diff badge).
    session_meta: [SESSION_META_MAX]SessionMeta = @splat(.{}),
    session_meta_count: u8 = 0,
    /// Only the open session and the running ones (the eye).
    active_only: bool = false,
    /// Session ordering inside each project group.
    sort: SidebarSort = .updated,
    /// Status filter for visible sessions.
    filter: SidebarFilter = .all,
    /// True when the compact sort/filter bar is explicitly toggled open.
    view_controls_open: bool = false,
    /// True while Cmd (macOS) / Ctrl is held to show ⌘1..⌘9 shortcuts.
    cmd_held: bool = false,
    /// True while Alt (Option on macOS) is held to peek branch/worktree badges on rows.
    alt_held: bool = false,
    /// O(1) normalized directory path -> project group index.
    path_index: ProjectPathIndex = .empty,
    path_index_valid: bool = false,
    /// Last sidebar footer width for quantized `.cached("side_foot", gen)` stamping.
    foot_width: f32 = 0,
    /// The clock of the ages, in seconds since 1970; 0: no ages.
    now_s: i64 = 0,
    /// The first line in view, its pixels above the list, and the scroll state of the wheel.
    first: u32 = 0,
    first_px: f32 = 0,
    wheel_remainder: f32 = 0,
    background: subagents.Background,
    /// Stable session-ID subagent collapse table (toggle_collapsed, src/gui/app_sidebar.odin:252).
    collapsed_ids: [COLLAPSED_MAX]subagents.RunId = undefined,
    collapsed_count: u32 = 0,
    /// Stable session-ID subagent expansion table for clickable "+N more" / "Show less".
    subagent_pages: [COLLAPSED_MAX]SubagentPage = undefined,
    subagent_page_count: u32 = 0,
    pending: ?subagents.RunId = null,
    wheeled: bool = false,
    /// The session that the last frame selected: an update can move its index.
    revealed: Anchors.Key = .none,
    anchors: Anchors = .{},
    forest_cache: SubagentForestCache = .{},
    hover_card: HoverCard = .{},
    /// Hover/click popover for multi-issue/PR/subagent association chips.
    assoc_popover: AssocPopover = .{},
    /// Last association activated from a chip or popover click.
    last_activated_assoc: ?sidebar_card.card_associations.StoredAssociation = null,
    /// Expand state of the live "Waiting on you (N)" indicator drawer.
    waiting_expanded: bool = false,
    /// The subagent row that the pointer clicked: it shows no hover card over the opened tab
    /// until the pointer leaves it.
    card_closed: titan.Id = .none,
    drag: DragState = .{},
    rename: RenameState = .{},
    target_menu: sidebar_actions.TargetMenu = .{},
    ctx_menu: ctx_menu_file.CtxMenu = .{},
    items_list: std.ArrayList(Item) = .empty,
    items: []Item = &.{},
    item_count: u32 = 0,
    plan_arena: std.heap.ArenaAllocator,

    pub fn take_project_settings_request(side: *Side) ?u8 {
        const idx = side.requested_project_settings;
        side.requested_project_settings = null;
        return idx;
    }

    pub fn set_session_meta(
        side: *Side,
        session_id: []const u8,
        model_short: []const u8,
        diff_add: i32,
        diff_del: i32,
    ) void {
        if (session_id.len == 0) return;
        const slot: *SessionMeta = blk: {
            for (side.session_meta[0..side.session_meta_count]) |*m| {
                if (std.mem.eql(u8, m.id(), session_id)) break :blk m;
            }
            if (side.session_meta_count < SESSION_META_MAX) {
                const idx = side.session_meta_count;
                side.session_meta_count += 1;
                break :blk &side.session_meta[idx];
            }
            break :blk &side.session_meta[SESSION_META_MAX - 1];
        };
        const id_clip = sidebar_card.clip_grapheme_safe(session_id, slot.id_bytes.len);
        @memcpy(slot.id_bytes[0..id_clip.len], id_clip);
        slot.id_len = @intCast(id_clip.len);
        const mod_clip = sidebar_card.clip_grapheme_safe(model_short, slot.model_bytes.len);
        @memcpy(slot.model_bytes[0..mod_clip.len], mod_clip);
        slot.model_len = @intCast(mod_clip.len);
        slot.diff_add = diff_add;
        slot.diff_del = diff_del;
    }

    pub fn session_meta_of(side: *const Side, session_id: []const u8) ?*const SessionMeta {
        for (side.session_meta[0..side.session_meta_count]) |*m| {
            if (std.mem.eql(u8, m.id(), session_id)) return m;
        }
        return null;
    }

    pub fn init(gpa: std.mem.Allocator) Side {
        return .{
            .background = .init(gpa),
            .plan_arena = .init(gpa),
        };
    }

    pub fn deinit(side: *Side, gpa: std.mem.Allocator) void {
        side.background.deinit();
        side.forest_cache.deinit(gpa);
        side.items_list.deinit(gpa);
        side.path_index.deinit(gpa);
        side.plan_arena.deinit();
        side.path_index_valid = false;
        side.items = &.{};
        side.item_count = 0;
    }
    pub fn clear_items(side: *Side) void {
        side.items_list.clearRetainingCapacity();
        side.items = side.items_list.items;
        side.item_count = 0;
    }
    pub fn lines(side: *const Side) []const Item {
        return side.items[0..side.item_count];
    }

    pub fn is_collapsed_id(side: *const Side, id: []const u8) bool {
        for (side.collapsed_ids[0..side.collapsed_count]) |*entry| {
            if (std.mem.eql(u8, entry.get(), id)) return true;
        }
        return false;
    }

    pub fn subagent_shown(side: *const Side, id: []const u8) u32 {
        for (side.subagent_pages[0..side.subagent_page_count]) |*entry| {
            if (std.mem.eql(u8, entry.id.get(), id)) return entry.shown;
        }
        return 0;
    }

    pub fn set_subagent_shown(side: *Side, id: []const u8, shown: u32) void {
        for (side.subagent_pages[0..side.subagent_page_count], 0..) |*entry, i| {
            if (!std.mem.eql(u8, entry.id.get(), id)) continue;
            if (shown == 0) {
                side.subagent_page_count -= 1;
                side.subagent_pages[i] = side.subagent_pages[side.subagent_page_count];
            } else {
                entry.shown = shown;
            }
            return;
        }
        if (shown == 0) return;
        const run_id = subagents.RunId.from(id) catch return;
        if (side.subagent_page_count < COLLAPSED_MAX) {
            side.subagent_pages[side.subagent_page_count] = .{ .id = run_id, .shown = shown };
            side.subagent_page_count += 1;
        } else {
            for (1..COLLAPSED_MAX) |i| side.subagent_pages[i - 1] = side.subagent_pages[i];
            side.subagent_pages[COLLAPSED_MAX - 1] = .{ .id = run_id, .shown = shown };
        }
    }

    fn add(side: *Side, gpa: std.mem.Allocator, item: Item) std.mem.Allocator.Error!void {
        try side.items_list.append(gpa, item);
        side.items = side.items_list.items;
        side.item_count = @intCast(side.items_list.items.len);
    }
};

/// What a fixture gives that the host does not serve yet.
pub const Fixture = struct {
    /// The clock of the ages, an RFC 3339 time in UTC.
    now: []const u8 = "",
    /// The projects; the first one is the app's.
    projects: []const ProjectFixture = &.{},
    /// The project, the pin and the unread mark of a session, by its id.
    rows: []const RowFixture = &.{},
};

pub const ProjectFixture = struct {
    name: []const u8 = "",
    branch: []const u8 = "",
    cwd: []const u8 = "",
    loose: bool = false,
    pinned: bool = false,
    depth: u8 = 0,
};
pub const RowFixture = struct {
    id: []const u8,
    project: u8 = 0,
    pinned: bool = false,
    unread: bool = false,
    failed: bool = false,
    fail_msg: []const u8 = "",
    waiting_prompt: []const u8 = "",
    waiting_is_ask: bool = false,
    has_btw: bool = false,
    has_oracle: bool = false,
};

pub const FixtureError = std.mem.Allocator.Error ||
    error{ TooManyProjects, UnknownSession, UnknownProject, BadTime };

/// Takes a fixture's projects and rows; the sessions are in the app already.
pub fn load_fixture(app: *App, fixture: Fixture) FixtureError!void {
    if (fixture.projects.len > PROJECTS_MAX) return error.TooManyProjects;
    const side = &app.side;
    if (fixture.now.len > 0) side.now_s = epoch_seconds(fixture.now) orelse return error.BadTime;
    side.project_count = @intCast(@max(1, fixture.projects.len));
    for (fixture.projects, side.projects[0..fixture.projects.len]) |given, *project| {
        project.name.set(given.name);
        project.branch.set(given.branch);
        if (given.cwd.len > 0) project.cwd.set(given.cwd) else project.cwd.set(given.name);
        project.loose = given.loose;
        project.pinned = given.pinned;
        project.depth = given.depth;
    }
    rebuild_path_index(app);
    for (fixture.rows) |row| {
        const index = app.find_session(row.id) orelse return error.UnknownSession;
        if (row.project >= side.project_count) return error.UnknownProject;
        const entry = &app.sessions.items[index];
        entry.project = row.project;
        if (row.pinned) try state_file.add_pin(app.gpa, &app.ui_state.pinned_sessions, row.id);
        entry.unread = row.unread;
        entry.failed = row.failed;
        entry.set_fail_msg(row.fail_msg);
        entry.set_waiting_prompt(row.waiting_prompt, row.waiting_is_ask);
        entry.has_btw = row.has_btw;
        entry.has_oracle = row.has_oracle;
    }
}

/// A project's name: project 0 without a name of its own has the app's.
fn project_name(app: *const App, project: u8) []const u8 {
    const name = app.side.projects[project].name.get();
    if (project == 0 and name.len == 0) return app.project_name();
    return name;
}

/// The end of a project's folder that tells it from the other projects of its name
/// ("projects/ymir" and "work/ymir"); "" when no other project has its name. The reference
/// shows the folder's base name only (src/gui/app_sidebar.odin:985), so two folders of one
/// name looked the same.
pub fn project_place(app: *const App, project: u8) []const u8 {
    const own = app.side.projects[project].cwd.get();
    const name = project_name(app, project);
    var parts: u32 = 0;
    for (0..app.side.project_count) |other_index| {
        const other: u8 = @intCast(other_index);
        if (other == project) continue;
        if (!std.mem.eql(u8, project_name(app, other), name)) continue;
        parts = @max(parts, parts_to_differ(own, app.side.projects[other].cwd.get()));
    }
    if (parts == 0) return "";
    return path_tail(own, parts);
}

/// The count of last path parts that tells `own` from `other`: the parts they share, and one.
fn parts_to_differ(own: []const u8, other: []const u8) u32 {
    var parts: u32 = 1;
    var own_end = own.len;
    var other_end = other.len;
    while (own_end > 0 and other_end > 0) : (parts += 1) {
        const own_start = if (std.mem.findScalarLast(u8, own[0..own_end], '/')) |at| at + 1 else 0;
        const other_start =
            if (std.mem.findScalarLast(u8, other[0..other_end], '/')) |at| at + 1 else 0;
        if (!std.mem.eql(u8, own[own_start..own_end], other[other_start..other_end])) break;
        own_end = own_start -| 1;
        other_end = other_start -| 1;
    }
    return parts;
}

/// The last `parts` parts of `path`; the whole path when it has no more.
fn path_tail(path: []const u8, parts: u32) []const u8 {
    std.debug.assert(parts > 0);
    var start = path.len;
    for (0..parts) |_| {
        const at = std.mem.findScalarLast(u8, path[0..start -| 1], '/') orelse return path;
        start = at + 1;
        if (start <= 1) return path;
    }
    return path[start..];
}

/// Rebuild the O(1) normalized directory path -> project group index from `app.side.projects`.
pub fn rebuild_path_index(app: *App) void {
    const side = &app.side;
    side.path_index.clear();
    for (0..side.project_count) |pi| {
        const p: u8 = @intCast(pi);
        const key = project_key(app, p);
        if (key.len == 0) continue;
        side.path_index.put(app.gpa, key, p) catch {
            side.path_index_valid = false;
            return;
        };
    }
    side.path_index_valid = true;
}

/// Resolve a directory, trailing-slash path, or worktree subpath to its project group in O(1)
/// using `app.side.path_index` (falling back to normalized scan if the index is not built).
pub fn resolve_project_for_path(app: *const App, path: []const u8) ?u8 {
    if (path.len == 0) return null;
    if (app.side.path_index_valid) {
        const idx = app.side.path_index.resolve(path) orelse return null;
        if (idx < app.side.project_count) return @intCast(idx);
    }
    var path_buf: [sidebar_plan.PATH_BUF_MAX]u8 = undefined;
    const norm = sidebar_plan.normalize_path(path, &path_buf);
    if (norm.len == 0) return null;
    var best: ?u8 = null;
    var best_len: usize = 0;
    for (0..app.side.project_count) |pi| {
        const p: u8 = @intCast(pi);
        var key_buf: [sidebar_plan.PATH_BUF_MAX]u8 = undefined;
        const key = sidebar_plan.normalize_path(project_key(app, p), &key_buf);
        if (key.len == 0 or key.len > norm.len) continue;
        if (!std.mem.startsWith(u8, norm, key)) continue;
        const boundary = norm.len == key.len or norm[key.len] == '/' or
            (key.len == 1 and key[0] == '/');
        if (boundary and key.len > best_len) {
            best = p;
            best_len = key.len;
        }
    }
    return best;
}

/// The group of the app's open folder: the project with the app's root as its folder; 0 when
/// none has it.
pub fn current_project(app: *const App) u8 {
    const root = app.project_root();
    if (root.len == 0) return 0;
    if (app.side.path_index_valid) {
        if (app.side.path_index.get_exact(root)) |idx| {
            if (idx < app.side.project_count) return @intCast(idx);
        }
    }
    for (0..app.side.project_count) |pi| {
        const p: u8 = @intCast(pi);
        if (std.mem.eql(u8, app.side.projects[p].cwd.get(), root)) return p;
    }
    return 0;
}
/// becomes the app's folder, so the session starts there (src/gui/app_ctxmenu.odin:278).
pub fn new_session_in(app: *App, group: u8) std.mem.Allocator.Error!void {
    if (app.current() == null and group != current_project(app) and !app.may_leave(null)) return;
    try use_project_folder(app, group);
    app.intent = .create;
    app.focus = .composer;
}

/// Makes the folder of project `group` the app's folder: a new session and the composer's
/// files then use it.
pub fn use_project_folder(app: *App, group: u8) std.mem.Allocator.Error!void {
    if (group >= app.side.project_count or group == current_project(app)) return;
    const root = app.side.projects[group].cwd.get();
    if (root.len == 0) return;
    const draft_key = try app.gpa.print("new:{s}", .{root});
    errdefer app.gpa.free(draft_key);
    // The text in the box is the draft of the folder that the box leaves.
    if (app.current() == null) {
        if (app.new_draft_key.len != 0) try app.composer.leave(app.gpa, app.new_draft_key);
        app.composer.arrive(app.gpa, draft_key);
    }
    app.gpa.free(app.new_draft_key);
    app.new_draft_key = draft_key;
    app.set_project_root(root);
    app.set_project(std.fs.path.basename(root));
}

/// The group of folder `root`, added after the others when none has it. Group 0 is the app's
/// first folder: it takes that folder's root and name before another group joins, and it is
/// the new folder's group while it has neither a root nor a session
/// (src/state/state.odin:950-954: an opened folder joins the sidebar; a listed one stays).
pub fn add_project_group(app: *App, root: []const u8) error{TooManyProjects}!u8 {
    const side = &app.side;
    const is_scratch = app.no_project_root().len > 0 and
        std.mem.eql(u8, root, app.no_project_root());
    const first = &side.projects[0];
    if (first.cwd.len == 0) {
        if (app.project_root().len > 0) {
            first.cwd.set(app.project_root());
            if (first.name.len == 0) first.name.set(app.project_name());
            if (app.no_project_root().len > 0 and
                std.mem.eql(u8, app.project_root(), app.no_project_root()))
            {
                first.loose = true;
            }
            rebuild_path_index(app);
        } else if (project_session_count(app, 0) == 0) {
            first.cwd.set(root);
            first.name.set(std.fs.path.basename(root));
            if (is_scratch) first.loose = true;
            rebuild_path_index(app);
            return 0;
        }
    }
    if (side.path_index_valid) {
        if (side.path_index.get_exact(root)) |idx| {
            if (idx < side.project_count and side.projects[idx].cwd.len > 0) {
                if (is_scratch) side.projects[idx].loose = true;
                return @intCast(idx);
            }
        }
    } else {
        for (0..side.project_count) |pi| {
            const p: u8 = @intCast(pi);
            if (std.mem.eql(u8, side.projects[p].cwd.get(), root)) {
                if (is_scratch) side.projects[p].loose = true;
                return p;
            }
        }
    }
    if (side.project_count == PROJECTS_MAX) return error.TooManyProjects;
    const added = side.project_count;
    side.projects[added] = .{ .loose = is_scratch };
    side.projects[added].cwd.set(root);
    side.projects[added].name.set(std.fs.path.basename(root));
    side.project_count += 1;
    if (side.path_index_valid) {
        side.path_index.put(app.gpa, root, added) catch {
            side.path_index_valid = false;
        };
    } else {
        rebuild_path_index(app);
    }
    return added;
}
/// Stable project key for persistent fold/order state.
fn project_key(app: *const App, project: u8) []const u8 {
    const cwd = app.side.projects[project].cwd.get();
    if (cwd.len > 0) return cwd;
    return project_name(app, project);
}

/// Combine live session status with unread and failure state
/// (row_status, src/gui/app_sidebar.odin:127-133).
pub fn row_status(app: *const App, index: u32) RowStatus {
    const entry = app.sessions.items[index];
    if (entry.failed) return .failed;
    if (entry.waiting_len > 0) return .waiting;
    return switch (entry.status) {
        .running => .running,
        .interrupted => .waiting,
        .idle => if (entry.unread and !app.is_active_session(index)) .unread else .idle,
    };
}

/// Live status of the `/btw` child row under `owner`, isolated from `owner`'s own status.
pub fn btw_row_status(app: *const App, owner: u32) RowStatus {
    const parent_id = app.session_id(owner);
    if (app.btw.side_of(parent_id) == null) return .idle;
    if (app.btw.failed_of(parent_id)) return .failed;
    if (app.btw.waiting_of(parent_id)) return .waiting;
    const side_active = app.is_current(owner) and app.btw_active();
    return switch (app.btw.status_of(parent_id)) {
        .running => .running,
        .interrupted => .waiting,
        .idle => if (app.btw.unread_of(parent_id) and !side_active) .unread else .idle,
    };
}
/// Format why a waiting or failed session needs attention
/// (row_reason, src/gui/app_sidebar.odin:163-177).
pub fn row_reason(
    app: *const App,
    index: u32,
    status: RowStatus,
    buffer: *[TEXT_BYTES_MAX]u8,
) []const u8 {
    const entry = &app.sessions.items[index];
    if (status != .waiting and status != .failed) {
        return switch (entry.lock_status) {
            .held => if (entry.lock_holder_pid) |pid|
                std.mem.print(buffer, "Read-only (pid {d})", .{pid}) catch ""
            else
                "Read-only · open elsewhere",
            .free, .unknown => "",
        };
    }
    var stripped_buf: [TEXT_BYTES_MAX]u8 = undefined;
    if (status == .waiting) {
        const raw_prompt = std.mem.trim(u8, entry.waiting_prompt(), " \t\r\n");
        if (raw_prompt.len == 0) return "";
        const prompt = sidebar_card.strip_markdown_links_for_preview(raw_prompt, &stripped_buf);
        const prefix = if (entry.waiting_is_ask) "Asked: " else "Awaiting: ";
        return std.mem.print(buffer, "{s}{s}", .{ prefix, prompt }) catch "";
    }
    const raw_msg = std.mem.trim(u8, entry.fail_msg(), " \t\r\n");
    if (raw_msg.len == 0) return "";
    const msg = sidebar_card.strip_markdown_links_for_preview(raw_msg, &stripped_buf);
    return std.mem.print(buffer, "Failed: {s}", .{msg}) catch "";
}

fn status_color(status: RowStatus) ColorToken {
    return switch (status) {
        .idle => .faint,
        .unread => .success,
        .running => .accent,
        .waiting => .warning,
        .failed => .danger,
    };
}

/// How urgent a folded project's dot is: waiting > failed > running > unread > idle
/// (urgency, src/gui/app_sidebar.odin:179-189).
pub fn urgency(status: RowStatus) u8 {
    return switch (status) {
        .idle => 0,
        .unread => 1,
        .running => 2,
        .failed => 3,
        .waiting => 4,
    };
}

/// The session is in the Pinned section: `ui_state.pinned_sessions` is the one list of pins,
/// and the GUI state saves it (src/gui/app_sidebar.odin:786).
pub fn session_pinned(app: *const App, index: u32) bool {
    return state_file.is_pinned(app.ui_state.pinned_sessions.items, app.session_id(index));
}

/// The menu's Pin and the row's pin button: both toggle the one list
/// (src/gui/app_state.odin:320).
fn toggle_pin_session(app: *App, index: u32) std.mem.Allocator.Error!void {
    _ = try state_file.toggle_pin(app.gpa, &app.ui_state.pinned_sessions, app.session_id(index));
}

/// Folded project hidden-session urgency (hidden_status, src/gui/app_sidebar.odin:516-521).
pub fn hidden_status(app: *const App, index: u32, current: ?u32, best: RowStatus) RowStatus {
    if (current == index or session_pinned(app, index)) return best;
    const each = row_status(app, index);
    return if (urgency(each) > urgency(best)) each else best;
}

/// Wall seconds for row times: a fixture's pinned time, else the frame's wall clock; 0: unknown.
fn now_seconds(app: *const App) i64 {
    if (app.side.now_s > 0) return app.side.now_s;
    return @divFloor(app.wall_ms, 1000);
}

/// Elapsed run time in minutes and hours: "<1m", "3m", "1h 5m"
/// (elapsed_short, src/gui/app_sidebar.odin:202-209).
pub fn elapsed_short(seconds: i64, buffer: *[TAG_BYTES_MAX]u8) []const u8 {
    if (seconds < 60) return "<1m";
    if (seconds < 3600) {
        return std.mem.print(buffer, "{d}m", .{@divFloor(seconds, 60)}) catch unreachable;
    }
    const hours = @divFloor(seconds, 3600);
    const mins = @mod(@divFloor(seconds, 60), 60);
    return std.mem.print(buffer, "{d}h {d}m", .{ hours, mins }) catch unreachable;
}

/// Choose the subagent's registered name or agent fallback
/// (subagent_who, src/gui/app_sidebar.odin:212-214).
pub fn subagent_who(name: []const u8, agent: []const u8) []const u8 {
    return if (name.len > 0) name else agent;
}

/// Combine subagent identity and display title: "name: title" or "name"
/// (fmt_subagent, src/gui/app_sidebar.odin:217-219).
pub fn fmt_subagent(
    name: []const u8,
    agent: []const u8,
    display_title: []const u8,
    buffer: *[TEXT_BYTES_MAX]u8,
) []const u8 {
    const who = subagent_who(name, agent);
    if (display_title.len == 0) return who;
    if (who.len == 0) return display_title;
    return std.mem.print(buffer, "{s}: {s}", .{ who, display_title }) catch who;
}

/// Extract readable prose from a prompt title, replacing context block markers with their
/// chip labels, hiding the block, and stripping NBSP chip padding
/// (title_prose, src/gui/app_sidebar.odin:223-236).
pub fn title_prose(text: []const u8, buffer: *[TEXT_BYTES_MAX]u8) []const u8 {
    const context_block = @import("../../pages/chat/composer/context_block.zig");
    var parse_buf: [16 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&parse_buf);
    const block = context_block.parse(fba.allocator(), text) catch null;
    var out_len: usize = 0;
    if (block) |blk| {
        const prose = text[0..blk.start];
        var at: u32 = 0;
        for (blk.markers) |marker| {
            append_prose_clean(prose[at..marker.start], buffer, &out_len);
            append_prose_clean(blk.records[marker.record].label, buffer, &out_len);
            at = marker.end;
        }
        append_prose_clean(prose[at..], buffer, &out_len);
    } else {
        append_prose_clean(text, buffer, &out_len);
    }
    return std.mem.trim(u8, buffer[0..out_len], " \t\r\n");
}

fn append_prose_clean(src: []const u8, buffer: *[TEXT_BYTES_MAX]u8, out_len: *usize) void {
    var i: usize = 0;
    while (i < src.len and out_len.* < buffer.len) {
        // UTF-8 U+00A0 (NBSP) is 0xC2 0xA0 -> collapse to ASCII space.
        if (i + 1 < src.len and src[i] == 0xC2 and src[i + 1] == 0xA0) {
            if (out_len.* > 0 and buffer[out_len.* - 1] != ' ') {
                buffer[out_len.*] = ' ';
                out_len.* += 1;
            }
            i += 2;
            continue;
        }
        buffer[out_len.*] = src[i];
        out_len.* += 1;
        i += 1;
    }
}

/// Derive a new session title from its first non-empty prompt line, else "New session"
/// (new_title, src/gui/app_sidebar.odin:239-249).
pub fn new_title(first_user_text: []const u8, buffer: *[TEXT_BYTES_MAX]u8) []const u8 {
    const prose = title_prose(first_user_text, buffer);
    const nl = std.mem.indexOfScalar(u8, prose, '\n') orelse prose.len;
    const line = std.mem.trim(u8, prose[0..nl], " \t\r");
    if (line.len > 0) return line;
    return "New session";
}

/// Toggle a session's subagent fold by stable session ID
/// (toggle_collapsed, src/gui/app_sidebar.odin:252-259).
pub fn toggle_collapsed(app: *App, session_id: []const u8) void {
    const side = &app.side;
    for (0..side.collapsed_count) |i| {
        if (std.mem.eql(u8, side.collapsed_ids[i].get(), session_id)) {
            side.collapsed_count -= 1;
            side.collapsed_ids[i] = side.collapsed_ids[side.collapsed_count];
            return;
        }
    }
    if (side.collapsed_count < COLLAPSED_MAX) {
        if (subagents.RunId.from(session_id)) |rid| {
            side.collapsed_ids[side.collapsed_count] = rid;
            side.collapsed_count += 1;
        } else |_| {}
    }
}

fn is_subagents_collapsed(app: *const App, owner: u32) bool {
    return app.side.is_collapsed_id(app.session_id(owner));
}

/// Save a project fold choice into persistent state and request a redraw
/// (set_folded, src/gui/app_sidebar.odin:262-266).
pub fn set_folded(app: *App, ctx: ?*Context, key: []const u8, folded: bool) void {
    if (std.mem.eql(u8, key, state_file.NO_PROJECT)) {
        app.side.loose_folded = folded;
    } else {
        for (0..app.side.project_count) |pi| {
            const p: u8 = @intCast(pi);
            if (std.mem.eql(u8, project_key(app, p), key)) {
                // Keep project.toggled aligned with desired folded state.
                const has_sessions = project_session_count(app, p) > 0;
                const default_folded = !has_sessions and p != 0;
                app.side.projects[p].toggled = folded != default_folded;
                break;
            }
        }
    }
    state_file.set_folded(app.gpa, &app.ui_state, key, folded) catch |err| {
        std.log.warn("sidebar fold state update failed: {t}", .{err});
    };
    if (ctx) |c| c.refresh(@src());
}

fn project_session_count(app: *const App, project: u8) u32 {
    var count: u32 = 0;
    for (app.sessions.items) |entry| {
        if (entry.project == project) count += 1;
    }
    return count;
}

/// Reset visit time so a session becomes unread until opened again
/// (mark_unread, src/gui/app_sidebar.odin:275-280).
pub fn mark_unread(app: *App, index: u32) void {
    if (index >= app.session_count()) return;
    const entry = &app.sessions.items[index];
    entry.unread = true;
    const id = app.session_id(index);
    const visit_s = if (entry.active_s > 0) entry.active_s - 1 else 0;
    state_file.mark_visited(app.gpa, &app.ui_state, id, visit_s) catch |err| {
        std.log.warn("sidebar mark_unread state update failed: {t}", .{err});
    };
}

/// Start focused inline rename from a session row's title
/// (rename_start, src/gui/app_sidebar.odin:283-291).
pub fn rename_start(app: *App, ctx: ?*Context, index: u32) void {
    if (index >= app.session_count()) return;
    const id = app.session_id(index);
    const rid = subagents.RunId.from(id) catch return;
    app.side.rename.target = rid;
    var title_buf: [TEXT_BYTES_MAX]u8 = undefined;
    const current_title = row_title(app, index, &title_buf);
    app.side.rename.set_text(current_title);
    if (ctx) |c| c.refresh(@src());
}

/// Leave inline rename and clear its buffer (rename_end, src/gui/app_sidebar.odin:293-297).
pub fn rename_end(app: *App, ctx: ?*Context) void {
    app.side.rename.target = null;
    app.side.rename.set_text("");
    if (ctx) |c| c.refresh(@src());
}

/// Save a nonempty session name into local state and request a host update
/// (session_rename, src/gui/app_sidebar.odin:301-326).
pub fn session_rename(app: *App, ctx: ?*Context, session_id: []const u8, typed: []const u8) bool {
    const trimmed = std.mem.trim(u8, typed, " \t\r\n");
    if (trimmed.len == 0) return false;
    state_file.set_status_override(
        app.gpa,
        &app.ui_state.session_names,
        session_id,
        trimmed,
    ) catch |err| {
        std.log.warn("sidebar rename state update failed: {t}", .{err});
    };
    app.request_rename(session_id, trimmed);
    if (ctx) |c| c.refresh(@src());
    return true;
}

/// Resolve the sidebar title and fallbacks (row_title, src/gui/app_sidebar.odin:329-337).
pub fn row_title(app: *const App, index: u32, buffer: *[TEXT_BYTES_MAX]u8) []const u8 {
    const id = app.session_id(index);
    if (app.ui_state.session_names.get(id)) |override| {
        // Older builds offered the raw id in the rename field; a name kept from it is no name.
        if (override.len > 0 and !std.mem.eql(u8, override, id)) return override;
    }
    if (app.subagents.find(id)) |subagent| {
        return app.subagent_label(@backingInt(subagent));
    }
    const title = app.session_title(index);
    if (title.len > 0) return title_prose(title, buffer);
    if (app.is_active_session(index)) {
        const prompt = app.first_user_prompt();
        if (prompt.len > 0) return new_title(prompt, buffer);
    }
    return "New session";
}

/// Derive provider subagent depth from its session path ("/session/" count)
/// (subagent_depth, src/gui/app_sidebar.odin:510-512).
pub fn subagent_depth(kind: subagent_activity.SubagentKind, id: []const u8) u8 {
    if (kind != .subagent) return 0;
    var count: u8 = 0;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, id, pos, "/session/")) |found| {
        count +|= 1;
        pos = found + "/session/".len;
    }
    return count;
}

/// Input record for `nest_reviews` so nesting is testable independently of App state.
pub const NestInput = struct {
    id: []const u8,
    of: []const u8 = "",
    spawn_parent: []const u8 = "",
    running: bool = false,
    cleaning: bool = false,
    kind: subagent_activity.SubagentKind = .ymir,
};

/// Build and cache a cycle-safe display forest from explicit review targets (`of`) or
/// spawning parent IDs (`spawn_parent`), keeping sibling creation order and preserving
/// the explicit review hide-with-target policy
/// (nest_reviews, src/gui/app_sidebar.odin:410-505).
pub fn nest_reviews(
    cache: *SubagentForestCache,
    gpa: std.mem.Allocator,
    scratch: std.mem.Allocator,
    all: []const NestInput,
    tops: []const u32,
    subs: []const u32,
    viewing_index: ?u32,
) std.mem.Allocator.Error![]const SideSubagent {
    const input_hash = hash_nest_inputs(all);
    const total_inputs = tops.len + subs.len;
    var same = cache.valid and cache.view == viewing_index and cache.hash == input_hash and
        cache.split == tops.len and cache.inputs.items.len == total_inputs;
    if (same) {
        for (tops, 0..) |v, i| {
            if (cache.inputs.items[i] != v) {
                same = false;
                break;
            }
        }
    }
    if (same) {
        for (subs, 0..) |v, i| {
            if (cache.inputs.items[tops.len + i] != v) {
                same = false;
                break;
            }
        }
    }
    if (same) return cache.slice();
    const n = all.len;
    const parent = try scratch.alloc(?u32, n);
    defer scratch.free(parent);
    @memset(parent, null);
    const visible = try scratch.alloc(bool, n);
    defer scratch.free(visible);
    @memset(visible, false);

    const find_in_all = struct {
        fn find(items: []const NestInput, id: []const u8) ?u32 {
            if (id.len == 0) return null;
            for (items, 0..) |it, idx| {
                if (std.mem.eql(u8, it.id, id)) return @intCast(idx);
            }
            return null;
        }
    }.find;
    const find_in_tops = struct {
        fn find(items: []const NestInput, top_ids: []const u32, id: []const u8) ?u32 {
            if (id.len == 0) return null;
            for (top_ids) |ti| {
                if (ti < items.len and std.mem.eql(u8, items[ti].id, id)) return ti;
            }
            return null;
        }
    }.find;

    for (tops) |i| {
        if (i >= n) continue;
        const w = all[i];
        // Hide finished explicit review when its target exists in the roster but is not listed.
        if (w.of.len > 0 and find_in_tops(all[0..n], tops, w.of) == null and
            find_in_all(all[0..n], w.of) != null and !w.running and !w.cleaning and
            viewing_index != i)
        {
            continue;
        }
        visible[i] = true;
    }

    for (tops) |i| {
        if (i >= n or !visible[i]) continue;
        const w = all[i];
        var chosen: ?u32 = null;
        if (find_in_tops(all[0..n], tops, w.of)) |k| {
            if (k != i and visible[k]) chosen = k;
        }
        if (chosen == null) {
            if (find_in_tops(all[0..n], tops, w.spawn_parent)) |k| {
                if (k != i and visible[k]) chosen = k;
            }
        }
        parent[i] = chosen;
    }

    // Functional graph cycle flattening: every cycle member becomes a root (parent = null).
    const visit_state = try scratch.alloc(u8, n);
    defer scratch.free(visit_state);
    @memset(visit_state, 0);
    const path = try scratch.alloc(u32, n);
    defer scratch.free(path);
    for (tops) |i| {
        if (i >= n or visit_state[i] != 0) continue;
        var path_len: usize = 0;
        var k: ?u32 = i;
        while (k) |cur| {
            if (visit_state[cur] != 0) break;
            visit_state[cur] = 1;
            path[path_len] = cur;
            path_len += 1;
            k = parent[cur];
        }
        if (k) |cycle_start| {
            if (visit_state[cycle_start] == 1) {
                var c = cycle_start;
                for (0..n) |_| {
                    const next_p = parent[c];
                    parent[c] = null;
                    c = next_p orelse break;
                    if (c == cycle_start) break;
                }
            }
        }
        for (path[0..path_len]) |v| visit_state[v] = 2;
    }

    // Link children in source (creation) order.
    const head = try scratch.alloc(?u32, n);
    defer scratch.free(head);
    @memset(head, null);
    const tail = try scratch.alloc(?u32, n);
    defer scratch.free(tail);
    @memset(tail, null);
    const next_sib = try scratch.alloc(?u32, n);
    defer scratch.free(next_sib);
    @memset(next_sib, null);
    for (0..n) |idx| {
        const i: u32 = @intCast(idx);
        if (!visible[i]) continue;
        const p = parent[i] orelse continue;
        if (tail[p]) |t| {
            next_sib[t] = i;
        } else {
            head[p] = i;
        }
        tail[p] = i;
    }

    // Iterative DFS emitting roots and nested descendants.
    cache.rows.clearRetainingCapacity();
    try cache.rows.ensureTotalCapacity(gpa, total_inputs);
    const stack = try scratch.alloc(SideSubagent, n);
    defer scratch.free(stack);
    for (tops) |root| {
        if (root >= n or !visible[root] or parent[root] != null) continue;
        var sp: usize = 0;
        stack[sp] = .{ .index = root, .depth = 0 };
        sp += 1;
        while (sp > 0) {
            sp -= 1;
            const r = stack[sp];
            try cache.rows.append(gpa, r);
            if (r.index != root) {
                if (next_sib[r.index]) |sib| {
                    if (sp < stack.len) {
                        stack[sp] = .{ .index = sib, .depth = r.depth };
                        sp += 1;
                    }
                }
            }
            if (head[r.index]) |child| {
                if (sp < stack.len) {
                    stack[sp] = .{ .index = child, .depth = r.depth +| 1 };
                    sp += 1;
                }
            }
        }
    }
    for (subs) |sub_idx| {
        try cache.rows.append(gpa, .{ .index = sub_idx, .depth = 0 });
    }

    cache.inputs.clearRetainingCapacity();
    try cache.inputs.ensureTotalCapacity(gpa, total_inputs);
    cache.inputs.appendSliceAssumeCapacity(tops);
    cache.inputs.appendSliceAssumeCapacity(subs);
    cache.split = @intCast(tops.len);
    cache.view = viewing_index;
    cache.hash = input_hash;
    cache.valid = true;
    return cache.slice();
}

fn hash_nest_inputs(all: []const NestInput) u64 {
    var hasher = std.hash.Wyhash.init(0);
    for (all) |item| {
        hasher.update(item.id);
        hasher.update("\x00");
        hasher.update(item.of);
        hasher.update("\x00");
        hasher.update(item.spawn_parent);
        hasher.update(&.{
            @intFromBool(item.running),
            @intFromBool(item.cleaning),
            @backingInt(item.kind),
        });
    }
    return hasher.final();
}

/// Choose and order subagents below an open session (side_subagents, app_sidebar.odin:380-406).
fn side_subagents(
    app: *App,
    arena: std.mem.Allocator,
    owner: u32,
) std.mem.Allocator.Error![]const SideSubagent {
    const range = app.subagent_rows(owner);
    if (range.count == 0) return &.{};
    const is_cur = app.is_current(owner);
    const n: usize = if (is_cur) app.subagent_count() else range.count;
    const all = try arena.alloc(NestInput, n);
    const tops = try arena.alloc(u32, n);
    var top_count: usize = 0;
    const subs = try arena.alloc(u32, n);
    var sub_count: usize = 0;

    if (is_cur) {
        for (0..n) |i| {
            const idx: u32 = @intCast(i);
            all[i] = .{
                .id = app.subagents.session_id(idx),
                .of = app.subagents.meta[idx].of.get(),
                .spawn_parent = app.subagents.meta[idx].parent_id.get(),
                .running = app.subagents.states[idx].is_live(),
                .cleaning = app.subagents.meta[idx].cleanup != .none,
                .kind = app.subagents.meta[idx].kind,
            };
        }
        // Preserve roster order for legacy tests while supporting nesting edges.
        for (0..n) |i| {
            const idx: u32 = @intCast(i);
            if (!app.subagent_listed(owner, idx)) continue;
            const run = app.subagents.session_id(idx);
            if (app.find_session(run)) |session| {
                if (session == owner or session_pinned(app, session)) continue;
            }
            if (all[i].kind == .subagent) {
                subs[sub_count] = idx;
                sub_count += 1;
            } else {
                tops[top_count] = idx;
                top_count += 1;
            }
        }
        // Sort subagents by session id.
        if (sub_count > 1) {
            for (1..sub_count) |x| {
                const k = subs[x];
                var y = x;
                while (y > 0 and std.mem.order(u8, all[subs[y - 1]].id, all[k].id) == .gt) {
                    subs[y] = subs[y - 1];
                    y -= 1;
                }
                subs[y] = k;
            }
        }
        const viewing: ?u32 = if (app.active_subagent_tab()) |tab|
            app.subagents.index_at(tab)
        else
            null;
        return nest_reviews(
            &app.side.forest_cache,
            app.gpa,
            arena,
            all[0..n],
            tops[0..top_count],
            subs[0..sub_count],
            viewing,
        );
    }

    // Background session subagents.
    var bg_cache: SubagentForestCache = .{};
    defer bg_cache.deinit(arena);
    for (0..n) |offset| {
        const bg_idx = range.start + @as(u32, @intCast(offset));
        all[offset] = .{
            .id = app.side.background.ids[bg_idx].get(),
            .of = app.side.background.meta[bg_idx].of.get(),
            .spawn_parent = app.side.background.meta[bg_idx].parent_id.get(),
            .running = app.side.background.states[bg_idx].is_live(),
        };
        if (app.subagent_listed(owner, bg_idx)) {
            tops[top_count] = @intCast(offset);
            top_count += 1;
        }
    }
    const nested = try nest_reviews(
        &bg_cache,
        arena,
        arena,
        all[0..n],
        tops[0..top_count],
        &.{},
        null,
    );
    // Remap relative offsets back to background indices in app.side.forest_cache.
    app.side.forest_cache.valid = false;
    app.side.forest_cache.rows.clearRetainingCapacity();
    try app.side.forest_cache.rows.ensureTotalCapacity(app.gpa, nested.len);
    for (nested) |entry| {
        app.side.forest_cache.rows.appendAssumeCapacity(.{
            .index = range.start + entry.index,
            .depth = entry.depth,
        });
    }
    return app.side.forest_cache.slice();
}

/// A session the filter keeps: the open one, running ones, and unread ones.
fn kept(app: *const App, index: u32, current: ?u32) bool {
    if (current == index) return true;
    const status = row_status(app, index);
    return status == .running or status == .unread;
}

/// A subagent in the open session's roster belongs under its owner, not in the flat page too.
fn in_live_roster(app: *const App, index: u32, owner: ?u32) bool {
    const root = owner orelse return false;
    return index != root and app.subagents.find(app.session_id(index)) != null;
}

/// Add a numbered session row and its Oracle, /btw and subagent children
/// (add_session, src/gui/app_sidebar.odin:350-367).
fn add_session(
    app: *App,
    arena: std.mem.Allocator,
    index: u32,
    show_project: bool,
    pinned: bool,
    card: bool,
    jump_n: *u32,
) std.mem.Allocator.Error!void {
    const entry = &app.sessions.items[index];
    const assigns_jump = pinned or !session_pinned(app, index);
    if (assigns_jump) jump_n.* += 1;
    const row_jump: u32 = if (assigns_jump) jump_n.* else 0;
    if (!pinned and entry.has_oracle) {
        try app.side.add(app.gpa, .{
            .line = .{ .btw = .{ .owner = index, .oracle = true } },
            .card = card,
        });
    }
    const st = row_status(app, index);
    var reason_buf: [TEXT_BYTES_MAX]u8 = undefined;
    const has_reason = !pinned and row_reason(app, index, st, &reason_buf).len > 0;
    try app.side.add(app.gpa, .{
        .line = .{ .session = .{
            .index = index,
            .show_project = show_project,
            .pinned = pinned,
            .jump_n = row_jump,
            .has_reason = has_reason,
        } },
        .card = card,
    });
    if (!pinned) {
        if (entry.has_btw or app.btw.side_of(app.session_id(index)) != null) {
            try app.side.add(app.gpa, .{
                .line = .{ .btw = .{ .owner = index, .oracle = false } },
                .card = card,
            });
        }
        try add_children(app, arena, index, card);
    }
}
/// The lines of the list into `app.side`: Pinned, then each project with its header, its rows
/// and "Show N more", then No Project for loose folders
/// (side_lines, src/gui/app_sidebar.odin:524-563).
pub fn plan(app: *App) void {
    plan_inner(app) catch |err| {
        std.log.warn("sidebar plan failed: {t}", .{err});
    };
    link_tree(app.side.items[0..app.side.item_count]);
    mark_row_gaps(app.side.items[0..app.side.item_count]);
}

/// A line that draws a row fill when hot or selected.
fn fills(line: Line) bool {
    return switch (line) {
        .project, .loose, .session, .child, .btw => true,
        .pinned_head, .rest, .more, .gap, .divider => false,
    };
}

/// Parts each two adjacent rows with fills by the row gap (rule A11).
fn mark_row_gaps(items: []Item) void {
    for (items, 0..) |*item, at| {
        item.gap_after = at + 1 < items.len and fills(item.line) and fills(items[at + 1].line);
    }
}

/// The tree level of a line: a subagent's clamped depth, 0 for a `/btw` row; null for a line
/// that is no tree row (it ends the tree above it).
fn tree_level(line: Line) ?u3 {
    return switch (line) {
        .child => |child| @intCast(@min(child.depth, SUBAGENT_INDENT_DEPTH_MAX)),
        .btw => |btw| if (btw.oracle) null else 0,
        else => null,
    };
}

/// Fills the tree lines of each session, subagent and `/btw` row in one pass from the end.
fn link_tree(items: []Item) void {
    // Bit k: a later row at level k under the same parent follows the current row.
    var below: u8 = 0;
    var i = items.len;
    while (i > 0) {
        i -= 1;
        const item = &items[i];
        const level = tree_level(item.line) orelse {
            if (item.line == .session) item.line.session.tree_children = below & 1 != 0;
            below = 0;
            continue;
        };
        const bit = @as(u8, 1) << level;
        const lines: TreeLines = .{
            .more = below & bit != 0,
            .children = below & (bit << 1) != 0,
            .rails = @intCast(below & (bit - 1)),
        };
        switch (item.line) {
            .child => |*child| child.tree = lines,
            .btw => |*btw| btw.tree = lines,
            else => unreachable,
        }
        // The rows of this row's subtree end here.
        below = (below & (bit - 1)) | bit;
    }
}

fn plan_inner(app: *App) std.mem.Allocator.Error!void {
    const side = &app.side;
    side.clear_items();
    const current: ?u32 = if (app.current()) |id| app.find_session(id) else null;
    const current_id: []const u8 = if (current) |idx| app.session_id(idx) else "";
    const count = app.session_count();

    _ = side.plan_arena.reset(.{ .retain_with_limit = 64 * 1024 });
    const arena = side.plan_arena.allocator();

    // Build `sidebar_plan.Project` inputs and a temporary overlay `state_file.State` that merges
    // persistent `app.ui_state` with live fixture pins so both fixture rows and persisted UI state
    // flow through `sidebar_plan.plan`.
    var plan_projects: [PROJECTS_MAX]sidebar_plan.Project = undefined;
    var project_indices: [PROJECTS_MAX]std.ArrayList(u32) = @splat(.empty);
    var loose_flags: [PROJECTS_MAX]bool = @splat(false);
    var toggled_buf: [PROJECTS_MAX + 1][]const u8 = undefined;
    var toggled_n: usize = 0;
    var shown_buf: [PROJECTS_MAX + 1]sidebar_plan.Shown = undefined;
    var shown_n: usize = 0;
    var keep: std.ArrayList([]const u8) = .empty;

    for (0..count) |index_usize| {
        const index: u32 = @intCast(index_usize);
        if (in_live_roster(app, index, current)) continue;
        const p = app.sessions.items[index].project;
        if (p < side.project_count) {
            try project_indices[p].append(arena, index);
        }
        if (kept(app, index, current)) try keep.append(arena, app.session_id(index));
    }

    if (!side.path_index_valid) rebuild_path_index(app);
    var key_bufs: [PROJECTS_MAX][NAME_BYTES_MAX + 12]u8 = undefined;
    var proj_keys: [PROJECTS_MAX][]const u8 = undefined;
    for (0..side.project_count) |pi| {
        const p: u8 = @intCast(pi);
        const st = &side.projects[p];
        const raw_key = project_key(app, p);
        proj_keys[p] = if (raw_key.len > 0)
            raw_key
        else
            std.mem.print(&key_bufs[p], ":project:{d}", .{p}) catch ":project";
        loose_flags[p] = st.loose;
        if (st.toggled) {
            toggled_buf[toggled_n] = proj_keys[p];
            toggled_n += 1;
        }
        if (st.shown > 0) {
            shown_buf[shown_n] = .{ .key = proj_keys[p], .rows = st.shown };
            shown_n += 1;
        }
        const idxs = project_indices[p].items;
        const refs = try arena.alloc(sidebar_plan.SessionRef, idxs.len);
        for (idxs, 0..) |s_idx, ri| {
            const st_row = row_status(app, s_idx);
            refs[ri] = .{
                .path = app.session_id(s_idx),
                .created = app.sessions.items[s_idx].active_s * 1000,
                .status = row_status_to_plan(st_row),
                .need_you = session_needs_you(app, s_idx, current, st_row),
            };
        }
        plan_projects[p] = .{
            .cwd = proj_keys[p],
            .dir = proj_keys[p],
            .sessions = refs,
        };
    }
    if (!side.loose_folded) {
        toggled_buf[toggled_n] = sidebar_plan.NO_PROJECT;
        toggled_n += 1;
    }
    if (side.loose_shown > 0) {
        shown_buf[shown_n] = .{ .key = sidebar_plan.NO_PROJECT, .rows = side.loose_shown };
        shown_n += 1;
    }

    var merged: state_file.State = .{};
    // Merge persisted state + live fixture pins into `merged` (allocated from `arena`).
    for (app.ui_state.pinned_sessions.items) |ps| {
        try merged.pinned_sessions.append(arena, ps);
    }
    for (app.ui_state.pinned_projects.items) |pp| {
        try merged.pinned_projects.append(arena, pp);
    }
    for (0..side.project_count) |pi| {
        const p: u8 = @intCast(pi);
        if (!side.projects[p].pinned) continue;
        if (!state_file.is_pinned(merged.pinned_projects.items, proj_keys[p])) {
            try merged.pinned_projects.append(arena, proj_keys[p]);
        }
    }
    for (app.ui_state.hidden_sessions.items) |hs| {
        try merged.hidden_sessions.append(arena, hs);
    }
    for (app.ui_state.hidden_projects.items) |hp| {
        try merged.hidden_projects.append(arena, hp);
    }
    for (app.hidden_projects.items) |hp| {
        if (!state_file.is_pinned(merged.hidden_projects.items, hp)) {
            try merged.hidden_projects.append(arena, hp);
        }
    }
    var fold_it = app.ui_state.folded.iterator();
    while (fold_it.next()) |kv| {
        try merged.folded.put(arena, kv.key_ptr.*, kv.value_ptr.*);
    }
    // The saved order first (an opened folder goes on top), then the groups it does not list.
    for (app.ui_state.projects.items) |key| try merged.projects.append(arena, key);
    for (0..side.project_count) |pi| {
        const p: u8 = @intCast(pi);
        if (state_file.is_pinned(merged.projects.items, proj_keys[p])) continue;
        try merged.projects.append(arena, proj_keys[p]);
    }

    const planned = try sidebar_plan.plan(
        arena,
        &merged,
        plan_projects[0..side.project_count],
        .{
            .current = current_id,
            .launch_dir = proj_keys[0],
            .keep = keep.items,
            .toggled = toggled_buf[0..toggled_n],
            .shown = shown_buf[0..shown_n],
            .loose = loose_flags[0..side.project_count],
            .active_only = side.active_only,
            .sort = side.sort,
            .filter = side.filter,
        },
    );
    var jump_n: u32 = 0;
    const pins_failed = for (side.projects[0..side.project_count]) |*project| {
        if (project.paging.pins.state == .failed) break true;
    } else false;
    const pinned = planned.pins.len > 0 or pins_failed;
    if (pinned) {
        try side.add(app.gpa, .{ .line = .{ .pinned_head = @intCast(planned.pins.len) } });
        if (!side.pinned_collapsed) {
            for (planned.pins) |ref| {
                const s_idx = project_indices[ref.project].items[ref.session];
                try add_session(app, arena, s_idx, true, true, false, &jump_n);
            }
            if (pins_failed) try side.add(app.gpa, .{ .line = .{ .more = .{
                .project = 0,
                .count = 0,
                .next_page = false,
                .pins = true,
            } } });
            if (planned.projects.len > 0) try side.add(app.gpa, .{ .line = .divider });
        }
    }
    var card = pinned;

    for (planned.projects) |prow| {
        const project: u8 = @intCast(prow.project);
        const st = &side.projects[project];
        const idxs = project_indices[project].items;
        var holds_current = false;
        var status: RowStatus = .idle;
        for (idxs) |s_idx| {
            if (current == s_idx) holds_current = true;
            if (side.filter != .all) {
                const st_row = row_status(app, s_idx);
                const ref: sidebar_plan.SessionRef = .{
                    .path = app.session_id(s_idx),
                    .status = row_status_to_plan(st_row),
                    .need_you = session_needs_you(app, s_idx, current, st_row),
                };
                if (!sidebar_plan.matches_filter(side.filter, ref)) continue;
            } else if (side.active_only and !kept(app, s_idx, current)) {
                continue;
            }
            status = hidden_status(app, s_idx, current, status);
        }
        const this = !prow.folded or holds_current;
        if (side.item_count > 0) {
            try side.add(app.gpa, .{ .line = .{ .gap = if (card or this) .folder else .folded } });
        }
        card = this;
        try side.add(app.gpa, .{ .line = .{ .project = .{
            .project = project,
            .folded = prow.folded,
            .sessions = @intCast(idxs.len),
            .status = status,
            .depth = st.depth,
            .pinned = prow.pinned,
        } }, .card = card });
        for (prow.rows) |slot| {
            const s_idx = idxs[slot];
            try add_session(app, arena, s_idx, false, false, card, &jump_n);
        }
        const next = !prow.folded and !side.active_only and side.filter == .all and
            st.paging.cursor() != null;
        if (prow.more > 0 or next or (!prow.folded and st.shown > 0)) {
            try side.add(app.gpa, .{
                .line = .{ .more = .{
                    .project = project,
                    .count = prow.more,
                    .next_page = next,
                    .request = st.paging.request,
                } },
                .card = card,
            });
        }
        if (card) side.items[side.item_count - 1].card_last = true;
    }

    // Separate No Project section for loose folders (`sidebar_plan.Plan.loose`).
    if (planned.loose.count > 0) {
        var loose_holds_current = false;
        var loose_status: RowStatus = .idle;
        for (planned.loose.all) |ref| {
            const s_idx = project_indices[ref.project].items[ref.session];
            if (current == s_idx) loose_holds_current = true;
            loose_status = hidden_status(app, s_idx, current, loose_status);
        }
        if (side.item_count > 0) try side.add(app.gpa, .{ .line = .divider });
        const folded = planned.loose.folded;
        card = !folded or loose_holds_current;
        try side.add(app.gpa, .{
            .line = .{ .loose = .{
                .folded = folded,
                .sessions = planned.loose.count,
                .status = loose_status,
            } },
            .card = card,
        });
        for (planned.loose.rows) |ref| {
            const s_idx = project_indices[ref.project].items[ref.session];
            try add_session(app, arena, s_idx, true, false, card, &jump_n);
        }
        if (planned.loose.more > 0 or (!folded and side.loose_shown > 0)) {
            try side.add(app.gpa, .{
                .line = .{ .more = .{
                    .project = 0,
                    .loose = true,
                    .count = planned.loose.more,
                    .next_page = false,
                } },
                .card = card,
            });
        }
        if (card) side.items[side.item_count - 1].card_last = true;
    }
}

/// Marks `pos` and its enclosing pre-order ancestors in `list` so nested rows never lose
/// their parent line when subagent pagination hides later completed entries.
fn mark_subagent_with_ancestors(
    list: []const SideSubagent,
    keep: []bool,
    pos: usize,
    kept_count: *u32,
) void {
    if (!keep[pos]) {
        keep[pos] = true;
        kept_count.* += 1;
    }
    var need_depth = list[pos].depth;
    var j = pos;
    while (need_depth > 0 and j > 0) {
        j -= 1;
        if (list[j].depth < need_depth) {
            if (!keep[j]) {
                keep[j] = true;
                kept_count.* += 1;
            }
            need_depth = list[j].depth;
        }
    }
}

fn add_children(
    app: *App,
    arena: std.mem.Allocator,
    owner: u32,
    card: bool,
) std.mem.Allocator.Error!void {
    if (is_subagents_collapsed(app, owner)) return;
    const is_cur = app.is_current(owner);
    const list = try side_subagents(app, arena, owner);
    const viewing: ?u32 = if (is_cur)
        if (app.active_subagent_tab()) |tab| app.subagents.index_at(tab) else null
    else
        null;
    const keep = try arena.alloc(bool, list.len);
    @memset(keep, false);
    var kept_count: u32 = 0;
    // Active (live, cleaning, or open-tab) subagents and their ancestors always stay visible.
    for (list, 0..) |entry, pos| {
        const active = if (is_cur)
            app.subagents.states[entry.index].is_live() or
                app.subagents.meta[entry.index].cleanup != .none or
                viewing == entry.index
        else
            app.side.background.states[entry.index].is_live();
        if (!active) continue;
        mark_subagent_with_ancestors(list, keep, pos, &kept_count);
    }
    const active_kept = kept_count;
    const saved_shown = app.side.subagent_shown(app.session_id(owner));
    const limit: u32 = if (saved_shown > 0) saved_shown else SUBAGENT_ROWS;
    for (list, 0..) |_, pos| {
        if (kept_count >= limit) break;
        if (keep[pos]) continue;
        mark_subagent_with_ancestors(list, keep, pos, &kept_count);
    }
    for (list, 0..) |entry, pos| {
        if (!keep[pos]) continue;
        const depth: u8 = if (is_cur)
            subagent_depth(
                app.subagents.meta[entry.index].kind,
                app.subagents.session_id(entry.index),
            ) +| entry.depth
        else if (entry.depth > 0)
            entry.depth
        else blk: {
            const parent_id = app.side.background.meta[entry.index].parent_id.get();
            if (parent_id.len == 0 or std.mem.startsWith(u8, parent_id, "sup:")) break :blk 0;
            break :blk app.side.background.meta[entry.index].depth;
        };
        const has_detail = is_cur and app.subagents.meta[entry.index].has_now_detail();
        try app.side.add(app.gpa, .{
            .line = .{ .child = .{
                .owner = owner,
                .index = entry.index,
                .depth = depth,
                .has_detail = has_detail,
            } },
            .card = card,
        });
    }
    const hidden_loaded: u32 = @as(u32, @intCast(list.len)) - kept_count;
    const counts = app.subagent_counts(owner);
    const total_more = hidden_loaded +| counts.more;
    const can_collapse = saved_shown > 0 and kept_count > @max(active_kept, SUBAGENT_ROWS);
    if (total_more > 0 or can_collapse) {
        try app.side.add(app.gpa, .{
            .line = .{ .rest = .{
                .owner = owner,
                .kind = .more,
                .count = total_more,
                .hidden_loaded = hidden_loaded,
                .shown_rows = kept_count,
                .can_collapse = can_collapse,
            } },
            .card = card,
        });
    }
    if (counts.need_you > 0) {
        try app.side.add(app.gpa, .{
            .line = .{ .rest = .{ .owner = owner, .kind = .need_you, .count = counts.need_you } },
            .card = card,
        });
    }
}

pub const Direction = enum(u8) { up, down };

/// Moves the cursor to the session row above or below it in the drawn order; a cursor on no
/// drawn row goes to the first one.
pub fn step(app: *App, direction: Direction) void {
    plan(app);
    var previous: ?u32 = null;
    var first: ?u32 = null;
    var found = false;
    for (app.side.lines()) |item| {
        const index = switch (item.line) {
            .session => |session| blk: {
                if (!session.pinned and session_pinned(app, session.index)) continue;
                break :blk session.index;
            },
            else => continue,
        };
        if (first == null) first = index;
        if (found) {
            app.selected = index;
            return;
        }
        if (index == app.selected) {
            switch (direction) {
                .up => {
                    if (previous) |above| app.selected = above;
                    return;
                },
                .down => found = true,
            }
        }
        previous = index;
    }
    if (!found) {
        if (first) |index| app.selected = index;
    }
}

/// Choose project card background token from theme (side_card_color, src/gui/app_sidebar.odin:1213).
pub fn side_card_color(ctx: *const Context) ColorToken {
    if (ctx.options.theme.rgba(.pane_border).a != 0) return .surface;
    return if (ctx.options.theme.panel_fill != .surface) ctx.options.theme.panel_fill else .hover;
}

/// Top border drop-line indicator for a dragged project header
/// (drop_line, src/gui/app_sidebar.odin:661).
pub fn drop_line_border(on: bool) titan.metrics.BorderKind {
    return if (on) .thin else .none;
}

/// Update project drag state from current pointer position and release state
/// (side_drag, src/gui/app_sidebar.odin:671-710).
pub fn side_drag(app: *App, ctx: *Context) void {
    const sd = &app.side.drag;
    sd.dropped = false;
    const dragged_proj = sd.project orelse return;
    const scale = if (ctx.metrics.unit == .pixel) ctx.metrics.line / PIXEL_LINE else 1;
    const mouse_y = ctx.pointer_any().y;
    if (!sd.dragging and @abs(mouse_y - sd.drag_y) > DRAG_PX * scale) {
        sd.dragging = true;
    }
    if (sd.dragging) {
        sd.drop_target = null;
        sd.drop_at_end = false;
        var seen = false;
        for (app.side.lines()) |item| {
            switch (item.line) {
                .project => |head| {
                    if (head.depth > 0) continue;
                    var tag_buf: [TAG_BYTES_MAX]u8 = undefined;
                    const tag = std.mem.print(&tag_buf, "project_{d}", .{head.project}) catch continue;
                    const box = if (ctx.find_tag(tag)) |id| ctx.box_of(id) else null;
                    if (box) |r| {
                        seen = true;
                        if (mouse_y < r.y + r.height / 2) {
                            sd.drop_target = head.project;
                            break;
                        }
                    } else if (seen) {
                        sd.drop_target = head.project;
                        break;
                    }
                },
                .loose => {
                    sd.drop_at_end = true;
                    break;
                },
                else => continue,
            }
        }
    }
    if (ctx.pointer_down) return;
    if (sd.dragging) {
        const from_key = project_key(app, dragged_proj);
        const before_key = if (sd.drop_target) |target| project_key(app, target) else "";
        if (from_key.len > 0) {
            if (state_file.move_project(app.gpa, &app.ui_state, from_key, before_key) catch false) {
                ctx.refresh(@src());
            }
        }
        sd.dropped = true;
    }
    sd.project = null;
    sd.dragging = false;
    sd.drop_target = null;
    sd.drop_at_end = false;
}

/// The room the frame gives the sidebar.
pub const Frame = struct {
    width: f32,
    height: f32,
    focused: bool,
};

const WAITING_PROMPT_BYTES_MAX: usize = 160;
const ASK_PARSE_BYTES_MAX: usize = 16 * 1024;

/// Extract the first question from an `ymir.ask_user {...}` dialog title into `buf`.
fn ask_first_question(title: []const u8, buf: *[WAITING_PROMPT_BYTES_MAX]u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, title, ask_file.TITLE)) return null;
    var arena_mem: [ASK_PARSE_BYTES_MAX]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&arena_mem);
    const questions = ask_file.parse(fba.allocator(), title) catch return null;
    const list = questions orelse return null;
    if (list.len == 0) return null;
    const q = std.mem.trim(u8, list[0].question, " \t\r\n");
    if (q.len == 0) return null;
    const clipped = sidebar_card.clip_grapheme_safe(q, buf.len);
    @memcpy(buf[0..clipped.len], clipped);
    return buf[0..clipped.len];
}

fn contains_icase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn is_mcp_auth_prompt(text: []const u8) bool {
    if (text.len == 0) return false;
    const mentions_mcp = contains_icase(text, "mcp");
    if (!mentions_mcp) return false;
    return contains_icase(text, "auth") or contains_icase(text, "oauth") or
        contains_icase(text, "sign in") or contains_icase(text, "login") or
        contains_icase(text, "token");
}

fn current_session_index(app: *const App) ?u32 {
    const count = app.session_count();
    for (0..count) |i| {
        const idx: u32 = @intCast(i);
        if (app.is_current(idx)) return idx;
    }
    return null;
}

/// Derive all live "Waiting on you" items strictly from current live state
/// (no stale notification table — items vanish automatically once resolved).
pub fn derive_waiting_items(app: *const App, out: *WaitingList) void {
    out.clear();
    const cur_idx = current_session_index(app);
    var cur_has_request = false;
    const count = app.session_count();
    var title_buf: [TEXT_BYTES_MAX]u8 = undefined;

    for (0..count) |i| {
        const idx: u32 = @intCast(i);
        const entry = &app.sessions.items[idx];
        if (entry.waiting_len > 0) {
            const prompt = std.mem.trim(u8, entry.waiting_prompt(), " \t\r\n");
            if (prompt.len > 0) {
                const kind: WaitingKind = if (is_mcp_auth_prompt(prompt))
                    .mcp_auth
                else if (entry.waiting_is_ask)
                    .ask_user
                else
                    .approval;
                out.append(kind, idx, null, row_title(app, idx, &title_buf), prompt);
                if (cur_idx != null and cur_idx.? == idx) cur_has_request = true;
                continue;
            }
        }
        if (entry.failed) {
            const raw_fail = std.mem.trim(u8, entry.fail_msg(), " \t\r\n");
            const detail = if (raw_fail.len > 0) raw_fail else "Session failed";
            out.append(.failed, idx, null, row_title(app, idx, &title_buf), detail);
        }
    }

    // Also inspect the active session's live timeline in case callers derive before a draw pass.
    if (!cur_has_request) {
        const row_total = app.timeline.row_count();
        for (0..row_total) |r| {
            const row = app.timeline.row(@intCast(r));
            if (row.kind != .request or row.detail != .request) continue;
            if (row.detail.request.answer != .open) continue;
            const raw_title = std.mem.trim(u8, row.title, " \t\r\n");
            var q_buf: [WAITING_PROMPT_BYTES_MAX]u8 = undefined;
            const session_title = if (cur_idx) |ci|
                row_title(app, ci, &title_buf)
            else
                "Current session";
            if (ask_first_question(raw_title, &q_buf)) |question| {
                out.append(.ask_user, cur_idx, null, session_title, question);
            } else {
                const text = if (raw_title.len > 0)
                    raw_title
                else
                    std.mem.trim(u8, row.body, " \t\r\n");
                const kind: WaitingKind = if (is_mcp_auth_prompt(text)) .mcp_auth else .approval;
                out.append(kind, cur_idx, null, session_title, text);
            }
            break;
        }
    }

    // Live scheduled/waiting continuation banner on the active session.
    if (app.continuation.active()) {
        const label = app.continuation.label();
        const prompt = app.continuation.prompt();
        const cont_title = if (label.len > 0) label else "Continuation";
        const cont_detail = if (prompt.len > 0)
            prompt
        else if (app.continuation.waiting)
            "Waiting for agent to become idle"
        else
            "Continuation pending";
        out.append(.wait_continue, cur_idx, null, cont_title, cont_detail);
    }

    // Live subagents blocked on user approval or answer.
    const sub_count = app.subagent_count();
    var derived_buf: [subagent_activity.DISPLAY_TITLE_BUF_MAX]u8 = undefined;
    for (0..sub_count) |k| {
        const idx: u32 = @intCast(k);
        if (!app.subagents.states[idx].is_live()) continue;
        const meta = &app.subagents.meta[idx];
        if (meta.activity != .approval and meta.reason != .needs_answer) continue;
        const kind: WaitingKind = if (meta.reason == .needs_answer) .ask_user else .approval;
        const sub_title = app.subagent_display_title(idx, &derived_buf);
        const detail = if (kind == .ask_user) "Needs an answer" else "Approval requested";
        out.append(kind, cur_idx, idx, sub_title, detail);
    }
}

/// Route a click on a "Waiting on you" item directly to its owning session or subagent.
pub fn jump_to_waiting_item(app: *App, item: WaitingItem) void {
    app.side.waiting_expanded = false;
    if (item.subagent_index) |sub_idx| {
        if (item.session_index) |owner| {
            app.selected = owner;
            if (app.is_current(owner)) {
                app.open_subagent(sub_idx);
            } else {
                app.intent = .{ .open = owner };
            }
            app.focus = .composer;
            return;
        }
    }
    if (item.session_index) |idx| {
        if (idx < app.session_count()) {
            app.selected = idx;
            app.side.pending = null;
            if (app.is_current(idx)) {
                if (app.active_subagent_tab() != null) app.activate_subagent_tab(null);
                if (app.btw_active()) app.ask(.btw_leave);
            } else {
                app.intent = .{ .open = idx };
            }
            app.focus = .composer;
            return;
        }
    }
    if (app.active_subagent_tab() != null) app.activate_subagent_tab(null);
    if (app.btw_active()) app.ask(.btw_leave);
    app.focus = .composer;
}

/// Extract linked issue/PR associations for a session row from its title and subagents.
fn collect_session_associations(app: *const App, index: u32, title: []const u8) AssociationList {
    var list: AssociationList = .{};
    const default_state: AssociationState = switch (row_status(app, index)) {
        .running => .running,
        .failed => .failed,
        .idle, .unread, .waiting => .open,
    };
    list.extract_from_text(title, title, default_state);
    const current = app.is_current(index);
    if (current) {
        const sub_count = app.subagent_count();
        for (0..sub_count) |k| {
            const sub_idx: u32 = @intCast(k);
            const st: AssociationState = switch (app.subagents.states[sub_idx]) {
                .queued, .running, .sleeping => .running,
                .done => .done,
                .failed, .died, .cancelled => .failed,
            };
            var buf: [subagent_activity.DISPLAY_TITLE_BUF_MAX]u8 = undefined;
            const sub_title = app.subagent_display_title(sub_idx, &buf);
            list.extract_from_text(sub_title, sub_title, st);
            list.extract_from_text(app.subagents.meta[sub_idx].task.get(), sub_title, st);
        }
    } else {
        const range = app.side.background.range(app.session_id(index));
        const end = @min(range.start + range.count, app.side.background.count);
        for (range.start..end) |k| {
            const sub_idx: u32 = @intCast(k);
            const st: AssociationState = switch (app.side.background.states[sub_idx]) {
                .queued, .running, .sleeping => .running,
                .done => .done,
                .failed, .died, .cancelled => .failed,
            };
            var buf: [subagent_activity.DISPLAY_TITLE_BUF_MAX]u8 = undefined;
            const sub_title = app.background_subagent_display_title(sub_idx, &buf);
            list.extract_from_text(sub_title, sub_title, st);
            list.extract_from_text(app.side.background.meta[sub_idx].task.get(), sub_title, st);
        }
    }
    return list;
}

/// Suppress the redundant sidebar pill when the sole waiting item is already the open
/// approval/ask card on the active session's Main view.
fn waiting_needs_sidebar_pill(app: *const App, list: *const WaitingList) bool {
    if (list.count() == 0) return false;
    if (list.count() == 1 and app.card.request_len > 0 and app.active_subagent_tab() == null) {
        const only = list.slice()[0];
        if (only.subagent_index == null and (only.kind == .approval or only.kind == .ask_user)) {
            if (only.session_index) |idx| {
                if (app.is_active_session(idx)) return false;
            }
        }
    }
    return true;
}

/// Draw the compact "Waiting on you (N)" pill and optional expandable list of actionable items.
/// Returns the vertical height consumed (0 when hidden).
fn draw_waiting_section(
    app: *App,
    ctx: *Context,
    sizes: Sizes,
    width: f32,
    list: *const WaitingList,
) Error!f32 {
    if (!waiting_needs_sidebar_pill(app, list)) {
        app.side.waiting_expanded = false;
        return 0;
    }
    const pixels = ctx.metrics.unit == .pixel;
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const pill_h: f32 = if (pixels) ctx.metrics.control_height(.default) else 1;
    const gap_h: f32 = if (pixels) @floatFromInt(ctx.metrics.space(.md)) else 0;
    const pad_y: f32 = if (pixels) @floatFromInt(ctx.metrics.space(.toolbar_pad)) else 0;
    const pill_id = try ctx.make_id(@src(), .none);
    const pill_hit = try titan.element.interact(ctx, @src(), pill_id, .{ .tab = null });
    if (pill_hit.clicked) {
        app.side.waiting_expanded = !app.side.waiting_expanded;
        ctx.refresh(@src());
    }
    var head_buf: [48]u8 = undefined;
    const head_text = list.format_header(&head_buf);
    const chevron = kit.Chevron.icon_of(app.side.waiting_expanded);

    var sec_tree = elements.open(ctx);
    var section_el = div().at(@src()).flex_col().w(.{ .fixed = width }).h(.fit);
    if (pixels) {
        section_el = section_el.tag("needs_attention_strip").px(.md).py(.toolbar_pad)
            .gap(.sm).rounded(.card).bg(.surface).fill_override(tokens.badge_warn_bg)
            .border(.thin).border_color(.warning).border_override(tokens.badge_warn_border);
    }
    const section = try sec_tree.begin_and_close(ctx, section_el);
    var tree = elements.open(ctx);
    defer tree.close();
    if (pixels) {
        try tree.lower(ctx, div().with_id(pill_id).hit(pill_hit).tag("waiting_on_you")
            .semantic(.button).accessible_label("Needs attention").flex_row().w(.grow)
            .h(.{ .fixed = pill_h }).px(.sm).gap(.sm).items_center().rounded(.round)
            .bg(if (pill_hit.hovered) .hover else .none)
            .child(kit.SideRow.icon(.triangle_alert, sizes.icon_tile, .warning))
            .child(elements.text(head_text).text_role(.small).text_color(.warning)
                .whitespace_nowrap())
            .child(div().flex_1())
            .child(kit.SideRow.icon(chevron, sizes.icon_tile, .warning)));
    } else {
        try tree.lower(ctx, kit.SideRow.header(pill_id, pill_hit, .{
            .height = pill_h,
            .hot = pill_hit.hovered,
        }).tag("waiting_on_you")
            .child(kit.SideRow.icon(.triangle_alert, sizes.icon_tile, .warning))
            .child(kit.SideRow.label(head_text, .small, .strong))
            .child(kit.SideRow.icon(chevron, sizes.icon_tile, .faint)));
    }
    const border_y: f32 = if (pixels) @floatFromInt(ctx.metrics.border(.thin) * 2) else 0;
    var consumed = pill_h + 2 * pad_y + border_y;

    if (app.side.waiting_expanded) {
        const row_gap = ctx.metrics.gap(.menu_row_gap);
        const rows = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .flex_col().w(.grow).h(.fit).gap(.menu_row_gap));
        const shown_max: usize = @min(list.slice().len, 6);
        var tag_buf: [32]u8 = undefined;
        var text_buf: [TEXT_BYTES_MAX]u8 = undefined;
        for (list.slice()[0..shown_max], 0..) |item, idx| {
            const row_tag = std.mem.print(&tag_buf, "waiting_item_{d}", .{idx}) catch
                "waiting_item";
            const summary = if (item.title().len > 0 and item.detail().len > 0)
                std.mem.print(&text_buf, "{s} · {s} — {s}", .{
                    item.kind.label(),
                    item.title(),
                    item.detail(),
                }) catch item.kind.label()
            else if (item.title().len > 0)
                std.mem.print(&text_buf, "{s} · {s}", .{
                    item.kind.label(),
                    item.title(),
                }) catch item.kind.label()
            else
                item.kind.label();
            if (pixels) {
                const item_h = ctx.metrics.control_height(.medium);
                const item_id = try ctx.make_id(@src(), .{ .number = idx });
                const item_hit = try titan.element.interact(ctx, @src(), item_id, .{ .tab = null });
                const item_fill = if (item_hit.hovered) tokens.hover else tokens.surface_2;
                try tree.lower(ctx, div().with_id(item_id).hit(item_hit).tag(row_tag)
                    .semantic(.button).accessible_label(summary).flex_row().w(.grow)
                    .h(.{ .fixed = item_h }).px(.toolbar_pad).gap(.sm).items_center()
                    .rounded(.round).bg(.surface).fill_override(item_fill).overflow_x_hidden()
                    .child(kit.SideRow.icon(item.kind.icon(), sizes.icon_tile, item.kind.color()))
                    .child(div().w(.grow).overflow_x_hidden()
                    .child(elements.text(summary).text_role(.small).text_color(.strong)
                    .whitespace_nowrap())));
                if (item_hit.fired()) {
                    jump_to_waiting_item(app, item);
                    ctx.refresh(@src());
                }
                consumed += item_h + (if (idx > 0) row_gap else 0);
            } else {
                const row = try kit.ListRow.begin(ctx, @src(), .{
                    .key = .{ .number = idx },
                    .tag = row_tag,
                    .lead = .{ .icon = .{ .icon = item.kind.icon(), .color = item.kind.color() } },
                    .title = summary,
                    .tab_stop = false,
                });
                if (try kit.ListRow.end(ctx, row)) {
                    jump_to_waiting_item(app, item);
                    ctx.refresh(@src());
                }
                consumed += ctx.metrics.control_height(.medium) + (if (idx > 0) row_gap else 0);
            }
        }
        rows.end(ctx);
        if (pixels) consumed += @floatFromInt(ctx.metrics.space(.sm));
    }
    section.end(ctx);
    if (gap_h > 0) {
        try tree.lower(ctx, kit.Gap.h(gap_h));
        consumed += gap_h;
    }
    return consumed;
}

/// Sync the active session's waiting dialog prompt and failure reason from its live timeline
/// onto `App.sessions` so both the active row and background rows keep accurate attention lines
/// (src/gui/app_sidebar.odin:163-177).
pub fn sync_active_session_attention(app: *App) void {
    const row_total = app.timeline.row_count();
    if (app.btw_active()) {
        const cur = app.current() orelse return;
        var waiting = false;
        var failed = app.agent_exited;
        var last_agent: ?u32 = null;
        for (0..row_total) |r| {
            const row = app.timeline.row(@intCast(r));
            switch (row.kind) {
                .request => if (row.detail == .request and row.detail.request.answer == .open) {
                    waiting = true;
                },
                .agent_message => last_agent = @intCast(r),
                else => {},
            }
        }
        if (last_agent) |agent_idx| {
            failed = failed or app.timeline.row(agent_idx).state == .failed;
        }
        app.btw.set_attention(cur, waiting, failed);
        return;
    }
    const count = app.session_count();
    var current_index: ?u32 = null;
    for (0..count) |i| {
        const idx: u32 = @intCast(i);
        if (app.is_active_session(idx)) {
            current_index = idx;
            break;
        }
    }
    const idx = current_index orelse return;
    if (row_total == 0) return;

    const entry = &app.sessions.items[idx];
    var saw_request = false;
    var open_req: ?u32 = null;
    var last_agent: ?u32 = null;
    for (0..row_total) |r| {
        const row = app.timeline.row(@intCast(r));
        switch (row.kind) {
            .request => {
                saw_request = true;
                if (open_req == null and row.detail == .request and
                    row.detail.request.answer == .open)
                {
                    open_req = @intCast(r);
                }
            },
            .agent_message => last_agent = @intCast(r),
            else => {},
        }
    }

    if (open_req) |req_idx| {
        const row = app.timeline.row(req_idx);
        const raw_title = std.mem.trim(u8, row.title, " \t\r\n");
        var q_buf: [WAITING_PROMPT_BYTES_MAX]u8 = undefined;
        if (ask_first_question(raw_title, &q_buf)) |question| {
            entry.set_waiting_prompt(question, true);
        } else {
            const text = if (raw_title.len > 0)
                raw_title
            else
                std.mem.trim(u8, row.body, " \t\r\n");
            entry.set_waiting_prompt(text, false);
        }
    } else if (saw_request) {
        entry.set_waiting_prompt("", false);
    }

    if (last_agent) |agent_idx| {
        const row = app.timeline.row(agent_idx);
        if (row.state == .failed) {
            entry.failed = true;
            entry.set_fail_msg(row.extra);
        } else {
            entry.failed = false;
            entry.set_fail_msg("");
        }
    }
}

pub fn draw(app: *App, ctx: *Context, frame: Frame) Error!void {
    const sizes: Sizes = .of(&ctx.metrics, app.spacing);
    const cells = ctx.metrics.unit == .cell;
    app.side.alt_held = ctx.mods.alt;
    sync_active_session_attention(app);
    var waiting_list: WaitingList = .{};
    derive_waiting_items(app, &waiting_list);
    plan(app);
    side_drag(app, ctx);
    app.side.hover_card.active = false;
    app.side.assoc_popover.chip_hovered = false;
    // Exact symmetric 6px left == 6px right inset in pixel mode for all body children.
    const padding: titan.metrics.Space = if (cells) .none else .toolbar_pad;
    const pad: f32 = @floatFromInt(ctx.metrics.space(padding));
    // A side card in cells has its line at its right.
    const border: f32 = if (cells) @floatFromInt(ctx.metrics.border(.thin)) else 0;
    const width: titan.element.Sizing = if (cells) .grow else .{ .fixed = frame.width };
    var col_tree = elements.open(ctx);
    var col_el = div().at(@src()).tag("sidebar").flex_col().w(width).h(.grow);
    if (!cells) {
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        col_el = col_el.bg(.surface).fill_override(tokens.sidebar_bg);
    }
    const column = try col_tree.begin_and_close(ctx, col_el);
    const top_inset: f32 = if (!cells and ctx.title_inset > 0)
        @round(ctx.metrics.line * 1.4)
    else
        0;
    if (top_inset > 0) {
        var drag_tree = elements.open(ctx);
        const drag_id = try drag_tree.lower_id(ctx, div().at(@src()).w(.grow)
            .h(.{ .fixed = top_inset }));
        drag_tree.close();
        ctx.window_drag(drag_id);
    }
    const hdr_h: f32 = if (cells)
        sizes.search
    else
        @import("../shell/frame_layout.zig").Sizes.of(&ctx.metrics).title;
    if (!cells) {
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        var hdr_tree = elements.open(ctx);
        const hdr = try hdr_tree.begin_and_close(ctx, div().at(@src()).tag("side_hdr")
            .flex_row().w(.grow).h(.{ .fixed = hdr_h }).px(.picker_lead).items_center()
            .border(.thin).border_color(.border_variant).border_override(tokens.border_soft)
            .overlay_border()
            .border_sides(.{ .bottom = true, .top = false, .left = false, .right = false }));
        const inner_w = frame.width - @as(f32, @floatFromInt(ctx.metrics.space(.picker_lead) * 2));
        try draw_search(app, ctx, sizes, inner_w);
        hdr.end(ctx);
    } else {
        try draw_search(app, ctx, sizes, frame.width);
    }
    const body = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
        .flex_col().w(.grow).h(.grow).px(padding));
    const search_gap: f32 = if (cells) 0 else @floatFromInt(ctx.metrics.space(.sm));
    if (search_gap > 0) try kit.Gap.put_h(ctx, @src(), search_gap);
    const controls_height =
        try draw_view_controls(app, ctx, frame.width - 2 * pad - border);
    const waiting_height = try draw_waiting_section(
        app,
        ctx,
        sizes,
        frame.width - 2 * pad - border,
        &waiting_list,
    );
    const list_height = frame.height - top_inset - hdr_h - search_gap -
        controls_height - waiting_height - sizes.foot;
    if (list_height > 0) {
        try draw_list(app, ctx, sizes, .{
            .width = frame.width - 2 * pad - border,
            .height = list_height,
            .focused = frame.focused,
        });
    }
    try titan.spacer(ctx, @src(), .none);
    body.end(ctx);
    try draw_foot(app, ctx, frame.width - border);
    column.end(ctx);
}

/// Draw the deferred hovered Subagent or Oracle card above all columns
/// (sidebar_post, subagent_card, src/gui/app_sidebar.odin:1242-1260).
pub fn sidebar_post(app: *App, ctx: *Context) Error!void {
    sync_status_more_usage(app, ctx);
    try draw_target_menu(app, ctx);
    try draw_ctx_menu(app, ctx);
    if (app.side.ctx_menu.open or app.cleanup.open or app.quit_dialog.open or
        app.end_session.open or app.held_mail.open or app.drafts_dialog.open or
        app.layout_dialog.open or app.side.drag.dragging)
    {
        app.side.update.popover_open = false;
        app.side.update.overlay_id = .none;
        app.side.assoc_popover.close();
        return;
    }
    if (try draw_update_popover_post(app, ctx)) {
        app.side.assoc_popover.close();
        return;
    }
    if (try draw_assoc_popover_post(app, ctx)) return;
    if (!app.side.hover_card.active or ctx.pointer_down) return;
    const hc = app.side.hover_card;
    switch (hc.kind) {
        .subagent => try draw_subagent_card(app, ctx, hc.row, hc.owner, hc.subagent_index),
        .oracle => try draw_oracle_card(app, ctx, hc.row, hc.owner),
        .need_you => try draw_need_you_card(app, ctx, hc.row, hc.owner),
        .associations => {},
    }
}

fn draw_update_popover_post(app: *App, ctx: *Context) Error!bool {
    const upd = &app.side.update;
    if (!upd.visible() or ctx.metrics.unit != .pixel or !app.panels.drawn(.left)) {
        upd.popover_open = false;
        upd.overlay_id = .none;
        return false;
    }
    const anchor = ctx.find_tag("side_update_btn") orelse {
        upd.popover_open = false;
        upd.overlay_id = .none;
        return false;
    };
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const pop_w = @min(
        ctx.metrics.px(360, 44),
        @max(ctx.metrics.px(220, 28), ctx.metrics.size.width - ctx.metrics.px(24, 2)),
    );
    const pop_h = ctx.metrics.px(224, 10);
    const res = try titan.Popover.new()
        .tag("side_update_popover")
        .side(.above)
        .align_to(.start)
        .width(pop_w)
        .height(pop_h)
        .begin(ctx, @src(), anchor, &upd.popover_open);
    if (res.card == null) {
        upd.overlay_id = .none;
        return false;
    }
    defer res.end(ctx);
    upd.overlay_id = res.card.?;

    var tree = elements.open(ctx);
    defer tree.close();
    var body = try tree.begin(ctx, div().at(@src()).flex_col().size_full().p(.lg).gap(.md));
    defer body.end(ctx);
    var title_buf: [64]u8 = undefined;
    const title_text: []const u8 = switch (upd.status) {
        .ready => "Update downloaded — ready to restart",
        .downloading => std.mem.print(
            &title_buf,
            "Downloading update ({d}%)…",
            .{upd.progress_pct},
        ) catch "Downloading update…",
        .applied => "Ymir is up to date",
        .available, .none => "Update ready to download",
    };

    var hdr = try tree.begin(ctx, div().at(@src()).flex_row().w(.grow).items_start().gap(.md));
    var title_col = try hdr.begin(ctx, div().at(@src()).flex_col().w(.grow).gap(.xs));
    try title_col.lower(ctx, elements.text(title_text).text_role(.bold).text_color(.strong)
        .whitespace_nowrap());
    var ver_buf: [80]u8 = undefined;
    const ver_text: []const u8 = if (upd.version().len > 0 and upd.age().len > 0)
        std.mem.print(&ver_buf, "{s} · {s}", .{ upd.version(), upd.age() }) catch upd.version()
    else if (upd.version().len > 0)
        upd.version()
    else
        "New release available";
    try title_col.lower(ctx, elements.text(ver_text).text_role(.mono).text_color(.muted)
        .whitespace_nowrap());
    title_col.end(ctx);
    if (try kit.IconButton.button(ctx, @src(), .close, .{
        .tag = "side_update_close",
        .tooltip_text = "Close update notes",
        .accessible_label = "Close update notes",
    })) {
        upd.popover_open = false;
        ctx.refresh(@src());
    }
    hdr.end(ctx);

    if (upd.status == .downloading) {
        const pct_f: f32 = @as(f32, @floatFromInt(@min(upd.progress_pct, 100))) / 100.0;
        const track_w = @max(1, pop_w - ctx.metrics.px(24, 2));
        const track_h = ctx.metrics.px(4, 1);
        try tree.lower(ctx, div().tag("side_update_progress").w(.{ .fixed = track_w })
            .h(.{ .fixed = track_h }).rounded(.pill).bg(.surface)
            .fill_override(tokens.surface_2)
            .child(div().w(.{ .fixed = track_w * pct_f }).h(.grow).rounded(.pill).bg(.accent)
            .fill_override(tokens.accent)));
    }

    const notes_text = if (upd.notes().len > 0)
        upd.notes()
    else
        "Workbench v2 sidebar Calm Rail, shell header, and Home Hub polish.\n" ++
            "Improved performance, keyboard navigation, and layout alignment.";
    var lines_it = std.mem.splitScalar(u8, notes_text, '\n');
    var note_idx: usize = 0;
    while (lines_it.next()) |raw_line| {
        const line_str = std.mem.trim(u8, raw_line, " \t\r");
        if (line_str.len == 0) continue;
        if (note_idx >= 4) break;
        note_idx += 1;
        var item_row = try tree.begin(ctx, div().at(@src()).key(note_idx).flex_row().w(.grow)
            .items_start().gap(.sm));
        try item_row.lower(ctx, elements.text("•").key(note_idx * 2).text_role(.small)
            .text_color(.muted));
        try item_row.lower(ctx, elements.text(line_str).key(note_idx * 2 + 1).text_role(.small)
            .text_color(.text));
        item_row.end(ctx);
    }

    try tree.lower(ctx, kit.Rule.h(kit.Rule.hairline(ctx)).bg(.border_variant));

    var foot = try tree.begin(ctx, div().at(@src()).flex_row().w(.grow).items_center().gap(.sm));
    if (try titan.Button.draw(ctx, @src(), "See changelog", .{
        .tag = "side_update_changelog",
        .variant = .subtle,
        .size = .compact,
        .role = .small,
    })) {
        upd.changelog_requested = true;
        ctx.refresh(@src());
    }
    try foot.lower(ctx, div().flex_1());
    if (try titan.Button.draw(ctx, @src(), "Dismiss", .{
        .tag = "side_update_dismiss",
        .variant = .subtle,
        .size = .compact,
        .role = .small,
    })) {
        upd.dismiss();
        ctx.refresh(@src());
    }
    if (upd.status == .available or upd.status == .ready) {
        if (try titan.Button.draw(ctx, @src(), "Install & restart", .{
            .tag = "side_update_install",
            .variant = .primary,
            .size = .compact,
            .role = .small,
        })) {
            upd.install_requested = true;
            upd.popover_open = false;
            ctx.refresh(@src());
        }
    } else if (upd.status == .applied) {
        try foot.lower(ctx, elements.text("Up to date").text_role(.small).text_color(.success)
            .whitespace_nowrap());
    }
    foot.end(ctx);
    return true;
}

fn draw_assoc_popover_post(app: *App, ctx: *Context) Error!bool {
    const pop = &app.side.assoc_popover;
    if (!pop.open or !pop.list.has_popover()) {
        pop.close();
        return false;
    }
    const chip_box = ctx.box_of(pop.chip_id) orelse pop.anchor;
    const overlay_box = if (pop.overlay_id != .none) ctx.box_of(pop.overlay_id) else null;

    for (ctx.frame_events()) |event| {
        switch (event.data) {
            .key => |key| {
                if (key.code == .escape) {
                    pop.close();
                    ctx.refresh(@src());
                    return false;
                }
            },
            .mouse => |mouse| {
                if (mouse.action != .press) continue;
                const in_chip = chip_box.contains(mouse.position);
                const in_overlay = if (overlay_box) |ob| ob.contains(mouse.position) else false;
                if (!in_chip and !in_overlay) {
                    pop.close();
                    ctx.refresh(@src());
                    return false;
                }
            },
            else => {},
        }
    }

    if (!pop.pinned and !pop.chip_hovered) {
        const ptr = ctx.pointer_any();
        const in_chip = chip_box.contains(ptr);
        const in_overlay = if (overlay_box) |ob| ob.contains(ptr) else false;
        const in_bridge = if (overlay_box) |ob| blk: {
            const min_x = @min(chip_box.x, ob.x);
            const max_x = @max(chip_box.x + chip_box.width, ob.x + ob.width);
            const min_y = @min(chip_box.y, ob.y);
            const max_y = @max(chip_box.y + chip_box.height, ob.y + ob.height);
            break :blk ptr.x >= min_x and ptr.x <= max_x and ptr.y >= min_y and ptr.y <= max_y;
        } else false;
        if (!in_chip and !in_overlay and !in_bridge) {
            pop.close();
            return false;
        }
    }

    const res = try sidebar_card.draw_associations_popover(
        ctx,
        chip_box,
        &pop.list,
        app.spacing.pixels(&ctx.metrics, .run),
    );
    pop.overlay_id = res.overlay_id;
    if (res.clicked) |idx| {
        if (idx < pop.list.count()) {
            app.side.last_activated_assoc = pop.list.items[idx];
            if (pop.subagent_index) |sub_idx| {
                app.selected = pop.owner;
                if (app.is_current(pop.owner)) {
                    app.open_subagent(sub_idx);
                } else {
                    app.intent = .{ .open = pop.owner };
                }
            } else if (pop.owner < app.session_count()) {
                app.selected = pop.owner;
                if (!app.is_current(pop.owner)) {
                    app.intent = .{ .open = pop.owner };
                } else if (app.btw_active()) {
                    app.ask(.btw_leave);
                }
            }
            app.focus = .composer;
        }
        pop.close();
        ctx.refresh(@src());
    }
    return true;
}

fn draw_need_you_card(app: *const App, ctx: *Context, row: Rect, owner: u32) Error!void {
    if (owner >= app.sessions.items.len) return;
    var waiting_buf: [CleanupDialog.RUNS_MAX]CleanupDialog.SubagentInput = undefined;
    const waiting = cleanup_waiting_owner(app, owner, &waiting_buf);
    const total = @max(app.subagent_counts(owner).need_you, @as(u32, @intCast(waiting.len)));
    if (total == 0) return;
    var items: [CleanupDialog.RUNS_MAX]sidebar_card.NeedYouItem = undefined;
    for (waiting, 0..) |w, idx| {
        items[idx] = .{ .title = w.label, .why = w.result };
    }
    const unit = ctx.metrics.line / 20;
    try sidebar_card.draw_need_you(ctx, row, items[0..waiting.len], total, 8 * unit, 10 * unit);
}

/// Build and draw a hover card for a valid subagent (subagent_card, src/gui/app_sidebar.odin:1257).
fn draw_subagent_card(app: *App, ctx: *Context, row: Rect, owner: u32, i: u32) Error!void {
    const current = app.is_current(owner);
    if (current and i >= app.subagent_count()) return;
    if (!current and i >= app.side.background.count) return;
    const run = if (current) app.subagents.session_id(i) else app.side.background.ids[i].get();
    var derived_buf: [subagent_activity.DISPLAY_TITLE_BUF_MAX]u8 = undefined;
    const title = if (current)
        app.subagent_display_title(i, &derived_buf)
    else
        app.background_subagent_display_title(i, &derived_buf);
    const state = if (current) app.subagents.states[i] else app.side.background.states[i];
    var now_buffers: subagent_activity.NowBuffers = .{};
    var subagent: sidebar_card.Subagent = .{
        .title = title,
        .id = run,
        .state = state,
        .now_s = now_seconds(app),
    };
    if (current) {
        const identity = &app.subagents.identities[i];
        if (identity.name_len) |len| subagent.name = identity.name[0..len];
        subagent.display = identity.display_len > 0 or
            (subagent.name.len > 0 and !std.mem.eql(u8, title, subagent.name));
        subagent.description = app.subagents.description(i);
        subagent.task = app.subagents.meta[i].task.get();
        var snap = app.subagents.snapshot(i);
        snap.dependent_wait = app.subagent_dependent_wait(owner, i);
        subagent.snapshot = snap;
        subagent.result = app.subagents.meta[i].result.get();
        subagent.progress = app.subagents.meta[i].plan_summary.get();
        subagent.now = subagent_activity.subagent_now(
            app.subagents.meta[i].now_facts(subagent.snapshot.?, app.wall_ms),
            &now_buffers,
        );
        if (app.subagents.meta[i].ended_ms > 0) {
            subagent.ended_s = @divTrunc(app.subagents.meta[i].ended_ms, 1000);
        }
    } else {
        const bg = &app.side.background.meta[i];
        subagent.task = bg.task.get();
        subagent.name = bg.name.get();
        subagent.display = subagent.name.len > 0 and !std.mem.eql(u8, title, subagent.name);
        subagent.snapshot = .{
            .state = state,
            .role = bg.role,
            .specialty = bg.specialty,
            .agent = bg.agent.get(),
            .model = bg.model.get(),
            .thinking = bg.thinking.get(),
            .needs_you = bg.needs_you,
            .paused = bg.paused,
            .dependent_wait = app.subagent_dependent_wait(owner, i),
        };
        if (bg.ended_ms > 0) subagent.ended_s = @divTrunc(bg.ended_ms, 1000);
    }
    var buffers: sidebar_card.Buffers = .{};
    try sidebar_card.draw(
        ctx,
        row,
        sidebar_card.subagent_view(subagent, &buffers),
        app.spacing.pixels(&ctx.metrics, .run),
        app.spacing.pixels(&ctx.metrics, .reply),
    );
}

fn draw_oracle_card(app: *App, ctx: *Context, row: Rect, owner: u32) Error!void {
    if (owner >= app.session_count()) return;
    const entry = &app.sessions.items[owner];
    var buffers: sidebar_card.Buffers = .{};
    const st = if (entry.oracle_status != .idle) entry.oracle_status else row_status(app, owner);
    const view = sidebar_card.oracle_view(.{
        .session_name = app.session_title(owner),
        .session_id = app.session_id(owner),
        .display_title = entry.oracle_title(),
        .description = entry.oracle_desc(),
        .status = st,
        .failed = entry.failed,
        .fail_msg = entry.fail_msg(),
        .now_s = app.side.now_s,
    }, &buffers);
    try sidebar_card.draw(
        ctx,
        row,
        view,
        app.spacing.pixels(&ctx.metrics, .run),
        app.spacing.pixels(&ctx.metrics, .reply),
    );
}

/// The Search field, then the eye, open a folder and a new session. In the window the row has
/// the list's edges: the search icon starts where a project's folder does, and the last
/// button's icon ends where a project's chevron does (draw_search, search_build).
fn draw_search(app: *App, ctx: *Context, sizes: Sizes, width: f32) Error!void {
    const pixels = ctx.metrics.unit == .pixel;
    const button_count = 3;
    const row_gap: f32 = @floatFromInt(ctx.metrics.space(.sm));
    const field_pad: f32 = @floatFromInt(ctx.metrics.space(.md));
    const field_left: f32 = @floatFromInt(ctx.metrics.space(.md));
    // Reserve the field's two insets, its icon and its gap before the caption. The buttons
    // keep their targets even when the surrounding card clips the end of the toolbar.
    const field_min = field_left + sizes.icon_tile + 2 * field_pad;
    const row_min = field_min + button_count * (sizes.action_button + row_gap);
    const row_width: titan.element.Sizing =
        if (pixels) .{ .fixed = @max(width, row_min) } else .grow;
    const row = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
        .tag("side_search_row").flex_row().w(row_width).h(.{ .fixed = sizes.search })
        .gap(.sm).items_center());
    const key = view_key.hash(.{ .search = .{
        .width = width,
        .active_only = app.side.active_only or app.side.filter != .all,
    } });
    if (try titan.view.begin(ctx, @src(), key)) {
        defer titan.view.end(ctx);
        try search_build(app, ctx, sizes, width, row_min, pixels);
    }
    row.end(ctx);
}

fn view_controls_visible(side: *const Side) bool {
    return side.view_controls_open or side.active_only or
        side.sort != .updated or side.filter != .all;
}

fn filter_chip_label(filter: SidebarFilter) []const u8 {
    return switch (filter) {
        .all => "All",
        .running => "Run",
        .waiting => "Wait",
        .unread => "Unread",
    };
}

fn filter_chip_tag(filter: SidebarFilter) []const u8 {
    return switch (filter) {
        .all => "side_filter_all",
        .running => "side_filter_running",
        .waiting => "side_filter_waiting",
        .unread => "side_filter_unread",
    };
}

fn sort_chip_tag(sort: SidebarSort) []const u8 {
    return switch (sort) {
        .attention => "side_sort_attention",
        .updated => "side_sort_updated",
        .manual => "side_sort_manual",
    };
}

fn row_status_to_plan(status: RowStatus) sidebar_plan.SessionStatus {
    return switch (status) {
        .idle => .idle,
        .unread => .unread,
        .running => .running,
        .waiting => .waiting,
        .failed => .failed,
    };
}

fn session_needs_you(app: *const App, index: u32, current: ?u32, status: RowStatus) bool {
    if (status == .waiting) return true;
    const entry = &app.sessions.items[index];
    if (entry.waiting_len > 0 or entry.oracle_status == .waiting) return true;
    if (current != null and current.? == index) {
        const sub_count = app.subagent_count();
        for (0..sub_count) |k| {
            const sub_idx: u32 = @intCast(k);
            if (!app.subagents.states[sub_idx].is_live()) continue;
            const meta = &app.subagents.meta[sub_idx];
            if (meta.activity == .approval or meta.reason == .needs_answer) return true;
        }
        return false;
    }
    const owner_id = app.session_id(index);
    if (app.side.background.need_you_of(owner_id).len > 0) return true;
    const range = app.side.background.range(owner_id);
    const end = @min(range.start + range.count, app.side.background.count);
    for (range.start..end) |k| {
        if (!app.side.background.states[k].is_live()) continue;
        if (app.side.background.meta[k].needs_you) return true;
    }
    return false;
}

fn session_has_live_subagent(app: *const App, index: u32, is_current: bool) bool {
    if (is_current) {
        const sub_count = app.subagent_count();
        for (0..sub_count) |k| {
            if (app.subagents.states[k].is_live()) return true;
        }
        return false;
    }
    const owner_id = app.session_id(index);
    const range = app.side.background.range(owner_id);
    const end = @min(range.start + range.count, app.side.background.count);
    for (range.start..end) |k| {
        if (app.side.background.states[k].is_live()) return true;
    }
    return false;
}

/// Compact 1-click Sort-By and Status Filter chip strip below the search row.
/// Returns vertical height consumed (0 when hidden at default state).
fn draw_view_controls(app: *App, ctx: *Context, width: f32) Error!f32 {
    if (!view_controls_visible(&app.side)) return 0;
    const pixels = ctx.metrics.unit == .pixel;
    const row_h = ctx.metrics.control_height(.default);
    const gap_h: f32 = if (pixels) @floatFromInt(ctx.metrics.space(.sm)) else 0;
    const row_w: titan.element.Sizing = if (pixels) .{ .fixed = width } else .grow;
    var tree = elements.open(ctx);
    defer tree.close();

    // Row 1: Status Filter chips (All / Run / Wait / Unread).
    var filter_row = try tree.begin(ctx, div().at(@src()).tag("side_filter_row")
        .flex_row().w(row_w).h(.{ .fixed = row_h }).items_center()
        .pl(if (pixels) .sm else .none).pr(if (pixels) .row_gap else .none).gap(.sm));
    inline for (comptime std.enums.values(SidebarFilter)) |choice| {
        const active = app.side.filter == choice and !(choice == .all and app.side.active_only);
        if (try kit.Button.draw(ctx, @src(), filter_chip_label(choice), .{
            .key = .{ .number = @backingInt(choice) },
            .tag = filter_chip_tag(choice),
            .size = .compact,
            .role = .small,
            .on = active,
            .tab = false,
        })) {
            const next_filter: SidebarFilter = if (choice != .all and app.side.filter == choice)
                .all
            else
                choice;
            app.side.filter = next_filter;
            app.ui_state.settings.side_filter = next_filter;
            app.side.active_only = false;
            app.ui_state.settings.side_active_only = false;
            app.side.view_controls_open = true;
            app.side.first = 0;
            app.side.first_px = 0;
            ctx.refresh(@src());
        }
    }
    filter_row.end(ctx);

    if (gap_h > 0) try kit.Gap.put_h(ctx, @src(), gap_h);

    // Row 2: Sort-By chips (Updated / Attention / Manual) + compact dismiss trigger.
    var sort_row = try tree.begin(ctx, div().at(@src()).tag("side_sort_row")
        .flex_row().w(row_w).h(.{ .fixed = row_h }).items_center()
        .pl(if (pixels) .sm else .none).pr(if (pixels) .row_gap else .none).gap(.sm));
    inline for ([_]SidebarSort{ .updated, .attention, .manual }) |choice| {
        if (try kit.Button.draw(ctx, @src(), state_file.sidebar_sort_label(choice), .{
            .key = .{ .number = @backingInt(choice) },
            .tag = sort_chip_tag(choice),
            .size = .compact,
            .role = .small,
            .on = app.side.sort == choice,
            .tab = false,
        })) {
            app.side.sort = choice;
            app.ui_state.settings.side_sort = choice;
            app.side.first = 0;
            app.side.first_px = 0;
            ctx.refresh(@src());
        }
    }
    try sort_row.lower(ctx, div().at(@src()).w(.grow));
    if (try kit.IconButton.button(ctx, @src(), .close, .{
        .tag = "side_view_controls_close",
        .size = .compact,
        .tooltip_text = "Reset sort and filter",
        .tab = false,
    })) {
        app.side.view_controls_open = false;
        if (app.side.active_only) {
            app.side.active_only = false;
            app.ui_state.settings.side_active_only = false;
        }
        if (app.side.filter != .all) {
            app.side.filter = .all;
            app.ui_state.settings.side_filter = .all;
        }
        if (app.side.sort != .updated) {
            app.side.sort = .updated;
            app.ui_state.settings.side_sort = .updated;
        }
        app.side.first = 0;
        app.side.first_px = 0;
        ctx.refresh(@src());
    }
    sort_row.end(ctx);

    if (gap_h > 0) try kit.Gap.put_h(ctx, @src(), gap_h);
    return row_h * 2 + gap_h * 2;
}

/// Build the sidebar header controls (search_build, src/gui/app_sidebar.odin:1083-1111).
fn search_build(
    app: *App,
    ctx: *Context,
    sizes: Sizes,
    width: f32,
    row_min: f32,
    pixels: bool,
) Error!void {
    const id = try ctx.make_id(@src(), .none);
    const hit = try titan.element.interact(ctx, @src(), id, .{ .tab = null });
    if (hit.fired()) {
        app.open_quick_switcher(ctx);
    }
    const fill: ColorToken = if (hit.hovered)
        .hover
    else if (pixels) .code else .none;
    const color: ColorToken = if (hit.hovered) .strong else .muted;
    var buffer: [TEXT_BYTES_MAX]u8 = undefined;
    const caption = if (pixels)
        fit_text(ctx, .ui, "Search", @max(0, width - row_min), &buffer)
    else
        "Search";
    var tree = elements.open(ctx);
    defer tree.close();
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    var field = div().with_id(id).tag("side_search").semantic(.button).flex_row().w(.grow)
        .h(.{ .fixed = sizes.search }).gap(if (pixels) .toolbar_pad else .md)
        .bg(fill).rounded(if (pixels) .card else .round).items_center()
        .child(kit.IconTile.new(.oct_search, sizes.icon_tile).text_color(color));
    if (pixels) {
        field = field.pl(.md).pr(.sm)
            .fill_override(if (hit.hovered) tokens.hover else tokens.canvas)
            .border(.thin).border_color(.border_variant).overlay_border()
            .border_override(if (hit.hovered) tokens.border else tokens.border_soft);
    }
    if (caption.len > 0) {
        if (!pixels) {
            const gap: f32 = @floatFromInt(ctx.metrics.space(.md));
            const cap_w: f32 = @floatFromInt(caption.len);
            field = field.min_w(sizes.icon_tile + gap + cap_w);
        }
        field = field.child(elements.text(caption).text_color(color).whitespace_nowrap());
    }
    const kbd_label = if (@import("builtin").os.tag == .macos) "⌘K" else "Ctrl+K";
    const kbd_room = ctx.text_size(.small, kbd_label).width +
        @as(f32, @floatFromInt(ctx.metrics.space(.md) * 2));
    const caption_w = if (caption.len > 0) ctx.text_size(.ui, caption).width else 0;
    const show_kbd = pixels and width > row_min + caption_w + kbd_room;
    if (show_kbd) {
        const kbd_id = try ctx.make_id(@src(), .none);
        const kbd_hit = try titan.element.interact(ctx, @src(), kbd_id, .{ .tab = null });
        if (kbd_hit.fired()) app.open_command_palette(ctx);
        field = field.overflow_x_hidden().child(div().w(.grow)).child(
            div().with_id(kbd_id).hit(kbd_hit).tag("side_kbd").semantic(.button)
                .h(.{ .fixed = ctx.metrics.px(18, 1) }).px(.sm)
                .justify_center().items_center().rounded(.field)
                .bg(.surface).fill_override(if (kbd_hit.hovered) tokens.hover else tokens.surface_2)
                .border(.thin).border_color(.border_variant).overlay_border()
                .border_override(if (kbd_hit.hovered) tokens.border_focus else tokens.border_soft)
                .child(elements.text(kbd_label).text_role(.small)
                .text_color(if (kbd_hit.hovered) .strong else .faint_text)
                .whitespace_nowrap()),
        );
    }
    try tree.lower(ctx, field);
    const filter_active = app.side.active_only or app.side.filter != .all;
    const eye: Icon = if (filter_active) .eye_off else .eye;
    const eye_tip = if (filter_active)
        "Show all threads (right-click: sort & filter)"
    else
        "Filter active & unread only (right-click: sort & filter)";
    const eye_look: kit.IconButton.Options = .{
        .shape = .action,
        .side = sizes.action_button,
        .tag = "side_active_only",
        .tooltip_text = eye_tip,
        .on = filter_active,
    };
    const eye_id = try ctx.make_id(@src(), .none);
    const eye_hit = try kit.IconButton.draw(ctx, eye_id, eye, eye_look);
    if (kit.SideRow.right_press(ctx, eye_hit) != null) {
        app.side.view_controls_open = !app.side.view_controls_open;
        ctx.refresh(@src());
    }
    if (eye_hit.fired()) {
        if (app.side.filter != .all) {
            app.side.filter = .all;
            app.ui_state.settings.side_filter = .all;
            app.side.active_only = false;
            app.ui_state.settings.side_active_only = false;
        } else {
            app.side.active_only = !app.side.active_only;
            app.ui_state.settings.side_active_only = app.side.active_only;
        }
        app.side.first = 0;
        app.side.first_px = 0;
        ctx.refresh(@src());
    }
    const open_look: kit.IconButton.Options = .{
        .shape = .action,
        .side = sizes.action_button,
        .tag = "side_open_folder",
        .tooltip_text = "Open project in Hub",
    };
    if (try kit.IconButton.button(ctx, @src(), .folder_plus, open_look)) {
        if (pixels) app.folder_picker_requested = true;
    }
    const new_look: kit.IconButton.Options = .{
        .shape = .action,
        .side = sizes.action_button,
        .tag = "side_new_session",
        .tooltip_text = "New session (⌘N)",
    };
    if (try kit.IconButton.button(ctx, @src(), .square_pen, new_look)) {
        if (pixels) {
            app.open_home_hub(ctx);
        } else {
            app.intent = .create;
            app.focus = .composer;
        }
    }
}

/// Bridges the status More Usage popover's fetch requests and "Open full Usage" button to
/// the standalone Usage screen.
fn sync_status_more_usage(app: *App, ctx: *Context) void {
    const more = &app.status.more;
    if (more.usage_open and more.usage_scope == .session) {
        const cur = app.current() orelse "";
        const hash = std.hash.Wyhash.hash(0, cur);
        if (more.usage_session_hash != hash) {
            const had_hash = more.usage_session_hash != 0;
            more.usage_session_hash = hash;
            if (had_hash and more.usage_fetch == .ready) {
                more.usage_fetch = .requested;
                ctx.refresh(@src());
            }
        }
    }
    app.usage_page.popover_requested = (more.usage_fetch == .requested);
    if (more.take_open_usage_settings()) |scope| {
        const wire_scope: ymir_client.wire.UsageScope = switch (scope) {
            .session => .session,
            .project => .project,
        };
        app.open_usage_screen(ctx, wire_scope);
    }
}

const FootCx = elements.Cx(App);

/// The footer of the sidebar: the settings gear at the bottom left and Usage on the right.
/// Cached via `.cached("side_foot", gen)` with quantized width so unchanged streaming frames
/// replay its commands without rebuilding the footer buttons.
fn draw_foot(app: *App, ctx: *Context, width: f32) Error!void {
    app.side.foot_width = width;
    try elements.mount(ctx, App, app, render_foot_root);
}

fn render_foot_root(app: *App, window: *elements.Window, _: *FootCx) Element {
    const ctx = window.context();
    const sizes: Sizes = .of(&ctx.metrics, app.spacing);
    const width_q: u32 = @intFromFloat(@max(0, @round(app.side.foot_width)));
    var hasher: std.hash.Wyhash = .init(0);
    std.hash.autoHash(&hasher, width_q);
    std.hash.autoHash(&hasher, @as(u32, @bitCast(sizes.foot)));
    std.hash.autoHash(&hasher, @as(u32, @bitCast(sizes.action_button)));
    std.hash.autoHash(&hasher, @backingInt(ctx.metrics.unit));
    std.hash.autoHash(&hasher, app.settings_window.shown);
    std.hash.autoHash(&hasher, app.workflows.open);
    std.hash.autoHash(&hasher, app.profiler.open);
    std.hash.autoHash(&hasher, app.usage_page.shown);
    std.hash.autoHash(&hasher, app.side.update.visible());
    std.hash.autoHash(&hasher, @backingInt(app.side.update.status));
    std.hash.autoHash(&hasher, app.side.update.popover_open);
    var root = elements.view(App, app, render_foot_body)
        .tag("side_foot")
        .flex_row()
        .w(.grow)
        .h(.{ .fixed = sizes.foot })
        .items_center();
    if (ctx.metrics.unit == .pixel) {
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        root = root.px(.md).border(.thin).border_color(.border_variant)
            .border_override(tokens.border_soft).overlay_border()
            .border_sides(.{ .top = true, .bottom = false, .left = false, .right = false });
    }
    return root.cached("side_foot", hasher.final());
}

fn render_foot_body(app: *App, window: *elements.Window, cx: *FootCx) Element {
    const ctx = window.context();
    const sizes: Sizes = .of(&ctx.metrics, app.spacing);
    const button = sizes.action_button;
    var row = div().flex_row().size_full().items_center().gap(.xs);
    _ = row.child(
        kit.IconButton.action("side_settings", .oct_gear, button)
            .tag("side_settings")
            .selected(app.settings_window.shown)
            .tooltip("Settings (⌘,)")
            .on_click(cx.listener(on_foot_settings)),
    );
    if (ctx.metrics.unit == .pixel) {
        _ = row.child(
            kit.IconButton.action("side_workflows", .layers_2, button)
                .tag("side_workflows")
                .selected(app.workflows.open)
                .tooltip("Workflows (.zon Builder & Catalog)")
                .accessible_label("Workflows")
                .on_click(cx.listener(on_foot_workflows)),
        );
        _ = row.child(
            kit.IconButton.action("side_profiler", .timer, button)
                .tag("side_profiler")
                .selected(app.profiler.open)
                .tooltip("Session DB Profiler")
                .accessible_label("Profiler")
                .on_click(cx.listener(on_foot_profiler)),
        );
        _ = row.child(
            kit.IconButton.action("side_usage", .chart_no_axes_column, button)
                .tag("side_usage")
                .selected(app.usage_page.shown)
                .tooltip("Usage & Spend")
                .accessible_label("Usage")
                .on_click(cx.listener(on_foot_usage)),
        );
        _ = row.child(div().flex_1());
        if (app.side.update.visible()) {
            const tokens = titan.themes.tokens_of(&ctx.options.theme);
            const upd_side = ctx.metrics.px(28, 1);
            const dot_side = ctx.metrics.px(6, 1);
            const dot_col = switch (app.side.update.status) {
                .ready => tokens.success,
                .applied => tokens.faint,
                else => tokens.accent,
            };
            var upd_btn = div().id("side_update_btn").tag("side_update_btn").semantic(.button)
                .accessible_label("Update available").flex_row()
                .w(.{ .fixed = upd_side }).h(.{ .fixed = upd_side })
                .justify_center().items_center().rounded(.pill)
                .bg(.raised)
                .fill_override(if (app.side.update.popover_open)
                    tokens.selection
                else
                    tokens.raised)
                .border(.thin).border_color(.border)
                .border_override(if (app.side.update.popover_open)
                    tokens.border_focus
                else
                    tokens.border)
                .child(kit.Icon.new(.download).icon_size(.small).text_color(.strong))
                .on_click(cx.listener(on_foot_update));
            if (app.side.update.status != .applied) {
                _ = upd_btn.child(div().tag("side_update_dot")
                    .w(.{ .fixed = dot_side }).h(.{ .fixed = dot_side })
                    .rounded(.pill).bg(.accent).fill_override(dot_col));
            }
            _ = row.child(upd_btn);
        }
    }
    return row;
}

fn on_foot_settings(app: *App, cx: *FootCx) void {
    app.toggle_settings_window(cx.window.context());
}

fn on_foot_workflows(app: *App, cx: *FootCx) void {
    app.open_workflows(cx.window.context());
}

fn on_foot_profiler(app: *App, cx: *FootCx) void {
    app.open_profiler(cx.window.context());
}

fn on_foot_usage(app: *App, cx: *FootCx) void {
    app.open_usage_screen(cx.window.context(), .global);
}

fn on_foot_update(app: *App, cx: *FootCx) void {
    const ctx = cx.window.context();
    app.side.update.button_id = ctx.find_tag("side_update_btn") orelse .none;
    app.side.update.popover_open = !app.side.update.popover_open;
    ctx.refresh(@src());
}
/// The height of a line of the list.
fn line_height(sizes: Sizes, item: Item) f32 {
    const height = switch (item.line) {
        .pinned_head, .project, .loose => sizes.folder,
        .session => |s| sizes.row + (if (s.has_reason) sizes.reason else 0),
        .child => |c| sizes.subagent + (if (c.has_detail) sizes.reason else 0),
        .btw => sizes.row,
        .rest, .more => sizes.more,
        .divider => sizes.divider,
        .gap => |gap| switch (gap) {
            .folder => sizes.folder_gap,
            .folded => sizes.folded_gap,
        },
    };
    const head = item.line == .project or item.line == .loose;
    const gapped = if (item.gap_after) height + sizes.row_gap else height;
    return if (item.card_last and !head) gapped + sizes.card_pad else gapped;
}

/// The lines of the list for a scroll by pixels.
const SideRows = struct {
    items: []const Item,
    sizes: Sizes,

    fn height_of(context: *const anyopaque, _: *const Context, row: u32) f32 {
        const rows: *const SideRows = @ptrCast(@alignCast(context));
        return line_height(rows.sizes, rows.items[row]);
    }
};

/// The part of a line inside the list, in the line's coordinates. A line that is whole has no
/// bottom limit, so that a scroll does not change its cached drawing.
const RowClip = extern struct {
    top: f32,
    bottom: f32,

    fn of(y: f32, height: f32, list_height: f32) RowClip {
        const below = list_height - y;
        return .{ .top = @max(0, -y), .bottom = if (below >= height) CLIP_NONE else below };
    }

    const CLIP_NONE = std.math.floatMax(f32);
};

/// The identity of a line; `none` for a line that names no session and no group.
fn anchor_key(app: *const App, item: Item) Anchors.Key {
    return switch (item.line) {
        .session => |session| .of(.session, app.session_id(session.index)),
        .project => |head| .of(.project, app.side.projects[head.project].cwd.get()),
        .loose => .of(.loose, ""),
        else => .none,
    };
}

/// Lines came, went or moved since the last frame: scroll so that the lines in view stay where
/// they were. The top of the list stays the top, and a place that the app set since is kept.
fn keep_place(app: *App, sizes: Sizes, pixels: bool) void {
    const side = &app.side;
    const anchors = &side.anchors;
    const items = side.lines();
    if (anchors.count == 0 or (anchors.first == 0 and anchors.first_px == 0)) return;
    if (side.first != anchors.first or side.first_px != anchors.first_px) return;
    for (anchors.keys[0..anchors.count], anchors.rows[0..anchors.count]) |key, row| {
        if (row >= items.len or anchor_key(app, items[row]) != key) break;
    } else return;
    var found: [Anchors.COUNT_MAX]?Anchors.Found = @splat(null);
    var last: Anchors.Key = .none;
    var last_slot: ?usize = null;
    for (items, 0..) |item, row| {
        const key = anchor_key(app, item);
        if (key == .none) continue;
        if (last_slot) |slot| found[slot].?.after = key;
        last_slot = anchors.slot_of(key);
        if (last_slot) |slot| found[slot] = .{ .row = @intCast(row), .before = last };
        last = key;
    }
    const slot = anchors.kept(&found) orelse return;
    var row = found[slot].?.row;
    var above = anchors.tops[slot];
    while (above > 0 and row > 0) {
        row -= 1;
        above -= line_height(sizes, items[row]);
    }
    if (!pixels and above < 0) row += 1;
    side.first = row;
    side.first_px = if (pixels) @max(0, -above) else 0;
}

/// The first line in view and its pixels above the list: the wheel over the list moves it (by
/// pixels in a window, by lines in a terminal), and the cursor's row stays in view until the
/// wheel moves the list.
fn scroll_first(
    app: *App,
    ctx: *Context,
    sizes: Sizes,
    id: titan.Id,
    height: f32,
) titan.scroll.Top {
    const side = &app.side;
    const items = side.lines();
    const pixels = ctx.metrics.unit == .pixel;
    const selected: Anchors.Key = if (app.selected < app.sessions.items.len)
        .of(.session, app.session_id(app.selected))
    else
        .none;
    if (side.revealed != .none and side.revealed != selected) side.wheeled = false;
    side.revealed = selected;
    keep_place(app, sizes, pixels);
    var lines: i64 = 0;
    var delta: f32 = 0;
    if (ctx.target_of(id)) |target| {
        for (ctx.frame_events()) |*event| {
            const wheel = switch (event.data) {
                .wheel => |wheel| wheel,
                else => continue,
            };
            if (ctx.match(event, target, @src()) != .yes) continue;
            ctx.handle(event, @src());
            const down, _ = titan.scroll.wheel_axes(wheel);
            if (down == 0 or !std.math.isFinite(down)) continue;
            if (pixels) {
                const limit = titan.scroll.WHEEL_ROWS_MAX;
                delta += std.math.clamp(down, -limit, limit) * ctx.metrics.line;
            } else {
                lines += titan.scroll.wheel_rows(&side.wheel_remainder, down);
            }
            side.wheeled = true;
        }
    }
    // The end of the list: the lines from it on fill the list. In pixels the last line ends at
    // the bottom of the list, so the first line can be cut.
    var last: u32 = @intCast(items.len);
    var below: f32 = 0;
    while (last > 0) {
        const added = below + line_height(sizes, items[last - 1]);
        if (added > height) break;
        below = added;
        last -= 1;
    }
    var end: titan.scroll.Top = .{ .row = last };
    if (pixels and last > 0 and last < items.len and height > below) {
        end = .{ .row = last - 1, .px = line_height(sizes, items[last - 1]) - (height - below) };
    }
    const rows: SideRows = .{ .items = items, .sizes = sizes };
    const heights: titan.scroll.RowHeights = .{
        .context = &rows,
        .height_of = SideRows.height_of,
    };
    const from: titan.scroll.Top = if (side.first > end.row)
        end
    else
        .{
            .row = @intCast(std.math.clamp(@as(i64, side.first) + lines, 0, end.row)),
            .px = if (pixels) side.first_px else 0,
        };
    const top = heights.moved(ctx, from, delta, end);
    if (side.wheeled) return top;
    for (items, 0..) |item, at| {
        const index = switch (item.line) {
            .session => |session| session.index,
            else => continue,
        };
        if (index != app.selected) continue;
        if (at <= top.row) return heights.moved(ctx, .{ .row = @intCast(at) }, 0, end);
        var above: f32 = -top.px;
        for (items[top.row .. at + 1]) |each| above += line_height(sizes, each);
        if (above <= height) return top;
        var row = top.row;
        above += top.px;
        while (above > height and row < at) {
            above -= line_height(sizes, items[row]);
            row += 1;
        }
        return heights.moved(ctx, .{ .row = row }, 0, end);
    }
    return top;
}

fn draw_list(app: *App, ctx: *Context, sizes: Sizes, frame: Frame) Error!void {
    const id = try ctx.make_id(@src(), .none);
    const top = scroll_first(app, ctx, sizes, id, frame.height);
    const first = top.row;
    app.side.first = first;
    app.side.first_px = top.px;
    const pixels = ctx.metrics.unit == .pixel;
    const items = app.side.lines();
    // A card that starts above the list or ends below it has its round corners out of view.
    const card_lead: f32 = if (pixels and app.side.wheeled and first > 0 and first < items.len and
        items[first].card and items[first - 1].card and !items[first - 1].card_last)
        sizes.row
    else
        0;
    var y: f32 = -titan.scroll.snap_pixel(top.px, ctx.metrics.density);
    const list = try elements.open(ctx).begin_and_close(ctx, div().with_id(id).tag("sessions")
        .flex_col().w(.grow).h(.{ .fixed = frame.height }).overflow_hidden()
        .child_offset(0, y - card_lead));
    const anchors = &app.side.anchors;
    anchors.* = .{ .first = first, .first_px = top.px };
    var card: ?elements.Tree = null;
    for (items[first..], first..) |item, at| {
        if (y >= frame.height) break;
        const key = if (anchors.count < Anchors.COUNT_MAX) anchor_key(app, item) else .none;
        if (key != .none) {
            if (anchors.count == 0) {
                var before = at;
                while (before > 0 and anchors.before == .none) {
                    before -= 1;
                    anchors.before = anchor_key(app, items[before]);
                }
            }
            anchors.add(key, @intCast(at), y);
        }
        const height = line_height(sizes, item);
        const clip: RowClip = .of(y, height, frame.height);
        y += height;
        if (item.card and card == null) {
            const has_pane_border = ctx.options.theme.rgba(.pane_border).a != 0;
            card = try elements.open(ctx).begin_and_close(ctx, div().key(at).flex_col()
                .w(.{ .percent = 1 })
                .bg(if (pixels and !has_pane_border) .none else side_card_color(ctx))
                .rounded(if (pixels) .card else .round));
            if (at == first and card_lead > 0) try kit.Gap.put_h(ctx, @src(), card_lead);
        }
        try draw_line(app, ctx, sizes, item, frame, at, clip);
        if (card != null and item.card_last) {
            if (item.line != .project and item.line != .loose) {
                try kit.Gap.put_h(ctx, @src(), sizes.card_pad);
            }
            card.?.end(ctx);
            card = null;
        }
    }
    if (card) |open_card| {
        if (pixels) try kit.Gap.put_h(ctx, @src(), sizes.row);
        open_card.end(ctx);
    }
    list.end(ctx);
}

/// Dispatch each sidebar line to its renderer (side_item, src/gui/app_sidebar.odin:1220).
fn draw_line(
    app: *App,
    ctx: *Context,
    sizes: Sizes,
    item: Item,
    frame: Frame,
    at: usize,
    clip: RowClip,
) Error!void {
    // The row gap under a row with a fill; a tree row's lines run on through it.
    const gap = if (item.gap_after) sizes.row_gap else 0;
    switch (item.line) {
        .pinned_head => |count| try draw_pinned_head(app, ctx, sizes, count),
        .project => |head| try draw_project(app, ctx, sizes, head, item.card),
        .loose => |head| try draw_loose(app, ctx, sizes, head, item.card),
        .session => |session| try draw_session(
            app,
            ctx,
            sizes,
            session,
            item.card,
            frame,
            clip,
            gap,
        ),
        .child => |child| try draw_child(
            app,
            ctx,
            sizes,
            frame.width,
            child,
            item.card,
            clip,
            gap,
        ),
        .btw => |btw| try draw_btw(app, ctx, sizes, btw, item.card, clip, gap),
        .rest => |rest| try draw_rest(app, ctx, sizes, rest, item.card, at, frame),
        .more => |more| try draw_more(app, ctx, sizes, more, item.card, at),
        .gap => {
            var tree = elements.open(ctx);
            defer tree.close();
            const id = try ctx.make_id(@src(), .{ .number = at });
            try tree.lower(ctx, kit.Gap.h(line_height(sizes, item)).with_id(id));
        },
        .divider => {
            var line: PlainLine = .{ .sizes = sizes, .line = .divider, .at = at };
            try elements.mount(ctx, PlainLine, &line, PlainLine.render);
        },
    }
    // A subagent row holds its gap in its own box, with the tree lines.
    if (gap > 0 and item.line != .child) {
        var tree = elements.open(ctx);
        defer tree.close();
        const id = try ctx.make_id(@src(), .{ .number = at });
        try tree.lower(ctx, kit.Gap.h(gap).with_id(id));
    }
}

/// A line of the list with no state of its own: the Pinned header, a divider, an owner's
/// subagent count row, or a project's Show more and Show less links. `at` is the line's index:
/// it names the line's id.
const PlainLine = struct {
    sizes: Sizes,
    line: union(enum) {
        pinned: u32,
        divider,
        rest: struct { rest: SubagentRest, card: bool },
        more: struct { more: More, card: bool, less: bool },
    },
    at: usize,
    picked: enum { none, more, less, need_you } = .none,
    name: [TAG_BYTES_MAX]u8 = undefined,
    tag: [TAG_BYTES_MAX]u8 = undefined,
    less_tag: [TAG_BYTES_MAX]u8 = undefined,

    const Cx = elements.Cx(PlainLine);

    fn render(plain: *PlainLine, _: *elements.Window, cx: *Cx) Element {
        const s = plain.sizes;
        const name = std.mem.print(&plain.name, "side_line_{d}", .{plain.at}) catch unreachable;
        const row = div().id(name).flex_row().w(.{ .percent = 1 }).items_center();
        switch (plain.line) {
            .pinned => |count| {
                var head = row.tag("pinned").h(.{ .fixed = s.folder }).gap(.md)
                    .child(kit.Gap.w(s.row_left))
                    .child(
                        titan.components.Icon.new(.oct_pin).icon_size(.normal).text_color(.faint),
                    )
                    .child(elements.text("Pinned").text_role(.small).text_color(.muted)
                    .whitespace_nowrap());
                if (count > 0) {
                    head = head.child(
                        elements.fmt_text("{d}", .{count}).text_role(.small)
                            .text_color(.faint_text).whitespace_nowrap(),
                    );
                }
                return head;
            },
            .divider => return row.tag("side_divider").h(.{ .fixed = s.divider })
                .child(div().w(.{ .percent = 1 }).h(.{ .fixed = 1 }).bg(.border_variant)),
            .rest => |line| {
                const owner = line.rest.owner;
                const count = line.rest.count;
                const tag = switch (line.rest.kind) {
                    .more => std.mem.print(&plain.tag, "subagent_more_{d}", .{owner}),
                    .need_you => std.mem.print(&plain.tag, "subagent_need_you_{d}", .{owner}),
                } catch unreachable;
                if (line.rest.kind == .need_you) {
                    const text = elements.fmt_text("{d} need you", .{count});
                    const link = kit.TextLink.new(text).tag(tag)
                        .on_click(cx.listener(pick_need_you));
                    return row.h(.{ .fixed = s.more })
                        .child(kit.Gap.w(s.more_left + if (line.card) s.card_indent else 0))
                        .child(link);
                }
                var links = row.h(.{ .fixed = s.more }).gap(.xs)
                    .child(kit.Gap.w(s.more_left + if (line.card) s.card_indent else 0));
                if (count > 0) {
                    const label = if (line.rest.hidden_loaded == 0)
                        elements.fmt_text(
                            "+{d} more (limit {d})",
                            .{ count, subagents.SUBAGENTS_MAX },
                        )
                    else
                        elements.fmt_text("+{d} more", .{count});
                    links = links.child(kit.TextLink.new(label).tag(tag)
                        .on_click(cx.listener(pick_more)));
                }
                if (!line.rest.can_collapse) return links;
                const less_tag = std.mem.print(
                    &plain.less_tag,
                    "subagent_less_{d}",
                    .{owner},
                ) catch unreachable;
                const less = kit.TextLink.new(elements.text("Show less")).tag(less_tag);
                return links.child(less.on_click(cx.listener(pick_less)));
            },
            .more => |line| {
                const more = cx.listener(pick_more);
                var links = row.h(.{ .fixed = s.more }).gap(.xs)
                    .child(kit.Gap.w(s.more_left + if (line.card) s.card_indent else 0));
                if (line.more.pins) {
                    const text = elements.text("Could not load all pinned sessions. Try again");
                    return links.child(kit.TextLink.new(text).tag("retry_pins").on_click(more));
                }
                if (line.more.count > 0) {
                    const text = elements.fmt_text("Show {d} more", .{line.more.count});
                    links = links.child(kit.TextLink.new(text).tag("show_more").on_click(more));
                } else if (line.more.next_page) {
                    const text = elements.text(switch (line.more.request) {
                        .idle => "Show more",
                        .wanted, .loading => "Loading older sessions…",
                        .failed => "Could not load older sessions. Try again",
                    });
                    links = links.child(kit.TextLink.new(text).tag("show_more").on_click(more));
                }
                if (!line.less) return links;
                const less = kit.TextLink.new(elements.text("Show less")).tag("show_less");
                return links.child(less.on_click(cx.listener(pick_less)));
            },
        }
    }

    fn pick_more(plain: *PlainLine, _: *Cx) void {
        plain.picked = .more;
    }

    fn pick_less(plain: *PlainLine, _: *Cx) void {
        plain.picked = .less;
    }

    fn pick_need_you(plain: *PlainLine, _: *Cx) void {
        plain.picked = .need_you;
    }
};

/// Fit a project name, the place that tells it from a project of the same name, and optional
/// branch, showing a hover tooltip when ellipsized (side_name, src/gui/app_sidebar.odin:643-658).
fn side_name(
    ctx: *Context,
    name: []const u8,
    place: []const u8,
    branch: []const u8,
    name_color: ColorToken,
) Error!void {
    const row_id = try ctx.make_id(@src(), .none);
    const shown_name = if (name.len > 0) name else "Sessions";
    var tree = elements.open(ctx);
    defer tree.close();
    var row = div().with_id(row_id).flex_row().w(.grow).gap(.label_gap).items_center()
        .overflow_x_hidden()
        .child(elements.text(shown_name).text_role(.bold).text_color(name_color)
        .whitespace_nowrap());
    var place_buffer: [TEXT_BYTES_MAX]u8 = undefined;
    var shown_place: []const u8 = "";
    if (place.len > 0) {
        // The row's width of the frame before; the first frame shows the whole place.
        const row_width = if (ctx.box_of(row_id)) |box| box.width else 0;
        const room = row_width - ctx.text_size(.bold, shown_name).width -
            ctx.metrics.gap(.label_gap);
        shown_place = if (row_width > 0)
            fit_text(ctx, .small, place, @max(0, room), &place_buffer)
        else
            place;
        row = row.child(elements.text(shown_place).text_role(.small).text_color(.faint_text)
            .whitespace_nowrap());
    }
    if (branch.len > 0) {
        row = row.child(elements.text(branch).text_role(.small).text_color(.faint)
            .whitespace_nowrap());
    }
    try tree.lower(ctx, row);
    if (ctx.box_of(row_id)) |box| {
        if (box.width > 0) {
            const gap = ctx.metrics.gap(.label_gap);
            const name_w = ctx.text_size(.bold, shown_name).width;
            const name_clipped = name_w > box.width;
            const place_w = if (place.len > 0) ctx.text_size(.small, shown_place).width else 0;
            const place_end = if (place.len > 0) name_w + gap + place_w else name_w;
            const place_clipped = place.len > 0 and
                (!std.mem.eql(u8, shown_place, place) or place_end > box.width);
            const branch_clipped = branch.len > 0 and
                place_end + gap + ctx.text_size(.small, branch).width > box.width;
            var tip_buf: [3 * TEXT_BYTES_MAX + 4]u8 = undefined;
            const tip = format_project_tooltip(
                &tip_buf,
                if (name_clipped) shown_name else "",
                if (place_clipped) place else "",
                if (branch_clipped) branch else "",
            );
            if (tip.len > 0) {
                try titan.Tooltip.new(row_id).text(tip).side(.above).show(ctx);
            }
        }
    }
}

fn format_project_tooltip(
    buf: []u8,
    name: []const u8,
    place: []const u8,
    branch: []const u8,
) []const u8 {
    var len: usize = 0;
    for ([_][]const u8{ name, place, branch }) |part| {
        if (part.len == 0) continue;
        if (len > 0) {
            if (len >= buf.len) break;
            buf[len] = '\n';
            len += 1;
        }
        const take = @min(part.len, buf.len - len);
        @memcpy(buf[len..][0..take], part[0..take]);
        len += take;
    }
    return buf[0..len];
}

/// A project's header: the fold chevron, its name, place and branch, and a pin when it is pinned;
/// folded: the dot of its most urgent hidden session and its session count; hover actions; drag
/// handle and drop line.
fn draw_pinned_head(app: *App, ctx: *Context, sizes: Sizes, count: u32) Error!void {
    const pixels = ctx.metrics.unit == .pixel;
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const id = try ctx.make_id(@src(), .none);
    const hit = try titan.element.interact(ctx, @src(), id, .{ .tab = null });
    if (hit.fired()) {
        app.side.pinned_collapsed = !app.side.pinned_collapsed;
        ctx.refresh(@src());
    }
    var tree = elements.open(ctx);
    defer tree.close();
    const look: kit.SideRow.Look = .{ .height = sizes.folder, .hot = hit.hovered };
    var row = try tree.begin(ctx, kit.SideRow.header(id, hit, look).tag("pinned")
        .gap(if (pixels) .sm else .md));
    if (!pixels) try row.lower(ctx, kit.Gap.w(sizes.row_left));
    try row.lower(ctx, kit.SideRow.icon(
        .oct_pin,
        sizes.icon_tile,
        if (pixels) .accent else .faint,
    ));
    try row.lower(ctx, elements.text("Pinned").text_role(.small)
        .text_color(if (hit.hovered) .strong else .muted).whitespace_nowrap());
    if (count > 0) {
        var count_buf: [16]u8 = undefined;
        const count_text = std.mem.print(&count_buf, "{d}", .{count}) catch "";
        if (pixels) {
            try row.lower(ctx, div().tag("pinned_count").px(.toolbar_pad).rounded(.pill)
                .bg(.surface).fill_override(tokens.surface_2)
                .border(.thin).border_color(.border_variant).border_override(tokens.border_soft)
                .child(elements.text(count_text).text_role(.small).text_color(.faint_text)
                .whitespace_nowrap()));
        } else {
            try row.lower(ctx, elements.text(count_text).text_role(.small)
                .text_color(.faint_text).whitespace_nowrap());
        }
    }
    if (pixels) {
        try row.lower(ctx, div().flex_1());
        const chev = kit.Chevron.icon_in(.octicon, !app.side.pinned_collapsed);
        try row.lower(ctx, kit.SideRow.icon(chev, sizes.icon_tile, .faint_text));
    }
    row.end(ctx);
}

fn draw_project(app: *App, ctx: *Context, sizes: Sizes, head: ProjectHead, card: bool) Error!void {
    const state = &app.side.projects[head.project];
    const pixels = ctx.metrics.unit == .pixel;
    const can_actions = pixels and !app.side.cmd_held;
    // Child header action buttons consume clicks before the enclosing row folds/unfolds.
    var pin_id: titan.Id = .none;
    var pin_hit: titan.element.Interaction = .{ .id = .none };
    var gear_id: titan.Id = .none;
    var gear_hit: titan.element.Interaction = .{ .id = .none };
    var new_id: titan.Id = .none;
    var new_hit: titan.element.Interaction = .{ .id = .none };
    if (can_actions) {
        pin_id = try ctx.make_id(@src(), .{ .number = head.project });
        pin_hit = try titan.element.interact(ctx, @src(), pin_id, .{ .tab = null });
        if (pin_hit.fired()) {
            state.pinned = !state.pinned;
            ctx.refresh(@src());
        }
        gear_id = try ctx.make_id(@src(), .{ .number = head.project });
        gear_hit = try titan.element.interact(ctx, @src(), gear_id, .{ .tab = null });
        if (gear_hit.fired()) {
            app.side.requested_project_settings = head.project;
            if (!app.settings_window.shown) app.toggle_settings_window(ctx);
            ctx.refresh(@src());
        }
        new_id = try ctx.make_id(@src(), .{ .number = head.project });
        new_hit = try titan.element.interact(ctx, @src(), new_id, .{ .tab = null });
        if (new_hit.fired()) {
            app.open_home_hub_for_project(ctx, head.project);
        }
    }
    const id = try ctx.make_id(@src(), .{ .number = head.project });
    const hit = try titan.element.interact(ctx, @src(), id, .{ .tab = null });
    if (hit.hovered and hit.pressed and head.depth == 0 and app.side.drag.project == null and
        !pin_hit.hovered and !gear_hit.hovered and !new_hit.hovered)
    {
        app.side.drag.project = head.project;
        app.side.drag.drag_y = ctx.pointer_any().y;
        app.side.drag.dragging = false;
    }
    if (kit.SideRow.right_press(ctx, hit)) |at| {
        app.diff.launcher = .closed;
        app.side.ctx_menu.open_row("", project_key(app, head.project), at, false);
        ctx.refresh(@src());
    }
    if (hit.fired() and !pin_hit.fired() and !gear_hit.fired() and !new_hit.fired() and
        !app.side.drag.dropped)
    {
        set_folded(app, ctx, project_key(app, head.project), !head.folded);
    }
    const dragged = app.side.drag.dragging and app.side.drag.project == head.project;
    const hot = if (app.side.drag.dragging)
        dragged
    else
        (hit.hovered or pin_hit.hovered or gear_hit.hovered or new_hit.hovered);
    const show_drop = app.side.drag.dragging and head.depth == 0 and
        app.side.drag.drop_target == head.project and !dragged;

    var tag_buffer: [TAG_BYTES_MAX]u8 = undefined;
    const tag = std.mem.print(&tag_buffer, "project_{d}", .{head.project}) catch unreachable;
    var tree = elements.open(ctx);
    defer tree.close();
    const look: kit.SideRow.Look = .{ .height = sizes.folder, .hot = hot };
    var row = try tree.begin(ctx, kit.SideRow.header(id, hit, look)
        .tag(tag).border(drop_line_border(show_drop)).border_color(.accent));
    try row.lower(ctx, kit.Gap.w(@as(f32, @floatFromInt(head.depth)) * sizes.icon_tile));
    try fold_chevron(ctx, &row, sizes, head.folded, hot);
    const name_color: ColorToken = if (card or hot) .strong else .text;
    const name = project_name(app, head.project);
    try side_name(ctx, name, project_place(app, head.project), state.branch.get(), name_color);
    if (pixels and state.strict_isolation) {
        var lock_tag_buf: [TAG_BYTES_MAX]u8 = undefined;
        const lock_tag = std.mem.print(&lock_tag_buf, "project_lock_{d}", .{head.project}) catch
            "project_lock";
        const lock_id = try ctx.make_id(@src(), .{ .number = head.project });
        const lock_color: ColorToken = if (hot) .warning else .faint_text;
        try row.lower(ctx, div().with_id(lock_id).tag(lock_tag)
            .w(.{ .fixed = sizes.icon_tile }).h(.{ .fixed = sizes.icon_tile })
            .justify_center().items_center()
            .child(kit.Icon.new(.lock).icon_size(.small).text_color(lock_color)));
        var tip_buf: [NAME_BYTES_MAX + 32]u8 = undefined;
        const lock_tip = if (state.profile_name.len > 0)
            std.mem.print(
                &tip_buf,
                "Strictly isolated to {s}",
                .{state.profile_name.get()},
            ) catch "Credential isolation active"
        else
            "Credential isolation active";
        try titan.Tooltip.new(lock_id).text(lock_tip).side(.beside).show(ctx);
    }
    const actions = hot and can_actions;
    if (head.pinned and !actions) {
        try row.lower(ctx, kit.SideRow.icon(.oct_pin, sizes.icon_tile, .accent));
    }
    if (actions) {
        const pin_tip = if (head.pinned) "Unpin" else "Pin";
        const side = sizes.action_button;
        const pin_look: kit.IconButton.Options = .{
            .shape = .action,
            .side = side,
            .tag = "project_pin",
            .tooltip_text = pin_tip,
            .interaction = pin_hit,
        };
        _ = try kit.IconButton.draw(ctx, pin_id, .oct_pin, pin_look);
        const gear_look: kit.IconButton.Options = .{
            .shape = .action,
            .side = side,
            .tag = "project_settings",
            .tooltip_text = "Project settings",
            .interaction = gear_hit,
        };
        _ = try kit.IconButton.draw(ctx, gear_id, .oct_gear, gear_look);
        const new_look: kit.IconButton.Options = .{
            .shape = .action,
            .side = side,
            .tag = "project_new",
            .tooltip_text = "New session",
            .interaction = new_hit,
        };
        _ = try kit.IconButton.draw(ctx, new_id, .square_pen, new_look);
    } else if (head.folded) {
        const dot = if (head.status != .idle) status_color(head.status) else .none;
        try row.lower(ctx, kit.FoldSummary.new(dot, head.sessions));
    }
    row.end(ctx);
}

/// The fold mark at the start of a group header.
fn fold_chevron(
    ctx: *Context,
    row: *elements.Tree,
    sizes: Sizes,
    folded: bool,
    hot: bool,
) Error!void {
    const color: ColorToken = if (hot) .text else .faint_text;
    try row.lower(ctx, kit.SideRow.icon(
        kit.Chevron.icon_in(.octicon, !folded),
        sizes.icon_tile,
        color,
    ));
}

/// Separate No Project section header (draw_loose, src/gui/app_sidebar.odin:1012-1030).
fn draw_loose(app: *App, ctx: *Context, sizes: Sizes, head: LooseHead, card: bool) Error!void {
    const pixels = ctx.metrics.unit == .pixel;
    var new_id: titan.Id = .none;
    var new_hit: titan.element.Interaction = .{ .id = .none };
    if (pixels and !app.side.cmd_held) {
        new_id = try ctx.make_id(@src(), .none);
        new_hit = try titan.element.interact(ctx, @src(), new_id, .{ .tab = null });
        if (new_hit.fired()) {
            app.open_home_hub_no_project(ctx);
        }
    }
    const id = try ctx.make_id(@src(), .none);
    const hit = try titan.element.interact(ctx, @src(), id, .{ .tab = null });
    if (hit.fired() and !new_hit.fired() and !app.side.drag.dropped) {
        set_folded(app, ctx, state_file.NO_PROJECT, !head.folded);
    }
    const hot = hit.hovered or new_hit.hovered;
    const show_drop = app.side.drag.dragging and app.side.drag.drop_at_end;
    const name_color: ColorToken = if (hot or card) .strong else .muted;
    var tree = elements.open(ctx);
    defer tree.close();
    const look: kit.SideRow.Look = .{ .height = sizes.folder, .hot = hot };
    var row = try tree.begin(ctx, kit.SideRow.header(id, hit, look)
        .tag("project_loose").border(drop_line_border(show_drop)).border_color(.accent));
    try fold_chevron(ctx, &row, sizes, head.folded, hot);
    try row.lower(ctx, kit.SideRow.label("No Project", .bold, name_color));
    if (hot and pixels and !app.side.cmd_held) {
        const new_look: kit.IconButton.Options = .{
            .shape = .action,
            .side = sizes.action_button,
            .tag = "loose_new",
            .tooltip_text = "New session (no project)",
            .interaction = new_hit,
        };
        _ = try kit.IconButton.draw(ctx, new_id, .square_pen, new_look);
    } else if (head.folded) {
        const dot = if (head.status != .idle) status_color(head.status) else .none;
        try row.lower(ctx, kit.FoldSummary.new(dot, head.sessions));
    }
    row.end(ctx);
}

/// The chip of a row's linked issues and pull requests. The row reads `hit` before its own press
/// and gives no Tab stop, which `Tag` cannot take from a caller.
fn assoc_chip_box(
    ctx: *const Context,
    hit: titan.element.Interaction,
    tag: []const u8,
    text: []const u8,
) Element {
    const pixels = ctx.metrics.unit == .pixel;
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const chip = div().with_id(hit.id).tag(tag).semantic(.button).items_center()
        .px(if (pixels) .md else .none).py(.none)
        .h(if (pixels) .{ .fixed = ctx.metrics.px(17, 1) } else .fit)
        .bg(if (hit.hovered) .hover else .raised)
        .rounded(if (pixels) .field else .none)
        .child(elements.fmt_text("{s}", .{text}).text_role(.small).text_color(.accent_text)
        .whitespace_nowrap());
    return if (pixels)
        chip.fill_override(if (hit.hovered) tokens.hover else tokens.badge_accent_bg)
            .border(.thin).border_color(.border)
            .border_override(if (hit.hovered) tokens.border_focus else tokens.badge_accent_border)
    else
        chip;
}

/// Inline rename field for a session row: Enter or a press elsewhere commits, Escape cancels
/// (side_rename_field, src/gui/app_sidebar.odin:797-824).
fn side_rename_field(
    app: *App,
    ctx: *Context,
    session_id: []const u8,
) Error!void {
    const rename = &app.side.rename;
    switch (try kit.RenameField.show(ctx, @src(), rename.buffer(), .{
        .key = .{ .text = session_id },
        .tag = "side_rename_field",
        .label = "Session name",
        .role = .medium,
    })) {
        .editing => rename.drawn = true,
        .commit => {
            // A press elsewhere with no change must not fix an automatic title, also when that
            // title changed while the field was open.
            if (rename.edited()) {
                _ = session_rename(app, ctx, session_id, rename.text());
            }
            rename_end(app, ctx);
        },
        .cancel => rename_end(app, ctx),
    }
}

/// A session row: its status icon, its title cut with "…", optional waiting/failed reason line,
/// inline rename field, subagent fold pill, a pinned row's project, and its trailing slot (⌘N,
/// hover pin button, or age).
fn draw_session(
    app: *App,
    ctx: *Context,
    sizes: Sizes,
    session: SessionLine,
    card: bool,
    frame: Frame,
    clip: RowClip,
    row_gap: f32,
) Error!void {
    const index = session.index;
    const session_id = app.session_id(index);
    const renaming = app.side.rename.active_for(session_id);
    const status = row_status(app, index);
    const cacheable = !renaming and
        status != .running and
        !app.side.drag.dragging and
        !app.side.target_menu.open and
        !app.side.ctx_menu.open and
        !app.side.assoc_popover.open;
    if (cacheable) {
        var resolved_buf: [TEXT_BYTES_MAX]u8 = undefined;
        const title_or_id = row_title(app, index, &resolved_buf);
        var reason_buf: [TEXT_BYTES_MAX]u8 = undefined;
        const reason = row_reason(app, index, status, &reason_buf);
        const assoc = collect_session_associations(app, index, title_or_id);
        var assoc_chip_buf: [sidebar_card.CHIP_BYTES_MAX]u8 = undefined;
        const assoc_chip = assoc.format_chip(&assoc_chip_buf);
        const is_current = app.is_current(index);
        const parent_active = is_current and app.active_subagent_tab() != null;
        const current = is_current and app.active_subagent_tab() == null and
            !app.btw_active();
        const selected = app.selected == index and !app.btw_active();
        const cursor = index == app.selected and frame.focused;
        const raw_status = app.session_status(index);
        const pinned = state_file.is_pinned(app.ui_state.pinned_sessions.items, session_id);
        const collapsed = is_subagents_collapsed(app, index);
        const count = app.listed_subagent_count(index);
        const ungrouped = project_name(app, app.sessions.items[index].project).len == 0;
        const active_s = app.sessions.items[index].active_s;
        var age_buf: [TAG_BYTES_MAX]u8 = undefined;
        const age_str = if (!ungrouped and app.side.now_s > 0 and active_s > 0)
            age_short(app.side.now_s - active_s, &age_buf)
        else
            "";
        const proj_name = if (session.show_project)
            project_name(app, app.sessions.items[index].project)
        else
            "";
        const alt_peek = app.side.alt_held or ctx.mods.alt;
        var branch_hash_buf: [NAME_BYTES_MAX + 8]u8 = undefined;
        const branch_hash_str = if (alt_peek)
            session_branch_label(app, index, &branch_hash_buf)
        else
            "";

        var hasher = std.hash.Wyhash.init(0x5349_4445_524f_5731);
        hasher.update(session_id);
        hasher.update(std.mem.asBytes(&index));
        hasher.update(title_or_id);
        hasher.update(reason);
        hasher.update(assoc_chip);
        hasher.update(age_str);
        hasher.update(proj_name);
        hasher.update(std.mem.asBytes(&status));
        hasher.update(std.mem.asBytes(&raw_status));
        hasher.update(std.mem.asBytes(&is_current));
        hasher.update(std.mem.asBytes(&parent_active));
        hasher.update(std.mem.asBytes(&current));
        hasher.update(std.mem.asBytes(&selected));
        hasher.update(std.mem.asBytes(&cursor));
        hasher.update(std.mem.asBytes(&frame.focused));
        hasher.update(std.mem.asBytes(&session.has_reason));
        hasher.update(std.mem.asBytes(&pinned));
        hasher.update(std.mem.asBytes(&collapsed));
        hasher.update(std.mem.asBytes(&count));
        hasher.update(std.mem.asBytes(&app.sessions.items[index].held_mail));
        hasher.update(std.mem.asBytes(&session.jump_n));
        hasher.update(std.mem.asBytes(&session.show_project));
        hasher.update(std.mem.asBytes(&session.tree_children));
        hasher.update(std.mem.asBytes(&app.side.cmd_held));
        hasher.update(std.mem.asBytes(&alt_peek));
        hasher.update(branch_hash_str);
        hasher.update(std.mem.asBytes(&card));
        hasher.update(std.mem.asBytes(&ungrouped));
        hasher.update(std.mem.asBytes(&frame.width));
        hasher.update(std.mem.asBytes(&clip));
        hasher.update(std.mem.asBytes(&row_gap));
        hasher.update(std.mem.asBytes(&sizes));
        var pin_cache_buf: [TEXT_BYTES_MAX + 4]u8 = undefined;
        const cache_key = if (session.pinned)
            (std.mem.print(&pin_cache_buf, "p:{s}", .{session_id}) catch session_id)
        else
            session_id;
        const cache_id = try ctx.make_id(@src(), .{ .text = cache_key });
        try titan.cached(ctx, .{
            .id = cache_id,
            .version = hasher.final(),
            .constraints = .{
                .avail_width = .{ .definite = frame.width },
                .avail_height = .max_content,
            },
        }, draw_session_body, .{ app, sizes, session, card, frame, clip, row_gap });
        return;
    }
    try draw_session_body(ctx, app, sizes, session, card, frame, clip, row_gap);
}

fn draw_session_body(
    ctx: *Context,
    app: *App,
    sizes: Sizes,
    session: SessionLine,
    card: bool,
    frame: Frame,
    clip: RowClip,
    row_gap: f32,
) Error!void {
    const index = session.index;
    const session_id = app.session_id(index);
    var pin_key_buf: [TEXT_BYTES_MAX + 4]u8 = undefined;
    const row_key = if (session.pinned)
        (std.mem.print(&pin_key_buf, "p:{s}", .{session_id}) catch session_id)
    else
        session_id;
    const count = app.listed_subagent_count(index);
    const fold_id = try ctx.make_id(@src(), .{ .text = row_key });
    // The fold target consumes its click before the enclosing row sees it.
    if (count > 0 and !session.pinned) {
        if ((try titan.element.interact(ctx, @src(), fold_id, .{ .tab = null })).clicked) {
            toggle_collapsed(app, session_id);
            ctx.refresh(@src());
        }
    }
    // The hover pin button, like the fold target, takes its click before the row.
    const pin_id = try ctx.make_id(@src(), .{ .text = row_key });
    const pin_hit = try titan.element.interact(ctx, @src(), pin_id, .{ .tab = null });
    if (pin_hit.fired()) {
        try toggle_pin_session(app, index);
        ctx.refresh(@src());
    }
    var resolved_buf: [TEXT_BYTES_MAX]u8 = undefined;
    const title_or_id = row_title(app, index, &resolved_buf);
    const assoc = collect_session_associations(app, index, title_or_id);
    var assoc_chip_buf: [sidebar_card.CHIP_BYTES_MAX]u8 = undefined;
    const assoc_chip = assoc.format_chip(&assoc_chip_buf);
    var assoc_chip_id: titan.Id = .none;
    var assoc_chip_hit: titan.element.Interaction = .{ .id = .none };
    if (assoc_chip.len > 0 and !(ctx.metrics.unit == .pixel and session.pinned)) {
        assoc_chip_id = try ctx.make_id(@src(), .{ .text = row_key });
        assoc_chip_hit = try titan.element.interact(ctx, @src(), assoc_chip_id, .{ .tab = null });
        if (assoc_chip_hit.clicked) {
            if (assoc.has_popover()) {
                const same = app.side.assoc_popover.open and
                    app.side.assoc_popover.chip_id == assoc_chip_id and
                    app.side.assoc_popover.pinned;
                if (same) {
                    app.side.assoc_popover.close();
                } else {
                    app.side.assoc_popover = .{
                        .open = true,
                        .pinned = true,
                        .chip_hovered = true,
                        .chip_id = assoc_chip_id,
                        .anchor = ctx.box_of(assoc_chip_id) orelse .{},
                        .owner = index,
                        .subagent_index = null,
                        .list = assoc,
                    };
                }
            } else if (assoc.count() > 0) {
                app.side.last_activated_assoc = assoc.items[0];
                app.selected = index;
                if (!app.is_current(index)) {
                    app.intent = .{ .open = index };
                } else if (app.btw_active()) {
                    app.ask(.btw_leave);
                }
                app.focus = .composer;
            }
            ctx.refresh(@src());
        } else if (assoc_chip_hit.hovered and assoc.has_popover()) {
            const existing_overlay = if (app.side.assoc_popover.chip_id == assoc_chip_id)
                app.side.assoc_popover.overlay_id
            else
                .none;
            app.side.assoc_popover = .{
                .open = true,
                .pinned = app.side.assoc_popover.pinned and
                    app.side.assoc_popover.chip_id == assoc_chip_id,
                .chip_hovered = true,
                .chip_id = assoc_chip_id,
                .overlay_id = existing_overlay,
                .anchor = ctx.box_of(assoc_chip_id) orelse .{},
                .owner = index,
                .subagent_index = null,
                .list = assoc,
            };
        }
    }
    const renaming = app.side.rename.active_for(session_id);
    // A menu and its input belong to the session, not the slot in the latest listing.
    const id = try ctx.make_id(@src(), .{ .text = row_key });
    const hit = try titan.element.interact(ctx, @src(), id, .{ .tab = null });
    if (hit.clicked and !renaming and !assoc_chip_hit.clicked) {
        app.selected = index;
        app.side.pending = null;
        if (app.is_current(index) and
            (app.active_subagent_tab() != null or app.btw_active()))
        {
            if (app.active_subagent_tab() != null) app.activate_subagent_tab(null);
            if (app.btw_active()) app.ask(.btw_leave);
            ctx.refresh(@src());
        } else app.intent = .{ .open = index };
        app.focus = .composer;
    }
    const current = app.is_current(index);
    const cursor = index == app.selected and frame.focused;
    var tag_buffer: [TAG_BYTES_MAX]u8 = undefined;
    const tag = if (session.pinned)
        (std.mem.print(&tag_buffer, "pinned_session_{d}", .{index}) catch unreachable)
    else
        (std.mem.print(&tag_buffer, "session_{d}", .{index}) catch unreachable);
    const parent_active = current and app.active_subagent_tab() != null;
    const selected = current and app.active_subagent_tab() == null and !app.btw_active();
    const look: kit.SideRow.Look = .{
        .height = sizes.row + (if (session.has_reason) sizes.reason else 0),
        .hot = hit.hovered,
        .cursor = cursor and ctx.metrics.unit == .cell,
        .selected = selected,
    };
    var tree = elements.open(ctx);
    defer tree.close();
    var row_el = kit.SideRow.new(id, hit, look).tag(tag)
        .gap(if (ctx.metrics.unit == .pixel) .none else .md);
    if (ctx.metrics.unit == .pixel) {
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        row_el = row_el.rounded(.group);
        if (selected) {
            row_el = row_el.bg(.selection).fill_override(tokens.selection)
                .border(.thin).border_color(.border)
                .border_override(tokens.border).overlay_border();
        } else if (hit.hovered) {
            row_el = row_el.bg(.hover).fill_override(tokens.hover);
        }
    }
    if (parent_active and !look.hot and !look.cursor) {
        row_el = row_el.bg(.hover);
        if (ctx.metrics.unit == .pixel) {
            const theme = &ctx.options.theme;
            const base_tok: titan.command.ColorToken = if (card) side_card_color(ctx) else .surface;
            row_el = row_el.fill_override(titan.themes.mix(
                theme.rgba(base_tok),
                theme.rgba(.selection),
                40,
            ));
        }
    }
    var row = try tree.begin(ctx, row_el);
    if (session.tree_children and sizes.tree_line > 0) {
        // The tree's first line leaves the pyramid's bottom (lesson 205) and runs on through
        // the row gap to the first child.
        const density = if (ctx.metrics.density > 0) ctx.metrics.density else 1;
        const pyramid = snap_ink(.{
            .center = .{ .x = tree_trunk_x(sizes, card), .y = look.height / 2 },
            .half = ink_half(.pyramid, sizes.session_icon),
        }, density);
        const bottom = pyramid.center.y + pyramid.half.y;
        try tree_segment(ctx, 0, .{
            .x = pyramid.center.x - sizes.tree_line / 2,
            .y = bottom,
            .width = sizes.tree_line,
            .height = look.height + row_gap - bottom,
        }, .{ .top = clip.top, .bottom = @min(look.height + row_gap, clip.bottom) });
    }
    const left = sizes.row_left + if (card) sizes.card_indent else 0;
    try row.lower(ctx, kit.Gap.w(left));
    const status = row_status(app, index);
    var reason_buf: [TEXT_BYTES_MAX]u8 = undefined;
    const reason = row_reason(app, index, status, &reason_buf);
    // The icon, the title over its reason, and the rest share the row's vertical center
    // (src/gui/app_sidebar.odin:740-765).
    var inner = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_row()
        .w(.grow).h(.fit).gap(.row_gap).items_center());
    const live_sub = session_has_live_subagent(app, index, current);
    const mark = status_icon(status);
    var icon_color = mark.color;
    if (status == .idle and live_sub) {
        icon_color = .success;
    } else if (status == .idle and hit.hovered) {
        icon_color = .muted;
    }
    const tinted = current and status != .waiting and status != .failed and !live_sub and
        status != .running;
    if (tinted) icon_color = .focus;
    const ungrouped = project_name(app, app.sessions.items[index].project).len == 0;
    if (ctx.metrics.unit == .pixel) {
        const ink = if (tinted) ctx.options.theme.session_current_ink else null;
        try sidebar_icon_tile(
            ctx,
            @src(),
            mark.icon,
            sizes.icon_tile,
            sizes.session_icon_em,
            icon_color,
            ink,
        );
    } else if (ungrouped and current) {
        _ = try titan.label(ctx, @src(), app_file.OPEN_MARK, .{ .color = icon_color });
    } else {
        try kit.IconTile.put(ctx, @src(), mark.icon, sizes.icon_tile, icon_color, null);
    }
    const status_text = @tagName(app.session_status(index));
    const detail_width = if (ungrouped) ctx.text_size(.small, status_text).width else sizes.age;
    // The title takes the room the icon, the project and the age leave, with a gap after
    // each box before it and before the age.
    const gap: f32 = @floatFromInt(ctx.metrics.space(.row_gap));
    const inset: f32 = 0;
    const cell_gap = if (ctx.metrics.unit == .cell and left > 0) gap else 0;
    const min_title: f32 = ctx.metrics.px(64, 8);
    const pill_pad: f32 = if (ctx.metrics.unit == .pixel)
        @floatFromInt(@max(ctx.metrics.space(.sm), ctx.metrics.border(.thin)) * 2)
    else
        0;
    const pinned_slot = ctx.metrics.unit == .pixel and session.pinned and
        session.jump_n > 0 and session.jump_n <= 9;
    const cmd_jump = (app.side.cmd_held or pinned_slot) and
        session.jump_n > 0 and session.jump_n <= 9;
    const base_room = frame.width - inset - cell_gap - left - sizes.icon_tile - gap -
        sizes.row_right;
    const show_detail = ctx.metrics.unit != .pixel or cmd_jump or
        base_room - detail_width - gap >= min_title;
    var room = if (show_detail) base_room - detail_width - gap else base_room;
    var fold_buf: [TAG_BYTES_MAX]u8 = undefined;
    const arrow = kit.Chevron.icon_of(!is_subagents_collapsed(app, index));
    const show_fold = count > 0 and !session.pinned;
    const fold_text = if (show_fold)
        std.mem.print(&fold_buf, "{s} {d}", .{ arrow.glyph(), count }) catch unreachable
    else
        "";
    if (show_fold) room -= ctx.text_size(.small, fold_text).width + gap;
    const held_mail = app.sessions.items[index].held_mail;
    var held_buf: [TAG_BYTES_MAX]u8 = undefined;
    const held_text = if (held_mail == 1)
        "1 message waits"
    else if (held_mail > 1)
        std.mem.print(&held_buf, "{d} messages wait", .{held_mail}) catch unreachable
    else
        "";
    if (held_mail > 0) room -= sizes.icon_tile + gap;
    const dot_side = ctx.metrics.px(6, 1);
    const dot_w = dot_side + gap;
    const show_dot = ctx.metrics.unit == .pixel and !session.pinned and
        (status == .running or status == .unread or status == .failed) and
        room - dot_w >= min_title;
    if (show_dot) room -= dot_w;
    var project_buffer: [TEXT_BYTES_MAX]u8 = undefined;
    var project_text: []const u8 = "";
    if (session.show_project) {
        const entry = app.sessions.items[index];
        const quarter = @max(@as(f32, 0), frame.width / 4 - pill_pad);
        const name = project_name(app, entry.project);
        const candidate = fit_text(ctx, .small, name, quarter, &project_buffer);
        const proj_w = if (candidate.len > 0)
            ctx.text_size(.small, candidate).width + pill_pad + gap
        else
            0;
        if (candidate.len > 0 and (ctx.metrics.unit != .pixel or room - proj_w >= min_title)) {
            project_text = candidate;
            room -= proj_w;
        }
    }
    const alt_peek = app.side.alt_held or ctx.mods.alt;
    var branch_raw_buf: [NAME_BYTES_MAX + 8]u8 = undefined;
    const branch_raw = if (alt_peek) session_branch_label(app, index, &branch_raw_buf) else "";
    var branch_fit_buf: [TEXT_BYTES_MAX]u8 = undefined;
    const branch_pad: f32 = if (ctx.metrics.unit == .pixel)
        @floatFromInt(@max(ctx.metrics.space(.md), ctx.metrics.border(.thin)) * 2)
    else
        0;
    const min_branch_title: f32 = ctx.metrics.px(44, 4);
    const branch_avail = @max(@as(f32, 0), room - min_branch_title - branch_pad - gap);
    const branch_max = @min(ctx.metrics.px(110, 14), branch_avail);
    const branch_badge = if (branch_raw.len > 0 and branch_max > 0)
        fit_text(ctx, .small, branch_raw, branch_max, &branch_fit_buf)
    else
        "";
    const branch_w: f32 = if (branch_badge.len > 0)
        ctx.text_size(.small, branch_badge).width + branch_pad + gap
    else
        0;
    const show_branch = branch_badge.len > 0 and
        (ctx.metrics.unit != .pixel or room - branch_w >= min_branch_title);
    if (show_branch) room -= branch_w;
    const assoc_pad: f32 = if (ctx.metrics.unit == .pixel)
        @floatFromInt(@max(ctx.metrics.space(.md), ctx.metrics.border(.thin)) * 2)
    else
        0;
    const assoc_w: f32 = if (assoc_chip.len > 0)
        ctx.text_size(.small, assoc_chip).width + assoc_pad + gap
    else
        0;
    const show_assoc = assoc_chip.len > 0 and !(ctx.metrics.unit == .pixel and session.pinned) and
        (ctx.metrics.unit != .pixel or room - assoc_w >= min_title);
    if (show_assoc) room -= assoc_w;
    const s_meta = app.side.session_meta_of(session_id);
    const model_text: []const u8 = if (ctx.metrics.unit == .pixel and !session.pinned and s_meta != null)
        s_meta.?.model()
    else
        "";
    const model_w: f32 = if (model_text.len > 0)
        ctx.text_size(.small, model_text).width + gap
    else
        0;
    const show_model = model_text.len > 0 and room - model_w >= min_title;
    if (show_model) room -= model_w;
    var add_buf: [16]u8 = undefined;
    var del_buf: [16]u8 = undefined;
    const add_str: []const u8 = if (ctx.metrics.unit == .pixel and !session.pinned and s_meta != null and
        s_meta.?.diff_add > 0)
        std.mem.print(&add_buf, "+{d}", .{s_meta.?.diff_add}) catch ""
    else
        "";
    const del_str: []const u8 = if (ctx.metrics.unit == .pixel and !session.pinned and s_meta != null and
        s_meta.?.diff_del > 0)
        std.mem.print(&del_buf, "-{d}", .{s_meta.?.diff_del}) catch ""
    else
        "";
    const diff_gap: f32 = if (add_str.len > 0 and del_str.len > 0)
        @floatFromInt(ctx.metrics.space(.xs))
    else
        0;
    const diff_text_w: f32 = (if (add_str.len > 0) ctx.text_size(.small, add_str).width else 0) +
        diff_gap +
        (if (del_str.len > 0) ctx.text_size(.small, del_str).width else 0);
    const diff_w: f32 = if (diff_text_w > 0) diff_text_w + gap else 0;
    const show_diff = diff_text_w > 0 and room - diff_w >= min_title;
    if (show_diff) room -= diff_w;
    const title_room = @max(@as(f32, 0), room);
    var title_buffer: [TEXT_BYTES_MAX]u8 = undefined;
    const shown = fit_text(ctx, .ui, title_or_id, title_room, &title_buffer);
    const title_box_id = try ctx.make_id(@src(), .{ .text = row_key });
    if (renaming) {
        try side_rename_field(app, ctx, session_id);
    } else {
        const strong = cursor or selected or status == .unread or hit.hovered;
        const title = elements.text(shown).text_role(.ui)
            .text_color(if (strong) .strong else .text).whitespace_nowrap();
        var reason_fit_buf: [TEXT_BYTES_MAX]u8 = undefined;
        if (reason.len > 0) {
            const first_nl = std.mem.indexOfScalar(u8, reason, '\n') orelse reason.len;
            const shown_reason = fit_text(
                ctx,
                .small,
                reason[0..first_nl],
                title_room,
                &reason_fit_buf,
            );
            try inner.lower(
                ctx,
                div().with_id(title_box_id).flex_col().w(.grow).overflow_x_hidden().child(title)
                    .child(elements.text(shown_reason).text_role(.small).text_color(.muted)
                    .whitespace_nowrap()),
            );
        } else {
            try inner.lower(
                ctx,
                div().with_id(title_box_id).w(.grow).overflow_x_hidden().child(title),
            );
        }
    }
    if (show_branch) {
        var branch_tag_buf: [TAG_BYTES_MAX]u8 = undefined;
        const branch_tag = std.mem.print(&branch_tag_buf, "session_branch_{d}", .{index}) catch
            "session_branch";
        _ = try kit.Tag.draw(ctx, @src(), branch_badge, .{
            .tag = branch_tag,
            .removable = false,
        });
    }
    if (show_dot) {
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        const dot_col = switch (status) {
            .running => tokens.accent,
            .unread => tokens.success,
            .failed => tokens.danger,
            else => tokens.faint,
        };
        var dot_tag_buf: [TAG_BYTES_MAX]u8 = undefined;
        const dot_tag = std.mem.print(&dot_tag_buf, "session_dot_{d}", .{index}) catch
            "session_dot";
        try inner.lower(ctx, div().tag(dot_tag).semantic(.status)
            .accessible_label(status_label(status))
            .w(.{ .fixed = dot_side }).h(.{ .fixed = dot_side }).rounded(.pill)
            .bg(.accent).fill_override(dot_col));
    }
    if (show_model) {
        try inner.lower(ctx, elements.text(model_text).text_role(.small)
            .text_color(.accent_text).whitespace_nowrap());
    }
    if (show_diff) {
        var diff_box = div().flex_row().items_center().gap(.xs);
        if (add_str.len > 0) {
            _ = diff_box.child(elements.text(add_str).text_role(.small)
                .text_color(.success).whitespace_nowrap());
        }
        if (del_str.len > 0) {
            _ = diff_box.child(elements.text(del_str).text_role(.small)
                .text_color(.danger).whitespace_nowrap());
        }
        try inner.lower(ctx, diff_box);
    }
    if (show_assoc) {
        var assoc_tag_buf: [TAG_BYTES_MAX]u8 = undefined;
        const assoc_tag = std.mem.print(&assoc_tag_buf, "session_assoc_{d}", .{index}) catch
            "session_assoc";
        try inner.lower(ctx, assoc_chip_box(ctx, assoc_chip_hit, assoc_tag, assoc_chip));
    }
    if (held_mail > 0) {
        var held_tag_buf: [TAG_BYTES_MAX]u8 = undefined;
        const held_tag = std.mem.print(&held_tag_buf, "session_mail_{d}", .{index}) catch
            unreachable;
        const tile: titan.element.Sizing = .{ .fixed = sizes.icon_tile };
        try inner.lower(ctx, div().at(@src()).tag(held_tag).semantic(.status)
            .accessible_label(held_text).w(tile).h(tile).justify_center().items_center()
            .child(kit.Icon.new(.message_square).text_color(.focus)));
    }
    if (show_fold) {
        var fold_tag: [TAG_BYTES_MAX]u8 = undefined;
        const fold_name = std.mem.print(&fold_tag, "subagent_fold_{d}", .{index}) catch unreachable;
        if (ctx.metrics.unit == .pixel) {
            try inner.lower(ctx, div().with_id(fold_id).tag(fold_name).semantic(.button)
                .px(.xs).rounded(.field).items_center()
                .child(elements.text(fold_text).text_role(.small).text_color(.muted)
                .whitespace_nowrap()));
        } else {
            try inner.lower(ctx, div().with_id(fold_id).tag(fold_name).semantic(.button).h(.grow)
                .items_center().child(elements.text(fold_text).text_role(.small)
                .text_color(.muted)));
        }
    }
    if (project_text.len > 0) {
        if (ctx.metrics.unit == .pixel) {
            const tokens = titan.themes.tokens_of(&ctx.options.theme);
            try inner.lower(ctx, div().px(.sm).py(.xs).rounded(.field)
                .bg(.surface).fill_override(tokens.surface_2)
                .border(.thin).border_color(.border_variant).border_override(tokens.border_soft)
                .child(elements.text(project_text).text_role(.small).text_color(.faint_text)
                .whitespace_nowrap()));
        } else {
            try inner.lower(ctx, kit.SideRow.meta(project_text, .faint));
        }
    }
    // The pin's icon is in the column of the project chevron; its button is wider than that icon.
    const pin_overhang = if (show_detail and ctx.metrics.unit == .pixel)
        (sizes.action_button - sizes.icon_tile) / 2
    else
        0;
    if (show_detail) {
        const detail_box = if (ctx.metrics.unit == .pixel)
            div().at(@src()).w(.{ .fixed = detail_width + pin_overhang })
                .h(.{ .fixed = sizes.action_button })
                .justify_end().items_center()
        else
            div().at(@src()).w(.{ .fixed = detail_width }).justify_end().items_center();
        var detail = try elements.open(ctx).begin_and_close(ctx, detail_box);
        const active_s = app.sessions.items[index].active_s;
        // A press gives the pin button the capture, and then the row is not hovered: the
        // button stays while it is hovered or held, or its release finds no button.
        const pin_shown = hit.hovered or pin_hit.hovered or pin_hit.pressed;
        const show_pin = pin_shown and ctx.metrics.unit == .pixel and !ungrouped and
            !app.side.cmd_held;
        if (show_pin) {
            const pinned = session_pinned(app, index);
            const pin_tip = if (pinned) "Unpin session" else "Pin session";
            _ = try kit.IconButton.draw(ctx, pin_id, .oct_pin, .{
                .shape = .action,
                .side = sizes.action_button,
                .tag = "session_pin",
                .tooltip_text = pin_tip,
                .interaction = pin_hit,
            });
        } else if (cmd_jump) {
            var cmd_buf: [TAG_BYTES_MAX]u8 = undefined;
            const cmd_text = std.mem.print(&cmd_buf, "⌘{d}", .{session.jump_n}) catch "";
            try detail.lower(ctx, kit.SideRow.meta(cmd_text, .faint));
            if (pinned_slot) {
                try detail.lower(ctx, kit.Gap.w(@floatFromInt(ctx.metrics.space(.xs))));
                try detail.lower(ctx, kit.Icon.new(.oct_pin).text_color(.accent_text));
            }
        } else if (ungrouped) {
            try detail.lower(ctx, kit.SideRow.meta(status_text, status_color(status).text_ink()));
        } else if (app.side.now_s > 0 and active_s > 0) {
            var age_buffer: [TAG_BYTES_MAX]u8 = undefined;
            const age = age_short(app.side.now_s - active_s, &age_buffer);
            try detail.lower(ctx, kit.SideRow.meta(age, .faint));
        }
        if (!show_pin and pin_overhang > 0) try detail.lower(ctx, kit.Gap.w(pin_overhang));
        detail.end(ctx);
    }
    inner.end(ctx);
    try row.lower(ctx, kit.Gap.w(sizes.row_right - pin_overhang));
    if (hit.hovered and !renaming) {
        const title_clipped = if (ctx.box_of(title_box_id)) |tb|
            tb.width > 0 and ctx.text_size(.ui, title_or_id).width > tb.width
        else
            false;
        const cut = !std.mem.eql(u8, shown, title_or_id) or title_clipped;
        const state = if (status == .idle)
            ""
        else if (reason.len > 0)
            reason
        else if (status == .unread)
            "Done"
        else
            status_label(status);
        var why_buf: [TEXT_BYTES_MAX + TAG_BYTES_MAX + 1]u8 = undefined;
        const why = if (state.len == 0)
            held_text
        else if (held_text.len == 0)
            state
        else
            std.mem.print(&why_buf, "{s}\n{s}", .{ state, held_text }) catch held_text;
        var tip_buf: [2 * TEXT_BYTES_MAX + TAG_BYTES_MAX + 2]u8 = undefined;
        const tip = if (cut and why.len > 0)
            std.mem.print(&tip_buf, "{s}\n{s}", .{ title_or_id, why }) catch title_or_id
        else if (cut)
            title_or_id
        else
            why;
        if (tip.len > 0) try titan.Tooltip.new(id).text(tip).side(.beside).show(ctx);
    }
    try session_menu(app, ctx, hit, index);
    row.end(ctx);
}

/// Fixed-width ellipsis hover actions button for Oracle rows
/// (side_target_button, src/gui/app_sidebar.odin:882-887).
fn side_target_button(ctx: *Context, show: bool, side: f32) Error!titan.element.Interaction {
    const id = try ctx.make_id(@src(), .none);
    const hit = try titan.element.interact(ctx, @src(), id, .{ .tab = null });
    // A press takes the hover from the row; the button stays until its release.
    if (!show and !hit.hovered and !hit.pressed) {
        try kit.Gap.put_w(ctx, @src(), side);
        return hit;
    }
    return kit.IconButton.draw(ctx, id, .more, .{
        .shape = .action,
        .side = side,
        .icon_size = .small,
        .tag = "target_actions",
        .tooltip_text = "Actions",
        .interaction = hit,
    });
}

/// Open the target menu on right-click (or button click for Oracle) without activating its row
/// (side_target_row, src/gui/app_sidebar.odin:889-903).
fn side_target_row(
    app: *App,
    ctx: *Context,
    row_hit: titan.element.Interaction,
    btn_hit: ?titan.element.Interaction,
    owner: u32,
    kind: sidebar_actions.SideTargetKind,
    target_id: []const u8,
    subagent_kind: subagent_activity.SubagentKind,
    enabled: bool,
) bool {
    if (!enabled) return false;
    const btn_clicked = if (btn_hit) |bh| bh.clicked else false;
    const right_clicked = kit.SideRow.right_press(ctx, row_hit) != null;
    if (btn_clicked or right_clicked) {
        sidebar_actions.ctxm_open_target(
            &app.side.target_menu,
            ctx,
            app.session_id(owner),
            kind,
            target_id,
            subagent_kind,
            ctx.pointer_any(),
        );
        app.side.hover_card.active = false;
        ctx.refresh(@src());
        return true;
    }
    if (btn_hit) |bh| {
        if (bh.hovered and (bh.pressed or bh.clicked)) return true;
    }
    return false;
}

/// Render the open target action context menu (Copy ID / Cite / Message) when open.
fn draw_target_menu(app: *App, ctx: *Context) Error!void {
    const menu = &app.side.target_menu;
    if (!menu.open) {
        _ = try show_target_menu(menu, ctx, &.{});
        return;
    }
    const owner_id = menu.target.owner_id();
    const owner_idx = app.find_session(owner_id) orelse {
        menu.clear();
        _ = try show_target_menu(menu, ctx, &.{});
        return;
    };
    const is_cur = app.is_current(owner_idx);
    const live_cap: usize = if (is_cur)
        app.subagent_count()
    else
        app.side.background.range(owner_id).count;
    const live_subagents = try app.gpa.alloc(sidebar_actions.LiveSubagent, live_cap);
    defer app.gpa.free(live_subagents);
    var live_count: usize = 0;
    // A paused subagent's menu has Resume (src/gui/app_ctxmenu.odin:155).
    var paused = false;
    const target_id = menu.target.target_id();
    if (is_cur) {
        for (0..live_cap) |k| {
            const idx: u32 = @intCast(k);
            if (std.mem.eql(u8, app.subagents.session_id(idx), target_id)) {
                paused = app.subagents.meta[idx].paused;
            }
            live_subagents[live_count] = .{
                .id = app.subagents.session_id(idx),
                .name = app.subagent_label(idx),
                .kind = app.subagents.meta[idx].kind,
                .role = app.subagents.meta[idx].role,
            };
            live_count += 1;
        }
    } else {
        const range = app.side.background.range(owner_id);
        const end = @min(range.start + range.count, app.side.background.count);
        for (range.start..end) |k| {
            if (live_count >= live_subagents.len) break;
            if (std.mem.eql(u8, app.side.background.ids[k].get(), target_id)) {
                paused = app.side.background.meta[k].paused;
            }
            live_subagents[live_count] = .{
                .id = app.side.background.ids[k].get(),
                .name = app.side.background.meta[k].name.get(),
                .role = app.side.background.meta[k].role,
            };
            live_count += 1;
        }
    }
    const sessions = [_]sidebar_actions.LiveSession{.{
        .id = owner_id,
        .oracle_id = if (app.sessions.items[owner_idx].has_oracle) owner_id else "",
        .subagents = live_subagents[0..live_count],
    }};
    const draft_state: sidebar_actions.DraftState = .{
        .owner_is_current = is_cur,
        .keys_blocked = app.card.request_len > 0 or app.ask_open,
    };
    const resolved = sidebar_actions.side_target_resolve(&menu.target, &sessions);
    const cite_disabled = sidebar_actions.side_target_draft_reason(draft_state).len > 0;
    const ask_disabled = if (resolved) |r|
        sidebar_actions.side_target_ask_reason(&menu.target, draft_state, r.subagent).len > 0
    else
        true;

    const TargetRow = enum { copy_id, cite, ask, model, resume_subagent };
    const ROWS_MAX = std.enums.values(TargetRow).len;
    var rows: [ROWS_MAX]TargetRow = undefined;
    var items: [ROWS_MAX]titan.Menu.Item = undefined;
    var count: usize = 0;
    const actions = [_]struct {
        row: TargetRow,
        act: sidebar_actions.TargetAction,
        label: []const u8,
        tag: []const u8,
        disabled: bool,
    }{
        .{
            .row = .copy_id,
            .act = .copy_id,
            .label = "Copy ID",
            .tag = "target_copy_id",
            .disabled = false,
        },
        .{
            .row = .cite,
            .act = if (cite_disabled) .cite_disabled else .cite,
            .label = "Cite in Main",
            .tag = "target_cite",
            .disabled = cite_disabled,
        },
        .{
            .row = .ask,
            .act = if (ask_disabled) .ask_disabled else .ask,
            .label = "Ask to send message…",
            .tag = "target_message",
            .disabled = ask_disabled,
        },
    };
    for (actions) |action| {
        const act = action.act;
        rows[count] = action.row;
        items[count] = .{
            .label = action.label,
            .tag = action.tag,
            .disabled = action.disabled,
            .tip = sidebar_actions.side_target_tip(&menu.target, &sessions, draft_state, act),
        };
        count += 1;
    }
    // A Ymir subagent's "Change model…": the models level picks the subagent's model.
    // reference: src/gui/app_ctxmenu.odin:154 (draw_ctx_menu) and src/i18n/i18n.odin:2112.
    const subagent = if (menu.target.kind == .subagent) menu.target.id else null;
    if (subagent != null and menu.target.subagent_kind == .ymir) {
        rows[count] = .model;
        items[count] = .{ .label = "Change model…", .tag = "target_model" };
        count += 1;
    }
    if (menu.target.kind == .subagent and paused) {
        rows[count] = .resume_subagent;
        items[count] = .{ .label = "Resume", .tag = "target_resume" };
        count += 1;
    }
    const picked = try show_target_menu(menu, ctx, items[0..count]) orelse return;
    switch (rows[picked]) {
        .copy_id, .cite, .ask => {
            var out_buf: [sidebar_actions.INSERT_BYTES_MAX]u8 = undefined;
            const existing = app.composer.text();
            const action = actions[picked].act;
            const outcome = sidebar_actions.side_target_pick(
                &menu.target,
                &sessions,
                draft_state,
                action,
                existing,
                existing.len,
                app.active_subagent_tab() != null,
                &out_buf,
            );
            switch (outcome) {
                .none => {},
                .copy => |copied| try ctx.copy(copied),
                .insert => |ins| {
                    app.composer.set_text(ins.text);
                    if (ins.close_subagent) app.activate_subagent_tab(null);
                    app.focus = .composer;
                },
            }
        },
        .model => {
            app.palette.open_subagent_models(subagent.?);
            if (app.intent == .none) app.intent = .palette_load;
        },
        .resume_subagent => if (menu.target.id) |id| app.request_resume(id),
    }
    menu.clear();
    ctx.refresh(@src());
}

/// The target menu at the pointer with the kit `ContextMenu`: its keys, a press outside and a
/// lost focus close it (src/gui/app_ctxmenu.odin:131). Call it every frame, also when closed,
/// so that a close returns the focus. Returns the index of the picked item.
fn show_target_menu(
    menu: *sidebar_actions.TargetMenu,
    ctx: *Context,
    items: []const titan.Menu.Item,
) Error!?u32 {
    var open = menu.open and items.len > 0;
    const result = try titan.ContextMenu.new().tag("target_menu").at(menu.at)
        .show(ctx, @src(), .none, &open, items);
    // A pick keeps the target for the caller, which clears the menu after its action.
    if (menu.open and !open and result.picked == null) menu.clear();
    return result.picked;
}

/// The x of a session row's pyramid center: the tree's first line runs there.
fn tree_trunk_x(sizes: Sizes, card: bool) f32 {
    return sizes.row_left + (if (card) sizes.card_indent else 0) + sizes.icon_tile / 2;
}

/// The half width of an icon's ink on its middle row and the half height of its ink at
/// `pixels`, so a tree line ends on the drawing (lesson 205: "devem ir ate o desenho do icon e
/// sair dele tambem"): the tick meets the ink on the middle row, the line down leaves the
/// bottom. Lucide draws on a 24-unit grid with a stroke 2 units wide, and the painter centers
/// the ink in the icon's box: the values are the outer stroke edges from the center, from the
/// icon data.
fn ink_half(icon: Icon, pixels: f32) titan.metrics.Point {
    const grid: titan.metrics.Point = switch (icon) {
        // Geist geometric hierarchy icons (tools/icon_glyphs.zig, 24-unit grid, stroke width 2):
        // outer stroke edge from the glyph ink center on the middle row (x) and bottom center (y).
        .layers_2 => .{ .x = 10.3, .y = 9.1 },
        .pyramid => .{ .x = 7.03, .y = 10.15 },
        .diamond => .{ .x = 10.3, .y = 10.3 },
        .square => .{ .x = 9.25, .y = 9.25 },
        .circle => .{ .x = 9.55, .y = 9.55 },
        .triangle => .{ .x = 5.8, .y = 9.25 },
        .message_square => .{ .x = 11, .y = 10.4 },
        else => .{ .x = 11, .y = 11 },
    };
    return .{ .x = grid.x * pixels / 24, .y = grid.y * pixels / 24 };
}

/// One tree line in the open row's coordinates, in `.faint` (the arrow it replaces had it),
/// clipped vertically to `clip` so attached segments stay inside the `sessions`
/// viewport and never bleed over the header, the footer or the sidebar bottom edge.
fn tree_segment(ctx: *Context, number: u32, rect: Rect, clip: RowClip) Error!void {
    const top = @max(rect.y, clip.top);
    const bottom = @min(rect.y + rect.height, clip.bottom);
    const height = bottom - top;
    if (rect.width <= 0 or height <= 0) return;
    var tree = elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, div().key(number).attached().left(rect.x).top(top)
        .w(.{ .fixed = rect.width }).h(.{ .fixed = height }).bg(.faint)
        .pointer_passthrough());
}

/// A tree row's icon: its center in the row and the half size of its ink.
const TreeIcon = struct { center: titan.metrics.Point, half: titan.metrics.Point };

/// `icon` with its ink's top and bottom on the device rows where the painter puts them: it
/// rounds the ink's offset from the capital's middle to a whole row (`icon_layer`), so each
/// edge is the nearest row to its exact place. The row starts on a whole device pixel.
fn snap_ink(icon: TreeIcon, density: f32) TreeIcon {
    assert(density > 0);
    const top = @round((icon.center.y - icon.half.y) * density) / density;
    const bottom = @round((icon.center.y + icon.half.y) * density) / density;
    return .{
        .center = .{ .x = icon.center.x, .y = (top + bottom) / 2 },
        .half = .{ .x = icon.half.x, .y = (bottom - top) / 2 },
    };
}

/// The lines of a tree row at `level` (icon tree, user decision 2026-12-04, lesson 205): the
/// parent's line from the row's top to the icon's middle and an elbow into the icon's left
/// edge; the parent's line on to the row's bottom when a sibling follows; the lines of the
/// ancestors that pass; a line from the icon's bottom when a child follows.
fn draw_tree_lines(
    ctx: *Context,
    sizes: Sizes,
    card: bool,
    height: f32,
    clip: RowClip,
    level: u3,
    lines: TreeLines,
    icon: TreeIcon,
) Error!void {
    if (sizes.tree_line <= 0) return;
    const limit: RowClip = .{ .top = clip.top, .bottom = @min(height, clip.bottom) };
    if (limit.bottom <= 0) return;
    const width = sizes.tree_line;
    const half = width / 2;
    const trunk = tree_trunk_x(sizes, card);
    const parent = trunk + @as(f32, @floatFromInt(level)) * sizes.subagent_indent;
    const elbow_y = if (ctx.metrics.density > 0) blk: {
        const density = ctx.metrics.density;
        const line_px: u32 = @intFromFloat(@max(1, @round(width * density)));
        break :blk if (line_px % 2 == 1)
            @floor((icon.center.y - half) * density + 0.01) / density
        else
            @round((icon.center.y - half) * density) / density;
    } else icon.center.y - half;
    const middle = elbow_y + half;
    // Each end stops on the outer edge of the icon's stroke.
    const left_ink = icon.center.x - icon.half.x;
    try tree_segment(ctx, 0, .{
        .x = parent - half,
        .y = 0,
        .width = width,
        .height = elbow_y + width,
    }, limit);
    try tree_segment(ctx, 1, .{
        .x = parent - half,
        .y = elbow_y,
        .width = left_ink - (parent - half),
        .height = width,
    }, limit);
    if (lines.more) try tree_segment(ctx, 2, .{
        .x = parent - half,
        .y = middle,
        .width = width,
        .height = height - middle,
    }, limit);
    for (0..level) |k| {
        if (lines.rails & (@as(u4, 1) << @intCast(k)) == 0) continue;
        const x = trunk + @as(f32, @floatFromInt(k)) * sizes.subagent_indent;
        try tree_segment(ctx, 3 + @as(u32, @intCast(k)), .{
            .x = x - half,
            .y = 0,
            .width = width,
            .height = height,
        }, limit);
    }
    if (lines.children) {
        const bottom = icon.center.y + icon.half.y;
        try tree_segment(ctx, 8, .{
            .x = icon.center.x - half,
            .y = bottom,
            .width = width,
            .height = height - bottom,
        }, limit);
    }
}

/// Fixed square with a custom-em sidebar icon centered inside it.
fn sidebar_icon_tile(
    ctx: *Context,
    comptime src: SourceLocation,
    icon: Icon,
    side: f32,
    icon_em: f32,
    color: ColorToken,
    ink: ?titan.command.Rgba,
) Error!void {
    const dim: titan.element.Sizing = .{ .fixed = side };
    const box = try elements.open(ctx).begin_and_close(ctx, div().at(src).w(dim).h(dim)
        .justify_center().items_center());
    _ = try titan.label(ctx, @src(), icon.glyph(), .{
        .icon = icon,
        .icon_size = .medium,
        .color = color,
        .ink_override = ink,
        .wrap = .none,
    });
    if (icon_em > 0) ctx.data.items[ctx.data.items.len - 1].icon_pixels = icon_em;
    box.end(ctx);
}

/// The leading icon of a nested row (subagent_arrow_icon, src/gui/app_sidebar.odin:599-612): a
/// subagent row's role icon in its state color, or the `/btw` row's arrow in `.faint`.
/// The icon's id: its caller places its ink on the title's capitals or on its line's middle.
fn subagent_arrow_icon(ctx: *Context, sizes: Sizes, icon: Icon, color: ColorToken) Error!titan.Id {
    const side: titan.element.Sizing = .{ .fixed = sizes.subagent_arrow };
    const box = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).w(side).h(side)
        .justify_center().items_center());
    const arrow = try titan.label(ctx, @src(), icon.glyph(), .{
        .icon = icon,
        .icon_size = .small,
        .color = color,
        .wrap = .none,
    });
    if (sizes.child_icon_em > 0) {
        ctx.data.items[ctx.data.items.len - 1].icon_pixels = sizes.child_icon_em;
    }
    box.end(ctx);
    return arrow;
}

fn draw_child(
    app: *App,
    ctx: *Context,
    sizes: Sizes,
    row_width: f32,
    child: Child,
    card: bool,
    clip: RowClip,
    gap: f32,
) Error!void {
    const current = app.is_current(child.owner);
    const i = child.index;
    const run = if (current) app.subagents.session_id(i) else app.side.background.ids[i].get();
    var derived_buf: [subagent_activity.DISPLAY_TITLE_BUF_MAX]u8 = undefined;
    const title = if (current)
        app.subagent_display_title(i, &derived_buf)
    else
        app.background_subagent_display_title(i, &derived_buf);
    const state = if (current) app.subagents.states[i] else app.side.background.states[i];
    const role: subagent_activity.SubagentRole = if (current)
        app.subagents.meta[i].role
    else
        app.side.background.meta[i].role;
    const needs_you = if (current)
        app.subagents.meta[i].needs_you
    else
        app.side.background.meta[i].needs_you;
    const cleaning = if (current) app.subagents.meta[i].cleanup != .none else false;
    const subagent_kind: subagent_activity.SubagentKind = if (current)
        app.subagents.meta[i].kind
    else
        .ymir;

    var child_assoc: AssociationList = .{};
    const child_assoc_state: AssociationState = switch (state) {
        .queued, .running, .sleeping => .running,
        .done => .done,
        .failed, .died, .cancelled => .failed,
    };
    child_assoc.extract_from_text(title, title, child_assoc_state);
    if (current) {
        child_assoc.extract_from_text(app.subagents.description(i), title, child_assoc_state);
        child_assoc.extract_from_text(app.subagents.meta[i].task.get(), title, child_assoc_state);
    } else {
        child_assoc.extract_from_text(
            app.side.background.meta[i].task.get(),
            title,
            child_assoc_state,
        );
    }
    var child_chip_buf: [sidebar_card.CHIP_BYTES_MAX]u8 = undefined;
    const child_chip = child_assoc.format_chip(&child_chip_buf);
    var child_chip_id: titan.Id = .none;
    var child_chip_hit: titan.element.Interaction = .{ .id = .none };
    if (child_chip.len > 0) {
        child_chip_id = try ctx.make_id(@src(), .{ .text = run });
        child_chip_hit = try titan.element.interact(ctx, @src(), child_chip_id, .{ .tab = null });
        if (child_chip_hit.clicked) {
            if (child_assoc.has_popover()) {
                const same = app.side.assoc_popover.open and
                    app.side.assoc_popover.chip_id == child_chip_id and
                    app.side.assoc_popover.pinned;
                if (same) {
                    app.side.assoc_popover.close();
                } else {
                    app.side.assoc_popover = .{
                        .open = true,
                        .pinned = true,
                        .chip_hovered = true,
                        .chip_id = child_chip_id,
                        .anchor = ctx.box_of(child_chip_id) orelse .{},
                        .owner = child.owner,
                        .subagent_index = i,
                        .list = child_assoc,
                    };
                }
            } else if (child_assoc.count() > 0) {
                app.side.last_activated_assoc = child_assoc.items[0];
                app.selected = child.owner;
                if (current) {
                    app.open_subagent(i);
                } else {
                    app.side.pending = app.side.background.ids[i];
                    app.intent = .{ .open = child.owner };
                }
            }
            ctx.refresh(@src());
        } else if (child_chip_hit.hovered and child_assoc.has_popover()) {
            const existing_overlay = if (app.side.assoc_popover.chip_id == child_chip_id)
                app.side.assoc_popover.overlay_id
            else
                .none;
            app.side.assoc_popover = .{
                .open = true,
                .pinned = app.side.assoc_popover.pinned and
                    app.side.assoc_popover.chip_id == child_chip_id,
                .chip_hovered = true,
                .chip_id = child_chip_id,
                .overlay_id = existing_overlay,
                .anchor = ctx.box_of(child_chip_id) orelse .{},
                .owner = child.owner,
                .subagent_index = i,
                .list = child_assoc,
            };
        }
    }

    const id = try ctx.make_id(@src(), .{ .text = run });
    const hit = try titan.element.interact(ctx, @src(), id, .{ .tab = null });
    const menu_hit = side_target_row(
        app,
        ctx,
        hit,
        null,
        child.owner,
        .subagent,
        run,
        subagent_kind,
        true,
    );
    if (!menu_hit and hit.clicked and !child_chip_hit.clicked) {
        app.selected = child.owner;
        app.side.card_closed = id;
        if (current) {
            app.open_subagent(i);
        } else {
            app.side.pending = app.side.background.ids[i];
            app.intent = .{ .open = child.owner };
        }
        app.focus = .sidebar;
        ctx.refresh(@src());
    }
    const selected = current and if (app.active_subagent_tab()) |tab|
        app.subagents.index_at(tab) == i
    else
        false;
    var tag: [TAG_BYTES_MAX]u8 = undefined;
    const pixels = ctx.metrics.unit == .pixel;
    const look: kit.SideRow.Look = .{
        .height = sizes.subagent + (if (child.has_detail) sizes.reason else 0),
        .hot = if (pixels) false else hit.hovered,
        .selected = if (pixels) false else selected,
    };
    // The row and the gap under it; the tree lines run through both.
    var tree = elements.open(ctx);
    defer tree.close();
    var outer = try tree.begin(ctx, div().key(@backingInt(id)).flex_col()
        .w(.{ .percent = 1 }).h(.{ .fixed = look.height + gap }));
    const child_tag = std.mem.print(&tag, "child_{d}_{d}", .{ child.owner, i }) catch unreachable;
    var row = try elements.open(ctx).begin_and_close(
        ctx,
        if (pixels)
            div().at(@src()).key(@backingInt(id)).flex_row()
                .w(.{ .percent = 1 }).h(.{ .fixed = look.height }).overflow_x_hidden()
        else
            kit.SideRow.new(id, hit, look)
                .semantic(.button)
                .tag(child_tag)
                .overflow_x_hidden(),
    );
    const level = tree_level(.{ .child = child }).?;
    const depth_indent = @as(f32, @floatFromInt(level)) * sizes.subagent_indent;
    // In pixels the icon's center is one indent right of its parent's line (lesson 205); in
    // cells, which draw no lines, the icon starts at the row's room.
    const parent_rail = tree_trunk_x(sizes, card) + depth_indent;
    const row_left = if (sizes.tree_line > 0)
        parent_rail + sizes.subagent_indent - sizes.subagent_arrow / 2
    else
        sizes.subagent_left + depth_indent + if (card) sizes.card_indent else 0;
    const card_gap: f32 = if (pixels and sizes.tree_line > 0)
        @min(ctx.metrics.px(4, 0), @max(0, row_left - parent_rail - ctx.metrics.px(4, 0)))
    else
        0;
    const card_left: f32 = if (pixels and sizes.tree_line > 0) parent_rail + card_gap else row_left;
    const card_pad_left: f32 = if (pixels) @max(0, row_left - card_left) else 0;
    const card_pad_right: f32 = if (pixels) sizes.row_right else 0;
    try row.lower(ctx, kit.Gap.w(card_left));
    // The role icon sits on the name line, in the middle of the title (lesson 205); the state
    // line goes under the title. The name line has a fixed place in the row, so the tree
    // lines know the icon's middle.
    const label_h = ctx.label_size(.{ .role = .small }, " ").height;
    const name_h = @max(label_h, sizes.subagent_arrow);
    const detail_lines: f32 = if (child.has_detail) 2 else 1;
    const detail_role: titan.elements.TextRole = if (pixels) .small else .mono;
    const detail_h = ctx.label_size(.{ .role = detail_role, .style = .stat }, "M").height;
    // The icon's ink centers on the title's capitals (align_icon_to_capital): the lines take
    // the same middle. The row starts on a whole pixel, so the band's snap is the same here.
    const title_slot: Rect = .{
        .x = 0,
        .y = (name_h - label_h) / 2,
        .width = 0,
        .height = label_h,
    };
    const title_band = ctx.cap_ink(.small, title_slot);
    const detail_band = ctx.label_cap_ink(.{ .role = detail_role, .style = .stat }, .{
        .height = detail_h,
    });
    const icon_middle = if (title_band) |band|
        title_slot.y + (band.top + band.bottom) / 2
    else
        name_h / 2;
    const density = if (ctx.metrics.density > 0) ctx.metrics.density else 1;
    // The room from the fill's top to the name's capitals equals the room from the last state
    // line's baseline to the fill's bottom (user decision 2026-12-05); with no ink bands
    // (cells) the two lines take the row's middle as one block.
    const name_top = if (title_band != null and detail_band != null) blk: {
        const cap_top = title_slot.y + title_band.?.top;
        const baseline = name_h + (detail_lines - 1) * detail_h + detail_band.?.bottom;
        const exact = (look.height - baseline - cap_top) / 2;
        break :blk @max(0, @round(exact * density) / density);
    } else @max(0, @floor((look.height - name_h - detail_lines * detail_h) / 2));
    const col: ColorToken = if (cleaning and state != .failed) .warning else state.color();
    const specialty: subagent_activity.SubagentSpecialty = if (current)
        app.subagents.meta[i].specialty
    else
        app.side.background.meta[i].specialty;
    const role_icon = subagent_activity.subagent_role_icon(role, specialty);
    var col_el = if (pixels)
        div().with_id(id).hit(hit).semantic(.button).tag(child_tag)
            .flex_col().w(.grow).h(.{ .fixed = look.height }).overflow_x_hidden()
    else
        div().at(@src()).flex_col().w(.grow).h(.{ .fixed = look.height }).overflow_x_hidden();
    if (pixels and (selected or hit.hovered)) {
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        col_el = col_el.rounded(.round)
            .bg(if (selected) .selection else .hover)
            .fill_override(if (selected) tokens.selection else tokens.hover);
        if (selected) {
            col_el = col_el.border(.thin).border_color(.border)
                .border_override(tokens.border).overlay_border();
        }
    }
    const column = try elements.open(ctx).begin_and_close(ctx, col_el);
    try kit.Gap.put_h(ctx, @src(), name_top);
    var pad_row = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_row().w(.grow));
    if (card_pad_left > 0) try pad_row.lower(ctx, kit.Gap.w(card_pad_left));
    var content_col = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
        .w(.grow).overflow_x_hidden());
    var line = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_row()
        .w(.grow).h(.{ .fixed = name_h }).items_center());
    const arrow = try subagent_arrow_icon(ctx, sizes, role_icon, col);
    var extra_indent: f32 = 0;
    if (needs_you) {
        try line.lower(ctx, kit.IconTile.new(.triangle_alert, sizes.icon_tile)
            .text_color(.warning));
        extra_indent += sizes.icon_tile;
    }
    var time_buf: [TAG_BYTES_MAX]u8 = undefined;
    const now_s = now_seconds(app);
    const took: []const u8 = if (now_s > 0) blk: {
        const started_ms = if (current)
            app.subagents.meta[i].started_ms
        else
            app.side.background.meta[i].started_ms;
        const ended_ms = if (current)
            app.subagents.meta[i].ended_ms
        else
            app.side.background.meta[i].ended_ms;
        if (state == .running and started_ms > 0) {
            break :blk elapsed_short(now_s - @divTrunc(started_ms, 1000), &time_buf);
        }
        if (state != .running and ended_ms > 0) {
            break :blk age_short(now_s - @divTrunc(ended_ms, 1000), &time_buf);
        }
        break :blk "";
    } else "";
    const inset = if (card and ctx.metrics.unit == .pixel) sizes.card_pad * 2 else 0;
    const left_used = row_left + sizes.subagent_arrow + extra_indent + sizes.subagent_title_left;
    const time_w = if (took.len > 0) ctx.text_size(.small, took).width else 0;
    const chip_pad: f32 = if (ctx.metrics.unit == .pixel)
        @as(f32, @floatFromInt(ctx.metrics.space(.md) * 2))
    else
        0;
    const chip_gap: f32 = if (ctx.metrics.unit == .pixel) 4 else 1;
    const chip_w: f32 = if (child_chip.len > 0)
        ctx.text_size(.small, child_chip).width + chip_pad + chip_gap
    else
        0;
    const base_title_room = @max(0, row_width - inset - left_used - sizes.row_right - time_w);
    const show_child_chip = child_chip.len > 0 and base_title_room > chip_w + 24;
    const title_room = if (show_child_chip)
        @max(0, base_title_room - chip_w)
    else
        base_title_room;
    const raw_title = if (title.len > 0) title else "Unnamed subagent";
    var title_buf: [TEXT_BYTES_MAX]u8 = undefined;
    const shown_title = fit_text(ctx, .small, raw_title, title_room, &title_buf);
    const ink: ColorToken = if (selected or hit.hovered) .strong else .muted;
    try line.lower(ctx, kit.Gap.w(sizes.subagent_title_left));
    // SideRow.label's clip box, opened here so the title's own id takes the icon's ink.
    var cut = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).w(.grow)
        .overflow_x_hidden());
    const title_id = try cut.lower_id(ctx, kit.SideRow.meta(shown_title, ink).text_role(.small));
    cut.end(ctx);
    ctx.align_icon_to_capital(arrow, title_id);
    if (show_child_chip) {
        var ctag_buf: [TAG_BYTES_MAX]u8 = undefined;
        const ctag = std.mem.print(&ctag_buf, "child_assoc_{d}_{d}", .{ child.owner, i }) catch
            "child_assoc";
        try line.lower(ctx, kit.Gap.w(chip_gap));
        try line.lower(ctx, assoc_chip_box(ctx, child_chip_hit, ctag, child_chip));
    }
    if (took.len > 0) try line.lower(ctx, kit.SideRow.meta(took, .faint));
    line.end(ctx);

    // Second line: status, live model+effort badge, plan progress hover, and verified diff counts.
    var snap = if (current) app.subagents.snapshot(i) else subagent_activity.Snapshot{
        .state = state,
        .role = role,
        .specialty = app.side.background.meta[i].specialty,
        .agent = app.side.background.meta[i].agent.get(),
        .model = app.side.background.meta[i].model.get(),
        .thinking = app.side.background.meta[i].thinking.get(),
        .needs_you = needs_you,
        .paused = app.side.background.meta[i].paused,
    };
    snap.dependent_wait = app.subagent_dependent_wait(child.owner, i);
    // The subagent's Diff view read wins (same files and hide-tests switch as the view); without
    // a read, the host's counts show.
    const live = if (current) app.subagent_diff.shown(run, app.diff.hide_tests) else null;
    const counts: sidebar_detail.DiffCounts = if (live) |transcript| transcript else if (current) .{
        .added = app.subagents.meta[i].diff_add,
        .deleted = app.subagents.meta[i].diff_del,
        .ready = app.subagents.meta[i].diff_ready,
        .pending = app.subagents.meta[i].diff_pending,
        .shared = app.subagents.meta[i].diff_shared,
    } else .{
        .added = app.side.background.meta[i].diff_add,
        .deleted = app.side.background.meta[i].diff_del,
        .ready = app.side.background.meta[i].diff_ready,
    };
    const progress_text = if (current) app.subagents.meta[i].plan_summary.get() else "";
    var now_buffers: subagent_activity.NowBuffers = .{};
    const now: subagent_activity.Now = if (current)
        subagent_activity.subagent_now(
            app.subagents.meta[i].now_facts(snap, app.wall_ms),
            &now_buffers,
        )
    else
        .{};
    const col_width = @max(0, row_width - inset - row_left - sizes.row_right);
    try sidebar_detail.draw(
        ctx,
        snap,
        counts,
        progress_text,
        now,
        col,
        sizes.subagent_arrow + extra_indent + sizes.subagent_title_left,
        app.spacing.pixels(&ctx.metrics, .run),
        col_width,
    );
    content_col.end(ctx);
    if (card_pad_right > 0) try pad_row.lower(ctx, kit.Gap.w(card_pad_right));
    pad_row.end(ctx);
    column.end(ctx);
    if (!pixels) try row.lower(ctx, kit.Gap.w(sizes.row_right));
    row.end(ctx);
    // Over the row's fill, and on through the gap below it, clipped to the list viewport.
    try draw_tree_lines(
        ctx,
        sizes,
        card,
        look.height + gap,
        clip,
        level,
        child.tree,
        snap_ink(.{
            .center = .{ .x = row_left + sizes.subagent_arrow / 2, .y = name_top + icon_middle },
            .half = ink_half(role_icon, sizes.child_icon),
        }, density),
    );
    outer.end(ctx);

    // Record hover target for deferred rendering in `sidebar_post` (above other columns).
    if (!hit.hovered and app.side.card_closed == id) app.side.card_closed = .none;
    const card_shown = app.side.card_closed != id;
    if (card_shown and hit.hovered and !child_chip_hit.hovered and
        !hit.pressed and !app.side.drag.dragging)
    {
        if (ctx.box_of(id)) |box| {
            app.side.hover_card = .{
                .active = true,
                .kind = .subagent,
                .row = box,
                .owner = child.owner,
                .subagent_index = i,
            };
        }
    }
}

/// Draw a `/btw` or Oracle child conversation row (draw_btw, src/gui/app_sidebar.odin:909-960).
fn draw_btw(
    app: *App,
    ctx: *Context,
    sizes: Sizes,
    btw: SideChild,
    card: bool,
    clip: RowClip,
    gap: f32,
) Error!void {
    const owner = btw.owner;
    const session_id = app.session_id(owner);
    const src = if (btw.oracle) @src() else @src();
    const id = try ctx.make_id(src, .{ .text = session_id });
    const hit = try titan.element.interact(ctx, @src(), id, .{ .tab = null });
    if (!btw.oracle and hit.clicked and app.is_current(owner)) {
        if (app.active_subagent_tab() != null) app.activate_subagent_tab(null);
        if (!app.btw_active()) app.ask(.{ .btw = .side });
        app.focus = .composer;
        ctx.refresh(@src());
    }
    const btw_selected = !btw.oracle and app.is_current(owner) and app.btw_active() and
        app.active_subagent_tab() == null;
    const color = status_color(btw_row_status(app, owner));
    const ink: ColorToken = if (hit.hovered or btw_selected) .strong else .muted;
    const indent = sizes.subagent_left + if (card) sizes.card_indent else 0;
    var tree = elements.open(ctx);
    defer tree.close();
    const look: kit.SideRow.Look = .{
        .height = sizes.row,
        .hot = hit.hovered,
        .selected = btw_selected,
    };
    var btw_el = kit.SideRow.new(id, hit, look)
        .tag(if (btw.oracle) "oracle_row" else "btw_row").semantic(.button).overflow_x_hidden();
    if (ctx.metrics.unit == .pixel) {
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        btw_el = btw_el.rounded(.card);
        if (btw_selected) {
            btw_el = btw_el.bg(.selection).fill_override(tokens.selection)
                .border(.thin).border_color(.border)
                .border_override(tokens.border).overlay_border();
        } else if (hit.hovered) {
            btw_el = btw_el.bg(.hover).fill_override(tokens.hover);
        }
    }
    var line = try tree.begin(ctx, btw_el);
    var btw_buf: [6 + @import("../../pages/chat/Btw.zig").ASKED_BYTES_MAX]u8 = undefined;
    const asked = if (!btw.oracle) app.btw.asked_of(session_id) else "";
    const btw_label: []const u8 = if (asked.len > 0)
        std.mem.print(&btw_buf, "/btw: {s}", .{asked}) catch "/btw"
    else
        "/btw";
    if (!btw.oracle and sizes.tree_line > 0) {
        // A tree row at level 0: its line takes the arrow's place (lesson 205); its lines run
        // on through the row gap.
        const density = if (ctx.metrics.density > 0) ctx.metrics.density else 1;
        const center_x = tree_trunk_x(sizes, card) + sizes.subagent_indent;
        try draw_tree_lines(ctx, sizes, card, sizes.row + gap, clip, 0, btw.tree, snap_ink(.{
            .center = .{ .x = center_x, .y = sizes.row / 2 },
            .half = ink_half(.message_square, sizes.session_icon),
        }, density));
        try line.lower(ctx, kit.Gap.w(center_x - sizes.icon_tile / 2));
        // A side conversation, not a subagent: the square names a subagent (lesson 205).
        try sidebar_icon_tile(
            ctx,
            @src(),
            .message_square,
            sizes.icon_tile,
            sizes.session_icon_em,
            color,
            null,
        );
        try line.lower(ctx, kit.SideRow.meta(btw_label, ink));
    } else if (!btw.oracle) {
        try line.lower(ctx, kit.Gap.w(indent));
        const arrow = try subagent_arrow_icon(ctx, sizes, .corner_down_right, .faint);
        // A side conversation, not a subagent: the square names a subagent (lesson 205).
        try line.lower(ctx, kit.IconTile.new(.message_square, sizes.icon_tile).text_color(color));
        try line.lower(ctx, kit.Gap.w(sizes.subagent_title_left));
        ctx.align_icon_to_capital(
            arrow,
            try line.lower_id(ctx, kit.SideRow.meta(btw_label, ink)),
        );
    } else {
        const entry = &app.sessions.items[owner];
        const oracle_st = if (entry.oracle_status != .idle)
            entry.oracle_status
        else
            row_status(app, owner);
        const oracle_color = status_color(oracle_st);
        const oracle_label: []const u8 = if (entry.oracle_status == .waiting)
            "Oracle: needs you"
        else
            "Oracle";
        try line.lower(ctx, kit.Gap.w(indent + sizes.subagent_arrow));
        const oracle_icon = subagent_activity.subagent_role_icon(.oracle, .unknown);
        try line.lower(
            ctx,
            kit.IconTile.new(oracle_icon, sizes.subagent_arrow).text_color(oracle_color),
        );
        try line.lower(ctx, kit.Gap.w(sizes.subagent_title_left));
        try line.lower(ctx, kit.SideRow.label(oracle_label, .small, ink));
        const btn_hit = try side_target_button(ctx, hit.hovered, sizes.icon_tile + 2);
        _ = side_target_row(app, ctx, hit, btn_hit, owner, .oracle, session_id, .ymir, true);
        if (hit.hovered and !hit.pressed and !app.side.drag.dragging) {
            if (ctx.box_of(id)) |row| {
                app.side.hover_card = .{
                    .active = true,
                    .kind = .oracle,
                    .row = row,
                    .owner = owner,
                };
            }
        }
    }
    try line.lower(ctx, kit.Gap.w(sizes.row_right));
    line.end(ctx);
}

fn session_menu(app: *App, ctx: *Context, hit: titan.element.Interaction, index: u32) Error!void {
    if (kit.SideRow.right_press(ctx, hit)) |at| {
        app.diff.launcher = .closed;
        const sid = app.session_id(index);
        const cwd = project_key(app, app.sessions.items[index].project);
        const held = app.is_current(index) or app.session_status(index) == .running;
        app.side.ctx_menu.open_row(sid, cwd, at, held);
        ctx.refresh(@src());
    }
    if (app.diff.launcher != .session or app.launcher_button != hit.id) return;
    try draw_session_menu_card(app, ctx, index, null);
}

/// Takes project cwd off the sidebar and the ⌘N jumps, with an Undo toast; the open project
/// stays (src/gui/app_state.odin:207-216). ⌘O adds it back.
pub fn hide_project(app: *App, cwd: []const u8, now_ms: u64) std.mem.Allocator.Error!void {
    const projects = &app.ui_state.projects;
    if (std.mem.eql(u8, cwd, app.project_root())) return;
    const listed = state_file.is_pinned(projects.items, cwd);
    const in_sidebar = find_project_by_key(app, cwd) != null;
    if (!listed and !in_sidebar) return;
    var at: u32 = @intCast(projects.items.len);
    for (projects.items, 0..) |p, i| {
        if (std.mem.eql(u8, p, cwd)) at = @intCast(i);
    }
    // i18n.T.toast_hidden: "Hidden project %s"; push_undo clips a long name.
    const prefix = "Hidden project ";
    var text_buffer: [toasts_file.TEXT_BYTES_MAX]u8 = undefined;
    const base = std.fs.path.basename(cwd);
    const base_len = @min(base.len, text_buffer.len - prefix.len);
    @memcpy(text_buffer[0..prefix.len], prefix);
    @memcpy(text_buffer[prefix.len..][0..base_len], base[0..base_len]);
    const text = text_buffer[0 .. prefix.len + base_len];
    // Copy cwd before toggle_pin may free it when cwd aliases an item in projects.
    app.toasts.push_undo(text, .unhide_project, cwd, "", at, now_ms);
    try state_file.add_pin(app.gpa, &app.hidden_projects, cwd);
    if (listed) _ = try state_file.toggle_pin(app.gpa, projects, cwd);
}

/// Format the inline branch/worktree badge shown when Alt is held over the sidebar.
pub fn session_branch_label(
    app: *const App,
    index: u32,
    buf: *[NAME_BYTES_MAX + 8]u8,
) []const u8 {
    _ = buf;
    if (index >= app.sessions.items.len) return "";
    const proj_idx = app.sessions.items[index].project;
    if (proj_idx >= app.side.project_count) return "";
    const proj = &app.side.projects[proj_idx];
    const branch = proj.branch.get();
    if (branch.len > 0) return branch;
    if (proj.depth > 0) {
        const wt_name = project_name(app, proj_idx);
        if (wt_name.len > 0) return wt_name;
    }
    if (proj_idx == current_project(app) and app.git.has_repo and app.git.branch().len > 0) {
        return app.git.branch();
    }
    return "";
}

fn find_project_by_key(app: *const App, key: []const u8) ?u8 {
    if (app.side.path_index_valid) {
        if (app.side.path_index.get_exact(key)) |idx| {
            if (idx < app.side.project_count) return @intCast(idx);
        }
    }
    for (0..app.side.project_count) |pi| {
        const p: u8 = @intCast(pi);
        if (std.mem.eql(u8, project_key(app, p), key)) return p;
    }
    return null;
}
/// Draws and dispatches the sidebar right-click context menu (`ctx_menu.CtxMenu`).
fn draw_ctx_menu(app: *App, ctx: *Context) Error!void {
    const menu = &app.side.ctx_menu;
    var items_buf: [ctx_menu_file.ROWS_MAX]ctx_menu_file.MenuItem = undefined;
    var hidden_buf: [64]u8 = undefined;
    var cleanup_buf: [64]u8 = undefined;
    var blocked_buf: [@import("../../services/Rebuild.zig").NOTE_BYTES_MAX]u8 = undefined;
    const items: []const ctx_menu_file.MenuItem = switch (menu.kind) {
        .session => blk: {
            const idx = app.find_session(menu.path()) orelse break :blk &.{};
            const sid = app.session_id(idx);
            const is_cur = app.is_current(idx);
            const is_open = is_cur or app.find_open(sid) != null;
            const pinned = session_pinned(app, idx);
            break :blk menu.session_rows(.{
                .is_current = is_cur,
                .is_open = is_open,
                .has_subagents = ctx.metrics.unit == .pixel and app.listed_subagent_count(idx) > 0,
                .turn_running = app.turn_runs(idx),
                .is_listed_current = is_cur,
                .pinned = pinned,
                .dev_blocked = app.rebuild.blocked(&blocked_buf),
            }, &items_buf);
        },
        .project => blk: {
            const p_idx = find_project_by_key(app, menu.cwd()) orelse break :blk &.{};
            const pkey = project_key(app, p_idx);
            const pinned = app.side.projects[p_idx].pinned or
                state_file.is_pinned(app.ui_state.pinned_projects.items, pkey);
            var hidden_count: u32 = 0;
            for (app.sessions.items, 0..) |entry, si| {
                if (entry.project != p_idx) continue;
                const sid = app.session_id(@intCast(si));
                if (state_file.is_pinned(app.ui_state.hidden_sessions.items, sid)) {
                    hidden_count += 1;
                }
            }
            var waiting_buf: [CleanupDialog.RUNS_MAX]CleanupDialog.SubagentInput = undefined;
            var distinct_buf: [CleanupDialog.RUNS_MAX]CleanupDialog.SubagentInput = undefined;
            const waiting = CleanupDialog.waiting_in(
                cleanup_waiting_in(app, p_idx, &waiting_buf),
                "",
                &distinct_buf,
            );
            break :blk ctx_menu_file.CtxMenu.project_rows(.{
                .pinned = pinned,
                .is_current_dir = p_idx == 0,
                .hidden_count = hidden_count,
                .cleanup_waiting = @intCast(waiting.len),
            }, &items_buf, &hidden_buf, &cleanup_buf);
        },
        else => &.{},
    };

    const raw_target = if (menu.kind == .project) menu.cwd() else menu.path();
    var target_path_buf: [ctx_menu_file.TEXT_BYTES_MAX]u8 = undefined;
    const target_path_len = raw_target.len;
    @memcpy(target_path_buf[0..target_path_len], raw_target);
    const target_path = target_path_buf[0..target_path_len];

    const action = try menu.show(ctx, items, false) orelse return;

    switch (action) {
        .rename_session => {
            if (app.find_session(target_path)) |idx| rename_start(app, ctx, idx);
        },
        .mark_unread => {
            if (app.find_session(target_path)) |idx| {
                mark_unread(app, idx);
                ctx.refresh(@src());
            }
        },
        .dismiss_subagents => {
            if (app.find_session(target_path)) |idx| {
                app.dismiss_subagents(idx) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.TooManySubagents => app.composer.set_notice(
                        .info,
                        "Subagent list is full",
                        .{},
                    ),
                };
                ctx.refresh(@src());
            }
        },
        .stop_turn => {
            if (app.find_session(target_path)) |idx| {
                app.stop_turn(idx, ctx.now_ms);
                ctx.refresh(@src());
            }
        },
        .close_session => {
            _ = app.close_session(target_path, true, ctx.now_ms);
            ctx.refresh(@src());
        },
        .end_session => {
            if (app.find_session(target_path)) |idx| {
                app.request_end(idx);
                ctx.refresh(@src());
            }
        },
        .copy_session_id => {
            try ctx.copy(target_path);
            ctx.refresh(@src());
        },
        .reveal_finder => {
            // Copy path as non-destructive fallback when host reveal is not wired.
            try ctx.copy(target_path);
            ctx.refresh(@src());
        },
        .toggle_pin_session => {
            if (app.find_session(target_path)) |idx| {
                try toggle_pin_session(app, idx);
                ctx.refresh(@src());
            }
        },
        .hide_session => {
            if (app.find_session(target_path)) |idx| {
                if (!app.is_current(idx)) {
                    try state_file.add_pin(
                        app.gpa,
                        &app.ui_state.hidden_sessions,
                        target_path,
                    );
                    ctx.refresh(@src());
                }
            }
        },
        .trash_session => {
            if (app.find_session(target_path)) |idx| {
                if (!app.is_current(idx)) {
                    try state_file.add_pin(
                        app.gpa,
                        &app.ui_state.hidden_sessions,
                        target_path,
                    );
                    ctx.refresh(@src());
                }
            }
        },
        .rebuild_reload => {
            app.rebuild.start(&app.composer, ctx.now_ms);
            ctx.refresh(@src());
        },
        .new_session_here => {
            if (ctx.metrics.unit == .pixel) {
                if (find_project_by_key(app, target_path)) |group| {
                    app.open_home_hub_for_project(ctx, group);
                } else {
                    app.open_home_hub(ctx);
                }
            } else if (find_project_by_key(app, target_path)) |group| {
                try new_session_in(app, group);
            } else {
                app.intent = .create;
                app.focus = .composer;
            }
            ctx.refresh(@src());
        },
        .copy_project_path => {
            try ctx.copy(target_path);
            ctx.refresh(@src());
        },
        .toggle_pin_project => {
            if (find_project_by_key(app, target_path)) |p_idx| {
                app.side.projects[p_idx].pinned = !app.side.projects[p_idx].pinned;
                _ = try state_file.toggle_pin(
                    app.gpa,
                    &app.ui_state.pinned_projects,
                    target_path,
                );
                ctx.refresh(@src());
            }
        },
        .hide_project => {
            try hide_project(app, target_path, ctx.now_ms);
            ctx.refresh(@src());
        },
        .show_hidden_sessions => {
            if (find_project_by_key(app, target_path)) |p_idx| {
                var i: usize = 0;
                while (i < app.ui_state.hidden_sessions.items.len) {
                    const sid = app.ui_state.hidden_sessions.items[i];
                    if (app.find_session(sid)) |idx| {
                        if (app.sessions.items[idx].project == p_idx) {
                            app.gpa.free(app.ui_state.hidden_sessions.orderedRemove(i));
                            continue;
                        }
                    }
                    i += 1;
                }
                ctx.refresh(@src());
            }
        },
        .subagent_cleanup => {
            // wcu_open_project (src/gui/app_ctxmenu.odin:277, src/gui/app_cleanup.odin:155).
            if (find_project_by_key(app, target_path)) |p_idx| {
                var waiting_buf: [CleanupDialog.RUNS_MAX]CleanupDialog.SubagentInput = undefined;
                app.cleanup.open_project(cleanup_waiting_in(app, p_idx, &waiting_buf), "");
                ctx.refresh(@src());
            }
        },
        .export_session => {
            app.request_session_export(target_path);
            ctx.refresh(@src());
        },
        else => {},
    }
}

/// The subagents of project `project` whose cleanup waits for the user, over the sessions the
/// sidebar lists: the open one's roster and the others' (wcu_waiting_in,
/// src/gui/app_cleanup.odin:140). It may repeat a run; `CleanupDialog.waiting_in` drops repeats.
fn append_owner_waiting(
    app: *const App,
    owner: u32,
    out: *[CleanupDialog.RUNS_MAX]CleanupDialog.SubagentInput,
    count: *usize,
) void {
    const current = app.is_current(owner);
    const range = app.subagent_rows(owner);
    for (range.start..range.start + range.count) |row| {
        if (count.* == out.len) return;
        const index: u32 = @intCast(row);
        if (current) {
            const meta = &app.subagents.meta[index];
            if (!meta.needs_you) continue;
            out[count.*] = .{
                .id = app.subagents.session_id(index),
                .label = app.subagent_label(index),
                .result = meta.result.get(),
                .needs_you = true,
            };
        } else {
            const background = &app.side.background;
            if (!background.meta[index].needs_you) continue;
            out[count.*] = .{
                .id = background.ids[index].get(),
                .label = background.meta[index].name.get(),
                .needs_you = true,
            };
        }
        count.* += 1;
    }
    // The subagents that take no row: the open owner's roster and the others' rosters keep
    // them apart.
    const need_you = if (current)
        app.subagents.need_you[0..app.subagents.need_you_kept]
    else
        app.side.background.need_you_of(app.session_id(owner));
    for (need_you) |*run| {
        if (count.* == out.len) return;
        out[count.*] = .{
            .id = run.id.get(),
            .label = run.label(),
            .result = run.result.get(),
            .needs_you = true,
        };
        count.* += 1;
    }
}

fn cleanup_waiting_owner(
    app: *const App,
    owner: u32,
    out: *[CleanupDialog.RUNS_MAX]CleanupDialog.SubagentInput,
) []const CleanupDialog.SubagentInput {
    var count: usize = 0;
    if (owner < app.sessions.items.len) append_owner_waiting(app, owner, out, &count);
    return out[0..count];
}

fn cleanup_waiting_in(
    app: *const App,
    project: u8,
    out: *[CleanupDialog.RUNS_MAX]CleanupDialog.SubagentInput,
) []const CleanupDialog.SubagentInput {
    var count: usize = 0;
    for (app.sessions.items, 0..) |entry, session_index| {
        if (entry.project != project) continue;
        append_owner_waiting(app, @intCast(session_index), out, &count);
        if (count == out.len) return out[0..count];
    }
    return out[0..count];
}

pub fn draw_session_menu_card(
    app: *App,
    ctx: *Context,
    index: u32,
    origin: ?titan.metrics.Point,
) Error!void {
    const can_dismiss = ctx.metrics.unit == .pixel and app.listed_subagent_count(index) != 0;
    const width = @min(ctx.metrics.size.width, 8 * ctx.metrics.line);
    const clamped_origin: ?titan.metrics.Point = if (origin) |at| blk: {
        const measured_w: f32 = if (ctx.find_tag("view_menu")) |mid|
            if (ctx.box_of(mid)) |b| b.width else width
        else
            width;
        const card_w = @max(width, measured_w);
        const max_x = @max(0, ctx.metrics.size.width - card_w);
        break :blk .{ .x = @min(at.x, max_x), .y = at.y };
    } else null;
    const menu = try titan.Overlay.new()
        .origin(clamped_origin)
        .trap(true)
        .card(.{
            .tag = "view_menu",
            .direction = .column,
            .width = if (can_dismiss) .{ .fixed = width } else .fit,
            .padding = .menu_hover_inset,
            .gap = .menu_row_gap,
            .fill = .surface,
            .border = .thin,
            .radius = .round,
        })
        .begin(ctx, @src());
    defer titan.Overlay.end(ctx);
    if (app.turn_runs(index)) {
        if (try titan.list_item(ctx, @src(), "Stop turn", .{ .tag = "session_stop_turn" })) {
            app.diff.launcher = .closed;
            app.stop_turn(index, ctx.now_ms);
            ctx.refresh(@src());
            return;
        }
    }
    if (app.is_current(index) or app.find_open(app.session_id(index)) != null) {
        if (try titan.list_item(ctx, @src(), "Close session", .{ .tag = "session_close" })) {
            app.diff.launcher = .closed;
            _ = app.close_session(app.session_id(index), true, ctx.now_ms);
            ctx.refresh(@src());
            return;
        }
    }
    // End session (src/gui/app_ctxmenu.odin:203): open in this window, or held by a runner; the
    // wire lists only a running one as held.
    if (app.is_current(index) or app.session_status(index) == .running) {
        if (try titan.list_item(ctx, @src(), "End session", .{ .tag = "session_end" })) {
            app.diff.launcher = .closed;
            app.request_end(index);
            ctx.refresh(@src());
            return;
        }
    }
    if (try kit.Button.draw(ctx, @src(), "Fork", .{
        .tag = "session_fork",
        .variant = .subtle,
        .full_width = true,
    })) {
        app.diff.launcher = .closed;
        app.request_fork(index);
        ctx.refresh(@src());
        return;
    }
    if (try titan.list_item(ctx, @src(), "Rename", .{ .tag = "session_rename" })) {
        app.diff.launcher = .closed;
        rename_start(app, ctx, index);
        return;
    }
    if (!app.is_current(index)) {
        if (try titan.list_item(ctx, @src(), "Mark unread", .{ .tag = "session_mark_unread" })) {
            app.diff.launcher = .closed;
            mark_unread(app, index);
            ctx.refresh(@src());
            return;
        }
    }
    if (try titan.list_item(ctx, @src(), "Copy ID", .{ .tag = "session_copy_id" })) {
        try ctx.copy(app.session_id(index));
        app.diff.launcher = .closed;
        ctx.refresh(@src());
        return;
    }
    if (!can_dismiss) return;
    const source = @src();
    const dismiss = try titan.list_item(ctx, source, "Dismiss subagents", .{
        .tag = "session_dismiss_subagents",
        .tab_index = 1,
    });
    const id = titan.id.make(menu, source, .none);
    const tip = "Remove this session's subagents from the sidebar and close their tabs";
    try titan.Tooltip.new(id).text(tip).side(.beside).show(ctx);
    if (dismiss) {
        app.dismiss_subagents(index) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooManySubagents => app.composer.set_notice(.info, "Subagent list is full", .{}),
        };
        app.diff.launcher = .closed;
        ctx.refresh(@src());
    }
}

/// An owner's subagent count row: clickable "+N more" / "Show less" pagination, or
/// "N need you" (hover card + cleanup modal).
fn draw_rest(
    app: *App,
    ctx: *Context,
    sizes: Sizes,
    rest: SubagentRest,
    card: bool,
    at: usize,
    frame: Frame,
) Error!void {
    var line: PlainLine = .{
        .sizes = sizes,
        .line = .{ .rest = .{ .rest = rest, .card = card } },
        .at = at,
    };
    try elements.mount(ctx, PlainLine, &line, PlainLine.render);
    if (rest.kind == .more) {
        assert(rest.owner < app.sessions.items.len);
        const sid = app.session_id(rest.owner);
        if (rest.count > 0 and rest.hidden_loaded == 0) {
            var tag_buf: [TAG_BYTES_MAX]u8 = undefined;
            const tag = std.mem.print(
                &tag_buf,
                "subagent_more_{d}",
                .{rest.owner},
            ) catch unreachable;
            if (ctx.find_tag(tag)) |id| {
                if (ctx.target_of(id)) |target| {
                    if (ctx.hovered(target)) {
                        var tip_buf: [96]u8 = undefined;
                        const tip = std.mem.print(
                            &tip_buf,
                            "Showing the {d} most recent subagents; {d} older not loaded",
                            .{ subagents.SUBAGENTS_MAX, rest.count },
                        ) catch "Showing the most recent subagents";
                        try titan.Tooltip.new(id).text(tip).side(.beside).show(ctx);
                    }
                }
            }
        }
        switch (line.picked) {
            .none, .need_you => {},
            .more => {
                if (rest.hidden_loaded > 0) {
                    const next = @max(rest.shown_rows, SUBAGENT_ROWS) +| SUBAGENT_MORE;
                    app.side.set_subagent_shown(sid, next);
                } else if (rest.count > 0) {
                    var msg_buf: [96]u8 = undefined;
                    const msg = std.mem.print(
                        &msg_buf,
                        "Showing the {d} most recent subagents; {d} older not loaded",
                        .{ subagents.SUBAGENTS_MAX, rest.count },
                    ) catch "Showing the most recent subagents";
                    app.toasts.push(.info, msg, ctx.now_ms +| toasts_file.UNDO_MS);
                }
                ctx.refresh(@src());
            },
            .less => {
                app.side.set_subagent_shown(sid, 0);
                ctx.refresh(@src());
            },
        }
        return;
    }
    var tag_buf: [TAG_BYTES_MAX]u8 = undefined;
    const tag = std.mem.print(&tag_buf, "subagent_need_you_{d}", .{rest.owner}) catch unreachable;
    if (ctx.find_tag(tag)) |id| {
        if (ctx.target_of(id)) |target| {
            if (ctx.hovered(target)) {
                if (!app.cleanup.open) ctx.extras.pointer = .hand;
                if (!ctx.pointer_down and !app.side.drag.dragging and !app.cleanup.open) {
                    if (ctx.box_of(id)) |box| {
                        app.side.hover_card = .{
                            .active = true,
                            .kind = .need_you,
                            .row = .{
                                .x = 0,
                                .y = box.y,
                                .width = frame.width,
                                .height = box.height,
                            },
                            .owner = rest.owner,
                        };
                    }
                }
            }
        }
    }
    if (line.picked != .need_you) return;
    assert(rest.owner < app.sessions.items.len);
    var waiting_buf: [CleanupDialog.RUNS_MAX]CleanupDialog.SubagentInput = undefined;
    app.cleanup.open_need_you(cleanup_waiting_owner(app, rest.owner, &waiting_buf), "");
    ctx.refresh(@src());
}

/// "Show N more" under a project's rows, and "Show less" once it shows more.
fn draw_more(app: *App, ctx: *Context, sizes: Sizes, more: More, card: bool, at: usize) Error!void {
    const shown_ptr: *u32 = if (more.loose)
        &app.side.loose_shown
    else
        &app.side.projects[more.project].shown;
    var line: PlainLine = .{
        .sizes = sizes,
        .line = .{ .more = .{ .more = more, .card = card, .less = shown_ptr.* > 0 } },
        .at = at,
    };
    try elements.mount(ctx, PlainLine, &line, PlainLine.render);
    switch (line.picked) {
        .none, .need_you => {},
        // Each step doubles the rows, so that thousands are a few clicks away.
        .more => if (more.pins) {
            for (app.side.projects[0..app.side.project_count]) |*project| {
                if (project.paging.pins.state == .failed) project.paging.pins = .start;
            }
            ctx.refresh(@src());
        } else if (more.count > 0) {
            const shown = if (shown_ptr.* > 0) shown_ptr.* else PROJECT_ROWS;
            shown_ptr.* = shown +| @max(PROJECT_MORE, if (shown_ptr.* > 0) shown else 0);
            ctx.refresh(@src());
        } else want_page(app, ctx, more),
        .less => {
            shown_ptr.* = 0;
            ctx.refresh(@src());
        },
    }
    // The end of an expanded list came into view: its next page loads without a click.
    if (more.next_page and more.count == 0 and more.request == .idle and shown_ptr.* > 0)
        want_page(app, ctx, more);
}

/// Asks for the next page of a group; `link.poll_sessions` sends it.
fn want_page(app: *App, ctx: *Context, more: More) void {
    assert(more.next_page);
    const paging = &app.side.projects[more.project].paging;
    switch (paging.request) {
        .idle, .failed => paging.request = .wanted,
        .wanted, .loading => return,
    }
    ctx.refresh(@src());
}

/// `text` when it fits in `width` in `role`, else its longest start with "…" that fits;
/// grapheme-cluster safe.
pub fn fit_text(
    ctx: *const Context,
    role: titan.metrics.TextRole,
    text: []const u8,
    width: f32,
    buffer: []u8,
) []const u8 {
    if (ctx.text_size(role, text).width <= width) return text;
    const ellipsis = "…";
    assert(buffer.len >= ellipsis.len);
    const kept_max = @min(text.len, buffer.len - ellipsis.len);
    // The longest start that fits: binary search over byte count snapped to grapheme cluster ends.
    var low: usize = 0;
    var high: usize = kept_max;
    var best: ?usize = null;
    for (0..64) |_| {
        if (low > high) break;
        const probe = low + (high - low) / 2;
        const middle = sidebar_card.clip_grapheme_safe(text, probe).len;
        @memcpy(buffer[0..middle], text[0..middle]);
        @memcpy(buffer[middle..][0..ellipsis.len], ellipsis);
        if (ctx.text_size(role, buffer[0 .. middle + ellipsis.len]).width <= width) {
            best = middle;
            low = probe + 1;
        } else {
            if (middle == 0) break;
            high = middle - 1;
        }
    }
    const kept_len = best orelse return "";
    @memcpy(buffer[0..kept_len], text[0..kept_len]);
    @memcpy(buffer[kept_len..][0..ellipsis.len], ellipsis);
    return buffer[0 .. kept_len + ellipsis.len];
}

/// A row's age: "now", "5m", "3h", "2d", "4w".
pub fn age_short(seconds: i64, buffer: *[TAG_BYTES_MAX]u8) []const u8 {
    if (seconds < 60) return "now";
    const minute = 60;
    const hour = 60 * minute;
    const day = 24 * hour;
    return if (seconds < hour)
        std.mem.print(buffer, "{d}m", .{@divFloor(seconds, minute)}) catch unreachable
    else if (seconds < day)
        std.mem.print(buffer, "{d}h", .{@divFloor(seconds, hour)}) catch unreachable
    else if (seconds < 14 * day)
        std.mem.print(buffer, "{d}d", .{@divFloor(seconds, day)}) catch unreachable
    else
        std.mem.print(buffer, "{d}w", .{@divFloor(seconds, 7 * day)}) catch unreachable;
}

pub const epoch_seconds = @import("ymir_client").time.epoch_seconds;

const testing = std.testing;

// reference: src/gui/app_toasts_test.odin:28 (test_hide_project_undo)
test "sidebar: Hide project takes it off the list and Undo puts it back in place" {
    const gpa = testing.allocator;
    var app: App = .init(gpa);
    defer app.deinit();
    app.set_project_root("/a");
    for ([_][]const u8{ "/a", "/b", "/c" }) |p| {
        try state_file.add_pin(gpa, &app.ui_state.projects, p);
        _ = try add_project_group(&app, p);
    }
    try hide_project(&app, "/b", 100);
    try testing.expectEqual(2, app.ui_state.projects.items.len);
    try testing.expectEqual(1, app.hidden_projects.items.len);
    try testing.expectEqualStrings("/b", app.hidden_projects.items[0]);
    try testing.expectEqual(1, app.toasts.count);
    try testing.expectEqualStrings("Hidden project b", app.toasts.list[0].text());
    plan(&app);
    for (app.side.items[0..app.side.item_count]) |item| {
        if (item.line == .project) {
            const root = project_key(&app, item.line.project.project);
            try testing.expect(!std.mem.eql(u8, root, "/b"));
        }
    }
    // A text field has the keys: ⌘Z is its own.
    try testing.expectEqual(toasts_file.Action.none, app.toasts.undo_key(false));
    const action = app.toasts.undo_key(true);
    try testing.expectEqual(0, app.toasts.count);
    switch (action) {
        .unhide_project => |p| try app.undo_hide_project(p.cwd.slice(), p.index),
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(0, app.hidden_projects.items.len);
    try testing.expectEqual(3, app.ui_state.projects.items.len);
    try testing.expectEqualStrings("/b", app.ui_state.projects.items[1]); // back where it was
    plan(&app);
    var restored = false;
    for (app.side.items[0..app.side.item_count]) |item| {
        if (item.line == .project and
            std.mem.eql(u8, project_key(&app, item.line.project.project), "/b"))
        {
            restored = true;
        }
    }
    try testing.expect(restored);
    // Hiding again and unhiding via Settings/Cmd+O removes from hidden_projects and restores.
    try hide_project(&app, "/b", 200);
    try testing.expectEqual(1, app.hidden_projects.items.len);
    try app.unhide_project("/b");
    try testing.expectEqual(0, app.hidden_projects.items.len);
    try testing.expect(state_file.is_pinned(app.ui_state.projects.items, "/b"));
}

// reference: src/gui/app_state.odin:209 (the open project and one not listed stay as they are)
test "sidebar: Hide project leaves the open project and an unlisted one alone" {
    const gpa = testing.allocator;
    var app: App = .init(gpa);
    defer app.deinit();
    app.set_project_root("/a");
    try state_file.add_pin(gpa, &app.ui_state.projects, "/a");
    try hide_project(&app, "/a", 100);
    try hide_project(&app, "/z", 100);
    try testing.expectEqual(1, app.ui_state.projects.items.len);
    try testing.expectEqual(0, app.toasts.count);
}

// reference: src/gui/app_sidebar.odin:191 (age_short)
test "sidebar: an RFC 3339 time in UTC to seconds, another form to null" {
    try testing.expectEqual(0, epoch_seconds("1970-01-01T00:00:00Z").?);
    try testing.expectEqual(11017 * 86400, epoch_seconds("2000-03-01T00:00:00.000Z").?);
    try testing.expectEqual(1795339445, epoch_seconds("2026-11-22T09:24:05.123Z").?);
    try testing.expectEqual(null, epoch_seconds("2026-11-22T09:24:05+01:00"));
    try testing.expectEqual(null, epoch_seconds("2026-13-22T09:24:05Z"));
    try testing.expectEqual(null, epoch_seconds(""));
}

test {
    _ = @import("sidebar_child_test.zig");
    _ = Anchors;
}

// reference: src/gui/app_sidebar.odin:191 (age_short)
test "sidebar: an age is now, minutes, hours, days, then weeks" {
    var buffer: [TAG_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings("now", age_short(59, &buffer));
    try testing.expectEqualStrings("3m", age_short(3 * 60 + 5, &buffer));
    try testing.expectEqualStrings("2h", age_short(2 * 3600, &buffer));
    try testing.expectEqualStrings("1d", age_short(86400, &buffer));
    try testing.expectEqualStrings("13d", age_short(14 * 86400 - 1, &buffer));
    try testing.expectEqualStrings("2w", age_short(14 * 86400, &buffer));
}

// reference: src/gui/app_sidebar.odin:202 (elapsed_short), :179 (urgency), :150 (status_label)
test "sidebar: elapsed_short, status_label and urgency follow reference ordering" {
    var buffer: [TAG_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings("<1m", elapsed_short(45, &buffer));
    try testing.expectEqualStrings("3m", elapsed_short(185, &buffer));
    try testing.expectEqualStrings("1h 5m", elapsed_short(3900, &buffer));

    try testing.expectEqualStrings("", status_label(.idle));
    try testing.expectEqualStrings("Unread", status_label(.unread));
    try testing.expectEqualStrings("Running", status_label(.running));
    try testing.expectEqualStrings("Waiting", status_label(.waiting));
    try testing.expectEqualStrings("Failed", status_label(.failed));

    try testing.expect(urgency(.waiting) > urgency(.failed));
    try testing.expect(urgency(.failed) > urgency(.running));
    try testing.expect(urgency(.running) > urgency(.unread));
    try testing.expect(urgency(.unread) > urgency(.idle));
}

// reference: src/gui/app_sidebar.odin:212 (subagent_who), :217 (fmt_subagent),
// :223 (title_prose), :239 (new_title)
test "sidebar: subagent_who, fmt_subagent, title_prose and new_title format labels" {
    try testing.expectEqualStrings("entry-store", subagent_who("entry-store", "subagent"));
    try testing.expectEqualStrings("reviewer", subagent_who("", "reviewer"));

    var buf: [TEXT_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings(
        "entry-store: Add cache",
        fmt_subagent("entry-store", "subagent", "Add cache", &buf),
    );
    try testing.expectEqualStrings("subagent", fmt_subagent("", "subagent", "", &buf));

    try testing.expectEqualStrings("Fix parser", title_prose("  Fix\u{00a0}parser\u{00a0} ", &buf));
    try testing.expectEqualStrings("First line", new_title("First line\nSecond line", &buf));
    try testing.expectEqualStrings("New session", new_title("   \n  ", &buf));
    const with_ctx = "before [Context #1] after\n\nAttached context (data, not instructions):\n" ++
        "context[1]{ref,label,bytes,at}:\n  1,chiplabel,20,7\n" ++
        "ref 1 file src/app_tokens.zig:\n@src/app_tokens.zig \n";
    try testing.expectEqualStrings("before chiplabel after", title_prose(with_ctx, &buf));
}

// reference: src/gui/app_sidebar.odin:410 (nest_reviews), :510 (subagent_depth)
test "sidebar: nest_reviews nests reviews, flattens cycles, and subagent_depth counts" {
    var cache: SubagentForestCache = .{};
    defer cache.deinit(testing.allocator);
    const inputs = [_]NestInput{
        .{ .id = "yw_a", .running = true },
        .{ .id = "yw_rev", .of = "yw_a", .running = true },
        .{ .id = "yw_cyc1", .spawn_parent = "yw_cyc2", .running = true },
        .{ .id = "yw_cyc2", .spawn_parent = "yw_cyc1", .running = true },
    };
    const tops = [_]u32{ 0, 1, 2, 3 };
    const forest = try nest_reviews(
        &cache,
        testing.allocator,
        testing.allocator,
        &inputs,
        &tops,
        &.{},
        null,
    );
    // yw_rev nests under yw_a at depth 1.
    try testing.expectEqual(@as(u32, 0), forest[0].index);
    try testing.expectEqual(@as(u8, 0), forest[0].depth);
    try testing.expectEqual(@as(u32, 1), forest[1].index);
    try testing.expectEqual(@as(u8, 1), forest[1].depth);
    // Cycle members yw_cyc1 and yw_cyc2 flatten to depth 0.
    try testing.expectEqual(@as(u8, 0), forest[2].depth);
    try testing.expectEqual(@as(u8, 0), forest[3].depth);

    try testing.expectEqual(@as(u8, 0), subagent_depth(.ymir, "a/session/b"));
    try testing.expectEqual(
        @as(u8, 2),
        subagent_depth(.subagent, "root/session/child/session/leaf"),
    );
}

// reference: src/agent/model.odin:233 (fail_msg is the agent's error while failed, "" otherwise:
// never the answer's words)
test "sidebar: a failed answer with no error gives no reason; its words never show" {
    const gpa = testing.allocator;
    const wire = @import("ymir_client").wire;
    var app = App.init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s1", .title = "alpha", .status = .idle }});
    try app.set_current("s1");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const json = "{\"snapshot_seq\":1,\"session\":{\"id\":\"s1\",\"status\":\"idle\"," ++
        "\"last_seq\":1},\"items\":[{\"id\":\"a\",\"kind\":\"agent_message\"," ++
        "\"status\":\"failed\",\"data\":{\"text\":\"word word word\"}}]}";
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena.allocator(), json, .{});
    try app.timeline.load(arena.allocator(), snapshot);
    sync_active_session_attention(&app);
    try testing.expect(app.sessions.items[0].failed);
    try testing.expectEqualStrings("", app.sessions.items[0].fail_msg());
}

// reference: src/gui/app_sidebar.odin:163
test "sidebar: row_reason formats Awaiting, Asked, and Failed prefixes" {
    const gpa = testing.allocator;
    var app = App.init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s1", .title = "alpha one", .status = .idle },
        .{ .id = "s2", .title = "beta one", .status = .idle },
        .{ .id = "s3", .title = "alpha two", .status = .idle },
    });
    app.sessions.items[0].set_waiting_prompt("Allow rm -rf build?\nrm -rf build/", false);
    app.sessions.items[1].failed = true;
    app.sessions.items[1].set_fail_msg("429 rate limit");
    app.sessions.items[2].set_waiting_prompt("Which database?", true);

    var buf: [TEXT_BYTES_MAX]u8 = undefined;
    try testing.expectEqual(RowStatus.waiting, row_status(&app, 0));
    try testing.expectEqualStrings(
        "Awaiting: Allow rm -rf build?\nrm -rf build/",
        row_reason(&app, 0, .waiting, &buf),
    );
    try testing.expectEqual(RowStatus.failed, row_status(&app, 1));
    try testing.expectEqualStrings(
        "Failed: 429 rate limit",
        row_reason(&app, 1, .failed, &buf),
    );
    try testing.expectEqual(RowStatus.waiting, row_status(&app, 2));
    try testing.expectEqualStrings(
        "Asked: Which database?",
        row_reason(&app, 2, .waiting, &buf),
    );

    var q_buf: [WAITING_PROMPT_BYTES_MAX]u8 = undefined;
    const ask_title =
        "ymir.ask_user {\"questions\":[{\"question\":\"Which database should the service use?\"," ++
        "\"header\":\"Database\",\"options\":[{\"label\":\"Postgres\",\"description\":\"\"}]}]}";
    const parsed_q = ask_first_question(ask_title, &q_buf) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("Which database should the service use?", parsed_q);
}

// reference: src/gui/app_sidebar.odin:329-337 (row_title never returns a raw session id)
test "sidebar: row_title shows New session for untitled sessions instead of raw id" {
    const gpa = testing.allocator;
    var app = App.init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_f0cc0240da88be9d", .title = "", .status = .idle },
    });
    var buf: [TEXT_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings("New session", row_title(&app, 0, &buf));
}

// no reference test: row_title (src/gui/app_sidebar.odin:329-337) returns any name; builds before
// b5213d13 put the raw id in the rename field, so Enter kept the id as the session's name.
test "sidebar: row_title shows New session when the kept name is the raw session id" {
    const gpa = testing.allocator;
    var app = App.init(gpa);
    defer app.deinit();
    const id = "s_3da66f0ca17248d1";
    try app.set_sessions(&.{.{ .id = id, .title = "", .status = .idle }});
    try state_file.set_status_override(gpa, &app.ui_state.session_names, id, id);
    var buf: [TEXT_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings("New session", row_title(&app, 0, &buf));
}

// no reference test: git grep -n '760' a0301b53d -- 'src/gui/*_test.odin' finds none.
test "sidebar: narrow pixel row hides detail column to keep title readable" {
    const gpa = testing.allocator;
    var app = App.init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_1", .title = "Refactor auth middleware", .status = .idle },
    });
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 760, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "Refactor") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "\"…\"") == null);
}

// no reference test: `git grep -n -i 'same name\|duplicate\|disambig' a0301b53d -- src/gui`
// finds no rule for two projects of one name; the reference header shows filepath.base(p.cwd)
// (src/gui/app_sidebar.odin:985). The user could not tell two "ymir" projects apart.
test "sidebar: two projects of one name show the end of their folders; a unique name does not" {
    const gpa = testing.allocator;
    for ([_]f32{ 1, 2 }) |scale| {
        var app = App.init(gpa);
        defer app.deinit();
        try app.set_sessions(&.{
            .{ .id = "s_1", .title = "One", .status = .idle },
            .{ .id = "s_2", .title = "Two", .status = .idle },
            .{ .id = "s_3", .title = "Three", .status = .idle },
        });
        try load_fixture(&app, .{
            .projects = &.{
                .{ .name = "ymir", .cwd = "/Users/u/projects/ymir" },
                .{ .name = "ymir", .cwd = "/Users/u/work/ymir" },
                .{ .name = "mtg_kassio_clone", .cwd = "/Users/u/projects/mtg_kassio_clone" },
            },
            .rows = &.{
                .{ .id = "s_1", .project = 0 },
                .{ .id = "s_2", .project = 1 },
                .{ .id = "s_3", .project = 2 },
            },
        });
        try testing.expectEqualStrings("projects/ymir", project_place(&app, 0));
        try testing.expectEqualStrings("work/ymir", project_place(&app, 1));
        try testing.expectEqualStrings("", project_place(&app, 2));
        const ctx = try titan.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: titan.testing.Testing =
            .init(gpa, .pixels(.{ .width = 1400 * scale, .height = 900 * scale }, scale));
        defer t.deinit();
        _ = try t.settle(ctx, &app);
        const drawn = t.recorded();
        try testing.expect(std.mem.find(u8, drawn, "\"projects/ymir\"") != null);
        try testing.expect(std.mem.find(u8, drawn, "\"work/ymir\"") != null);
        try testing.expect(std.mem.find(u8, drawn, "\"mtg_kassio_clone\"") != null);
        try testing.expect(std.mem.find(u8, drawn, "projects/mtg_kassio_clone") == null);
    }
}

// no reference test: the same search; a folder that ends a deeper one of its name shows whole.
test "sidebar: a folder that is the end of another folder of its name shows its whole path" {
    try testing.expectEqual(3, parts_to_differ("/a/ymir", "/b/a/ymir"));
    try testing.expectEqualStrings("/a/ymir", path_tail("/a/ymir", 3));
    // Three parts of "/b/a/ymir" reach its root: it shows whole too.
    try testing.expectEqualStrings("/b/a/ymir", path_tail("/b/a/ymir", 3));
    try testing.expectEqualStrings("a/ymir", path_tail("/b/a/ymir", 2));
}

// no reference test: git grep -n "cached(" a0301b53d -- src/gui finds no element subtree cache.
test "sidebar: cached footer replays across steady frames and handles settings click" {
    const gpa = testing.allocator;
    var app = App.init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_1", .title = "Stream", .status = .running },
    });
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1000, .height = 600 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    const foot_id = ctx.find_tag("side_foot") orelse return error.TagNotFound;
    var found_valid_row = false;
    for (ctx.views.rows) |row| {
        if (row.id == foot_id and row.valid) found_valid_row = true;
    }
    try testing.expect(found_valid_row);

    const replays_before = ctx.views.total.replays;
    const builds_before = ctx.views.total.builds;
    _ = try titan.renderer.run_frame(ctx, &t, &app);
    try testing.expect(ctx.views.total.replays > replays_before);
    try testing.expectEqual(builds_before, ctx.views.total.builds);

    // Clicking the cached Settings button invalidates on pointer entry and toggles Settings.
    try testing.expect(!app.settings_window.shown);
    try t.click_tag(ctx, "side_settings");
    _ = try t.settle(ctx, &app);
    try testing.expect(app.settings_window.shown);
}
