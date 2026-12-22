//! Reply retention rules for collapsed turn folds: keeps visible the assistant reply before an
//! answered question card, the reply a mid-turn steer responded to, and a substantial answer
//! before a short sign-off when only housekeeping tools ran in between.

const std = @import("std");
const ymir_client = @import("ymir_client");

const timeline_file = ymir_client.timeline;
const assert = std.debug.assert;

/// Maximum rows supported in one turn segment.
pub const ROWS_MAX: u32 = timeline_file.ROWS_MAX;
/// Maximum housekeeping tools allowed between an answer and a short sign-off.
pub const MAX_HOUSEKEEPING_TOOLS: u32 = 4;
/// Minimum trimmed length for an answer skipped or kept by the sign-off rule.
pub const MIN_ANSWER_LENGTH: usize = 180;
/// Minimum trimmed length for a direct reply kept before a mid-turn steer.
pub const MIN_STEER_REPLY_LENGTH: usize = 120;
/// Maximum trimmed length for a short sign-off.
pub const MAX_THIN_REPLY_LENGTH: usize = 260;
/// Maximum trimmed length for a short interim narration note.
pub const MAX_INTERIM_NARRATION_LENGTH: usize = 320;

/// Assistant reply phase tag. Ymir wire items do not carry a phase/commentary tag, so ymir rows
/// always map to `.none`; `.commentary` and `.final_answer` are retained here for selector parity.
pub const Phase = enum {
    none,
    commentary,
    final_answer,
};

/// One entry in a settled turn segment, reduced to what decides which replies stay visible.
pub const Entry = union(enum) {
    assistant: struct {
        id: u32,
        text: []const u8,
        phase: Phase = .none,
    },
    steer,
    question_answer,
    interactive_pause,
    reasoning,
    tool: struct {
        name: []const u8 = "",
    },
    other,
};

/// Bit set of retained assistant row indices.
pub const RetainedSet = std.bit_set.Static(ROWS_MAX);

const QUESTION_TOOLS = [_][]const u8{
    "ask_user",
    "askuserquestion",
    "ask_question",
};

const INTERACTIVE_PAUSE_TOOLS = [_][]const u8{
    "ask_user",
    "askuserquestion",
    "ask_question",
    "request_secret",
};

/// Tools an agent calls to wait, watch, or tidy up after it has already answered.
/// Includes ymir wait/mail/background tools and turn fold rule housekeeping tool names.
const HOUSEKEEPING_TOOLS = [_][]const u8{
    // Ymir wait / mail / background tools:
    "wait",
    "ymir_wait",
    "acp_delegate_wait",
    "acp_delegate_cancel",
    "wait_for",
    "manage_task",
    // turn fold rule housekeeping tools:
    "watch_pull_request",
    "unwatch_pull_request",
    "link_pull_request",
    "link_pull_requests",
    "link_issue",
    "t3_background_wait",
    "taskstop",
    "t3_preview_close",
    "preview_close",
    "device_close",
    "t3_thread_organize",
};

const BASE_VERBS = [_][]const u8{
    "check",    "read",    "look",   "inspect", "run",         "search",
    "edit",     "update",  "fix",    "test",    "verify",      "start",
    "open",     "create",  "write",  "build",   "investigate", "fetch",
    "pull",     "push",    "commit", "wait",    "watch",       "review",
    "compare",  "trace",   "find",   "grep",    "scan",        "query",
    "continue", "proceed", "try",    "clean",   "kill",        "stop",
};

const PROGRESSIVE_VERBS = [_][]const u8{
    "checking",   "reading",    "looking",    "inspecting", "running",       "searching",
    "editing",    "updating",   "fixing",     "testing",    "verifying",     "starting",
    "opening",    "creating",   "writing",    "building",   "investigating", "fetching",
    "pulling",    "pushing",    "committing", "waiting",    "watching",      "reviewing",
    "comparing",  "tracing",    "finding",    "grepping",   "scanning",      "querying",
    "continuing", "proceeding", "trying",     "cleaning",   "killing",       "stopping",
};

