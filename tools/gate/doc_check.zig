//! The doc check: the public docs match the code they describe.
//!
//!   doc_check BIN [ZIG]
//!
//! BIN is the ymir-server binary that runs the docs' Lua blocks. ZIG is the zig binary that
//! builds the C plugin example of docs/plugins.md; without it that build is skipped. Run it from
//! the repository root (`zig build doc_check` does). It fails when:
//! - a doc of the list below is missing, or misses a heading of its outline;
//! - a relative link or an anchor does not resolve;
//! - a code pointer (`path` or `path:symbol`, its first part a folder or file of the repository
//!   root) names a file or symbol that does not exist;
//! - a code block marked to run (```lua run) fails: it runs with `ymir-server script`, with BIN as
//!   arg[1];
//! - the plugin example of docs/plugins.md (```c plugin and ```json plugin) differs from
//!   examples/plugins/hello_c, does not build, or fails tools/plugin_check.zig;
//! - the wire schema has a method, an event or an error kind that docs/wire.md does not list;
//! - a doc uses a forbidden word (the list below);
//! - a cited test (`path` and the test name in quotes) does not exist;
//! - root AGENTS.md exceeds AGENTS_MD_MAX_LINES lines.
//! It warns, and does not fail, on a TODO outside code blocks: a placeholder a maintainer must
//! fill before a release (the report channel of SECURITY.md).
//! Exit 0 when every check holds, 1 when one fails, 2 on a usage error.
const std = @import("std");
const builtin = @import("builtin");
const common = @import("common.zig");
const primitives = @import("primitives.zig");
const safe_root = @import("safe_root");
const Io = std.Io;

pub const Doc = struct {
    path: []const u8,
    headings: []const []const u8,
};

