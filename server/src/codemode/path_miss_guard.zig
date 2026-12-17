//! Session-scoped guard against repeated blind guessing of nonexistent file paths.
//! Tracks consecutive missing-path failures across codemode runs. A single miss passes through
//! untouched (preserving existing close-name hints); a second miss escalates with an explicit
//! enforcement block and lists the nearest existing folder's real entries; a third miss arms a
//! lock that blocks further speculative missing-path guesses upfront until the script runs a
//! discovery call (`query{from="files", ...}` / `query{from="symbols", ...}`) or uses an existing
//! path.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Consecutive (or per-folder) missing-path runs that trigger an escalation warning + listing.
pub const WARN_AT: u8 = 2;
/// Consecutive (or per-folder) missing-path runs that arm the upfront missing-path lock.
pub const LOCK_AT: u8 = 3;
/// Distinct parent folders tracked at once per session.
const DIRS_MAX: usize = 8;
/// Bytes kept for the most recently missed nearest existing folder.
const FOLDER_BYTES_MAX: usize = 256;
/// Maximum real directory entries shown in an enforcement listing.
const ENTRIES_SHOWN_MAX: u32 = 40;
/// Maximum directory entries scanned when listing a folder for enforcement.
const ENTRIES_SCAN_MAX: u32 = 4_000;
/// Maximum literal path occurrences inspected when checking a locked script.
const SCRIPT_PATHS_MAX: usize = 64;

pub const Info = struct {
    misses: u8,
    dir_misses: u8,
    folder: []const u8,
};

pub const Verdict = union(enum) {
    none,
    warn: Info,
    lock: Info,
};

pub const Guard = struct {
    consecutive_misses: u8 = 0,
    locked: bool = false,
    last_folder_buf: [FOLDER_BYTES_MAX]u8 = @splat(0),
    last_folder_len: u16 = 0,
    dir_hashes: [DIRS_MAX]u64 = @splat(0),
    dir_counts: [DIRS_MAX]u8 = @splat(0),
    dir_len: u8 = 0,
    dir_next: u8 = 0,

    pub fn reset(self: *Guard) void {
        self.* = .{};
    }

    pub fn last_folder(self: *const Guard) []const u8 {
        assert(self.last_folder_len <= FOLDER_BYTES_MAX);
        return self.last_folder_buf[0..self.last_folder_len];
    }

    /// Updates state after a finished codemode run. A successful run or a non-path failure clears
    /// the streak; a missing-path failure advances the streak and returns `.warn` or `.lock`.
    pub fn record(self: *Guard, failed: bool, result_text: []const u8) Verdict {
        if (!failed) {
            self.reset();
            return .none;
        }
        const folder = extract_missing_folder(result_text) orelse {
            self.consecutive_misses = 0;
            self.locked = false;
            return .none;
        };
        self.consecutive_misses = @min(self.consecutive_misses +| 1, 255);
        self.set_last_folder(folder);
        const dir_count = self.bump_dir(folder);
        const info: Info = .{
            .misses = self.consecutive_misses,
            .dir_misses = dir_count,
            .folder = self.last_folder(),
        };
        if (self.consecutive_misses >= LOCK_AT or dir_count >= LOCK_AT) {
            self.locked = true;
            return .{ .lock = info };
        }
        if (self.consecutive_misses >= WARN_AT or dir_count >= WARN_AT) {
            return .{ .warn = info };
        }
        return .none;
    }

    /// Returns enforcement info when the guard is locked and `code` is NOT a discovery script and
    /// references a literal nonexistent path under `root`. Existing paths and discovery scripts
    /// always pass so the model can never deadlock.
    pub fn check_locked(
        self: *const Guard,
        io: Io,
        root: []const u8,
        code: []const u8,
    ) ?Blocked {
        if (!self.locked) return null;
        if (is_discovery_script(code)) return null;
        const missing = first_missing_literal_path(io, root, code) orelse return null;
        return .{
            .info = .{
                .misses = self.consecutive_misses,
                .dir_misses = self.dir_count_of(self.last_folder()),
                .folder = self.last_folder(),
            },
            .missing_path = missing,
        };
    }

    fn set_last_folder(self: *Guard, folder: []const u8) void {
        const n = @min(folder.len, FOLDER_BYTES_MAX);
        @memcpy(self.last_folder_buf[0..n], folder[0..n]);
        self.last_folder_len = @intCast(n);
    }

    fn bump_dir(self: *Guard, folder: []const u8) u8 {
        if (folder.len == 0) return self.consecutive_misses;
        const h = std.hash.Wyhash.hash(0, folder);
        for (0..self.dir_len) |i| {
            if (self.dir_hashes[i] == h) {
                self.dir_counts[i] = @min(self.dir_counts[i] +| 1, 255);
                return self.dir_counts[i];
            }
        }
        const slot = self.dir_next;
        self.dir_hashes[slot] = h;
        self.dir_counts[slot] = 1;
        self.dir_next = @intCast((@as(usize, slot) + 1) % DIRS_MAX);
        self.dir_len = @min(self.dir_len + 1, @as(u8, DIRS_MAX));
        return 1;
    }

    fn dir_count_of(self: *const Guard, folder: []const u8) u8 {
        if (folder.len == 0) return self.consecutive_misses;
        const h = std.hash.Wyhash.hash(0, folder);
        for (0..self.dir_len) |i| {
            if (self.dir_hashes[i] == h) return self.dir_counts[i];
        }
        return self.consecutive_misses;
    }
};

