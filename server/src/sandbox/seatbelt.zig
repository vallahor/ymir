//! The macOS backend: `sandbox-exec -p <SBPL>`. The profile allows by default, then denies
//! every write but to the listed trees, hides the hidden paths, denies the moves of guarded
//! folders, and sets the network. Seatbelt matches the real path, so every path in the
//! profile is a real path.
//!
//! Seatbelt filters `network-outbound` by port only: a host must be `*` or `localhost`
//! (`(remote ip "example.com:443")` does not load). So the host allowlist is the proxy's job;
//! the profile lets the process reach only the proxy's two ports.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const profile_module = @import("profile.zig");
const Profile = profile_module;

pub const SANDBOX_EXEC = "/usr/bin/sandbox-exec";
/// The text Seatbelt gives a refused operation.
pub const REFUSED = "Operation not permitted";
/// The macOS name service: denied in allowlist mode, so a program cannot leak data through
/// name lookups. The proxy resolves names.
const DNS_SERVICE = "com.apple.mDNSResponder";
const DNS_SOCKET = "/private/var/run/mDNSResponder";
/// Seatbelt refuses to exec a setuid program from inside a sandbox, and no profile rule allows
/// it. `/bin/ps` is one, and scripts need it (process groups, start times). Inside the sandbox a
/// command finds an ad hoc signed copy first on PATH: without the setuid bit it sees the user's
/// own processes. The copy is made once, in this folder of the user's home.
pub const PS_FOLDER = [_][]const u8{ "Library", "Caches", "ymir", "sandbox-bin" };
/// The shell line that puts its `$0` first on PATH, then runs the command.
const PATH_FIRST = "PATH=\"$0:$PATH\" exec \"$@\"";

