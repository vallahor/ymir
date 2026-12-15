//! The Seatbelt cases with the real `sandbox-exec`: writes in and out of the root, python,
//! nested bash, a link out of the root, a hidden path, a deny rule, git hooks, the closed
//! network and the allowlist through the proxy, and the start time. Each case runs in a
//! private temp folder with a private HOME. They are skipped on other systems and inside a
//! sandbox (Seatbelt refuses a nested one).

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Io = std.Io;
const guard = @import("guard.zig");
const profile_module = @import("profile.zig");
const Profile = profile_module;
const net = @import("net.zig");
const Proxy = @import("proxy.zig");
const process = @import("../process/root.zig");
const SystemClock = @import("../clock.zig").SystemClock;
const paths = @import("../platform/paths.zig");

const TIMEOUT_NS = 20 * std.time.ns_per_s;

const Fixture = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    base: []const u8,
    root: []const u8,
    home: []const u8,
    system: SystemClock,
    seatbelt: guard.Guard,

    /// Null when Seatbelt does not work here: the test is skipped.
    fn init(fixture: *Fixture) !bool {
        if (builtin.os.tag != .macos) return false;
        const io = testing.io;
        fixture.system = .init(io);
        fixture.seatbelt = guard.detect(testing.allocator, io, .seatbelt);
        if (!fixture.seatbelt.available) return false;
        fixture.tmp = testing.tmpDir(.{});
        fixture.arena_state = .init(testing.allocator);
        const arena = fixture.arena_state.allocator();
        try fixture.tmp.dir.createDirPath(io, "root/.git/hooks");
        try fixture.tmp.dir.createDirPath(io, "root/locked");
        try fixture.tmp.dir.createDirPath(io, "out");
        try fixture.tmp.dir.createDirPath(io, "home");
        try fixture.tmp.dir.writeFile(io, .{ .sub_path = "home/.secret", .data = "s3cret\n" });
        // The kernel sees real paths: `/var/folders` is `/private/var/folders`.
        fixture.base = try paths.real_path(
            arena,
            io,
            try fixture.tmp.dir.realPathFileAlloc(io, ".", arena),
        );
        fixture.root = try std.fs.path.join(arena, &.{ fixture.base, "root" });
        fixture.home = try std.fs.path.join(arena, &.{ fixture.base, "home" });
        return true;
    }

    fn deinit(fixture: *Fixture) void {
        fixture.arena_state.deinit();
        fixture.tmp.cleanup();
    }

    fn profile(fixture: *Fixture, net_value: profile_module.Net) !Profile {
        const arena = fixture.arena_state.allocator();
        return profile_module.build(arena, testing.io, .{
            .write = &.{fixture.root},
            .home = fixture.home,
            .hide = &.{.{ .path = try std.fs.path.join(
                arena,
                &.{ fixture.home, ".secret" },
            ), .tree = false }},
            .deny = &.{.{
                .pattern = try std.fs.path.join(arena, &.{ fixture.root, "locked/**" }),
                .read = false,
                .why = "the project policy rule \"deny file.write locked/**\"",
            }},
            .net = net_value,
        });
    }

    /// Runs `script` in bash under the profile, in the root.
    fn bash(fixture: *Fixture, p: *const Profile, script: []const u8) !process.Child.Output {
        const arena = fixture.arena_state.allocator();
        const home_entry = try arena.print("HOME={s}", .{fixture.home});
        var missing: guard.Capabilities = .empty;
        return guard.run(
            testing.allocator,
            testing.io,
            fixture.system.clock(),
            &fixture.seatbelt,
            .{
                .profile = p,
                .options = .{
                    .argv = &.{ "/bin/bash", "-c", script },
                    .env = &.{ "PATH=/usr/bin:/bin", home_entry },
                    .cwd = fixture.root,
                },
            },
            TIMEOUT_NS,
            &missing,
        );
    }

    fn exists(fixture: *Fixture, sub_path: []const u8) bool {
        _ = fixture.tmp.dir.statFile(testing.io, sub_path, .{}) catch return false;
        return true;
    }
};

fn refused(output: *const process.Child.Output) bool {
    return !output.end.success() and std.mem.find(
        u8,
        output.stderr,
        "Operation not permitted",
    ) != null;
}

test "sandbox macos: resolve the agent link before the listener starts" {
    // skip: macOS-only test.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var f: Fixture = undefined;
    try testing.expect(try f.init());
    defer f.deinit();
    const arena = f.arena_state.allocator();
    try f.tmp.dir.setPermissions(testing.io, .fromMode(0o700));
    try f.tmp.dir.symLink(testing.io, "agent", "root/link", .{});
    const p = try Profile.build(arena, testing.io, .{
        .write = &.{f.root},
        .sockets_deny = &.{try std.fs.path.join(arena, &.{ f.root, "link" })},
        .net = .{ .mode = .on },
    });
    const target = try std.fs.path.join(arena, &.{ f.root, "agent" });
    try testing.expectEqualStrings(target, p.sockets_deny[0]);
    const unix = @import("../loop/unix_socket.zig");
    const fd = try unix.listen(try arena.print(".zig-cache/tmp/{s}/root/agent", .{f.tmp.sub_path}));
    defer @import("../loop/fd.zig").close(fd);
    var output = try f.bash(&p, "/usr/bin/perl -MSocket -e '" ++
        "socket(S, AF_UNIX, SOCK_STREAM, 0) or die $!; " ++
        "connect(S, sockaddr_un(\"link\")) and exit 1; exit($!{EPERM} ? 0 : 2)'");
    defer output.deinit(testing.allocator);
    try testing.expect(output.end.success());
    try testing.expect(try unix.accept(fd) == null);
}