/// The docs and the headings of their outline. Each phase adds its docs here.
pub const DOCS = [_]Doc{
    .{
        .path = "docs/scripts.md",
        .headings = &.{
            "The script entry", "The script library", "Exit codes", "Windows", "Project scripts",
        },
    },
    // Its settings table is compared with the settings table by the test
    // server/src/settings/doc.zig "settings doc: docs/configuration.md matches the table".
    .{ .path = "docs/configuration.md", .headings = &.{ "Layers", "Settings" } },
    .{
        .path = "docs/providers.md",
        .headings = &.{
            "The provider library",              "Normalized types",
            "Wire adapters",                     "Descriptors",
            "Quirks",                            "Host transport",
            "Golden tests",                      "The fake provider",
            "Add an OpenAI-compatible provider",
        },
    },
    .{
        .path = "docs/wire.md",
        .headings = &.{
            "Transport",                       "Framing",
            "Initialize",                      "Methods",
            "Events",                          "Errors",
            "Subscribe, replay and reconnect", "Requests to the user",
            "The x-ymir fields",               "A minimal client",
            "The schema file and the wire id",
        },
    },
    // The chapters written so far; later phases add theirs.
    .{
        .path = "docs/how-ymir-works.md",
        .headings = &.{
            "1. Architecture",              "2. Sessions and events",
            "3. The turn loop",             "4. Codemode and search",
            "5. Payload and prompt cache",  "6. Policy",
            "7. Subagents and the planner", "8. Storage",
        },
    },
    .{
        .path = "docs/architecture/query.md",
        .headings = &.{
            "What query is", "Sources",             "Arguments and operators", "Recovery",
            "Index truth",   "How to add a source", "Open items",
        },
    },
    .{
        .path = "docs/architecture/model-text.md",
        .headings = &.{
            "The rule", "The selection rule", "Measured effects",
            "Per kind", "Gaps",               "Not proven",
        },
    },
    .{
        .path = "docs/security.md",
        .headings = &.{
            "Policy",                      "Rules",            "Layers and the floor",
            "Modes",                       "Asks",             "Scripts",
            "The audit log",               "The policy block", "OS sandbox",
            "Network allowlist and proxy", "Workspace trust",
        },
    },
    .{
        .path = "docs/development.md",
        .headings = &.{
            "Coding rules",
            "Handoff and review",
            "Build, test, and gate",
            "Worktrees and the Zig cache",
        },
    },
    .{
        .path = "docs/testing.md",
        .headings = &.{
            "Decide whether the change needs a test",
            "Put it where the capability is already tested",
            "Test the workflow",
            "Contracts, copy pins, and absence assertions",
            "No invasive test-only code in production",
            "Handoff reporting",
        },
    },
    .{
        .path = "docs/mcp.md",
        .headings = &.{ "Configuration", "Stdio servers", "HTTP servers", "Start and failures" },
    },
    .{
        .path = "docs/plugins.md",
        .headings = &.{
            "What a plugin can add",
            "The C ABI",
            "Lua plugins",
            "Life cycle",
            "Policy",
            "Operations",
            "Provider",
            "Tool",
            "Context",
            "Command",
            "Limit",
            "A minimal example",
            "How to test",
            "Checklist before publishing",
        },
    },
    .{
        .path = "README.md",
        .headings = &.{
            "What it is",    "Install",      "Quick start", "Providers",      "Clients",
            "Configuration", "Security",     "Extending",   "Scripts and CI", "Privacy",
            "How it works",  "Contributing", "Licence",
        },
    },
    .{
        .path = "docs/install.md",
        .headings = &.{
            "Systems",        "The release folder", "Verify the download", "Unsigned binaries",
            "Put it on PATH", "Build from source",  "Updates",             "Uninstall",
        },
    },
    .{
        .path = "docs/quickstart.md",
        .headings = &.{
            "Build",          "Start ymir-tui",          "Choose a provider and a model",
            "A provider key", "The Claude subscription", "No model",
            "The keys",       "The state and the log",   "Stop the host",
        },
    },
    .{
        .path = "docs/privacy.md",
        .headings = &.{ "What is stored where", "What leaves your machine", "How to delete it" },
    },
    .{
        .path = "CONTRIBUTING.md",
        .headings = &.{
            "Before you start",  "Build and test", "Rules", "Commits and pull requests",
            "Security problems",
        },
    },
    .{
        .path = "SECURITY.md",
        .headings = &.{
            "Supported versions",         "Report a problem", "What ymir protects",
            "What ymir does not protect",
        },
    },
    .{
        .path = "THIRD_PARTY.md",
        .headings = &.{
            "Shipped in the binaries or beside them",
            "Flags",
        },
    },
    .{
        .path = "docs/subagents.md",
        .headings = &.{
            "Actors",
            "Start, msg, wait and plan",
            "Recovery and policy of subagents",
        },
    },
    .{
        .path = "docs/backlog.md",
        .headings = &.{
            "User interface",
            "Server",
            "Release and platforms",
            "Tooling and housekeeping",
            "Validation that decides done",
        },
    },
    .{
        .path = "docs/titan/architecture.md",
        .headings = &.{ "Layers", "TUI and GUI from one tree", "Folders for app code" },
    },
    .{
        .path = "docs/titan/levi.md",
        .headings = &.{
            "Style model",
            "Caches",
            "Device-pixel snapping",
            "The zero-allocation invariant",
        },
    },
    .{
        .path = "docs/titan/design-system.md",
        .headings = &.{
            "Tokens",
            "Make a design system",
            "Recipes",
            "Parts and slots",
            "Keyed state",
            "Scoped overrides",
        },
    },
    .{
        .path = "docs/titan/components.md",
        .headings = &.{ "Catalog", "Use a control", "Add a control" },
    },
    .{
        .path = "docs/titan/routes.md",
        .headings = &.{ "The four nodes", "Identity", "Life of a page", "Data", "Tests" },
    },
    .{
        .path = "docs/titan/testing.md",
        .headings = &.{ "Levels", "Windowless harness", "Time", "Oracles" },
    },
    .{
        .path = "docs/titan/performance.md",
        .headings = &.{ "Rules", "Targets", "Measure" },
    },
};

/// Shared forbidden word list (AGENTS.md), defined in tools/gate/common.zig.
const FORBIDDEN = common.FORBIDDEN_WORDS;

/// A Lua block that runs longer than this fails.
const RUN_SECONDS_MAX = 60;
/// The C plugin build that runs longer than this fails.
const BUILD_SECONDS_MAX = 300;
const SCRATCH = ".zig-cache/doc_check";
/// The most lines of one doc.
const LINES_MAX = 1_000_000;
/// Root AGENTS.md loads on every agent turn; keep it a concise pointer index.
pub const AGENTS_MD_PATH = "AGENTS.md";
const AGENTS_MD_MAX_LINES: usize = 55;

pub const PluginLanguage = enum { c, json };

pub const PLUGIN_FILES = std.enums.EnumArray(PluginLanguage, []const u8).init(.{
    .c = "examples/plugins/hello_c/plugin.c",
    .json = "examples/plugins/hello_c/plugin.json",
});

const PluginBlock = struct {
    doc: []const u8,
    line: u32,
    code: []const u8,
};

