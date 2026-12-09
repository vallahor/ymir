//! Rules and their patterns. A rule is `"<kind> <target pattern>"` with a decision and an
//! optional `why`. Globs: `*` is any text, `**` (paths) any depth, `|` separates alternatives.
//! For `exec` the pattern words match the target words in order and a final `*` matches the
//! rest. For `git`, `spawn`, `msg`, `plan`, `signal` and `secret` each pattern word matches one
//! target word, and target words after the last pattern word are free. A path pattern matches
//! a real path: `*` stays in one segment, `**` spans segments. Every matcher is a loop with a
//! limit: no recursion and no allocation, so a decision from cached rules stays cheap.

const std = @import("std");
const assert = std.debug.assert;
const action = @import("action.zig");
const Kind = action.Kind;
const Decision = action.Decision;
const Layer = action.Layer;

/// The longest rule text that is read; a longer one does not parse.
pub const RULE_BYTES_MAX: u32 = 1024;
/// The most words of a pattern or a target that the word matchers read.
pub const WORDS_MAX: u32 = 256;

pub const Rule = struct {
    decision: Decision,
    kind: Kind,
    /// The pattern as written, after the kind word.
    pattern: []const u8,
    /// `deny exec git push *`: the rule as the texts and the audit log name it.
    text: []const u8 = "",
    /// How specific the pattern is: its length, or for a file rule its longest glob's length.
    weight: u32 = 0,
    /// Position in the layer before rules are grouped by action kind.
    source_position: u32 = 0,
    why: []const u8 = "",
    /// A floor hard lock: the name its deny text gives ("": not a hard lock).
    lock: []const u8 = "",
    layer: Layer,
    /// The file kinds: the expanded globs, a range of `Policy.globs`.
    glob_start: u32 = 0,
    glob_count: u32 = 0,
    /// The file kinds, the `@secrets` set: `.env*` files match too, except the sample files,
    /// and the names match in any case, as the hard locks do: a case-insensitive volume (the
    /// macOS default) opens `.ENV` as `.env` and `~/.SSH` as `~/.ssh`.
    secret_names: bool = false,
    /// Match file globs in any ASCII case (for `@secrets` and `@ymir_state` on case-insensitive
    /// volumes).
    any_case: bool = false,
    /// The word kinds: the pattern's words, a range of `Policy.words`.
    word_start: u32 = 0,
    word_count: u32 = 0,
};

/// The most target words that a decision reads; a longer target keeps its count, so a
/// pattern without a final `*` never matches it by its head alone.
pub const TARGET_WORDS_MAX: u32 = 64;

/// One pattern word; `plain`: no `*` and no `|`, so it matches by equality.
pub const Word = struct {
    text: []const u8,
    plain: bool,

    pub fn init(text: []const u8) Word {
        return .{ .text = text, .plain = std.mem.findAny(u8, text, "*|") == null };
    }

    pub fn match(word: Word, text: []const u8) bool {
        if (word.plain) return std.mem.eql(u8, word.text, text);
        return alternatives_match(word.text, text);
    }
};

/// Do the kind's targets have words (exec, git, signal, secret, spawn, msg, plan)?
pub fn has_words(kind: Kind) bool {
    return switch (kind) {
        .exec, .git, .signal, .secret, .spawn, .msg, .plan => true,
        .file_read, .file_write, .net, .mcp, .powershell => false,
    };
}

/// An action ready for many rules: its target split into words once.
pub const Subject = struct {
    action: action.Action,
    words: []const []const u8,
    /// The target's word count; more than `words.len` when the target is longer.
    words_total: u32,

    pub fn init(subject: action.Action, buffer: *[TARGET_WORDS_MAX][]const u8) Subject {
        var count: u32 = 0;
        var total: u32 = 0;
        if (has_words(subject.kind)) {
            const target = subject.target;
            var at: usize = 0;
            while (at < target.len) {
                if (target[at] == ' ') {
                    at += 1;
                    continue;
                }
                const start = at;
                while (at < target.len and target[at] != ' ') at += 1;
                if (count < TARGET_WORDS_MAX) {
                    buffer[count] = target[start..at];
                    count += 1;
                }
                total += 1;
            }
        }
        assert(count == @min(total, TARGET_WORDS_MAX));
        if (!has_words(subject.kind)) assert(total == 0);
        return .{ .action = subject, .words = buffer[0..count], .words_total = total };
    }
};

fn exec_match_words(pattern: []const Word, subject: *const Subject) bool {
    for (pattern, 0..) |word, i| {
        if (i + 1 == pattern.len and std.mem.eql(u8, word.text, "*")) return true;
        if (i >= subject.words.len) return false;
        if (!word.match(subject.words[i])) return false;
    }
    return pattern.len == subject.words_total;
}

