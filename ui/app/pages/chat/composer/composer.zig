//! The composer: the prompt box at the bottom of the app. Enter sends its text (`turn/start`,
//! through `link.perform`); Shift+Enter or Alt+Enter types a new line; a paste goes in as one
//! edit; Up on the first line and Down on the last line step through the prompts of the open
//! session, and Escape gives the user's own text back. A send the server refuses keeps the
//! text, and the reason shows above the box. Each session keeps its own draft: the box leaves
//! it when another session opens, and gets it back when the session opens again.

const std = @import("std");
const builtin = @import("builtin");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const markdown = titan.markdown;
const inline_chip = @import("inline_chip.zig");
const mention_file = @import("mention.zig");
const Images = @import("../../../services/Images.zig");
const wire = ymir_client.wire;

const Allocator = std.mem.Allocator;
const Context = titan.Context;
const TextBuffer = titan.Editor.TextBuffer;
const elements = titan.elements;
const div = elements.div;
const Picker = titan.components.Picker;
const RemoteError = ymir_client.client.RemoteError;
const Timeline = ymir_client.timeline.Timeline;
const assert = std.debug.assert;

/// The bytes of the text in the box; a longer paste keeps its start.
pub const TEXT_BYTES_MAX: u32 = 64 * 1024;
/// The texts the history keeps, and their bytes; the oldest go first.
pub const HISTORY_MAX: u32 = 100;
pub const HISTORY_BYTES_MAX: u32 = 256 * 1024;
/// The most lines the box shows; a longer text scrolls in the box.
pub const LINES_MAX: u16 = 8;
pub const NOTICE_BYTES_MAX: u32 = 256;
const REVIEW_DRAFTS = "Review drafts";
pub const TEXT_CUT = std.fmt.comptimePrint("This draft is at its limit of {d} KiB: " ++
    "text past the limit is cut.", .{TEXT_BYTES_MAX / 1024});
pub const SUGGESTION_BYTES_MAX: usize = 512;
/// The drafts of the sessions the box left, and their size in state.json. A draft over a limit
/// is refused (`draft_full`); no draft goes unless the user discards it.
pub const DRAFTS_MAX: u32 = drafts_file.DRAFTS_MAX;
pub const DRAFTS_BYTES_MAX: u32 = drafts_file.DRAFTS_TOTAL_MAX;
comptime {
    assert(TEXT_BYTES_MAX == drafts_file.DRAFT_MAX_BYTES);
}

pub const NoticeLevel = enum(u8) { info, failure };
/// What the button of the notice does.
pub const NoticeAction = enum(u8) { none, review_drafts };

/// Controls whether background RPC failures surface in the composer notice and
/// whether user-action notices show raw RPC methods or user-facing labels.
pub const NoticePolicy = enum(u8) {
    debug,
    release,

    pub const default: NoticePolicy = if (builtin.mode == .debug) .debug else .release;
};

/// A text of the history in `history_bytes`.
pub const Span = struct {
    start: u32,
    len: u32,
};

/// Maximum undo/redo bytes retained per saved session draft.
pub const DRAFT_UNDO_BYTES_MAX: u32 = 64 * 1024;

/// The text of a session the box left: its session id, text in `draft_bytes`, and saved undo.
pub const Draft = struct {
    key: Span,
    text: Span,
    caret: u32,
    /// When the box left it, in ms since the epoch; 0: not known.
    at_ms: i64 = 0,
    undo: titan.Editor.Undo.Saved = .{},
};
const footer = @import("prompt_footer.zig");
const drafts_file = @import("../../../state/drafts.zig");

pub const DrawOptions = struct {
    can_find_files: bool,
    project_draft: bool = false,
    status: *const @import("../../../layouts/status/status.zig").Status,
    running: bool,
    /// Stop sent the abort and the run has not ended yet.
    stopping: bool = false,
    allow_drop: bool,
    width: f32,
    /// The composer takes the keys.
    focused: bool,
    /// A right-click menu outside the composer is open: the field leaves it the key focus.
    menu_holds_focus: bool = false,
    /// The open session's timeline: its user messages are the history of Up and Down.
    timeline: *const Timeline,
    /// The height available to the editor, footer and notice.
    height: f32,
    visible_lines: u16,
    word_edit_mode: titan.text_edit.WordEditMode = .granular,
};

pub const INTERACTIVE_CHIPS_MAX = 64;

pub const ChipTarget = struct {
    id: titan.Id,
    start: u32,
    end: u32,
    kind: mention_file.ChipKind,
    hovered: bool = false,
    pressed: bool = false,
    ring: bool = false,
};

pub const ActivatedChip = struct {
    kind: mention_file.ChipKind,
    start: u32,
    end: u32,
};

pub const DrawResult = struct {
    action: footer.Action,
    /// Enter: send the text.
    submitted: ?ymir_client.wire.TurnMode = null,
    /// The box holds the focus (a press may give it).
    focused: bool = false,
    /// A file, symbol or subagent chip activated by click or focused Enter.
    activated_chip: ?ActivatedChip = null,
    /// Clicked "Cancel (Esc)" in the pending-edit strip.
    cancel_edit: bool = false,
};

/// A big paste goes in as a chip (or pasted-text file mention) and a space.
/// A paste past the chips' limits goes in as text.
const PasteChip = struct {
    composer: *Composer,
    gpa: Allocator,
    now_ms: u64 = 0,
    bytes: [mention_file.INSERT_BYTES_MAX + 2]u8 = undefined,
    failed: ?Allocator.Error = null,
    /// This frame got a paste.
    pasted: bool = false,

    fn hook(context: *anyopaque, pasted: []const u8) ?[]const u8 {
        const paste_chip: *PasteChip = @ptrCast(@alignCast(context));
        paste_chip.pasted = true;
        if (!mention_file.big_paste(pasted)) return null;
        if (paste_chip.composer.paste_dir_len > 0 and paste_chip.composer.image_io != null) {
            const mention_path = paste_chip.composer.paste_to_file(
                paste_chip.gpa,
                pasted,
                paste_chip.now_ms,
            ) catch |err| {
                paste_chip.failed = err;
                return null;
            };
            if (mention_path) |path| {
                defer paste_chip.gpa.free(path);
                if (path.len + 1 <= paste_chip.bytes.len) {
                    @memcpy(paste_chip.bytes[0..path.len], path);
                    paste_chip.bytes[path.len] = ' ';
                    return paste_chip.bytes[0 .. path.len + 1];
                }
            }
        }
        const added = paste_chip.composer.tokens.add_paste(paste_chip.gpa, pasted) catch |err| {
            paste_chip.failed = err;
            return null;
        };
        const chip = added orelse return null;
        @memcpy(paste_chip.bytes[0..chip.len], chip);
        paste_chip.bytes[chip.len] = ' ';
        return paste_chip.bytes[0 .. chip.len + 1];
    }
};

const Drop = struct {
    composer: *Composer,
    gpa: Allocator,
    ctx: *const Context,
    width: f32,
    scratch: [mention_file.INSERT_BYTES_MAX + 2]u8 = undefined,

    fn format(
        context: *anyopaque,
        source: titan.event.Drop.Source,
        payload: []const u8,
        text: []const u8,
        caret: u32,
    ) ?[]const u8 {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const data = if (source == .clipboard_file)
            Images.clipboard_file_path(&path_buf, payload) orelse return null
        else
            payload;
        const drop: *Drop = @ptrCast(@alignCast(context));
        const composer = drop.composer;
        const room = TEXT_BYTES_MAX - text.len;
        const out = drop.scratch[0..@min(drop.scratch.len, room)];
        const label = if (source == .clipboard_image) "" else std.fs.path.basenameWindows(data);
        const value = switch (source) {
            .clipboard_image => composer.images.insert(drop.gpa, out, .{
                .source = null,
                .data = data,
                .text = text,
                .caret = caret,
                .ctx = drop.ctx,
                .width = drop.width,
            }),
            .pointer, .file_picker, .clipboard_file => selected: {
                if (!Images.path_is_image(data)) {
                    return composer.drop_mention(out, data, text, caret);
                }
                const io = composer.image_io orelse return null;
                const bytes = Images.read_file(io, drop.gpa, data) catch |err| {
                    if (err == error.NotImage) {
                        return composer.drop_mention(out, data, text, caret);
                    }
                    break :selected err;
                };
                defer drop.gpa.free(bytes);
                break :selected composer.images.insert(drop.gpa, out, .{
                    .source = label,
                    .data = bytes,
                    .text = text,
                    .caret = caret,
                    .ctx = drop.ctx,
                    .width = drop.width,
                }) catch |err| {
                    if (err == error.NotImage) {
                        return composer.drop_mention(out, data, text, caret);
                    }
                    break :selected err;
                };
            },
        };
        // The token and its space stay on the caret's line.
        return value catch |err| {
            var err_buf: [NOTICE_BYTES_MAX]u8 = undefined;
            composer.set_notice(.failure, "{s}", .{Images.format_error(&err_buf, err, label)});
            return null;
        };
    }
};

