//! Trace possible script inputs backwards from shell stages. Keep separate input and
//! output nodes for groups: a child's output cannot feed a sibling after a separator.
const std = @import("std");
const bash = @import("bash.zig");
const shell_tokens = @import("shell_tokens.zig");

const Error = std.mem.Allocator.Error || error{FlowLimit};
const TOKENS_MAX = 8192;
const DEPTH_MAX = shell_tokens.DEPTH_MAX;
const Node = enum(u32) { none = std.math.maxInt(u32), _ };
const Link = enum(u32) { none = std.math.maxInt(u32), _ };
const Ports = struct { input: Node = .none, output: Node = .none };
const Frame = struct {
    enclosing: Ports = .{},
    stage: Ports = .{},
    upstream: Node = .none,
    words_start: u32,
    process_arg: bool = false,
    redirected: bool = false,
    persistent_input: Node = .none,
};

const Graph = struct {
    tokens: []const shell_tokens.Token,
    computed_command: bool = false,
    functions: std.StringHashMapUnmanaged(void) = .empty,
    words: std.ArrayList(u32) = .empty,
    argv: std.ArrayList([]const u8) = .empty,
    context: bash.Context,
    heads: std.ArrayList(Link) = .empty,
    edges: std.MultiArrayList(struct { source: Node, next: Link }) = .empty,
    sinks: std.ArrayList(Node) = .empty,
    dynamic: std.ArrayList(Node) = .empty,

    fn node(graph: *Graph, arena: std.mem.Allocator) Error!Node {
        const id: Node = @fromBackingInt(@intCast(graph.heads.items.len));
        try graph.heads.append(arena, .none);
        return id;
    }

    fn connect(graph: *Graph, arena: std.mem.Allocator, source: Node, dest: Node) Error!void {
        if (source == .none or dest == .none) return;
        const head = &graph.heads.items[@backingInt(dest)];
        const link: Link = @fromBackingInt(@intCast(graph.edges.len));
        try graph.edges.append(arena, .{ .source = source, .next = head.* });
        head.* = link;
    }

    fn stage(graph: *Graph, arena: std.mem.Allocator, frame: *Frame) Error!Ports {
        if (frame.stage.input != .none) return frame.stage;
        const ports: Ports = .{ .input = try graph.node(arena), .output = try graph.node(arena) };
        try graph.connect(arena, ports.input, ports.output);
        try graph.connect(arena, frame.upstream, ports.input);
        try graph.connect(arena, frame.persistent_input, ports.input);
        try graph.connect(arena, frame.enclosing.input, ports.input);
        try graph.connect(arena, ports.output, frame.enclosing.output);
        frame.upstream = .none;
        frame.stage = ports;
        return ports;
    }

    fn finish(
        graph: *Graph,
        arena: std.mem.Allocator,
        frame: *Frame,
    ) Error!void {
        const indices = graph.words.items[frame.words_start..];
        defer graph.words.shrinkRetainingCapacity(frame.words_start);
        defer frame.stage = .{};
        defer frame.process_arg = false;
        defer frame.redirected = false;
        if (indices.len == 0) return;
        try graph.argv.resize(arena, indices.len);
        const argv = graph.argv.items;
        for (indices, argv) |index, *arg| {
            const token = graph.tokens[index];
            // command_head skips reserved words and wrappers. Neither a quoted keyword
            // nor a locally defined command should be skipped as a prefix.
            arg.* = if (token.flow == .literal_keyword or graph.functions.contains(token.word))
                ""
            else
                token.word;
        }
        const head = try bash.command_head(arena, argv);
        if (head.lookup) return;
        for (indices, argv) |index, *arg| arg.* = graph.tokens[index].word;
        // Keep every possible descriptor input: a later command may duplicate one onto fd 0.
        if (head.bare_exec and frame.redirected) frame.persistent_input = frame.stage.input;
        // env's split string names another command. Do not exclude a possible reader.
        if (head.split == null) {
            if (head.at == argv.len) return;
            // A substitution can produce the command itself, not just feed its stdin.
            if (substituted_input(graph.tokens[indices[head.at]])) graph.computed_command = true;
            if (graph.functions.contains(argv[head.at])) {
                try graph.sinks.append(arena, frame.stage.input);
                return;
            }
            const program = bash.Program.of(bash.basename(argv[head.at])) orelse return;
            const args = argv[head.at + 1 ..];
            const path: ?[]const u8 = switch (program) {
                .eval => script: {
                    for (indices[head.at + 1 ..]) |index| {
                        if (substituted_input(graph.tokens[index])) graph.computed_command = true;
                    }
                    break :script null;
                },
                .source, .@"." => path: {
                    const at: usize = @intFromBool(args.len > 0 and std.mem.eql(u8, args[0], "--"));
                    if (at == args.len and !frame.process_arg) return;
                    break :path if (at < args.len) args[at] else null;
                },
                .sh, .bash, .zsh, .dash, .ksh => switch (bash.shell_input(args)) {
                    .stdin => null,
                    .operand => |operand| operand,
                    .command => |c| path: {
                        if (c.operand == null and !frame.process_arg) return;
                        break :path c.operand;
                    },
                },
                else => return,
            };
            if (path) |operand| {
                if (!frame.process_arg and !try bash.is_stdin_path(arena, graph.context, operand)) {
                    return;
                }
            }
        }
        try graph.sinks.append(arena, frame.stage.input);
    }

    /// Prove a literal, data-only command. Leave compound or incomplete syntax to the
    /// normal shell walk, but never use it as proof that a here-doc is data.
    fn substitution_reads(
        graph: *const Graph,
        arena: std.mem.Allocator,
        text: []const u8,
        token: shell_tokens.Token,
    ) Error!bool {
        const body = switch (token.substitution) {
            .none => return false,
            .unknown => return true,
            .body => |span| std.mem.trim(u8, text[span.start..span.end], " \t"),
        };
        const file = body.len > 0 and body[0] == '<';
        const command = if (file) body[1..] else body;
        // This subset needs neither quoting nor expansion. In particular a glob, variable,
        // nested substitution, or malformed quote cannot masquerade as a literal head.
        for (command) |byte| switch (byte) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '/', '.', ':', '+', '%', ' ', '\t' => {},
            else => return true,
        };
        var it = std.mem.tokenizeAny(u8, command, " \t");
        if (file) {
            const path = it.next() orelse return true;
            return it.next() != null or try bash.is_stdin_path(arena, graph.context, path);
        }
        var argv: std.ArrayList([]const u8) = .empty;
        while (it.next()) |word| {
            if (argv.items.len == bash.WORDS_MAX) return error.FlowLimit;
            // A local function can shadow the head or any of the wrappers before it.
            if (graph.functions.contains(word)) return true;
            try argv.append(arena, word);
        }
        const head = try bash.command_head(arena, argv.items);
        if (head.at == argv.items.len or head.split != null) return true;
        // command_head also skips shell keywords. Only literal wrappers prove a simple
        // invocation; never infer a harmless head from a partial compound or option list.
        for (argv.items[0..head.at]) |prefix| {
            const wrapper = bash.Program.of(bash.basename(prefix)) orelse return true;
            if (!wrapper.is_wrapper()) return true;
        }
        const Data = enum { pwd, date, git, echo, printf };
        const data = std.meta.stringToEnum(Data, argv.items[head.at]) orelse return true;
        const args = argv.items[head.at + 1 ..];
        // A git alias or subcommand can start another program. Only rev-parse is data here.
        if (data == .git) {
            const Query = enum { @"rev-parse" };
            if (args.len == 0 or std.meta.stringToEnum(Query, args[0]) == null) return true;
        }
        for (args) |arg| {
            if (try bash.is_stdin_path(arena, graph.context, arg)) return true;
        }
        return false;
    }

    fn reachable(graph: *Graph, arena: std.mem.Allocator) Error![]const bool {
        const seen = try arena.alloc(bool, graph.heads.items.len);
        @memset(seen, false);
        const edges = graph.edges.slice();
        while (graph.sinks.pop()) |dest| {
            const index = @backingInt(dest);
            if (seen[index]) continue;
            seen[index] = true;
            var link = graph.heads.items[index];
            while (link != .none) {
                const at = @backingInt(link);
                try graph.sinks.append(arena, edges.items(.source)[at]);
                link = edges.items(.next)[at];
            }
        }
        return seen;
    }
};