const Checker = struct {
    arena: std.mem.Allocator,
    io: Io,
    output: common.Output,
    bin: []const u8,
    zig: ?[]const u8,
    /// The plugin check program (tools/plugin_check.zig), given with ZIG.
    plugin_check: ?[]const u8,
    env_config: ?safe_root.IsolatedEnv = null,
    failures: u32 = 0,
    warnings: u32 = 0,
    block_count: u32 = 0,
    /// The heading anchors of each linked doc, read once.
    anchors_of: std.hash_map.String(std.hash_map.String(void)) = .empty,
    plugin_blocks: std.enums.EnumArray(PluginLanguage, ?PluginBlock) = .initFill(null),

    fn fail(c: *Checker, doc: []const u8, line: u32, message: []const u8) !void {
        c.failures += 1;
        try c.output.print("FAIL {s}:{d}: {s}\n", .{ doc, line, message });
    }

    fn warn(c: *Checker, doc: []const u8, line: u32, message: []const u8) !void {
        c.warnings += 1;
        try c.output.print("WARN {s}:{d}: {s}\n", .{ doc, line, message });
    }

    /// The text of a file with "\r\n" as "\n", or the message of the failed read.
    fn read(c: *Checker, path: []const u8) !common.ReadResult {
        return switch (try common.read_file(c.arena, c.io, .cwd(), path)) {
            .ok => |data| .{ .ok = try replace_crlf(c.arena, data) },
            .failed => |why| .{ .failed = why },
        };
    }

    fn read_or_null(c: *Checker, path: []const u8) !?[]u8 {
        return switch (try c.read(path)) {
            .ok => |data| data,
            .failed => null,
        };
    }

    fn anchors(c: *Checker, path: []const u8) !*std.hash_map.String(void) {
        const entry = try c.anchors_of.getOrPut(c.arena, path);
        if (entry.found_existing) return entry.value_ptr;
        entry.value_ptr.* = .empty;
        if (try c.read_or_null(path)) |text| {
            var lines = try split(c.arena, text);
            for (lines.items(.text), lines.items(.fenced)) |line, fenced| {
                if (fenced) continue;
                if (heading(line)) |h| try entry.value_ptr.put(c.arena, try slug(c.arena, h), {});
            }
            lines.deinit(c.arena);
        }
        return entry.value_ptr;
    }

    fn check_link(c: *Checker, doc: []const u8, n: u32, target: []const u8) !void {
        if (is_url(target)) return;
        const hash = std.mem.findScalar(u8, target, '#');
        const file = if (hash) |h| target[0..h] else target;
        const anchor = if (hash) |h| target[h + 1 ..] else "";
        var path = doc;
        if (file.len > 0) {
            path = try common.join(c.arena, &.{ common.dir_name(doc), file });
            if (!common.exists(c.io, .cwd(), path)) {
                return c.fail(doc, n, try c.arena.print(
                    "the link target {s} does not exist",
                    .{target},
                ));
            }
        }
        if (anchor.len > 0 and !std.mem.endsWith(u8, path, ".md")) {
            // A code file has no headings: `#L<n>` names a line, which must exist.
            const text = try c.read_or_null(path) orelse "";
            if (line_anchor_exists(text, anchor)) return;
            return c.fail(doc, n, try c.arena.print(
                "the anchor #{s} is not a line of {s}",
                .{ anchor, path },
            ));
        }
        if (anchor.len > 0 and !(try c.anchors(path)).contains(anchor)) {
            try c.fail(doc, n, try c.arena.print(
                "the anchor #{s} is not a heading of {s}",
                .{ anchor, path },
            ));
        }
    }

    fn line_anchor_exists(text: []const u8, anchor: []const u8) bool {
        if (anchor.len < 2 or anchor[0] != 'L') return false;
        const line = std.fmt.parseInt(u32, anchor[1..], 10) catch return false;
        if (line == 0) return false;
        return line <= count_lines(text);
    }

    fn check_line_cap(
        c: *Checker,
        path: []const u8,
        text: []const u8,
        max_lines: usize,
    ) !void {
        const line_count = count_lines(text);
        if (line_count > max_lines) {
            const line_no: u32 = @intCast(@min(line_count, std.math.maxInt(u32)));
            try c.fail(path, line_no, try c.arena.print(
                "{s} has {d} lines (max {d}); " ++
                    "move operational detail to docs/development.md",
                .{ path, line_count, max_lines },
            ));
        }
    }

    fn check_agents_md_cap(c: *Checker) !void {
        const text = switch (try c.read(AGENTS_MD_PATH)) {
            .ok => |data| data,
            .failed => |why| {
                return c.fail(
                    AGENTS_MD_PATH,
                    0,
                    try c.arena.print("the doc is missing: {s}", .{why}),
                );
            },
        };
        try c.check_line_cap(AGENTS_MD_PATH, text, AGENTS_MD_MAX_LINES);
    }

    fn check_pointer(c: *Checker, doc: []const u8, n: u32, token: []const u8) !void {
        const pointer = match_pointer(token) orelse return;
        // a path whose first part is not in the repository root is an example
        // (`DIR/settings.json`)
        const slash = std.mem.findScalar(u8, pointer.file, '/').?;
        if (slash == 0) return;
        if (!common.exists(c.io, .cwd(), pointer.file[0..slash])) return;
        const text = try c.read_or_null(pointer.file) orelse
            return c.fail(doc, n, try c.arena.print(
                "the code pointer {s} names no file",
                .{token},
            ));
        if (pointer.symbol.len > 0 and !has_word(text, pointer.symbol)) {
            try c.fail(doc, n, try c.arena.print(
                "the code pointer {s}: {s} has no {s}",
                .{ token, pointer.file, pointer.symbol },
            ));
        }
    }

    fn check_test(c: *Checker, doc: []const u8, n: u32, file: []const u8, name: []const u8) !void {
        if (!std.mem.endsWith(u8, file, ".zig")) return;
        const text = try c.read_or_null(file) orelse return c.fail(doc, n, try c.arena.print(
            "the cited test file {s} does not exist",
            .{file},
        ));
        const needle = try c.arena.print("test \"{s}\"", .{name});
        if (std.mem.find(u8, text, needle) == null) {
            try c.fail(doc, n, try c.arena.print("{s} has no test \"{s}\"", .{ file, name }));
        }
    }

    fn run_block(c: *Checker, doc: []const u8, n: u32, code: []const u8) !void {
        c.block_count += 1;
        try Io.Dir.cwd().createDirPath(c.io, SCRATCH);
        const file = try common.join(c.arena, &.{
            SCRATCH,
            try c.arena.print("block_{d}.lua", .{c.block_count}),
        });
        Io.Dir.cwd().writeFile(c.io, .{ .sub_path = file, .data = code }) catch |err| {
            return c.fail(doc, n, try c.arena.print("{s}: {s}", .{ file, @errorName(err) }));
        };
        const r = try common.run_isolated(
            c.arena,
            c.io,
            c.env_config.?,
            &.{ c.bin, "script", file, c.bin },
            .{ .timeout_seconds = RUN_SECONDS_MAX },
        );
        if (!r.ok()) {
            try c.fail(doc, n, try c.arena.print("the Lua block fails: {s}\n{s}{s}", .{
                r.failure orelse "",
                r.stdout,
                r.stderr,
            }));
        }
    }

    fn plugin_block(c: *Checker, doc: []const u8, n: u32, language: []const u8, code: []u8) !void {
        const tag = std.meta.stringToEnum(PluginLanguage, language) orelse return c.fail(
            doc,
            n,
            try c.arena.print("a plugin block is c or json, not {s}", .{language}),
        );
        const file = PLUGIN_FILES.get(tag);
        const same = if (try c.read_or_null(file)) |text| std.mem.eql(u8, text, code) else false;
        if (!same) {
            return c.fail(doc, n, try c.arena.print(
                "the {s} plugin block differs from {s}",
                .{ language, file },
            ));
        }
        c.plugin_blocks.set(tag, .{ .doc = doc, .line = n, .code = code });
    }

    /// Builds the C example with ZIG and runs the plugin check on it. Packages do not load on
    /// Windows yet, so the run there stops after the comparison.
    fn check_plugin_example(c: *Checker) !void {
        const c_block = c.plugin_blocks.get(.c);
        const manifest = c.plugin_blocks.get(.json);
        if (c_block == null and manifest == null) return;
        if (c_block == null or manifest == null) {
            return c.fail("docs/plugins.md", 0, "the plugin example needs a c and a json block");
        }
        const zig = c.zig orelse return;
        const plugin_check = c.plugin_check orelse return;
        if (builtin.os.tag == .windows) return;
        const source = c_block.?;
        const dir = try common.join(c.arena, &.{ SCRATCH, "hello_c" });
        const cwd = Io.Dir.cwd();
        try cwd.createDirPath(c.io, dir);
        const c_path = try common.join(c.arena, &.{ dir, "plugin.c" });
        try cwd.writeFile(c.io, .{ .sub_path = c_path, .data = source.code });
        try cwd.writeFile(c.io, .{
            .sub_path = try common.join(c.arena, &.{ dir, "plugin.json" }),
            .data = manifest.?.code,
        });
        const env_cfg = c.env_config.?;
        const built = try common.run_isolated(c.arena, c.io, env_cfg, &.{
            zig,                                              "cc",
            "-shared",                                        "-fPIC",
            "-std=c11",                                       "-I",
            "sdk/plugin",                                     "-o",
            try common.join(c.arena, &.{ dir, "plugin.so" }), c_path,
        }, .{ .timeout_seconds = BUILD_SECONDS_MAX });
        if (!built.ok()) {
            return c.fail(source.doc, source.line, try c.arena.print(
                "the C plugin does not build: {s}{s}",
                .{ built.failure orelse "", built.stderr },
            ));
        }
        const state_dir = try common.join(c.arena, &.{ env_cfg.root, "hello_c_state" });
        try cwd.deleteTree(c.io, state_dir);
        try cwd.createDirPath(c.io, state_dir);
        const installed = try common.run_isolated(c.arena, c.io, env_cfg, &.{
            c.bin, "plugin", "install", dir, "--state", state_dir,
        }, .{ .timeout_seconds = RUN_SECONDS_MAX });
        if (!installed.ok()) {
            return c.fail(source.doc, source.line, try c.arena.print(
                "the C plugin does not install:\n{s}{s}",
                .{ installed.stdout, installed.stderr },
            ));
        }
        const trusted = try common.run_isolated(c.arena, c.io, env_cfg, &.{
            c.bin, "plugin", "trust", "hello-c", "--state", state_dir,
        }, .{ .timeout_seconds = RUN_SECONDS_MAX });
        if (!trusted.ok()) {
            return c.fail(source.doc, source.line, try c.arena.print(
                "the C plugin cannot be trusted:\n{s}{s}",
                .{ trusted.stdout, trusted.stderr },
            ));
        }
        const r = try common.run_isolated(c.arena, c.io, env_cfg, &.{
            plugin_check,         c.bin,    dir,          "--state",
            state_dir,            "--call", "tool.greet", "--input",
            "{\"name\":\"Ada\"}",
        }, .{ .timeout_seconds = RUN_SECONDS_MAX });
        if (!r.ok()) {
            try c.fail(source.doc, source.line, try c.arena.print(
                "the C plugin fails the plugin check:\n{s}{s}",
                .{ r.stdout, r.stderr },
            ));
        }
    }

    fn check_doc(c: *Checker, d: Doc) !void {
        const text = switch (try c.read(d.path)) {
            .ok => |data| data,
            .failed => |why| {
                return c.fail(d.path, 0, try c.arena.print("the doc is missing: {s}", .{why}));
            },
        };
        const lines = try split(c.arena, text);
        var have: std.hash_map.String(void) = .empty;
        var block: ?Block = null;
        var block_line: u32 = 0;
        var block_language: ?[]const u8 = null;
        for (lines.items(.text), lines.items(.fenced), 1..) |l, fenced, index| {
            const n: u32 = @intCast(index);
            const low = try std.ascii.allocLowerString(c.arena, l);
            for (FORBIDDEN) |w| {
                if (common.find_bounded(low, w, common.is_alnum) != null) {
                    try c.fail(d.path, n, try c.arena.print("the forbidden word \"{s}\"", .{w}));
                }
            }
            if (block) |*b| {
                if (is_fence(l)) {
                    try b.text.append(c.arena, '\n');
                    if (block_language) |language| {
                        try c.plugin_block(d.path, block_line, language, b.text.items);
                    } else {
                        try c.run_block(d.path, block_line, b.text.items);
                    }
                    block = null;
                    block_language = null;
                } else {
                    if (b.lines > 0) try b.text.append(c.arena, '\n');
                    try b.text.appendSlice(c.arena, l);
                    b.lines += 1;
                }
            } else if (is_fence_with(l, "lua run")) {
                block = .{};
                block_line = n;
            } else if (plugin_language(l)) |language| {
                block = .{};
                block_line = n;
                block_language = language;
            } else if (!fenced) {
                if (common.find_bounded(l, "TODO", common.is_alnum) != null) {
                    const trimmed = std.mem.trimStart(u8, l, " \t\n\x0b\x0c\r");
                    const message = try c.arena.print("an open placeholder: {s}", .{trimmed});
                    try c.warn(d.path, n, message);
                }
                if (heading(l)) |h| try have.put(c.arena, h, {});
                try c.check_links(d.path, n, l);
                try c.check_pointers(d.path, n, l);
                try c.check_tests(d.path, n, l);
            }
        }
        if (block != null) try c.fail(d.path, block_line, "the code block has no end");
        for (d.headings) |h| {
            if (!have.contains(h)) {
                try c.fail(d.path, 0, try c.arena.print("the heading \"{s}\" is missing", .{h}));
            }
        }
    }

    /// Each "](TARGET)" of a line, TARGET without spaces and ")".
    fn check_links(c: *Checker, doc: []const u8, n: u32, l: []const u8) !void {
        var i: usize = 0;
        while (i + 1 < l.len) {
            if (l[i] == ']' and l[i + 1] == '(') {
                var j = i + 2;
                while (j < l.len and l[j] != ')' and !common.is_space(l[j])) j += 1;
                if (j > i + 2 and j < l.len and l[j] == ')') {
                    try c.check_link(doc, n, l[i + 2 .. j]);
                    i = j + 1;
                    continue;
                }
            }
            i += 1;
        }
    }

    /// Each "`TOKEN`" of a line.
    fn check_pointers(c: *Checker, doc: []const u8, n: u32, l: []const u8) !void {
        var i: usize = 0;
        while (i < l.len) {
            if (code_span_end(l, i)) |end| {
                try c.check_pointer(doc, n, l[i + 1 .. end]);
                i = end + 1;
            } else {
                i += 1;
            }
        }
    }

    /// Each "`FILE` \"NAME\"" of a line.
    fn check_tests(c: *Checker, doc: []const u8, n: u32, l: []const u8) !void {
        var i: usize = 0;
        while (i < l.len) {
            if (code_span_end(l, i)) |end| {
                var j = end + 1;
                while (j < l.len and common.is_space(l[j])) j += 1;
                if (j > end + 1 and j < l.len and l[j] == '"') {
                    const name_start = j + 1;
                    if (std.mem.findScalarPos(u8, l, name_start, '"')) |close| {
                        if (close > name_start) {
                            try c.check_test(doc, n, l[i + 1 .. end], l[name_start..close]);
                            i = close + 1;
                            continue;
                        }
                    }
                }
            }
            i += 1;
        }
    }

    /// Every method, event and error kind of the wire schema is listed in docs/wire.md as `name`.
    fn check_schema(c: *Checker) !void {
        const doc = "docs/wire.md";
        const text = try c.read_or_null(doc) orelse return;
        const schema_text = try c.read_or_null("docs/api/schema-v1.json") orelse return;
        const schema = try std.json.parseFromSliceLeaky(std.json.Value, c.arena, schema_text, .{});
        for ([_][]const u8{ "x-methods", "x-events", "x-errors" }) |group| {
            var names: std.ArrayList([]const u8) = .empty;
            if (schema == .object) {
                if (schema.object.get(group)) |value| {
                    if (value == .object) {
                        for (value.object.keys()) |name| try names.append(c.arena, name);
                    }
                }
            }
            std.mem.sort([]const u8, names.items, {}, common.less);
            if (names.items.len == 0) {
                try c.fail(doc, 0, try c.arena.print("the wire schema has no {s}", .{group}));
            }
            for (names.items) |name| {
                const needle = try c.arena.print("`{s}`", .{name});
                if (std.mem.find(u8, text, needle) == null) {
                    try c.fail(doc, 0, try c.arena.print(
                        "the wire schema's {s} entry {s} is not listed",
                        .{ group, name },
                    ));
                }
            }
        }
    }
};

