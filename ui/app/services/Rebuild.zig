//! Rebuild & reload (⌘⇧R, the session menu's row): `zig build` runs in ymir's source folder
//! off the UI thread, then the app restarts in place on the same project and session. This
//! file keeps the state and the notes; the window's loop runs the build
//! (ui/gui/rebuild_job.zig) and the restart. The command is `zig build` (the user's decision,
//! docs/lessons/decisions/rebuild-and-reload-runs-zig-build.md). The steps follow
//! src/gui/app_rebuild.odin:106 (dev_rebuild), :128 (dev_done) and :151 (dev_exec). The notes
//! show in the composer's notice line, the window's error banner.
const Rebuild = @This();
const std = @import("std");
const Composer = @import("../pages/chat/composer/composer.zig").Composer;

const assert = std.debug.assert;

/// How long a note that is only news stays (src/gui/app_rebuild.odin:20).
pub const NOTE_MS: u64 = 5000;
/// How long a failed build's note stays (src/gui/app_rebuild.odin:21).
pub const FAIL_MS: u64 = 60_000;
/// While a build runs, the loop looks at it this often.
pub const POLL_MS: u64 = 200;
pub const SOURCE_BYTES_MAX = 1024;
pub const NOTE_BYTES_MAX = 512;
/// The file that marks ymir's sources: the build runs `zig build` there.
pub const BUILD_FILE = "build.zig";
/// The command, in the source folder.
pub const BUILD_ARGV = [_][]const u8{ "zig", "build" };

// The texts: src/i18n/i18n.odin:2216-2222. build.sh and sh are build.zig and zig here: the
// command is `zig build`.
pub const TEXT_NO_SOURCE = "Rebuild & reload needs ymir's sources (no build.zig in {s}; " ++
    "YMIR_SRC sets the folder)";
pub const TEXT_BUILDING = "Building…";
pub const TEXT_FAILED = "Build failed";
pub const TEXT_BUSY = "busy — stop the run or wait";
pub const TEXT_NO_START = "Cannot start the build (zig)";
pub const TEXT_EXEC_FAILED = "Reload failed: {s}";

pub const Step = enum(u8) {
    idle,
    /// ⌘⇧R: the loop starts the build.
    build_asked,
    building,
    /// The build ended well: the loop restarts the app.
    reload_asked,
};

source_bytes: [SOURCE_BYTES_MAX]u8 = undefined,
source_len: u16 = 0,
/// The source folder holds build.zig: the command works.
source_ok: bool = false,
step: Step = .idle,
/// The last note, to clear it when it expires and still shows.
note_bytes: [NOTE_BYTES_MAX]u8 = undefined,
note_len: u16 = 0,
/// When the note goes away; 0: it stays.
until_ms: u64 = 0,
/// The last failed build's output is in <state>/build.log.
log_written: bool = false,
/// A click on the note asked the loop to open the log.
open_log_asked: bool = false,

pub fn source(rebuild: *const Rebuild) []const u8 {
    return rebuild.source_bytes[0..rebuild.source_len];
}

/// The source folder (YMIR_SRC, else the checkout this binary was built from) and whether it
/// holds build.zig. A path longer than the buffer is no source.
pub fn set_source(rebuild: *Rebuild, path: []const u8, has_build_file: bool) void {
    const len = @min(path.len, SOURCE_BYTES_MAX);
    @memcpy(rebuild.source_bytes[0..len], path[0..len]);
    rebuild.source_len = @intCast(len);
    rebuild.source_ok = has_build_file and len == path.len;
}

/// Why the command cannot run; "" when it can (src/gui/app_rebuild.odin:67, dev_blocked).
pub fn blocked(rebuild: *const Rebuild, buffer: *[NOTE_BYTES_MAX]u8) []const u8 {
    if (rebuild.source_ok) return "";
    return std.mem.print(buffer, TEXT_NO_SOURCE, .{rebuild.source()}) catch
        buffer[0..NOTE_BYTES_MAX];
}

/// ⌘⇧R and the menu row (src/gui/app_rebuild.odin:106, dev_rebuild).
pub fn start(rebuild: *Rebuild, composer: *Composer, now_ms: u64) void {
    var buffer: [NOTE_BYTES_MAX]u8 = undefined;
    const why = rebuild.blocked(&buffer);
    if (why.len > 0) {
        rebuild.note(composer, .info, why, now_ms, NOTE_MS);
        return;
    }
    switch (rebuild.step) {
        .build_asked, .building => {},
        .idle, .reload_asked => rebuild.step = .build_asked,
    }
    rebuild.note(composer, .info, TEXT_BUILDING, now_ms, 0);
}

