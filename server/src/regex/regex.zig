//! Regex for Lua scripts (re.*) over pike.zig (a Pike VM: no backtracking, time
//! O(subject x program)).
//! Each run is priced before it starts:
//! - time: (bytes left + 1) x opcodes <= RUN_CELLS per run, and the cells of all runs in one
//!   request <= CALL_CELLS, checked after each run;
//! - memory: the VM copies a capture array at each Save it passes and drops the dead copies
//!   between frames; a program that needs over RUN_BYTES for one frame fails with a limit error.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const match = @import("match.zig");
const pike = @import("pike.zig");
pub const prefilter = pike.prefilter;
pub const required = @import("required.zig");
pub const PATTERN_MAX = 4096; // REGEX_PATTERN_MAX
pub const GROUPS_MAX = pike.CAPTURE_GROUPS_MAX - 1;
pub const DEPTH_MAX = 64; // REGEX_DEPTH_MAX: group nesting
pub const RUN_CELLS = 256 << 20; // REGEX_RUN_CELLS
pub const CALL_CELLS = 512 << 20; // REGEX_CALL_CELLS
pub const RUN_BYTES = 192 << 20; // REGEX_RUN_BYTES
pub const MATCHES_MAX = 10000; // REGEX_MATCHES_MAX
pub const INTS_MAX = 60000; // REGEX_INTS_MAX
pub const RESULT_MAX = 16 << 20; // REGEX_RESULT_MAX: a gsub result
/// The stack buffer of one compile; a larger compile goes on in the arena.
const COMPILE_BUFFER_SIZE = 16 << 10;

/// A pattern that does not compile, or a limit of the run; call.zig `describe` gives its text.
pub const ExecError = error{
    PatternTooLong,
    InitPastEnd,
    UnknownFlag,
    Backreference,
    NestTooDeep,
    ProgramTooBig,
    TooManyGroups,
    BadRegex,
    SubjectTooLarge,
    MemoryLimit,
    WorkLimit,
    RegexMatchLimit,
    IntsLimit,
};

pub const GroupNames = [pike.CAPTURE_GROUPS_MAX]?[]const u8;

/// A request owns one compiled program per subject mode.
pub const Cache = struct {
    gpa: Allocator,
    entries: [2]?Entry = @splat(null),

    pub fn init(gpa: Allocator) Cache {
        return .{ .gpa = gpa };
    }

    const Entry = struct {
        memory: std.heap.ArenaAllocator.State,
        pattern: []const u8,
        flags: pike.Flags,
        program: pike.Program,
    };

    pub fn deinit(cache: *Cache) void {
        for (cache.entries) |entry| {
            if (entry) |old| old.memory.promote(cache.gpa).deinit();
        }
        cache.* = undefined;
    }

    fn compile(
        cache: *Cache,
        pattern: []const u8,
        flags: pike.Flags,
    ) (ExecError || Allocator.Error)!pike.Program {
        const slot = &cache.entries[if (flags.unicode) 0 else 1];
        if (slot.*) |entry| {
            if (std.meta.eql(entry.flags, flags) and std.mem.eql(u8, entry.pattern, pattern)) {
                return entry.program;
            }
            entry.memory.promote(cache.gpa).deinit();
            slot.* = null;
        }
        var memory: std.heap.ArenaAllocator = .init(cache.gpa);
        errdefer memory.deinit();
        const arena = memory.allocator();
        const key = try arena.dupe(u8, pattern);
        const program = try compile_program(arena, key, flags);
        slot.* = .{ .memory = memory.state, .pattern = key, .flags = flags, .program = program };
        return program;
    }
};