/// The lines of an open code block, joined with "\n".
const Block = struct {
    text: std.ArrayList(u8) = .empty,
    lines: u32 = 0,
};

const Line = struct {
    text: []const u8,
    /// Inside a fenced code block, or a fence line.
    fenced: bool,
};

/// Line count matching `wc -l` for newline-terminated text, plus a trailing partial line.
fn count_lines(text: []const u8) usize {
    const newlines = std.mem.countScalar(u8, text, '\n');
    const last_open = text.len > 0 and text[text.len - 1] != '\n';
    return newlines + @intFromBool(last_open);
}

/// The lines of text (each "\n" ends one; the part after the last is a line too), with a flag
/// for the lines inside fenced code blocks.
fn split(arena: std.mem.Allocator, text: []const u8) !std.MultiArrayList(Line) {
    var lines: std.MultiArrayList(Line) = .empty;
    var inside = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        if (lines.len >= LINES_MAX) return error.TooManyLines;
        const fence = is_fence(l);
        try lines.append(arena, .{ .text = l, .fenced = inside or fence });
        if (fence) inside = !inside;
    }
    return lines;
}

fn replace_crlf(arena: std.mem.Allocator, data: []const u8) ![]u8 {
    const out = try arena.alloc(u8, data.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < data.len) : (i += 1) {
        if (data[i] == '\r' and i + 1 < data.len and data[i + 1] == '\n') continue;
        out[n] = data[i];
        n += 1;
    }
    return out[0..n];
}