/// Selects assistant row ids in a settled turn that stay visible outside a collapsed turn fold.
pub fn select_retained(entries: []const Entry) RetainedSet {
    var retained: RetainedSet = .empty;
    for (entries, 0..) |entry, index| {
        switch (entry) {
            .question_answer => {
                if (reply_before_question(entries, index)) |reply| {
                    if (reply.phase != .commentary and reply.id < ROWS_MAX) {
                        retained.set(reply.id);
                    }
                }
            },
            .steer => {
                const found = reply_before_steer(entries, index);
                if (found.reply) |reply| {
                    if (reply.phase != .commentary and reply.id < ROWS_MAX) {
                        const trimmed = trim_ws(reply.text);
                        if (found.crossed_pause or
                            (trimmed.len >= MIN_STEER_REPLY_LENGTH and
                                !is_short_interim_narration(trimmed)))
                        {
                            retained.set(reply.id);
                        }
                    }
                }
            },
            else => {},
        }
    }

    const terminal_index = find_last_assistant(entries) orelse return retained;
    const terminal = entries[terminal_index].assistant;
    const terminal_text = trim_ws(terminal.text);
    if (!is_thin_reply(terminal_text)) return retained;

    const reply = reply_before_signoff(entries, terminal_index) orelse return retained;
    if (reply.phase != .none or reply.id >= ROWS_MAX) return retained;
    const text = trim_ws(reply.text);
    if (text.len * 2 >= terminal_text.len * 3 and !is_short_interim_narration(text)) {
        retained.set(reply.id);
    }
    return retained;
}

/// True when `name` is a housekeeping tool (background wait, watch, or task cleanup).
pub fn is_housekeeping_tool(name: []const u8) bool {
    return tool_matches_any(name, &HOUSEKEEPING_TOOLS);
}

/// True when `name` is a question prompt tool.
pub fn is_question_tool(name: []const u8) bool {
    return tool_matches_any(name, &QUESTION_TOOLS);
}

/// True when `name` is an interactive pause tool (question or secret prompt).
pub fn is_interactive_pause_tool(name: []const u8) bool {
    return tool_matches_any(name, &INTERACTIVE_PAUSE_TOOLS);
}

/// True when `text` is a short sign-off with no headings, code fences, tables, or real list.
pub fn is_thin_reply(text: []const u8) bool {
    return text.len <= MAX_THIN_REPLY_LENGTH and
        !has_rich_structure(text) and
        count_list_items(text) < 2;
}

/// True when `text` is a short, unstructured interim narration note.
pub fn is_short_interim_narration(text: []const u8) bool {
    return text.len < MAX_INTERIM_NARRATION_LENGTH and
        std.mem.indexOf(u8, text, "\n\n") == null and
        !has_rich_structure(text) and
        count_list_items(text) == 0 and
        looks_like_interim_narration(text);
}

/// True when `text` starts with a first-person English progress note ("Let me check", "I'm
/// running", etc.), excluding "Let me know".
pub fn looks_like_interim_narration(text: []const u8) bool {
    var rest = trim_ws(text);
    if (strip_prefix_ci(rest, "now ")) |after_now| rest = after_now;

    if (strip_prefix_ci(rest, "let me")) |after_let| {
        if (after_let.len == 0 or is_word_byte(after_let[0])) return false;
        const after_ws = skip_ws(after_let);
        if (strip_word_ci(after_ws, "know")) return false;
        return true;
    }

    if (strip_pronoun_base(rest)) |after_pronoun| {
        var verb_part = after_pronoun;
        if (strip_prefix_ci(verb_part, "now ")) |after| {
            verb_part = after;
        } else if (strip_prefix_ci(verb_part, "going to ")) |after| {
            verb_part = after;
        }
        for (BASE_VERBS) |verb| {
            if (strip_word_ci(verb_part, verb)) return true;
        }
    }

    if (strip_pronoun_prog(rest)) |after_pronoun| {
        var verb_part = after_pronoun;
        if (strip_prefix_ci(verb_part, "now ")) |after| {
            verb_part = after;
        } else if (strip_prefix_ci(verb_part, "still ")) |after| {
            verb_part = after;
        } else if (strip_prefix_ci(verb_part, "currently ")) |after| {
            verb_part = after;
        }
        for (PROGRESSIVE_VERBS) |verb| {
            if (strip_word_ci(verb_part, verb)) return true;
        }
    }
    return false;
}

const AssistantData = @FieldType(Entry, "assistant");