/// A compiled regex + reusable Pike VM for repeated boolean matching across many subjects
/// without re-validating syntax or re-allocating VM buffers per row.
pub const Matcher = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator.State,
    pattern: []const u8,
    base_flags: pike.Flags,
    multiline: bool,
    unicode_prog: ?pike.Program = null,
    unicode_vm: ?pike.Machine = null,
    byte_prog: ?pike.Program = null,
    byte_vm: ?pike.Machine = null,

    pub fn compile(
        gpa: Allocator,
        pattern_in: []const u8,
        options: ExecOptions,
    ) (ExecError || Allocator.Error)!Matcher {
        if (pattern_in.len > PATTERN_MAX) return error.PatternTooLong;
        const split = split_inline_flags(pattern_in);
        const pattern = split.pattern;
        var flags: pike.Flags = .{
            .hash_comments = options.hash_comments,
            .dotall = options.dotall,
            .no_capture = true,
        };
        var multiline = false;
        split.apply(&flags, &multiline);
        flags.multiline = multiline;
        try check_syntax(pattern);
        if (!std.unicode.utf8ValidateSlice(pattern)) flags.unicode = false;

        var mem: std.heap.ArenaAllocator = .init(gpa);
        errdefer mem.deinit();
        const arena = mem.allocator();
        const key = try arena.dupe(u8, pattern);
        const prog = try compile_program(arena, key, flags);
        var vm = try pike.Machine.init(gpa, &prog, RUN_BYTES);
        errdefer vm.deinit(gpa);

        var matcher: Matcher = .{
            .gpa = gpa,
            .arena = mem.state,
            .pattern = key,
            .base_flags = flags,
            .multiline = multiline,
        };
        if (flags.unicode) {
            matcher.unicode_prog = prog;
            matcher.unicode_vm = vm;
        } else {
            matcher.byte_prog = prog;
            matcher.byte_vm = vm;
        }
        return matcher;
    }

    pub fn deinit(matcher: *Matcher) void {
        if (matcher.unicode_vm) |*vm| vm.deinit(matcher.gpa);
        if (matcher.byte_vm) |*vm| vm.deinit(matcher.gpa);
        matcher.arena.promote(matcher.gpa).deinit();
        matcher.* = undefined;
    }

    pub fn group_names(matcher: *const Matcher) GroupNames {
        if (matcher.unicode_prog) |prog| return prog.group_names;
        if (matcher.byte_prog) |prog| return prog.group_names;
        return @splat(null);
    }

    pub fn has_named_groups(matcher: *const Matcher) bool {
        if (matcher.unicode_prog) |prog| return prog.has_named_groups;
        if (matcher.byte_prog) |prog| return prog.has_named_groups;
        return false;
    }
    fn ensure_byte(matcher: *Matcher) (ExecError || Allocator.Error)!void {
        if (matcher.byte_prog != null) return;
        var byte_flags = matcher.base_flags;
        byte_flags.unicode = false;
        var mem = matcher.arena.promote(matcher.gpa);
        const prog = compile_program(mem.allocator(), matcher.pattern, byte_flags) catch |err| {
            matcher.arena = mem.state;
            return err;
        };
        matcher.arena = mem.state;
        const vm = try pike.Machine.init(matcher.gpa, &prog, RUN_BYTES);
        matcher.byte_prog = prog;
        matcher.byte_vm = vm;
    }

    pub fn is_match(matcher: *Matcher, s: []const u8) (ExecError || Allocator.Error)!bool {
        const use_unicode = matcher.base_flags.unicode and std.unicode.utf8ValidateSlice(s);
        if (!use_unicode) try matcher.ensure_byte();
        const prog = if (use_unicode) &matcher.unicode_prog.? else &matcher.byte_prog.?;
        const vm = if (use_unicode) &matcher.unicode_vm.? else &matcher.byte_vm.?;
        const ops = prog.ops;
        if ((s.len + 1) * ops > RUN_CELLS) return error.SubjectTooLarge;
        const r = pike.run(matcher.gpa, vm, prog, s, 0, use_unicode) catch |e| switch (e) {
            error.Over => return error.MemoryLimit,
            error.OutOfMemory => return error.OutOfMemory,
        };
        if (r.matched) return true;
        const cells = (r.stop + 1) * ops + r.extra_cells;
        if (cells > CALL_CELLS) return error.WorkLimit;
        return false;
    }
};

/// The matches of pattern in s from byte init (0-based), at most
/// max_matches. out gets, per match, the byte offsets (start, end; -1 when a group did not
/// take part) of the whole match and of each group. flags: i (ignore case), x (ignore spaces),
/// b (bytes, not UTF-8), m (^ and $ at each line). strict: more than max_matches matches is
/// an error. out_max bounds out's length. last: where the previous match of the same scan
/// ended (-1: none): an empty match there is refused. Returns the groups per match.
pub fn exec(
    gpa: Allocator,
    s: []const u8,
    pattern_in: []const u8,
    flag_text_in: []const u8,
    init: isize,
    max_matches: usize,
    out: *std.ArrayList(i64),
    strict: bool,
    out_max: usize,
    last: isize,
) (ExecError || Allocator.Error)!usize {
    return exec_cached(
        gpa,
        s,
        pattern_in,
        flag_text_in,
        init,
        max_matches,
        out,
        strict,
        out_max,
        last,
        null,
    );
}