fn after_spaces(l: []const u8) []const u8 {
    var i: usize = 0;
    while (i < l.len and common.is_space(l[i])) i += 1;
    return l[i..];
}

fn trim_end_spaces(l: []const u8) []const u8 {
    var n = l.len;
    while (n > 0 and common.is_space(l[n - 1])) n -= 1;
    return l[0..n];
}

/// A line that starts with spaces and "```".
pub fn is_fence(l: []const u8) bool {
    return std.mem.startsWith(u8, after_spaces(l), "```");
}

/// A fence line whose info is exactly `info`, with spaces before and after.
fn is_fence_with(l: []const u8, info: []const u8) bool {
    const rest = after_spaces(l);
    if (!std.mem.startsWith(u8, rest, "```")) return false;
    return std.mem.eql(u8, trim_end_spaces(rest[3..]), info);
}

/// The LANGUAGE of a "```LANGUAGE plugin" line (LANGUAGE letters only), or null.
fn plugin_language(l: []const u8) ?[]const u8 {
    const rest = after_spaces(l);
    if (!std.mem.startsWith(u8, rest, "```")) return null;
    const info = rest[3..];
    var i: usize = 0;
    while (i < info.len and std.ascii.isAlphabetic(info[i])) i += 1;
    if (i == 0) return null;
    if (!std.mem.eql(u8, trim_end_spaces(info[i..]), " plugin")) return null;
    return info[0..i];
}