test "sandbox macos: a socket directory can appear after child start" {
    var f: Fixture = undefined;
    // skip: macOS Seatbelt sandbox-exec unavailable in this environment.
    if (!try f.init()) return error.SkipZigTest;
    defer f.deinit();
    const arena = f.arena_state.allocator();
    try f.tmp.dir.setPermissions(testing.io, .fromMode(0o700));
    try f.tmp.dir.symLink(testing.io, "./second/", "root/first", .{});
    try f.tmp.dir.symLink(testing.io, "future", "root/second", .{});
    const profile = try Profile.build(arena, testing.io, .{
        .write = &.{f.root},
        .sockets_deny = &.{try std.fs.path.join(arena, &.{ f.root, "first/socket" })},
        .net = .{ .mode = .on },
    });
    const expected = try std.fs.path.join(arena, &.{ f.root, "future/socket" });
    try testing.expectEqualStrings(expected, profile.sockets_deny[0]);
    // Both the directory and the private listener are created by the already confined child.
    var output = try f.bash(&profile,
        \\/usr/bin/python3 - <<'PY'
        \\import errno, os, select, socket
        \\os.mkdir('future', 0o700)
        \\with socket.socket(socket.AF_UNIX) as listener, socket.socket(socket.AF_UNIX) as client:
        \\    listener.bind('future/socket')
        \\    listener.listen(1)
        \\    assert client.connect_ex('future/socket') == errno.EPERM
        \\    assert not select.select([listener], [], [], 0)[0]
        \\PY
    );
    defer output.deinit(testing.allocator);
    errdefer std.debug.print("{s}\n", .{output.stderr});
    try testing.expect(output.end.success());
}

test "sandbox macos: a missing temp target does not grant its parent" {
    var f: Fixture = undefined;
    // skip: macOS Seatbelt sandbox-exec unavailable in this environment.
    if (!try f.init()) return error.SkipZigTest;
    defer f.deinit();
    const arena = f.arena_state.allocator();
    const io = testing.io;
    try f.tmp.dir.createDirPath(io, "temp/T");
    try f.tmp.dir.symLink(io, "../out/missing", "temp/link", .{});
    const profile = try Profile.build(arena, io, .{
        .write = &.{},
        .temp = try std.fs.path.join(arena, &.{ f.base, "temp/link" }),
    });
    const sibling = try std.fs.path.join(arena, &.{ f.base, "out/sibling" });
    try testing.expect(!profile.writable(sibling));
    var allowed = try f.bash(&profile, "touch ../temp/T/inside");
    defer allowed.deinit(testing.allocator);
    try testing.expect(allowed.end.success());
    try testing.expect(f.exists("temp/T/inside"));
    var denied = try f.bash(&profile, "touch ../out/sibling");
    defer denied.deinit(testing.allocator);
    try testing.expect(refused(&denied));
    try testing.expect(!f.exists("out/sibling"));
}

test "sandbox macos: retry an unresolved denial at child start" {
    var f: Fixture = undefined;
    // skip: macOS Seatbelt sandbox-exec unavailable in this environment.
    if (!try f.init()) return error.SkipZigTest;
    defer f.deinit();
    const arena = f.arena_state.allocator();
    const io = testing.io;
    try f.tmp.dir.symLink(io, "../file", "root/locked/alias", .{});
    try f.tmp.dir.writeFile(io, .{ .sub_path = "root/file", .data = "fixture" });
    const dir = try f.tmp.dir.openDir(io, "root/locked", .{});
    defer dir.close(io);
    const mode = (try dir.stat(io)).permissions;
    try dir.setPermissions(io, .fromMode(0));
    defer dir.setPermissions(io, mode) catch |err| {
        std.debug.panic("could not restore fixture permissions: {t}", .{err});
    };
    const alias = try std.fs.path.join(arena, &.{ f.root, "locked/alias" });
    // skip: privileged process ignores chmod 0o000 permissions.
    if (paths.real_path(arena, io, alias)) |_| return error.SkipZigTest else |err| {
        try testing.expectEqual(error.AccessDenied, err);
    }
    const profile = try Profile.build(arena, io, .{
        .write = &.{f.root},
        .deny = &.{.{ .pattern = alias, .read = false, .why = "fixture" }},
    });
    try testing.expectEqualStrings(alias, profile.deny[0].path);
    var missing: guard.Capabilities = .empty;
    try testing.expectError(error.PathUnresolved, guard.prepare(arena, &f.seatbelt, .{
        .profile = &profile,
        .options = .{ .argv = &.{"/usr/bin/true"}, .env = &.{}, .cwd = f.root },
    }, &missing));
    try dir.setPermissions(io, mode);
    const snapshot = try profile.for_launch(arena);
    const target = try std.fs.path.join(arena, &.{ f.root, "file" });
    try testing.expectEqualStrings(target, snapshot.deny[0].path);
    var output = try f.bash(&profile, "echo changed > file");
    defer output.deinit(testing.allocator);
    try testing.expect(refused(&output));
    var control = try f.bash(&profile, "echo ok > neighbor && cat file");
    defer control.deinit(testing.allocator);
    try testing.expect(control.end.success());
    try testing.expectEqualStrings("fixture", control.stdout);
}