fn words_match_words(pattern: []const Word, subject: *const Subject) bool {
    for (pattern, 0..) |word, i| {
        if (i >= subject.words.len) return false;
        if (!word.match(subject.words[i])) return false;
    }
    return true;
}

pub const Target = struct { kind: Kind, pattern: []const u8 };

/// An expanded path glob and the length of its literal head: the bytes before the segment
/// that holds the first wildcard. A path that does not start with the head cannot match.
pub const Glob = struct {
    text: []const u8,
    head: u32,

    pub fn init(text: []const u8) Glob {
        var head: usize = 0;
        var at: usize = 0;
        while (at < text.len) : (at += 1) {
            const byte = text[at];
            if (byte == '*' or byte == '|') break;
            if (is_separator(byte)) head = at + 1;
        }
        if (at == text.len) head = text.len;
        assert(head <= at);
        if (head < text.len and head > 0) assert(is_separator(text[head - 1]));
        return .{ .text = text, .head = @intCast(head) };
    }

    pub fn match(glob: Glob, path: []const u8) bool {
        return glob.match_case(.exact, path);
    }

    /// `match`, with the letters of both in any case.
    pub fn match_any_case(glob: Glob, path: []const u8) bool {
        return glob.match_case(.any, path);
    }

    fn match_case(glob: Glob, comptime case: Case, path: []const u8) bool {
        assert(glob.head <= glob.text.len);
        // `dir/**` covers `dir` itself: the head's last separator may be the path's end.
        const folder = path.len + 1 == glob.head and glob.head < glob.text.len;
        const head = if (folder) glob.head - 1 else glob.head;
        if (path.len < head) return false;
        // `\` and `/` are the same separator.
        var at: usize = 0;
        while (at < head) : (at += 1) {
            const a = glob.text[at];
            const b = path[at];
            if (!same_byte(case, a, b) and !(is_separator(a) and is_separator(b))) return false;
        }
        if (glob.head == glob.text.len) return glob.head == path.len;
        return glob_match_case(case, glob.text, path);
    }
};

/// How a path matcher compares letters.
const Case = enum { exact, any };

fn same_byte(comptime case: Case, a: u8, b: u8) bool {
    return switch (case) {
        .exact => a == b,
        .any => std.ascii.toLower(a) == std.ascii.toLower(b),
    };
}

/// `"exec git push *"` -> exec, `"git push *"`. Null: no kind word, or no pattern.
pub fn parse_target(text: []const u8) ?Target {
    if (text.len > RULE_BYTES_MAX) return null;
    const space = std.mem.findScalar(u8, text, ' ') orelse return null;
    const kind = action.kind_parse(text[0..space]) orelse return null;
    const pattern = std.mem.trim(u8, text[space + 1 ..], " ");
    if (pattern.len == 0) return null;
    return .{ .kind = kind, .pattern = pattern };
}

/// Writes `deny exec git push *`.
pub fn write_text(w: *std.Io.Writer, rule: *const Rule) std.Io.Writer.Error!void {
    try w.print("{s} {s} {s}", .{
        action.DECISION_WORDS.get(rule.decision),
        action.kind_word(rule.kind),
        rule.pattern,
    });
}

/// `*` is any text (also none); every other byte is itself. The classic one-backtrack loop:
/// a later star replaces an earlier one, so the work is at most `pattern.len * text.len`.
pub fn star_match(pattern: []const u8, text: []const u8) bool {
    return star_match_case(.exact, pattern, text);
}

