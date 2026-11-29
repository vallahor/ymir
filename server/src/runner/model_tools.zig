//! Schemas at the model boundary. Harness and script contracts remain separate.
const std = @import("std");
const ToolSchema = @import("../providers/types.zig").ToolSchema;
const Kind = @import("../harness/catalog.zig").Kind;

pub fn harness(kind: Kind) ToolSchema {
    return HARNESS.get(kind);
}

/// The edit tool as the outcome pieces give it: `near` adds the near=LINE line and field,
/// `staged` the line about an edits item written against the original file.
pub fn edit(near: bool, staged: bool) ToolSchema {
    return EDIT[@intFromBool(near)][@intFromBool(staged)];
}
// reference: src/agent_core/edit_near_test.odin:10
test "model tools: near adds two fields and extends the edit description" {
    const near = edit(true, false);
    try std.testing.expectEqual(
        2,
        std.mem.count(u8, near.schema, "\"near\":{\"type\":\"integer\""),
    );
    try std.testing.expectEqualStrings(
        "Edit exact text; each oldText must match once. Batch edits[]." ++
            " near=LINE picks the match closest to that line.",
        near.description,
    );
}

const EDIT_TEXT = "Edit exact text; each oldText must match once. Batch edits[].";
const EDIT_NEAR = " near=LINE picks the match closest to that line.";
const EDIT_STAGED = " An edits item written against the original file applies there when it " ++
    "overlaps no earlier item.";
const NEAR_FIELD = "\"near\":{\"type\":\"integer\",\"description\":\"line of the wanted match " ++
    "when oldText repeats\"},";

fn edit_schema(comptime near: []const u8) []const u8 {
    const texts = "\"oldText\":{\"type\":\"string\"},\"newText\":{\"type\":\"string\"}}";
    return "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}," ++
        "\"edits\":{\"type\":\"array\",\"items\":{\"type\":\"object\",\"properties\":{" ++
        near ++ texts ++ ",\"required\":[\"oldText\",\"newText\"]}}," ++
        near ++ texts ++ ",\"required\":[\"path\"]}";
}

const EDIT = [2][2]ToolSchema{
    .{
        .{ .name = "edit", .description = EDIT_TEXT, .schema = edit_schema("") },
        .{ .name = "edit", .description = EDIT_TEXT ++ EDIT_STAGED, .schema = edit_schema("") },
    },
    .{
        .{
            .name = "edit",
            .description = EDIT_TEXT ++ EDIT_NEAR,
            .schema = edit_schema(NEAR_FIELD),
        },
        .{
            .name = "edit",
            .description = EDIT_TEXT ++ EDIT_NEAR ++ EDIT_STAGED,
            .schema = edit_schema(NEAR_FIELD),
        },
    },
};

pub const Extra = enum { scout, check, lsp };

pub fn extra(kind: Extra) ToolSchema {
    return EXTRA.get(kind);
}

