//! The modules that a `build.zig` names, each with its root file.
//!
//! The text is read, not run: only a literal `.root_source_file = b.path("ui/ymui/root.zig")`
//! gives a root. A name that is bound to two roots, or to a value whose root the text does not
//! show, has none, so that a caller never gets the file of another module.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Token = std.zig.Token;
const Tree = @import("tree.zig").Tree;
const join_confined_rel = @import("dep_graph.zig").join_confined_rel;

const ModuleRoots = @This();

pub const BUILD_FILE = "build.zig";
pub const BUILD_BYTES_MAX: u32 = 1 << 20;

/// `b.createModule(.{ .root_source_file = ... })`: the parenthesis and the brace. A deeper
/// one is the root of another module, for example of an import.
const ROOT_DEPTH_MAX: u32 = 2;

/// The tokens and declarations that one parse reads. Nested values are read again at each
/// level, so without a limit the cost is the square of the file size.
const STEPS_MAX: u64 = 1 << 24;

/// The root file of each module name; "" when the name has no single root.
roots: std.hash_map.String([]const u8) = .empty,

pub fn root_of(modules: *const ModuleRoots, name: []const u8) []const u8 {
    return modules.roots.get(name) orelse "";
}

/// The modules of the `build.zig` in `tree`. No build file, one that is too large, or one that
/// the read scope denies names no module.
pub fn load(arena: Allocator, tree: Tree) Allocator.Error!ModuleRoots {
    if ((try tree.denied(arena, BUILD_FILE)).len > 0) return .{};
    return parse(arena, (try tree.read(arena, BUILD_FILE, BUILD_BYTES_MAX)).data);
}

/// The names and the paths live in `arena`. A root outside the project is "", and a text that
/// needs more than `STEPS_MAX` names no module.
pub fn parse(arena: Allocator, source: []const u8) Allocator.Error!ModuleRoots {
    var scan: Scan = .{ .text = try arena.dupeSentinel(u8, source, 0) };
    return parse_scan(arena, &scan);
}

fn parse_scan(arena: Allocator, scan: *Scan) Allocator.Error!ModuleRoots {
    var tokenizer: std.zig.Tokenizer = .init(scan.text);
    while (true) {
        const token = tokenizer.next();
        if (token.tag == .eof) break;
        try scan.tokens.append(arena, token);
    }
    for (0..scan.tokens.items.len) |at| {
        if (scan.declared(at)) |decl| try scan.decls.append(arena, decl);
        if (scan.steps > STEPS_MAX) return .{};
    }
    var modules: ModuleRoots = .{};
    for (0..scan.tokens.items.len) |at| {
        const bound = scan.binding(at) orelse continue;
        const named = scan.root_of_value(bound.start, scan.value_end(bound.start));
        scan.steps += named.len;
        if (scan.steps > STEPS_MAX) return .{};
        const root = try join_confined_rel(arena, "", named) orelse "";
        const entry = try modules.roots.getOrPut(arena, bound.name);
        if (!entry.found_existing) {
            entry.value_ptr.* = root;
        } else if (!std.mem.eql(u8, entry.value_ptr.*, root)) {
            entry.value_ptr.* = "";
        }
    }
    return modules;
}

/// A `const` or `var`, or an assignment to its `root_source_file`; `root` can be "".
const Decl = struct { name: []const u8, root: []const u8, at: usize };

/// A module name, and the token where the value that it is bound to starts.
const Binding = struct { name: []const u8, start: usize };