test "sandbox macos: select a recovered hide against own at launch" {
    var f: Fixture = undefined;
    // skip: macOS Seatbelt sandbox-exec unavailable in this environment.
    if (!try f.init()) return error.SkipZigTest;
    defer f.deinit();
    const arena = f.arena_state.allocator();
    const io = testing.io;
    try f.tmp.dir.symLink(io, "../../out/file", "root/locked/name", .{});
    try f.tmp.dir.writeFile(io, .{ .sub_path = "out/file", .data = "fixture" });
    const dir = try f.tmp.dir.openDir(io, "root/locked", .{});
    defer dir.close(io);
    const mode = (try dir.stat(io)).permissions;
    try dir.setPermissions(io, .fromMode(0));
    defer dir.setPermissions(io, mode) catch |err| {
        std.debug.panic("could not restore fixture permissions: {t}", .{err});
    };
    const name = try std.fs.path.join(arena, &.{ f.root, "locked/name" });
    // skip: privileged process ignores chmod 0o000 permissions.
    if (paths.real_path(arena, io, name)) |_| return error.SkipZigTest else |err| {
        try testing.expectEqual(error.AccessDenied, err);
    }
    const out = try std.fs.path.join(arena, &.{ f.base, "out" });
    var profiles: [2]Profile = undefined;
    for ([2][]const u8{ f.root, out }, &profiles) |own, *profile| {
        profile.* = try Profile.build(arena, io, .{
            .write = &.{},
            .own = &.{own},
            .hide = &.{.{ .path = name, .tree = false }},
        });
        try testing.expectError(error.PathUnresolved, profile.for_launch(arena));
    }
    try dir.setPermissions(io, mode);
    const outside = try profiles[0].for_launch(arena);
    try testing.expectEqual(1, outside.hide.len);
    const inside = try profiles[1].for_launch(arena);
    try testing.expectEqual(0, inside.hide.len);
    var denied = try f.bash(&profiles[0], "cat ../out/file");
    defer denied.deinit(testing.allocator);
    try testing.expect(refused(&denied));
    var allowed = try f.bash(&profiles[1], "cat ../out/file");
    defer allowed.deinit(testing.allocator);
    try testing.expect(allowed.end.success());
    try testing.expectEqualStrings("fixture", allowed.stdout);
}

test "sandbox macos: derived own trees select a recovered hide" {
    var f: Fixture = undefined;
    // skip: macOS Seatbelt sandbox-exec unavailable in this environment.
    if (!try f.init()) return error.SkipZigTest;
    defer f.deinit();
    const arena = f.arena_state.allocator();
    const io = testing.io;
    try f.tmp.dir.symLink(io, "file", "root/file", .{});
    const file = try std.fs.path.join(arena, &.{ f.root, "file" });
    const hide = [_]Profile.Hide{.{ .path = file, .tree = false }};
    var inputs: Profile.Inputs = .{ .write = &.{}, .own = &.{f.root}, .hide = &hide };
    const base = try Profile.build(arena, io, inputs);
    inputs.own = &.{f.home};
    const other = try Profile.build(arena, io, inputs);
    const install = @import("../syntax/install_tools.zig");
    const compile = try install.compile_profile(arena, &base, f.root);
    const child = try @import("../runner/claude_settings.zig").sandbox_profile(
        arena,
        other,
        &.{f.root},
    );
    try testing.expectError(error.PathUnresolved, compile.for_launch(arena));
    try f.tmp.dir.deleteFile(io, "root/file");
    try f.tmp.dir.writeFile(io, .{ .sub_path = "root/file", .data = "fixture" });
    try testing.expectEqual(1, (try compile.for_launch(arena)).hide.len);
    try testing.expectEqual(0, (try child.for_launch(arena)).hide.len);
    var denied = try f.bash(compile, "cat file");
    defer denied.deinit(testing.allocator);
    try testing.expect(refused(&denied));
    var allowed = try f.bash(&child, "cat file");
    defer allowed.deinit(testing.allocator);
    try testing.expect(allowed.end.success());
    try testing.expectEqualStrings("fixture", allowed.stdout);
}

test "sandbox macos: an own alias does not remove an explicit hide" {
    var f: Fixture = undefined;
    // skip: macOS Seatbelt sandbox-exec unavailable in this environment.
    if (!try f.init()) return error.SkipZigTest;
    defer f.deinit();
    const io = testing.io;
    const arena = f.arena_state.allocator();
    try f.tmp.dir.symLink(io, "locked", "root/alias", .{});
    try f.tmp.dir.writeFile(io, .{ .sub_path = "root/locked/private", .data = "private" });
    try f.tmp.dir.writeFile(io, .{ .sub_path = "root/locked/other", .data = "other" });
    const hidden = try std.fs.path.join(arena, &.{ f.root, "locked/private" });
    const profile = try Profile.build(arena, io, .{
        .write = &.{},
        .own = &.{try std.fs.path.join(arena, &.{ f.root, "alias" })},
        .hide = &.{.{ .path = hidden, .tree = false }},
    });
    try testing.expectEqual(1, profile.hide.len);
    var denied = try f.bash(&profile, "cat locked/private");
    defer denied.deinit(testing.allocator);
    try testing.expect(refused(&denied));
    var allowed = try f.bash(&profile, "cat locked/other");
    defer allowed.deinit(testing.allocator);
    try testing.expect(allowed.end.success());
    try testing.expectEqualStrings("other", allowed.stdout);
}