pub const Composer = struct {
    images: Images = .empty,
    image_preview: @import("../../../layouts/overlays/ImagePreview.zig") = .{},
    remove_image: ?struct { id: titan.Id, image: Images.ImageId, start: u32 } = null,
    image_io: ?std.Io = null,
    attach_open: bool = false,
    voice: footer.Voice = .idle,
    voice_elapsed_s: u32 = 0,
    voice_levels: [footer.VoiceHud.BARS]u8 = @splat(0),
    voice_level_gen: u32 = 0,
    mic_clicked: bool = false,
    mic_cancel_clicked: bool = false,
    mic_key_down_ms: u64 = 0,
    pick_files: bool = false,
    dialog_open: bool = false,
    in_flight: Images.AttachmentList = .empty,
    stash_images: Images.AttachmentList = .empty,
    paste_dir_bytes: [std.fs.max_path_bytes]u8 = undefined,
    paste_dir_len: u16 = 0,
    project_root_bytes: [std.fs.max_path_bytes]u8 = undefined,
    project_root_len: u16 = 0,
    field_menu: @import("../../../layouts/overlays/field_menu.zig").Menu = .{},
    editing: @import("queue.zig").Editor = .none,
    stash: std.ArrayList(u8) = .empty,
    stash_caret: u32 = 0,
    bytes: [TEXT_BYTES_MAX]u8 = undefined,
    len: u32 = 0,
    caret_to: ?u32 = null,
    anchor_to: ?u32 = null,
    /// The change from outside is an undo step (`apply`): the undo steps stay.
    undo_kept: bool = false,
    tokens: mention_file.Tokens = .{},
    /// Composer trigger table for drawing inline `@path`, symbol and subagent chips.
    triggers: @import("../../../state/state.zig").TriggerTable =
        @import("../../../state/state.zig").TRIGGERS_DEFAULT,
    /// Byte offset of an open `@` mention popup; suppresses chip drawing while picking.
    mention_popup_start: ?u32 = null,
    /// Current session subagents for drawing and resolving inline subagent chips.
    subagents: mention_file.SubagentRoster = .{},
    /// Cached sorted inline visual chips for the current draft, triggers and subagent roster.
    inline_chips: mention_file.InlineChipCache = .{},
    /// The Tab stops of the last frame: the file/symbol/subagent chips, then the footer controls
    /// with an empty text range.
    chip_targets: [INTERACTIVE_CHIPS_MAX + footer.STOPS_MAX]ChipTarget = undefined,
    chip_target_count: u8 = 0,
    next_chip_targets: [INTERACTIVE_CHIPS_MAX]ChipTarget = undefined,
    next_chip_target_count: u8 = 0,
    /// The index in `chip_targets` of the first footer control.
    footer_first: u8 = 0,
    /// The caret and selection anchor of the box after the last frame.
    caret: u32 = 0,
    anchor: u32 = 0,
    history: std.ArrayList(Span) = .empty,
    history_bytes: std.ArrayList(u8) = .empty,
    /// The history entry in the box; null: the user's own text.
    history_cursor: ?u32 = null,
    /// The user's own text while the box shows a history entry.
    draft: std.ArrayList(u8) = .empty,
    draft_caret: u32 = 0,
    /// The drafts of the sessions the box left, the least recently left first.
    drafts: std.ArrayList(Draft) = .empty,
    draft_bytes: std.ArrayList(u8) = .empty,
    /// Goes up when `drafts` changes: a list of them on screen is then old.
    drafts_revision: u32 = 0,
    /// The time of the frame, for the age of a draft.
    wall_ms: i64 = 0,
    /// The user was told that the text in the box is at its limit.
    text_full_told: bool = false,
    /// The button of the notice asked for the list of the drafts; the app reads it once.
    review_drafts: bool = false,
    /// The undo steps of the text in the box; a text set from outside clears them.
    undo: titan.Editor.Undo = .{},
    notice_bytes: [NOTICE_BYTES_MAX]u8 = undefined,
    notice_len: u32 = 0,
    notice_level: NoticeLevel = .info,
    notice_action: NoticeAction = .none,
    /// The button of the notice, as last drawn.
    notice_stop: titan.Id = .none,
    /// The notice says that the host does not answer; its answer clears the notice.
    notice_host_silent: bool = false,
    notice_policy: NoticePolicy = .default,
    /// Non-blocking streaming prompt suggestion shown as ghost text.
    suggestion_bytes: [SUGGESTION_BYTES_MAX]u8 = undefined,
    suggestion_len: u16 = 0,
    suggestion_streaming: bool = false,
    /// The frame lines of the last frame's layout: a change moves the box, and the next frame
    /// places the caret in the new box.
    height_drawn: f32 = 0,

    pub const MIC_HOLD_MS: u64 = 400;

    /// `Cmd+Shift+D` press (non-repeat): starts recording from idle and records hold start time,
    /// or stops an active recording.
    pub fn dictation_key_down(composer: *Composer, now_ms: u64) bool {
        switch (composer.voice) {
            .idle => {
                composer.mic_clicked = true;
                composer.mic_key_down_ms = @max(now_ms, 1);
                return true;
            },
            .recording => {
                composer.mic_clicked = true;
                composer.mic_key_down_ms = 0;
                return true;
            },
            else => return false,
        }
    }

    /// Release of `D` or a modifier while `mic_key_down_ms != 0`: stops recording if held
    /// >= `MIC_HOLD_MS` (push-to-talk), otherwise keeps recording (tap-to-toggle).
    pub fn dictation_key_up(composer: *Composer, now_ms: u64) bool {
        if (composer.mic_key_down_ms == 0) return false;
        const down_ms = composer.mic_key_down_ms;
        composer.mic_key_down_ms = 0;
        if (composer.voice == .recording and now_ms >= down_ms and
            now_ms - down_ms >= MIC_HOLD_MS)
        {
            composer.mic_clicked = true;
            return true;
        }
        return false;
    }

    pub fn deinit(composer: *Composer, gpa: Allocator) void {
        composer.stash.deinit(gpa);
        composer.history.deinit(gpa);
        composer.history_bytes.deinit(gpa);
        composer.draft.deinit(gpa);
        for (composer.drafts.items) |*saved| saved.undo.deinit(gpa);
        composer.drafts.deinit(gpa);
        composer.draft_bytes.deinit(gpa);
        composer.undo.deinit(gpa);
        composer.tokens.deinit(gpa);
        composer.images.deinit(gpa);
        composer.inline_chips.deinit(gpa);
    }

    /// Shifts a new 0..100 audio level into the recording meter ring.
    pub fn push_voice_level(composer: *Composer, level: u8) void {
        const tail = composer.voice_levels.len - 1;
        std.mem.copyForwards(u8, composer.voice_levels[0..tail], composer.voice_levels[1..]);
        composer.voice_levels[composer.voice_levels.len - 1] = @min(level, 100);
        composer.voice_level_gen +%= 1;
    }

    /// Clears elapsed timer and audio level bars when recording stops or cancels.
    pub fn reset_voice_hud(composer: *Composer) void {
        composer.voice_elapsed_s = 0;
        composer.voice_levels = @splat(0);
        composer.voice_level_gen = 0;
    }

    pub fn set_paste_dir(composer: *Composer, dir: []const u8) void {
        if (dir.len > composer.paste_dir_bytes.len) return;
        @memcpy(composer.paste_dir_bytes[0..dir.len], dir);
        composer.paste_dir_len = @intCast(dir.len);
    }

    pub fn set_project_root(composer: *Composer, dir: []const u8) void {
        if (dir.len > composer.project_root_bytes.len) return;
        @memcpy(composer.project_root_bytes[0..dir.len], dir);
        composer.project_root_len = @intCast(dir.len);
    }

    /// Move the in-flight attachments captured on send to the caller.
    /// reference: src/gui/app_attach.odin:48 (`take_sent`)
    pub fn take_sent(composer: *Composer) Images.AttachmentList {
        const list = composer.in_flight;
        composer.in_flight = .empty;
        return list;
    }

    /// Gather image chips from the current composer text into `composer.in_flight`.
    /// reference: src/gui/app_attach.odin:55 (`take_chips`)
    pub fn take_chips(composer: *Composer) Images.AttachmentList {
        return composer.take_chips_for(composer.text());
    }

    /// Gather image chips from `body` into `composer.in_flight`.
    pub fn take_chips_for(composer: *Composer, body: []const u8) Images.AttachmentList {
        composer.in_flight = composer.images.take_chips(body) catch .empty;
        return composer.in_flight;
    }

    /// Stash attachments alongside a stashed draft so restoring the draft keeps its chips.
    /// reference: src/gui/app_attach.odin:74 (`stash_add`)
    pub fn stash_add(composer: *Composer, attachments: *const Images.AttachmentList) void {
        composer.stash_images.append_slice(attachments.slice());
    }

    /// Insert `insert` at the current caret position as a single undo step.
    pub fn insert_at_caret(
        composer: *Composer,
        gpa: Allocator,
        insert: []const u8,
        now_ms: u64,
    ) Allocator.Error!bool {
        if (insert.len == 0) return false;
        if (composer.history_cursor != null) composer.history_cancel();
        if (insert.len > TEXT_BYTES_MAX - composer.len) return false;
        try composer.undo.reserve(gpa);
        const caret = @min(composer.caret_to orelse composer.caret, composer.len);
        composer.undo.record(.{
            .text = composer.text(),
            .caret = caret,
            .anchor = caret,
        }, .step, true, now_ms);
        const tail = composer.bytes[caret..composer.len];
        @memmove(composer.bytes[caret + insert.len ..][0..tail.len], tail);
        @memcpy(composer.bytes[caret..][0..insert.len], insert);
        composer.len += @intCast(insert.len);
        composer.caret = caret + @as(u32, @intCast(insert.len));
        composer.caret_to = composer.caret;
        composer.undo_kept = true;
        return true;
    }

    /// Attach a batch of dropped or picked file paths: images become chips, other files
    /// (or files with image extensions whose bytes fail sniffing) become `@path` mentions.
    /// reference: src/gui/app_attach.odin:186 (`attach_paths`)
    pub fn attach_paths(
        composer: *Composer,
        gpa: Allocator,
        paths: []const []const u8,
        now_ms: u64,
    ) Allocator.Error!u32 {
        var added: u32 = 0;
        const root = composer.project_root_bytes[0..composer.project_root_len];
        var scratch: [mention_file.INSERT_BYTES_MAX + 2]u8 = undefined;
        var err_buf: [NOTICE_BYTES_MAX]u8 = undefined;
        for (paths) |raw_path| {
            const path = std.mem.trim(u8, raw_path, " \t\r\n");
            if (path.len == 0) continue;
            const label = std.fs.path.basenameWindows(path);
            const caret = @min(composer.caret_to orelse composer.caret, composer.len);
            const cur = composer.text();
            const room = TEXT_BYTES_MAX - cur.len;
            const out = scratch[0..@min(scratch.len, room)];
            if (Images.path_is_image(path)) {
                const io = composer.image_io orelse continue;
                const bytes = Images.read_file(io, gpa, path) catch |err| {
                    if (err == error.NotImage) {
                        if (format_path_insert(out, path, root, cur, caret, false)) |m| {
                            if (try composer.insert_at_caret(gpa, m, now_ms)) added += 1;
                        }
                    } else {
                        composer.set_notice(.failure, "{s}", .{
                            Images.format_error(&err_buf, err, label),
                        });
                    }
                    continue;
                };
                defer gpa.free(bytes);
                const chip = composer.images.insert(gpa, out, .{
                    .source = label,
                    .data = bytes,
                    .text = cur,
                    .caret = caret,
                }) catch |err| {
                    if (err == error.NotImage) {
                        if (format_path_insert(out, path, root, cur, caret, false)) |m| {
                            if (try composer.insert_at_caret(gpa, m, now_ms)) added += 1;
                        }
                    } else {
                        composer.set_notice(.failure, "{s}", .{
                            Images.format_error(&err_buf, err, label),
                        });
                    }
                    continue;
                };
                if (try composer.insert_at_caret(gpa, chip, now_ms)) added += 1;
            } else {
                const mention_text = format_path_insert(out, path, root, cur, caret, false) orelse
                    continue;
                if (try composer.insert_at_caret(gpa, mention_text, now_ms)) added += 1;
            }
        }
        return added;
    }

    /// Write a large text paste to `<paste_dir>/pastes/<ms>/pasted-text.txt` and return
    /// an `@<path>` mention (or null if writing fails).
    /// reference: src/gui/app_attach.odin:227 (`paste_to_file`)
    pub fn paste_to_file(
        composer: *Composer,
        gpa: Allocator,
        pasted: []const u8,
        now_ms: u64,
    ) Allocator.Error!?[]u8 {
        if (composer.paste_dir_len == 0) return null;
        const io = composer.image_io orelse return null;
        const base = composer.paste_dir_bytes[0..composer.paste_dir_len];
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dir_path = std.mem.print(&dir_buf, "{s}/pastes/{d}", .{ base, now_ms }) catch
            return null;
        std.Io.Dir.cwd().createDirPath(io, dir_path) catch return null;
        var file_buf: [std.fs.max_path_bytes]u8 = undefined;
        const file_path = std.mem.print(
            &file_buf,
            "{s}/pasted-text.txt",
            .{dir_path},
        ) catch return null;
        var file = std.Io.Dir.cwd().createFile(io, file_path, .{ .truncate = true }) catch
            return null;
        defer file.close(io);
        file.writeStreamingAll(io, pasted) catch return null;
        var mention_buf: [mention_file.INSERT_BYTES_MAX + 2]u8 = undefined;
        const formatted = Images.format_mention(&mention_buf, file_path, "", false) orelse
            return null;
        return try gpa.dupe(u8, std.mem.trimEnd(u8, formatted, " "));
    }

    /// A dropped path as a mention: relative inside the project root, else absolute; the root
    /// itself stays absolute (src/attach/attach.odin:131, mention).
    fn drop_mention(
        composer: *const Composer,
        out: []u8,
        path: []const u8,
        draft: []const u8,
        caret: u32,
    ) ?[]const u8 {
        const absolute = mention_file.format_drop(out, path, draft, caret) orelse return null;
        const root = composer.project_root_bytes[0..composer.project_root_len];
        if (root.len == 0 or path.len <= root.len + 1) return absolute;
        if (!std.mem.startsWith(u8, path, root) or path[root.len] != '/') return absolute;
        return mention_file.format_path(out, path[root.len + 1 ..], draft, caret);
    }

    fn format_path_insert(
        out: []u8,
        path: []const u8,
        root: []const u8,
        cur: []const u8,
        caret: u32,
        is_dir: bool,
    ) ?[]const u8 {
        var mention_buf: [mention_file.INSERT_BYTES_MAX]u8 = undefined;
        const raw_token = Images.format_mention(&mention_buf, path, root, is_dir) orelse
            return null;
        const token = std.mem.trimEnd(u8, raw_token, " ");
        const need_before = caret > 0 and !std.ascii.isWhitespace(cur[caret - 1]);
        const need_after = caret == cur.len or !std.ascii.isWhitespace(cur[caret]);
        const total = @as(usize, @intFromBool(need_before)) + token.len +
            @as(usize, @intFromBool(need_after));
        if (total > out.len) return null;
        var pos: usize = 0;
        if (need_before) {
            out[pos] = ' ';
            pos += 1;
        }
        @memcpy(out[pos..][0..token.len], token);
        pos += token.len;
        if (need_after) {
            out[pos] = ' ';
            pos += 1;
        }
        return out[0..pos];
    }

    pub fn text(composer: *const Composer) []const u8 {
        return composer.bytes[0..composer.len];
    }

    /// Puts `value` in the box with the caret at its end; a longer text keeps its start, and
    /// the notice says so.
    pub fn set_text(composer: *Composer, value: []const u8) void {
        composer.field_menu.edit.close();
        const kept = markdown.clip_utf8(value, TEXT_BYTES_MAX);
        @memcpy(composer.bytes[0..kept.len], kept);
        composer.len = @intCast(kept.len);
        composer.caret_to = composer.len;
        composer.anchor_to = null;
        composer.undo_kept = false;
        composer.chip_target_count = 0;
        if (kept.len < value.len) composer.set_notice(.info, TEXT_CUT, .{});
    }

    /// Restores any validated context block in `value` back to composer chips before setting the
    /// draft (reference: src/gui/app_history.odin:39-51, app_context_tokens.odin:234-255).
    pub fn set_restored_text(
        composer: *Composer,
        gpa: Allocator,
        value: []const u8,
        caret: ?u32,
    ) Allocator.Error!void {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        var mapped: u32 = caret orelse @intCast(value.len);
        const restored = try composer.tokens.restore_context(
            gpa,
            arena_state.allocator(),
            value,
            &mapped,
        );
        composer.set_text(restored);
        if (caret != null) composer.caret_to = @min(mapped, composer.len);
    }

    pub fn begin_edit(
        composer: *Composer,
        gpa: Allocator,
        editor: @import("queue.zig").Editor,
        body: []const u8,
    ) void {
        assert(body.len <= TEXT_BYTES_MAX);
        assert(composer.editing == .none);
        if (composer.history_cursor != null) composer.history_cancel();
        composer.stash.clearRetainingCapacity();
        composer.stash.appendSliceAssumeCapacity(composer.text());
        composer.stash_caret = composer.caret_to orelse composer.caret;
        composer.editing = editor;
        composer.set_restored_text(gpa, body, null) catch composer.set_text(body);
        composer.set_notice(.info, "Editing queued message: Enter saves, Escape cancels", .{});
    }

    pub fn end_edit(composer: *Composer) void {
        if (composer.editing == .none) return;
        composer.set_text(composer.stash.items);
        composer.caret_to = @min(composer.stash_caret, composer.len);
        composer.editing = .none;
        composer.clear_notice();
    }
    /// True while editing a remote steer/queue row (`key == .none`) needing host cancel.
    pub fn is_remote_edit(composer: *const Composer) bool {
        return switch (composer.editing) {
            .none => false,
            .queue, .steer => |key| key == .none,
        };
    }

    /// The text of the user, also while the box shows a queued message or an earlier prompt.
    pub fn own_draft(composer: *const Composer) Images.Draft {
        if (composer.editing != .none) {
            return .{ .text = composer.stash.items, .caret = composer.stash_caret };
        }
        if (composer.history_cursor != null) {
            return .{ .text = composer.draft.items, .caret = composer.draft_caret };
        }
        return .{ .text = composer.text(), .caret = composer.caret_to orelse composer.caret };
    }

    pub fn restore(
        composer: *Composer,
        gpa: Allocator,
        remaining: *std.ArrayList(u8),
        continuation: *bool,
    ) void {
        if (remaining.items.len == 0) return;
        if (composer.history_cursor != null) composer.history_cancel();
        if (!continuation.*) {
            var arena_state: std.heap.ArenaAllocator = .init(gpa);
            defer arena_state.deinit();
            if (composer.tokens.restore_context(
                gpa,
                arena_state.allocator(),
                remaining.items,
                null,
            )) |restored| {
                if (restored.ptr != remaining.items.ptr and restored.len <= remaining.items.len) {
                    @memcpy(remaining.items[0..restored.len], restored);
                    remaining.items.len = restored.len;
                }
            } else |_| {}
        }
        const sep: []const u8 = if (composer.len == 0 or continuation.*) "" else "\n\n";
        const space = TEXT_BYTES_MAX - composer.len;
        const part = markdown.clip_utf8(remaining.items, space -| sep.len);
        if (part.len != 0) {
            @memcpy(composer.bytes[composer.len..][0..sep.len], sep);
            composer.len += @intCast(sep.len);
            @memcpy(composer.bytes[composer.len..][0..part.len], part);
            composer.len += @intCast(part.len);
            const rest = remaining.items[part.len..];
            @memmove(remaining.items[0..rest.len], rest);
            remaining.items.len = rest.len;
            continuation.* = rest.len != 0;
            composer.caret_to = composer.len;
            composer.undo_kept = false;
        }
        if (remaining.items.len != 0)
            composer.set_notice(.info, "More recovered text waits. Make room in the draft.", .{});
    }

    /// A row of the `@` popup changes the text as one undo step; the caret goes after it.
    pub fn apply(
        composer: *Composer,
        gpa: Allocator,
        edit: mention_file.Edit,
        now_ms: u64,
    ) Allocator.Error!void {
        assert(edit.count > 0);
        try composer.undo.reserve(gpa);
        composer.undo.record(.{
            .text = composer.text(),
            .caret = composer.caret,
            .anchor = composer.caret,
        }, .step, true, now_ms);
        var buffer: TextBuffer = .{
            .bytes = &composer.bytes,
            .len = composer.len,
        };
        var index = edit.count;
        while (index > 0) {
            index -= 1;
            const part = &edit.parts[index];
            assert(part.end <= buffer.len);
            _ = buffer.replace(part.start, part.end, part.text());
        }
        composer.len = buffer.len;
        composer.caret_to = @min(edit.caret, composer.len);
        composer.undo_kept = true;
        composer.own_text();
    }

    /// Put a project path after the draft text, without sending the draft.
    pub fn append_file(
        composer: *Composer,
        gpa: Allocator,
        path: []const u8,
        now_ms: u64,
    ) Allocator.Error!bool {
        const draft = if (composer.history_cursor == null)
            composer.text()
        else
            composer.draft.items;
        var scratch: [mention_file.INSERT_BYTES_MAX + 2]u8 = undefined;
        const end: u32 = @intCast(draft.len);
        const insert = mention_file.format_path(&scratch, path, draft, end) orelse return false;
        if (insert.len > TEXT_BYTES_MAX - draft.len) return false;
        try composer.undo.reserve(gpa);
        errdefer comptime unreachable;
        if (composer.history_cursor != null) composer.history_cancel();
        const caret = composer.caret_to orelse composer.caret;
        composer.undo.record(.{
            .text = composer.text(),
            .caret = caret,
            .anchor = caret,
        }, .step, true, now_ms);
        @memcpy(composer.bytes[composer.len..][0..insert.len], insert);
        composer.len += @intCast(insert.len);
        composer.caret_to = composer.len;
        composer.undo_kept = true;
        return true;
    }

    /// Attach the selected diff lines to the draft, without sending or changing its prefix.
    pub fn append_diff(
        composer: *Composer,
        gpa: Allocator,
        store: *const @import("../../diff/diff_patch.zig").Store,
        selection: @import("../../diff/diff_selection.zig").Selection,
        path: []const u8,
        comment: []const u8,
        now_ms: u64,
    ) (Allocator.Error || std.Io.Writer.Error)!bool {
        const diff = @import("../../diff/diff_selection.zig");
        const lines = diff.line_range(selection, store);
        var reference: std.Io.Writer.Allocating = .init(gpa);
        defer reference.deinit();
        try diff.reference(selection, store, path, lines, &reference.writer);
        return composer.append_line_ref(gpa, path, lines, reference.written(), comment, now_ms);
    }

    /// Format the selected diff lines and comment as a standalone prompt without changing draft.
    pub fn format_diff_prompt(
        gpa: Allocator,
        store: *const @import("../../diff/diff_patch.zig").Store,
        selection: @import("../../diff/diff_selection.zig").Selection,
        path: []const u8,
        comment: []const u8,
    ) (Allocator.Error || std.Io.Writer.Error)![]u8 {
        const diff = @import("../../diff/diff_selection.zig");
        const lines = diff.line_range(selection, store);
        var reference: std.Io.Writer.Allocating = .init(gpa);
        defer reference.deinit();
        try diff.reference(selection, store, path, lines, &reference.writer);
        return format_line_ref_prompt(gpa, path, lines, reference.written(), comment);
    }

    /// Attach picked lines of a plain file to the draft using the diff-ref chip format.
    pub fn append_file_lines(
        composer: *Composer,
        gpa: Allocator,
        source: []const u8,
        line_starts: []const u32,
        selection: @import("../../diff/diff_selection.zig").Selection,
        path: []const u8,
        comment: []const u8,
        now_ms: u64,
    ) (Allocator.Error || std.Io.Writer.Error)!bool {
        const diff = @import("../../diff/diff_selection.zig");
        const lines = diff.file_line_range(selection);
        var reference: std.Io.Writer.Allocating = .init(gpa);
        defer reference.deinit();
        try diff.file_reference(selection, source, line_starts, path, lines, &reference.writer);
        return composer.append_line_ref(gpa, path, lines, reference.written(), comment, now_ms);
    }

    /// Format picked file lines and comment as a standalone prompt without changing the draft.
    pub fn format_file_prompt(
        gpa: Allocator,
        source: []const u8,
        line_starts: []const u32,
        selection: @import("../../diff/diff_selection.zig").Selection,
        path: []const u8,
        comment: []const u8,
    ) (Allocator.Error || std.Io.Writer.Error)![]u8 {
        const diff = @import("../../diff/diff_selection.zig");
        const lines = diff.file_line_range(selection);
        var reference: std.Io.Writer.Allocating = .init(gpa);
        defer reference.deinit();
        try diff.file_reference(selection, source, line_starts, path, lines, &reference.writer);
        return format_line_ref_prompt(gpa, path, lines, reference.written(), comment);
    }

    fn format_line_label(
        label_buffer: *[mention_file.LABEL_BYTES_MAX - 8]u8,
        path: []const u8,
        lines: @import("../../diff/diff_selection.zig").LineRange,
    ) []const u8 {
        var line_buffer: [48]u8 = undefined;
        const suffix = if (lines.old) " (old)" else "";
        const numbers = if (lines.first == lines.last)
            std.mem.print(&line_buffer, " L{d}{s}", .{ lines.first, suffix }) catch unreachable
        else
            std.mem.print(&line_buffer, " L{d}–{d}{s}", .{
                lines.first, lines.last, suffix,
            }) catch unreachable;
        const base = markdown.clip_utf8(std.fs.path.basename(path), label_buffer.len - numbers.len);
        return std.mem.print(label_buffer, "{s}{s}", .{ base, numbers }) catch unreachable;
    }

    fn format_line_ref_prompt(
        gpa: Allocator,
        path: []const u8,
        lines: @import("../../diff/diff_selection.zig").LineRange,
        body: []const u8,
        comment: []const u8,
    ) Allocator.Error![]u8 {
        var label_buffer: [mention_file.LABEL_BYTES_MAX - 8]u8 = undefined;
        const label = format_line_label(&label_buffer, path, lines);
        var tokens: mention_file.Tokens = .{};
        defer tokens.deinit(gpa);
        const chip = try tokens.add_diff(gpa, label, body, path, lines) orelse
            return error.OutOfMemory;
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const raw = if (comment.len != 0)
            try arena.print("{s} {s}", .{ chip, comment })
        else
            chip;
        const expanded = try tokens.expand(arena, raw);
        return gpa.dupe(u8, expanded);
    }

    fn append_line_ref(
        composer: *Composer,
        gpa: Allocator,
        path: []const u8,
        lines: @import("../../diff/diff_selection.zig").LineRange,
        body: []const u8,
        comment: []const u8,
        now_ms: u64,
    ) Allocator.Error!bool {
        var label_buffer: [mention_file.LABEL_BYTES_MAX - 8]u8 = undefined;
        const label = format_line_label(&label_buffer, path, lines);
        const draft = if (composer.history_cursor == null)
            composer.text()
        else
            composer.draft.items;
        const separator = draft.len > 0 and !std.ascii.isWhitespace(draft[draft.len - 1]);
        const comment_space = comment.len + @intFromBool(comment.len != 0);
        const capacity = TEXT_BYTES_MAX - draft.len;
        if (capacity < mention_file.CHIP_BYTES_MAX + comment_space + 2) return false;
        try composer.undo.reserve(gpa);
        const chip = try composer.tokens.add_diff(gpa, label, body, path, lines) orelse
            return false;
        if (composer.history_cursor != null) composer.history_cancel();
        composer.undo.record(.{
            .text = composer.text(),
            .caret = composer.caret_to orelse composer.caret,
            .anchor = composer.caret_to orelse composer.caret,
        }, .step, true, now_ms);
        var unused = composer.bytes[composer.len..];
        if (separator) {
            unused[0] = ' ';
            unused = unused[1..];
        }
        @memcpy(unused[0..chip.len], chip);
        unused[chip.len] = ' ';
        unused = unused[chip.len + 1 ..];
        if (comment.len != 0) {
            @memcpy(unused[0..comment.len], comment);
            unused[comment.len] = ' ';
            unused = unused[comment.len + 1 ..];
        }
        composer.len = @intCast(composer.bytes.len - unused.len);
        composer.caret_to = composer.len;
        composer.undo_kept = true;
        return true;
    }

    /// Attach a timeline blockquote citation chip at the end of the composer draft.
    /// reference: src/gui/app_select.odin:554-565 (cite_selection)
    pub fn append_cite(
        composer: *Composer,
        gpa: Allocator,
        body: []const u8,
        now_ms: u64,
    ) Allocator.Error!bool {
        const draft = if (composer.history_cursor == null)
            composer.text()
        else
            composer.draft.items;
        const separator = draft.len > 0 and !std.ascii.isWhitespace(draft[draft.len - 1]);
        const capacity = TEXT_BYTES_MAX - draft.len;
        if (capacity < mention_file.CHIP_BYTES_MAX + 2) return false;
        try composer.undo.reserve(gpa);
        const chip = try composer.tokens.add_cite(gpa, body) orelse return false;
        if (composer.history_cursor != null) composer.history_cancel();
        composer.undo.record(.{
            .text = composer.text(),
            .caret = composer.caret_to orelse composer.caret,
            .anchor = composer.caret_to orelse composer.caret,
        }, .step, true, now_ms);
        var unused = composer.bytes[composer.len..];
        if (separator) {
            unused[0] = ' ';
            unused = unused[1..];
        }
        @memcpy(unused[0..chip.len], chip);
        unused[chip.len] = ' ';
        unused = unused[chip.len + 1 ..];
        composer.len = @intCast(composer.bytes.len - unused.len);
        composer.caret_to = composer.len;
        composer.undo_kept = true;
        return true;
    }

    /// The text that goes to the server: each chip becomes "[Context #n]" and its text
    /// follows the prose.
    pub fn send_text(composer: *const Composer, arena: Allocator) Allocator.Error![]const u8 {
        return composer.tokens.expand(arena, composer.text());
    }

    /// A cite chip takes at most this share of the wrap width, so that the prompt typed after it
    /// stays on the chip's line (user bug 12-06). A longer label is cut with "…".
    const CITE_WIDTH_SHARE_MAX = 0.5;

    const ChipHookCtx = struct {
        composer: *Composer,
        gpa: Allocator,
        /// The widest cite chip in this frame's wrap width.
        cite_width_max: f32,
        failed: ?Allocator.Error = null,

        fn draw(
            context: *anyopaque,
            ctx: *Context,
            chip: []const u8,
            id: titan.Id,
            start: u32,
            kind: titan.metrics.LabelType,
        ) titan.context.Error!bool {
            const self: *ChipHookCtx = @ptrCast(@alignCast(context));
            return self.composer.chip_draw(ctx, chip, id, start, kind, self.cite_width_max);
        }

        fn find(
            context: *anyopaque,
            draft: []const u8,
            from: u32,
            caret: u32,
        ) ?titan.text_edit.Range {
            const self: *const ChipHookCtx = @ptrCast(@alignCast(context));
            return self.composer.visual_chip_find(draft, from, caret);
        }

        fn width(
            context: *anyopaque,
            ctx: *const Context,
            role: titan.metrics.TextRole,
            token: []const u8,
        ) f32 {
            const self: *const ChipHookCtx = @ptrCast(@alignCast(context));
            return self.composer.chip_width(ctx, role, token, self.cite_width_max);
        }

        fn sync(context: *anyopaque, draft: []const u8) void {
            const self: *ChipHookCtx = @ptrCast(@alignCast(context));
            self.composer.inline_chips.sync(
                self.gpa,
                draft,
                &self.composer.triggers,
                &self.composer.subagents,
            ) catch |err| {
                self.composer.inline_chips.invalidate();
                self.failed = err;
            };
        }
    };

    fn chip_draw(
        composer: *Composer,
        ctx: *Context,
        chip: []const u8,
        id: titan.Id,
        start: u32,
        kind: titan.metrics.LabelType,
        cite_width_max: f32,
    ) titan.context.Error!bool {
        const image = if (std.mem.startsWith(u8, chip, mention_file.TOK_PAD) and
            std.mem.endsWith(u8, chip, mention_file.TOK_END))
            composer.images.image_id(chip)
        else
            null;
        const resolved_image = image orelse
            return composer.text_chip_draw(ctx, chip, id, start, kind, cite_width_max);
        composer.image_preview.add(id, resolved_image);
        if (ctx.metrics.unit != .pixel) return false;
        const remove = if (ctx.target_of(id)) |target| hit: {
            if (!ctx.hovered(target)) break :hit null;
            const button = try ctx.make_id(@src(), .{ .number = start });
            composer.remove_image = .{ .id = button, .image = resolved_image, .start = start };
            break :hit button;
        } else null;
        try inline_chip.draw(ctx, id, Images.chip_label(chip), .{
            .remove = remove,
            .advance = ctx.text_size(kind.role, chip).width,
            .kind = .image,
        });
        return true;
    }

    /// Visual advance of an inline reference chip: room for `TOK_PAD` + `label` + `TOK_END`.
    fn inline_chip_advance(
        ctx: *const Context,
        role: titan.metrics.TextRole,
        label: []const u8,
    ) f32 {
        return ctx.text_size(role, mention_file.TOK_PAD).width +
            ctx.text_size(role, label).width +
            ctx.text_size(role, mention_file.TOK_END).width;
    }

    fn visual_chip_find(
        composer: *const Composer,
        draft: []const u8,
        from: u32,
        caret: u32,
    ) ?titan.text_edit.Range {
        if (composer.inline_chips.valid and composer.inline_chips.text_len == draft.len) {
            const found = composer.inline_chips.next_from(
                from,
                composer.mention_popup_start,
                caret,
            ) orelse return null;
            return found.range;
        }
        const found = mention_file.next_inline_chip(
            draft,
            from,
            &composer.triggers,
            &composer.subagents,
            composer.mention_popup_start,
            caret,
        ) orelse return null;
        return found.range;
    }

    fn chip_width(
        composer: *const Composer,
        ctx: *const Context,
        role: titan.metrics.TextRole,
        token: []const u8,
        cite_width_max: f32,
    ) f32 {
        if (std.mem.startsWith(u8, token, mention_file.TOK_PAD)) {
            const natural = ctx.text_size(role, token).width;
            if (composer.tokens.info_of(token)) |info| {
                if (info.kind == .quote) return @min(natural, cite_width_max);
            }
            return natural;
        }
        if (mention_file.workflow_chip_name(token)) |wf_name| {
            return inline_chip_advance(ctx, role, wf_name);
        }
        if (mention_file.secret_chip_name(token) != null) {
            var label_buf: [mention_file.LABEL_BYTES_MAX]u8 = undefined;
            const shown = mention_file.secret_chip_display(token, &label_buf);
            return inline_chip_advance(ctx, role, shown);
        }
        if (mention_file.subagent_chip_id(token, &composer.triggers)) |wid| {
            if (composer.subagents.find(wid)) |entry| {
                return inline_chip_advance(ctx, role, entry.title());
            }
        }
        if (mention_file.symbol_chip_ref(token, &composer.triggers)) |ref| {
            var label_buf: [mention_file.LABEL_BYTES_MAX]u8 = undefined;
            return inline_chip_advance(ctx, role, mention_file.symbol_chip_label(ref, &label_buf));
        }
        if (mention_file.file_chip_path(token, &composer.triggers)) |path| {
            return inline_chip_advance(ctx, role, path);
        }
        return ctx.text_size(role, token).width;
    }

    fn chip_state(composer: *const Composer, id: titan.Id) ChipTarget {
        for (composer.chip_targets[0..composer.chip_target_count]) |target| {
            if (target.id == id) return target;
        }
        return .{ .id = id, .start = 0, .end = 0, .kind = .file };
    }

    fn record_chip_target(
        composer: *Composer,
        id: titan.Id,
        start: u32,
        byte_len: u32,
        chip_kind: mention_file.ChipKind,
    ) void {
        if (composer.next_chip_target_count >= INTERACTIVE_CHIPS_MAX) return;
        composer.next_chip_targets[composer.next_chip_target_count] = .{
            .id = id,
            .start = start,
            .end = start + byte_len,
            .kind = chip_kind,
        };
        composer.next_chip_target_count += 1;
    }

    /// A known context token chip or an inline file/symbol/subagent reference chip
    /// (reference: src/gui/app_tokens.odin:348-355, app_subagent_refs.odin:218-252).
    fn text_chip_draw(
        composer: *Composer,
        ctx: *Context,
        chip: []const u8,
        id: titan.Id,
        start: u32,
        kind: titan.metrics.LabelType,
        cite_width_max: f32,
    ) titan.context.Error!bool {
        if (ctx.metrics.unit != .pixel) return false;
        if (composer.tokens.info_of(chip)) |info| {
            const natural = ctx.text_size(kind.role, chip).width;
            const advance = if (info.kind == .quote) @min(natural, cite_width_max) else natural;
            const chip_kind = inline_chip.kind_of(info.kind);
            const look: inline_chip.Look = switch (info.kind) {
                .quote, .subagent => .{
                    .advance = advance,
                    .kind = chip_kind,
                    .icon = .message_square,
                    .file_icon = null,
                },
                .workflow => .{
                    .advance = advance,
                    .kind = chip_kind,
                    .icon = .layers_2,
                    .file_icon = null,
                },
                .secret => .{
                    .advance = advance,
                    .kind = chip_kind,
                    .icon = .lock,
                    .file_icon = null,
                },
                .symbol => .{
                    .advance = advance,
                    .kind = chip_kind,
                    .icon = .at_sign,
                    .file_icon = null,
                },
                .diff, .file => .{
                    .advance = advance,
                    .kind = chip_kind,
                    .file_icon = if (info.path.len > 0) .from_path(info.path) else .default,
                },
                .image => .{
                    .advance = advance,
                    .kind = chip_kind,
                    .file_icon = .image,
                },
                .paste, .text => .{
                    .advance = advance,
                    .kind = chip_kind,
                    .icon = .file,
                    .file_icon = null,
                },
            };
            const label = mention_file.chip_label(chip);
            if (advance == natural) {
                try inline_chip.draw(ctx, id, label, look);
                return true;
            }
            // The capped cite keeps the room of its icon and its end; the label takes the rest.
            const room = advance - ctx.text_size(kind.role, mention_file.TOK_PAD).width -
                ctx.text_size(kind.role, mention_file.TOK_END).width;
            var cut_buffer: [mention_file.LABEL_BYTES_MAX + Picker.ELLIPSIS.len]u8 = undefined;
            const shown = Picker.clip_head_utf8(ctx, kind, label, room, &cut_buffer);
            try inline_chip.draw(ctx, id, shown, look);
            // The cut label shows whole on hover (ymir-ui D9).
            try titan.Tooltip.new(id).text(label).side(.above).show(ctx);
            return true;
        }
        const st = composer.chip_state(id);
        if (mention_file.workflow_chip_name(chip)) |wf_name| {
            composer.record_chip_target(id, start, @intCast(chip.len), .workflow);
            try inline_chip.draw(ctx, id, wf_name, .{
                .advance = inline_chip_advance(ctx, kind.role, wf_name),
                .kind = .workflow,
                .tag = "workflow_mention_chip",
                .icon = .layers_2,
                .file_icon = null,
                .hovered = st.hovered,
                .pressed = st.pressed,
                .ring = st.ring,
            });
            var tip_buf: [mention_file.WORKFLOW_NAME_BYTES_MAX + 32]u8 = undefined;
            if (std.mem.print(&tip_buf, "Workflow · /workflow:{s}", .{wf_name})) |tip| {
                try titan.Tooltip.new(id).text(tip).side(.above).show(ctx);
            } else |_| {}
            return true;
        }
        if (mention_file.secret_chip_name(chip) != null) {
            composer.record_chip_target(id, start, @intCast(chip.len), .secret);
            var label_buf: [mention_file.LABEL_BYTES_MAX]u8 = undefined;
            const shown = mention_file.secret_chip_display(chip, &label_buf);
            try inline_chip.draw(ctx, id, shown, .{
                .advance = inline_chip_advance(ctx, kind.role, shown),
                .kind = .secret,
                .tag = "secret_mention_chip",
                .icon = .lock,
                .file_icon = null,
                .hovered = st.hovered,
                .pressed = st.pressed,
                .ring = st.ring,
            });
            var tip_buf: [mention_file.LABEL_BYTES_MAX + 32]u8 = undefined;
            if (std.mem.print(&tip_buf, "Vault secret · {s}", .{chip})) |tip| {
                try titan.Tooltip.new(id).text(tip).side(.above).show(ctx);
            } else |_| {}
            return true;
        }
        if (mention_file.subagent_chip_id(chip, &composer.triggers)) |wid| {
            if (composer.subagents.find(wid)) |entry| {
                composer.record_chip_target(id, start, @intCast(chip.len), .subagent);
                try inline_chip.draw(ctx, id, entry.title(), .{
                    .advance = inline_chip_advance(ctx, kind.role, entry.title()),
                    .kind = .subagent,
                    .tag = "subagent_mention_chip",
                    .icon = entry.role_icon,
                    .file_icon = null,
                    .hovered = st.hovered,
                    .pressed = st.pressed,
                    .ring = st.ring,
                });
                var tip_buf: [mention_file.LABEL_BYTES_MAX + 96]u8 = undefined;
                if (std.mem.print(&tip_buf, "{s} · {s}\n{s}", .{
                    entry.title(),
                    entry.role_tag(),
                    entry.id(),
                })) |tip| {
                    try titan.Tooltip.new(id).text(tip).side(.above).show(ctx);
                } else |_| {}
                return true;
            }
        }
        if (mention_file.symbol_chip_ref(chip, &composer.triggers)) |ref| {
            composer.record_chip_target(id, start, @intCast(chip.len), .symbol);
            var label_buf: [mention_file.LABEL_BYTES_MAX]u8 = undefined;
            const label = mention_file.symbol_chip_label(ref, &label_buf);
            try inline_chip.draw(ctx, id, label, .{
                .advance = inline_chip_advance(ctx, kind.role, label),
                .kind = .symbol,
                .tag = "symbol_mention_chip",
                .icon = .at_sign,
                .file_icon = null,
                .hovered = st.hovered,
                .pressed = st.pressed,
                .ring = st.ring,
            });
            var tip_buf: [mention_file.PATH_BYTES_MAX + 128]u8 = undefined;
            if (std.mem.print(&tip_buf, "{s}:{s}", .{ ref.path, ref.symbol })) |tip| {
                try titan.Tooltip.new(id).text(tip).side(.above).show(ctx);
            } else |_| {}
            return true;
        }
        if (mention_file.file_chip_path(chip, &composer.triggers)) |path| {
            composer.record_chip_target(id, start, @intCast(chip.len), .file);
            try inline_chip.draw(ctx, id, path, .{
                .advance = inline_chip_advance(ctx, kind.role, path),
                .kind = .file,
                .tag = "file_mention_chip",
                .file_icon = .from_path(path),
                .hovered = st.hovered,
                .pressed = st.pressed,
                .ring = st.ring,
            });
            return true;
        }
        return false;
    }

    /// The chips of the draft for the input: the caret skips them, a delete takes one whole, and
    /// each draws as a chip.
    pub fn chips(composer: *const Composer) titan.text_edit.Chips {
        return .{ .context = composer, .find = chip_find };
    }

    fn chip_find(
        context: ?*const anyopaque,
        draft: []const u8,
        from: u32,
    ) ?titan.text_edit.Range {
        const composer: *const Composer = @ptrCast(@alignCast(context.?));
        const known = composer.tokens.next_known(draft, from);
        const image = composer.images.next_chip(draft, from);
        const first = known orelse return image;
        const other = image orelse return first;
        if (first.start != other.start) return if (first.start < other.start) first else other;
        return if (first.end >= other.end) first else other;
    }

    fn take_image_remove(composer: *Composer, ctx: *Context, gpa: Allocator) !void {
        const remove = composer.remove_image orelse return;
        composer.remove_image = null;
        const hit = try titan.element.interact(ctx, @src(), remove.id, .{ .tab = null });
        if (!hit.clicked) return;
        const draft = composer.text();
        if (remove.start >= draft.len) return;
        const chip = mention_file.chip_next(draft, remove.start) orelse return;
        if (chip.start != remove.start) return;
        const image = composer.images.image_id(draft[chip.start..chip.end]) orelse return;
        if (image != remove.image) return;
        var end = chip.end;
        if (end < draft.len and std.ascii.isWhitespace(draft[end])) end += 1;
        try composer.apply(gpa, .{
            .caret = chip.start,
            .count = 1,
            .parts = .{ .{ .start = chip.start, .end = end }, undefined },
        }, ctx.now_ms);
        ctx.refresh(@src());
    }

    pub fn input_for(
        composer: *const Composer,
        arena: Allocator,
        body: []const u8,
    ) Images.PayloadError!wire.Input {
        var input = try composer.images.payload(arena, body);
        input.text = try composer.tokens.expand(arena, input.text);
        return input;
    }

    /// An edit of a history entry makes it the user's own text.
    fn own_text(composer: *Composer) void {
        if (composer.history_cursor == null) return;
        composer.history_cursor = null;
        composer.draft.clearRetainingCapacity();
    }

    pub fn history_count(composer: *const Composer) u32 {
        return @intCast(composer.history.items.len);
    }

    pub fn history_text(composer: *const Composer, index: u32) []const u8 {
        const span = composer.history.items[index];
        return composer.history_bytes.items[span.start..][0..span.len];
    }

    pub fn notice(composer: *const Composer) []const u8 {
        return composer.notice_bytes[0..composer.notice_len];
    }

    pub fn set_notice(
        composer: *Composer,
        level: NoticeLevel,
        comptime format: []const u8,
        args: anytype,
    ) void {
        var w: std.Io.Writer = .fixed(&composer.notice_bytes);
        // A longer notice keeps what fits.
        w.print(format, args) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        composer.notice_len = @intCast(markdown.clip_utf8(w.buffered(), NOTICE_BYTES_MAX).len);
        composer.notice_level = level;
        composer.notice_action = .none;
        composer.notice_host_silent = false;
    }

    pub fn clear_notice(composer: *Composer) void {
        composer.notice_len = 0;
        composer.notice_action = .none;
        composer.notice_host_silent = false;
    }

    pub fn clear_failure_notice(composer: *Composer) void {
        if (composer.notice_level == .failure) composer.clear_notice();
    }

    /// The server took the text: the box empties, or gets the user's own text back when it
    /// showed a history entry.
    pub fn sent(composer: *Composer) void {
        if (composer.history_cursor != null) {
            composer.history_cancel();
        } else {
            composer.set_text("");
        }
        composer.clear_notice();
        composer.clear_suggestion();
    }

    /// Replaces the current prompt suggestion with `value`.
    pub fn set_suggestion(composer: *Composer, value: []const u8) void {
        const kept = markdown.clip_utf8(value, SUGGESTION_BYTES_MAX);
        @memcpy(composer.suggestion_bytes[0..kept.len], kept);
        composer.suggestion_len = @intCast(kept.len);
        composer.suggestion_streaming = false;
    }

    /// Appends incremental streaming suggestion text without blocking user typing.
    pub fn append_suggestion(composer: *Composer, delta: []const u8) void {
        composer.suggestion_streaming = true;
        if (delta.len == 0) return;
        const used: usize = composer.suggestion_len;
        const room = SUGGESTION_BYTES_MAX -| used;
        if (room == 0) return;
        const kept = markdown.clip_utf8(delta, room);
        @memcpy(composer.suggestion_bytes[used..][0..kept.len], kept);
        composer.suggestion_len = @intCast(used + kept.len);
    }

    pub fn finish_suggestion(composer: *Composer) void {
        composer.suggestion_streaming = false;
    }

    pub fn clear_suggestion(composer: *Composer) void {
        composer.suggestion_len = 0;
        composer.suggestion_streaming = false;
    }

    pub fn suggestion_text(composer: *const Composer) []const u8 {
        return composer.suggestion_bytes[0..composer.suggestion_len];
    }

    /// Ghost suffix to display when the composer is empty or matches the suggestion prefix.
    pub fn ghost_text(composer: *const Composer) []const u8 {
        if (composer.suggestion_len == 0 or composer.editing != .none or
            composer.history_cursor != null)
        {
            return "";
        }
        const full = composer.suggestion_text();
        const typed = composer.text();
        if (typed.len == 0) return full;
        if (full.len > typed.len and std.mem.startsWith(u8, full, typed)) {
            return full[typed.len..];
        }
        return "";
    }

    pub fn has_ghost_suggestion(composer: *const Composer) bool {
        return composer.ghost_text().len > 0;
    }

    /// Accepts the active prompt suggestion into the composer and clears the suggestion.
    pub fn accept_suggestion(
        composer: *Composer,
        gpa: Allocator,
        now_ms: u64,
    ) Allocator.Error!bool {
        if (!composer.has_ghost_suggestion()) return false;
        try composer.undo.reserve(gpa);
        const caret = @min(composer.caret_to orelse composer.caret, composer.len);
        composer.undo.record(.{
            .text = composer.text(),
            .caret = caret,
            .anchor = caret,
        }, .step, true, now_ms);
        const kept = markdown.clip_utf8(composer.suggestion_text(), TEXT_BYTES_MAX);
        @memcpy(composer.bytes[0..kept.len], kept);
        composer.len = @intCast(kept.len);
        composer.caret = composer.len;
        composer.caret_to = composer.len;
        composer.undo_kept = true;
        composer.clear_suggestion();
        return true;
    }

    /// The server refused the text: it stays in the box, with the reason.
    pub fn refused(composer: *Composer, remote: *const RemoteError) void {
        if (remote.kind) |kind| {
            composer.set_notice(.failure, "{t}: {s}", .{ kind, remote.message() });
        } else {
            composer.set_notice(.failure, "{s}", .{remote.message()});
        }
    }

    /// Adds `value` at the end of the history; an empty text and a repeat of the last one do
    /// not go in. At a limit the oldest texts go.
    pub fn push_history(
        composer: *Composer,
        gpa: Allocator,
        value: []const u8,
    ) Allocator.Error!void {
        assert(value.len <= TEXT_BYTES_MAX);
        if (value.len == 0) return;
        const count = composer.history_count();
        if (count > 0 and std.mem.eql(u8, composer.history_text(count - 1), value)) return;
        try composer.history.ensureUnusedCapacity(gpa, 1);
        try composer.history_bytes.ensureUnusedCapacity(gpa, value.len);
        // Each pass drops one entry: at most all of them.
        for (0..HISTORY_MAX + 1) |_| {
            const full_count = composer.history.items.len >= HISTORY_MAX;
            const full_bytes = composer.history_bytes.items.len + value.len > HISTORY_BYTES_MAX;
            if (!full_count and !full_bytes) break;
            composer.drop_oldest();
        }
        const start: u32 = @intCast(composer.history_bytes.items.len);
        composer.history_bytes.appendSliceAssumeCapacity(value);
        composer.history.appendAssumeCapacity(.{ .start = start, .len = @intCast(value.len) });
    }

    fn drop_oldest(composer: *Composer) void {
        assert(composer.history.items.len > 0);
        const oldest = composer.history.orderedRemove(0);
        const rest = composer.history_bytes.items[oldest.len..];
        @memmove(composer.history_bytes.items[0..rest.len], rest);
        composer.history_bytes.shrinkRetainingCapacity(rest.len);
        for (composer.history.items) |*span| span.start -= oldest.len;
    }

    /// The history from the user messages of `timeline`, oldest first, without their outer
    /// spaces: a blank one and a repeat of the one before it do not go in.
    pub fn load_history(
        composer: *Composer,
        gpa: Allocator,
        timeline: *const Timeline,
    ) Allocator.Error!void {
        composer.history.clearRetainingCapacity();
        composer.history_bytes.clearRetainingCapacity();
        const mention_chips = @import("mention_chips.zig");
        const context_block = @import("context_block.zig");
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        for (0..timeline.row_count()) |index| {
            const row = timeline.row(@intCast(index));
            if (row.kind != .user_message or row.automatic) continue;
            _ = arena_state.reset(.retain_capacity);
            const arena = arena_state.allocator();
            const original_bytes: usize = if (row.mention_original_bytes) |n|
                @intCast(@min(n, row.body.len))
            else
                0;
            const env = mention_chips.parse_envelope(arena, row.body, original_bytes) catch null;
            const base = if (env) |e| if (e.ok) e.original else row.body else row.body;
            // Preserve exact leading bytes when a valid context block is present so `at` offsets
            // stay valid for restoration (reference: src/gui/app_history.odin:66-73).
            const has_ctx = (context_block.parse(arena, base) catch null) != null;
            const prompt = if (has_ctx) base else std.mem.trim(u8, base, " \t\r\n");
            try composer.push_history(gpa, markdown.clip_utf8(prompt, TEXT_BYTES_MAX));
        }
    }

    /// Up: the prompt before the one in the box; the user's own text waits in `draft`.
    pub fn history_up(composer: *Composer, gpa: Allocator) Allocator.Error!void {
        const count = composer.history_count();
        if (count == 0) return;
        if (composer.history_cursor) |cursor| {
            if (cursor == 0) return;
            composer.history_cursor = cursor - 1;
        } else {
            composer.draft.clearRetainingCapacity();
            try composer.draft.appendSlice(gpa, composer.text());
            composer.draft_caret = composer.caret;
            composer.history_cursor = count - 1;
        }
        try composer.set_restored_text(gpa, composer.history_text(composer.history_cursor.?), null);
    }

    /// Down: the prompt after the one in the box, and after the newest the user's own text.
    pub fn history_down(composer: *Composer) void {
        const cursor = composer.history_cursor orelse return;
        if (cursor + 1 < composer.history_count()) {
            composer.history_cursor = cursor + 1;
            composer.set_text(composer.history_text(cursor + 1));
        } else {
            composer.history_cancel();
        }
    }

    /// Down with context-block restoration for recalled prompts that carry context chips.
    pub fn history_down_restore(composer: *Composer, gpa: Allocator) Allocator.Error!void {
        const cursor = composer.history_cursor orelse return;
        if (cursor + 1 < composer.history_count()) {
            composer.history_cursor = cursor + 1;
            try composer.set_restored_text(gpa, composer.history_text(cursor + 1), null);
        } else {
            composer.history_cancel();
        }
    }

    /// The box shows the user's own text again, with its caret.
    pub fn history_cancel(composer: *Composer) void {
        assert(composer.history_cursor != null);
        composer.history_cursor = null;
        composer.set_text(composer.draft.items);
        composer.caret_to = @min(composer.draft_caret, composer.len);
        composer.draft.clearRetainingCapacity();
    }

    /// The box leaves the session `key`: the user's own text and undo history wait in the
    /// session's draft, and the box empties. A blank text keeps no draft.
    pub fn leave(composer: *Composer, gpa: Allocator, key: []const u8) Allocator.Error!void {
        const browsing = composer.history_cursor != null;
        const own = if (browsing) composer.draft.items else composer.text();
        const caret = if (browsing) composer.draft_caret else composer.caret;
        if (composer.find_draft(key)) |index| composer.drop_draft(gpa, index);
        if (std.mem.trim(u8, own, " \t\r\n").len > 0) {
            var saved_undo: titan.Editor.Undo.Saved = if (!browsing)
                try composer.undo.save(gpa, DRAFT_UNDO_BYTES_MAX)
            else
                .{};
            errdefer saved_undo.deinit(gpa);
            try composer.put_draft_with_undo(gpa, key, own, caret, saved_undo);
        }
        composer.history_cursor = null;
        composer.draft.clearRetainingCapacity();
        composer.clear_suggestion();
        composer.undo.clear();
        composer.set_text("");
    }
    /// The box comes to the session `key`: its draft and undo history come back, unless the box
    /// got a text meanwhile; that text belongs to the session now.
    pub fn arrive(composer: *Composer, gpa: Allocator, key: []const u8) void {
        composer.history_cursor = null;
        composer.draft.clearRetainingCapacity();
        const index = composer.find_draft(key) orelse return;
        if (composer.len == 0) {
            const found = composer.drafts.items[index];
            composer.set_text(composer.draft_bytes.items[found.text.start..][0..found.text.len]);
            composer.caret_to = @min(found.caret, composer.len);
            if (!found.undo.is_empty()) {
                if (composer.undo.restore(gpa, found.undo)) {
                    composer.undo_kept = true;
                } else |_| {
                    composer.undo.clear();
                }
            } else {
                composer.undo.clear();
            }
        }
        composer.drop_draft(gpa, index);
    }

    /// The limit that refuses the user's text as the draft of `key` when the box goes on to
    /// `to`: the draft of `to` then comes back in the box and makes room. Null: it fits.
    pub fn draft_full(
        composer: *const Composer,
        key: []const u8,
        to: ?[]const u8,
    ) ?drafts_file.Full {
        // An edit of a queued message goes back to the queue: the stash is the user's text.
        const own = composer.own_draft().text;
        if (std.mem.trim(u8, own, " \t\r\n").len == 0) return null;
        var count: u32 = 0;
        var bytes: u64 = 0;
        for (composer.drafts.items) |found| {
            const found_key = composer.draft_key(found);
            if (std.mem.eql(u8, found_key, key)) continue;
            if (to) |next| if (std.mem.eql(u8, found_key, next)) continue;
            count += 1;
            bytes += drafts_file.cost(found_key) + drafts_file.cost(composer.draft_text(found));
        }
        return drafts_file.full(count, bytes, drafts_file.cost(key) + drafts_file.cost(own));
    }

    /// Tells the user that the text stays in the box, and offers the list of the drafts.
    pub fn refuse_draft(composer: *Composer, limit: drafts_file.Full) void {
        switch (limit) {
            .count => composer.set_notice(.info, "Draft limit ({d}) reached. " ++
                "Your text stays here.", .{DRAFTS_MAX}),
            .bytes => composer.set_notice(.info, "Draft size limit ({d} KiB) reached. " ++
                "Your text stays here.", .{
                DRAFTS_BYTES_MAX / 1024,
            }),
        }
        composer.notice_action = .review_drafts;
    }

    /// What the saved drafts take of DRAFTS_BYTES_MAX.
    pub fn drafts_cost(composer: *const Composer) u64 {
        var bytes: u64 = 0;
        for (composer.drafts.items) |found| {
            bytes += drafts_file.cost(composer.draft_key(found));
            bytes += drafts_file.cost(composer.draft_text(found));
        }
        return bytes;
    }

    pub fn draft_key(composer: *const Composer, draft: Draft) []const u8 {
        return composer.draft_bytes.items[draft.key.start..][0..draft.key.len];
    }

    pub fn draft_text(composer: *const Composer, draft: Draft) []const u8 {
        return composer.draft_bytes.items[draft.text.start..][0..draft.text.len];
    }

    /// The user discards the draft at `index`.
    pub fn discard_draft(composer: *Composer, gpa: Allocator, index: u32) void {
        composer.drop_draft(gpa, index);
    }

    pub fn draft_count(composer: *const Composer) u32 {
        return @intCast(composer.drafts.items.len);
    }

    fn find_draft(composer: *const Composer, key: []const u8) ?u32 {
        for (composer.drafts.items, 0..) |found, index| {
            const found_key = composer.draft_bytes.items[found.key.start..][0..found.key.len];
            if (std.mem.eql(u8, found_key, key)) return @intCast(index);
        }
        return null;
    }
    /// Adds the draft of `key` as the newest. It drops no draft, also over a limit: the app asks
    /// `draft_full` before the user leaves a session, and a restart keeps what the file has.
    pub fn put_draft(
        composer: *Composer,
        gpa: Allocator,
        key: []const u8,
        value: []const u8,
        caret: u32,
    ) Allocator.Error!void {
        return composer.put_draft_with_undo(gpa, key, value, caret, .{});
    }

    fn put_draft_with_undo(
        composer: *Composer,
        gpa: Allocator,
        key: []const u8,
        value: []const u8,
        caret: u32,
        saved_undo: titan.Editor.Undo.Saved,
    ) Allocator.Error!void {
        const need = key.len + value.len;
        try composer.drafts.ensureUnusedCapacity(gpa, 1);
        try composer.draft_bytes.ensureUnusedCapacity(gpa, need);
        const start: u32 = @intCast(composer.draft_bytes.items.len);
        composer.draft_bytes.appendSliceAssumeCapacity(key);
        composer.draft_bytes.appendSliceAssumeCapacity(value);
        composer.drafts.appendAssumeCapacity(.{
            .key = .{ .start = start, .len = @intCast(key.len) },
            .text = .{ .start = start + @as(u32, @intCast(key.len)), .len = @intCast(value.len) },
            .caret = caret,
            .at_ms = composer.wall_ms,
            .undo = saved_undo,
        });
        composer.drafts_revision +%= 1;
    }
    fn drop_draft(composer: *Composer, gpa: Allocator, index: u32) void {
        assert(index < composer.drafts.items.len);
        var dropped = composer.drafts.orderedRemove(index);
        composer.drafts_revision +%= 1;
        dropped.undo.deinit(gpa);
        const start = dropped.key.start;
        const len = dropped.key.len + dropped.text.len;
        const bytes = composer.draft_bytes.items;
        const rest = bytes[start + len ..];
        @memmove(bytes[start..][0..rest.len], rest);
        composer.draft_bytes.shrinkRetainingCapacity(bytes.len - len);
        for (composer.drafts.items) |*found| {
            if (found.key.start < start) continue;
            found.key.start -= len;
            found.text.start -= len;
        }
    }

    fn is_markdown_list_line(line: []const u8) bool {
        var i: usize = 0;
        while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
        if (i + 1 >= line.len) return false;
        const ch = line[i];
        if (ch == '-' or ch == '*' or ch == '+') {
            return line[i + 1] == ' ' or line[i + 1] == '\t';
        }
        if (std.ascii.isDigit(ch)) {
            var j = i;
            while (j < line.len and std.ascii.isDigit(line[j])) : (j += 1) {}
            if (j + 1 < line.len and (line[j] == '.' or line[j] == ')') and
                (line[j + 1] == ' ' or line[j + 1] == '\t'))
            {
                return true;
            }
        }
        return false;
    }

    /// Indents (`outdent == false`) or outdents (`outdent == true`) Markdown list lines covered by
    /// the caret or selection as one undo step. Returns false when the covered lines are not list
    /// items so Tab / Shift+Tab can fall through to normal focus handling.
    pub fn indent_list_lines(
        composer: *Composer,
        gpa: Allocator,
        outdent: bool,
        now_ms: u64,
    ) Allocator.Error!bool {
        if (composer.len == 0) return false;
        const src = composer.text();
        const cur_caret = @min(composer.caret_to orelse composer.caret, composer.len);
        const cur_anchor = @min(composer.anchor_to orelse composer.anchor, composer.len);
        const had_selection = cur_anchor != cur_caret;
        const lo = @min(cur_anchor, cur_caret);
        var hi = @max(cur_anchor, cur_caret);
        // A multi-line selection ending at column 0 of the next line excludes that trailing line.
        if (had_selection and hi > lo and src[hi - 1] == '\n') hi -= 1;

        var range_start: usize = lo;
        while (range_start > 0 and src[range_start - 1] != '\n') : (range_start -= 1) {}
        var range_end: usize = hi;
        while (range_end < src.len and src[range_end] != '\n') : (range_end += 1) {}

        // Every non-empty line in the range must be a Markdown list item (and at least one exists).
        var list_lines: u32 = 0;
        var scan: usize = range_start;
        while (scan <= range_end) {
            const line_end = std.mem.indexOfScalarPos(
                u8,
                src[0..range_end],
                scan,
                '\n',
            ) orelse range_end;
            const line = src[scan..line_end];
            if (std.mem.trim(u8, line, " \t\r").len != 0) {
                if (!is_markdown_list_line(line)) return false;
                list_lines += 1;
            }
            if (line_end >= range_end) break;
            scan = line_end + 1;
        }
        if (list_lines == 0) return false;

        var out: [TEXT_BYTES_MAX]u8 = undefined;
        var out_len: usize = 0;
        @memcpy(out[0..range_start], src[0..range_start]);
        out_len = range_start;

        var new_caret: u32 = cur_caret;
        var new_anchor: u32 = cur_anchor;
        var changed = false;

        scan = range_start;
        while (scan <= range_end) {
            const line_end = std.mem.indexOfScalarPos(
                u8,
                src[0..range_end],
                scan,
                '\n',
            ) orelse range_end;
            const line = src[scan..line_end];
            const non_empty = std.mem.trim(u8, line, " \t\r").len != 0;
            const has_nl = line_end < range_end;
            const suffix_len: usize = if (has_nl) 1 else 0;
            const delta_signed: i64 = if (!non_empty)
                0
            else if (!outdent) blk: {
                if (out_len + 2 + line.len + suffix_len > TEXT_BYTES_MAX) return false;
                out[out_len] = ' ';
                out[out_len + 1] = ' ';
                @memcpy(out[out_len + 2 ..][0..line.len], line);
                out_len += 2 + line.len;
                changed = true;
                break :blk 2;
            } else blk: {
                var strip: usize = 0;
                if (line.len > 0 and line[0] == '\t') {
                    strip = 1;
                } else {
                    while (strip < 2 and strip < line.len and line[strip] == ' ') : (strip += 1) {}
                }
                const kept = line[strip..];
                if (out_len + kept.len + suffix_len > TEXT_BYTES_MAX) return false;
                @memcpy(out[out_len..][0..kept.len], kept);
                out_len += kept.len;
                if (strip > 0) changed = true;
                break :blk -@as(i64, @intCast(strip));
            };
            if (!non_empty) {
                if (out_len + line.len + suffix_len > TEXT_BYTES_MAX) return false;
                @memcpy(out[out_len..][0..line.len], line);
                out_len += line.len;
            }
            if (has_nl) {
                out[out_len] = '\n';
                out_len += 1;
            }

            if (delta_signed != 0) {
                new_caret = adjust_indent_pos(
                    new_caret,
                    cur_caret,
                    scan,
                    line_end,
                    delta_signed,
                    had_selection and cur_caret == lo,
                );
                new_anchor = adjust_indent_pos(
                    new_anchor,
                    cur_anchor,
                    scan,
                    line_end,
                    delta_signed,
                    had_selection and cur_anchor == lo,
                );
            }
            if (!has_nl) break;
            scan = line_end + 1;
        }
        const tail = src[range_end..];
        if (out_len + tail.len > TEXT_BYTES_MAX) return false;
        @memcpy(out[out_len..][0..tail.len], tail);
        out_len += tail.len;

        if (!changed) return true;
        if (composer.history_cursor != null) composer.history_cancel();
        try composer.undo.reserve(gpa);
        composer.undo.record(.{
            .text = src,
            .caret = cur_caret,
            .anchor = cur_anchor,
        }, .step, true, now_ms);
        @memcpy(composer.bytes[0..out_len], out[0..out_len]);
        composer.len = @intCast(out_len);
        composer.caret = @min(new_caret, composer.len);
        composer.anchor = @min(new_anchor, composer.len);
        composer.caret_to = composer.caret;
        composer.anchor_to = if (had_selection) composer.anchor else null;
        composer.undo_kept = true;
        return true;
    }

    fn adjust_indent_pos(
        current: u32,
        orig: u32,
        line_start: usize,
        line_end: usize,
        delta: i64,
        pin_start: bool,
    ) u32 {
        if (orig < line_start) return current;
        if (delta > 0) {
            if (pin_start and orig == line_start) return current;
            return @intCast(@as(i64, current) + delta);
        }
        const strip: usize = @intCast(-delta);
        if (orig <= line_end) {
            const offset = orig - line_start;
            const removed = @min(offset, strip);
            return @intCast(@as(i64, current) - @as(i64, @intCast(removed)));
        }
        return @intCast(@as(i64, current) - @as(i64, @intCast(strip)));
    }

    /// The lines of text the box shows: one per line of the text, at most LINES_MAX.
    fn text_lines(composer: *const Composer) u16 {
        const breaks = std.mem.count(u8, composer.text(), "\n");
        return @intCast(@min(breaks + 1, LINES_MAX));
    }

    fn footer_state(composer: *const Composer, running: bool) footer.Submission {
        if (std.mem.trim(u8, composer.text(), " \t\r\n").len == 0) {
            return if (running) .stop else .empty;
        }
        return if (running) .queue else .send;
    }

    /// The card stays centered when the timeline reaches its column width (Settings > Chat
    /// width, `column` in logical pixels: src/gui/app_center.odin:58).
    pub fn card_width(metrics: *const titan.Metrics, pane: f32, column: f32) f32 {
        const inset: f32 = @floatFromInt(metrics.space(.md));
        const available = @max(0, pane - 2 * inset);
        const column_width = column * metrics.line / 20;
        return if (metrics.unit == .pixel) @min(available, column_width) else available;
    }

    pub const Extent = struct { height: f32, visible_lines: u16 };

    fn wrap_width(metrics: *const titan.Metrics, width: f32) f32 {
        // The composer uses the same six-point inset at each density.
        const sides = 2 * metrics.gap(.toolbar_pad);
        return @max(1, width - 2 * sides);
    }

    pub fn extent(
        composer: *const Composer,
        ctx: *const Context,
        pane_height: f32,
        width: f32,
    ) Extent {
        const metrics = &ctx.metrics;
        if (metrics.unit == .cell) return .{
            .height = @floatFromInt(composer.frame_lines(ctx)),
            .visible_lines = composer.text_lines(),
        };
        const pitch = @max(
            ctx.label_size(.{ .style = .editor }, "").height,
            composer.min_line_height(ctx),
        );
        const top: f32 = @floatFromInt(metrics.space(.sm));
        const inner = metrics.gap(.toolbar_pad);
        // Two lines at least: the line gap of a chip line must not leave the field one line,
        // which centers its text.
        const minimum = @max(3 * metrics.line, 2 * pitch + 2 * inner + top);
        const cap = @max(minimum, pane_height * 0.30);
        const ExtentChipHook = struct {
            composer: *const Composer,
            cite_width_max: f32,

            fn find_chip(
                context: *anyopaque,
                draft: []const u8,
                from: u32,
                at: u32,
            ) ?titan.text_edit.Range {
                const self: *const @This() = @ptrCast(@alignCast(context));
                return self.composer.visual_chip_find(draft, from, at);
            }

            fn measure_chip(
                context: *anyopaque,
                frame_ctx: *const Context,
                role: titan.metrics.TextRole,
                token: []const u8,
            ) f32 {
                const self: *const @This() = @ptrCast(@alignCast(context));
                return self.composer.chip_width(frame_ctx, role, token, self.cite_width_max);
            }

            fn draw_chip(
                _: *anyopaque,
                _: *Context,
                _: []const u8,
                _: titan.Id,
                _: u32,
                _: titan.metrics.LabelType,
            ) titan.context.Error!bool {
                unreachable;
            }
        };
        const lines_max: u16 = @intFromFloat(@min(@ceil(cap / pitch), std.math.maxInt(u16)));
        var extent_hook: ExtentChipHook = .{
            .composer = composer,
            .cite_width_max = wrap_width(metrics, width) * CITE_WIDTH_SHARE_MAX,
        };
        const caret = @min(composer.caret_to orelse composer.caret, composer.len);
        const lines = titan.Editor.desired_line_count_with_chips(
            ctx,
            composer.text(),
            .ui,
            wrap_width(metrics, width),
            lines_max,
            composer.chips(),
            .{
                .context = &extent_hook,
                .draw = ExtentChipHook.draw_chip,
                .find = ExtentChipHook.find_chip,
                .width = ExtentChipHook.measure_chip,
            },
            caret,
        );
        const wanted = pitch * @as(f32, @floatFromInt(lines)) + 2 * inner + top;
        const editor = std.math.clamp(wanted, minimum, cap);
        const footer_height = footer.height(metrics);
        const edit_strip_h: f32 = if (composer.editing != .none) edit_strip_height(metrics) else 0;
        // `minimum` already reserves at least two lines; a small tolerance keeps `f32` rounding
        // at fractional UI scales (such as 1.05 or 1.15) from truncating `N.0` down to `N - 1`.
        const visible_lines: u16 = @intFromFloat(@max(
            2,
            @floor((editor - top - 2 * inner) / pitch + 1e-3),
        ));
        return .{
            // The window draws the notice above the status row, not in the composer.
            .height = editor + footer_height + edit_strip_h,
            .visible_lines = visible_lines,
        };
    }

    pub fn edit_strip_height(metrics: *const titan.Metrics) f32 {
        if (metrics.unit == .cell) return 0;
        return metrics.control_height(.compact) + 2 * @as(f32, @floatFromInt(metrics.space(.xs)));
    }
    fn has_any_chip(composer: *const Composer) bool {
        const draft = composer.text();
        if (composer.chips().next(draft, 0) != null) return true;
        const caret = @min(composer.caret_to orelse composer.caret, composer.len);
        return composer.visual_chip_find(draft, 0, caret) != null;
    }

    fn min_line_height(composer: *const Composer, ctx: *const Context) f32 {
        // A chip takes the reference line pitch (src/gui/app_layout.odin:94) and a line gap
        // below it, so that the next line does not touch the chip (user bug 12-06). The chip
        // and the text beside it center in the line: the text sits on the chip's baseline.
        if (ctx.metrics.unit == .pixel and composer.has_any_chip()) {
            const gap: f32 = @floatFromInt(ctx.metrics.space(.sm));
            return ctx.metrics.chat.body_line + gap;
        }
        return 0;
    }

    /// Cells reserve complete rows for the field and its controls.
    fn frame_lines(composer: *const Composer, ctx: *const Context) u16 {
        const frame_metrics = &ctx.metrics;
        const line_height = ctx.text_size(.ui, " ").height;
        const padding: f32 = @floatFromInt(frame_metrics.space(.md));
        const text_height = line_height * @as(f32, @floatFromInt(composer.text_lines()));
        assert(frame_metrics.unit == .cell);
        const box = text_height + 2 * padding + footer.diameter(frame_metrics);
        const notice_height = composer.notice_lines() * frame_metrics.line;
        return @intFromFloat(@ceil((box + notice_height) / frame_metrics.line));
    }

    /// The box takes no text past TEXT_BYTES_MAX: a longer paste keeps its start. The notice
    /// comes once when the box becomes full, and again for each paste while it is full.
    fn tell_text_full(composer: *Composer, pasted: bool) void {
        // A cut goes to the start of a code point, at most 3 bytes before the limit.
        const is_full = composer.len > TEXT_BYTES_MAX - 4;
        if (is_full and (pasted or !composer.text_full_told)) {
            composer.set_notice(.info, TEXT_CUT, .{});
        }
        composer.text_full_told = is_full;
    }

    fn notice_lines(composer: *const Composer) f32 {
        return @floatFromInt(@intFromBool(composer.notice_len > 0));
    }

    fn draw_notice_action(composer: *Composer, ctx: *Context) titan.context.Error!void {
        switch (composer.notice_action) {
            .none => {},
            .review_drafts => if (try titan.Button.draw(ctx, @src(), REVIEW_DRAFTS, .{
                .tag = "notice_review_drafts",
                .size = .compact,
            })) {
                composer.review_drafts = true;
                ctx.refresh(@src());
            },
        }
        composer.notice_stop = ctx.find_tag("notice_review_drafts") orelse .none;
    }

    /// The notice and its close at the right, one line high. The terminal draws it on top of
    /// the composer; the window draws it above the status row, so it never covers the row.
    /// `link`: the text opens something on a click (in pixels); true when it was clicked.
    pub fn draw_notice(
        composer: *Composer,
        ctx: *Context,
        width: f32,
        link: bool,
    ) titan.context.Error!bool {
        const pixels = ctx.metrics.unit == .pixel;
        var tree = elements.open(ctx);
        defer tree.close();
        const line = div().w(.grow).h(.{ .fixed = ctx.metrics.line })
            .gap(if (pixels) .toolbar_pad else .none).items_center();
        // A clipping row does not shrink its children: in pixels the text slot clips, so the
        // close stays at the right end.
        if (!pixels) _ = line.overflow_x_hidden();
        var row = try tree.begin(ctx, line);
        defer row.end(ctx);
        const notice_text = elements.text(composer.notice()).tag("notice").whitespace_nowrap()
            .text_color(switch (composer.notice_level) {
            .info => .muted,
            .failure => .danger,
        });
        if (!pixels) {
            try row.lower(ctx, notice_text);
            try composer.draw_notice_action(ctx);
            return false;
        }
        const text_slot = try ctx.make_id(@src(), .none);
        var link_fired = false;
        if (link) {
            const hit = try titan.element.interact(ctx, @src(), text_slot, .{ .tab = null });
            if (hit.hovered) ctx.extras.pointer = .hand;
            link_fired = hit.fired();
        }
        try row.lower(ctx, div().with_id(text_slot).tag("notice_body").w(.grow)
            .overflow_x_hidden().child(notice_text));
        const button = switch (composer.notice_action) {
            .none => 0,
            .review_drafts => ctx.text_size(.ui, REVIEW_DRAFTS).width + 2 * ctx.metrics.line,
        };
        const available = width - button - ctx.metrics.line - ctx.metrics.gap(.toolbar_pad);
        if (ctx.text_size(.ui, composer.notice()).width > available) {
            try titan.Tooltip.new(text_slot).text(composer.notice()).side(.above).show(ctx);
        }
        try composer.draw_notice_action(ctx);
        const id = try ctx.make_id(@src(), .none);
        const hit = try titan.element.interact(ctx, @src(), id, .{ .tab = null });
        try titan.element.box_open(ctx, id, .{
            .tag = "notice_close",
            .semantic = .button,
            .accessible_label = "Dismiss notice",
            .width = .{ .fixed = ctx.metrics.line },
            .height = .grow,
            .align_x = .center,
            .align_y = .center,
            .radius = .inner,
            .fill = if (hit.hovered) .hover else .none,
        });
        _ = try titan.label(ctx, @src(), titan.command.Icon.close.glyph(), .{
            .icon = .close,
            .icon_size = .medium,
            .color = if (hit.hovered) .text else .faint,
            .wrap = .none,
        });
        titan.box_end(ctx);
        try titan.Tooltip.new(id).text("Dismiss notice").side(.above).show(ctx);
        if (hit.fired()) {
            composer.clear_notice();
            ctx.refresh(@src());
        }
        return link_fired;
    }

    pub fn chip_focused(composer: *const Composer, ctx: *const Context) bool {
        if (composer.notice_focused(ctx.focus)) return ctx.tabs.visible;
        const index = composer.stop_index(ctx.focus) orelse return false;
        // A click also focuses a footer control, but the keys stay with the prompt.
        return index < composer.footer_first or ctx.tabs.visible;
    }

    /// The button of the notice has the focus: the first Tab stop after the prompt.
    fn notice_focused(composer: *const Composer, focus: titan.Id) bool {
        return composer.notice_action != .none and focus != .none and focus == composer.notice_stop;
    }

    fn stop_index(composer: *const Composer, focus: titan.Id) ?usize {
        if (focus == .none) return null;
        for (composer.chip_targets[0..composer.chip_target_count], 0..) |target, index| {
            if (target.id == focus) return index;
        }
        return null;
    }

    /// The next control on Tab from `current`: the button of the notice, the inline chips, then
    /// the footer controls; null after the last one.
    pub fn next_chip_focus(composer: *const Composer, current: titan.Id) ?titan.Id {
        if (composer.notice_action != .none and composer.notice_stop != .none and
            !composer.attach_open and !composer.notice_focused(current) and
            composer.stop_index(current) == null) return composer.notice_stop;
        const next = if (composer.stop_index(current)) |index|
            index + 1
        else if (composer.attach_open)
            // The open menu holds the focus in the place of its control, the first one.
            composer.footer_first + 1
        else
            0;
        return if (next < composer.chip_target_count) composer.chip_targets[next].id else null;
    }

    /// Shift+Tab goes to the stop before the focused one, then to the prompt; Escape goes to
    /// the prompt.
    fn leave_stop(composer: *const Composer, ctx: *Context) void {
        for (ctx.frame_events()) |*event| {
            if (!composer.chip_focused(ctx)) return;
            if (event.handled or event.data != .key) continue;
            const key = event.data.key;
            const back = key.code == .tab and key.mods.eql(.{ .shift = true });
            if (!back and !(key.code == .escape and key.mods.is_none())) continue;
            ctx.handle(event, @src());
            const index = composer.stop_index(ctx.focus) orelse 0;
            if (back and index > 0) {
                ctx.focus_from_keyboard(composer.chip_targets[index - 1].id, @src());
            } else {
                ctx.focus = .none;
                ctx.refresh(@src());
            }
        }
    }

    /// Tab closes the open attach menu and goes on to the control after it: that control.
    fn leave_attach_menu(composer: *Composer, ctx: *Context) ?titan.Id {
        // The app can read Tab first and move the focus.
        if (composer.stop_index(ctx.focus)) |index| if (index != composer.footer_first) {
            composer.attach_open = false;
            return ctx.focus;
        };
        for (ctx.frame_events()) |*event| {
            if (event.handled or event.data != .key) continue;
            const key = event.data.key;
            if (key.code != .tab or !key.mods.is_none()) continue;
            const next = composer.next_chip_focus(ctx.focus) orelse return null;
            ctx.handle(event, @src());
            composer.attach_open = false;
            return next;
        }
        return null;
    }

    /// Reads pointer clicks and keyboard Tab/Enter activations on inline reference chips before
    /// the text input consumes events (ymir-ui K2).
    fn take_chip_activations(
        composer: *Composer,
        ctx: *Context,
    ) titan.context.Error!?ActivatedChip {
        const draft = composer.text();
        var activated: ?ActivatedChip = null;
        for (composer.chip_targets[0..composer.chip_target_count]) |*target| {
            target.hovered = false;
            target.pressed = false;
            target.ring = false;
            if (target.start >= target.end or target.end > draft.len) continue;
            const tok = draft[target.start..target.end];
            const valid = switch (target.kind) {
                .file => mention_file.file_chip_path(tok, &composer.triggers) != null,
                .symbol => mention_file.symbol_chip_ref(tok, &composer.triggers) != null,
                .subagent => if (mention_file.subagent_chip_id(tok, &composer.triggers)) |wid|
                    composer.subagents.find(wid) != null
                else
                    false,
                .workflow => mention_file.workflow_chip_name(tok) != null,
                .secret => mention_file.secret_chip_name(tok) != null,
                else => false,
            };
            if (!valid) continue;
            const hit = try titan.element.interact(ctx, @src(), target.id, .{
                .tab = .stop,
                .tab_index = 1,
            });
            target.hovered = hit.hovered;
            target.pressed = hit.pressed;
            target.ring = hit.ring;
            if (hit.fired() and activated == null) {
                activated = .{ .kind = target.kind, .start = target.start, .end = target.end };
            }
        }
        return activated;
    }

    /// The box, under the notice line in cells. Up and Down that the box leaves step the
    /// history.
    pub fn draw(
        composer: *Composer,
        gpa: Allocator,
        ctx: *Context,
        options: DrawOptions,
    ) (titan.context.Error || Allocator.Error)!DrawResult {
        const frame_metrics = &ctx.metrics;
        const pixels = frame_metrics.unit == .pixel;
        try composer.take_image_remove(ctx, gpa);
        if (options.height != composer.height_drawn) ctx.refresh(@src());
        composer.height_drawn = options.height;
        // The footer mounts a view with listeners inside the card: each box frees the builders.
        var tree = elements.open(ctx);
        const column = try tree.begin_free(ctx, div().flex_col().tag("composer").w(.grow)
            .h(.{ .fixed = options.height }).justify_end());
        if (!pixels and composer.notice_len > 0) {
            _ = try composer.draw_notice(ctx, options.width, false);
        }
        if (options.focused and !composer.attach_open) composer.leave_stop(ctx);
        const after_menu = if (options.focused and composer.attach_open)
            composer.leave_attach_menu(ctx)
        else
            null;
        const has_chips = pixels and composer.footer_first > 0;
        const activated_chip = if (has_chips) try composer.take_chip_activations(ctx) else null;
        const image_focused = composer.image_preview.is_focused(ctx);
        const editing = options.focused and !composer.chip_focused(ctx) and !image_focused;
        composer.next_chip_target_count = 0;
        const card_id = try ctx.make_id(@src(), .none);
        var card_tree = elements.open(ctx);
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        var card_box = div().with_id(card_id).flex_col().tag("prompt_card").w(.grow).h(.grow)
            .p(if (pixels) .none else .md).border(if (editing and !pixels) .focus else .thin)
            .border_color(if (editing) (if (pixels) .border_focus else .focus) else .border)
            .bg(if (pixels) .input else .background)
            .rounded(if (pixels) .card else .pill).overflow_y_hidden();
        const is_editing_pending = composer.editing != .none;
        if (pixels) {
            card_box = card_box.fill_override(tokens.surface_2)
                .border_override(if (is_editing_pending)
                    tokens.accent
                else if (editing)
                    tokens.border_focus
                else
                    tokens.border)
                .overlay_border();
        }
        const card = try card_tree.begin_free(ctx, card_box);
        var cancel_edit_clicked = false;
        if (pixels and is_editing_pending) {
            const edit_label = switch (composer.editing) {
                .steer => "Editing pending steer — Enter saves, Esc cancels",
                .queue => "Editing queued message — Enter saves, Esc cancels",
                .none => unreachable,
            };
            const strip_h = edit_strip_height(frame_metrics);
            var strip_tree = elements.open(ctx);
            const strip = try strip_tree.begin_free(ctx, div().at(@src()).tag("composer_edit_strip")
                .w(.grow).h(.{ .fixed = strip_h }).px(.md).gap(.sm).items_center()
                .bg(.surface).fill_override(tokens.badge_accent_bg)
                .border(.thin).border_color(.border_variant)
                .border_sides(.{ .left = false, .right = false, .top = false }));
            defer strip.end(ctx);
            _ = try titan.label(ctx, @src(), edit_label, .{
                .role = .small,
                .color = .accent_text,
                .wrap = .none,
            });
            try titan.spacer(ctx, @src(), .none);
            if (try titan.Button.draw(ctx, @src(), "Cancel (Esc)", .{
                .tag = "composer_edit_cancel",
                .variant = .subtle,
                .size = .compact,
            })) {
                // Local edits (key != .none) end inline; remote edits (key == .none) defer via
                // DrawResult.cancel_edit so callers route remote cancel_edit without orphaning
                // remote_edit state.
                if (!composer.is_remote_edit()) composer.end_edit();
                ctx.refresh(@src());
                cancel_edit_clicked = true;
            }
        }
        // In cells the field box has no padding: the field sits at its top, as over a spacer.
        var field_tree = elements.open(ctx);
        // A name, not a position: the footer row is the next positional box in the card.
        const field_box = div().id("prompt_field").flex_col().w(.grow).h(.grow);
        if (pixels) _ = field_box.px(.toolbar_pad).pt(.sm);
        const field = try field_tree.begin_free(ctx, field_box);
        try composer.undo.reserve(gpa);
        var paste_chip: PasteChip = .{
            .composer = composer,
            .gpa = gpa,
            .now_ms = ctx.now_ms,
        };
        var buffer: TextBuffer = .{
            .bytes = &composer.bytes,
            .len = composer.len,
            .caret_to = composer.caret_to,
            .anchor_to = composer.anchor_to,
            .undo_kept = composer.undo_kept,
        };
        var drop: Drop = .{
            .composer = composer,
            .gpa = gpa,
            .ctx = ctx,
            .width = wrap_width(frame_metrics, options.width),
        };
        var chip_hook_ctx: ChipHookCtx = .{
            .composer = composer,
            .gpa = gpa,
            .cite_width_max = wrap_width(frame_metrics, options.width) * CITE_WIDTH_SHARE_MAX,
        };
        const ghost = composer.ghost_text();
        const base_editor = titan.Editor.new(.none).value(&buffer)
            .tag("prompt")
            .embedded(true)
            .embedded_padding(if (pixels) .toolbar_pad else .none)
            .type_style(if (pixels) .editor else .normal)
            .height(if (pixels) .grow else null)
            .wrap_width(if (pixels) wrap_width(frame_metrics, options.width) else null)
            .enter(.submit)
            .history_keys(true)
            .focus(if (composer.image_preview.menu != null or composer.attach_open or
                options.menu_holds_focus or image_focused)
                null
            else
                editing)
            .lines(options.visible_lines)
            .min_line_height(composer.min_line_height(ctx))
            .undo(&composer.undo)
            .word_scope(mention_file.word_scope)
            .word_edit_mode(options.word_edit_mode)
            .chips(composer.chips())
            .chip_hook(.{
                .context = &chip_hook_ctx,
                .draw = ChipHookCtx.draw,
                .find = if (pixels) ChipHookCtx.find else null,
                .width = if (pixels) ChipHookCtx.width else null,
                .sync = if (pixels) ChipHookCtx.sync else null,
            })
            .drop_hook(if (options.allow_drop) .{
                .target_id = card_id,
                .context = &drop,
                .format = Drop.format,
            } else null)
            .paste_hook(.{ .context = &paste_chip, .function = PasteChip.hook });
        const editor = if (composer.len == 0 and ghost.len > 0)
            base_editor.placeholder(ghost).placeholder_focused(true)
        else
            base_editor;
        const menu_result = try composer.field_menu.draw_editor(
            ctx,
            @src(),
            editor,
            .{
                .can_find_files = options.can_find_files,
                .can_attach = pixels,
                .can_dictate = pixels and composer.voice != .off and composer.voice != .decoding,
            },
        );
        const input = menu_result.field;
        composer.tell_text_full(paste_chip.pasted);
        if (composer.len > 0 and ghost.len > 0) {
            var ghost_tree = elements.open(ctx);
            defer ghost_tree.close();
            try ghost_tree.lower(ctx, elements.text(ghost)
                .tag("prompt_suggestion")
                .text_role(.small)
                .text_color(if (pixels) .faint_text else .muted)
                .whitespace_nowrap());
        }
        try composer.image_preview.draw_menu(ctx);
        field.end(ctx);
        @memcpy(
            composer.chip_targets[0..composer.next_chip_target_count],
            composer.next_chip_targets[0..composer.next_chip_target_count],
        );
        composer.chip_target_count = composer.next_chip_target_count;
        if (paste_chip.failed) |err| return err;
        if (chip_hook_ctx.failed) |err| return err;
        composer.len = buffer.len;
        var action = try footer.draw(
            ctx,
            options.status,
            options.width,
            options.project_draft,
            composer.footer_state(options.running),
            input.focused and composer.history_cursor != null and !input.changed,
            if (composer.image_io != null) &composer.attach_open else null,
            options.stopping,
            .{
                .state = if (ctx.metrics.unit == .pixel) composer.voice else .off,
                .elapsed_s = composer.voice_elapsed_s,
                .levels = composer.voice_levels,
                .level_gen = composer.voice_level_gen,
            },
        );
        // The menu that closed gave the focus back to its own control.
        if (after_menu) |id| ctx.focus_from_keyboard(id, @src());
        composer.footer_first = composer.chip_target_count;
        if (pixels) {
            var buffer_stops: [footer.STOPS_MAX]titan.Id = undefined;
            for (footer.tab_stops(ctx, &buffer_stops)) |id| {
                composer.chip_targets[composer.chip_target_count] =
                    .{ .id = id, .start = 0, .end = 0, .kind = .file };
                composer.chip_target_count += 1;
            }
        }
        if (action == .none) {
            action = switch (menu_result.action) {
                .none => .none,
                .attach => .pick_files,
                .dictate => .mic,
            };
        }
        card.end(ctx);
        composer.caret_to = buffer.caret_to;
        composer.anchor_to = buffer.anchor_to;
        composer.undo_kept = buffer.undo_kept;
        composer.caret = input.caret;
        composer.anchor = input.anchor;
        if (input.changed) {
            composer.own_text();
            // Clear the suggestion once user typing diverges from its prefix.
            if (composer.suggestion_len > 0 and !composer.has_ghost_suggestion()) {
                composer.clear_suggestion();
            }
        }
        column.end(ctx);
        // The frame placed the box for the text before the keys: the next frame fits the new
        // text.
        if (input.changed) ctx.refresh(@src());
        if (composer.editing == .none and input.changed and composer.notice_level == .info) {
            composer.clear_notice();
        }
        if (composer.voice == .recording) {
            for (ctx.frame_events()) |*event| {
                if (event.handled or event.data != .key) continue;
                const key = event.data.key;
                if (key.action == .press and key.mods.is_none() and key.code == .escape) {
                    ctx.handle(event, @src());
                    composer.mic_cancel_clicked = true;
                    ctx.refresh(@src());
                    break;
                }
            }
        }
        if (input.focused and composer.editing == .none and composer.has_ghost_suggestion()) {
            for (ctx.frame_events()) |*event| {
                if (event.handled or event.data != .key) continue;
                const key = event.data.key;
                if (key.action != .press or !key.mods.is_none()) continue;
                switch (key.code) {
                    .escape => {
                        ctx.handle(event, @src());
                        composer.clear_suggestion();
                        ctx.refresh(@src());
                        break;
                    },
                    .tab => {
                        ctx.handle(event, @src());
                        if (try composer.accept_suggestion(gpa, ctx.now_ms)) {
                            ctx.refresh(@src());
                        }
                        break;
                    },
                    else => {},
                }
            }
        }
        if (input.focused and composer.editing == .none and !composer.has_ghost_suggestion()) {
            for (ctx.frame_events()) |*event| {
                if (event.handled or event.data != .key) continue;
                const key = event.data.key;
                if (key.action != .press or key.code != .tab) continue;
                if (key.mods.ctrl or key.mods.alt or key.mods.super) continue;
                if (try composer.indent_list_lines(gpa, key.mods.shift, ctx.now_ms)) {
                    ctx.handle(event, @src());
                    ctx.refresh(@src());
                    break;
                }
            }
        }
        if (input.focused and composer.editing == .none) {
            try composer.history_keys(gpa, ctx, options.timeline);
        }
        var submitted: ?ymir_client.wire.TurnMode = if (input.submitted) .queue else null;
        if (input.focused and options.focused and options.running) {
            for (ctx.frame_events()) |*event| {
                if (event.handled or event.data != .key) continue;
                const key = event.data.key;
                if (key.action != .press or key.code != .enter or !key.mods.is_command()) continue;
                ctx.handle(event, @src());
                if (composer.len != 0) submitted = .steer;
                break;
            }
        }
        return .{
            .action = action,
            .submitted = submitted,
            .focused = input.focused,
            .activated_chip = activated_chip,
            .cancel_edit = cancel_edit_clicked,
        };
    }

    /// The Up and Down keys the box left: the history. Escape gives the user's own text back.
    fn history_keys(
        composer: *Composer,
        gpa: Allocator,
        ctx: *Context,
        timeline: *const Timeline,
    ) Allocator.Error!void {
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            const key = switch (event.data) {
                .key => |key| key,
                else => continue,
            };
            if (!key.mods.is_none()) continue;
            switch (key.code) {
                .up => {
                    if (composer.history_cursor == null) try composer.load_history(gpa, timeline);
                    try composer.history_up(gpa);
                },
                .down => try composer.history_down_restore(gpa),
                .escape => {
                    if (composer.history_cursor == null) continue;
                    composer.history_cancel();
                },
                else => continue,
            }
            ctx.handle(event, @src());
            // The box shows the new text in the next frame.
            ctx.refresh(@src());
        }
    }
};