const Scan = struct {
    text: [:0]const u8,
    tokens: std.ArrayList(Token) = .empty,
    decls: std.ArrayList(Decl) = .empty,
    /// One lookup of a name adds at most one step for each declaration. `root_of_value`
    /// compares it before each lookup and `parse_scan` after each value.
    steps: u64 = 0,

    fn is(scan: *const Scan, at: usize, tag: Token.Tag) bool {
        return at < scan.tokens.items.len and scan.tokens.items[at].tag == tag;
    }

    fn word(scan: *const Scan, at: usize) []const u8 {
        const loc = scan.tokens.items[at].loc;
        return scan.text[loc.start..loc.end];
    }

    fn is_word(scan: *const Scan, at: usize, wanted: []const u8) bool {
        return scan.is(at, .identifier) and std.mem.eql(u8, scan.word(at), wanted);
    }

    /// The text of a string literal without escapes, else null.
    fn literal(scan: *const Scan, at: usize) ?[]const u8 {
        if (!scan.is(at, .string_literal)) return null;
        const quoted = scan.word(at);
        const text = quoted[1 .. quoted.len - 1];
        return if (std.mem.findScalar(u8, text, '\\') == null) text else null;
    }

    /// The token after the value that starts at `start`.
    fn value_end(scan: *Scan, start: usize) usize {
        var depth: u32 = 0;
        for (scan.tokens.items[start..], start..) |token, at| {
            scan.steps += 1;
            switch (token.tag) {
                .l_paren, .l_brace, .l_bracket => depth += 1,
                .r_paren, .r_brace, .r_bracket => {
                    if (depth == 0) return at;
                    depth -= 1;
                },
                .comma, .semicolon => if (depth == 0) return at,
                else => {},
            }
        }
        return scan.tokens.items.len;
    }

    fn declared(scan: *Scan, at: usize) ?Decl {
        if (scan.is(at, .keyword_const) or scan.is(at, .keyword_var)) {
            if (!scan.is(at + 1, .identifier)) return null;
            var start = at + 2;
            while (!scan.is(start, .equal)) : (start += 1) {
                if (start >= scan.tokens.items.len or scan.is(start, .semicolon)) return null;
                scan.steps += 1;
            }
            start += 1;
            const root = scan.root_of_value(start, scan.value_end(start));
            return .{ .name = scan.word(at + 1), .root = root, .at = at };
        }
        if (scan.is(at, .identifier) and scan.is(at + 1, .period) and
            scan.is_word(at + 2, "root_source_file") and scan.is(at + 3, .equal))
        {
            return .{ .name = scan.word(at), .root = scan.path_call(at + 4), .at = at };
        }
        return null;
    }

    fn binding(scan: *const Scan, at: usize) ?Binding {
        if (scan.is_word(at, "addModule") or scan.is_word(at, "addImport") or
            scan.is_word(at, "addAnonymousImport"))
        {
            if (!scan.is(at + 1, .l_paren) or !scan.is(at + 3, .comma)) return null;
            return .{ .name = scan.literal(at + 2) orelse return null, .start = at + 4 };
        }
        // `.name = "ymui", .module = ymui`
        if (!scan.is_word(at, "name") or !scan.is(at + 1, .equal) or !scan.is(at + 3, .comma) or
            !scan.is_word(at + 5, "module") or !scan.is(at + 6, .equal)) return null;
        return .{ .name = scan.literal(at + 2) orelse return null, .start = at + 7 };
    }

    /// The path of `b.path("...")` at `at`, or "".
    fn path_call(scan: *const Scan, at: usize) []const u8 {
        if (!scan.is(at, .identifier) or !scan.is(at + 1, .period) or
            !scan.is_word(at + 2, "path") or !scan.is(at + 3, .l_paren)) return "";
        return scan.literal(at + 4) orelse "";
    }

    fn root_of_value(scan: *Scan, start: usize, end: usize) []const u8 {
        if (end <= start) return "";
        if (scan.is(end - 1, .identifier)) {
            if (end - start == 1) return scan.root_of_name(scan.word(start), start);
            if (scan.is(end - 2, .period)) return scan.root_of_field(scan.word(end - 1));
            return "";
        }
        scan.steps += end - start;
        var depth: u32 = 0;
        var options: []const u8 = "";
        for (start..end) |at| switch (scan.tokens.items[at].tag) {
            .l_paren, .l_brace, .l_bracket => depth += 1,
            .r_paren, .r_brace, .r_bracket => depth -|= 1,
            .identifier => {
                if (depth > ROOT_DEPTH_MAX) continue;
                if (scan.steps > STEPS_MAX) return "";
                if (scan.is_word(at, "root_source_file") and scan.is(at + 1, .equal) and
                    at >= start + 2 and scan.is(at - 1, .period) and !scan.is(at - 2, .identifier))
                {
                    return scan.path_call(at + 2);
                }
                // `b.createModule(options)` and `b.addModule("name", options)`
                const first = if (scan.is_word(at, "createModule"))
                    at + 2
                else if (scan.is_word(at, "addModule"))
                    at + 4
                else
                    continue;
                if (depth == 0 and scan.is(first, .identifier) and scan.is(first + 1, .r_paren)) {
                    options = scan.root_of_name(scan.word(first), first);
                }
            },
            else => {},
        };
        return options;
    }

    /// The root of the nearest declaration of `name` before `at`.
    fn root_of_name(scan: *Scan, name: []const u8, at: usize) []const u8 {
        var index = scan.decls.items.len;
        while (index > 0) {
            index -= 1;
            scan.steps += 1;
            const decl = scan.decls.items[index];
            if (decl.at < at and std.mem.eql(u8, decl.name, name)) return decl.root;
        }
        return "";
    }

    /// `shared.client` is the module that a function returned: the root of the variables with
    /// the name of the field, when they agree.
    fn root_of_field(scan: *Scan, name: []const u8) []const u8 {
        scan.steps += scan.decls.items.len;
        var root: []const u8 = "";
        for (scan.decls.items) |decl| {
            if (decl.root.len == 0 or !std.mem.eql(u8, decl.name, name)) continue;
            if (root.len > 0 and !std.mem.eql(u8, root, decl.root)) return "";
            root = decl.root;
        }
        return root;
    }
};