/// Writes the SBPL text of a profile.
pub fn write_profile(w: *Writer, profile: *const Profile) Writer.Error!void {
    try w.writeAll("(version 1)\n(allow default)\n");
    // Open writes: no blanket write deny; the rules and denials below still take paths back.
    if (!profile.writes_open) {
        try w.writeAll("(deny file-write*)\n(allow file-write* (subpath \"/dev\")");
        for (profile.write_roots) |root| try write_filter(w, "subpath", root);
        for (profile.own) |tree| {
            try write_filter(w, "subpath", tree);
            try write_siblings(w, tree);
        }
        try w.writeAll(")\n");
    }
    if (profile.read_roots) |roots| try write_reads(w, profile, roots);
    for (profile.write_rules) |rule| {
        try w.print("({s} file-write*", .{if (rule.write) "allow" else "deny"});
        try write_filter(w, "subpath", rule.path);
        try w.writeAll(")\n");
    }
    for (profile.deny) |deny| {
        try w.print("(deny {s}", .{if (deny.read) "file-read* file-write*" else "file-write*"});
        try write_filter(w, "subpath", deny.path);
        try w.writeAll(")\n");
    }
    if (profile.hide.len > 0) {
        try w.writeAll("(deny file-read* file-write*");
        for (profile.hide) |hide|
            try write_filter(w, if (hide.tree) "subpath" else "literal", hide.path);
        try w.writeAll(")\n");
    }
    try write_hidden_sockets(w, profile);
    try write_sibling_guards(w, profile);
    try write_reveal_siblings(w, profile);
    // After the hides: a later rule wins, so a revealed path inside a hidden tree opens again.
    for (profile.reveal) |item| {
        try w.print("(allow {s}", .{if (item.write) "file-read* file-write*" else "file-read*"});
        try write_filter(w, "subpath", item.path);
        try w.writeAll(")\n");
        // A writable reveal holds the process's own sockets (its temp folder).
        if (item.write) {
            try w.writeAll("(allow network-outbound");
            try write_filter(w, "subpath", item.path);
            try w.writeAll(")\n");
        }
        try write_ancestors(w, item.path);
    }
    if (profile.guarded.len > 0) {
        // `file-write-unlink` covers a rename and an rmdir of the folder itself, in any spelling.
        try w.writeAll("(deny file-write-unlink");
        for (profile.guarded) |folder| try write_filter(w, "literal", folder);
        try w.writeAll(")\n");
    }
    if (profile.protected_entries.len > 0) {
        try w.writeAll("(deny file-write-unlink file-write-create");
        for (profile.protected_entries) |entry| try write_filter(w, "literal", entry);
        try w.writeAll(")\n");
    }
    for (profile.sockets_deny) |socket| {
        try w.writeAll("(deny network-outbound");
        try write_filter(w, "literal", socket);
        try w.writeAll(")\n");
    }
    for (profile.socket_prefixes_deny) |prefix| {
        assert(std.mem.findAny(u8, prefix, "\"\n") == null);
        try w.writeAll("(deny network-outbound (regex #\"^");
        try write_regex_text(w, prefix);
        try w.writeAll("\"))\n");
    }
    switch (profile.net.effective()) {
        .on => {},
        .off => try w.writeAll("(deny network-outbound (remote ip \"*:*\"))\n"),
        .localhost => try w.writeAll("(deny network-outbound (remote ip \"*:*\"))\n" ++
            "(allow network-outbound (remote ip \"localhost:*\"))\n"),
        .allowlist => {
            // A `network-outbound` deny written after the allow takes the allow back, also when
            // its filter names a socket path; so every deny comes first (checked with curl).
            try w.writeAll("(deny network-outbound (remote ip \"*:*\"))\n");
            try w.writeAll("(deny mach-lookup (global-name \"" ++ DNS_SERVICE ++ "\"))\n");
            try w.writeAll("(deny network-outbound (literal \"" ++ DNS_SOCKET ++ "\"))\n");
            try w.print("(allow network-outbound (remote ip \"localhost:{d}\") (remote ip " ++
                "\"localhost:{d}\"))\n", .{
                profile.net.http_port, profile.net.socks_port,
            });
        },
    }
    // Last: an IP deny of the network mode above does not take the own socket back.
    for (profile.sockets_allow) |socket| {
        try w.writeAll("(allow network-outbound");
        try write_filter(w, "literal", socket);
        try w.writeAll(")\n");
    }
}

/// Reads only in `roots`, the write roots and the own trees, with the metadata of the folders
/// above them. The hides written after this take paths back.
fn write_reads(
    w: *Writer,
    profile: *const Profile,
    roots: []const []const u8,
) Writer.Error!void {
    // The root folder itself: dyld reads it at every start (its names only, not the trees).
    try w.writeAll("(deny file-read*)\n(allow file-read* (literal \"/\")");
    for (roots) |root| try write_filter(w, "subpath", root);
    for (profile.write_roots) |root| try write_filter(w, "subpath", root);
    for (profile.own) |tree| {
        try write_filter(w, "subpath", tree);
        try write_siblings(w, tree);
    }
    try w.writeAll(")\n");
    for (roots) |root| try write_ancestors(w, root);
    for (profile.write_roots) |root| try write_ancestors(w, root);
    for (profile.own) |tree| try write_ancestors(w, tree);
}

/// Seatbelt checks a Unix socket connect as `network-outbound`, not as a file read or write,
/// so a hidden tree (or a read denial) also gets a connect denial. bwrap needs none: a hidden
/// folder is an empty tmpfs there.
fn write_hidden_sockets(w: *Writer, profile: *const Profile) Writer.Error!void {
    var count: usize = profile.hide.len;
    for (profile.deny) |deny| {
        if (deny.read) count += 1;
    }
    if (count == 0) return;
    try w.writeAll("(deny network-outbound");
    for (profile.deny) |deny| {
        if (deny.read) try write_filter(w, "subpath", deny.path);
    }
    for (profile.hide) |hide|
        try write_filter(w, if (hide.tree) "subpath" else "literal", hide.path);
    try w.writeAll(")\n");
}