fn reply_before_question(entries: []const Entry, index: usize) ?AssistantData {
    var cursor = index;
    while (cursor > 0) {
        cursor -= 1;
        switch (entries[cursor]) {
            .reasoning => continue,
            .tool => |tool| if (is_question_tool(tool.name)) continue else return null,
            .assistant => |reply| return reply,
            else => return null,
        }
    }
    return null;
}

const SteerSearch = struct {
    reply: ?AssistantData = null,
    crossed_pause: bool = false,
};

fn reply_before_steer(entries: []const Entry, index: usize) SteerSearch {
    var result: SteerSearch = .{};
    var cursor = index;
    while (cursor > 0) {
        cursor -= 1;
        switch (entries[cursor]) {
            .reasoning => continue,
            .interactive_pause, .question_answer => {
                result.crossed_pause = true;
                continue;
            },
            .tool => |tool| {
                if (is_interactive_pause_tool(tool.name)) {
                    result.crossed_pause = true;
                    continue;
                }
                return result;
            },
            .assistant => |reply| {
                result.reply = reply;
                return result;
            },
            else => return result,
        }
    }
    return result;
}

fn reply_before_signoff(entries: []const Entry, terminal_index: usize) ?AssistantData {
    var housekeeping_tools: u32 = 0;
    var cursor = terminal_index;
    while (cursor > 0) {
        cursor -= 1;
        switch (entries[cursor]) {
            .reasoning, .other => continue,
            .assistant => |reply| {
                if (trim_ws(reply.text).len < MIN_ANSWER_LENGTH) continue;
                return reply;
            },
            .tool => |tool| {
                if (!is_housekeeping_tool(tool.name)) return null;
                housekeeping_tools += 1;
                if (housekeeping_tools > MAX_HOUSEKEEPING_TOOLS) return null;
                continue;
            },
            else => return null,
        }
    }
    return null;
}

fn find_last_assistant(entries: []const Entry) ?usize {
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        if (entries[i] == .assistant) return i;
    }
    return null;
}

fn tool_matches_any(name: []const u8, suffixes: []const []const u8) bool {
    if (name.len == 0) return false;
    for (suffixes) |suffix| {
        if (name.len < suffix.len) continue;
        const start = name.len - suffix.len;
        if (!std.ascii.eqlIgnoreCase(name[start..], suffix)) continue;
        if (start == 0 or is_tool_sep(name[start - 1])) return true;
    }
    return false;
}

fn is_tool_sep(byte: u8) bool {
    return switch (byte) {
        '.', '_', ':', '/', '-' => true,
        else => false,
    };
}

fn has_rich_structure(text: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "```")) return true;
        if (is_heading_line(line)) return true;
        if (is_table_line(line)) return true;
    }
    return false;
}

fn is_heading_line(line: []const u8) bool {
    var hashes: usize = 0;
    while (hashes < line.len and hashes < 6 and line[hashes] == '#') : (hashes += 1) {}
    if (hashes == 0 or hashes >= line.len) return false;
    if (!is_horiz_ws(line[hashes])) return false;
    var i = hashes;
    while (i < line.len and is_horiz_ws(line[i])) : (i += 1) {}
    return i < line.len;
}

fn is_table_line(line: []const u8) bool {
    const trimmed_end = std.mem.trimEnd(u8, line, " \t");
    return trimmed_end.len >= 3 and trimmed_end[0] == '|' and
        trimmed_end[trimmed_end.len - 1] == '|';
}

fn count_list_items(text: []const u8) u32 {
    var count: u32 = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (is_list_item_line(line)) {
            count += 1;
            if (count >= 2) return count;
        }
    }
    return count;
}

fn is_list_item_line(line: []const u8) bool {
    var i: usize = 0;
    while (i < line.len and is_horiz_ws(line[i])) : (i += 1) {}
    if (i >= line.len) return false;
    switch (line[i]) {
        '-', '*', '+' => i += 1,
        '0'...'9' => {
            while (i < line.len and std.ascii.isDigit(line[i])) : (i += 1) {}
            if (i >= line.len or line[i] != '.') return false;
            i += 1;
        },
        else => return false,
    }
    if (i >= line.len or !is_horiz_ws(line[i])) return false;
    while (i < line.len and is_horiz_ws(line[i])) : (i += 1) {}
    return i < line.len;
}