test "sandbox macos: writes stay in the root" {
    var fixture: Fixture = undefined;
    // skip: macOS Seatbelt sandbox-exec unavailable in this environment.
    if (!try fixture.init()) return error.SkipZigTest;
    defer fixture.deinit();
    const p = try fixture.profile(.{ .mode = .off });

    var inside = try fixture.bash(&p, "touch a && echo done");
    defer inside.deinit(testing.allocator);
    try testing.expect(inside.end.success());
    try testing.expect(fixture.exists("root/a"));

    var outside = try fixture.bash(&p, "touch ../out/a");
    defer outside.deinit(testing.allocator);
    try testing.expect(refused(&outside));
    try testing.expect(!fixture.exists("out/a"));
    const arena = fixture.arena_state.allocator();
    const hint = try guard.refused_line(
        arena,
        testing.io,
        &p,
        fixture.root,
        outside.stdout,
        outside.stderr,
    );
    try testing.expect(std.mem.find(u8, hint, "outside the writable trees") != null);
}

test "sandbox macos: ps runs in the sandbox from the signed copy first on PATH" {
    var fixture: Fixture = undefined;
    // skip: macOS Seatbelt sandbox-exec unavailable in this environment.
    if (!try fixture.init()) return error.SkipZigTest;
    defer fixture.deinit();
    const p = try fixture.profile(.{ .mode = .off });

    // Without the copy Seatbelt refuses /bin/ps (setuid).
    var plain = try fixture.bash(&p, "ps -o pid= -p $$");
    defer plain.deinit(testing.allocator);
    try testing.expect(!plain.end.success());

    try guard.add_ps(
        &fixture.seatbelt,
        fixture.arena_state.allocator(),
        testing.allocator,
        testing.io,
        fixture.home,
    );
    try testing.expect(fixture.exists("home/Library/Caches/ymir/sandbox-bin/ps"));
    var copied = try fixture.bash(&p, "command -v ps; ps -o pid= -p $$");
    defer copied.deinit(testing.allocator);
    try testing.expect(copied.end.success());
    try testing.expect(std.mem.find(u8, copied.stdout, "sandbox-bin/ps\n") != null);

    // The second guard finds the copy and makes none.
    var again = guard.detect(testing.allocator, testing.io, .seatbelt);
    try guard.add_ps(
        &again,
        fixture.arena_state.allocator(),
        testing.allocator,
        testing.io,
        fixture.home,
    );
    try testing.expectEqualStrings(fixture.seatbelt.ps_dir, again.ps_dir);
}

test "sandbox macos: failure to allocate the ps path fails setup" {
    // skip: macOS-only test.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const sb: guard.Guard = .{ .kind = .seatbelt, .available = true };
    var empty: std.heap.FixedBufferAllocator = .init(&.{});
    try testing.expectError(error.OutOfMemory, guard.PsCopy.init(
        &sb,
        empty.allocator(),
        testing.allocator,
        testing.io,
        "/unused",
    ));
}

test "sandbox macos: the first sandboxed start uses the completed ps copy" {
    var fixture: Fixture = undefined;
    // skip: macOS Seatbelt sandbox-exec unavailable in this environment.
    if (!try fixture.init()) return error.SkipZigTest;
    defer fixture.deinit();
    const p = try fixture.profile(.{ .mode = .off });
    var copy = try guard.PsCopy.init(
        &fixture.seatbelt,
        fixture.arena_state.allocator(),
        testing.allocator,
        testing.io,
        fixture.home,
    );
    try copy.start(&fixture.seatbelt);
    defer copy.deinit();
    var first = try fixture.bash(&p, "command -v ps; ps -o pid= -p $$");
    defer first.deinit(testing.allocator);
    try testing.expect(first.end.success());
    try testing.expect(std.mem.find(u8, first.stdout, "sandbox-bin/ps\n") != null);
    try testing.expect(fixture.seatbelt.ps_ready());
    const made = fixture.seatbelt.ps_dir;
    // The next start uses the same copy.
    var second = try fixture.bash(&p, "command -v ps");
    defer second.deinit(testing.allocator);
    try testing.expect(second.end.success());
    try testing.expectEqualStrings(made, fixture.seatbelt.ps_dir);
    try testing.expectEqualStrings(first.stdout[0..second.stdout.len], second.stdout);
}

test "sandbox macos: python, nested bash and a link do not leave the root" {
    var fixture: Fixture = undefined;
    // skip: macOS Seatbelt sandbox-exec unavailable in this environment.
    if (!try fixture.init()) return error.SkipZigTest;
    defer fixture.deinit();
    const p = try fixture.profile(.{ .mode = .off });

    var nested = try fixture.bash(&p, "bash -c 'bash -c \"echo x > ../out/d\"'");
    defer nested.deinit(testing.allocator);
    try testing.expect(refused(&nested));
    try testing.expect(!fixture.exists("out/d"));

    var link = try fixture.bash(&p, "ln -s ../out lnk && touch lnk/e");
    defer link.deinit(testing.allocator);
    try testing.expect(refused(&link));
    try testing.expect(fixture.exists("root/lnk"));
    try testing.expect(!fixture.exists("out/e"));

    // python3 from the system, when it runs here (the Xcode tools may be missing).
    var probe = try process.Child.run(testing.allocator, testing.io, fixture.system.clock(), .{
        .argv = &.{ "/usr/bin/python3", "-c", "pass" },
        .env = &.{"PATH=/usr/bin:/bin"},
    }, TIMEOUT_NS);
    defer probe.deinit(testing.allocator);
    if (probe.end.success()) {
        var python = try fixture.bash(&p, "/usr/bin/python3 -c \"open('../out/p', 'w')\"");
        defer python.deinit(testing.allocator);
        try testing.expect(refused(&python));
        try testing.expect(!fixture.exists("out/p"));
        const hint = try guard.refused_line(
            fixture.arena_state.allocator(),
            testing.io,
            &p,
            fixture.root,
            python.stdout,
            python.stderr,
        );
        try testing.expect(std.mem.find(u8, hint, "/out/p") != null);
    }
}