fn write_filter(w: *Writer, kind: []const u8, path: []const u8) Writer.Error!void {
    try w.print(" ({s} ", .{kind});
    try write_quoted(w, path);
    try w.writeByte(')');
}

/// An SBPL string: backslashes and quotes escaped.
pub fn write_quoted(w: *Writer, text: []const u8) Writer.Error!void {
    try w.writeByte('"');
    for (text) |c| {
        if (c == '\\' or c == '"') try w.writeByte('\\');
        try w.writeByte(c);
    }
    try w.writeByte('"');
}

const SiblingMatch = union(enum) {
    none,
    exact,
    under: []const u8,
};

fn is_own_tree(own: []const []const u8, path: []const u8) bool {
    for (own) |tree| {
        if (std.mem.eql(u8, tree, path)) return true;
    }
    return false;
}

fn path_inside(path: []const u8, root: []const u8) bool {
    if (std.mem.eql(u8, root, "/")) return path.len > 0 and path[0] == '/';
    if (!std.mem.startsWith(u8, path, root)) return false;
    return path.len == root.len or path[root.len] == '/';
}

fn sibling_match(path: []const u8, tree: []const u8) SiblingMatch {
    if (path.len <= tree.len or !std.mem.startsWith(u8, path, tree)) return .none;
    if (path[tree.len] != '.') return .none;
    const rest = path[tree.len + 1 ..];
    if (std.mem.findScalar(u8, rest, '/')) |slash| {
        return .{ .under = path[0 .. tree.len + 1 + slash] };
    }
    return .exact;
}

fn parent_hidden_or_denied(profile: *const Profile, path: []const u8) bool {
    const parent = std.fs.path.dirname(path) orelse return false;
    for (profile.hide) |hide| {
        if (hide.tree and path_inside(parent, hide.path)) return true;
    }
    for (profile.deny) |deny| {
        if (path_inside(parent, deny.path)) return true;
    }
    for (profile.write_rules) |rule| {
        if (!rule.write and path_inside(parent, rule.path)) return true;
    }
    return false;
}

fn needs_reveal_siblings(profile: *const Profile, item: Profile.Reveal) bool {
    if (!item.write) return false;
    if (!is_own_tree(profile.own, item.path)) return false;
    if (std.mem.findAny(u8, item.path, "\"\n") != null) return false;
    return parent_hidden_or_denied(profile, item.path);
}

fn match_reveal_sibling(profile: *const Profile, path: []const u8) SiblingMatch {
    var under: ?[]const u8 = null;
    for (profile.reveal) |item| {
        if (!needs_reveal_siblings(profile, item)) continue;
        switch (sibling_match(path, item.path)) {
            .none => {},
            .exact => return .exact,
            .under => |prefix| if (under == null) {
                under = prefix;
            },
        }
    }
    return if (under) |prefix| .{ .under = prefix } else .none;
}

/// Denies renames of any `<own>.<suffix>` folder that holds a hidden or denied child, so an own
/// tree's `name.*` sibling write rule cannot move a hidden child out from under its rule.
fn write_sibling_guards(w: *Writer, profile: *const Profile) Writer.Error!void {
    if (profile.own.len == 0) return;
    for (profile.deny) |deny| {
        for (profile.own) |tree| {
            switch (sibling_match(deny.path, tree)) {
                .under => |prefix| {
                    try w.writeAll("(deny file-write-unlink");
                    try write_filter(w, "literal", prefix);
                    try w.writeAll(")\n");
                    break;
                },
                .none, .exact => {},
            }
        }
    }
    for (profile.hide) |hide| {
        for (profile.own) |tree| {
            switch (sibling_match(hide.path, tree)) {
                .under => |prefix| {
                    try w.writeAll("(deny file-write-unlink");
                    try write_filter(w, "literal", prefix);
                    try w.writeAll(")\n");
                    break;
                },
                .none, .exact => {},
            }
        }
    }
}