/// Options for `exec_cached_options` beyond the flag string.
pub const ExecOptions = struct {
    /// When false, `#` is matched literally rather than starting a regex comment. `exec_cached`
    /// sets it from the pattern and the flags: comments only in x mode.
    hash_comments: bool = true,
    /// Base dotall behavior for `.` (overridden by inline `(?s)` / `(?-s)` or `flags="s"`).
    dotall: bool = true,
};

/// Closed set of common LLM regex syntax mistakes for actionable error/fallback hints.
pub const PatternMistake = enum {
    none,
    double_escape_in_raw,
    lua_percent_escape,
    format_braces,
    unclosed_delimiter,
};

/// Classifies common regex mistakes made in Lua scripts so callers can give a concrete fix hint.
pub fn classify_pattern_mistake(pattern: []const u8) PatternMistake {
    if (std.mem.find(u8, pattern, "\\\\[") != null or
        std.mem.find(u8, pattern, "\\\\(") != null or
        std.mem.find(u8, pattern, "\\\\{") != null)
    {
        return .double_escape_in_raw;
    }
    var i: usize = 0;
    while (i + 1 < pattern.len) : (i += 1) {
        if (pattern[i] == '%') {
            switch (pattern[i + 1]) {
                '(', ')', '[', ']', 'd', 's', 'w', 'a', 'l', 'u', 'p', 'x' => {
                    return .lua_percent_escape;
                },
                else => {},
            }
        }
    }
    i = 0;
    while (i < pattern.len) : (i += 1) {
        if (pattern[i] == '\\') {
            i += 1;
            continue;
        }
        if (pattern[i] == '{' and i + 1 < pattern.len) {
            const next = pattern[i + 1];
            if (!std.ascii.isDigit(next) and next != ',') return .format_braces;
        }
    }
    var in_class = false;
    var paren_depth: i32 = 0;
    i = 0;
    while (i < pattern.len) : (i += 1) {
        if (pattern[i] == '\\') {
            i += 1;
            continue;
        }
        if (in_class) {
            if (pattern[i] == ']') in_class = false;
            continue;
        }
        switch (pattern[i]) {
            '[' => in_class = true,
            '(' => paren_depth += 1,
            ')' => paren_depth -= 1,
            else => {},
        }
    }
    if (in_class or paren_depth != 0) return .unclosed_delimiter;
    return .none;
}

/// Human-readable hint for a recognized regex mistake, or null when no specific pattern matched.
pub fn pattern_mistake_hint(pattern: []const u8) ?[]const u8 {
    return switch (classify_pattern_mistake(pattern)) {
        .none => null,
        .double_escape_in_raw => "in raw Lua strings [=[...]=], use single \\, e.g. \\[ not \\\\[",
        .lua_percent_escape => "use \\ instead of Lua % for regex escapes",
        .format_braces => "escape literal braces as \\{...\\}; quantifiers need digits like {2,4}",
        .unclosed_delimiter => "unclosed '[' or '(' - escape literal brackets",
    };
}

/// `exec` with optional request-owned compiled programs. Each scan has its own VM state. `#`
/// starts a comment only in x mode (`hash_comments_enabled`).
pub fn exec_cached(
    gpa: Allocator,
    s: []const u8,
    pattern_in: []const u8,
    flag_text_in: []const u8,
    init: isize,
    max_matches: usize,
    out: *std.ArrayList(i64),
    strict: bool,
    out_max: usize,
    last: isize,
    cache: ?*Cache,
) (ExecError || Allocator.Error)!usize {
    return exec_cached_options(
        gpa,
        s,
        pattern_in,
        flag_text_in,
        init,
        max_matches,
        out,
        strict,
        out_max,
        last,
        cache,
        .{ .hash_comments = hash_comments_enabled(pattern_in, flag_text_in) },
    );
}

const InlineFlags = struct {
    pattern: []const u8,
    case_insensitive: ?bool = null,
    ignore_whitespace: ?bool = null,
    dotall: ?bool = null,
    multiline: ?bool = null,
    byte_mode: ?bool = null,

    fn apply(self: InlineFlags, flags: *pike.Flags, multiline: *bool) void {
        if (self.case_insensitive) |v| flags.case_insensitive = v;
        if (self.ignore_whitespace) |v| {
            flags.ignore_whitespace = v;
            flags.hash_comments = v;
        }
        if (self.dotall) |v| flags.dotall = v;
        if (self.multiline) |v| multiline.* = v;
        if (self.byte_mode) |v| flags.unicode = !v;
    }
};