/// The text of a "#... TEXT" heading line without its trailing spaces, or null.
fn heading(l: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < l.len and l[i] == '#') i += 1;
    if (i == 0) return null;
    const start = i;
    while (i < l.len and common.is_space(l[i])) i += 1;
    if (i == start) return null;
    return trim_end_spaces(l[i..]);
}

/// GitHub's anchor of a heading: lower case, punctuation dropped, spaces as "-".
fn slug(arena: std.mem.Allocator, h: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, h.len);
    for (h) |byte| {
        const c = std.ascii.toLower(byte);
        if (common.is_space(c)) {
            out.appendAssumeCapacity('-');
        } else if (common.is_alnum(c) or c == '_' or c == '-') {
            out.appendAssumeCapacity(c);
        }
    }
    return out.items;
}

/// A target that starts with a URL scheme ("https:", "mailto:").
pub fn is_url(target: []const u8) bool {
    if (target.len == 0 or !std.ascii.isAlphabetic(target[0])) return false;
    var i: usize = 1;
    while (i < target.len) : (i += 1) {
        const c = target[i];
        if (c == ':') return true;
        if (!(common.is_alnum(c) or c == '+' or c == '.' or c == '-')) return false;
    }
    return false;
}

/// The index of the first `needle` in `text` that has no `class` byte right before or after.
fn has_word(text: []const u8, name: []const u8) bool {
    return common.find_bounded(text, name, common.is_word) != null;
}