const testing = std.testing;

test "composer: the history keeps sent texts, skips a repeat, drops the oldest at a limit" {
    const gpa = testing.allocator;
    var composer: Composer = .{};
    defer composer.deinit(gpa);
    try composer.push_history(gpa, "");
    try testing.expectEqual(0, composer.history_count());
    for (0..HISTORY_MAX + 2) |index| {
        var buffer: [16]u8 = undefined;
        try composer.push_history(gpa, try std.mem.print(&buffer, "t{d}", .{index}));
        try composer.push_history(gpa, try std.mem.print(&buffer, "t{d}", .{index}));
    }
    try testing.expectEqual(HISTORY_MAX, composer.history_count());
    try testing.expectEqualStrings("t2", composer.history_text(0));
    try testing.expectEqualStrings("t101", composer.history_text(HISTORY_MAX - 1));

    // The byte limit drops the oldest texts too.
    const long: [TEXT_BYTES_MAX]u8 = @splat('x');
    for (0..HISTORY_BYTES_MAX / TEXT_BYTES_MAX) |index| {
        try composer.push_history(gpa, long[0 .. TEXT_BYTES_MAX - index]);
    }
    try testing.expect(composer.history_bytes.items.len <= HISTORY_BYTES_MAX);
    const newest = composer.history_text(composer.history_count() - 1);
    try testing.expectEqual(TEXT_BYTES_MAX - 3, newest.len);
}