fn split_inline_flags(pattern_in: []const u8) InlineFlags {
    var out: InlineFlags = .{ .pattern = pattern_in };
    var rest = pattern_in;
    // Consume one or more leading inline flag groups like `(?i)`, `(?im)`, `(?i)(?m)`, `(?-s)`.
    // Stop before scoped groups `(?i:...)`, lookarounds, named groups, or non-flag groups.
    while (std.mem.startsWith(u8, rest, "(?")) {
        const close = std.mem.findScalar(u8, rest, ')') orelse break;
        if (close <= 2) break;
        const body = rest[2..close];
        var valid = true;
        var saw_flag = false;
        var saw_dash = false;
        for (body) |c| switch (c) {
            'i', 'm', 's', 'x', 'b' => saw_flag = true,
            '-' => {
                if (saw_dash) {
                    valid = false;
                    break;
                }
                saw_dash = true;
            },
            else => {
                valid = false;
                break;
            },
        };
        if (!valid or !saw_flag) break;
        var neg = false;
        for (body) |c| switch (c) {
            '-' => neg = true,
            'i' => out.case_insensitive = !neg,
            'm' => out.multiline = !neg,
            's' => out.dotall = !neg,
            'x' => out.ignore_whitespace = !neg,
            'b' => out.byte_mode = !neg,
            else => unreachable,
        };
        rest = rest[close + 1 ..];
    }
    out.pattern = rest;
    return out;
}

/// True when `x` (verbose / ignore-whitespace) mode is active in `flags` or a leading inline
/// `(?...x...)` prefix. Without `x`, `#` is a literal byte rather than a line comment.
pub fn hash_comments_enabled(pattern: []const u8, flags: []const u8) bool {
    var enabled = false;
    var neg = false;
    for (flags) |c| switch (c) {
        '-' => neg = true,
        'x' => enabled = !neg,
        else => {},
    };
    const split = split_inline_flags(pattern);
    if (split.ignore_whitespace) |v| enabled = v;
    return enabled;
}

/// True when `(?s)` is explicitly enabled at the start of `pattern`.
pub fn requests_dotall(pattern: []const u8) bool {
    const split = split_inline_flags(pattern);
    return split.dotall == true;
}

/// The literals that a text needs for a match of `pattern`, in `arena`; none when the pattern
/// has no useful ones or does not compile (the run then reports the error).
pub fn required_of(
    arena: Allocator,
    pattern_in: []const u8,
    ignore_case: bool,
    options: ExecOptions,
) Allocator.Error!required.Required {
    if (pattern_in.len > PATTERN_MAX) return .{};
    const split = split_inline_flags(pattern_in);
    var flags: pike.Flags = .{
        .hash_comments = options.hash_comments,
        .dotall = options.dotall,
        .case_insensitive = ignore_case,
    };
    var multiline = false;
    split.apply(&flags, &multiline);
    flags.multiline = multiline;
    if (!flags.unicode or !std.unicode.utf8ValidateSlice(split.pattern)) return .{};
    check_syntax(split.pattern) catch return .{};
    return required.of_pattern(arena, split.pattern, flags);
}

/// Extracts named capture group names (`(?<name>...)` / `(?P<name>...)`) from a pattern.
/// Returned slices point into `pattern_in` (so caller retains lifetime).
pub fn extract_group_names(
    gpa: Allocator,
    pattern_in: []const u8,
    flag_text_in: []const u8,
    options: ExecOptions,
) (ExecError || Allocator.Error)!struct { names: GroupNames, has_named: bool, groups: usize } {
    if (pattern_in.len > PATTERN_MAX) return error.PatternTooLong;
    const split = split_inline_flags(pattern_in);
    var flags: pike.Flags = .{
        .hash_comments = options.hash_comments,
        .dotall = options.dotall,
    };
    var multiline = false;
    try apply_flag_text(flag_text_in, &flags, &multiline);
    split.apply(&flags, &multiline);
    flags.multiline = multiline;
    try check_syntax(split.pattern);
    if (!std.unicode.utf8ValidateSlice(split.pattern)) flags.unicode = false;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var compiled = split.pattern;
    if (!flags.unicode) {
        var bytes: std.ArrayList(u8) = .empty;
        for (split.pattern) |byte| {
            var buffer: [4]u8 = undefined;
            const size = std.unicode.utf8Encode(byte, &buffer) catch unreachable;
            try bytes.appendSlice(arena, buffer[0..size]);
        }
        compiled = bytes.items;
    }
    var diag: pike.Diagnostic = .{};
    const prog = pike.create_diagnosed(arena, compiled, flags, &diag) catch |err| switch (err) {
        error.BadRegex => return switch (diag.reason) {
            .backreference => error.Backreference,
            .too_many_capture_groups => error.TooManyGroups,
            else => error.BadRegex,
        },
        error.ProgramTooBig => return error.ProgramTooBig,
        error.OutOfMemory => return error.OutOfMemory,
    };
    var out: GroupNames = @splat(null);
    if (prog.has_named_groups) {
        const base_off = @intFromPtr(split.pattern.ptr) - @intFromPtr(pattern_in.ptr);
        for (prog.group_names, 0..) |nm_opt, idx| {
            if (nm_opt) |nm| {
                const rel = @intFromPtr(nm.ptr) - @intFromPtr(compiled.ptr);
                const src_rel: usize = if (flags.unicode) rel else blk: {
                    var src_i: usize = 0;
                    var enc_i: usize = 0;
                    while (src_i < split.pattern.len and enc_i < rel) : (src_i += 1) {
                        enc_i += if (split.pattern[src_i] < 0x80) 1 else 2;
                    }
                    break :blk src_i;
                };
                out[idx] = pattern_in[base_off + src_rel ..][0..nm.len];
            }
        }
    }
    return .{
        .names = out,
        .has_named = prog.has_named_groups,
        .groups = prog.save_top / 2 + 1,
    };
}