/// The index of the "`" that closes a code span opened at i, or null.
pub fn code_span_end(l: []const u8, i: usize) ?usize {
    if (l[i] != '`' or i + 1 >= l.len or l[i + 1] == '`') return null;
    return std.mem.findScalarPos(u8, l, i + 1, '`');
}

pub const Pointer = struct {
    file: []const u8,
    symbol: []const u8,
};

fn path_byte(c: u8) bool {
    return common.is_word(c) or c == '.' or c == '-';
}

/// A code pointer "DIR/FILE.EXT" or "DIR/FILE.EXT:SYMBOL": DIR of letters, digits, "_", ".",
/// "/" and "-", FILE of the same without "/", EXT of letters, SYMBOL of letters, digits and "_".
/// Where the token splits in more than one way, the longest DIR, then the longest FILE, then the
/// longest EXT wins, so "a/b.zig2" is the file "a/b.zig" and the symbol "2".
pub fn match_pointer(token: []const u8) ?Pointer {
    var dir_max: usize = 0;
    while (dir_max < token.len and (path_byte(token[dir_max]) or token[dir_max] == '/')) {
        dir_max += 1;
    }
    var dir_end = dir_max;
    while (dir_end >= 1) : (dir_end -= 1) {
        if (dir_end >= token.len or token[dir_end] != '/') continue;
        const file_start = dir_end + 1;
        var file_max: usize = 0;
        while (file_start + file_max < token.len and path_byte(token[file_start + file_max])) {
            file_max += 1;
        }
        var file_len = file_max;
        while (file_len >= 1) : (file_len -= 1) {
            const dot = file_start + file_len;
            if (dot >= token.len or token[dot] != '.') continue;
            var ext_max: usize = 0;
            while (dot + 1 + ext_max < token.len and
                std.ascii.isAlphabetic(token[dot + 1 + ext_max]))
            {
                ext_max += 1;
            }
            var ext_len = ext_max;
            while (ext_len >= 1) : (ext_len -= 1) {
                const file_end = dot + 1 + ext_len;
                if (symbol_from(token, file_end)) |symbol_start| {
                    return .{ .file = token[0..file_end], .symbol = token[symbol_start..] };
                }
            }
        }
    }
    return null;
}

/// Where the symbol starts when the rest of the token from `at` is ":"? then symbol bytes.
fn symbol_from(token: []const u8, at: usize) ?usize {
    if (at < token.len and token[at] == ':' and all_word(token[at + 1 ..])) return at + 1;
    if (all_word(token[at..])) return at;
    return null;
}

