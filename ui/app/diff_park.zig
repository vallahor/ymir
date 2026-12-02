//! The last Git answer of each project, kept while another project is on screen. Back there,
//! the first answer is compared with the kept one: the same answer shows; another answer is
//! dropped, the kept view shows and the toolbar says Changed until Refresh asks again.
//! reference: src/gui/app_panel_keep.odin:180-247 (git_park, git_unpark, git_held).
const DiffPark = @This();

const std = @import("std");
const ymir_client = @import("ymir_client");

const Allocator = std.mem.Allocator;
const FileInput = ymir_client.diff.FileInput;
const assert = std.debug.assert;

/// Projects kept at most; the least recently shown goes first (app_panel_keep.odin:103).
pub const PROJECTS_MAX = 6;
pub const ROOT_BYTES_MAX = 256;
/// A larger answer is not kept: its project shows the next answer as it comes.
pub const ANSWER_BYTES_MAX = 16 << 20;

/// The Git source of an answer (app_panel_keep.odin:87-91: Unc, Br).
pub const Stream = enum(u1) { changes, uncommitted };

const Kept = struct {
    arena: std.heap.ArenaAllocator,
    files: []const FileInput,
    digest: u64,
};

const Project = struct {
    root_bytes: [ROOT_BYTES_MAX]u8 = undefined,
    root_len: u16 = 0,
    stamp: u64 = 0,
    kept: [2]?Kept = .{ null, null },

    fn root(project: *const Project) []const u8 {
        return project.root_bytes[0..project.root_len];
    }

    fn drop(project: *Project, stream: Stream) void {
        if (project.kept[@backingInt(stream)]) |*kept| kept.arena.deinit();
        project.kept[@backingInt(stream)] = null;
    }
};

projects: [PROJECTS_MAX]Project = undefined,
len: u8 = 0,
clock: u64 = 0,
/// The project whose answer shows now; another root's next answer is the held one.
shown_bytes: [ROOT_BYTES_MAX]u8 = undefined,
shown_len: u16 = 0,

pub const empty: DiffPark = .{};

pub fn deinit(park: *DiffPark) void {
    for (park.projects[0..park.len]) |*project| {
        project.drop(.changes);
        project.drop(.uncommitted);
    }
    park.* = undefined;
}

/// What the panel shows for Git's answer `files` of project `root`.
pub const Shown = struct {
    files: []const FileInput,
    /// The kept view shows and Git now says otherwise.
    stale: bool,
};

/// Takes Git's answer for `root`. The first answer after another project showed is held:
/// when it differs from the kept one, the kept one shows, marked stale. Later answers go in.
pub fn answer(
    park: *DiffPark,
    gpa: Allocator,
    root: []const u8,
    stream: Stream,
    files: []const FileInput,
) Allocator.Error!Shown {
    const held = !std.mem.eql(u8, root, park.shown_bytes[0..park.shown_len]);
    if (root.len > ROOT_BYTES_MAX) {
        park.shown_len = 0;
        return .{ .files = files, .stale = false };
    }
    @memcpy(park.shown_bytes[0..root.len], root);
    park.shown_len = @intCast(root.len);
    park.clock += 1;
    const project = park.project_of(root);
    project.stamp = park.clock;
    const digest = digest_of(files);
    if (project.kept[@backingInt(stream)]) |*kept| {
        if (kept.digest == digest) return .{ .files = files, .stale = false };
        if (held) return .{ .files = kept.files, .stale = true };
    }
    project.drop(stream);
    if (bytes_of(files) > ANSWER_BYTES_MAX) return .{ .files = files, .stale = false };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const copy = try copy_files(arena.allocator(), files);
    project.kept[@backingInt(stream)] = .{ .arena = arena, .files = copy, .digest = digest };
    return .{ .files = files, .stale = false };
}

