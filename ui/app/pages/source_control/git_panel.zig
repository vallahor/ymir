//! Native Git (and colocated Jujutsu `jj`) right-pane panel: toolbar (branch, ahead/behind,
//! Fetch / Pull / Push), paused-operation & conflict banner, 5 tabs (`Status`, `Files`/`Changes`,
//! `Branches`/`Bookmarks`, `Commits`/`Log`, `Stash`/`Operations`), inline stage/unstage/discard
//! per file & hunk, commit composer (message, Amend, Commit, Push, Undo), confirmation strip,
//! keyboard navigation (`1`-`5`, `j`/`k`, `Space`, `Enter`, `d`, `s`, `c`, `y`, `Esc`), and
//! per-session `view_keep` state preservation.
//!
//! Reference layout and labels: `src/gui/app_git_panel.odin`, `src/gui/app_git_tabs.odin`,
//! `src/gui/app_branches.odin`, `src/gui/app_commits.odin`, and `src/gui/app_panel_keep.odin`
//! at `a0301b53d`.

const std = @import("std");
const titan = @import("titan");
const elements = titan.elements;
const div = elements.div;
const kit = titan.components;
const ymir_client = @import("ymir_client");
const jj_panel = @import("jj_panel.zig");
const status_pill = @import("../diff/status_pill.zig");

const wire = ymir_client.wire;
const Allocator = std.mem.Allocator;
const Context = titan.Context;
const Icon = titan.command.Icon;
const ColorToken = titan.command.ColorToken;
const assert = std.debug.assert;

pub const Error = titan.context.Error;

pub const MSG_BYTES_MAX: usize = 1024;
pub const INPUT_BYTES_MAX: usize = 256;
pub const CONFIRM_REF_BYTES_MAX: usize = 256;
pub const OPEN_KEYS_MAX: usize = 64;

/// Tabs of the Git panel (`src/gui/app_git_tabs.odin:36`).
pub const Tab = enum(u8) {
    status,
    files,
    branches,
    commits,
    stash,
    worktrees,

    /// Exact tab label for Git vs colocated jj (`src/gui/app_git_tabs.odin:441-460`).
    pub fn label(tab: Tab, is_jj: bool) []const u8 {
        if (is_jj) {
            return switch (tab) {
                .status => "Status",
                .files => "Changes",
                .branches => "Bookmarks",
                .commits => "Log",
                .stash => "Operations",
                .worktrees => "Worktrees",
            };
        }
        return switch (tab) {
            .status => "Status",
            .files => "Files",
            .branches => "Branches",
            .commits => "Commits",
            .stash => "Stash",
            .worktrees => "Worktrees",
        };
    }

    pub fn from_digit(ch: u8) ?Tab {
        return switch (ch) {
            '1' => .status,
            '2' => .files,
            '3' => .branches,
            '4' => .commits,
            '5' => .stash,
            '6' => .worktrees,
            else => null,
        };
    }
};

/// Active confirmation strip prompt (`src/gui/app_git_tabs.odin:78`).
pub const Confirm = enum(u8) {
    none,
    delete_branch,
    drop_stash,
    reset_hard,
    abandon,
    remove_tree,
    force_remove_tree,
    merge_worktree,
    discard_file,
    discard_all,
};
/// Paused Git or jj conflict state (`src/gui/app_commits.odin:262-268`).
pub const OpState = enum(u8) {
    none,
    merging,
    rebasing,
    cherry_picking,
    jj_conflict,

    pub fn banner_title(op: OpState) []const u8 {
        return switch (op) {
            .none => "",
            .merging => "Merge in progress",
            .rebasing => "Rebase in progress",
            .cherry_picking => "Cherry-pick in progress",
            .jj_conflict => jj_panel.Strings.conflict_banner,
        };
    }
};

/// Stash creation checkboxes (`src/gui/app_git_tabs.odin:80`).
pub const StashFlags = bitpack struct(u8) {
    untracked: bool = true,
    staged: bool = false,
    keep: bool = false,
    _pad: u5 = 0,
};

/// A single hunk in an inline file diff.
pub const Hunk = struct {
    header: []const u8,
    preview: []const u8 = "",
    staged: bool = false,
};

/// A changed file in the staged or working tree (`src/gui/app_git_panel.odin:24-30`).
pub const FileEntry = struct {
    path: []const u8,
    from: []const u8 = "",
    status: wire.VcsFileStatus = .modified,
    add: u32 = 0,
    del: u32 = 0,
    staged: bool = false,
    working: bool = false,
    hunks: []const Hunk = &.{},
};

const LineKind = enum(u8) {
    status_header,
    status_file,
    status_tail,
    staged_header,
    staged_file,
    changes_header,
    working_file,
};

/// A line of the Status or the Files tab. A file line has its index in `Panel.files`.
const Line = union(LineKind) {
    status_header,
    status_file: u32,
    status_tail,
    staged_header,
    staged_file: u32,
    changes_header,
    working_file: u32,

    /// The id stays with the file when the list scrolls.
    fn id(line: Line, tab: titan.Id) titan.Id {
        const kinds = @typeInfo(LineKind).@"enum".field_names.len;
        const kind: usize = @backingInt(std.meta.activeTag(line));
        const index: usize = switch (line) {
            .status_file, .staged_file, .working_file => |idx| idx,
            .status_header, .status_tail, .staged_header, .changes_header => 0,
        };
        return titan.id.make(tab, @src(), .{ .number = index * kinds + kind });
    }
};

/// The heights of the lines of a tab, for one frame. Each one includes the gap under it.
const Lines = struct {
    panel: *const Panel,
    tab: Tab,
    tab_id: titan.Id,
    gap: f32,

    fn height_of(context: *const anyopaque, ctx: *const Context, at: u32) f32 {
        const lines: *const Lines = @ptrCast(@alignCast(context));
        const line = lines.panel.line_at(lines.tab, at);
        if (lines.panel.shows_hunks(line)) {
            if (ctx.box_of(line.id(lines.tab_id))) |box| return box.height + lines.gap;
        }
        return lines.known(ctx, line) + lines.gap;
    }

    fn known(lines: *const Lines, ctx: *const Context, kind: LineKind) f32 {
        const height = lines.panel.line_heights.get(kind);
        return if (height > 0) height else ctx.metrics.control_height(.compact);
    }
};

/// Input stat record used to build the merged Status file list (`gp_files`).
pub const StatInput = struct {
    path: []const u8,
    from: []const u8 = "",
    status: wire.VcsFileStatus = .modified,
    add: u32 = 0,
    del: u32 = 0,
};

/// A local or remote branch (`src/gui/app_git_tabs.odin:1103`).
pub const BranchEntry = struct {
    name: []const u8,
    remote: bool = false,
    current: bool = false,
    ahead: u32 = 0,
    behind: u32 = 0,
};

/// A commit in history (`src/gui/app_git_tabs.odin:1260`).
pub const CommitEntry = struct {
    hash: []const u8,
    short: []const u8,
    subject: []const u8,
    author: []const u8 = "",
    age: []const u8 = "",
    is_head: bool = false,
    has_conflict: bool = false,
};

/// A stash entry (`src/gui/app_git_tabs.odin:1455`).
pub const StashEntry = struct {
    ref: []const u8,
    message: []const u8,
    age: []const u8 = "",
};

/// A git worktree entry (`src/gui/app_git_panel.odin`).
pub const WorktreeEntry = struct {
    path: []const u8,
    branch: []const u8,
    head: []const u8 = "",
    is_current: bool = false,
    is_main: bool = false,
    dirty: bool = false,
    ahead: u32 = 0,
    behind: u32 = 0,
    detached: bool = false,
};
/// Agent prompt presets from the Status tab (`src/gui/app_git_panel.odin:300-350`).
pub const AgentAsk = enum(u8) {
    commit,
    review,
    merge,
    rebase,
    resolve,
};

/// Reset mode for commits (`src/gui/app_git_tabs.odin:1360`).
pub const ResetMode = enum(u8) {
    soft,
    mixed,
    hard,
};

/// Action emitted by user interaction in the Git panel.
pub const Action = union(enum) {
    stage_file: []const u8,
    unstage_file: []const u8,
    stage_all,
    unstage_all,
    stage_hunk: struct { path: []const u8, hunk: u32 },
    unstage_hunk: struct { path: []const u8, hunk: u32 },
    discard_file: []const u8,
    discard_hunk: struct { path: []const u8, hunk: u32 },
    discard_all,
    commit: struct { message: []const u8, amend: bool },
    undo_commit,
    fetch,
    pull,
    push,
    checkout_branch: []const u8,
    create_branch: []const u8,
    delete_branch: []const u8,
    rename_branch: struct { old_name: []const u8, new_name: []const u8 },
    merge_branch: []const u8,
    rebase_branch: []const u8,
    cherry_pick: []const u8,
    revert_commit: []const u8,
    reset_commit: struct { hash: []const u8, mode: ResetMode },
    stash_create: struct { message: []const u8, flags: StashFlags },
    stash_apply: []const u8,
    stash_pop: []const u8,
    stash_drop: []const u8,
    open_worktree: []const u8,
    merge_worktree: struct { branch: []const u8, remove_after: bool = false },
    remove_worktree: struct { path: []const u8, force: bool = false },
    refresh_worktrees,
    ask_agent: AgentAsk,
    op_continue,
    op_abort,
    copy_text: []const u8,
    jj: jj_panel.Action,
};

/// Exact strings matching `src/i18n/i18n.odin` at `a0301b53d`.
pub const Strings = struct {
    pub const no_repo = "Not a git repository";
    pub const no_repo_text = "Open a project in a git (or jj) repository to stage, commit and manage branches here.";
    pub const changes = "Changes";
    pub const no_changes = "No uncommitted changes";
    pub const stage_all = "Stage all";
    pub const unstage_all = "Unstage all";
    pub const discard_all = "Discard all";
    pub const stage = "Stage";
    pub const unstage = "Unstage";
    pub const discard = "Discard";
    pub const stage_hunk = "Stage hunk";
    pub const unstage_hunk = "Unstage hunk";
    pub const ask_agent = "Ask the agent";
    pub const ag_commit = "Commit";
    pub const ag_review = "Review";
    pub const ag_merge = "Merge…";
    pub const ag_rebase = "Rebase…";
    pub const ag_resolve = "Resolve with agent";
    pub const msg_hint = "Commit message";
    pub const amend = "Amend";
    pub const commit = "Commit";
    pub const commit_1 = "Commit 1 file";
    pub const push = "Push";
    pub const pull = "Pull";
    pub const fetch = "Fetch";
    pub const undo = "Undo";
    pub const need_msg = "Write a commit message first";
    pub const nothing_staged = "Stage changes to commit";
    pub const new_branch_hint = "New branch from here…";
    pub const create = "Create";
    pub const local = "Local";
    pub const remote = "Remote";
    pub const no_branches = "No local branches";
    pub const checkout = "Checkout";
    pub const rename = "Rename";
    pub const delete = "Delete";
    pub const copy_name = "Copy name";
    pub const copy_hash = "Copy hash";
    pub const worktrees = "Worktrees";
    pub const no_worktrees = "No worktrees";
    pub const no_worktrees_text =
        "Create a worktree from the start view to work on multiple branches in parallel.";
    pub const open_worktree = "Open";
    pub const merge_worktree = "Merge";
    pub const merge_and_remove = "Merge & remove";
    pub const remove = "Remove";
    pub const force_remove = "Force remove";
    pub const refresh = "Refresh";
    pub const history = "History";
    pub const no_commits = "No commits";
    pub const cherry_pick = "Cherry-pick";
    pub const revert = "Revert";
    pub const reset_soft = "Reset soft";
    pub const reset_mixed = "Reset mixed";
    pub const reset_hard = "Reset hard";
    pub const stash_btn = "Stash";
    pub const stash_msg = "A message for the stash (optional)";
    pub const opt_untracked = "Untracked files";
    pub const opt_staged = "Staged only";
    pub const opt_keep = "Keep index";
    pub const no_stashes = "No stashes";
    pub const apply = "Apply";
    pub const pop = "Pop";
    pub const drop = "Drop";
    pub const cancel = "Cancel";
    pub const op_continue = "Continue";
    pub const op_abort = "Abort";
    pub const keys_git =
        "j/k move · Enter open · Space stage / checkout / apply · " ++
        "d discard / delete / drop · s stash · c commit · y copy · 1–6 tabs · Esc";
    pub const keys_jj =
        "j/k move · Enter open · Space split / new on · " ++
        "d discard / abandon · c describe · y copy · 1–6 tabs · Esc";
};

/// Per-session preserved Git panel state (`src/gui/app_git_tabs.odin:130-177`, `view_keep.txt`).
pub const Keep = struct {
    seen: bool = false,
    tab: Tab = .status,
    scroll: [6]f32 = .{ 0, 0, 0, 0, 0, 0 },
    commit_msg_bytes: [MSG_BYTES_MAX]u8 = undefined,
    commit_msg_len: u32 = 0,
    amend: bool = false,
    open_hashes: [OPEN_KEYS_MAX]u64 = undefined,
    open_hashes_len: u8 = 0,

    pub fn clear(k: *Keep) void {
        k.* = .{};
    }
};