pub const Blocked = struct {
    info: Info,
    missing_path: []const u8,
};

/// Returns the nearest existing folder when `result_text` reports a missing path, `""` when it is
/// a missing-path error without a nearest-folder hint, or `null` when it is not a missing-path
/// error.
pub fn extract_missing_folder(result_text: []const u8) ?[]const u8 {
    const is_missing = std.mem.find(u8, result_text, "Not_Exist") != null or
        std.mem.find(u8, result_text, "Error: path not found:") != null or
        std.mem.find(u8, result_text, "Error: file not found:") != null;
    if (!is_missing) return null;
    const marker = "Nearest folder that exists: ";
    const pos = std.mem.find(u8, result_text, marker) orelse return "";
    const rest = result_text[pos + marker.len ..];
    if (rest.len == 0) return "";
    if (rest[0] == '.' and (rest.len == 1 or rest[1] == '.' or rest[1] == ' ' or rest[1] == '\n')) {
        return ".";
    }
    var end: usize = 0;
    while (end < rest.len) : (end += 1) {
        const ch = rest[end];
        if (ch == '\n' or ch == '\r' or ch == '(' or ch == ',') break;
        if (ch == '.' and (end + 1 == rest.len or rest[end + 1] == ' ' or rest[end + 1] == '\n')) {
            break;
        }
    }
    return std.mem.trimEnd(u8, rest[0..end], " ");
}

/// True when `code` runs a file/symbol discovery query or does not invoke `read`/`grep`.
pub fn is_discovery_script(code: []const u8) bool {
    if (std.mem.find(u8, code, "from=\"files\"") != null or
        std.mem.find(u8, code, "from='files'") != null or
        std.mem.find(u8, code, "from = \"files\"") != null or
        std.mem.find(u8, code, "from = 'files'") != null or
        std.mem.find(u8, code, "from=\"symbols\"") != null or
        std.mem.find(u8, code, "from='symbols'") != null or
        std.mem.find(u8, code, "from = \"symbols\"") != null or
        std.mem.find(u8, code, "from = 'symbols'") != null)
    {
        return true;
    }
    const has_read = std.mem.find(u8, code, "read{") != null or
        std.mem.find(u8, code, "read(") != null or
        std.mem.find(u8, code, "read {") != null;
    const has_grep = std.mem.find(u8, code, "grep{") != null or
        std.mem.find(u8, code, "grep {") != null;
    return !has_read and !has_grep;
}