test "composer: Up and Down step the history and give back the draft" {
    const gpa = testing.allocator;
    var composer: Composer = .{};
    defer composer.deinit(gpa);
    composer.history_down();
    try composer.history_up(gpa);
    try testing.expectEqual(null, composer.history_cursor);
    try composer.push_history(gpa, "first");
    try composer.push_history(gpa, "second\nline");
    composer.set_text("draft");
    try composer.history_up(gpa);
    try testing.expectEqualStrings("second\nline", composer.text());
    try testing.expectEqual(@as(?u32, 11), composer.caret_to);
    try composer.history_up(gpa);
    try composer.history_up(gpa);
    try testing.expectEqualStrings("first", composer.text());
    composer.history_down();
    composer.history_down();
    try testing.expectEqualStrings("draft", composer.text());
    try testing.expectEqual(null, composer.history_cursor);
}

test "composer: each session keeps its draft, with its caret" {
    const gpa = testing.allocator;
    var composer: Composer = .{};
    defer composer.deinit(gpa);
    composer.arrive(gpa, "s_a");
    composer.set_text("for a");
    composer.caret = 3;
    try composer.leave(gpa, "s_a");
    try testing.expectEqualStrings("", composer.text());
    composer.arrive(gpa, "s_b");
    try testing.expectEqualStrings("", composer.text());
    composer.set_text("   ");
    try composer.leave(gpa, "s_b");
    // A blank text keeps no draft.
    try testing.expectEqual(1, composer.draft_count());
    composer.arrive(gpa, "s_a");
    try testing.expectEqualStrings("for a", composer.text());
    try testing.expectEqual(@as(?u32, 3), composer.caret_to);
    try testing.expectEqual(0, composer.draft_count());

    // While the box shows a history entry, the user's own text is the draft.
    try composer.push_history(gpa, "sent before");
    composer.caret = 1;
    try composer.history_up(gpa);
    try composer.leave(gpa, "s_a");
    composer.arrive(gpa, "s_a");
    try testing.expectEqualStrings("for a", composer.text());
    try testing.expectEqual(@as(?u32, 1), composer.caret_to);

    // A text that came in meanwhile wins over the draft.
    try composer.leave(gpa, "s_a");
    composer.set_text("new");
    composer.arrive(gpa, "s_a");
    try testing.expectEqualStrings("new", composer.text());
}