test "sandbox macos: hidden paths, deny rules and git hooks" {
    var fixture: Fixture = undefined;
    // skip: macOS Seatbelt sandbox-exec unavailable in this environment.
    if (!try fixture.init()) return error.SkipZigTest;
    defer fixture.deinit();
    const p = try fixture.profile(.{ .mode = .off });

    var hidden = try fixture.bash(&p, "cat \"$HOME/.secret\"");
    defer hidden.deinit(testing.allocator);
    try testing.expect(refused(&hidden));
    try testing.expect(std.mem.find(u8, hidden.stdout, "s3cret") == null);
    const arena = fixture.arena_state.allocator();
    try testing.expectEqualStrings(
        "",
        try guard.refused_line(arena, testing.io, &p, fixture.root, hidden.stdout, hidden.stderr),
    );

    var locked = try fixture.bash(&p, "touch locked/x");
    defer locked.deinit(testing.allocator);
    try testing.expect(refused(&locked));
    const hint = try guard.refused_line(
        arena,
        testing.io,
        &p,
        fixture.root,
        locked.stdout,
        locked.stderr,
    );
    try testing.expect(std.mem.find(u8, hint, "deny file.write locked/**") != null);

    // A move of the guarded folder would take the denied tree from under its rule.
    var moved = try fixture.bash(&p, "mv locked unlocked");
    defer moved.deinit(testing.allocator);
    try testing.expect(!moved.end.success());
    try testing.expect(fixture.exists("root/locked"));

    var hook = try fixture.bash(&p, "touch .git/hooks/pre-commit");
    defer hook.deinit(testing.allocator);
    try testing.expect(refused(&hook));
    var git_file = try fixture.bash(&p, "touch .git/HEAD");
    defer git_file.deinit(testing.allocator);
    try testing.expect(git_file.end.success());
}

test "sandbox macos: git commits and branches work; a new hook, a hooks move and config fail" {
    var fixture: Fixture = undefined;
    // skip: macOS Seatbelt sandbox-exec unavailable in this environment.
    if (!try fixture.init()) return error.SkipZigTest;
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const home_entry = try arena.print("HOME={s}", .{fixture.home});
    var setup = try process.Child.run(testing.allocator, testing.io, fixture.system.clock(), .{
        .argv = &.{
            "/bin/bash",
            "-c",
            "git init -q && git -c user.email=a@b -c user.name=a commit -q --allow-empty -m one",
        },
        .env = &.{ "PATH=/usr/bin:/bin", home_entry },
        .cwd = fixture.root,
    }, TIMEOUT_NS);
    defer setup.deinit(testing.allocator);
    // No git here (the Xcode tools may be missing): nothing to check.
    if (!setup.end.success()) return error.SkipZigTest;
    const p = try fixture.profile(.{ .mode = .off });

    var commit = try fixture.bash(&p, "echo y > f && git add f && " ++
        "git -c user.email=a@b -c user.name=a commit -qm two && git branch b2 && echo done");
    defer commit.deinit(testing.allocator);
    try testing.expect(commit.end.success());
    try testing.expect(std.mem.find(u8, commit.stdout, "done") != null);

    var hook = try fixture.bash(&p, "echo x > .git/hooks/pre-commit");
    defer hook.deinit(testing.allocator);
    try testing.expect(!hook.end.success());
    try testing.expect(!fixture.exists("root/.git/hooks/pre-commit"));

    var moved = try fixture.bash(&p, "mv .git/hooks .git/h2");
    defer moved.deinit(testing.allocator);
    try testing.expect(!moved.end.success());
    try testing.expect(fixture.exists("root/.git/hooks"));
    try testing.expect(!fixture.exists("root/.git/h2"));

    var config = try fixture.bash(&p, "git config core.hooksPath /tmp/x");
    defer config.deinit(testing.allocator);
    try testing.expect(!config.end.success());
}

test "sandbox macos: library roots protection keeps files readable but unchanged" {
    var fixture: Fixture = undefined;
    // skip: macOS Seatbelt sandbox-exec unavailable in this environment.
    if (!try fixture.init()) return error.SkipZigTest;
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const io = testing.io;
    const dir = fixture.tmp.dir;
    try dir.createDirPath(io, "root/.ymir");
    try dir.createDirPath(io, "root/config");
    try dir.createDirPath(io, "home/.ymir");
    const files = [_][]const u8{
        "root/config/project", "root/config/user", "home/.ymir/roots.json",
    };
    for (files) |file| try dir.writeFile(io, .{ .sub_path = file, .data = "original" });
    try dir.symLink(io, "../relay", "root/.ymir/roots.json", .{});
    try dir.symLink(io, "config/project", "root/relay", .{});
    const profile = try profile_module.build(arena, io, .{
        .write = &.{fixture.base},
        .home = fixture.home,
        .read_only_files = &.{
            try std.fs.path.join(arena, &.{ fixture.root, ".ymir/roots.json" }),
            try std.fs.path.join(arena, &.{ fixture.root, "config/user" }),
            try std.fs.path.join(arena, &.{ fixture.home, ".ymir/roots.json" }),
            try std.fs.path.join(arena, &.{ fixture.root, "not-yet/roots.json" }),
        },
        .net = .{ .mode = .off },
    });
    const writes = [_][]const u8{
        "printf changed > .ymir/roots.json",
        "printf changed > config/project",
        "printf changed > config/user",
        "printf changed > \"$HOME/.ymir/roots.json\"",
        "rm .ymir/roots.json",
        "rm relay",
        "mv .ymir moved",
        "mv config moved",
        "mv \"$HOME\" moved",
        "ln -s config not-yet",
    };
    for (writes) |command| {
        var output = try fixture.bash(&profile, command);
        defer output.deinit(testing.allocator);
        try testing.expect(!output.end.success());
        for (files) |file| {
            const bytes = try dir.readFileAlloc(io, file, arena, .limited(32));
            try testing.expectEqualStrings("original", bytes);
        }
        try testing.expect(!fixture.exists("root/moved"));
        try testing.expect(!fixture.exists("root/not-yet"));
    }
    var read = try fixture.bash(&profile, "cat .ymir/roots.json; touch ordinary.txt");
    defer read.deinit(testing.allocator);
    try testing.expect(read.end.success());
    try testing.expectEqualStrings("original", read.stdout);
    try testing.expect(fixture.exists("root/ordinary.txt"));
}