/// Scans literal `path="..."` / `path='...'` strings inside `code` and returns the first one that
/// does not exist under `root`. Ignores library roots (`name:rel`) and dynamic concatenations.
pub fn first_missing_literal_path(io: Io, root: []const u8, code: []const u8) ?[]const u8 {
    if (root.len == 0) return null;
    var cursor: usize = 0;
    var checked: usize = 0;
    while (cursor < code.len and checked < SCRIPT_PATHS_MAX) {
        const hit = std.mem.findPos(u8, code, cursor, "path") orelse break;
        cursor = hit + 4;
        if (hit > 0 and is_ident_byte(code[hit - 1])) continue;
        while (cursor < code.len and is_space_or_tab(code[cursor])) : (cursor += 1) {}
        if (cursor >= code.len or code[cursor] != '=') continue;
        cursor += 1;
        while (cursor < code.len and is_space_or_tab(code[cursor])) : (cursor += 1) {}
        if (cursor >= code.len) break;
        const quote = code[cursor];
        if (quote != '"' and quote != '\'') continue;
        cursor += 1;
        const start = cursor;
        while (cursor < code.len and code[cursor] != quote and
            code[cursor] != '\n') : (cursor += 1)
        {}
        if (cursor >= code.len or code[cursor] != quote) continue;
        const raw = code[start..cursor];
        cursor += 1;
        // Skip string concatenation expressions like `path=dir.."file"`.
        var after = cursor;
        while (after < code.len and (code[after] == ' ' or code[after] == '\t')) : (after += 1) {}
        if (after + 1 < code.len and code[after] == '.' and code[after + 1] == '.') continue;
        if (raw.len == 0 or std.mem.findScalar(u8, raw, ':') != null) continue;
        if (std.mem.findScalar(u8, raw, '*') != null) continue;
        checked += 1;
        if (!path_exists_under(io, root, raw)) return raw;
    }
    return null;
}
fn is_ident_byte(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn is_space_or_tab(ch: u8) bool {
    return ch == ' ' or ch == '\t';
}

fn path_exists_under(io: Io, root: []const u8, raw: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const full = if (std.fs.path.isAbsolute(raw))
        raw
    else
        std.fmt.bufPrint(&buf, "{s}/{s}", .{ root, raw }) catch return true;
    _ = Io.Dir.cwd().statFile(io, full, .{}) catch return false;
    return true;
}

/// Lists up to `ENTRIES_SHOWN_MAX` non-hidden entries in `folder` under `root` (sorted, trailing
/// `/` for subdirectories). Returns `""` when the folder cannot be opened or is empty.
pub fn list_folder_entries(
    arena: Allocator,
    io: Io,
    root: []const u8,
    folder: []const u8,
) Allocator.Error![]const u8 {
    if (root.len == 0 or folder.len == 0) return "";
    const full = if (std.mem.eql(u8, folder, "."))
        root
    else if (std.fs.path.isAbsolute(folder))
        folder
    else
        try std.fs.path.join(arena, &.{ root, folder });
    var dir = Io.Dir.cwd().openDir(io, full, .{ .iterate = true }) catch return "";
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var scanned: u32 = 0;
    var total: u32 = 0;
    var it = dir.iterate();
    while (scanned < ENTRIES_SCAN_MAX) {
        const entry = (it.next(io) catch break) orelse break;
        scanned += 1;
        if (std.mem.startsWith(u8, entry.name, ".")) continue;
        total += 1;
        const shown = if (entry.kind == .directory)
            try std.mem.concat(arena, u8, &.{ entry.name, "/" })
        else
            try arena.dupe(u8, entry.name);
        try names.append(arena, shown);
    }
    if (names.items.len == 0) return "";
    std.mem.sort([]const u8, names.items, {}, name_less_than);
    const take_n = @min(names.items.len, ENTRIES_SHOWN_MAX);
    const joined = try std.mem.join(arena, ", ", names.items[0..take_n]);
    if (total > ENTRIES_SHOWN_MAX) {
        return arena.print(
            "{s} (+{d} more; run query{{from=\"files\", path=\"{s}\", depth=1}})",
            .{ joined, total - ENTRIES_SHOWN_MAX, folder },
        );
    }
    return joined;
}

fn name_less_than(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// Formats the `[ymir enforcement]` appendix for `.warn` and `.lock` verdicts.
pub fn enforcement_note(
    arena: Allocator,
    io: Io,
    root: []const u8,
    verdict: Verdict,
) Allocator.Error![]const u8 {
    const info = switch (verdict) {
        .none => return "",
        .warn => |v| v,
        .lock => |v| v,
    };
    const is_lock = verdict == .lock;
    const folder = if (info.folder.len > 0) info.folder else ".";
    const entries = try list_folder_entries(arena, io, root, folder);
    const listing = if (entries.len > 0)
        try arena.print("\nReal entries in {s}: {s}", .{ folder, entries })
    else
        "";
    const lock_line = if (is_lock)
        "\nEnforcement armed: further nonexistent path guesses will be blocked upfront " ++
            "until you use an existing path or run query{from=\"files\", ...}."
    else
        "\nOne more missing-path guess before discovery will arm an upfront block.";
    return arena.print(
        "\n[ymir enforcement] Repeated missing-path guess ({d} in a row; {d} under \"{s}\"). " ++
            "STOP guessing filenames -- leverage your context and use the real entries or " ++
            "search the folder directly.{s}\nRequired next step: grep{{pattern=\"...\", " ++
            "path=\"{s}\"}} or query{{from=\"files\", path=\"{s}\", depth=1}}.{s}",
        .{ info.misses, info.dir_misses, folder, listing, folder, folder, lock_line },
    );
}

/// Formats the upfront refusal when `Guard.check_locked` blocks a speculative missing-path guess.
pub fn blocked_text(
    arena: Allocator,
    io: Io,
    root: []const u8,
    blocked: Blocked,
) Allocator.Error![]const u8 {
    const folder = if (blocked.info.folder.len > 0) blocked.info.folder else ".";
    const entries = try list_folder_entries(arena, io, root, folder);
    const listing = if (entries.len > 0)
        try arena.print("\nReal entries in {s}: {s}", .{ folder, entries })
    else
        "";
    return arena.print(
        "[ymir enforcement: path guessing blocked]\n" ++
            "Refused before running: \"{s}\" does not exist, and this session already missed " ++
            "{d} path guesses in a row without listing.{s}\n" ++
            "Do NOT guess another filename. Run query{{from=\"files\", path=\"{s}\", depth=1}}, " ++
            "pass the existing folder path=\"{s}\" to grep{{}}, or use a confirmed path above.",
        .{ blocked.missing_path, blocked.info.misses, listing, folder, folder },
    );
}

const testing = std.testing;

test "path_miss_guard: single miss is silent, 2nd warns, 3rd locks and blocks missing guesses" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "src/lua");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/lua/lib_string.zig", .data = "// ok\n" });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    var guard: Guard = .{};
    const miss_err =
        "search path \"src/lua/str_lib.zig\": Not_Exist; verify the path before searching\n" ++
        "Nearest folder that exists: src/lua. Close names there: lib_string.zig.";

    // 1st miss: silent (.none) so single-call hints/goldens stay untouched.
    try testing.expectEqual(Verdict.none, guard.record(true, miss_err));
    try testing.expect(!guard.locked);

    // 2nd miss: warns with real folder listing.
    const v2 = guard.record(true, miss_err);
    try testing.expect(v2 == .warn);
    const note2 = try enforcement_note(arena, io, root, v2);
    try testing.expect(std.mem.find(u8, note2, "[ymir enforcement]") != null);
    try testing.expect(std.mem.find(u8, note2, "lib_string.zig") != null);

    // 3rd miss: locks.
    const v3 = guard.record(true, miss_err);
    try testing.expect(v3 == .lock);
    try testing.expect(guard.locked);

    // Locked guard blocks another nonexistent path guess upfront.
    const blk = guard.check_locked(io, root, "grep{pattern='x', path='src/lua/fake.zig'}");
    try testing.expect(blk != null);
    const blk_msg = try blocked_text(arena, io, root, blk.?);
    try testing.expect(std.mem.find(u8, blk_msg, "path guessing blocked") != null);
    try testing.expect(std.mem.find(u8, blk_msg, "lib_string.zig") != null);

    // Locked guard STILL allows existing files, existing folders, and discovery queries.
    try testing.expect(
        guard.check_locked(io, root, "read{path='src/lua/lib_string.zig'}") == null,
    );
    try testing.expect(
        guard.check_locked(io, root, "grep{pattern='x', path='src/lua'}") == null,
    );
    try testing.expect(
        guard.check_locked(io, root, "query{from='files', path='src/lua', depth=1}") == null,
    );

    // A successful run clears streak and lock.
    try testing.expectEqual(Verdict.none, guard.record(false, "ok"));
    try testing.expect(!guard.locked);
    try testing.expectEqual(@as(u8, 0), guard.consecutive_misses);
}

test "path_miss_guard: extracts dot folder and non-path failures reset streak" {
    try testing.expectEqualStrings(
        ".",
        extract_missing_folder(
            "cannot read x.zig: Not_Exist\nNearest folder that exists: .. It has: a.zig.",
        ).?,
    );
    try testing.expectEqualStrings(
        "server/src",
        extract_missing_folder(
            "Error: path not found: server/src/tools\n" ++
                "Nearest folder that exists: server/src (49 entries)",
        ).?,
    );
    var guard: Guard = .{};
    _ = guard.record(true, "Error: file not found: a.zig\nNearest folder that exists: .");
    try testing.expectEqual(@as(u8, 1), guard.consecutive_misses);
    _ = guard.record(true, "[script error] syntax error");
    try testing.expectEqual(@as(u8, 0), guard.consecutive_misses);
}