/// Reopens `name.*` atomic-write regular-file siblings for writable reveals of own trees whose
/// parent folder is covered by a hide, deny or read-only rule, then re-denies any hidden or
/// denied path that matches or sits under a sibling so a hide or deny always wins.
fn write_reveal_siblings(w: *Writer, profile: *const Profile) Writer.Error!void {
    var any = false;
    for (profile.reveal) |item| {
        if (!needs_reveal_siblings(profile, item)) continue;
        if (!any) {
            try w.writeAll("(allow file-read* file-write*");
            any = true;
        }
        try write_regular_siblings(w, item.path);
    }
    if (!any) return;
    try w.writeAll(")\n");
    for (profile.deny) |deny| {
        switch (match_reveal_sibling(profile, deny.path)) {
            .none => {},
            .exact => {
                try w.print(
                    "(deny {s}",
                    .{if (deny.read) "file-read* file-write*" else "file-write*"},
                );
                try write_filter(w, "subpath", deny.path);
                try w.writeAll(")\n");
            },
            .under => |prefix| {
                try w.writeAll("(deny file-write*");
                try write_filter(w, "literal", prefix);
                try w.writeAll(")\n");
            },
        }
    }
    for (profile.hide) |hide| {
        switch (match_reveal_sibling(profile, hide.path)) {
            .none => {},
            .exact => {
                try w.writeAll("(deny file-read* file-write*");
                try write_filter(w, if (hide.tree) "subpath" else "literal", hide.path);
                try w.writeAll(")\n");
            },
            .under => |prefix| {
                try w.writeAll("(deny file-read* file-write*");
                try write_filter(w, "literal", prefix);
                try w.writeAll(")\n");
            },
        }
    }
}

/// The regex filter of a tree's `name.*` regular-file siblings: atomic temp writes beside an own
/// file without reopening sibling folders inside a hidden parent.
fn write_regular_siblings(w: *Writer, path: []const u8) Writer.Error!void {
    if (std.mem.findAny(u8, path, "\"\n") != null) return;
    try w.writeAll(" (require-all (vnode-type REGULAR-FILE)");
    try write_siblings(w, path);
    try w.writeByte(')');
}

/// The regex filter of a tree's `name.*` siblings (atomic writes beside an own file). A path
/// with a quote or a line end gets none.
fn write_siblings(w: *Writer, path: []const u8) Writer.Error!void {
    if (std.mem.findAny(u8, path, "\"\n") != null) return;
    try w.writeAll(" (regex #\"^");
    try write_regex_text(w, path);
    try w.writeAll("\\.[^/]*$\")");
}

/// `text` as literal regex text: the regex operators escaped.
fn write_regex_text(w: *Writer, text: []const u8) Writer.Error!void {
    for (text) |c| {
        if (std.mem.findScalar(u8, "\\.^$|?*+()[]{}", c) != null) try w.writeByte('\\');
        try w.writeByte(c);
    }
}

/// The metadata of each folder above `path`: a path lookup or `realpath` stats each one, and
/// a hidden tree takes that away. The names and contents of the folders stay hidden. A path
/// deeper than `Profile.ANCESTORS_MAX` is refused before (`Profile.check_depth`); here the walk
/// stops at the limit, so a folder above it stays closed.
fn write_ancestors(w: *Writer, path: []const u8) Writer.Error!void {
    var current = std.fs.path.dirname(path) orelse return;
    var count: u32 = 0;
    try w.writeAll("(allow file-read-metadata");
    while (count < Profile.ANCESTORS_MAX) {
        try write_filter(w, "literal", current);
        count += 1;
        current = std.fs.path.dirname(current) orelse break;
    }
    try w.writeAll(")\n");
}