/// Serves `count` HTTP requests with `ok`.
fn http_serve(server: *Io.net.Server, io: Io, count: u32) void {
    for (0..count) |_| {
        const stream = server.accept(io) catch return;
        defer stream.close(io);
        var in_buffer: [4096]u8 = undefined;
        var out_buffer: [256]u8 = undefined;
        var reader = stream.reader(io, &in_buffer);
        var writer = stream.writer(io, &out_buffer);
        for (0..64) |_| {
            const line = reader.interface.takeDelimiterInclusive('\n') catch return;
            if (std.mem.trimEnd(u8, line, "\r\n").len == 0) break;
        }
        writer.interface.writeAll(
            "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok",
        ) catch return;
        writer.interface.flush() catch return;
    }
}

test "sandbox macos: the network is closed, or open only through the proxy" {
    var fixture: Fixture = undefined;
    // skip: macOS Seatbelt sandbox-exec unavailable in this environment.
    if (!try fixture.init()) return error.SkipZigTest;
    defer fixture.deinit();
    const io = testing.io;
    const gpa = testing.allocator;
    const arena = fixture.arena_state.allocator();

    var address = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const port = server.socket.address.getPort();
    // Two requests pass: plain HTTP and CONNECT through the proxy.
    var serving = try io.concurrent(http_serve, .{ &server, io, 2 });
    defer serving.cancel(io);
    const url = try arena.print("http://127.0.0.1:{d}/", .{port});

    const closed = try fixture.profile(.{ .mode = .off });
    var off = try fixture.bash(&closed, try arena.print("curl -sS --max-time 15 {s}", .{url}));
    defer off.deinit(gpa);
    try testing.expect(!off.end.success());

    var list: net.Allowlist = .{};
    defer list.deinit(gpa);
    try list.add_texts(gpa, &.{try arena.print("127.0.0.1:{d}", .{port})});
    var network: net.Shared = .{ .list = list };
    var proxy = try Proxy.init(io, &network, .{});
    defer proxy.deinit(io);
    try proxy.start(io);
    const shell = try proxy.add_token(io);
    const token = try arena.dupe(u8, &shell.token);
    const open = try fixture.profile(.{
        .mode = .allowlist,
        .http_port = proxy.http_port,
        .socks_port = proxy.socks_port,
        .token = token,
    });

    // The environment names the proxy; `--noproxy ''` makes curl use it for 127.0.0.1 too.
    var plain = try fixture.bash(
        &open,
        try arena.print("curl -sS --max-time 15 --noproxy '' {s}", .{url}),
    );
    defer plain.deinit(gpa);
    try testing.expectEqualStrings("ok", plain.stdout);
    var tunnel = try fixture.bash(
        &open,
        try arena.print("curl -sS --max-time 15 --noproxy '' -p {s}", .{url}),
    );
    defer tunnel.deinit(gpa);
    try testing.expectEqualStrings("ok", tunnel.stdout);
    // Past the proxy (NO_PROXY has 127.0.0.1): the sandbox refuses the port.
    var direct = try fixture.bash(&open, try arena.print("curl -sS --max-time 15 {s}", .{url}));
    defer direct.deinit(gpa);
    try testing.expect(!direct.end.success());
    // Off the list: the proxy answers 403.
    var off_list = try fixture.bash(&open, try arena.print(
        "curl -s --max-time 15 --noproxy '' -o /dev/null -w '%{{http_code}}' http://127.0.0.1:{d}/",
        .{port +% 1},
    ));
    defer off_list.deinit(gpa);
    try testing.expectEqualStrings("403", off_list.stdout);
}