test "module roots: literal roots by name, and none for a name with two or a hidden one" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const modules = try parse(arena_state.allocator(),
        \\pub fn build(b: *std.Build) void {
        \\    var server_options: std.Build.Module.CreateOptions = .{
        \\        .root_source_file = b.path("server/src/root.zig"),
        \\    };
        \\    _ = b.addModule("server", server_options);
        \\    const ymui = b.createModule(.{
        \\        .imports = &.{.{ .name = "version", .module = b.createModule(.{
        \\            .root_source_file = b.path("shared/Version.zig"),
        \\        }) }},
        \\        .root_source_file = b.path("ui/ymui/root.zig"),
        \\    });
        \\    // app.addImport("comment", ymui);
        \\    app.addImport("ymui", ymui);
        \\    app.addImport("client", shared.client);
        \\    app.addImport("options", options.createModule());
        \\    one.addImport("png", ymui);
        \\    two.addImport("png", b.dependency("png", .{}).module("png"));
        \\}
        \\fn shared_modules(b: *std.Build) Shared {
        \\    const client = b.addModule("wire", .{
        \\        .root_source_file = b.path("ui/client/root.zig"),
        \\    });
        \\    return .{ .client = client };
        \\}
    );
    const cases = [_][2][]const u8{
        .{ "server", "server/src/root.zig" }, .{ "ymui", "ui/ymui/root.zig" },
        .{ "version", "shared/Version.zig" }, .{ "client", "ui/client/root.zig" },
        .{ "wire", "ui/client/root.zig" },    .{ "options", "" },
        .{ "png", "" },                       .{ "comment", "" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case[1], modules.root_of(case[0]));
}

test "module roots: a build file that costs too many steps names no module" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const late =
        \\;
        \\app.addImport("late", b.createModule(.{ .root_source_file = b.path("late.zig") }));
    ;
    // Each `const` reads to the end of the run: the cost is the square of the count.
    var chain: std.ArrayList(u8) = .empty;
    for (0..8_000) |_| try chain.appendSlice(arena, "const a ");
    // One value with many calls, and each call reads all the declarations.
    var calls: std.ArrayList(u8) = .empty;
    for (0..8_000) |_| try calls.appendSlice(arena, "var a=0;");
    try calls.appendSlice(arena, "var q=");
    for (0..8_000) |_| try calls.appendSlice(arena, "createModule(x)");
    // One long path that many names copy.
    var copies: std.ArrayList(u8) = .empty;
    try copies.appendSlice(arena, "const a = b.createModule(.{ .root_source_file = b.path(\"");
    try copies.appendNTimes(arena, 'p', 100_000);
    try copies.appendSlice(arena, "\") });");
    for (0..200) |_| try copies.appendSlice(arena, "app.addImport(\"p\", a);");
    for ([_]*std.ArrayList(u8){ &chain, &calls, &copies }) |source| {
        try source.appendSlice(arena, late);
        var scan: Scan = .{ .text = try arena.dupeSentinel(u8, source.items, 0) };
        const modules = try parse_scan(arena, &scan);
        try std.testing.expectEqualStrings("", modules.root_of("late"));
        try std.testing.expect(scan.steps <= STEPS_MAX + source.items.len);
    }
}