/// The argv that runs `argv` under the profile. `ps_dir` (empty: none) goes first on PATH.
pub fn wrap(
    arena: std.mem.Allocator,
    profile: *const Profile,
    argv: []const []const u8,
    ps_dir: []const u8,
) error{OutOfMemory}![]const []const u8 {
    var text: Writer.Allocating = .init(arena);
    write_profile(&text.writer, profile) catch return error.OutOfMemory;
    const path_first = [_][]const u8{ "/bin/bash", "-c", PATH_FIRST, ps_dir };
    const extra: usize = if (ps_dir.len > 0) path_first.len else 0;
    const out = try arena.alloc([]const u8, argv.len + 3 + extra);
    out[0] = SANDBOX_EXEC;
    out[1] = "-p";
    out[2] = text.written();
    @memcpy(out[3..][0..extra], path_first[0..extra]);
    @memcpy(out[3 + extra ..], argv);
    return out;
}

const testing = std.testing;

fn profile_text(profile: *const Profile) ![]u8 {
    var text: Writer.Allocating = .init(testing.allocator);
    errdefer text.deinit();
    try write_profile(&text.writer, profile);
    return text.toOwnedSlice();
}

test "sandbox seatbelt: profile text, rule order, hidden paths, guard and network" {
    var profile: Profile = .{
        .write_roots = &.{"/w/proj"},
        .write_rules = &.{
            .{ .path = "/w/proj/.ymir/local", .write = false },
            .{ .path = "/w/proj/.ymir/local/worktrees", .write = true },
        },
        .hide = &.{
            .{ .path = "/w/secret", .tree = true },
            .{ .path = "/w/token", .tree = false },
        },
        .deny = &.{.{ .path = "/w/proj/locked", .read = false, .why = "r" }},
        .guarded = &.{"/w"},
        .net = .{ .mode = .on },
    };
    const text = try profile_text(&profile);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.startsWith(
        u8,
        text,
        "(version 1)\n(allow default)\n(deny file-write*)\n" ++
            "(allow file-write* (subpath \"/dev\") (subpath \"/w/proj\"))\n",
    ));
    const read_only = std.mem.find(
        u8,
        text,
        "(deny file-write* (subpath \"/w/proj/.ymir/local\"))",
    ).?;
    const again = std.mem.find(
        u8,
        text,
        "(allow file-write* (subpath \"/w/proj/.ymir/local/worktrees\"))",
    ).?;
    try testing.expect(again > read_only);
    try testing.expect(
        std.mem.find(u8, text, "(deny file-write* (subpath \"/w/proj/locked\"))") != null,
    );
    try testing.expect(std.mem.find(
        u8,
        text,
        "(deny file-read* file-write* (subpath \"/w/secret\") (literal \"/w/token\"))",
    ) != null);
    try testing.expect(std.mem.find(u8, text, "(deny file-write-unlink (literal \"/w\"))") != null);
    // A hidden path also refuses a socket connect; the network itself stays open.
    const sockets_line = "(deny network-outbound (subpath \"/w/secret\") (literal \"/w/token\"))\n";
    const sockets_at = std.mem.find(u8, text, sockets_line) orelse
        return error.TestUnexpectedResult;
    try testing.expectEqual(sockets_at + "(deny ".len, std.mem.find(u8, text, "network").?);
    try testing.expectEqual(sockets_at + "(deny ".len, std.mem.findLast(u8, text, "network").?);

    profile.net = .{ .mode = .off };
    const off = try profile_text(&profile);
    defer testing.allocator.free(off);
    try testing.expect(
        std.mem.find(u8, off, "(deny network-outbound (remote ip \"*:*\"))") != null,
    );
    try testing.expect(std.mem.find(u8, off, "localhost") == null);

    profile.net = .{ .mode = .localhost };
    const local = try profile_text(&profile);
    defer testing.allocator.free(local);
    try testing.expect(
        std.mem.find(u8, local, "(allow network-outbound (remote ip \"localhost:*\"))") != null,
    );

    // Allowlist: only the proxy's two ports, and no name service.
    profile.net = .{ .mode = .allowlist, .http_port = 4100, .socks_port = 4101, .token = "t" };
    const allow = try profile_text(&profile);
    defer testing.allocator.free(allow);
    try testing.expect(std.mem.find(
        u8,
        allow,
        "(allow network-outbound (remote ip \"localhost:4100\") (remote ip \"localhost:4101\"))",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        allow,
        "(deny mach-lookup (global-name \"com.apple.mDNSResponder\"))",
    ) != null);
    try testing.expect(std.mem.find(u8, allow, "localhost:*") == null);
    // Every network deny comes before the allow: a later deny would take the allow back.
    try testing.expect(std.mem.findLast(
        u8,
        allow,
        "(deny network-outbound",
    ).? < std.mem.find(u8, allow, "(allow network-outbound").?);

    // An allowlist whose proxy did not start is closed to all but localhost.
    profile.net = .{ .mode = .allowlist };
    const closed = try profile_text(&profile);
    defer testing.allocator.free(closed);
    try testing.expect(
        std.mem.find(u8, closed, "(allow network-outbound (remote ip \"localhost:*\"))") != null,
    );

    profile = .{
        .sockets_deny = &.{"/w/agent key"},
        .own = &.{"/h/.claude"},
        .net = .{ .mode = .on },
    };
    const sockets = try profile_text(&profile);
    defer testing.allocator.free(sockets);
    const at = std.mem.find(u8, sockets, "(deny network-outbound").?;
    const end = std.mem.findScalarPos(u8, sockets, at, '\n').? + 1;
    const expected = "(deny network-outbound (literal \"/w/agent key\"))\n";
    try testing.expectEqualStrings(expected, sockets[at..end]);
    try testing.expect(std.mem.find(
        u8,
        sockets,
        "(subpath \"/h/.claude\") (regex #\"^/h/\\.claude\\.[^/]*$\")",
    ) != null);
}