test "sandbox macos: start time per shell" {
    var fixture: Fixture = undefined;
    // skip: macOS Seatbelt sandbox-exec unavailable in this environment.
    if (!try fixture.init()) return error.SkipZigTest;
    defer fixture.deinit();
    const p = try fixture.profile(.{ .mode = .off });
    const runs = 20;
    const clock = fixture.system.clock();
    var sandboxed_ns: u64 = 0;
    var plain_ns: u64 = 0;
    for (0..runs) |_| {
        var missing: guard.Capabilities = .empty;
        const start = clock.monotonic_ns();
        var output = try guard.run(testing.allocator, testing.io, clock, &fixture.seatbelt, .{
            .profile = &p,
            .options = .{ .argv = &.{"/usr/bin/true"}, .env = &.{} },
        }, TIMEOUT_NS, &missing);
        sandboxed_ns += clock.monotonic_ns() - start;
        try testing.expect(output.end.success());
        output.deinit(testing.allocator);
        const plain_start = clock.monotonic_ns();
        var bare = try process.Child.run(
            testing.allocator,
            testing.io,
            clock,
            .{ .argv = &.{"/usr/bin/true"}, .env = &.{} },
            TIMEOUT_NS,
        );
        plain_ns += clock.monotonic_ns() - plain_start;
        bare.deinit(testing.allocator);
    }
    const sandboxed_us = sandboxed_ns / runs / std.time.ns_per_us;
    const plain_us = plain_ns / runs / std.time.ns_per_us;
    // A loose bound for Debug builds on a loaded machine (the test step fails on any stderr
    // output, so the figure is not printed). Measured on an M-series Mac in Debug: about
    // 7.5 ms with Seatbelt against 2 ms without, so the profile adds about 5.5 ms.
    try testing.expect(sandboxed_us < 100 * std.time.us_per_ms);
    try testing.expect(plain_us <= sandboxed_us);
}

test "sandbox macos: hidden sibling beside own reveal stays denied while atomic rename works" {
    var fixture: Fixture = undefined;
    // skip: macOS Seatbelt sandbox-exec unavailable in this environment.
    if (!try fixture.init()) return error.SkipZigTest;
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const io = testing.io;

    const own_dir = try std.fs.path.join(arena, &.{ fixture.home, ".claude" });
    const own_json = try std.fs.path.join(arena, &.{ fixture.home, ".claude.json" });
    const hidden_sib = try std.fs.path.join(arena, &.{ fixture.home, ".claude.x" });
    const hidden_file = try std.fs.path.join(arena, &.{ hidden_sib, "secret" });
    try std.Io.Dir.cwd().createDirPath(io, own_dir);
    try std.Io.Dir.cwd().createDirPath(io, hidden_sib);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = own_json, .data = "{}" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = hidden_file, .data = "topsecret\n" });

    const script = try arena.print(
        "status='ok'\n" ++
            "ls '{s}' >/dev/null 2>&1 && status=\"$status,listed\"\n" ++
            "cat '{s}' >/dev/null 2>&1 && status=\"$status,read\"\n" ++
            "mv '{s}' '{s}/moved' 2>/dev/null && status=\"$status,moved\"\n" ++
            "cat '{s}/moved/secret' >/dev/null 2>&1 && status=\"$status,read-moved\"\n" ++
            "(echo '{{\"ok\":true}}' > '{s}.tmp.$$' && mv '{s}.tmp.$$' '{s}') 2>/dev/null" ++
            " || status=\"$status,no-atomic\"\n" ++
            "printf '%s' \"$status\"\n",
        .{ hidden_sib, hidden_file, hidden_sib, own_dir, own_dir, own_json, own_json, own_json },
    );

    // Check both model_proxy (SYSTEM_READS) and open-reads shapes, plus hidden-home + sibling.
    const cases = [_]struct {
        read_roots: ?[]const []const u8,
        hide: []const Profile.Hide,
    }{
        .{
            .read_roots = Profile.SYSTEM_READS,
            .hide = &.{.{ .path = hidden_sib, .tree = true }},
        },
        .{
            .read_roots = null,
            .hide = &.{.{ .path = hidden_sib, .tree = true }},
        },
        .{
            .read_roots = null,
            .hide = &.{
                .{ .path = fixture.home, .tree = true },
                .{ .path = hidden_sib, .tree = true },
            },
        },
    };
    for (cases) |case| {
        const p: Profile = .{
            .write_roots = &.{fixture.root},
            .own = &.{ own_dir, own_json },
            .read_roots = case.read_roots,
            .hide = case.hide,
            .reveal = &.{
                .{ .path = own_dir, .write = true },
                .{ .path = own_json, .write = true },
            },
            .net = .{ .mode = .off },
        };
        var out = try fixture.bash(&p, script);
        defer out.deinit(testing.allocator);
        try testing.expect(out.end.success());
        try testing.expectEqualStrings("ok", out.stdout);
        try testing.expect(fixture.exists("home/.claude.x/secret"));
    }
}

