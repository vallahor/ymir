//! The composer's prompt recall (Up and Down): Up on the first line walks back through the
//! prompts of the open session, Down on the last line walks forward, and past the newest the
//! draft comes back as it was. Pure: the app gives it the prompts and sets the composer from what
//! it returns.

const std = @import("std");

const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

/// What the composer shows after a step.
pub const Shown = struct {
    text: []const u8,
    caret: u32,
};

pub const Recall = struct {
    /// Browsing: the composer shows a past prompt.
    active: bool = false,
    /// 1: the newest prompt (list[0]) ... list.len: the oldest.
    pos: u32 = 0,
    /// What the composer held when browsing began.
    draft: std.ArrayList(u8) = .empty,
    draft_caret: u32 = 0,
    /// The hash of the text the last step put in the composer: another hash is an edit.
    shown: u64 = 0,
    /// The draft the last cancel gave back: valid until the next call.
    given: std.ArrayList(u8) = .empty,

    pub fn deinit(recall: *Recall, gpa: Allocator) void {
        recall.draft.deinit(gpa);
        recall.given.deinit(gpa);
        recall.* = undefined;
    }

    /// Leaves browsing; the composer keeps what it shows.
    pub fn reset(recall: *Recall) void {
        recall.active = false;
        recall.pos = 0;
        recall.draft.clearRetainingCapacity();
        recall.draft_caret = 0;
        recall.shown = 0;
    }

    /// Up with the composer's text and caret as they are. Null: nothing changes (no prompts, or
    /// the oldest is shown already). The text stays valid while list does.
    pub fn up(
        recall: *Recall,
        gpa: Allocator,
        list: []const []const u8,
        text: []const u8,
        caret: u32,
    ) Allocator.Error!?Shown {
        if (list.len == 0) return null;
        if (!recall.active) {
            recall.draft.clearRetainingCapacity();
            try recall.draft.appendSlice(gpa, text);
            recall.active = true;
            recall.pos = 0;
            recall.draft_caret = caret;
        }
        if (recall.pos >= list.len) return null;
        recall.pos += 1;
        return of(list, recall.pos);
    }

    /// Down while browsing: the next newer prompt, or the draft (and the end of browsing) past
    /// the newest.
    pub fn down(recall: *Recall, list: []const []const u8) ?Shown {
        if (!recall.active) return null;
        if (recall.pos > 1 and recall.pos - 1 <= list.len) {
            recall.pos -= 1;
            return of(list, recall.pos);
        }
        return recall.cancel();
    }

    /// Escape: the draft comes back, valid until the next call.
    pub fn cancel(recall: *Recall) ?Shown {
        if (!recall.active) return null;
        const caret = recall.draft_caret;
        std.mem.swap(std.ArrayList(u8), &recall.draft, &recall.given);
        recall.reset();
        return .{ .text = recall.given.items, .caret = caret };
    }

    pub fn set_shown(recall: *Recall, hash: u64) void {
        recall.shown = hash;
    }

    /// The composer's text is not what the last step showed: an edit, which ends browsing (the
    /// text stays, the draft is dropped).
    pub fn edited(recall: *Recall, hash: u64) bool {
        if (!recall.active or hash == recall.shown) return false;
        recall.reset();
        return true;
    }
};

fn of(list: []const []const u8, pos: u32) Shown {
    assert(pos >= 1 and pos <= list.len);
    const text = list[pos - 1];
    return .{ .text = text, .caret = @intCast(text.len) };
}

/// The prompts newest first, from the user's texts oldest first: blank ones go, and so does a
/// prompt equal to the one before it (after a trim). The items are slices of texts; the caller
/// frees the list.
pub fn prompt_list(gpa: Allocator, texts: []const []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = try .initCapacity(gpa, texts.len);
    errdefer out.deinit(gpa);
    var previous: []const u8 = "";
    for (texts) |text| {
        const prompt = std.mem.trim(u8, text, &std.ascii.whitespace);
        if (prompt.len == 0 or std.mem.eql(u8, prompt, previous)) continue;
        out.appendAssumeCapacity(prompt);
        previous = prompt;
    }
    std.mem.reverse([]const u8, out.items);
    return out.toOwnedSlice(gpa);
}

/// Up starts or continues browsing on the first visual line (or in an empty composer) when
/// nothing is selected.
pub fn up_ok(empty: bool, line: u32, has_selection: bool) bool {
    return !has_selection and (empty or line == 0);
}

/// Down walks forward only while browsing, on the last of line_count visual lines, with nothing
/// selected.
pub fn down_ok(active: bool, line: u32, line_count: u32, has_selection: bool) bool {
    return active and !has_selection and line + 1 >= line_count;
}