// no reference test: `git grep -n -i "sandbox_level\|writes_open" a0301b53d` finds nothing; the
// expected lines are the open level of the design (yw_51781fd2610c5531/design.md, 4.1 and 4.6).
test "sandbox seatbelt: open writes have no blanket write deny and keep the floor denials" {
    const profile: Profile = .{
        .writes_open = true,
        .write_roots = &.{"/w/proj"},
        .write_rules = &.{.{ .path = "/w/proj/.ymir/local", .write = false }},
        .deny = &.{.{ .path = "/h/.zshrc", .read = false, .why = "r" }},
        .hide = &.{.{ .path = "/h/.ssh", .tree = true }},
        .net = .{ .mode = .on },
    };
    const text = try profile_text(&profile);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("(version 1)\n(allow default)\n" ++
        "(deny file-write* (subpath \"/w/proj/.ymir/local\"))\n" ++
        "(deny file-write* (subpath \"/h/.zshrc\"))\n" ++
        "(deny file-read* file-write* (subpath \"/h/.ssh\"))\n" ++
        "(deny network-outbound (subpath \"/h/.ssh\"))\n", text);
}

// no reference test: the model proxy profile is new (antigravity-permissions-review.md, B1, D1
// and D2 of the AGG review)
test "sandbox seatbelt: read roots, hidden sockets, socket prefixes and the own socket" {
    const profile: Profile = .{
        .write_roots = &.{"/s/session"},
        .own = &.{"/h/.agy"},
        .read_roots = &.{"/usr"},
        .deny = &.{.{ .path = "/h/denied", .read = true, .why = "r" }},
        .hide = &.{.{ .path = "/s", .tree = true }},
        .reveal = &.{
            .{ .path = "/s/session", .write = true },
            .{ .path = "/b/exe", .write = false },
        },
        .socket_prefixes_deny = &.{"/private/tmp/ymir-mcp-"},
        .sockets_allow = &.{"/private/tmp/ymir-mcp-1-aa/server.sock"},
        .net = .{ .mode = .on },
    };
    const text = try profile_text(&profile);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("(version 1)\n(allow default)\n" ++
        "(deny file-write*)\n" ++
        "(allow file-write* (subpath \"/dev\") (subpath \"/s/session\") (subpath \"/h/.agy\")" ++
        " (regex #\"^/h/\\.agy\\.[^/]*$\"))\n" ++
        "(deny file-read*)\n" ++
        "(allow file-read* (literal \"/\") (subpath \"/usr\") (subpath \"/s/session\")" ++
        " (subpath \"/h/.agy\")" ++
        " (regex #\"^/h/\\.agy\\.[^/]*$\"))\n" ++
        "(allow file-read-metadata (literal \"/\"))\n" ++
        "(allow file-read-metadata (literal \"/s\") (literal \"/\"))\n" ++
        "(allow file-read-metadata (literal \"/h\") (literal \"/\"))\n" ++
        "(deny file-read* file-write* (subpath \"/h/denied\"))\n" ++
        "(deny file-read* file-write* (subpath \"/s\"))\n" ++
        "(deny network-outbound (subpath \"/h/denied\") (subpath \"/s\"))\n" ++
        "(allow file-read* file-write* (subpath \"/s/session\"))\n" ++
        "(allow network-outbound (subpath \"/s/session\"))\n" ++
        "(allow file-read-metadata (literal \"/s\") (literal \"/\"))\n" ++
        "(allow file-read* (subpath \"/b/exe\"))\n" ++
        "(allow file-read-metadata (literal \"/b\") (literal \"/\"))\n" ++
        "(deny network-outbound (regex #\"^/private/tmp/ymir-mcp-\"))\n" ++
        "(allow network-outbound (literal \"/private/tmp/ymir-mcp-1-aa/server.sock\"))\n", text);

    // A writable reveal of an own tree restores its atomic `name.*` sibling rule after `hide`.
    const own_rev: Profile = .{
        .own = &.{"/h/.claude.json"},
        .hide = &.{.{ .path = "/h", .tree = true }},
        .reveal = &.{.{ .path = "/h/.claude.json", .write = true }},
        .net = .{ .mode = .on },
    };
    const own_rev_text = try profile_text(&own_rev);
    defer testing.allocator.free(own_rev_text);
    try testing.expect(std.mem.find(
        u8,
        own_rev_text,
        "(allow file-read* file-write* (require-all (vnode-type REGULAR-FILE)" ++
            " (regex #\"^/h/\\.claude\\.json\\.[^/]*$\")))\n" ++
            "(allow file-read* file-write* (subpath \"/h/.claude.json\"))\n",
    ) != null);

    // Read roots with nothing to read: only the root folder itself, no filterless allow.
    const empty: Profile = .{ .read_roots = &.{}, .writes_open = true, .net = .{ .mode = .on } };
    const empty_text = try profile_text(&empty);
    defer testing.allocator.free(empty_text);
    try testing.expectEqualStrings("(version 1)\n(allow default)\n(deny file-read*)\n" ++
        "(allow file-read* (literal \"/\"))\n", empty_text);
}