test "sandbox macos: hidden home keeps sibling folders denied while atomic rename works" {
    var fixture: Fixture = undefined;
    // skip: macOS Seatbelt sandbox-exec unavailable in this environment.
    if (!try fixture.init()) return error.SkipZigTest;
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const io = testing.io;

    const own_dir = try std.fs.path.join(arena, &.{ fixture.home, ".claude" });
    const own_json = try std.fs.path.join(arena, &.{ fixture.home, ".claude.json" });
    const sib_d = try std.fs.path.join(arena, &.{ fixture.home, ".claude.d" });
    const sib_d_secret = try std.fs.path.join(arena, &.{ sib_d, "secret" });
    const sib_bak = try std.fs.path.join(arena, &.{ fixture.home, ".claude.bak" });
    const sib_bak_secret = try std.fs.path.join(arena, &.{ sib_bak, "secret" });
    const sib_new = try std.fs.path.join(arena, &.{ fixture.home, ".claude.newdir" });
    for ([_][]const u8{ own_dir, sib_d, sib_bak }) |dir| {
        try std.Io.Dir.cwd().createDirPath(io, dir);
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = own_json, .data = "{}" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = sib_d_secret, .data = "secret-d\n" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = sib_bak_secret, .data = "secret-bak\n" });

    const script = try arena.print(
        "status='ok'\n" ++
            "ls '{s}' >/dev/null 2>&1 && status=\"$status,listed-d\"\n" ++
            "cat '{s}' >/dev/null 2>&1 && status=\"$status,read-d\"\n" ++
            "mv '{s}' '{s}/moved-d' 2>/dev/null && status=\"$status,moved-d\"\n" ++
            "cat '{s}/moved-d/secret' >/dev/null 2>&1 && status=\"$status,read-moved-d\"\n" ++
            "ls '{s}' >/dev/null 2>&1 && status=\"$status,listed-bak\"\n" ++
            "mv '{s}' '{s}/moved-bak' 2>/dev/null && status=\"$status,moved-bak\"\n" ++
            "cat '{s}/moved-bak/secret' >/dev/null 2>&1 && status=\"$status,read-moved-bak\"\n" ++
            "mkdir '{s}' 2>/dev/null && status=\"$status,mkdir\"\n" ++
            "(echo '{{\"ok\":true}}' > '{s}.tmp.$$' && mv '{s}.tmp.$$' '{s}') 2>/dev/null" ++
            " || status=\"$status,no-atomic\"\n" ++
            "printf '%s' \"$status\"\n",
        .{
            sib_d,    sib_d_secret, sib_d,   own_dir, own_dir,  sib_bak,
            sib_bak,  own_dir,      own_dir, sib_new, own_json, own_json,
            own_json,
        },
    );

    const read_cases = [_]?[]const []const u8{ null, Profile.SYSTEM_READS };
    for (read_cases) |read_roots| {
        const p: Profile = .{
            .write_roots = &.{fixture.root},
            .own = &.{ own_dir, own_json },
            .read_roots = read_roots,
            .hide = &.{.{ .path = fixture.home, .tree = true }},
            .reveal = &.{
                .{ .path = own_dir, .write = true },
                .{ .path = own_json, .write = true },
            },
            .net = .{ .mode = .off },
        };
        var out = try fixture.bash(&p, script);
        defer out.deinit(testing.allocator);
        try testing.expect(out.end.success());
        try testing.expectEqualStrings("ok", out.stdout);
        try testing.expect(fixture.exists("home/.claude.d/secret"));
        try testing.expect(fixture.exists("home/.claude.bak/secret"));
        try testing.expect(!fixture.exists("home/.claude/moved-d"));
        try testing.expect(!fixture.exists("home/.claude/moved-bak"));
    }
}

test "sandbox macos: subagent run output grant blocks case-variant writes in parent run folder" {
    var fixture: Fixture = undefined;
    // skip: macOS Seatbelt sandbox-exec unavailable in this environment.
    if (!try fixture.init()) return error.SkipZigTest;
    defer fixture.deinit();
    const io = testing.io;
    const arena = fixture.arena_state.allocator();
    const main = try std.fs.path.join(arena, &.{ fixture.base, "proj" });
    const wt = try std.fs.path.join(arena, &.{ main, ".ymir/local/worktrees/yw_own" });
    const scratch = try std.fs.path.join(arena, &.{ main, ".ymir/local/tmp/yw_own" });
    const own_run = try std.fs.path.join(arena, &.{ main, ".ymir/local/runs/yw_own" });
    const own_out = try std.fs.path.join(arena, &.{ own_run, "out" });
    try fixture.tmp.dir.createDirPath(io, "proj/.git/worktrees/yw_own");
    try fixture.tmp.dir.createDirPath(io, "proj/.ymir/local/worktrees/yw_own");
    try fixture.tmp.dir.createDirPath(io, "proj/.ymir/local/tmp/yw_own");
    try fixture.tmp.dir.createDirPath(io, "proj/.ymir/local/runs/yw_own/out");
    try fixture.tmp.dir.writeFile(io, .{
        .sub_path = "proj/.ymir/local/worktrees/yw_own/.git",
        .data = try arena.print("gitdir: {s}/.git/worktrees/yw_own\n", .{main}),
    });
    const trees = try Profile.session_trees(arena, io, wt, scratch, own_out);
    const p = try Profile.build(arena, io, .{
        .write = trees.write,
        .rules = trees.rules,
        .home = fixture.home,
        .net = .{ .mode = .off },
    });

    const script = try arena.print(
        "status='ok'\n" ++
            "echo ok > '{s}/ok.txt' 2>/dev/null || status=\"$status,no-out\"\n" ++
            "echo bad > '{s}/../Settings.json' 2>/dev/null && " ++
            "status=\"$status,escape-settings\"\n" ++
            "echo bad > '{s}/Settings.json' 2>/dev/null && status=\"$status,plain-settings\"\n" ++
            "echo bad > '{s}/../CLAUDE-SETTINGS.JSON' 2>/dev/null && " ++
            "status=\"$status,escape-claude\"\n" ++
            "echo bad > '{s}/x.txt' 2>/dev/null && status=\"$status,parent-x\"\n" ++
            "printf '%s' \"$status\"\n",
        .{ own_out, own_out, own_run, own_out, own_run },
    );
    var out = try fixture.bash(&p, script);
    defer out.deinit(testing.allocator);
    try testing.expect(out.end.success());
    try testing.expectEqualStrings("ok", out.stdout);
    try testing.expect(fixture.exists("proj/.ymir/local/runs/yw_own/out/ok.txt"));
    try testing.expect(!fixture.exists("proj/.ymir/local/runs/yw_own/Settings.json"));
    try testing.expect(!fixture.exists("proj/.ymir/local/runs/yw_own/CLAUDE-SETTINGS.JSON"));
    try testing.expect(!fixture.exists("proj/.ymir/local/runs/yw_own/x.txt"));
}
