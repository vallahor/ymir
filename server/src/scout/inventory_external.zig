//! A shallow metadata page. External source bodies never enter this scan.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Tree = @import("tree.zig").Tree;
const Entry = @import("tree.zig").Entry;
const Options = @import("inventory_controls.zig").Options;
const pages = @import("inventory_page.zig");
const Rules = @import("inventory_rules.zig");
const confine = @import("../search/confine.zig");
const EXTERNAL_BYTES = 2048;
pub const Outcome = union(enum) { page: pages.Page, failure: []const u8 };

pub fn page(
    arena: Allocator,
    tree: Tree,
    root: []const u8,
    entered: []const u8,
    opts: Options,
    entries_max: u32,
    budget: u32,
) Allocator.Error!Outcome {
    const kind = tree.kind(root) orelse return .{ .failure = try arena.print(
        "scout needs an existing non-symlink file or " ++
            "directory: {s}",
        .{entered},
    ) };
    var rows: std.ArrayList(pages.Item) = .empty;
    var rules: Rules = .{ .source_left = Rules.FILE_MAX };
    var cut = false;
    switch (kind) {
        .file => try rows.append(
            arena,
            .{
                .path = std.fs.path.basename(root),
                .kind = .file,
                .bytes = size(
                    tree,
                    root,
                ) orelse 0,
            },
        ),
        .directory => {
            const listed = try tree.list(arena, root, entries_max);
            if (listed.failure) |err| {
                const label = switch (err) {
                    error.AccessDenied, error.PermissionDenied => "Permission_Denied",
                    error.Missing, error.FileNotFound => "Not_Exist",
                    error.NotDir => "ENOTDIR",
                    error.SymLinkLoop => "ELOOP",
                    error.ProcessFdQuotaExceeded => "EMFILE",
                    error.SystemFdQuotaExceeded => "ENFILE",
                    else => @errorName(err),
                };
                return .{ .failure = try arena.print("cannot inventory: {s}", .{label}) };
            }
            cut = listed.cut;
            const levels = try rules.enter(arena, tree, root, try rules.above(arena, tree, root));
            const sorted = try arena.dupe(Entry, listed.entries);
            std.mem.sort(Entry, sorted, {}, less);
            for (sorted) |e| {
                if (e.name.len == 0 or e.name[0] == '.') continue;
                const path = try Rules.join(arena, root, e.name);
                if ((try tree.denied(arena, path)).len != 0) {
                    rules.partial = true;
                    continue;
                }
                if (rules.ignores(levels, path, e.kind == .directory)) continue;
                try rows.append(
                    arena,
                    .{
                        .path = e.name,
                        .kind = if (e.kind == .directory) .directory else .file,
                        .bytes = size(
                            tree,
                            path,
                        ) orelse continue,
                    },
                );
            }
        },
    }
    if (cut and opts.offset > 0) return .{
        .failure = "inventory entry cap reached; incomplete scan " ++
            "cannot resume by offset; narrow the scope",
    };
    var p: pages.Page = .{
        .path = entered,
        .mode = .tree,
        .stage = .inventory,
        .offset = opts.offset,
        .limit = opts.limit,
        .scan_partial = cut or rules.partial,
        .coverage = if (cut) "explicit external inventory: entry cap reached; " ++
            "omitted entries " ++
            "unknown; this incomplete scan cannot be resumed by offset; narrow the scope; " ++
            "no source contents or LSP" else "explicit external scope: shallow metadata only; " ++
            "hidden entries and symlinks omitted; no file contents or LSP",
    };
    const start = @min(opts.offset, rows.items.len);
    const end = @min(rows.items.len, start + opts.limit);
    for (start..end) |index| {
        p.items = rows.items[start .. index + 1];
        var sink: std.Io.Writer.Discarding = .init(&.{});
        std.json.Stringify.value(p, pages.ENCODE, &sink.writer) catch return error.OutOfMemory;
        if (sink.count + sink.writer.end > budget) {
            p.items = rows.items[start..index];
            break;
        }
    }
    p.more = !cut and start + p.items.len < rows.items.len;
    if (p.more) p.next = .{
        .path = entered,
        .mode = if (opts.mode_set) @tagName(opts.mode) else "",
        .depth = 1,
        .offset = @intCast(start + p.items.len),
        .limit = opts.limit,
    };
    try pages.render(arena, &p);
    return .{ .page = p };
}

pub const BYTES_MAX = EXTERNAL_BYTES;
fn less(_: void, a: Entry, b: Entry) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

pub fn size(tree: Tree, path: []const u8) ?u64 {
    const disk = tree.disk_copy() orelse return null;
    const loc = disk.locate(path) orelse return null;
    const entry = confine.open_entry(disk.io, loc.dir, loc.path) catch return null;
    return switch (entry) {
        .file => |f| blk: {
            defer f.close(disk.io);
            break :blk (f.stat(disk.io) catch return null).size;
        },
        .folder => |d| blk: {
            defer d.close(disk.io);
            break :blk (d.stat(disk.io) catch return null).size;
        },
    };
}