fn apply_flag_text(
    flag_text: []const u8,
    flags: *pike.Flags,
    multiline: *bool,
) error{UnknownFlag}!void {
    var neg = false;
    var saw_flag = false;
    for (flag_text) |c| switch (c) {
        '-' => {
            if (neg) return error.UnknownFlag;
            neg = true;
        },
        'i' => {
            flags.case_insensitive = !neg;
            saw_flag = true;
        },
        'x' => {
            flags.ignore_whitespace = !neg;
            flags.hash_comments = !neg;
            saw_flag = true;
        },
        's' => {
            flags.dotall = !neg;
            saw_flag = true;
        },
        'b' => {
            flags.unicode = neg;
            saw_flag = true;
        },
        'm' => {
            multiline.* = !neg;
            saw_flag = true;
        },
        else => return error.UnknownFlag,
    };
    if (neg and !saw_flag) return error.UnknownFlag;
}

/// `exec_cached` with explicit engine options (e.g. `.hash_comments = false` for grep/filter).
pub fn exec_cached_options(
    gpa: Allocator,
    s: []const u8,
    pattern_in: []const u8,
    flag_text_in: []const u8,
    init: isize,
    max_matches: usize,
    out: *std.ArrayList(i64),
    strict: bool,
    out_max: usize,
    last: isize,
    cache: ?*Cache,
    options: ExecOptions,
) (ExecError || Allocator.Error)!usize {
    if (pattern_in.len > PATTERN_MAX) return error.PatternTooLong;
    if (init < 0 or init > s.len) return error.InitPastEnd;
    // (?i), (?m), (?s), (?x) or a mix at the start, as RE2 writes them.
    const split = split_inline_flags(pattern_in);
    const pattern = split.pattern;
    var flags: pike.Flags = .{
        .hash_comments = options.hash_comments,
        .dotall = options.dotall,
    };
    var multiline = false;
    try apply_flag_text(flag_text_in, &flags, &multiline);
    split.apply(&flags, &multiline);
    flags.multiline = multiline;
    try check_syntax(pattern);
    // Unicode mode must not see invalid UTF-8; byte mode reads one byte per step
    if (!std.unicode.utf8ValidateSlice(s) or
        !std.unicode.utf8ValidateSlice(pattern)) flags.unicode = false;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    // the compile's memory: a stack buffer first (no locked arena call per node), then the arena
    var compile_buffer: [COMPILE_BUFFER_SIZE]u8 = undefined;
    var compile_state: std.heap.BufferFirstAllocator = .init(
        &compile_buffer,
        arena_state.allocator(),
    );
    const program = if (cache) |owner|
        try owner.compile(pattern, flags)
    else
        try compile_program(compile_state.allocator(), pattern, flags);
    const groups = program.save_top / 2 + 1;
    var m = try pike.Machine.init(gpa, &program, RUN_BYTES);
    defer m.deinit(gpa);
    var scan: Scan = .{
        .gpa = gpa,
        .m = &m,
        .p = &program,
        .groups = groups,
        .unicode = flags.unicode,
        .out = out,
        .out_max = out_max,
        .last_end = last,
    };
    const limit = if (strict) max_matches + 1 else max_matches;
    const from: usize = @intCast(init);
    try segment(&scan, s, 0, s.len, from, limit);
    if (scan.found > max_matches) return error.RegexMatchLimit;
    return groups;
}