test "sandbox seatbelt: writable own reveal does not reopen a hidden sibling" {
    // When parent `/h` is not hidden, no sibling regex is emitted after the hide of `/h/.claude.x`.
    const sibling_hide: Profile = .{
        .own = &.{ "/h/.claude", "/h/.claude.json" },
        .hide = &.{.{ .path = "/h/.claude.x", .tree = true }},
        .reveal = &.{
            .{ .path = "/h/.claude", .write = true },
            .{ .path = "/h/.claude.json", .write = true },
        },
        .net = .{ .mode = .on },
    };
    const sibling_text = try profile_text(&sibling_hide);
    defer testing.allocator.free(sibling_text);
    const hide_at = std.mem.find(
        u8,
        sibling_text,
        "(deny file-read* file-write* (subpath \"/h/.claude.x\"))\n",
    ) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(
        u8,
        sibling_text[hide_at..],
        "(regex #\"^/h/\\.claude\\.[^/]*$\")",
    ) == null);

    // When both `/h` and `/h/.claude.x` are hidden, the sibling regex reopens `.claude.json.*`
    // and `/h/.claude.x` is denied again after the regex so the hide wins.
    const nested_hide: Profile = .{
        .own = &.{ "/h/.claude", "/h/.claude.json" },
        .hide = &.{
            .{ .path = "/h", .tree = true },
            .{ .path = "/h/.claude.x", .tree = true },
        },
        .reveal = &.{
            .{ .path = "/h/.claude", .write = true },
            .{ .path = "/h/.claude.json", .write = true },
        },
        .net = .{ .mode = .on },
    };
    const nested_text = try profile_text(&nested_hide);
    defer testing.allocator.free(nested_text);
    const regex_at = std.mem.findLast(
        u8,
        nested_text,
        "(require-all (vnode-type REGULAR-FILE) (regex #\"^/h/\\.claude\\.[^/]*$\"))",
    ) orelse return error.TestUnexpectedResult;
    const redeny_at = std.mem.findLast(
        u8,
        nested_text,
        "(deny file-read* file-write* (subpath \"/h/.claude.x\"))\n",
    ) orelse return error.TestUnexpectedResult;
    try testing.expect(redeny_at > regex_at);

    // A hidden path inside a sibling folder guards the sibling folder against rename.
    const child_hide: Profile = .{
        .own = &.{"/h/.claude"},
        .hide = &.{.{ .path = "/h/.claude.x/secret", .tree = true }},
        .reveal = &.{.{ .path = "/h/.claude", .write = true }},
        .net = .{ .mode = .on },
    };
    const child_text = try profile_text(&child_hide);
    defer testing.allocator.free(child_text);
    try testing.expect(std.mem.find(
        u8,
        child_text,
        "(deny file-write-unlink (literal \"/h/.claude.x\"))\n",
    ) != null);
}