fn all_word(text: []const u8) bool {
    for (text) |c| {
        if (!common.is_word(c)) return false;
    }
    return true;
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var out_buffer: [4096]u8 = undefined;
    var err_buffer: [1024]u8 = undefined;
    var out_file = Io.File.stdout().writer(io, &out_buffer);
    var err_file = Io.File.stderr().writer(io, &err_buffer);
    const output: common.Output = .{ .out = &out_file.interface, .err = &err_file.interface };

    if (args.len != 2 and args.len != 4) {
        try output.print_err("usage: doc_check BIN [ZIG PLUGIN_CHECK]\n", .{});
        return 2;
    }
    var bin: []const u8 = args[1];
    if (!std.fs.path.isAbsolute(bin)) {
        bin = try common.join(arena, &.{ try std.process.currentPathAlloc(io, arena), bin });
    }
    var isolated = try safe_root.IsolatedRoot.create_private(init.gpa, io);
    defer isolated.deinit(init.gpa, io);
    var extra_env: [1]safe_root.EnvPair = undefined;
    var extra_len: usize = 0;
    const zig_cache = init.environ_map.get("ZIG_GLOBAL_CACHE_DIR") orelse blk: {
        if (try common.user_cache_dir(arena, init.environ_map)) |cache| {
            break :blk try common.join(arena, &.{ cache, "zig" });
        }
        break :blk null;
    };
    if (zig_cache) |dir| {
        extra_env[extra_len] = .{ .name = "ZIG_GLOBAL_CACHE_DIR", .value = dir };
        extra_len += 1;
    }
    var env_cfg = isolated.env();
    env_cfg.extra_env = extra_env[0..extra_len];
    var c: Checker = .{
        .arena = arena,
        .io = io,
        .output = output,
        .bin = bin,
        .zig = if (args.len == 4) args[2] else null,
        .plugin_check = if (args.len == 4) args[3] else null,
        .env_config = env_cfg,
    };
    for (DOCS) |d| try c.check_doc(d);
    try c.check_agents_md_cap();
    try c.check_schema();
    try c.check_plugin_example();
    c.failures += try primitives.check_file(arena, io, output, primitives.DEFAULT_MAP_PATH);
    try Io.Dir.cwd().deleteTree(io, SCRATCH);
    try output.print("doc_check: {d} docs, {d} Lua blocks, {d} failures, {d} warnings\n", .{
        DOCS.len,
        c.block_count,
        c.failures,
        c.warnings,
    });
    return if (c.failures == 0) 0 else 1;
}

test "doc_check: a #L anchor into a code file names an existing line" {
    try std.testing.expect(Checker.line_anchor_exists("a\nb\nc\n", "L3"));
    try std.testing.expect(Checker.line_anchor_exists("a\nb", "L2"));
    try std.testing.expect(!Checker.line_anchor_exists("a\nb\nc\n", "L4"));
    try std.testing.expect(!Checker.line_anchor_exists("a\n", "L0"));
    try std.testing.expect(!Checker.line_anchor_exists("a\n", "Lx"));
    try std.testing.expect(!Checker.line_anchor_exists("a\n", "intro"));
}

test "doc_check: AGENTS.md line cap passes at cap and fails above cap" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqual(@as(usize, 0), count_lines(""));
    try std.testing.expectEqual(@as(usize, 1), count_lines("one"));
    try std.testing.expectEqual(@as(usize, 1), count_lines("one\n"));
    try std.testing.expectEqual(@as(usize, 2), count_lines("one\ntwo"));

    const at_cap = try arena.alloc(u8, AGENTS_MD_MAX_LINES * 2);
    for (0..AGENTS_MD_MAX_LINES) |i| {
        at_cap[i * 2] = 'x';
        at_cap[i * 2 + 1] = '\n';
    }
    const below_cap = at_cap[0 .. (AGENTS_MD_MAX_LINES - 1) * 2];
    const above_cap = try std.mem.concat(arena, u8, &.{ at_cap, "extra\n" });

    var out_buf: Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();
    var err_buf: Io.Writer.Allocating = .init(gpa);
    defer err_buf.deinit();
    var c: Checker = .{
        .arena = arena,
        .io = std.testing.io,
        .output = .{ .out = &out_buf.writer, .err = &err_buf.writer },
        .bin = "",
        .zig = null,
        .plugin_check = null,
    };

    try c.check_line_cap(AGENTS_MD_PATH, below_cap, AGENTS_MD_MAX_LINES);
    try std.testing.expectEqual(@as(u32, 0), c.failures);
    try std.testing.expectEqualStrings("", out_buf.written());

    try c.check_line_cap(AGENTS_MD_PATH, at_cap, AGENTS_MD_MAX_LINES);
    try std.testing.expectEqual(@as(u32, 0), c.failures);
    try std.testing.expectEqualStrings("", out_buf.written());

    try c.check_line_cap(AGENTS_MD_PATH, above_cap, AGENTS_MD_MAX_LINES);
    try std.testing.expectEqual(@as(u32, 1), c.failures);
    const written = out_buf.written();
    try std.testing.expect(std.mem.find(u8, written, "AGENTS.md") != null);
    try std.testing.expect(std.mem.find(u8, written, "56 lines (max 55)") != null);
}