test "composer: a draft over the count or the byte limit is refused; no draft goes" {
    const gpa = testing.allocator;
    var composer: Composer = .{};
    defer composer.deinit(gpa);
    var buffer: [16]u8 = undefined;
    for (0..200) |index| {
        const key = try std.mem.print(&buffer, "s_{d}", .{index});
        composer.set_text("text");
        try testing.expectEqual(null, composer.draft_full(key, null));
        try composer.leave(gpa, key);
    }
    try testing.expectEqual(200, composer.draft_count());
    // An empty box has no draft to refuse.
    try testing.expectEqual(null, composer.draft_full("s_more", null));
    composer.set_text("one more");
    try testing.expectEqual(.count, composer.draft_full("s_more", null));
    // The draft of the next session comes back in the box: it makes room.
    try testing.expectEqual(null, composer.draft_full("s_more", "s_7"));
    composer.discard_draft(gpa, 3);
    try testing.expectEqual(null, composer.draft_full("s_more", null));
    try composer.leave(gpa, "s_more");
    composer.arrive(gpa, "s_0");
    try testing.expectEqualStrings("text", composer.text());

    var large: Composer = .{};
    defer large.deinit(gpa);
    const long: [TEXT_BYTES_MAX]u8 = @splat('x');
    const refused = for (0..DRAFTS_BYTES_MAX / TEXT_BYTES_MAX + 1) |index| {
        const key = try std.mem.print(&buffer, "l_{d}", .{index});
        large.set_text(&long);
        if (large.draft_full(key, null)) |limit| break limit;
        try large.leave(gpa, key);
    } else null;
    try testing.expectEqual(.bytes, refused);
    // The keys take a part of the limit: 7 texts of 64 KiB fit, not 8.
    try testing.expectEqual(7, large.draft_count());
    try testing.expect(large.drafts_cost() <= DRAFTS_BYTES_MAX);
}