fn strip_pronoun_base(text: []const u8) ?[]const u8 {
    const prefixes = [_][]const u8{
        "i'll ",
        "i\xe2\x80\x99ll ",
        "i will ",
        "i am ",
        "i'm ",
        "i\xe2\x80\x99m ",
    };
    for (prefixes) |prefix| {
        if (strip_prefix_ci(text, prefix)) |after| return after;
    }
    return null;
}

fn strip_pronoun_prog(text: []const u8) ?[]const u8 {
    const prefixes = [_][]const u8{
        "i'm ",
        "i\xe2\x80\x99m ",
        "i am ",
    };
    for (prefixes) |prefix| {
        if (strip_prefix_ci(text, prefix)) |after| return after;
    }
    return null;
}

fn strip_prefix_ci(text: []const u8, prefix: []const u8) ?[]const u8 {
    if (text.len < prefix.len) return null;
    if (!std.ascii.eqlIgnoreCase(text[0..prefix.len], prefix)) return null;
    return text[prefix.len..];
}

fn strip_word_ci(text: []const u8, word: []const u8) bool {
    if (text.len < word.len) return false;
    if (!std.ascii.eqlIgnoreCase(text[0..word.len], word)) return false;
    return text.len == word.len or !is_word_byte(text[word.len]);
}

fn is_word_byte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn is_horiz_ws(byte: u8) bool {
    return byte == ' ' or byte == '\t';
}

fn skip_ws(text: []const u8) []const u8 {
    return std.mem.trimStart(u8, text, " \t\r\n");
}

fn trim_ws(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r\n");
}

const testing = std.testing;

fn expect_retained(entries: []const Entry, expected: []const u32) !void {
    const got = select_retained(entries);
    try testing.expectEqual(expected.len, got.count());
    for (expected) |id| try testing.expect(got.isSet(id));
}

// reference: turn fold rule packages/client-runtime/src/turnFoldReplies.test.ts:6
// no reference test: user-approved difference from a0301b53d (turn fold rule)
test "turn_fold_replies: keeps assistant context before an answered question" {
    const entries = [_]Entry{
        .{ .assistant = .{ .id = 1, .text = "Checking the codebase." } },
        .{ .tool = .{} },
        .{ .assistant = .{
            .id = 2,
            .text = "The pin icon is just the hover button on the highlighted row.",
        } },
        .reasoning,
        .{ .tool = .{ .name = "AskUserQuestion" } },
        .question_answer,
        .{ .tool = .{} },
        .{ .assistant = .{ .id = 3, .text = "Sol round 2 is running." } },
    };
    try expect_retained(&entries, &.{2});
}

// reference: turn fold rule packages/client-runtime/src/turnFoldReplies.test.ts:24
// no reference test: user-approved difference from a0301b53d (turn fold rule)
test "turn_fold_replies: keeps reply before steer after pause or long direct reply" {
    const pause_steer = [_]Entry{
        .{ .assistant = .{
            .id = 1,
            .text = "Please create the Cloudflare API token with the link and paste it below.",
        } },
        .{ .tool = .{ .name = "mcp__agent__request_secret" } },
        .interactive_pause,
        .steer,
        .{ .tool = .{} },
        .{ .assistant = .{ .id = 2, .text = "DNS is live over HTTPS." } },
    };
    try expect_retained(&pause_steer, &.{1});

    const noisy_steer = [_]Entry{
        .{ .assistant = .{ .id = 1, .text = "Checking the files now." } },
        .steer,
        .{ .assistant = .{ .id = 2, .text = "Updated." } },
    };
    try expect_retained(&noisy_steer, &.{});

    const long_direct_steer = [_]Entry{
        .{ .assistant = .{
            .id = 1,
            .text = "The migration moves all session tables to v4 and removes the legacy " ++
                "fallback path so read and write queries share one schema.",
        } },
        .steer,
        .{ .assistant = .{ .id = 2, .text = "Done." } },
    };
    try expect_retained(&long_direct_steer, &.{1});

    const long_narration_steer = [_]Entry{
        .{ .assistant = .{
            .id = 1,
            .text = "Let me check the changed files, run the unit tests, and read the " ++
                "logs before applying the migration patch to the repository.",
        } },
        .steer,
        .{ .assistant = .{ .id = 2, .text = "Done." } },
    };
    try expect_retained(&long_narration_steer, &.{});
}

const ANSWER_TEXT =
    "Closed #25391, #24213, and #16016 as fixed, plus #16252 since it no longer occurs, " ++
    "each with a reason comment; #25623 was already closed, and #25632 is now updated " ++
    "with main merged in at 0a511f7.";