/// Merges staged and working stat streams by path, sorted lexicographically by path.
/// reference: src/gui/app_git_panel.odin:35-60 (gp_files)
pub fn merge_files(
    gpa: Allocator,
    staged: []const StatInput,
    working: []const StatInput,
    is_jj: bool,
) Allocator.Error![]FileEntry {
    var list: std.ArrayList(FileEntry) = .empty;
    errdefer list.deinit(gpa);

    if (!is_jj) {
        for (staged) |s| {
            const idx = find_file_index(list.items, s.path) orelse blk: {
                try list.append(gpa, .{
                    .path = s.path,
                    .from = s.from,
                    .status = s.status,
                    .add = s.add,
                    .del = s.del,
                    .staged = true,
                    .working = false,
                });
                break :blk list.items.len - 1;
            };
            list.items[idx].staged = true;
            list.items[idx].status = s.status;
            list.items[idx].add = s.add;
            list.items[idx].del = s.del;
            list.items[idx].from = s.from;
        }
    }

    for (working) |s| {
        if (find_file_index(list.items, s.path)) |idx| {
            if (!list.items[idx].staged) list.items[idx].status = s.status;
            list.items[idx].add += s.add;
            list.items[idx].del += s.del;
            list.items[idx].working = true;
        } else {
            try list.append(gpa, .{
                .path = s.path,
                .from = s.from,
                .status = s.status,
                .add = s.add,
                .del = s.del,
                .staged = false,
                .working = true,
            });
        }
    }

    std.sort.pdq(FileEntry, list.items, {}, struct {
        fn less(_: void, a: FileEntry, b: FileEntry) bool {
            return std.mem.order(u8, a.path, b.path) == .lt;
        }
    }.less);

    return list.toOwnedSlice(gpa);
}

fn find_file_index(items: []const FileEntry, path: []const u8) ?usize {
    for (items, 0..) |it, i| {
        if (std.mem.eql(u8, it.path, path)) return i;
    }
    return null;
}