test "composer: a text over the size limit keeps its start and says so" {
    var composer: Composer = .{};
    defer composer.deinit(testing.allocator);
    const long: [TEXT_BYTES_MAX + 1]u8 = @splat('x');
    composer.set_text(long[1..]);
    try testing.expectEqualStrings("", composer.notice());
    composer.set_text(&long);
    try testing.expectEqual(TEXT_BYTES_MAX, composer.len);
    try testing.expectEqualStrings(TEXT_CUT, composer.notice());
}

// reference: src/gui/main.odin:908-910 (a busy Queue send adds a queue row and empties the
// composer: compose_accepted, src/gui/app_history.odin:144; no composer notice)
test "composer: a sent text empties the box; a refused one stays with its reason" {
    const gpa = testing.allocator;
    var composer: Composer = .{};
    defer composer.deinit(gpa);
    composer.set_text("hello");
    var remote: RemoteError = .{ .kind = .conflict };
    const message = "a command runs";
    @memcpy(remote.message_buffer[0..message.len], message);
    remote.message_len = message.len;
    composer.refused(&remote);
    try testing.expectEqualStrings("hello", composer.text());
    try testing.expectEqualStrings("conflict: a command runs", composer.notice());
    try testing.expectEqual(NoticeLevel.failure, composer.notice_level);
    // A sent text clears the notice; no "Message queued" notice (removed in 26a34299; the
    // reference has none: git grep -i 'message queued' a0301b53d -- src).
    composer.sent();
    try testing.expectEqualStrings("", composer.text());
    try testing.expectEqual(0, composer.notice_len);
    composer.set_notice(.failure, "{s}", .{"stale"});
    composer.sent();
    try testing.expectEqual(0, composer.notice_len);
    // A history entry sent: the user's own text comes back.
    try composer.push_history(gpa, "old");
    composer.set_text("mine");
    composer.caret = 2;
    try composer.history_up(gpa);
    try testing.expectEqualStrings("old", composer.text());
    composer.sent();
    try testing.expectEqualStrings("mine", composer.text());
    try testing.expectEqual(@as(?u32, 2), composer.caret_to);
    // A long notice keeps what fits.
    const long: [NOTICE_BYTES_MAX + 10]u8 = @splat('y');
    composer.set_notice(.failure, "{s}", .{&long});
    try testing.expectEqual(NOTICE_BYTES_MAX, composer.notice_len);
}

