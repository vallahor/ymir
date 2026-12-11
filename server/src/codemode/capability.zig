//! The capability check of codemode's `os.getenv` effect.
//!
//! - env: no credential name: a word of `START_SECRET_WORDS` as a whole part of the name or
//!   the end of one (GITHUB_TOKEN, APIKEY, DB_PASSWORD; not KEYBOARD or GIT_AUTHOR_NAME).
const std = @import("std");
const Allocator = std.mem.Allocator;
const runner_module = @import("../runner/runner.zig");

pub const ENV_LINE = "ymir: os.getenv({s}) is refused: the name looks like a credential " ++
    "(it holds KEY, TOKEN, SECRET or the like), and codemode does not read credentials.\n";

/// Checks an `os.getenv` name: returns `""` when allowed, else the refusal line.
pub fn check_env(arena: Allocator, arg: []const u8) Allocator.Error![]const u8 {
    if (!try env_secret(arena, arg)) return "";
    var quoted: std.Io.Writer.Allocating = .init(arena);
    defer quoted.deinit();
    @import("../subagent/link.zig").quote_write(&quoted.writer, arg) catch
        return error.OutOfMemory;
    return arena.print(ENV_LINE, .{quoted.written()});
}

/// `name` holds a credential word as a whole part (between `_` or the ends) or at the end of a
/// part (with a plural S); a word with `_` (SESSION_ID) only as whole parts.
pub fn env_secret(arena: Allocator, name: []const u8) Allocator.Error!bool {
    const up = try std.ascii.allocUpperString(arena, name);
    const padded = try std.mem.concat(arena, u8, &.{ "_", up, "_" });
    for (runner_module.START_SECRET_WORDS) |word| {
        if (std.mem.findScalar(u8, word, '_') != null) {
            const whole = try std.mem.concat(arena, u8, &.{ "_", word, "_" });
            if (std.mem.find(u8, padded, whole) != null) return true;
            continue;
        }
        var parts = std.mem.splitScalar(u8, up, '_');
        while (parts.next()) |part| {
            if (std.mem.endsWith(u8, part, word)) return true;
            const plural = part.len > 0 and part[part.len - 1] == 'S';
            if (plural and std.mem.endsWith(u8, part[0 .. part.len - 1], word)) return true;
        }
    }
    return false;
}

// reference: src/cm_lib/capability_test.odin:32
test "codemode reference: credential environment names" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const credentials = [_][]const u8{
        "MY_API_KEY", "GITHUB_TOKEN", "APIKEY",       "DB_PASSWORD",  "AWS_SECRET_ACCESS_KEY",
        "OAUTH",      "TOKENS",       "X_SESSION_ID", "github_token",
    };
    for (credentials) |name| {
        const result = try check_env(arena, name);
        try std.testing.expect(result.len > 0);
    }
    const ordinary = [_][]const u8{
        "GIT_AUTHOR_NAME", "KEYBOARD", "PATH", "HOME",           "SESSION", "TOKENIZER",
        "AUTHOR",          "KEYMAP",   "PASS", "MY_TOKEN_COUNT",
    };
    for (ordinary) |name| {
        const result = try check_env(arena, name);
        try std.testing.expectEqualStrings("", result);
    }
}

test "capability: credential names are refused, other names are not" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const denied = [_][]const u8{
        "GITHUB_TOKEN", "APIKEY", "DB_PASSWORD", "OAUTH", "TOKENS", "X_SESSION_ID",
    };
    for (denied) |n| try std.testing.expect(try env_secret(arena, n));
    const ok = [_][]const u8{
        "GIT_AUTHOR_NAME", "KEYBOARD", "AUTHOR", "KEYMAP", "TOKENIZER", "SESSION",
    };
    for (ok) |n| try std.testing.expect(!try env_secret(arena, n));
}