// reference: turn fold rule packages/client-runtime/src/turnFoldReplies.test.ts:61
// no reference test: user-approved difference from a0301b53d (turn fold rule)
test "turn_fold_replies: keeps answer before sign-off separated only by housekeeping" {
    const answer: Entry = .{ .assistant = .{ .id = 10, .text = ANSWER_TEXT } };
    const watch: Entry = .{ .tool = .{ .name = "mcp__agent__watch_pull_request" } };
    const ymir_wait: Entry = .{ .tool = .{ .name = "ymir_wait" } };
    const final: Entry = .{ .assistant = .{ .id = 99, .text = "Watching #25632." } };

    try expect_retained(&.{ answer, watch, final }, &.{10});
    try expect_retained(&.{ answer, ymir_wait, final }, &.{10});
    try expect_retained(&.{ answer, .reasoning, .other, final }, &.{10});
    try expect_retained(&.{
        answer,
        watch,
        .{ .assistant = .{ .id = 20, .text = "The watch is on." } },
        final,
    }, &.{10});
    try expect_retained(&.{
        .{ .assistant = .{ .id = 10, .text = "Let me know if you want changes. " ++ ANSWER_TEXT } },
        watch,
        final,
    }, &.{10});
    try expect_retained(&.{
        .{ .assistant = .{
            .id = 10,
            .text = "Now I'm confident the fix is right. " ++ ANSWER_TEXT,
        } },
        watch,
        final,
    }, &.{10});
    try expect_retained(&.{
        .{ .assistant = .{
            .id = 10,
            .text = "I'm reviewing the diff. Findings:\n\n- **Finding 1:** " ++ ANSWER_TEXT ++
                "\n- **Finding 2:** " ++ ANSWER_TEXT,
        } },
        watch,
        final,
    }, &.{10});
}

// reference: turn fold rule packages/client-runtime/src/turnFoldReplies.test.ts:85
// no reference test: user-approved difference from a0301b53d (turn fold rule)
test "turn_fold_replies: leaves answer folded for negative sign-off cases" {
    const answer: Entry = .{ .assistant = .{ .id = 10, .text = ANSWER_TEXT } };
    const watch: Entry = .{ .tool = .{ .name = "mcp__agent__watch_pull_request" } };
    const final: Entry = .{ .assistant = .{ .id = 99, .text = "Watching #25632." } };

    // Real work ran in between.
    try expect_retained(&.{ answer, .{ .tool = .{} }, final }, &.{});
    // A delegation ran in between.
    try expect_retained(
        &.{ answer, .{ .tool = .{ .name = "mcp__agent__delegate_task" } }, final },
        &.{},
    );
    // Too many housekeeping tools ran in between (5 > MAX_HOUSEKEEPING_TOOLS).
    try expect_retained(&.{ answer, watch, watch, watch, watch, watch, final }, &.{});
    // Provider tagged it as commentary.
    try expect_retained(
        &.{
            .{ .assistant = .{ .id = 10, .text = ANSWER_TEXT, .phase = .commentary } },
            watch,
            final,
        },
        &.{},
    );
    // It is a progress note.
    try expect_retained(&.{
        .{ .assistant = .{
            .id = 10,
            .text = "Let me check the changed files, run the unit tests, and read the logs. " ++
                ANSWER_TEXT,
        } },
        watch,
        final,
    }, &.{});
    // It is not much longer than the sign-off.
    try expect_retained(
        &.{ .{ .assistant = .{ .id = 10, .text = "Pushed the fix." } }, watch, final },
        &.{},
    );
}

// reference: turn fold rule packages/client-runtime/src/turnFoldReplies.test.ts:108
// no reference test: user-approved difference from a0301b53d (turn fold rule)
test "turn_fold_replies: keeps nothing extra when last reply is a full answer" {
    const answer: Entry = .{ .assistant = .{ .id = 10, .text = ANSWER_TEXT } };
    const watch: Entry = .{ .tool = .{ .name = "mcp__agent__watch_pull_request" } };
    const full_final: Entry = .{
        .assistant = .{ .id = 99, .text = "### Final review\n\n" ++ ANSWER_TEXT },
    };
    try expect_retained(&.{ answer, watch, full_final }, &.{});
}