fn compile_program(
    arena: Allocator,
    pattern: []const u8,
    flags: pike.Flags,
) (ExecError || Allocator.Error)!pike.Program {
    var compiled = pattern;
    if (!flags.unicode) {
        // Byte mode compiles each pattern byte as its code point.
        var bytes: std.ArrayList(u8) = .empty;
        for (pattern) |byte| {
            var buffer: [4]u8 = undefined;
            const size = std.unicode.utf8Encode(byte, &buffer) catch unreachable;
            try bytes.appendSlice(arena, buffer[0..size]);
        }
        compiled = bytes.items;
    }
    var diag: pike.Diagnostic = .{};
    return pike.create_diagnosed(arena, compiled, flags, &diag) catch |err| switch (err) {
        error.BadRegex => switch (diag.reason) {
            .backreference => error.Backreference,
            .too_many_capture_groups => error.TooManyGroups,
            else => error.BadRegex,
        },
        error.ProgramTooBig => error.ProgramTooBig,
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// Group nesting depth checked before the parse.
fn check_syntax(pattern: []const u8) error{NestTooDeep}!void {
    var depth: usize = 0;
    var escaped = false;
    var in_class = false;
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        const c = pattern[i];
        if (escaped) {
            escaped = false;
            continue;
        }
        if (c == '\\') {
            escaped = true;
            continue;
        }
        if (in_class) {
            if (c == '[' and i + 2 < pattern.len and pattern[i + 1] == ':') {
                if (std.mem.find(u8, pattern[i + 2 ..], ":]")) |rel| {
                    i += 2 + rel + 1;
                    continue;
                }
            }
            if (c == ']') in_class = false;
            continue;
        }
        if (c == '[') {
            in_class = true;
            if (i + 1 < pattern.len and pattern[i + 1] == '^') i += 1;
            if (i + 1 < pattern.len and pattern[i + 1] == ']') i += 1;
            continue;
        }
        if (c == '(') {
            depth += 1;
            if (depth > DEPTH_MAX) return error.NestTooDeep;
        } else if (c == ')') depth -|= 1;
    }
}

/// The state of one exec across its segments. Its pointers live for the exec call (rule 4).
const Scan = struct {
    gpa: Allocator,
    m: *pike.Machine,
    p: *const pike.Program,
    groups: usize,
    unicode: bool,
    out: *std.ArrayList(i64),
    out_max: usize,
    cells: usize = 0,
    last_end: isize,
    found: usize = 0,
};

/// The matches in s[start..end] (a subject of its own) from byte from; offsets in out are of s.
fn segment(
    scan: *Scan,
    whole: []const u8,
    start: usize,
    end: usize,
    from: usize,
    max_matches: usize,
) (error{ SubjectTooLarge, MemoryLimit, WorkLimit, IntsLimit } || Allocator.Error)!void {
    const s = whole[start..end];
    assert(from >= start);
    var pos = from - start;
    const ops = scan.p.ops;
    // bounded: pos grows each pass
    while (scan.found < max_matches and pos <= s.len) {
        const left = s.len - pos + 1;
        if (left * ops > RUN_CELLS) return error.SubjectTooLarge;
        const r = pike.run(scan.gpa, scan.m, scan.p, s, pos, scan.unicode) catch |e| switch (e) {
            error.Over => return error.MemoryLimit,
            error.OutOfMemory => return error.OutOfMemory,
        };
        scan.cells += (r.stop - pos + 1) * ops + r.extra_cells;
        if (scan.cells > CALL_CELLS) return error.WorkLimit;
        var a: i64 = -1;
        var b: i64 = -1;
        if (r.matched) {
            a = r.saved[0];
            b = r.saved[1];
        }
        if (a < pos or b < a) break; // no match (or an unexpected one: stop, never loop)
        const st: i64 = @intCast(start);
        // an empty match right after the previous match is not a new one (Lua 5.4)
        if (!(a == b and st + a == scan.last_end)) {
            if (scan.out.items.len + 2 * scan.groups > scan.out_max) return error.IntsLimit;
            try scan.out.ensureUnusedCapacity(scan.gpa, 2 * scan.groups);
            for (0..scan.groups) |g| {
                const x = r.saved[2 * g];
                const y = r.saved[2 * g + 1];
                scan.out.appendAssumeCapacity(if (x < 0) x else st + x);
                scan.out.appendAssumeCapacity(if (y < 0) y else st + y);
            }
            scan.found += 1;
            scan.last_end = @intCast(st + b);
        }
        if (b > a) {
            pos = @intCast(b);
            continue;
        }
        const au: usize = @intCast(a);
        if (au >= s.len) break;
        var size: usize = 1;
        if (scan.unicode) size = std.unicode.utf8ByteSequenceLength(s[au]) catch 1;
        pos = au + size;
    }
}

const testing = std.testing;

test "exec reports matches, groups and errors" {
    // Method: run exec on small subjects and read the offsets.
    const gpa = testing.allocator;
    var out: std.ArrayList(i64) = .empty;
    defer out.deinit(gpa);
    const groups = try exec(
        gpa,
        "key = value",
        "(\\w+) = (\\w+)",
        "",
        0,
        1,
        &out,
        false,
        INTS_MAX,
        -1,
    );
    try testing.expectEqual(@as(usize, 3), groups);
    try testing.expectEqualSlices(i64, &.{ 0, 11, 0, 3, 6, 11 }, out.items);
    out.clearRetainingCapacity();
    _ = try exec(gpa, "a\nb", "^\\w$", "m", 0, 10, &out, false, INTS_MAX, -1);
    try testing.expectEqualSlices(i64, &.{ 0, 1, 2, 3 }, out.items);
    // POSIX classes now work natively.
    out.clearRetainingCapacity();
    _ = try exec(gpa, "123abc", "[[:alpha:]]+", "", 0, 1, &out, false, INTS_MAX, -1);
    try testing.expectEqualSlices(i64, &.{ 3, 6 }, out.items);

    // Backreferences fail explicitly instead of matching literal digits.
    try testing.expectError(
        error.Backreference,
        exec(gpa, "a1", "(a)\\1", "", 0, 1, &out, false, INTS_MAX, -1),
    );
    try testing.expectError(
        error.BadRegex,
        exec(gpa, "x", "(", "", 0, 1, &out, false, INTS_MAX, -1),
    );
    // Up to 32 user capture groups succeed; 33 fails with TooManyGroups.
    out.clearRetainingCapacity();
    const groups32 = try exec(
        gpa,
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        "(a)(a)(a)(a)(a)(a)(a)(a)(a)(a)(a)" ++
            "(a)(a)(a)(a)(a)(a)(a)(a)(a)(a)(a)" ++
            "(a)(a)(a)(a)(a)(a)(a)(a)(a)(a)",
        "",
        0,
        1,
        &out,
        false,
        INTS_MAX,
        -1,
    );
    try testing.expectEqual(@as(usize, 33), groups32);
    try testing.expectError(
        error.TooManyGroups,
        exec(
            gpa,
            "x",
            "(a)(a)(a)(a)(a)(a)(a)(a)(a)(a)(a)" ++
                "(a)(a)(a)(a)(a)(a)(a)(a)(a)(a)(a)" ++
                "(a)(a)(a)(a)(a)(a)(a)(a)(a)(a)(a)",
            "",
            0,
            1,
            &out,
            false,
            INTS_MAX,
            -1,
        ),
    );

    // Combined leading inline flags `(?i)(?m)`, `(?s)`, `(?-s)`, scoped `(?i:...)`, hex/unicode,
    // and named capture groups `(?<name>...)` / `(?P<name>...)`.
    out.clearRetainingCapacity();
    _ = try exec(gpa, "Foo\nBAR", "(?i)(?m)^bar$", "", 0, 4, &out, false, INTS_MAX, -1);
    try testing.expectEqualSlices(i64, &.{ 4, 7 }, out.items);

    out.clearRetainingCapacity();
    _ = try exec(gpa, "a\nb", "(?-s)a.b", "", 0, 4, &out, false, INTS_MAX, -1);
    try testing.expectEqual(@as(usize, 0), out.items.len);

    out.clearRetainingCapacity();
    _ = try exec(gpa, "a\nb", "(?s)a.b", "", 0, 4, &out, false, INTS_MAX, -1);
    try testing.expectEqualSlices(i64, &.{ 0, 3 }, out.items);

    out.clearRetainingCapacity();
    _ = try exec(gpa, "abC", "a(?i:b)C", "", 0, 4, &out, false, INTS_MAX, -1);
    try testing.expectEqualSlices(i64, &.{ 0, 3 }, out.items);

    out.clearRetainingCapacity();
    _ = try exec(gpa, "x\x1by\u{00e9}", "\\x1b.\\u{e9}", "", 0, 4, &out, false, INTS_MAX, -1);
    try testing.expectEqualSlices(i64, &.{ 1, 5 }, out.items);

    const meta = try extract_group_names(
        gpa,
        "(?<tag>TODO|FIXME)(?:\\((?P<owner>[^)]+)\\))?",
        "",
        .{},
    );
    try testing.expect(meta.has_named);
    try testing.expectEqualStrings("tag", meta.names[1].?);
    try testing.expectEqualStrings("owner", meta.names[2].?);
}

test "regex: a small pattern with groups searches one long line" {
    const gpa = testing.allocator;
    var out: std.ArrayList(i64) = .empty;
    defer out.deinit(gpa);
    // A minified file is one line: the copies of dead threads must not add up.
    const line = try gpa.alloc(u8, 2 << 20);
    defer gpa.free(line);
    for (line, 0..) |*byte, i| byte.* = "ab,"[i % 3];
    @memcpy(line[line.len - 8 ..], "x=\"end\";");
    const pattern = "(\\w+)=(\"([^\"]*)\"|'([^']*)');";
    _ = try exec(gpa, line, pattern, "", 0, 10, &out, false, INTS_MAX, -1);
    const end: i64 = @intCast(line.len);
    try testing.expectEqualSlices(i64, &.{ end - 6, end - 1 }, out.items[4..6]);
}

test "regex: named captures work in byte mode and invalid flags fail" {
    const gpa = testing.allocator;
    const meta_byte = try extract_group_names(
        gpa,
        "(?<prefix>caf\xc3\xa9)(?P<num>\\d+)",
        "b",
        .{},
    );
    try testing.expect(meta_byte.has_named);
    try testing.expectEqualStrings("prefix", meta_byte.names[1].?);
    try testing.expectEqualStrings("num", meta_byte.names[2].?);

    var out: std.ArrayList(i64) = .empty;
    defer out.deinit(gpa);
    try testing.expectError(
        error.UnknownFlag,
        exec(gpa, "abc", "a", "-", 0, 1, &out, false, INTS_MAX, -1),
    );
    try testing.expectError(
        error.UnknownFlag,
        exec(gpa, "abc", "a", "--i", 0, 1, &out, false, INTS_MAX, -1),
    );
    try testing.expectError(
        error.BadRegex,
        exec(gpa, "abc", "[z-a]", "", 0, 1, &out, false, INTS_MAX, -1),
    );
}
test "regex: Matcher (?x) comments, -x flag, class parens depth, and byte-mode edge cases" {
    const gpa = testing.allocator;

    // 1. Matcher.compile with hash_comments=false still honors inline (?x) comments.
    var m = try Matcher.compile(gpa, "(?x) a # comment\n b", .{ .hash_comments = false });
    defer m.deinit();
    try testing.expect(try m.is_match("ab"));
    try testing.expect(!(try m.is_match("a#comment\nb")));

    // 2. -x flag must NOT enable hash comments, and (?x)(?-x) disables them.
    try testing.expect(!hash_comments_enabled("a#b", "-x"));
    try testing.expect(!hash_comments_enabled("(?-x)a#b", "x"));
    var out: std.ArrayList(i64) = .empty;
    defer out.deinit(gpa);
    _ = try exec(gpa, "a#b", "a#b", "-x", 0, 1, &out, false, INTS_MAX, -1);
    try testing.expectEqualSlices(i64, &.{ 0, 3 }, out.items);

    // 3. Literal '(' inside [...] must not trip NestTooDeep.
    var many_parens: [DEPTH_MAX + 10]u8 = @splat('(');
    many_parens[0] = '[';
    many_parens[many_parens.len - 1] = ']';
    out.clearRetainingCapacity();
    _ = try exec(gpa, "(", &many_parens, "", 0, 1, &out, false, INTS_MAX, -1);
    try testing.expectEqualSlices(i64, &.{ 0, 1 }, out.items);

    // 4. Byte mode: \xff matches 0xff, \u{0161} does not match 'a', init==s.len does not panic.
    out.clearRetainingCapacity();
    _ = try exec(gpa, "a\xff", "\\xff", "b", 0, 1, &out, false, INTS_MAX, -1);
    try testing.expectEqualSlices(i64, &.{ 1, 2 }, out.items);
    out.clearRetainingCapacity();
    _ = try exec(gpa, "a", "\\u{0161}", "b", 0, 1, &out, false, INTS_MAX, -1);
    try testing.expectEqual(@as(usize, 0), out.items.len);
    out.clearRetainingCapacity();
    _ = try exec(gpa, "a", "(?s).(?<=a)", "b", 1, 1, &out, false, INTS_MAX, -1);
    try testing.expectEqual(@as(usize, 0), out.items.len);
}