/// The slot of `root`: its own, a free one, or the least recently shown project's.
fn project_of(park: *DiffPark, root: []const u8) *Project {
    assert(root.len <= ROOT_BYTES_MAX);
    for (park.projects[0..park.len]) |*project| {
        if (std.mem.eql(u8, project.root(), root)) return project;
    }
    var slot: *Project = undefined;
    if (park.len < PROJECTS_MAX) {
        slot = &park.projects[park.len];
        park.len += 1;
    } else {
        slot = &park.projects[0];
        for (park.projects[1..]) |*project| {
            if (project.stamp < slot.stamp) slot = project;
        }
        slot.drop(.changes);
        slot.drop(.uncommitted);
    }
    slot.* = .{};
    @memcpy(slot.root_bytes[0..root.len], root);
    slot.root_len = @intCast(root.len);
    return slot;
}

/// The digest of what a Git answer shows: the files, their counts and their patches.
fn digest_of(files: []const FileInput) u64 {
    var hasher: std.hash.Wyhash = .init(0);
    for (files) |file| {
        hasher.update(file.path);
        hasher.update(&.{0});
        hasher.update(file.old_path);
        hasher.update(&.{ 0, @backingInt(file.status), @intFromBool(file.is_test) });
        hasher.update(std.mem.asBytes(&file.add));
        hasher.update(std.mem.asBytes(&file.del));
        hasher.update(file.patch);
        hasher.update(&.{0});
    }
    return hasher.final();
}

fn bytes_of(files: []const FileInput) usize {
    var total: usize = 0;
    for (files) |file| {
        total += file.path.len + file.old_path.len + file.patch.len;
        total += file.spans.len * @sizeOf(ymir_client.timeline.CodeSpan);
    }
    return total;
}

fn copy_files(arena: Allocator, files: []const FileInput) Allocator.Error![]const FileInput {
    const out = try arena.alloc(FileInput, files.len);
    for (out, files) |*copy, file| {
        // Git answers carry one patch each; recorded parts never reach the park.
        assert(file.parts.len == 0);
        copy.* = .{
            .path = try arena.dupe(u8, file.path),
            .old_path = try arena.dupe(u8, file.old_path),
            .status = file.status,
            .is_test = file.is_test,
            .add = file.add,
            .del = file.del,
            .patch = try arena.dupe(u8, file.patch),
            .spans = try arena.dupe(ymir_client.timeline.CodeSpan, file.spans),
        };
    }
    return out;
}

const testing = std.testing;

fn one_change(path: []const u8, patch: []const u8) [1]FileInput {
    return .{.{ .path = path, .add = 1, .patch = patch }};
}

// reference: src/gui/app_panel_keep_test.odin:54-75 (test_git_park_and_stale: Git data is parked
// per project; back there it shows at once, and Git's next answer is compared, not swapped in)
test "diff park: back in a project the same answer shows; another one keeps the old view, stale" {
    var park: DiffPark = .empty;
    defer park.deinit();
    const gpa = testing.allocator;
    const a = one_change("a.txt", "+1");
    const b = one_change("b.txt", "+2");
    _ = try park.answer(gpa, "/p", .uncommitted, &a);
    _ = try park.answer(gpa, "/q", .uncommitted, &b);
    // The same answer: it shows, nothing to refresh.
    const same = try park.answer(gpa, "/p", .uncommitted, &a);
    try testing.expectEqualStrings("a.txt", same.files[0].path);
    try testing.expect(!same.stale);
    // Another answer: the old view stays, marked.
    const changed = try park.answer(gpa, "/q", .uncommitted, &a);
    try testing.expectEqualStrings("b.txt", changed.files[0].path);
    try testing.expect(changed.stale);
    // Held once: later answers go in.
    const later = try park.answer(gpa, "/q", .uncommitted, &a);
    try testing.expectEqualStrings("a.txt", later.files[0].path);
    try testing.expect(!later.stale);
    // Only what Git had answered is held: the other stream has nothing kept.
    _ = try park.answer(gpa, "/p", .uncommitted, &a);
    const first = try park.answer(gpa, "/q", .changes, &b);
    try testing.expect(!first.stale);
    var buffer: [8]u8 = undefined;
    for (0..PROJECTS_MAX + 2) |i| {
        const root = try std.mem.print(&buffer, "/x{c}", .{@as(u8, @intCast('a' + i))});
        _ = try park.answer(gpa, root, .uncommitted, &a);
    }
    try testing.expectEqual(PROJECTS_MAX, park.len);
}