test "sandbox seatbelt: quoting and the wrapped argv" {
    var buffer: [64]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try write_quoted(&w, "a\"b\\c");
    try testing.expectEqualStrings("\"a\\\"b\\\\c\"", w.buffered());

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const profile: Profile = .{ .write_roots = &.{"/w"}, .net = .{ .mode = .off } };
    const argv = try wrap(arena_state.allocator(), &profile, &.{ "/bin/bash", "-s" }, "");
    try testing.expectEqual(@as(usize, 5), argv.len);
    try testing.expectEqualStrings(SANDBOX_EXEC, argv[0]);
    try testing.expectEqualStrings("-p", argv[1]);
    try testing.expect(std.mem.startsWith(u8, argv[2], "(version 1)"));
    try testing.expectEqualStrings("/bin/bash", argv[3]);
    try testing.expectEqualStrings("-s", argv[4]);

    // With the ps folder: a shell puts it first on PATH and runs the command in its place.
    const with_ps = try wrap(arena_state.allocator(), &profile, &.{ "/bin/bash", "-s" }, "/h/ps");
    try testing.expectEqual(@as(usize, 9), with_ps.len);
    try testing.expectEqualStrings("/bin/bash", with_ps[3]);
    try testing.expectEqualStrings("-c", with_ps[4]);
    try testing.expectEqualStrings("PATH=\"$0:$PATH\" exec \"$@\"", with_ps[5]);
    try testing.expectEqualStrings("/h/ps", with_ps[6]);
    try testing.expectEqualStrings("/bin/bash", with_ps[7]);
    try testing.expectEqualStrings("-s", with_ps[8]);
}