fn star_match_case(comptime case: Case, pattern: []const u8, text: []const u8) bool {
    var p: usize = 0;
    var t: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    const steps_max = (pattern.len + 1) * (text.len + 1) + 1;
    var steps: usize = 0;
    while (t < text.len) : (steps += 1) {
        assert(p <= pattern.len);
        if (steps > steps_max) return false;
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            p += 1;
            mark = t;
        } else if (p < pattern.len and same_byte(case, pattern[p], text[t])) {
            p += 1;
            t += 1;
        } else if (star) |at| {
            assert(at < pattern.len);
            assert(mark <= t);
            p = at + 1;
            mark += 1;
            t = mark;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// `a|b*|c` against one word.
pub fn alternatives_match(pattern: []const u8, text: []const u8) bool {
    return alternatives_match_case(.exact, pattern, text);
}

fn alternatives_match_case(comptime case: Case, pattern: []const u8, text: []const u8) bool {
    var start: usize = 0;
    var at: usize = 0;
    while (at <= pattern.len) : (at += 1) {
        if (at < pattern.len and pattern[at] != '|') continue;
        assert(start <= at);
        if (star_match_case(case, pattern[start..at], text)) return true;
        start = at + 1;
    }
    return false;
}

/// Exec: word by word, a final `*` matches the rest (also no rest).
pub fn exec_match(pattern: []const u8, target: []const u8) bool {
    var pattern_words = std.mem.tokenizeScalar(u8, pattern, ' ');
    var target_words = std.mem.tokenizeScalar(u8, target, ' ');
    var count: u32 = 0;
    while (pattern_words.next()) |word| : (count += 1) {
        if (count >= WORDS_MAX) return false;
        const last = pattern_words.peek() == null;
        if (last and std.mem.eql(u8, word, "*")) return true;
        const target_word = target_words.next() orelse return false;
        if (!alternatives_match(word, target_word)) return false;
    }
    assert(count <= WORDS_MAX);
    return target_words.next() == null;
}

/// Each pattern word matches one target word in order; target words after the last pattern
/// word are free, so `spawn * model=*opus*` covers `subagent model=x/opus-4 worktree=yes`.
pub fn words_match(pattern: []const u8, target: []const u8) bool {
    var pattern_words = std.mem.tokenizeScalar(u8, pattern, ' ');
    var target_words = std.mem.tokenizeScalar(u8, target, ' ');
    var count: u32 = 0;
    while (pattern_words.next()) |word| : (count += 1) {
        if (count >= WORDS_MAX) return false;
        const target_word = target_words.next() orelse return false;
        if (!alternatives_match(word, target_word)) return false;
    }
    assert(count <= WORDS_MAX);
    return true;
}

fn is_separator(byte: u8) bool {
    return byte == '/' or byte == '\\';
}

/// The end of the segment that starts at `start`: the next separator, or the text's end.
fn segment_end(text: []const u8, start: usize) usize {
    assert(start <= text.len);
    var end = start;
    while (end < text.len and !is_separator(text[end])) end += 1;
    assert(end <= text.len);
    return end;
}

/// A path glob against a path, segment by segment: `**` is any count of segments (also
/// none), `*` any text inside one segment, `a|b` alternatives inside one segment. `/` and `\`
/// both separate, so one pattern serves Windows paths. One backtrack point, as in
/// `star_match`, at segment level.
pub fn glob_match(pattern: []const u8, path: []const u8) bool {
    return glob_match_case(.exact, pattern, path);
}

fn glob_match_case(comptime case: Case, pattern: []const u8, path: []const u8) bool {
    var p: usize = 0;
    var s: usize = 0;
    var star_p: ?usize = null;
    var star_s: usize = 0;
    const steps_max = (pattern.len + 2) * (path.len + 2);
    var steps: usize = 0;
    while (s <= path.len) : (steps += 1) {
        if (steps > steps_max) return false;
        if (p <= pattern.len) {
            const p_end = segment_end(pattern, p);
            const segment = pattern[p..p_end];
            if (std.mem.eql(u8, segment, "**")) {
                // A final `**` takes every remaining segment.
                if (p_end == pattern.len) return true;
                p = p_end + 1;
                star_p = p;
                star_s = s;
                continue;
            }
            const s_end = segment_end(path, s);
            if (alternatives_match_case(case, segment, path[s..s_end])) {
                p = p_end + 1;
                s = s_end + 1;
                continue;
            }
        }
        if (star_p) |at| {
            assert(at <= pattern.len);
            assert(star_s <= s);
            star_s = segment_end(path, star_s) + 1;
            s = star_s;
            p = at;
            continue;
        }
        return false;
    }
    // The path is used up: the rest of the pattern may only be `**` segments.
    while (p <= pattern.len) : (steps += 1) {
        if (steps > steps_max) return false;
        const p_end = segment_end(pattern, p);
        if (!std.mem.eql(u8, pattern[p..p_end], "**")) return false;
        p = p_end + 1;
    }
    return true;
}

/// A `.env*` file that is not a sample (`.example`, `.sample`, `.template`, `.dist`), in any
/// case.
pub fn env_file(path: []const u8) bool {
    var start = path.len;
    while (start > 0 and !is_separator(path[start - 1])) start -= 1;
    const name = path[start..];
    if (!std.ascii.startsWithIgnoreCase(name, ".env")) return false;
    if (name.len > 4 and name[4] != '.') return false;
    for ([_][]const u8{ ".example", ".sample", ".template", ".dist" }) |suffix| {
        if (std.ascii.endsWithIgnoreCase(name, suffix)) return false;
    }
    return true;
}

/// Does `rule` cover `subject`? `globs` and `words` hold the file rules' expanded globs and
/// the word rules' split patterns.
pub fn rule_match(
    rule: *const Rule,
    globs: []const Glob,
    words: []const Word,
    subject: *const Subject,
) bool {
    const target = subject.action.target;
    if (rule.kind != subject.action.kind) return false;
    assert(rule.word_start <= words.len);
    assert(rule.word_count <= words.len - rule.word_start);
    const pattern_words = words[rule.word_start..][0..rule.word_count];
    return switch (rule.kind) {
        .exec => exec_match_words(pattern_words, subject),
        .file_read, .file_write => {
            if (rule.secret_names and env_file(target)) return true;
            assert(rule.glob_start <= globs.len);
            assert(rule.glob_count <= globs.len - rule.glob_start);
            for (globs[rule.glob_start..][0..rule.glob_count]) |glob| {
                const hit = if (rule.any_case)
                    glob.match_any_case(target)
                else
                    glob.match(target);
                if (hit) return true;
            }
            return false;
        },
        .net => alternatives_match(rule.pattern, target),
        .mcp, .powershell => std.mem.eql(u8, rule.pattern, "*") or
            glob_match(rule.pattern, target),
        .git, .signal, .secret, .spawn, .msg, .plan => words_match_words(pattern_words, subject),
    };
}

const testing = std.testing;

test "glob: dir/** covers the folder itself and what is in it, not a longer name" {
    const glob: Glob = .init("/h/.aws/**");
    try testing.expect(glob.match("/h/.aws"));
    try testing.expect(glob.match("/h/.aws/credentials"));
    try testing.expect(!glob.match("/h/.awsx"));
    try testing.expect(!glob.match("/h/.aw"));
    try testing.expect(!Glob.init("/h/a*/x").match("/h"));
}

test "policy_match_exec: words in order, a final star, alternatives" {
    try testing.expect(exec_match("git push *", "git push origin main"));
    try testing.expect(exec_match("git push *", "git push"));
    try testing.expect(!exec_match("git push *", "git pull"));
    try testing.expect(exec_match("git status|diff", "git diff"));
    try testing.expect(!exec_match("git status", "git status -s"));
    try testing.expect(exec_match("sudo|doas *", "doas rm x"));
    try testing.expect(exec_match("mkfs* *", "mkfs.ext4 /dev/sda"));
    try testing.expect(!exec_match("npm run test *", "npm run"));
}

test "words match: one word each, the rest is free" {
    try testing.expect(
        words_match("* model=*opus*", "subagent model=x/claude-opus-4 worktree=yes"),
    );
    try testing.expect(!words_match("consultant *", "subagent model=a"));
    try testing.expect(words_match("push.*", "push.force"));
    try testing.expect(!words_match("a b", "a"));
}

test "glob match: segments, stars and depth" {
    try testing.expect(glob_match("/p/**", "/p/a/b/c.txt"));
    try testing.expect(glob_match("/p/**", "/p"));
    try testing.expect(glob_match("/p/*.zig", "/p/a.zig"));
    try testing.expect(!glob_match("/p/*.zig", "/p/a/b.zig"));
    try testing.expect(glob_match("/p/**/*.db*", "/p/x/y/project.db-wal"));
    try testing.expect(glob_match("/p/**/settings.json", "/p/settings.json"));
    try testing.expect(glob_match("/p/src|docs/**", "/p/docs/a.md"));
    try testing.expect(!glob_match("/p/src/**", "/q/src/a"));
    try testing.expect(glob_match("C:/p/**", "C:\\p\\a"));
    try testing.expect(!glob_match("/p/a", "/p/a/b"));
}

test "glob head: a literal head rejects early and keeps the result" {
    const glob = Glob.init("/p/src/**/*.zig");
    try testing.expectEqual(@as(u32, 7), glob.head);
    try testing.expect(glob.match("/p/src/a/b.zig"));
    try testing.expect(!glob.match("/q/src/a/b.zig"));
    try testing.expectEqual(@as(u32, 6), Glob.init("/p/a.b").head);
    try testing.expect(Glob.init("/p/a.b").match("/p/a.b"));
    try testing.expect(Glob.init("C:/p/**").match("C:\\p\\x"));
    // Any case: in the head and past it.
    try testing.expect(!glob.match("/P/SRC/a/B.ZIG"));
    try testing.expect(glob.match_any_case("/P/SRC/a/B.ZIG"));
    try testing.expect(!glob.match_any_case("/P/SRC/a/B.ZIP"));
}

test "env files: secrets except the samples" {
    try testing.expect(env_file("/p/.env"));
    try testing.expect(env_file("/p/.env.local"));
    try testing.expect(!env_file("/p/.env.example"));
    try testing.expect(!env_file("/p/.environment"));
    try testing.expect(!env_file("/p/x.env"));
    try testing.expect(env_file("/p/.ENV"));
    try testing.expect(env_file("/p/.Env.local"));
    try testing.expect(!env_file("/p/.ENV.EXAMPLE"));
}

test "parse target" {
    const target = parse_target("file.write docs/**").?;
    try testing.expectEqual(Kind.file_write, target.kind);
    try testing.expectEqualStrings("docs/**", target.pattern);
    try testing.expect(parse_target("Bash(ls)") == null);
    try testing.expect(parse_target("exec ") == null);
}