// reference: src/gui/app_attach_test.odin:36-57 (test_prompt_tokens: the same body has the
// same token, the same label takes a number, a chip goes whole, and a chip becomes
// "[Context #n]" at send)
test "composer: a diff chip is one token; the same label takes a number" {
    const gpa = testing.allocator;
    var composer: Composer = .{};
    defer composer.deinit(gpa);
    const lines: @import("../../diff/diff_selection.zig").LineRange =
        .{ .first = 3, .last = 4, .old = false };
    const env = "<diff-ref file=\"a.odin\" lines=\"3-4\">\n+x\n+y\n</diff-ref>";
    const label = "a.odin L3–4";
    const tokens = &composer.tokens;
    const tok = try gpa.dupe(u8, (try tokens.add_diff(gpa, label, env, "a.odin", lines)).?);
    defer gpa.free(tok);
    try testing.expectEqualStrings(tok, (try tokens.add_diff(gpa, label, env, "a.odin", lines)).?);
    const other = (try tokens.add_diff(gpa, label, "<other>", "a.odin", lines)).?;
    try testing.expect(!std.mem.eql(u8, other, tok));
    try testing.expect(std.mem.find(u8, other, "\u{a0}2") != null);
    var text_buffer: [512]u8 = undefined;
    const s = try std.mem.print(&text_buffer, "see {s} and {s} ok", .{ tok, other });
    composer.set_text(s);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const sent = try composer.send_text(arena.allocator());
    try testing.expect(std.mem.startsWith(u8, sent, "see [Context #1] and [Context #2] ok\n\n"));
    const lo: u32 = 4;
    const hi: u32 = lo + @as(u32, @intCast(tok.len));
    const snap = titan.text_edit.snap_to_chip;
    try testing.expectEqual(lo, snap(composer.chips(), s, lo + 2, .backward));
    try testing.expectEqual(hi, snap(composer.chips(), s, lo + 2, .forward));
    try testing.expectEqual(hi, snap(composer.chips(), s, hi - 1, .none));
    try testing.expectEqual(2, snap(composer.chips(), s, 2, .backward));
}