/// ⌘R: the restart in place without a build (src/gui/app_rebuild.odin:85, dev_reload).
/// `busy`: a session runs something, and the restart would kill it (:151, dev_exec).
pub fn reload(rebuild: *Rebuild, composer: *Composer, busy: bool, now_ms: u64) void {
    var buffer: [NOTE_BYTES_MAX]u8 = undefined;
    const why = rebuild.blocked(&buffer);
    if (why.len > 0) {
        rebuild.note(composer, .info, why, now_ms, NOTE_MS);
        return;
    }
    switch (rebuild.step) {
        // A good build reloads when it ends.
        .build_asked, .building => rebuild.note(composer, .info, TEXT_BUILDING, now_ms, 0),
        .idle, .reload_asked => if (busy) {
            rebuild.note(composer, .info, TEXT_BUSY, now_ms, NOTE_MS);
        } else {
            rebuild.step = .reload_asked;
        },
    }
}

/// The loop takes the build to start.
pub fn take_build(rebuild: *Rebuild) bool {
    if (rebuild.step != .build_asked) return false;
    rebuild.step = .building;
    return true;
}

/// The build did not start (src/gui/app_rebuild.odin:117).
pub fn start_failed(rebuild: *Rebuild, composer: *Composer, now_ms: u64) void {
    assert(rebuild.step == .building);
    rebuild.step = .idle;
    rebuild.note(composer, .failure, TEXT_NO_START, now_ms, 0);
}

/// The build ended (src/gui/app_rebuild.odin:128, dev_done). `output`: stdout and stderr.
/// `busy`: a session runs something, and the restart waits for it.
pub fn done(
    rebuild: *Rebuild,
    composer: *Composer,
    success: bool,
    output: []const u8,
    busy: bool,
    now_ms: u64,
) void {
    if (rebuild.step != .building) return;
    rebuild.step = .idle;
    if (!success) {
        const line = first_error(output);
        rebuild.note(composer, .failure, if (line.len > 0) line else TEXT_FAILED, now_ms, FAIL_MS);
        return;
    }
    // src/gui/app_rebuild.odin:151 (dev_exec): refused while the session runs something.
    if (busy) {
        rebuild.note(composer, .info, TEXT_BUSY, now_ms, NOTE_MS);
        return;
    }
    rebuild.log_written = false;
    rebuild.step = .reload_asked;
}

/// The loop takes the restart.
pub fn take_reload(rebuild: *Rebuild) bool {
    if (rebuild.step != .reload_asked) return false;
    rebuild.step = .idle;
    return true;
}

/// The restart failed and returned (src/gui/app_rebuild.odin:180).
pub fn reload_failed(rebuild: *Rebuild, composer: *Composer, why: []const u8, now_ms: u64) void {
    var buffer: [NOTE_BYTES_MAX]u8 = undefined;
    const text = std.mem.print(&buffer, TEXT_EXEC_FAILED, .{why}) catch buffer[0..];
    rebuild.note(composer, .failure, text, now_ms, 0);
}

/// The loop wrote the failed build's output to <state>/build.log, or could not
/// (src/gui/app_rebuild.odin:132): only a written log is linked.
pub fn set_log(rebuild: *Rebuild, written: bool) void {
    rebuild.log_written = written;
}

/// A click on the note opens the log: it is a failure note that is still shown, and the log
/// was written (src/gui/app_statusrow.odin:145).
pub fn log_link(rebuild: *const Rebuild, composer: *const Composer) bool {
    if (!rebuild.log_written) return false;
    if (composer.notice_level != .failure) return false;
    return std.mem.eql(u8, composer.notice(), rebuild.note_bytes[0..rebuild.note_len]);
}

/// A click on the error note (src/gui/app_rebuild.odin:178, dev_open_log).
pub fn open_log(rebuild: *Rebuild) void {
    assert(rebuild.log_written);
    rebuild.open_log_asked = true;
}

/// The loop takes the open of <state>/build.log.
pub fn take_open_log(rebuild: *Rebuild) bool {
    defer rebuild.open_log_asked = false;
    return rebuild.open_log_asked;
}

/// Drops an expired note (src/gui/app_rebuild.odin:194, dev_note_tick). Returns when the
/// frame loop must wake: the note's end, or the next look at a running build.
pub fn tick(rebuild: *Rebuild, composer: *Composer, now_ms: u64) ?u64 {
    var wake: ?u64 = if (rebuild.step == .idle) null else now_ms + POLL_MS;
    if (rebuild.until_ms == 0) return wake;
    if (now_ms < rebuild.until_ms) {
        wake = if (wake) |at| @min(at, rebuild.until_ms) else rebuild.until_ms;
        return wake;
    }
    rebuild.until_ms = 0;
    const shown = rebuild.note_bytes[0..rebuild.note_len];
    if (std.mem.eql(u8, composer.notice(), shown)) composer.clear_notice();
    return wake;
}

fn note(
    rebuild: *Rebuild,
    composer: *Composer,
    level: @FieldType(Composer, "notice_level"),
    text: []const u8,
    now_ms: u64,
    ms: u64,
) void {
    composer.set_notice(level, "{s}", .{text});
    const shown = composer.notice();
    const len = @min(shown.len, NOTE_BYTES_MAX);
    @memcpy(rebuild.note_bytes[0..len], shown[0..len]);
    rebuild.note_len = @intCast(len);
    rebuild.until_ms = if (ms > 0) now_ms + ms else 0;
}