/// The output is not static script text if an active substitution can contain a here-input.
fn substituted_input(token: shell_tokens.Token) bool {
    return token.substitution != .none and std.mem.find(u8, token.word, "<<") != null;
}

fn redirect(op: shell_tokens.Op) bool {
    return switch (op) {
        .read,
        .write,
        .append,
        .clobber,
        .write_all,
        .append_all,
        .write_dup,
        .read_dup,
        .read_write,
        .heredoc,
        .heredoc_tabs,
        .herestring,
        => true,
        else => false,
    };
}

pub const Plan = struct {
    tokens: []const shell_tokens.Token,
    owned: []const bool = &.{},
    unknown: bool = false,

    /// The key is the byte offset of the redirect operator, not the offset of its body.
    pub fn reads(plan: Plan, redirect_start: u32) bool {
        return redirect_start < plan.owned.len and plan.owned[redirect_start];
    }

    /// Lock if computed process output or an expanded here-string can supply a shell script.
    pub fn unresolved(plan: Plan) bool {
        return plan.unknown;
    }

    pub fn build(arena: std.mem.Allocator, context: bash.Context, text: []const u8) Error!Plan {
        if (text.len > bash.COMMAND_BYTES_MAX) return error.FlowLimit;
        const tokens = try shell_tokens.lex(arena, text);
        for (tokens) |token| switch (token.op) {
            .heredoc, .heredoc_tabs, .herestring, .process_in, .process_out => break,
            .word => if (substituted_input(token)) break,
            else => {},
        } else return .{ .tokens = tokens };
        if (tokens.len > TOKENS_MAX) return error.FlowLimit;

        var graph: Graph = .{ .tokens = tokens, .context = context };
        for (tokens) |token| {
            if (token.flow == .definition) try graph.functions.put(arena, token.word, {});
        }
        var sources: std.MultiArrayList(struct { offset: u32, node: Node }) = .empty;
        var stack: [DEPTH_MAX + 1]Frame = undefined;
        stack[0] = .{ .words_start = 0 };
        var depth: usize = 0;
        var index: usize = 0;
        while (index < tokens.len) : (index += 1) {
            const token = tokens[index];
            if (token.flow == .syntax or token.flow == .definition) continue;
            const next = if (index + 1 < tokens.len) tokens[index + 1] else null;
            const frame = &stack[depth];
            switch (token.op) {
                .body, .odd_body, .open_body, .comment => {},
                .word => {
                    if (next) |after| {
                        const adjacent = token.end == after.start and redirect(after.op);
                        if (adjacent and token.bare and
                            std.mem.trimStart(u8, token.word, "0123456789").len == 0) continue;
                    }
                    const ports = try graph.stage(arena, frame);
                    if (try graph.substitution_reads(arena, text, token)) {
                        try graph.sinks.append(arena, ports.input);
                    }
                    if (graph.words.items.len - frame.words_start == bash.WORDS_MAX) {
                        return error.FlowLimit;
                    }
                    try graph.words.append(arena, @intCast(index));
                },
                .newline,
                .semicolon,
                .background,
                .case_end,
                .and_and,
                .or_or,
                .pipe,
                .pipe_all,
                => {
                    if (token.op == .newline and frame.stage.input == .none) continue;
                    frame.upstream = switch (token.op) {
                        .pipe, .pipe_all => frame.stage.output,
                        else => .none,
                    };
                    try graph.finish(arena, frame);
                },
                .open, .group_open, .process_in, .process_out => {
                    if (depth == DEPTH_MAX) return error.FlowLimit;
                    const parent_ports = try graph.stage(arena, frame);
                    const enclosing: Ports = switch (token.op) {
                        .process_in => ports: {
                            const output = try graph.node(arena);
                            try graph.dynamic.append(arena, output);
                            try graph.connect(arena, output, parent_ports.input);
                            frame.process_arg = true;
                            break :ports .{ .output = output };
                        },
                        .process_out => .{ .input = parent_ports.output },
                        else => parent_ports,
                    };
                    depth += 1;
                    std.debug.assert(graph.words.items.len <= TOKENS_MAX);
                    stack[depth] = .{
                        .words_start = @intCast(graph.words.items.len),
                        .enclosing = enclosing,
                    };
                },
                .close, .group_close => {
                    try graph.finish(arena, frame);
                    if (depth > 0) depth -= 1;
                },
                else => {
                    std.debug.assert(redirect(token.op));
                    const ports = try graph.stage(arena, frame);
                    const target = if (next != null and next.?.op == .word) next else null;
                    frame.redirected = true;
                    if (target) |word| {
                        index += 1;
                        // A here-doc delimiter is not expanded.
                        if (token.op != .heredoc and token.op != .heredoc_tabs and
                            try graph.substitution_reads(arena, text, word))
                        {
                            try graph.sinks.append(arena, ports.input);
                        }
                    }
                    switch (token.op) {
                        .heredoc, .heredoc_tabs, .herestring => {
                            try sources.append(arena, .{
                                .offset = token.start,
                                .node = ports.input,
                            });
                            if (token.op == .herestring and (target == null or target.?.dynamic)) {
                                try graph.dynamic.append(arena, ports.input);
                            }
                        },
                        else => {},
                    }
                },
            }
        }
        for (0..depth + 1) |index_from_top| {
            try graph.finish(arena, &stack[depth - index_from_top]);
        }
        const seen = try graph.reachable(arena);
        const owned = try arena.alloc(bool, text.len);
        @memset(owned, false);
        const entries = sources.slice();
        for (entries.items(.offset), entries.items(.node)) |offset, node| {
            owned[offset] = seen[@backingInt(node)];
        }
        @import("shell_header.zig").mark(text, tokens, owned);
        const unknown = for (graph.dynamic.items) |node_id| {
            if (seen[@backingInt(node_id)]) break true;
        } else false;
        return .{ .tokens = tokens, .owned = owned, .unknown = unknown or graph.computed_command };
    }
};