/// Native Git & colocated Jujutsu panel.
pub const Panel = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    /// The rows before the last `receive`: an action of the last frame can still name one.
    last_arena: std.heap.ArenaAllocator,
    /// The panel shows a state that the server has not answered for yet.
    refresh_wanted: bool = false,
    /// The session (a hash of its id) that the rows belong to.
    session_key: u64 = 0,
    has_repo: bool = false,
    is_jj: bool = false,
    busy: bool = false,
    loading: bool = false,
    tab: Tab = .status,
    /// Current branch name (empty if detached or no repo).
    branch_bytes: [128]u8 = undefined,
    branch_len: u8 = 0,
    detached: bool = false,
    ahead: u32 = 0,
    behind: u32 = 0,
    has_upstream: bool = false,
    op_state: OpState = .none,
    unmerged_count: u32 = 0,

    /// Merged file list (`Status` and `Files` tabs).
    files: std.ArrayList(FileEntry) = .empty,
    /// Local & remote branches (`Branches` tab).
    branches: std.ArrayList(BranchEntry) = .empty,
    /// Worktrees (`Worktrees` tab).
    worktrees: std.ArrayList(WorktreeEntry) = .empty,
    worktrees_refresh_wanted: bool = false,
    /// Commit history (`Status` preview and `Commits`/`Log` tab).
    commits: std.ArrayList(CommitEntry) = .empty,
    /// The host left files out of `files`.
    has_more_files: bool = false,
    has_more_commits: bool = false,
    stashes: std.ArrayList(StashEntry) = .empty,

    /// Expanded row keys (`"p|<path>"`, `"b|<name>"`, `"c|<hash>"`, `"z|<ref>"`).
    open_hashes: [OPEN_KEYS_MAX]u64 = undefined,
    open_hashes_len: u8 = 0,

    /// Commit composer state.
    commit_msg_bytes: [MSG_BYTES_MAX]u8 = undefined,
    commit_msg_len: u32 = 0,
    amend: bool = false,
    can_undo_commit: bool = false,

    /// Branches tab new-branch input.
    new_branch_bytes: [INPUT_BYTES_MAX]u8 = undefined,
    new_branch_len: u32 = 0,

    /// Stash tab message & flags.
    stash_msg_bytes: [INPUT_BYTES_MAX]u8 = undefined,
    stash_msg_len: u32 = 0,
    stash_flags: StashFlags = .{},

    /// Confirmation strip state.
    confirm: Confirm = .none,
    confirm_ref_bytes: [CONFIRM_REF_BYTES_MAX]u8 = undefined,
    confirm_ref_len: u16 = 0,

    /// The files of the staged and of the working section: indices in `files`.
    staged_rows: std.ArrayList(u32) = .empty,
    working_rows: std.ArrayList(u32) = .empty,

    /// Keyboard selection: a file row of the active tab, in the order on the screen.
    cursor: u32 = 0,
    /// The list keeps the cursor in view until the wheel moves it.
    cursor_active: bool = false,
    /// The first line in view of each tab; the fraction is the part of it above the view.
    scroll: [6]f32 = .{ 0, 0, 0, 0, 0, 0 },
    wheel_remainder: f32 = 0,
    vbar_grab: f32 = 0,
    /// The focus of the last frame: a control that takes it by Tab scrolls into view.
    focus_seen: titan.Id = .none,
    body_height: f32 = 0,
    /// The last drawn height of each kind of line; 0: not drawn yet.
    line_heights: std.enums.EnumArray(LineKind, f32) = .initFill(0),
    keyboard_focused: bool = false,
    /// Colocated Jujutsu sub-state.
    jj: jj_panel.State,

    /// Pending action to be dispatched by `app.zig`.
    pending_action: ?Action = null,
    /// Validation / feedback toast text.
    last_toast: ?[]const u8 = null,

    pub fn init(gpa: Allocator) Panel {
        return .{
            .gpa = gpa,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .last_arena = std.heap.ArenaAllocator.init(gpa),
            .jj = jj_panel.State.init(gpa),
        };
    }

    pub fn deinit(panel: *Panel) void {
        panel.files.deinit(panel.gpa);
        panel.staged_rows.deinit(panel.gpa);
        panel.working_rows.deinit(panel.gpa);
        panel.branches.deinit(panel.gpa);
        panel.worktrees.deinit(panel.gpa);
        panel.commits.deinit(panel.gpa);
        panel.stashes.deinit(panel.gpa);
        panel.jj.deinit();
        panel.arena.deinit();
        panel.last_arena.deinit();
    }

    pub fn branch(panel: *const Panel) []const u8 {
        return panel.branch_bytes[0..panel.branch_len];
    }

    pub fn set_branch(panel: *Panel, name: []const u8, detached: bool, ahead: u32, behind: u32, has_upstream: bool) void {
        const n = @min(name.len, panel.branch_bytes.len);
        @memcpy(panel.branch_bytes[0..n], name[0..n]);
        panel.branch_len = @intCast(n);
        panel.detached = detached;
        panel.ahead = ahead;
        panel.behind = behind;
        panel.has_upstream = has_upstream;
        panel.has_repo = true;
    }

    pub fn commit_msg(panel: *const Panel) []const u8 {
        return panel.commit_msg_bytes[0..panel.commit_msg_len];
    }

    /// Shows the repository of `session`: another session's rows go away and a read is due.
    pub fn sync_session(panel: *Panel, session: []const u8) void {
        const key = std.hash.Wyhash.hash(0, session);
        if (panel.session_key == key) return;
        if (panel.session_key != 0) {
            panel.clear_files();
            panel.cursor = 0;
            panel.cursor_active = false;
            panel.branches.clearRetainingCapacity();
            panel.commits.clearRetainingCapacity();
            panel.stashes.clearRetainingCapacity();
            panel.has_repo = false;
            panel.op_state = .none;
            panel.clear_confirm();
        }
        panel.session_key = key;
        panel.loading = panel.files.items.len == 0;
        panel.refresh_wanted = true;
    }

    /// Takes the answer of `x-ymir/git/panel`.
    pub fn receive(panel: *Panel, result: *const wire.XGitPanelResult) Allocator.Error!void {
        panel.loading = false;
        const kept = try panel.gpa.dupe(WorktreeEntry, panel.worktrees.items);
        defer panel.gpa.free(kept);
        std.mem.swap(std.heap.ArenaAllocator, &panel.arena, &panel.last_arena);
        _ = panel.arena.reset(.retain_capacity);
        try panel.set_worktrees(kept);

        var scratch: std.heap.ArenaAllocator = .init(panel.gpa);
        defer scratch.deinit();
        const files = try scratch.allocator().alloc(FileEntry, result.files.len);
        panel.unmerged_count = 0;
        for (files, result.files) |*to, from| {
            to.* = .{
                .path = from.path,
                .from = from.from,
                .status = from.status,
                .add = from.added,
                .del = from.removed,
                .staged = from.staged,
                .working = from.working,
            };
            if (from.conflicted) panel.unmerged_count += 1;
        }
        const branches = try scratch.allocator().alloc(BranchEntry, result.branches.len);
        for (branches, result.branches) |*to, from| to.* = .{
            .name = from.name,
            .remote = from.remote,
            .current = from.current,
            .ahead = from.ahead,
            .behind = from.behind,
        };
        const commits = try scratch.allocator().alloc(CommitEntry, result.commits.len);
        for (commits, result.commits, 0..) |*to, from, index| to.* = .{
            .hash = from.hash,
            .short = from.short,
            .subject = from.subject,
            .author = from.author,
            .age = from.age,
            .is_head = index == 0,
        };
        const stashes = try scratch.allocator().alloc(StashEntry, result.stashes.len);
        for (stashes, result.stashes) |*to, from| to.* = .{
            .ref = from.ref,
            .message = from.message,
            .age = from.age,
        };
        try panel.set_files(files);
        panel.has_more_files = result.more_files;
        try panel.set_branches(branches);
        try panel.set_commits(commits, result.more_commits);
        try panel.set_stashes(stashes);
        panel.set_branch(
            result.branch,
            result.detached,
            result.ahead,
            result.behind,
            result.upstream,
        );
        panel.has_repo = result.repo;
        // Undo takes back a commit that no remote has.
        panel.can_undo_commit = result.commits.len > 1 and (result.ahead > 0 or !result.upstream);
        panel.op_state = switch (result.paused) {
            .none => .none,
            .merge => .merging,
            .rebase => .rebasing,
            .cherry_pick, .revert => .cherry_picking,
        };
    }

    pub fn set_commit_msg(panel: *Panel, msg: []const u8) void {
        const n = @min(msg.len, panel.commit_msg_bytes.len);
        @memcpy(panel.commit_msg_bytes[0..n], msg[0..n]);
        panel.commit_msg_len = @intCast(n);
    }

    pub fn confirm_ref(panel: *const Panel) []const u8 {
        return panel.confirm_ref_bytes[0..panel.confirm_ref_len];
    }

    pub fn ask_confirm(panel: *Panel, kind: Confirm, ref: []const u8) void {
        panel.confirm = kind;
        const n = @min(ref.len, panel.confirm_ref_bytes.len);
        @memcpy(panel.confirm_ref_bytes[0..n], ref[0..n]);
        panel.confirm_ref_len = @intCast(n);
    }

    pub fn clear_confirm(panel: *Panel) void {
        panel.confirm = .none;
        panel.confirm_ref_len = 0;
    }

    pub fn set_tab(panel: *Panel, tab: Tab) void {
        if (panel.tab == tab) return;
        panel.tab = tab;
        panel.cursor = 0;
        panel.cursor_active = false;
        panel.clear_confirm();
        if (tab == .worktrees) panel.worktrees_refresh_wanted = true;
    }

    pub fn take_worktrees_refresh(panel: *Panel) bool {
        if (!panel.worktrees_refresh_wanted) return false;
        panel.worktrees_refresh_wanted = false;
        return true;
    }
    pub fn take_action(panel: *Panel) ?Action {
        if (panel.pending_action) |a| {
            panel.pending_action = null;
            return a;
        }
        if (panel.jj.take_action()) |ja| {
            return .{ .jj = ja };
        }
        return null;
    }

    pub fn is_open(panel: *const Panel, prefix: []const u8, key: []const u8) bool {
        const h = hash_key(prefix, key);
        for (panel.open_hashes[0..panel.open_hashes_len]) |item| {
            if (item == h) return true;
        }
        return false;
    }

    pub fn toggle_open(panel: *Panel, prefix: []const u8, key: []const u8) void {
        const h = hash_key(prefix, key);
        for (panel.open_hashes[0..panel.open_hashes_len], 0..) |item, i| {
            if (item == h) {
                panel.open_hashes[i] = panel.open_hashes[panel.open_hashes_len - 1];
                panel.open_hashes_len -= 1;
                return;
            }
        }
        if (panel.open_hashes_len < OPEN_KEYS_MAX) {
            panel.open_hashes[panel.open_hashes_len] = h;
            panel.open_hashes_len += 1;
        }
    }

    fn hash_key(prefix: []const u8, key: []const u8) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(prefix);
        hasher.update("|");
        hasher.update(key);
        return hasher.final();
    }

    /// Saves the panel's view state for the active session (`src/gui/app_git_tabs.odin:147-163`).
    pub fn save_keep(panel: *const Panel, keep: *Keep) void {
        keep.seen = true;
        keep.tab = panel.tab;
        keep.scroll = panel.scroll;
        keep.commit_msg_len = panel.commit_msg_len;
        @memcpy(keep.commit_msg_bytes[0..panel.commit_msg_len], panel.commit_msg_bytes[0..panel.commit_msg_len]);
        keep.amend = panel.amend;
        keep.open_hashes_len = panel.open_hashes_len;
        @memcpy(keep.open_hashes[0..panel.open_hashes_len], panel.open_hashes[0..panel.open_hashes_len]);
    }

    /// Restores the panel's view state when returning to a session (`src/gui/app_git_tabs.odin:165-177`).
    /// For a session never seen before, resets to the first tab (`Status`).
    pub fn load_keep(panel: *Panel, keep: *const Keep) void {
        if (!keep.seen) {
            panel.tab = .status;
            panel.scroll = .{ 0, 0, 0, 0, 0, 0 };
            panel.commit_msg_len = 0;
            panel.amend = false;
            panel.open_hashes_len = 0;
            panel.clear_confirm();
            return;
        }
        panel.tab = keep.tab;
        panel.scroll = keep.scroll;
        panel.commit_msg_len = keep.commit_msg_len;
        @memcpy(panel.commit_msg_bytes[0..keep.commit_msg_len], keep.commit_msg_bytes[0..keep.commit_msg_len]);
        panel.amend = keep.amend;
        panel.open_hashes_len = keep.open_hashes_len;
        @memcpy(panel.open_hashes[0..keep.open_hashes_len], keep.open_hashes[0..keep.open_hashes_len]);
        panel.cursor = 0;
        panel.cursor_active = false;
        panel.clear_confirm();
    }

    fn clear_files(panel: *Panel) void {
        panel.files.clearRetainingCapacity();
        panel.staged_rows.clearRetainingCapacity();
        panel.working_rows.clearRetainingCapacity();
    }

    pub fn set_files(panel: *Panel, entries: []const FileEntry) Allocator.Error!void {
        panel.clear_files();
        const alloc = panel.arena.allocator();
        for (entries) |e| {
            var hunks_copy: []Hunk = &.{};
            if (e.hunks.len > 0) {
                hunks_copy = try alloc.alloc(Hunk, e.hunks.len);
                for (e.hunks, 0..) |h, i| {
                    hunks_copy[i] = .{
                        .header = try alloc.dupe(u8, h.header),
                        .preview = try alloc.dupe(u8, h.preview),
                        .staged = h.staged,
                    };
                }
            }
            try panel.files.append(panel.gpa, .{
                .path = try alloc.dupe(u8, e.path),
                .from = try alloc.dupe(u8, e.from),
                .status = e.status,
                .add = e.add,
                .del = e.del,
                .staged = e.staged,
                .working = e.working,
                .hunks = hunks_copy,
            });
        }
        for (panel.files.items, 0..) |file, idx| {
            if (file.staged) try panel.staged_rows.append(panel.gpa, @intCast(idx));
            if (file.working) try panel.working_rows.append(panel.gpa, @intCast(idx));
        }
        panel.cursor = @min(panel.cursor, panel.cursor_count(panel.tab) -| 1);
    }

    pub fn set_branches(panel: *Panel, entries: []const BranchEntry) Allocator.Error!void {
        panel.branches.clearRetainingCapacity();
        const alloc = panel.arena.allocator();
        for (entries) |b| {
            try panel.branches.append(panel.gpa, .{
                .name = try alloc.dupe(u8, b.name),
                .remote = b.remote,
                .current = b.current,
                .ahead = b.ahead,
                .behind = b.behind,
            });
        }
    }

    pub fn set_commits(panel: *Panel, entries: []const CommitEntry, has_more: bool) Allocator.Error!void {
        panel.commits.clearRetainingCapacity();
        const alloc = panel.arena.allocator();
        for (entries) |c| {
            try panel.commits.append(panel.gpa, .{
                .hash = try alloc.dupe(u8, c.hash),
                .short = try alloc.dupe(u8, c.short),
                .subject = try alloc.dupe(u8, c.subject),
                .author = try alloc.dupe(u8, c.author),
                .age = try alloc.dupe(u8, c.age),
                .is_head = c.is_head,
                .has_conflict = c.has_conflict,
            });
        }
        panel.has_more_commits = has_more;
    }

    pub fn set_stashes(panel: *Panel, entries: []const StashEntry) Allocator.Error!void {
        panel.stashes.clearRetainingCapacity();
        const alloc = panel.arena.allocator();
        for (entries) |s| {
            try panel.stashes.append(panel.gpa, .{
                .ref = try alloc.dupe(u8, s.ref),
                .message = try alloc.dupe(u8, s.message),
                .age = try alloc.dupe(u8, s.age),
            });
        }
    }

    pub fn set_worktrees(panel: *Panel, entries: []const WorktreeEntry) Allocator.Error!void {
        panel.worktrees.clearRetainingCapacity();
        const alloc = panel.arena.allocator();
        for (entries) |w| {
            try panel.worktrees.append(panel.gpa, .{
                .path = try alloc.dupe(u8, w.path),
                .branch = try alloc.dupe(u8, w.branch),
                .head = try alloc.dupe(u8, w.head),
                .is_current = w.is_current,
                .is_main = w.is_main,
                .dirty = w.dirty,
                .ahead = w.ahead,
                .behind = w.behind,
                .detached = w.detached,
            });
        }
    }
    pub fn staged_count(panel: *const Panel) u32 {
        return @intCast(panel.staged_rows.items.len);
    }

    pub fn working_count(panel: *const Panel) u32 {
        return @intCast(panel.working_rows.items.len);
    }

    /// The rows of the staged section; jj has no index.
    fn staged_shown(panel: *const Panel) u32 {
        return if (panel.is_jj) 0 else panel.staged_count();
    }

    /// The file rows that the cursor can reach in `tab`.
    fn cursor_count(panel: *const Panel, tab: Tab) u32 {
        return switch (tab) {
            .status => @intCast(panel.files.items.len),
            .files => panel.staged_shown() + panel.working_count(),
            .branches, .commits, .stash, .worktrees => 0,
        };
    }

    fn line_count(panel: *const Panel, tab: Tab) u32 {
        const files = panel.cursor_count(tab);
        if (tab == .status) return files + 2;
        return files + 1 + @intFromBool(panel.staged_shown() > 0);
    }

    fn line_of_cursor(panel: *const Panel, tab: Tab, position: u32) u32 {
        assert(position < panel.cursor_count(tab));
        if (tab == .status) return position + 1;
        const staged = panel.staged_shown();
        return position + 1 + @intFromBool(staged > 0 and position >= staged);
    }

    fn line_at(panel: *const Panel, tab: Tab, at: u32) Line {
        assert(at < panel.line_count(tab));
        if (tab == .status) {
            if (at == 0) return .status_header;
            if (at > panel.files.items.len) return .status_tail;
            return .{ .status_file = at - 1 };
        }
        const staged = panel.staged_shown();
        var rest = at;
        if (staged > 0) {
            if (rest == 0) return .staged_header;
            if (rest <= staged) return .{ .staged_file = panel.staged_rows.items[rest - 1] };
            rest -= staged + 1;
        }
        if (rest == 0) return .changes_header;
        return .{ .working_file = panel.working_rows.items[rest - 1] };
    }

    /// An open file with hunks has its own height.
    fn shows_hunks(panel: *const Panel, line: Line) bool {
        const idx = switch (line) {
            .staged_file, .working_file => |idx| idx,
            else => return false,
        };
        const file = panel.files.items[idx];
        return file.hunks.len > 0 and panel.is_open("p", file.path);
    }

    /// Submits a commit using the composer message. Refuses empty messages in Git mode or
    /// when nothing is staged (unless amending).
    pub fn submit_commit(panel: *Panel) bool {
        if (panel.busy) return false;
        const msg = std.mem.trim(u8, panel.commit_msg(), " \t\r\n");
        if (panel.is_jj) {
            if (panel.working_count() == 0 and msg.len == 0) {
                panel.last_toast = jj_panel.Strings.nothing;
                return false;
            }
            panel.pending_action = .{ .jj = .{ .commit = msg } };
            return true;
        }
        if (panel.staged_count() == 0 and !panel.amend) {
            panel.last_toast = Strings.nothing_staged;
            return false;
        }
        if (msg.len == 0) {
            panel.last_toast = Strings.need_msg;
            return false;
        }
        panel.pending_action = .{ .commit = .{ .message = msg, .amend = panel.amend } };
        return true;
    }

    /// Executes the active confirmation prompt (`src/gui/app_git_tabs.odin:1654-1666`).
    pub fn confirm_yes(panel: *Panel) void {
        const ref = panel.confirm_ref();
        switch (panel.confirm) {
            .none => {},
            .delete_branch => panel.pending_action = .{ .delete_branch = ref },
            .drop_stash => panel.pending_action = .{ .stash_drop = ref },
            .reset_hard => panel.pending_action = .{ .reset_commit = .{ .hash = ref, .mode = .hard } },
            .abandon => panel.pending_action = .{ .jj = .{ .abandon = ref } },
            .remove_tree => panel.pending_action = .{ .remove_worktree = .{
                .path = ref,
                .force = false,
            } },
            .force_remove_tree => panel.pending_action = .{ .remove_worktree = .{
                .path = ref,
                .force = true,
            } },
            .merge_worktree => panel.pending_action = .{ .merge_worktree = .{
                .branch = ref,
                .remove_after = false,
            } },
            .discard_file => panel.pending_action = .{ .discard_file = ref },
            .discard_all => panel.pending_action = .discard_all,
        }
        panel.confirm = .none;
    }

    /// After a mouse click no control keeps the focus, so the arrow keys move the cursor. A
    /// control that the Tab key reached keeps it.
    fn give_keys(ctx: *Context) void {
        if (!ctx.tabs.visible) ctx.focus = .none;
    }

    /// Opens a file of the Status tab in the Files tab, with the cursor on it.
    fn open_in_files(panel: *Panel, idx: u32) void {
        const path = panel.files.items[idx].path;
        panel.set_tab(.files);
        if (!panel.is_open("p", path)) panel.toggle_open("p", path);
        if (std.mem.findScalar(u32, panel.working_rows.items, idx)) |at| {
            panel.cursor = panel.staged_shown() + @as(u32, @intCast(at));
        } else if (std.mem.findScalar(u32, panel.staged_rows.items, idx)) |at| {
            panel.cursor = @intCast(at);
        }
        panel.cursor_active = true;
    }

    /// Handles a keyboard shortcut when the Git panel holds focus (`src/gui/app_git_tabs.odin:504-588`).
    pub fn handle_key(panel: *Panel, key: titan.event.Key) bool {
        if (key.code == .escape) {
            if (panel.confirm != .none) {
                panel.clear_confirm();
                return true;
            }
            panel.keyboard_focused = false;
            return true;
        }
        if (panel.confirm != .none and key.code == .enter) {
            panel.confirm_yes();
            return true;
        }
        if (key.code == .enter and (key.mods.super or key.mods.ctrl)) {
            return panel.submit_commit();
        }
        if (key.code == .enter and panel.cursor_active and
            panel.cursor < panel.cursor_count(panel.tab))
        {
            switch (panel.tab) {
                .status => panel.open_in_files(panel.cursor),
                .files => {
                    const line = panel.line_of_cursor(.files, panel.cursor);
                    switch (panel.line_at(.files, line)) {
                        .staged_file, .working_file => |idx| {
                            panel.toggle_open("p", panel.files.items[idx].path);
                        },
                        else => unreachable,
                    }
                },
                .branches, .commits, .stash, .worktrees => return false,
            }
            return true;
        }
        if (key.code == .down or (key.code == .codepoint and key.codepoint == 'j')) {
            panel.cursor = @min(panel.cursor + 1, panel.cursor_count(panel.tab) -| 1);
            panel.cursor_active = true;
            return true;
        }
        if (key.code == .up or (key.code == .codepoint and key.codepoint == 'k')) {
            panel.cursor -|= 1;
            panel.cursor_active = true;
            return true;
        }
        if (key.code == .codepoint and !key.mods.ctrl and !key.mods.super and !key.mods.alt) {
            const cp = key.codepoint;
            if (cp >= '1' and cp <= '6') {
                if (Tab.from_digit(@intCast(cp))) |t| {
                    panel.set_tab(t);
                    return true;
                }
            }
            if (cp == ' ' and panel.tab == .files and panel.cursor < panel.cursor_count(.files)) {
                switch (panel.line_at(.files, panel.line_of_cursor(.files, panel.cursor))) {
                    .staged_file => |idx| panel.pending_action = .{
                        .unstage_file = panel.files.items[idx].path,
                    },
                    .working_file => |idx| {
                        const path = panel.files.items[idx].path;
                        if (panel.is_jj) {
                            _ = panel.jj.request_split_file(path, panel.commit_msg());
                        } else panel.pending_action = .{ .stage_file = path };
                    },
                    else => unreachable,
                }
                return true;
            }
        }
        return false;
    }

    /// Draws the complete Git / jj panel inside the right pane.
    pub fn draw(panel: *Panel, ctx: *Context, width: f32) Error!void {
        _ = width;
        const pane = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
            .tag("git_panel").size_full().overflow_hidden());
        defer pane.end(ctx);

        if (panel.jj.bare_jj) {
            try jj_panel.State.draw_bare_notice(ctx);
            return;
        }
        if (!panel.has_repo) {
            if (panel.loading) {
                try kit.LoadingRow.show(ctx, @src(), "Loading repository…", .{
                    .tag = "git_loading",
                });
            } else {
                try draw_no_repo(ctx);
            }
            return;
        }

        try panel.draw_toolbar(ctx);
        try panel.draw_op_banner(ctx);
        try panel.draw_tabs(ctx);
        try panel.draw_confirm_strip(ctx);

        {
            const body_id = try ctx.make_id(@src(), .none);
            const panel_body = try elements.open(ctx).begin_and_close(ctx, div().with_id(body_id)
                .flex_col().tag("git_panel_body").size_full().overflow_y_hidden());
            defer panel_body.end(ctx);

            switch (panel.tab) {
                .status, .files => |tab| try panel.draw_lines(ctx, tab, body_id),
                .branches => if (panel.is_jj)
                    try panel.jj.draw_bookmarks_tab(ctx)
                else
                    try panel.draw_branches_tab(ctx),
                .commits => try panel.draw_commits_tab(ctx),
                .stash => if (panel.is_jj)
                    try panel.jj.draw_operations_tab(ctx)
                else
                    try panel.draw_stash_tab(ctx),
                .worktrees => try panel.draw_worktrees_tab(ctx),
            }
        }
        if (panel.tab == .status or panel.tab == .files) {
            try panel.draw_composer(ctx);
        }

        if (panel.keyboard_focused) {
            try panel.draw_key_hints(ctx);
        }
    }

    fn draw_no_repo(ctx: *Context) Error!void {
        _ = try kit.EmptyState.new(Strings.no_repo)
            .tag("git_no_repo")
            .icon(.git_branch)
            .description(Strings.no_repo_text)
            .show(ctx, @src());
    }

    fn draw_toolbar(panel: *Panel, ctx: *Context) Error!void {
        const pixels = ctx.metrics.unit == .pixel;
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        var tb_tree = elements.open(ctx);
        var tb_box = div().at(@src())
            .tag("git_toolbar").w(.grow).px(.sm).py(.xs).gap(.xs).items_center()
            .border(.hairline)
            .border_sides(.{ .left = false, .top = false, .right = false, .bottom = true });
        if (pixels) {
            tb_box = tb_box.h(.{ .fixed = 38 * ctx.metrics.line / 20.0 })
                .bg(.surface).fill_override(tokens.surface)
                .border_color(.border_variant).border_override(tokens.border_soft)
                .overlay_border();
        }
        const toolbar = try tb_tree.begin_and_close(ctx, tb_box);
        defer toolbar.end(ctx);

        const br = if (panel.branch_len > 0) panel.branch() else if (panel.is_jj) "@" else "HEAD";
        if (try titan.Button.draw(ctx, @src(), br, .{
            .tag = "git_branch_chip",
            .icon = .git_branch,
            .variant = .subtle,
            .size = .compact,
        })) {
            panel.set_tab(.branches);
            ctx.refresh(@src());
        }

        if (panel.ahead > 0 or panel.behind > 0) {
            var ab_buf: [32]u8 = undefined;
            const ab = std.mem.print(&ab_buf, "↑{d} ↓{d}", .{ panel.ahead, panel.behind }) catch "";
            _ = try titan.label(ctx, @src(), ab, .{
                .tag = "git_ahead_behind",
                .color = .muted,
                .ink_override = if (pixels) tokens.faint else null,
                .role = .mono,
            });
        }

        try titan.spacer(ctx, @src(), .none);

        if (try titan.Button.draw(ctx, @src(), Strings.fetch, .{
            .tag = "git_fetch",
            .icon = .refresh,
            .variant = .subtle,
            .size = .compact,
            .disabled = panel.busy,
        })) {
            panel.pending_action = .fetch;
            ctx.refresh(@src());
        }

        if (!panel.is_jj) {
            if (try titan.Button.draw(ctx, @src(), Strings.pull, .{
                .tag = "git_pull",
                .variant = .subtle,
                .size = .compact,
                .disabled = panel.busy or !panel.has_upstream,
            })) {
                panel.pending_action = .pull;
                ctx.refresh(@src());
            }
        }

        var push_buf: [32]u8 = undefined;
        const push_label = if (panel.ahead > 0)
            std.mem.print(&push_buf, "Push ↑{d}", .{panel.ahead}) catch Strings.push
        else
            Strings.push;
        if (try titan.Button.draw(ctx, @src(), push_label, .{
            .tag = "git_push",
            .variant = .secondary,
            .size = .compact,
            .disabled = panel.busy,
        })) {
            panel.pending_action = if (panel.is_jj) .{ .jj = .push } else .push;
            ctx.refresh(@src());
        }
    }

    fn draw_op_banner(panel: *Panel, ctx: *Context) Error!void {
        if (panel.is_jj and panel.jj.has_conflicts()) {
            try panel.jj.draw_conflict_banner(ctx);
            return;
        }
        if (panel.op_state == .none) return;

        const pixels = ctx.metrics.unit == .pixel;
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        var banner_tree = elements.open(ctx);
        var banner_box = div().at(@src())
            .tag("git_op_banner").w(.grow).px(.sm).py(.xs).gap(.xs).items_center().bg(.code)
            .border(.hairline)
            .border_sides(.{ .left = false, .top = false, .right = false, .bottom = true });
        if (pixels) {
            banner_box = banner_box.fill_override(tokens.surface_2)
                .border_color(.border_variant).border_override(tokens.border_soft);
        }
        const op_banner = try banner_tree.begin_and_close(ctx, banner_box);
        defer op_banner.end(ctx);

        _ = try titan.label(ctx, @src(), "", .{ .icon = .triangle_alert, .color = .warning });
        try kit.CutLabel.show(ctx, @src(), panel.op_state.banner_title(), .{
            .tag = "git_op_title",
            .role = .small,
        });

        if (panel.unmerged_count > 0) {
            if (try titan.Button.draw(ctx, @src(), Strings.ag_resolve, .{
                .tag = "git_op_resolve",
                .variant = .secondary,
                .size = .compact,
            })) {
                panel.pending_action = .{ .ask_agent = .resolve };
                ctx.refresh(@src());
            }
        }

        if (panel.op_state == .cherry_picking or panel.op_state == .merging or panel.op_state == .rebasing) {
            if (try titan.Button.draw(ctx, @src(), Strings.op_continue, .{
                .tag = "git_op_continue",
                .variant = .primary,
                .size = .compact,
                .disabled = panel.busy or panel.unmerged_count > 0,
            })) {
                panel.pending_action = .op_continue;
                ctx.refresh(@src());
            }
            if (try titan.Button.draw(ctx, @src(), Strings.op_abort, .{
                .tag = "git_op_abort",
                .variant = .danger,
                .size = .compact,
                .disabled = panel.busy,
            })) {
                panel.pending_action = .op_abort;
                ctx.refresh(@src());
            }
        }
    }

    fn draw_tabs(panel: *Panel, ctx: *Context) Error!void {
        const pixels = ctx.metrics.unit == .pixel;
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        var strip_tree = elements.open(ctx);
        var strip_box = div().at(@src()).w(.grow).flex_row().items_center();
        if (pixels) {
            strip_box = strip_box.bg(.surface).fill_override(tokens.surface)
                .border(.thin).border_color(.border_variant).border_override(tokens.border_soft)
                .border_sides(.{ .left = false, .top = false, .right = false, .bottom = true })
                .overlay_border();
        }
        const strip = try strip_tree.begin_and_close(ctx, strip_box);
        defer strip.end(ctx);
        const all = std.enums.values(Tab);
        var names: [all.len][]const u8 = undefined;
        var content: [all.len]kit.Tabs.Content = undefined;
        for (all, &names, &content) |tab, *name, *part| {
            name.* = tab.label(panel.is_jj);
            const count: usize = switch (tab) {
                .files => panel.files.items.len,
                .stash => if (!panel.is_jj) panel.stashes.items.len else 0,
                .worktrees => panel.worktrees.items.len,
                else => 0,
            };
            part.* = .{ .count = if (count > 0) @intCast(count) else null };
        }
        var selected: u32 = @backingInt(panel.tab);
        const result = try kit.Tabs.new(&selected, &names).tag("git_tab")
            .accessible_label("Repository views").content(&content).show(ctx, @src());
        if (!result.changed) return;
        panel.set_tab(all[selected]);
        panel.keyboard_focused = true;
        give_keys(ctx);
        ctx.refresh(@src());
    }

    fn draw_confirm_strip(panel: *Panel, ctx: *Context) Error!void {
        if (panel.confirm == .none) return;

        const pixels = ctx.metrics.unit == .pixel;
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        var confirm_tree = elements.open(ctx);
        var strip_box = div().at(@src())
            .tag("git_confirm_strip").w(.grow).px(.sm).py(.xs).gap(.xs).items_center().bg(.code)
            .border(.hairline).border_color(.danger);
        if (pixels) {
            strip_box = strip_box.fill_override(tokens.danger_soft)
                .border_override(tokens.btn_danger_border)
                .border_sides(.{ .left = false, .top = true, .right = false, .bottom = true });
        }
        const confirm_strip = try confirm_tree.begin_and_close(ctx, strip_box);
        defer confirm_strip.end(ctx);

        const ref = panel.confirm_ref();
        const short = ref[0..@min(ref.len, 12)];
        var msg_buf: [320]u8 = undefined;
        const msg: []const u8 = switch (panel.confirm) {
            .none => "",
            .delete_branch => std.mem.print(&msg_buf, "Delete branch {s}? Unmerged commits on it are lost.", .{ref}) catch "Delete branch?",
            .drop_stash => std.mem.print(&msg_buf, "Drop {s}? Its changes are lost.", .{ref}) catch "Drop stash?",
            .reset_hard => std.mem.print(&msg_buf, "Reset hard to {s}? Uncommitted changes and later commits are lost.", .{short}) catch "Reset hard?",
            .abandon => std.mem.print(&msg_buf, "Abandon change {s}?", .{short}) catch "Abandon change?",
            .remove_tree => std.mem.print(&msg_buf, "Remove the worktree at {s}?", .{ref}) catch
                "Remove worktree?",
            .force_remove_tree => std.mem.print(
                &msg_buf,
                "Worktree at {s} has uncommitted changes. Force remove?",
                .{ref},
            ) catch "Force remove dirty worktree?",
            .merge_worktree => std.mem.print(
                &msg_buf,
                "Merge branch {s} into the main branch?",
                .{ref},
            ) catch "Merge worktree branch?",
            .discard_file => std.mem.print(&msg_buf, "Discard changes to {s}?", .{ref}) catch "Discard file?",
            .discard_all => std.mem.print(&msg_buf, "Discard all changes in {d} files?", .{panel.working_count()}) catch "Discard all?",
        };
        const yes_label: []const u8 = switch (panel.confirm) {
            .none => "",
            .delete_branch => Strings.delete,
            .drop_stash => Strings.drop,
            .reset_hard => Strings.reset_hard,
            .abandon => jj_panel.Strings.abandon,
            .remove_tree => Strings.remove,
            .force_remove_tree => Strings.force_remove,
            .merge_worktree => Strings.merge_worktree,
            .discard_file, .discard_all => Strings.discard,
        };

        // The whole warning stays readable: it wraps, it is not cut.
        _ = try titan.label(ctx, @src(), msg, .{ .tag = "git_confirm_msg", .role = .small });

        if (try titan.Button.draw(ctx, @src(), Strings.cancel, .{
            .tag = "git_confirm_no",
            .variant = .subtle,
            .size = .compact,
        })) {
            panel.clear_confirm();
            ctx.refresh(@src());
        }
        if (panel.confirm == .merge_worktree) {
            if (try titan.Button.draw(ctx, @src(), Strings.merge_and_remove, .{
                .tag = "git_confirm_merge_remove",
                .variant = .primary,
                .size = .compact,
            })) {
                panel.pending_action = .{ .merge_worktree = .{
                    .branch = ref,
                    .remove_after = true,
                } };
                panel.confirm = .none;
                ctx.refresh(@src());
            }
        }
        if (try titan.Button.draw(ctx, @src(), yes_label, .{
            .tag = "git_confirm_yes",
            .variant = if (panel.confirm == .merge_worktree) .secondary else .danger,
            .size = .compact,
        })) {
            panel.confirm_yes();
            ctx.refresh(@src());
        }
    }
    /// The Status tab up to its first file.
    fn draw_status_header(panel: *Panel, ctx: *Context) Error!void {
        // Changes header + Stage all / Unstage all
        {
            var hdr_buf: [48]u8 = undefined;
            const hdr = std.mem.print(&hdr_buf, "{s} ({d}{s})", .{
                Strings.changes,
                panel.files.items.len,
                if (panel.has_more_files) "+" else "",
            }) catch Strings.changes;
            const header = kit.SectionHeader.new(hdr);
            try header.begin(ctx, @src());

            if (!panel.is_jj and panel.files.items.len > 0) {
                const all_staged = panel.staged_count() == panel.files.items.len and panel.working_count() == 0;
                const btn_label = if (all_staged) Strings.unstage_all else Strings.stage_all;
                if (try titan.Button.draw(ctx, @src(), btn_label, .{
                    .tag = "git_status_stage_all",
                    .variant = .subtle,
                    .size = .compact,
                    .disabled = panel.busy,
                })) {
                    panel.pending_action = if (all_staged) .unstage_all else .stage_all;
                    ctx.refresh(@src());
                }
                if (panel.working_count() > 0) {
                    if (try titan.Button.draw(ctx, @src(), Strings.discard, .{
                        .tag = "git_status_discard_all",
                        .variant = .subtle,
                        .size = .compact,
                        .disabled = panel.busy,
                    })) {
                        panel.ask_confirm(.discard_all, "");
                        ctx.refresh(@src());
                    }
                }
            }
            try header.end(ctx);
        }

        if (panel.files.items.len == 0) {
            if (panel.loading) {
                try kit.LoadingRow.show(ctx, @src(), "Loading changes…", .{
                    .tag = "git_status_loading",
                });
            } else if (try kit.EmptyState.new(Strings.no_changes)
                .variant(.compact)
                .tag("git_status_empty")
                .icon(.circle_check)
                .description("Edit a file or fetch to see changes here.")
                .action(Strings.fetch)
                .action_tag("git_status_empty_fetch")
                .disabled(panel.busy)
                .show(ctx, @src()))
            {
                panel.pending_action = .fetch;
                ctx.refresh(@src());
            }
        }
    }

    /// The status pill of a file row, then its line counts. The host sends plain totals with no
    /// patch, so a row cannot tell the modified lines from the added and the removed ones.
    fn draw_change(ctx: *Context, f: FileEntry, counts: bool) Error!void {
        var tree = elements.open(ctx);
        defer tree.close();
        try tree.lower(ctx, status_pill.new(ctx, f.status).tag("git_file_status"));
        if (counts) try tree.lower(ctx, kit.TriStat.new(f.add, 0, f.del, ctx.metrics.gap(.sm)));
    }

    fn draw_status_file(panel: *Panel, ctx: *Context, id: titan.Id, idx: u32) Error!void {
        const f = panel.files.items[idx];
        const status_file = try elements.open(ctx).begin_and_close(ctx, kit.CenterRow.new()
            .with_id(id).tag("git_status_file"));
        defer status_file.end(ctx);

        if (!panel.is_jj) {
            const full = f.staged and !f.working;
            const mixed = f.staged and f.working;
            var checked = f.staged;
            if (try draw_targino_checkbox(ctx, @src(), .{ .number = idx }, &checked, .{
                .tag = "git_status_box",
                .mixed = mixed,
                .disabled = panel.busy,
            })) {
                panel.pending_action = if (full)
                    .{ .unstage_file = f.path }
                else
                    .{ .stage_file = f.path };
                ctx.refresh(@src());
            }
        }

        const row = try kit.ListRow.begin(ctx, @src(), .{
            .key = .{ .number = idx },
            .tag = "git_status_file_open",
            .title = f.path,
            .size = .compact,
            .selected = panel.cursor_active and panel.cursor == idx,
        });
        try draw_change(ctx, f, true);
        if (try kit.ListRow.end(ctx, row)) {
            panel.open_in_files(idx);
            give_keys(ctx);
            ctx.refresh(@src());
        }
    }

    /// The agent actions and the recent history under the files.
    fn draw_status_tail(panel: *Panel, ctx: *Context) Error!void {
        try kit.SectionHeader.new(Strings.ask_agent).tag("git_ask_agent_hdr")
            .show(ctx, @src());
        {
            const row = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).w(.grow)
                .gap(.xs));
            defer row.end(ctx);

            const has_files = panel.files.items.len > 0;
            if (try titan.Button.draw(ctx, @src(), Strings.ag_commit, .{
                .tag = "git_ag_commit",
                .variant = .secondary,
                .size = .compact,
                .disabled = !has_files,
            })) {
                panel.pending_action = .{ .ask_agent = .commit };
                ctx.refresh(@src());
            }
            if (try titan.Button.draw(ctx, @src(), Strings.ag_review, .{
                .tag = "git_ag_review",
                .icon = .eye,
                .variant = .secondary,
                .size = .compact,
                .disabled = !has_files,
            })) {
                panel.pending_action = .{ .ask_agent = .review };
                ctx.refresh(@src());
            }
            if (!panel.is_jj and !panel.detached) {
                if (try titan.Button.draw(ctx, @src(), Strings.ag_merge, .{
                    .tag = "git_ag_merge",
                    .variant = .secondary,
                    .size = .compact,
                })) {
                    panel.pending_action = .{ .ask_agent = .merge };
                    ctx.refresh(@src());
                }
            }
            if (!panel.detached or panel.is_jj) {
                if (try titan.Button.draw(ctx, @src(), Strings.ag_rebase, .{
                    .tag = "git_ag_rebase",
                    .variant = .secondary,
                    .size = .compact,
                })) {
                    panel.pending_action = .{ .ask_agent = .rebase };
                    ctx.refresh(@src());
                }
            }
        }

        // Recent History preview
        if (panel.commits.items.len > 0) {
            try kit.SectionHeader.new(Strings.history).show(ctx, @src());
            const limit = @min(panel.commits.items.len, 5);
            for (panel.commits.items[0..limit], 0..) |c, idx| {
                const row_id = try ctx.make_id(@src(), .{ .number = idx });
                const row = try elements.open(ctx).begin_and_close(ctx, kit.CenterRow.new()
                    .with_id(row_id));
                defer row.end(ctx);
                _ = try titan.label(ctx, @src(), c.short, .{ .color = .muted, .role = .small });
                try kit.CutLabel.show(ctx, @src(), c.subject, .{ .role = .small });
            }
        }
    }

    /// Draws the lines of the Status or the Files tab. Lines that do not fit in `body` scroll, and
    /// only the lines in view are drawn: the work of a frame does not grow with the files.
    fn draw_lines(panel: *Panel, ctx: *Context, tab: Tab, body: titan.Id) Error!void {
        const body_box = ctx.box_of(body);
        const body_height = if (body_box) |box| box.height else ctx.metrics.size.height;
        if (panel.body_height != body_height) {
            panel.body_height = body_height;
            ctx.refresh(@src());
        }
        for (ctx.frame_events()) |event| {
            // The body has its new size only after the layout of this frame.
            if (event.data == .resize) ctx.refresh(@src());
        }
        const tab_id = titan.id.make(body, @src(), .{ .number = @backingInt(tab) });
        const tab_body = try elements.open(ctx).begin_and_close(ctx, kit.TabBody.new()
            .with_id(tab_id).tag(if (tab == .status) "git_status_tab" else "git_files_tab"));
        defer tab_body.end(ctx);

        const gap: f32 = @floatFromInt(ctx.metrics.space(.sm));
        const view = @max(ctx.metrics.line, body_height - 2 * gap);
        const lines: Lines = .{ .panel = panel, .tab = tab, .tab_id = tab_id, .gap = gap };
        const heights: titan.scroll.RowHeights = .{
            .context = &lines,
            .height_of = Lines.height_of,
        };
        const count = panel.line_count(tab);
        const end = first_ending_at(heights, ctx, count, view + gap);
        if (end.row == 0 and end.px <= 0) {
            for (0..count) |at| try panel.draw_line(ctx, tab, tab_id, @intCast(at));
            return;
        }

        const area_id = try ctx.make_id(@src(), .none);
        const bar_id = try ctx.make_id(@src(), .none);
        const area_box = ctx.box_of(area_id);
        const top = panel.scroll_lines(ctx, tab, .{
            .heights = heights,
            .end = end,
            .height = view + gap,
            .body = body,
            .bar = bar_id,
            .box = area_box,
        });
        ctx.record_scroll(.{
            .id = body,
            .wheel_id = body,
            .can_up = top.row > 0 or top.px > 0,
            .can_down = before(top, end),
        });

        const area = try elements.open(ctx).begin_and_close(ctx, div().with_id(area_id)
            .flex_row().w(.grow).h(.{ .fixed = view }));
        defer area.end(ctx);
        // One line more on each side keeps a Tab stop there, so that Tab walks out of the view.
        const first = top.row -| 1;
        var y = -titan.scroll.snap_pixel(top.px, ctx.metrics.density);
        if (first < top.row) y -= Lines.height_of(&lines, ctx, first);
        const stops_before = ctx.tabs.stops.items.len;
        {
            const column = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
                .tag("git_lines").flex_col().w(.grow).h(.{ .fixed = view }).gap(.sm)
                .overflow_hidden().child_offset(0, y));
            defer column.end(ctx);
            for (first..count) |at| {
                const below = y >= view;
                try panel.draw_line(ctx, tab, tab_id, @intCast(at));
                if (below) break;
                y += Lines.height_of(&lines, ctx, @intCast(at));
            }
        }
        const gutter = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .w(.{ .fixed = titan.scroll.VerticalBar.gutter_width(ctx) }));
        gutter.end(ctx);
        const box = area_box orelse return ctx.refresh(@src());
        const bar = lines_bar(ctx, heights, count, top, end);
        try titan.scroll.VerticalBar.draw(ctx, bar_id, "git_lines_bar", box, bar);

        if (panel.focus_seen == ctx.focus) return;
        panel.focus_seen = ctx.focus;
        if (!ctx.tabs.visible) return;
        for (ctx.tabs.stops.items[stops_before..]) |stop| {
            if (stop.id != ctx.focus) continue;
            const focused = ctx.box_of(stop.id) orelse return;
            const below = focused.y + focused.height - (box.y + box.height);
            const delta = if (focused.y < box.y) focused.y - box.y else @max(0, below);
            if (delta == 0) return;
            const next = heights.moved(ctx, top, delta, end);
            panel.scroll[@backingInt(tab)] = heights.rows(ctx, next);
            panel.cursor_active = false;
            return ctx.refresh(@src());
        }
    }

    const ScrollArea = struct {
        heights: titan.scroll.RowHeights,
        /// The position at the end of the list.
        end: titan.scroll.Top,
        /// The height of the view with the gap under its last line.
        height: f32,
        body: titan.Id,
        bar: titan.Id,
        box: ?titan.metrics.Rect,
    };

    /// The position of the lines of `tab` after the wheel, the bar and the cursor of this frame.
    fn scroll_lines(panel: *Panel, ctx: *Context, tab: Tab, area: ScrollArea) titan.scroll.Top {
        const heights = area.heights;
        const count = panel.line_count(tab);
        const kept = &panel.scroll[@backingInt(tab)];
        const last: f32 = @floatFromInt(count - 1);
        var top = heights.at_rows(ctx, std.math.clamp(kept.*, 0, last));
        if (ctx.metrics.unit == .cell) top.px = @round(top.px);
        if (before(area.end, top)) top = area.end;

        if (area.box) |box| {
            var bar = lines_bar(ctx, heights, count, top, area.end);
            if (titan.scroll.VerticalBar.drag(&panel.vbar_grab, ctx, area.bar, box, &bar)) {
                top = heights.at_rows(ctx, bar.offset);
                if (before(area.end, top)) top = area.end;
                panel.cursor_active = false;
            }
        }
        if (ctx.target_of(area.body)) |target| {
            for (ctx.frame_events()) |*event| {
                const wheel = switch (event.data) {
                    .wheel => |wheel| wheel,
                    else => continue,
                };
                if (ctx.match(event, target, @src()) != .yes) continue;
                const down, _ = titan.scroll.wheel_axes(wheel);
                if (down == 0 or !std.math.isFinite(down)) continue;
                ctx.handle(event, @src());
                const limit = titan.scroll.WHEEL_ROWS_MAX;
                const steps: f32 = if (ctx.metrics.unit == .pixel)
                    std.math.clamp(down, -limit, limit)
                else
                    @floatFromInt(titan.scroll.wheel_rows(&panel.wheel_remainder, down));
                top = heights.moved(ctx, top, steps * ctx.metrics.line, area.end);
                panel.cursor_active = false;
            }
        }
        if (panel.cursor_active and panel.cursor < panel.cursor_count(tab)) {
            const line = panel.line_of_cursor(tab, panel.cursor);
            const lowest = first_ending_at(heights, ctx, line + 1, area.height);
            if (before(top, lowest)) top = lowest;
            // A line taller than the view shows its start.
            const start: titan.scroll.Top = .{ .row = line };
            if (before(start, top)) top = start;
            if (before(area.end, top)) top = area.end;
        }
        kept.* = heights.rows(ctx, top);
        return top;
    }

    fn lines_bar(
        ctx: *const Context,
        heights: titan.scroll.RowHeights,
        count: u32,
        top: titan.scroll.Top,
        end: titan.scroll.Top,
    ) titan.scroll.VerticalBar {
        const content: f32 = @floatFromInt(count);
        return .{
            .offset = heights.rows(ctx, top),
            .view_height = content - heights.rows(ctx, end),
            .content_height = content,
        };
    }

    fn before(a: titan.scroll.Top, b: titan.scroll.Top) bool {
        return a.row < b.row or (a.row == b.row and a.px < b.px);
    }

    /// The first line of a view of `height` that ends with line `count - 1`, and its part above
    /// the view.
    fn first_ending_at(
        heights: titan.scroll.RowHeights,
        ctx: *const Context,
        count: u32,
        height: f32,
    ) titan.scroll.Top {
        assert(count > 0);
        var row = count;
        var used: f32 = 0;
        while (row > 0) : (row -= 1) {
            const added = heights.height_of(heights.context, ctx, row - 1);
            if (used + added > height) {
                return .{ .row = row - 1, .px = used + added - height };
            }
            used += added;
        }
        return .{};
    }

    fn draw_line(panel: *Panel, ctx: *Context, tab: Tab, tab_id: titan.Id, at: u32) Error!void {
        const line = panel.line_at(tab, at);
        const id = line.id(tab_id);
        if (ctx.box_of(id)) |box| {
            const known = panel.line_heights.getPtr(line);
            if (!panel.shows_hunks(line) and known.* != box.height) {
                known.* = box.height;
                ctx.refresh(@src());
            }
        }
        switch (line) {
            .status_file => |idx| return panel.draw_status_file(ctx, id, idx),
            .staged_file => |idx| {
                const position = at - 1;
                return panel.draw_file_section_row(ctx, id, idx, position, true);
            },
            .working_file => |idx| {
                const position = at - 1 - @intFromBool(panel.staged_shown() > 0);
                return panel.draw_file_section_row(ctx, id, idx, position, false);
            },
            .status_header, .status_tail, .staged_header, .changes_header => {},
        }
        const column = try elements.open(ctx).begin_and_close(ctx, div().with_id(id).flex_col()
            .w(.grow).gap(.sm));
        defer column.end(ctx);
        switch (line) {
            .status_header => try panel.draw_status_header(ctx),
            .status_tail => try panel.draw_status_tail(ctx),
            .staged_header => try panel.draw_staged_header(ctx),
            .changes_header => try panel.draw_changes_header(ctx),
            .status_file, .staged_file, .working_file => unreachable,
        }
    }

    fn draw_staged_header(panel: *Panel, ctx: *Context) Error!void {
        const n_staged = panel.staged_count();
        var hdr_buf: [48]u8 = undefined;
        const hdr = std.mem.print(&hdr_buf, "Staged changes ({d})", .{n_staged}) catch
            "Staged changes";
        const header = kit.SectionHeader.new(hdr).tag("git_staged_hdr");
        try header.begin(ctx, @src());

        if (try titan.Button.draw(ctx, @src(), Strings.unstage_all, .{
            .tag = "git_unstage_all",
            .variant = .subtle,
            .size = .compact,
            .disabled = panel.busy,
        })) {
            panel.pending_action = .unstage_all;
            ctx.refresh(@src());
        }

        try header.end(ctx);
    }

    /// The working copy section up to its first file.
    fn draw_changes_header(panel: *Panel, ctx: *Context) Error!void {
        const n_staged = panel.staged_count();
        const n_working = panel.working_count();
        const more = if (panel.has_more_files) "+" else "";
        {
            var hdr_buf: [48]u8 = undefined;
            const hdr = if (panel.is_jj)
                std.mem.print(&hdr_buf, jj_panel.Strings.working_copy_fmt, .{n_working}) catch "Working copy @"
            else
                std.mem.print(&hdr_buf, "Changes ({d}{s})", .{ n_working, more }) catch "Changes";
            const header = kit.SectionHeader.new(hdr).tag("git_changes_hdr");
            try header.begin(ctx, @src());

            if (!panel.is_jj and n_working > 0) {
                if (try titan.Button.draw(ctx, @src(), Strings.stage_all, .{
                    .tag = "git_stage_all",
                    .variant = .subtle,
                    .size = .compact,
                    .disabled = panel.busy,
                })) {
                    panel.pending_action = .stage_all;
                    ctx.refresh(@src());
                }
                if (try titan.Button.draw(ctx, @src(), Strings.discard_all, .{
                    .tag = "git_discard_all",
                    .variant = .danger,
                    .size = .compact,
                    .disabled = panel.busy,
                })) {
                    panel.ask_confirm(.discard_all, "");
                    ctx.refresh(@src());
                }
            }
            try header.end(ctx);
        }

        if (n_working == 0 and (panel.is_jj or n_staged == 0)) {
            if (panel.loading) {
                try kit.LoadingRow.show(ctx, @src(), "Loading changes…", .{
                    .tag = "git_files_loading",
                });
            } else if (try kit.EmptyState.new(
                if (panel.is_jj) jj_panel.Strings.nothing else Strings.no_changes,
            )
                .variant(.compact)
                .tag("git_files_empty")
                .icon(.circle_check)
                .description("Your working tree is clean.")
                .action(Strings.fetch)
                .action_tag("git_files_empty_fetch")
                .disabled(panel.busy)
                .show(ctx, @src()))
            {
                panel.pending_action = .fetch;
                ctx.refresh(@src());
            }
        }
    }

    fn draw_file_section_row(
        panel: *Panel,
        ctx: *Context,
        id: titan.Id,
        idx: u32,
        position: u32,
        staged_half: bool,
    ) Error!void {
        const f = panel.files.items[idx];
        const key_num: usize = idx * 2 + (if (staged_half) @as(usize, 1) else 0);
        const opened = panel.is_open("p", f.path);

        const column = try elements.open(ctx).begin_and_close(ctx, div().with_id(id)
            .flex_col().w(.grow).gap(.xs));
        defer column.end(ctx);

        {
            const row = try kit.ListRow.begin(ctx, @src(), .{
                .tag = if (staged_half) "git_staged_file" else "git_working_file",
                .lead = .{ .icon = .{ .icon = kit.Chevron.icon_of(opened) } },
                .title = f.path,
                .selected = opened or (panel.cursor_active and panel.cursor == position),
                .size = .compact,
            });
            // The totals of a file in both sections are the sum of its two halves.
            try draw_change(ctx, f, !(f.staged and f.working));

            if (staged_half) {
                if (try titan.Button.draw(ctx, @src(), Strings.unstage, .{
                    .key = .{ .number = key_num },
                    .tag = "git_unstage_btn",
                    .variant = .subtle,
                    .size = .compact,
                    .disabled = panel.busy,
                })) {
                    panel.pending_action = .{ .unstage_file = f.path };
                    ctx.refresh(@src());
                }
            } else {
                const act_label = if (panel.is_jj) jj_panel.Strings.commit_file else Strings.stage;
                if (try titan.Button.draw(ctx, @src(), act_label, .{
                    .key = .{ .number = key_num },
                    .tag = if (panel.is_jj) "jj_commit_file_btn" else "git_stage_btn",
                    .icon = if (panel.is_jj) .none else .plus,
                    .variant = .subtle,
                    .size = .compact,
                    .disabled = panel.busy,
                })) {
                    if (panel.is_jj) {
                        _ = panel.jj.request_split_file(f.path, panel.commit_msg());
                    } else {
                        panel.pending_action = .{ .stage_file = f.path };
                    }
                    ctx.refresh(@src());
                }
                if (try titan.Button.draw(ctx, @src(), Strings.discard, .{
                    .key = .{ .number = key_num + 1000 },
                    .tag = "git_discard_btn",
                    .variant = .danger,
                    .size = .compact,
                    .disabled = panel.busy,
                })) {
                    panel.ask_confirm(.discard_file, f.path);
                    ctx.refresh(@src());
                }
            }
            if (try kit.ListRow.end(ctx, row)) {
                panel.toggle_open("p", f.path);
                panel.cursor = position;
                give_keys(ctx);
                ctx.refresh(@src());
            }
        }

        if (opened) {
            for (f.hunks, 0..) |h, h_idx| {
                if (!panel.is_jj and h.staged != staged_half) continue;
                const inner_column_id = try ctx.make_id(@src(), .{ .number = h_idx });
                const inner_column = try elements.open(ctx).begin_and_close(ctx, div()
                    .with_id(inner_column_id).flex_col().w(.grow).px(.sm).gap(.xs).bg(.code));
                defer inner_column.end(ctx);

                {
                    const row = try elements.open(ctx).begin_and_close(ctx, kit.CenterRow.new()
                        .at(@src()));
                    defer row.end(ctx);

                    try kit.CutLabel.show(ctx, @src(), h.header, .{
                        .role = .small,
                        .color = .muted,
                    });

                    const hunk_label = if (panel.is_jj)
                        jj_panel.Strings.split_hunk
                    else if (staged_half)
                        Strings.unstage_hunk
                    else
                        Strings.stage_hunk;

                    if (try titan.Button.draw(ctx, @src(), hunk_label, .{
                        .key = .{ .number = h_idx },
                        .tag = if (panel.is_jj) "jj_split_hunk" else if (staged_half) "git_unstage_hunk" else "git_stage_hunk",
                        .variant = .subtle,
                        .size = .compact,
                        .disabled = panel.busy,
                    })) {
                        if (panel.is_jj) {
                            _ = panel.jj.request_split_hunk(f.path, @intCast(h_idx), panel.commit_msg());
                        } else if (staged_half) {
                            panel.pending_action = .{ .unstage_hunk = .{ .path = f.path, .hunk = @intCast(h_idx) } };
                        } else {
                            panel.pending_action = .{ .stage_hunk = .{ .path = f.path, .hunk = @intCast(h_idx) } };
                        }
                        ctx.refresh(@src());
                    }

                    if (!staged_half) {
                        if (try titan.Button.draw(ctx, @src(), Strings.discard, .{
                            .key = .{ .number = h_idx + 1000 },
                            .tag = "git_discard_hunk",
                            .variant = .danger,
                            .size = .compact,
                            .disabled = panel.busy,
                        })) {
                            panel.pending_action = .{ .discard_hunk = .{ .path = f.path, .hunk = @intCast(h_idx) } };
                            ctx.refresh(@src());
                        }
                    }
                }

                if (h.preview.len > 0) {
                    _ = try titan.label(ctx, @src(), h.preview, .{ .role = .small });
                }
            }
        }
    }

    /// Custom Targino Checkbox (matches .gp-cb in ymir-workbench-v2.html:1609-1620):
    /// calm dark plum checked fill + subtle border_focus, NEVER white or neon.
    /// Falls back to titan.Checkbox in cell mode.
    fn draw_targino_checkbox(
        ctx: *Context,
        src: std.lang.SourceLocation,
        key: titan.id.Key,
        checked: *bool,
        opts: struct {
            tag: []const u8 = "",
            label: []const u8 = "",
            mixed: bool = false,
            disabled: bool = false,
        },
    ) Error!bool {
        if (ctx.metrics.unit != .pixel) {
            return titan.Checkbox.new(key)
                .label(opts.label)
                .checked(checked)
                .tag(opts.tag)
                .mixed(opts.mixed)
                .disabled(opts.disabled)
                .show(ctx, src);
        }
        const id = try ctx.make_id(src, key);
        const hit = try titan.element.interact(ctx, src, id, .{
            .disabled = opts.disabled,
        });
        const toggled = hit.fired();
        if (toggled) checked.* = if (opts.mixed) true else !checked.*;
        const shown_mixed = opts.mixed and !toggled;
        const on = checked.* or shown_mixed;
        const states = hit.states(on, opts.disabled);
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        const scale = ctx.metrics.line / 20.0;
        const side: f32 = 14.0 * scale;

        const bg_rgba = if (opts.disabled)
            tokens.raised
        else if (shown_mixed)
            tokens.accent_soft
        else if (checked.*)
            tokens.btn_primary_bg
        else
            tokens.input;
        const border_rgba = if (opts.disabled)
            tokens.border
        else if (states.focus or states.hover or on)
            tokens.border_focus
        else
            tokens.border;
        const fg_rgba = if (opts.disabled)
            tokens.faint
        else if (shown_mixed)
            tokens.strong
        else
            tokens.btn_primary_fg;

        var tree = elements.open(ctx);
        defer tree.close();
        var outer = try tree.begin(ctx, div().with_id(id).hit(hit).tag(opts.tag)
            .semantic(.checkbox)
            .accessible_label(if (opts.label.len > 0) opts.label else "Toggle")
            .selected(on).flex_row().items_center().gap(.sm));
        defer outer.end(ctx);
        var box = try outer.begin(ctx, div().at(@src())
            .w(.{ .fixed = side }).h(.{ .fixed = side })
            .items_center().justify_center()
            .rounded(.checkbox)
            .bg(if (on) .selection else .input).fill_override(bg_rgba)
            .border(.thin).border_color(if (on) .border_focus else .border)
            .border_override(border_rgba).overlay_border());
        if (shown_mixed) {
            try box.lower(ctx, div().w(.{ .fixed = 8.0 * scale })
                .h(.{ .fixed = @max(1.0, 1.5 * scale) })
                .bg(.strong).fill_override(fg_rgba));
        } else if (checked.*) {
            try box.lower(ctx, kit.Icon.new(.check).icon_size(.small)
                .text_color(.strong).ink(fg_rgba));
        }
        box.end(ctx);
        if (opts.label.len > 0) {
            try outer.lower(ctx, elements.text(opts.label).text_role(.small)
                .text_color(if (opts.disabled) .faint else .muted)
                .ink(if (opts.disabled) tokens.faint else tokens.muted)
                .whitespace_nowrap());
        }
        return toggled;
    }

    fn draw_composer(panel: *Panel, ctx: *Context) Error!void {
        const pixels = ctx.metrics.unit == .pixel;
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        var comp_tree = elements.open(ctx);
        var comp_box = div().at(@src()).flex_col()
            .tag("git_composer").w(.grow).p(.sm).gap(.sm).border(.hairline)
            .border_sides(.{ .left = false, .top = true, .right = false, .bottom = false });
        if (pixels) {
            comp_box = comp_box.bg(.raised).fill_override(tokens.raised)
                .border(.thin).border_color(.border).border_override(tokens.border)
                .overlay_border();
        }
        const composer = try comp_tree.begin_and_close(ctx, comp_box);
        defer composer.end(ctx);

        if (panel.is_jj) {
            try panel.jj.draw_stack(ctx);
        }

        if (pixels) {
            var ed_buf: titan.Editor.TextBuffer = .{
                .bytes = &panel.commit_msg_bytes,
                .len = panel.commit_msg_len,
            };
            const ed_res = try titan.Editor.new(.none).value(&ed_buf)
                .tag("git_commit_msg")
                .placeholder(if (panel.is_jj) jj_panel.Strings.msg_hint else Strings.msg_hint)
                .placeholder_focused(true)
                .lines(2)
                .show(ctx, @src());
            panel.commit_msg_len = ed_buf.len;
            if (ed_res.focused) {
                for (ctx.frame_events()) |*ev| {
                    if (ev.handled or ev.data != .key) continue;
                    const key = ev.data.key;
                    const submit_mod = key.mods.super or key.mods.ctrl;
                    if (key.action == .press and key.code == .enter and submit_mod) {
                        ctx.handle(ev, @src());
                        _ = panel.submit_commit();
                        ctx.refresh(@src());
                        break;
                    }
                }
            }
        } else {
            var buf: titan.TextField.TextBuffer = .{
                .bytes = &panel.commit_msg_bytes,
                .len = panel.commit_msg_len,
            };
            const res = try titan.TextField.new(.none).value(&buf)
                .tag("git_commit_msg")
                .placeholder(if (panel.is_jj) jj_panel.Strings.msg_hint else Strings.msg_hint)
                .enter(.submit)
                .height(.{ .fixed = ctx.metrics.control_height(.medium) })
                .show(ctx, @src());
            panel.commit_msg_len = buf.len;
            if (res.submitted) {
                _ = panel.submit_commit();
                ctx.refresh(@src());
            }
        }

        {
            const row = try elements.open(ctx).begin_and_close(ctx, kit.CenterRow.new().at(@src()));
            defer row.end(ctx);

            if (!panel.is_jj) {
                if (try draw_targino_checkbox(ctx, @src(), .none, &panel.amend, .{
                    .tag = "git_amend",
                    .label = Strings.amend,
                    .disabled = panel.busy,
                })) {
                    ctx.refresh(@src());
                }
            } else {
                if (try titan.Button.draw(ctx, @src(), jj_panel.Strings.squash, .{
                    .tag = "jj_squash_btn",
                    .variant = .secondary,
                    .size = .compact,
                    .disabled = panel.busy or panel.working_count() == 0,
                })) {
                    panel.pending_action = .{ .jj = .{ .squash = "@" } };
                    ctx.refresh(@src());
                }
            }

            if (panel.can_undo_commit and !panel.is_jj) {
                if (try titan.Button.draw(ctx, @src(), Strings.undo, .{
                    .tag = "git_undo_commit",
                    .variant = .subtle,
                    .size = .compact,
                    .disabled = panel.busy,
                })) {
                    panel.pending_action = .undo_commit;
                    ctx.refresh(@src());
                }
            }

            try titan.spacer(ctx, @src(), .none);

            const n_staged = panel.staged_count();
            var commit_buf: [48]u8 = undefined;
            const commit_label = if (panel.is_jj)
                Strings.commit
            else if (n_staged == 1)
                Strings.commit_1
            else if (n_staged > 1)
                std.mem.print(&commit_buf, "Commit {d} files", .{n_staged}) catch Strings.commit
            else
                Strings.commit;

            if (try titan.Button.draw(ctx, @src(), commit_label, .{
                .tag = "git_commit_btn",
                .variant = .primary,
                .size = .compact,
                .disabled = panel.busy,
            })) {
                _ = panel.submit_commit();
                ctx.refresh(@src());
            }
        }
    }

    fn draw_branches_tab(panel: *Panel, ctx: *Context) Error!void {
        const branches_tab = try elements.open(ctx).begin_and_close(ctx, kit.TabBody.new()
            .at(@src()).tag("git_branches_tab"));
        defer branches_tab.end(ctx);

        // New branch input + Create
        {
            const row = try elements.open(ctx).begin_and_close(ctx, kit.CenterRow.new().at(@src()));
            defer row.end(ctx);

            var buf: titan.TextField.TextBuffer = .{
                .bytes = &panel.new_branch_bytes,
                .len = panel.new_branch_len,
            };
            const res = try titan.TextField.new(.none).value(&buf)
                .tag("git_new_branch_input")
                .placeholder(Strings.new_branch_hint)
                .enter(.submit)
                .height(.{ .fixed = ctx.metrics.control_height(.medium) })
                .show(ctx, @src());
            panel.new_branch_len = buf.len;
            const name = std.mem.trim(u8, buf.text(), " \t\r\n");

            const clicked = try titan.Button.draw(ctx, @src(), Strings.create, .{
                .tag = "git_create_branch_btn",
                .variant = .primary,
                .size = .compact,
                .disabled = panel.busy or name.len == 0,
            });
            if ((clicked or res.submitted) and name.len > 0 and !panel.busy) {
                panel.pending_action = .{ .create_branch = name };
                panel.new_branch_len = 0;
                ctx.refresh(@src());
            }
        }

        // Local branches
        try kit.SectionHeader.new(Strings.local).show(ctx, @src());
        var local_count: usize = 0;
        for (panel.branches.items, 0..) |b, idx| {
            if (b.remote) continue;
            local_count += 1;
            try panel.draw_branch_row(ctx, b, idx);
        }
        if (local_count == 0) {
            if (panel.loading) {
                try kit.LoadingRow.show(ctx, @src(), "Loading branches…", .{
                    .tag = "git_branches_loading",
                });
            } else {
                _ = try kit.EmptyState.new(Strings.no_branches)
                    .variant(.compact)
                    .tag("git_branches_empty")
                    .icon(.git_branch)
                    .description("Enter a branch name above to create one.")
                    .show(ctx, @src());
            }
        }

        // Remote branches
        var remote_shown = false;
        for (panel.branches.items, 0..) |b, idx| {
            if (!b.remote) continue;
            if (!remote_shown) {
                try kit.SectionHeader.new(Strings.remote).show(ctx, @src());
                remote_shown = true;
            }
            try panel.draw_branch_row(ctx, b, idx);
        }
    }

    fn draw_worktrees_tab(panel: *Panel, ctx: *Context) Error!void {
        const wt_tab = try elements.open(ctx).begin_and_close(ctx, kit.TabBody.new()
            .at(@src()).tag("git_worktrees_tab"));
        defer wt_tab.end(ctx);

        {
            const header = kit.SectionHeader.new(Strings.worktrees);
            try header.begin(ctx, @src());
            if (try titan.Button.draw(ctx, @src(), Strings.refresh, .{
                .tag = "git_wt_refresh",
                .icon = .refresh,
                .variant = .subtle,
                .size = .compact,
                .disabled = panel.busy,
            })) {
                panel.pending_action = .refresh_worktrees;
                ctx.refresh(@src());
            }
            try header.end(ctx);
        }

        if (panel.worktrees.items.len == 0) {
            _ = try kit.EmptyState.new(Strings.no_worktrees)
                .tag("git_no_worktrees")
                .icon(.git_branch)
                .description(Strings.no_worktrees_text)
                .show(ctx, @src());
            return;
        }

        for (panel.worktrees.items, 0..) |wt, idx| {
            var row_tag_buf: [32]u8 = undefined;
            const row_tag = std.mem.print(
                &row_tag_buf,
                "git_wt_row_{d}",
                .{idx},
            ) catch "git_wt_row";
            _ = try kit.Card.new().key(.{ .number = idx }).tag(row_tag).begin(ctx, @src());
            defer kit.Card.end(ctx);

            // Top row: branch name, main/current/dirty badges, and ahead/behind counts.
            {
                const top = try elements.open(ctx).begin_and_close(ctx, kit.CenterRow.new()
                    .at(@src()).with_id(try ctx.make_id(@src(), .{ .number = idx })));
                defer top.end(ctx);
                const br_name = if (wt.branch.len > 0)
                    wt.branch
                else if (wt.detached)
                    "detached"
                else
                    std.fs.path.basename(wt.path);
                try kit.CutLabel.show(ctx, @src(), br_name, .{ .role = .bold });
                if (wt.is_main) {
                    _ = try kit.Tag.draw(ctx, @src(), "main", .{ .removable = false });
                }
                if (wt.is_current) {
                    _ = try kit.Tag.draw(ctx, @src(), "current", .{
                        .tone = .accent,
                        .removable = false,
                    });
                }
                if (wt.dirty) {
                    var dtag_buf: [32]u8 = undefined;
                    const dtag = std.mem.print(
                        &dtag_buf,
                        "git_wt_dirty_{d}",
                        .{idx},
                    ) catch "git_wt_dirty";
                    _ = try kit.Tag.draw(ctx, @src(), "dirty", .{
                        .tag = dtag,
                        .tone = .danger,
                        .removable = false,
                    });
                }
                if (wt.ahead > 0 or wt.behind > 0) {
                    var ab_buf: [32]u8 = undefined;
                    const ab = std.mem.print(
                        &ab_buf,
                        "↑{d} ↓{d}",
                        .{ wt.ahead, wt.behind },
                    ) catch "";
                    var ab_tag_buf: [32]u8 = undefined;
                    const ab_tag = std.mem.print(
                        &ab_tag_buf,
                        "git_wt_ab_{d}",
                        .{idx},
                    ) catch "git_wt_ab";
                    _ = try titan.label(ctx, @src(), ab, .{
                        .tag = ab_tag,
                        .color = .muted,
                        .role = .small,
                    });
                }
            }

            try kit.CutLabel.show(ctx, @src(), wt.path, .{ .role = .small, .color = .muted });

            // Action row: Open/Switch, Merge, Remove (confirmation / force if dirty).
            {
                const acts = try elements.open(ctx).begin_and_close(ctx, kit.CenterRow.new()
                    .at(@src()).with_id(try ctx.make_id(@src(), .{ .number = idx })));
                defer acts.end(ctx);
                var open_tag_buf: [32]u8 = undefined;
                const open_tag = std.mem.print(
                    &open_tag_buf,
                    "git_wt_open_{d}",
                    .{idx},
                ) catch "git_wt_open";
                if (try titan.Button.draw(ctx, @src(), Strings.open_worktree, .{
                    .key = .{ .number = idx },
                    .tag = open_tag,
                    .variant = .secondary,
                    .size = .compact,
                    .disabled = wt.is_current or panel.busy,
                })) {
                    panel.pending_action = .{ .open_worktree = wt.path };
                    ctx.refresh(@src());
                }
                if (!wt.is_main and !wt.detached and wt.branch.len > 0) {
                    var merge_tag_buf: [32]u8 = undefined;
                    const merge_tag = std.mem.print(
                        &merge_tag_buf,
                        "git_wt_merge_{d}",
                        .{idx},
                    ) catch "git_wt_merge";
                    if (try titan.Button.draw(ctx, @src(), Strings.merge_worktree, .{
                        .key = .{ .number = idx },
                        .tag = merge_tag,
                        .variant = .subtle,
                        .size = .compact,
                        .disabled = wt.dirty or panel.busy,
                    })) {
                        panel.ask_confirm(.merge_worktree, wt.branch);
                        ctx.refresh(@src());
                    }
                }
                if (!wt.is_main and !wt.is_current) {
                    var rm_tag_buf: [32]u8 = undefined;
                    const rm_tag = std.mem.print(
                        &rm_tag_buf,
                        "git_wt_remove_{d}",
                        .{idx},
                    ) catch "git_wt_remove";
                    const rm_lbl = if (wt.dirty) Strings.force_remove else Strings.remove;
                    if (try titan.Button.draw(ctx, @src(), rm_lbl, .{
                        .key = .{ .number = idx },
                        .tag = rm_tag,
                        .variant = .danger,
                        .size = .compact,
                        .disabled = panel.busy,
                    })) {
                        panel.ask_confirm(
                            if (wt.dirty) .force_remove_tree else .remove_tree,
                            wt.path,
                        );
                        ctx.refresh(@src());
                    }
                }
            }
        }
    }
    fn draw_branch_row(panel: *Panel, ctx: *Context, b: BranchEntry, idx: usize) Error!void {
        const opened = panel.is_open("b", b.name);
        const column_id = try ctx.make_id(@src(), .{ .number = idx });
        const column = try elements.open(ctx).begin_and_close(ctx, kit.FoldEntry.new()
            .with_id(column_id));
        defer column.end(ctx);

        if (try kit.ListRow.end(ctx, try kit.ListRow.begin(ctx, @src(), .{
            .tag = "git_branch_row",
            .lead = .{ .icon = .{ .icon = if (b.current) .check else .git_branch } },
            .title = b.name,
            .selected = opened or b.current,
            .size = .compact,
        }))) {
            panel.toggle_open("b", b.name);
            ctx.refresh(@src());
        }

        if (opened) {
            const row = try elements.open(ctx).begin_and_close(ctx, kit.FoldEntry.actions()
                .at(@src()));
            defer row.end(ctx);

            if (!b.current) {
                if (try titan.Button.draw(ctx, @src(), Strings.checkout, .{
                    .key = .{ .number = idx * 4 },
                    .tag = "git_br_checkout",
                    .variant = .secondary,
                    .size = .compact,
                    .disabled = panel.busy,
                })) {
                    panel.pending_action = .{ .checkout_branch = b.name };
                    ctx.refresh(@src());
                }
            }
            if (!b.remote and !b.current) {
                if (try titan.Button.draw(ctx, @src(), Strings.delete, .{
                    .key = .{ .number = idx * 4 + 1 },
                    .tag = "git_br_delete",
                    .variant = .danger,
                    .size = .compact,
                    .disabled = panel.busy,
                })) {
                    panel.ask_confirm(.delete_branch, b.name);
                    ctx.refresh(@src());
                }
            }
            if (try titan.Button.draw(ctx, @src(), Strings.copy_name, .{
                .key = .{ .number = idx * 4 + 2 },
                .tag = "git_br_copy",
                .variant = .subtle,
                .size = .compact,
            })) {
                panel.pending_action = .{ .copy_text = b.name };
                ctx.refresh(@src());
            }
        }
    }

    fn draw_commits_tab(panel: *Panel, ctx: *Context) Error!void {
        const commits_tab = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
            .tag("git_commits_tab").w(.grow).p(.sm).gap(.xs));
        defer commits_tab.end(ctx);

        if (panel.commits.items.len == 0) {
            if (panel.loading) {
                try kit.LoadingRow.show(ctx, @src(), "Loading commits…", .{
                    .tag = "git_commits_loading",
                });
            } else if (try kit.EmptyState.new(Strings.no_commits)
                .variant(.compact)
                .tag("git_commits_empty")
                .icon(.history)
                .description("Make a commit on the Status tab or fetch history.")
                .action(Strings.fetch)
                .action_tag("git_commits_empty_fetch")
                .disabled(panel.busy)
                .show(ctx, @src()))
            {
                panel.pending_action = .fetch;
                ctx.refresh(@src());
            }
            return;
        }

        for (panel.commits.items, 0..) |c, idx| {
            const opened = panel.is_open("c", c.hash);
            const column_id = try ctx.make_id(@src(), .{ .number = idx });
            const column = try elements.open(ctx).begin_and_close(ctx, kit.FoldEntry.new()
                .with_id(column_id));
            defer column.end(ctx);

            var lbl_buf: [256]u8 = undefined;
            const row_label = if (panel.is_jj and c.is_head and c.has_conflict)
                std.mem.print(&lbl_buf, "@ (conflict)  {s}", .{c.subject}) catch "@ (conflict)"
            else
                std.mem.print(&lbl_buf, "{s}  {s}", .{ c.short, c.subject }) catch c.subject;

            if (try kit.ListRow.end(ctx, try kit.ListRow.begin(ctx, @src(), .{
                .tag = "git_commit_row",
                .title = row_label,
                .selected = opened,
                .size = .compact,
            }))) {
                panel.toggle_open("c", c.hash);
                ctx.refresh(@src());
            }

            if (opened) {
                const row = try elements.open(ctx).begin_and_close(ctx, kit.FoldEntry.actions()
                    .at(@src()));
                defer row.end(ctx);

                if (panel.is_jj) {
                    if (try titan.Button.draw(ctx, @src(), jj_panel.Strings.edit, .{
                        .key = .{ .number = idx * 5 },
                        .tag = "jj_log_edit",
                        .variant = .secondary,
                        .size = .compact,
                        .disabled = panel.busy,
                    })) {
                        panel.pending_action = .{ .jj = .{ .edit = c.hash } };
                        ctx.refresh(@src());
                    }
                    if (try titan.Button.draw(ctx, @src(), jj_panel.Strings.squash, .{
                        .key = .{ .number = idx * 5 + 1 },
                        .tag = "jj_log_squash",
                        .variant = .secondary,
                        .size = .compact,
                        .disabled = panel.busy,
                    })) {
                        panel.pending_action = .{ .jj = .{ .squash = c.hash } };
                        ctx.refresh(@src());
                    }
                    if (try titan.Button.draw(ctx, @src(), jj_panel.Strings.abandon, .{
                        .key = .{ .number = idx * 5 + 2 },
                        .tag = "jj_log_abandon",
                        .variant = .danger,
                        .size = .compact,
                        .disabled = panel.busy,
                    })) {
                        panel.ask_confirm(.abandon, c.hash);
                        ctx.refresh(@src());
                    }
                } else {
                    if (try titan.Button.draw(ctx, @src(), Strings.cherry_pick, .{
                        .key = .{ .number = idx * 5 },
                        .tag = "git_cm_cherry",
                        .variant = .secondary,
                        .size = .compact,
                        .disabled = panel.busy,
                    })) {
                        panel.pending_action = .{ .cherry_pick = c.hash };
                        ctx.refresh(@src());
                    }
                    if (try titan.Button.draw(ctx, @src(), Strings.revert, .{
                        .key = .{ .number = idx * 5 + 1 },
                        .tag = "git_cm_revert",
                        .variant = .secondary,
                        .size = .compact,
                        .disabled = panel.busy,
                    })) {
                        panel.pending_action = .{ .revert_commit = c.hash };
                        ctx.refresh(@src());
                    }
                    if (try titan.Button.draw(ctx, @src(), Strings.reset_hard, .{
                        .key = .{ .number = idx * 5 + 2 },
                        .tag = "git_cm_reset_hard",
                        .variant = .danger,
                        .size = .compact,
                        .disabled = panel.busy,
                    })) {
                        panel.ask_confirm(.reset_hard, c.hash);
                        ctx.refresh(@src());
                    }
                }

                if (try titan.Button.draw(ctx, @src(), Strings.copy_hash, .{
                    .key = .{ .number = idx * 5 + 3 },
                    .tag = "git_cm_copy",
                    .variant = .subtle,
                    .size = .compact,
                })) {
                    panel.pending_action = .{ .copy_text = c.hash };
                    ctx.refresh(@src());
                }
            }
        }

        if (panel.has_more_commits) {
            var more_buf: [64]u8 = undefined;
            const more = std.mem.print(&more_buf, "Only the newest {d} commits are listed", .{
                panel.commits.items.len,
            }) catch unreachable;
            _ = try titan.label(ctx, @src(), more, .{
                .tag = "git_commits_more",
                .color = .muted,
                .role = .small,
            });
        }
    }

    fn draw_stash_tab(panel: *Panel, ctx: *Context) Error!void {
        const stash_tab = try elements.open(ctx).begin_and_close(ctx, kit.TabBody.new()
            .at(@src()).tag("git_stash_tab"));
        defer stash_tab.end(ctx);

        // Stash composer
        {
            const row = try elements.open(ctx).begin_and_close(ctx, kit.CenterRow.new().at(@src()));
            defer row.end(ctx);

            var buf: titan.TextField.TextBuffer = .{
                .bytes = &panel.stash_msg_bytes,
                .len = panel.stash_msg_len,
            };
            const res = try titan.TextField.new(.none).value(&buf)
                .tag("git_stash_msg")
                .placeholder(Strings.stash_msg)
                .enter(.submit)
                .height(.{ .fixed = ctx.metrics.control_height(.medium) })
                .show(ctx, @src());
            panel.stash_msg_len = buf.len;

            const clicked = try titan.Button.draw(ctx, @src(), Strings.stash_btn, .{
                .tag = "git_stash_create",
                .variant = .primary,
                .size = .compact,
                .disabled = panel.busy,
            });
            if ((clicked or res.submitted) and !panel.busy) {
                panel.pending_action = .{ .stash_create = .{
                    .message = std.mem.trim(u8, buf.text(), " \t\r\n"),
                    .flags = panel.stash_flags,
                } };
                panel.stash_msg_len = 0;
                ctx.refresh(@src());
            }
        }

        {
            const row = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).w(.grow)
                .gap(.sm));
            defer row.end(ctx);

            var untracked = panel.stash_flags.untracked;
            if (try draw_targino_checkbox(ctx, @src(), .{ .text = "untracked" }, &untracked, .{
                .label = Strings.opt_untracked,
                .tag = "git_stash_untracked",
            })) {
                panel.stash_flags.untracked = untracked;
                ctx.refresh(@src());
            }
            var staged_only = panel.stash_flags.staged;
            if (try draw_targino_checkbox(ctx, @src(), .{ .text = "staged" }, &staged_only, .{
                .label = Strings.opt_staged,
                .tag = "git_stash_staged",
            })) {
                panel.stash_flags.staged = staged_only;
                ctx.refresh(@src());
            }
            var keep_idx = panel.stash_flags.keep;
            if (try draw_targino_checkbox(ctx, @src(), .{ .text = "keep" }, &keep_idx, .{
                .label = Strings.opt_keep,
                .tag = "git_stash_keep",
            })) {
                panel.stash_flags.keep = keep_idx;
                ctx.refresh(@src());
            }
        }

        if (panel.stashes.items.len == 0) {
            if (panel.loading) {
                try kit.LoadingRow.show(ctx, @src(), "Loading stashes…", .{
                    .tag = "git_stash_loading",
                });
            } else {
                _ = try kit.EmptyState.new(Strings.no_stashes)
                    .variant(.compact)
                    .tag("git_stash_empty")
                    .icon(.archive)
                    .description("Save work in progress using the Stash button above.")
                    .show(ctx, @src());
            }
            return;
        }

        for (panel.stashes.items, 0..) |st, idx| {
            const opened = panel.is_open("z", st.ref);
            const column_id = try ctx.make_id(@src(), .{ .number = idx });
            const column = try elements.open(ctx).begin_and_close(ctx, kit.FoldEntry.new()
                .with_id(column_id));
            defer column.end(ctx);

            var lbl_buf: [256]u8 = undefined;
            const row_label = std.mem.print(&lbl_buf, "{s}  {s}", .{ st.ref, st.message }) catch st.ref;
            if (try kit.ListRow.end(ctx, try kit.ListRow.begin(ctx, @src(), .{
                .tag = "git_stash_row",
                .title = row_label,
                .selected = opened,
                .size = .compact,
            }))) {
                panel.toggle_open("z", st.ref);
                ctx.refresh(@src());
            }

            if (opened) {
                const row = try elements.open(ctx).begin_and_close(ctx, kit.FoldEntry.actions()
                    .at(@src()));
                defer row.end(ctx);

                if (try titan.Button.draw(ctx, @src(), Strings.apply, .{
                    .key = .{ .number = idx * 3 },
                    .tag = "git_stash_apply",
                    .variant = .secondary,
                    .size = .compact,
                    .disabled = panel.busy,
                })) {
                    panel.pending_action = .{ .stash_apply = st.ref };
                    ctx.refresh(@src());
                }
                if (try titan.Button.draw(ctx, @src(), Strings.pop, .{
                    .key = .{ .number = idx * 3 + 1 },
                    .tag = "git_stash_pop",
                    .variant = .secondary,
                    .size = .compact,
                    .disabled = panel.busy,
                })) {
                    panel.pending_action = .{ .stash_pop = st.ref };
                    ctx.refresh(@src());
                }
                if (try titan.Button.draw(ctx, @src(), Strings.drop, .{
                    .key = .{ .number = idx * 3 + 2 },
                    .tag = "git_stash_drop",
                    .variant = .danger,
                    .size = .compact,
                    .disabled = panel.busy,
                })) {
                    panel.ask_confirm(.drop_stash, st.ref);
                    ctx.refresh(@src());
                }
            }
        }
    }

    fn draw_key_hints(panel: *const Panel, ctx: *Context) Error!void {
        const key_hints = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .tag("git_key_hints").w(.grow).px(.sm).py(.xs).border(.hairline)
            .border_sides(.{ .top = true }));
        defer key_hints.end(ctx);

        _ = try titan.label(ctx, @src(), if (panel.is_jj) Strings.keys_jj else Strings.keys_git, .{
            .color = .muted,
            .role = .small,
        });
    }
};

test "git panel: receive replaces the rows, and another session's rows go away" {
    var panel: Panel = .init(std.testing.allocator);
    defer panel.deinit();
    panel.sync_session("a");
    try std.testing.expect(panel.refresh_wanted and panel.loading);
    for ([_][]const u8{ "one.txt", "two.txt" }) |path| {
        try panel.receive(&.{
            .repo = true,
            .branch = "main",
            .ahead = 1,
            .files = &.{.{ .path = path, .working = true, .added = 3 }},
            .commits = &.{
                .{ .hash = "aa", .short = "a", .subject = "S", .author = "N", .age = "now" },
            },
        });
    }
    try std.testing.expect(panel.has_repo and !panel.loading);
    try std.testing.expectEqual(1, panel.files.items.len);
    try std.testing.expectEqualStrings("two.txt", panel.files.items[0].path);
    panel.sync_session("b");
    try std.testing.expect(!panel.has_repo and panel.loading);
    try std.testing.expectEqual(0, panel.files.items.len);
}
