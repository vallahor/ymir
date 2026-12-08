//! The loop brake of a session's codemode calls. A script is known by its canonical key (its
//! text with each run of white space as one space), its outcome by the key of its result text.
//! The same script that gave the same result REFUSE_AT - 1 times in a row runs no more: the
//! next identical call gets a refusal that names the loop and the next step. A different
//! script, a different result, a call with an effect, a run of no tool call, a fold or
//! RETRY_AFTER_MS of time end the streak.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

pub const BrakeReason = enum {
    /// The same script gave the same successful result again: nothing changed.
    identical_call_loop,
    /// The same script failed the same way again.
    identical_error_loop,
};

pub const BrakeInfo = struct {
    reason: BrakeReason,
    /// The identical runs in a row so far.
    repeats: u32,
    /// After this time the same script may run again: the state it reads may have changed.
    retry_after_ms: u32,
};

pub const BrakeVerdict = union(enum) {
    allow,
    /// The run went on; the next identical call is refused.
    warn: BrakeInfo,
    /// The run did not start.
    refuse: BrakeInfo,
};

/// What one run did.
pub const Outcome = struct {
    /// result_key of the run's text.
    result: u64,
    failed: bool,
    /// A call with an effect ended without failure or refusal: the state changed.
    effect: bool,
    /// The tool calls of the run. A run of no call reads no state: it gives the same result
    /// each time by design and costs no tool time, so it is not a loop.
    tool_calls: u32,
};

/// The identical call that is refused: the 3rd.
pub const REFUSE_AT: u32 = 3;
/// The time after which an identical call runs again.
pub const RETRY_AFTER_MS: u32 = 30_000;

/// The head of the refused result.
pub const REFUSED_HEAD = "loop brake: no code ran";

pub const Brake = struct {
    script: u64 = 0,
    result: u64 = 0,
    failed: bool = false,
    /// The identical runs in a row with the same result; 0: no run yet.
    repeats: u32 = 0,
    last_ms: i64 = 0,

    /// The verdict before a run of the script with `key`.
    pub fn check(brake: *const Brake, key: u64, now_ms: i64) BrakeVerdict {
        if (brake.repeats < REFUSE_AT - 1 or key != brake.script) return .allow;
        if (now_ms - brake.last_ms >= RETRY_AFTER_MS) return .allow;
        return .{ .refuse = brake.info() };
    }

    /// The next identical call of the last script would be refused: a streamed call runs no
    /// statement before its script is whole, so the check comes before any effect.
    pub fn armed(brake: *const Brake, now_ms: i64) bool {
        return brake.repeats >= REFUSE_AT - 1 and now_ms - brake.last_ms < RETRY_AFTER_MS;
    }

    /// Notes a finished run; warn: the next identical call would be refused.
    pub fn record(brake: *Brake, key: u64, outcome: Outcome, now_ms: i64) BrakeVerdict {
        if (outcome.effect or outcome.tool_calls == 0) {
            brake.reset();
            return .allow;
        }
        if (brake.repeats > 0 and key == brake.script and outcome.result == brake.result) {
            brake.repeats +|= 1;
        } else {
            brake.script = key;
            brake.result = outcome.result;
            brake.repeats = 1;
        }
        brake.failed = outcome.failed;
        brake.last_ms = now_ms;
        assert(brake.repeats > 0);
        return if (brake.repeats == REFUSE_AT - 1) .{ .warn = brake.info() } else .allow;
    }

    pub fn reset(brake: *Brake) void {
        brake.* = .{};
    }

    fn info(brake: *const Brake) BrakeInfo {
        return .{
            .reason = if (brake.failed) .identical_error_loop else .identical_call_loop,
            .repeats = brake.repeats,
            .retry_after_ms = RETRY_AFTER_MS,
        };
    }
};

/// The key of a script: its text with leading and trailing white space dropped and each run
/// of white space inside as one space.
pub fn canonical_key(script: []const u8) u64 {
    var hasher: std.hash.Wyhash = .init(0);
    var space = false;
    var started = false;
    for (script) |byte| {
        if (std.ascii.isWhitespace(byte)) {
            space = started;
            continue;
        }
        if (space) hasher.update(" ");
        space = false;
        started = true;
        hasher.update(&.{byte});
    }
    return hasher.final();
}

/// The key of a run's result text.
pub fn result_key(text: []const u8) u64 {
    return std.hash.Wyhash.hash(1, text);
}

/// The body of a refusal: `Error:` names the loop, `Next step:` what to do instead.
pub fn refusal_text(arena: Allocator, info: BrakeInfo) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "Error: {s} ({s}): the same script ran {d} times in a " ++
        "row with the same result; this identical call is refused.\nNext step: {s} The " ++
        "same script runs again after retry_after_ms={d}, a call with an effect or a fold.", .{
        what(info.reason),
        @tagName(info.reason),
        info.repeats,
        next_step(info.reason),
        info.retry_after_ms,
    });
}

fn what(reason: BrakeReason) []const u8 {
    return switch (reason) {
        .identical_call_loop => "nothing changed",
        .identical_error_loop => "the script fails the same way",
    };
}

fn next_step(reason: BrakeReason) []const u8 {
    return switch (reason) {
        .identical_call_loop => "use the result you have, or change the script: other " ++
            "arguments, a narrower query, or the next step of the task. To wait for a change, " ++
            "use wait_for{...} or subagent.wait{...} instead of a poll.",
        .identical_error_loop => "read the error of the last run and change the call it " ++
            "names (signature(NAME) shows its fields); an identical script fails the same way.",
    };
}