// no reference test: git grep -n -E 'token_spans|composer_snap' a0301b53d -- 'src/*_test.odin'
// has no broken or foreign chip; the rule is src/gui/app_tokens.odin:111-130 (token_spans:
// only the exact text of a known token is a chip) and :61 (a label keeps no plain space)
test "composer: only a known chip is a chip; a broken or foreign one is text" {
    const gpa = testing.allocator;
    var composer: Composer = .{};
    defer composer.deinit(gpa);
    const lines: @import("../../diff/diff_selection.zig").LineRange =
        .{ .first = 2, .last = 2, .old = true };
    const added = try composer.tokens.add_diff(gpa, "a.zig L2 (old)", "<a>", "src/a.zig", lines);
    const first = try gpa.dupe(u8, added.?);
    defer gpa.free(first);
    // The label keeps no plain space: the chip never wraps at one.
    try testing.expectEqualStrings(mention_file.TOK_PAD ++ "a.zig\u{a0}L2\u{a0}(old)" ++
        mention_file.TOK_END, first);
    const second = (try composer.tokens.add_cite(gpa, "> b")).?;
    // An edit took the last byte of the first chip's end: the rest is text, and the next chip
    // is found whole at its own start.
    var text_buffer: [512]u8 = undefined;
    const cut = first[0 .. first.len - 1];
    const broken = try std.mem.print(&text_buffer, "x {s} y {s} z", .{ cut, second });
    const second_start: u32 = @intCast(std.mem.find(u8, broken, second).?);
    try testing.expectEqual(titan.text_edit.Range{
        .start = second_start,
        .end = second_start + @as(u32, @intCast(second.len)),
    }, composer.chips().next(broken, 0).?);
    // A chip that no token of the run has (a paste from elsewhere) is text.
    const foreign = "x " ++ mention_file.TOK_PAD ++ "zzz" ++ mention_file.TOK_END ++ " y";
    try testing.expectEqual(null, composer.chips().next(foreign, 0));
    // Undo gives the whole chip back: the run keeps its tokens.
    const whole = try std.mem.print(&text_buffer, "x {s} y", .{first});
    try testing.expectEqual(titan.text_edit.Range{
        .start = 2,
        .end = 2 + @as(u32, @intCast(first.len)),
    }, composer.chips().next(whole, 0).?);
}