const HARNESS = std.EnumArray(Kind, ToolSchema).init(.{
    .read = .{
        .name = "read",
        .description = "Read numbered lines (page with offset/limit). symb" ++
            "ol= one definition (part of a name lists matches);" ++
            " symbols=[...] several; outline=true lists definit" ++
            "ions (a folder: per file); kinds filters, body=tru" ++
            "e reads bodies. With symbol=: skeleton=true elides" ++
            " child bodies; callees/callers=true list what it c" ++
            "alls and what calls it. A missing file with symbol" ++
            "(s) searches its directory, then the project; repo" ++
            "rts the missing path and actual matches.",
        .schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"str" ++
            "ing\",\"description\":\"file or folder\"},\"symbol\":{\"ty" ++
            "pe\":\"string\",\"description\":\"Foo or Parent.Foo\"},\"s" ++
            "ymbols\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}" ++
            ",\"outline\":{\"type\":\"boolean\"},\"region\":{\"type\":\"in" ++
            "teger\",\"description\":\"line N: the definition holdi" ++
            "ng it\"},\"offset\":{\"type\":\"integer\",\"description\":\"" ++
            "1-based\"},\"limit\":{\"type\":\"integer\"},\"kinds\":{\"typ" ++
            "e\":\"array\",\"items\":{\"type\":\"string\"},\"description\"" ++
            ":\"function, ...\"},\"body\":{\"type\":\"boolean\"},\"skele" ++
            "ton\":{\"type\":\"boolean\"},\"callees\":{\"type\":\"boolean" ++
            "\"},\"callers\":{\"type\":\"boolean\"},\"full\":{\"type\":\"bo" ++
            "olean\",\"description\":\"a file over 32 KB: lines, no" ++
            "t outline\"}},\"required\":[\"path\"]}",
    },
    .write = .{
        .name = "write",
        .description = "Create or overwrite a file with the whole content.",
        .schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"str" ++
            "ing\"},\"content\":{\"type\":\"string\"}},\"required\":[\"pa" ++
            "th\",\"content\"]}",
    },
    // The default outcome pieces have near and staged.
    .edit = EDIT[1][1],
    .powershell = @import("../harness/catalog.zig").schemas_for(.v7)[@backingInt(Kind.bash)],
    .bash = .{
        .name = "bash",
        .description = "Run bash -c in the project; capped output, timeout" ++
            " in seconds (default 120). background=true returns" ++
            " a job id at once; job=ID gives its state and outp" ++
            "ut tail (status_only=true requires job and omits o" ++
            "utput reads/fields; kill=true still cancels), wait" ++
            "=N waits up to N s for its end, kill=true ends it." ++
            " Jobs end with the session or a stop.",
        .schema = "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"" ++
            "string\"},\"timeout\":{\"type\":\"number\"},\"background\":" ++
            "{\"type\":\"boolean\"},\"job\":{\"type\":\"string\"},\"status" ++
            "_only\":{\"type\":\"boolean\"},\"wait\":{\"type\":\"number\"}" ++
            ",\"kill\":{\"type\":\"boolean\"}}}",
    },
    .grep = .{
        .name = "grep",
        .description = "Regex search of file contents; skips hidden, ignor" ++
            "ed and binary files. Paths are relative to the wor" ++
            "king folder (absolute outside it). The text: a sum" ++
            "mary, then the hits per file (line, role: def/call" ++
            "/ref..., enclosing definition); expand=\"none\" give" ++
            "s path:line:text lines, expand=\"definition\" adds s" ++
            "ignatures, body=true reads the definitions.",
        .schema = "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"" ++
            "string\"},\"path\":{\"type\":\"string\"},\"glob\":{\"type\":\"" ++
            "string\"},\"ignoreCase\":{\"type\":\"boolean\"},\"literal\"" ++
            ":{\"type\":\"boolean\",\"description\":\"plain text, not " ++
            "regex\"},\"context\":{\"type\":\"integer\",\"minimum\":0,\"m" ++
            "aximum\":4294967295,\"description\":\"lines around eac" ++
            "h match (0)\"},\"limit\":{\"type\":\"integer\",\"minimum\":" ++
            "1,\"maximum\":4294967295,\"description\":\"max output l" ++
            "ines (100)\"},\"expand\":{\"type\":\"string\",\"enum\":[\"de" ++
            "finition\",\"none\"]},\"body\":{\"type\":\"boolean\"}},\"req" ++
            "uired\":[\"pattern\"]}",
    },
    .find = .{
        .name = "find",
        .description = "Find files by glob pattern. Skips hidden and ignor" ++
            "ed files the glob does not name. Per folder: \"dir/" ++
            "\"[n]: a,b (dir+name: a path).",
        .schema = "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"" ++
            "string\"},\"path\":{\"type\":\"string\"},\"limit\":{\"type\":" ++
            "\"integer\",\"minimum\":1,\"maximum\":4294967295,\"descri" ++
            "ption\":\"Maximum files (default 1000).\"}},\"required" ++
            "\":[\"pattern\"]}",
    },
    .ls = .{
        .name = "ls",
        .description = "List a directory.",
        .schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"str" ++
            "ing\"}}}",
    },
});

const EXTRA = std.EnumArray(Extra, ToolSchema).init(.{
    .scout = .{
        .name = "scout",
        .description = "Named id/op queries. Nothing known yet: path=\".\" f" ++
            "irst. run saves an investigation_id; expand={resul" ++
            "t_id,targets,op}; recall=\"s3-ab\" reprints a result" ++
            ". IDs are session-local; structured=true gives dat" ++
            "a. signature('scout'): ops, recipes.",
        .schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"str" ++
            "ing\"},\"paths\":{\"type\":\"array\",\"items\":{\"type\":\"str" ++
            "ing\"}},\"queries\":{\"type\":\"array\",\"items\":{\"type\":\"" ++
            "object\"}},\"view\":{\"enum\":[\"compact\",\"full\"]},\"inve" ++
            "stigation_id\":{\"type\":\"string\"},\"run\":{\"type\":\"arr" ++
            "ay\",\"items\":{\"type\":\"string\"}},\"expand\":{\"type\":\"o" ++
            "bject\"},\"recall\":{\"type\":\"string\"},\"pattern\":{\"typ" ++
            "e\":\"string\"},\"symbol\":{\"type\":\"string\"},\"watch\":{\"" ++
            "type\":\"boolean\"}}}",
    },
    .check = .{
        .name = "check",
        .description = "Check edited code before builds/tests: compiler/ty" ++
            "pe/lint diagnostics, no tests. paths selects files" ++
            "/folders; empty checks changes since the last comm" ++
            "it.",
        .schema = "{\"type\":\"object\",\"properties\":{\"paths\":{\"type\":\"ar" ++
            "ray\",\"items\":{\"type\":\"string\"},\"description\":\"file" ++
            "s/folders; empty = uncommitted changes\"}}}",
    },
    .lsp = .{
        .name = "lsp",
        .description = "Navigate before reading or editing: definition (do" ++
            "cs, body at path:line), references (callers, uses)" ++
            ", hover (types, docs), symbols (outline of path, o" ++
            "r query search).",
        .schema = "{\"type\":\"object\",\"required\":[\"action\"],\"properties" ++
            "\":{\"action\":{\"type\":\"string\",\"enum\":[\"definition\"," ++
            "\"references\",\"hover\",\"symbols\",\"diagnostics\"]},\"pa" ++
            "th\":{\"type\":\"string\"},\"line\":{\"type\":\"integer\",\"de" ++
            "scription\":\"1-based (default: symbol's line)\"},\"sy" ++
            "mbol\":{\"type\":\"string\"},\"column\":{\"type\":\"integer\"" ++
            ",\"description\":\"1-based, without symbol\"},\"query\":" ++
            "{\"type\":\"string\",\"description\":\"symbols: project s" ++
            "earch\"},\"server\":{\"type\":\"string\",\"description\":\"w" ++
            "hen a result asks\"}}}",
    },
});