/// The first compiler error of the build's output with the path cut to its file name: an
/// Odin `file(line:col) Error: msg` (src/rebuild/rebuild.odin:27) or a Zig
/// `file:line:col: error: msg`. No such line: the linker's `ld:` line (not a warning), else the
/// first line that mentions an error, else the last line with text. A slice of output.
pub fn first_error(output: []const u8) []const u8 {
    var any_error: []const u8 = "";
    var ld: []const u8 = "";
    var last: []const u8 = "";
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        last = line;
        if (std.mem.find(u8, line, "Error:")) |at| {
            if (at > 0) {
                // The last "(" before Error: a path may hold one.
                if (std.mem.findScalarLast(u8, line[0..at], '(')) |paren| {
                    return strip_folder(line, paren);
                }
            }
        }
        if (std.mem.find(u8, line, ": error: ")) |at| {
            if (zig_location(line[0..at])) return strip_folder(line, at);
        }
        const warning = std.mem.startsWith(u8, line, "ld: warning");
        if (ld.len == 0 and std.mem.startsWith(u8, line, "ld:") and !warning) ld = line;
        if (any_error.len == 0 and std.mem.find(u8, line, "rror") != null) any_error = line;
    }
    if (ld.len > 0) return ld;
    return if (any_error.len > 0) any_error else last;
}

/// `file:line:col`: a Zig location ("clang: error:" has none).
fn zig_location(text: []const u8) bool {
    var rest = text;
    for (0..2) |_| {
        const colon = std.mem.findScalarLast(u8, rest, ':') orelse return false;
        const digits = rest[colon + 1 ..];
        if (digits.len == 0) return false;
        for (digits) |byte| {
            if (!std.ascii.isDigit(byte)) return false;
        }
        rest = rest[0..colon];
    }
    return rest.len > 0;
}

fn strip_folder(line: []const u8, end: usize) []const u8 {
    const slash = std.mem.findScalarLast(u8, line[0..end], '/') orelse return line;
    return line[slash + 1 ..];
}

const testing = std.testing;

// reference: src/rebuild/rebuild_test.odin:16 (test_first_error)
test "rebuild: first_error takes the compiler's location line, else ld:, else an error line" {
    const out = "Warning: x\n/Users/me/ymir/src/app_x.odin(12:5) Error: Undeclared name: foo\n" ++
        "\tfoo()\n\t^\n/a/b.odin(1:1) Error: second\n";
    const want = "app_x.odin(12:5) Error: Undeclared name: foo";
    try testing.expectEqualStrings(want, first_error(out));
    try testing.expectEqualStrings(
        "b.odin(3:4) Syntax Error: Expected ';'",
        first_error("/a/b.odin(3:4) Syntax Error: Expected ';'\r\n"),
    );
    try testing.expectEqualStrings(
        "ld: symbol(s) not found: error",
        first_error("ld: warning\nld: symbol(s) not found: error\nmore\n"),
    );
    try testing.expectEqualStrings(
        "sh: odin: command not found",
        first_error("sh: odin: command not found\n"),
    );
    try testing.expectEqualStrings("", first_error("\n \n"));
    try testing.expectEqualStrings("", first_error(""));
    try testing.expectEqualStrings(
        "a.odin(1:2) Error: bad",
        first_error("/x/proj (copy)/src/a.odin(1:2) Error: bad\n"),
    );
    const ld = "ld: warning: x\nUndefined symbols:\nld: symbol(s) not found for architecture " ++
        "arm64\nclang: error: linker command failed with exit code 1\n";
    try testing.expectEqualStrings(
        "ld: symbol(s) not found for architecture arm64",
        first_error(ld),
    );
    try testing.expectEqualStrings("Error: bad (x)", first_error("Error: bad (x)"));
}

/// The output of `zig build` (Zig 0.17.1) on a project whose src/main.zig calls an undeclared
/// `foo`, recorded in this lane's scratch folder.
pub const ZIG_BUILD_FAILURE =
    \\install
    \\+- install x
    \\   +- compile exe x debug native 1 errors
    \\src/main.zig:2:5: error: use of undeclared identifier 'foo'
    \\    foo();
    \\    ^~~
    \\error: 1 compilation errors
    \\
    \\Build Summary: 0/3 steps succeeded (1 failed)
    \\install transitive failure
    \\
;

// no reference test: git grep -n "error: " a0301b53d -- src/rebuild (the reference parses Odin
// output only); the fixture is the recorded zig build output above.
test "rebuild: first_error takes a zig build error line with the path cut" {
    try testing.expectEqualStrings(
        "main.zig:2:5: error: use of undeclared identifier 'foo'",
        first_error(ZIG_BUILD_FAILURE),
    );
}
