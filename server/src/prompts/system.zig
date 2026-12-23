//! Static system prompt prose, role texts, and context-fold prompt prose.
//! Pure data. Delegation routes through declarative `.zon` workflows (`workflow.*`).

const std = @import("std");
const texts = @import("texts.zig");

/// Roles that edit: main, orchestrator and subagent.
pub const PROMPT_HEAD = texts.embedded(.system, .head_edit);
/// Reviewer, eval, oracle and summarize: no edit.
pub const PROMPT_HEAD_READ = texts.embedded(.system, .head_read);

/// The role texts after the head: fixed text in the cached head, not a change of tool authority.
pub const PROMPT_MAIN = texts.embedded(.system, .role_main);
pub const PROMPT_SUBAGENT = texts.embedded(.system, .role_subagent);
pub const PROMPT_ORCHESTRATOR = texts.embedded(.system, .role_orchestrator);
pub const PROMPT_REVIEWER = texts.embedded(.system, .role_reviewer);
pub const PROMPT_EVAL = texts.embedded(.system, .role_eval);
pub const PROMPT_SUMMARIZE = texts.embedded(.system, .role_summarize);
pub const PROMPT_ORACLE = texts.embedded(.system, .role_oracle);

/// The guide's line after the role text (the outcome piece `guide`).
pub const PROMPT_GUIDE = texts.embedded(.system, .guide);

/// The verify-and-read template line (the outcome piece `tpl` without `guide`): after the
/// common head, before the role text.
pub const OUTCOME_TPL = texts.embedded(.system, .outcome);

/// System prompt for context-fold summarization requests.
pub const SUMMARY_SYSTEM = texts.embedded(.system, .summary_system);

/// Prefix prepended to rendered compaction summary notes.
pub const NOTE_PREFIX = texts.embedded(.system, .summary_note);

/// User prompt instructing the summarizer how to structure a compaction handoff note.
pub const SUMMARY_PROMPT = texts.embedded(.system, .summary_prompt);

/// Writes a concise active model line when `model` is non-empty after trimming.
/// Emits nothing when `model` is empty so existing prefix/golden prompts stay byte-identical.
pub fn write_active_model(w: *std.Io.Writer, model: []const u8) std.Io.Writer.Error!void {
    const trimmed = std.mem.trim(u8, model, " \t\r\n");
    if (trimmed.len == 0) return;
    try texts.render(w, texts.get(.system, .active_model), &.{
        .{ .name = "model", .text = trimmed },
    });
}

test "prompts system: write_active_model emits line only when model is provided" {
    const testing = std.testing;
    var empty_out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer empty_out.deinit();
    try write_active_model(&empty_out.writer, "");
    try write_active_model(&empty_out.writer, "   \t\n ");
    try testing.expectEqualStrings("", empty_out.written());

    var model_out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer model_out.deinit();
    try write_active_model(&model_out.writer, "  anthropic/claude-sonnet-4-5 \n");
    try testing.expectEqualStrings("\nModel: anthropic/claude-sonnet-4-5", model_out.written());
}
