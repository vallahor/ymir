//! Schemas at the model boundary. Harness and script contracts remain separate.
const std = @import("std");
const prompt_texts = @import("../prompts/texts.zig");
const ToolSchema = @import("../providers/types.zig").ToolSchema;
const Kind = @import("../harness/catalog.zig").Kind;

pub fn harness(kind: Kind) ToolSchema {
    return HARNESS.get(kind);
}

/// The edit tool as the outcome pieces give it: `near` adds the near=LINE line and field,
/// `staged` the line about an edits item written against the original file.
pub fn edit(near: bool, staged: bool) ToolSchema {
    return EDIT[@intFromBool(near)][@intFromBool(staged)];
} // reference: src/agent_core/edit_near_test.odin:10
test "model tools: near adds two fields and extends the edit description" {
    const near = edit(true, false);
    try std.testing.expectEqual(
        2,
        std.mem.count(u8, near.schema, "\"near\":{\"type\":\"integer\""),
    );
    try std.testing.expectEqualStrings(
        "Edit exact text; each old must match once. Batch edits[]." ++
            " near=LINE picks the match closest to that line.",
        near.description,
    );
}

const EDIT_TEXT = prompt_texts.embedded(.tools, .edit);
const EDIT_NEAR = prompt_texts.embedded(.tools, .edit_near);
const EDIT_STAGED = prompt_texts.embedded(.tools, .edit_staged);
const NEAR_FIELD = "\"near\":{\"type\":\"integer\",\"description\":\"line of the wanted match " ++
    "when old repeats\"},";

fn edit_schema(comptime near: []const u8) []const u8 {
    const texts = "\"old\":{\"type\":\"string\"},\"new\":{\"type\":\"string\"}}";
    return "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}," ++
        "\"edits\":{\"type\":\"array\",\"items\":{\"type\":\"object\",\"properties\":{" ++
        near ++ texts ++ ",\"required\":[\"old\",\"new\"]}}," ++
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

pub const Extra = enum { check };

pub fn extra(kind: Extra) ToolSchema {
    return EXTRA.get(kind);
}

const HARNESS = std.EnumArray(Kind, ToolSchema).init(.{
    .read = .{
        .name = "read",
        .description = prompt_texts.embedded(.tools, .read),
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
        .description = prompt_texts.embedded(.tools, .write),
        .schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"str" ++
            "ing\"},\"content\":{\"type\":\"string\"},\"append\":{\"type\"" ++
            ":\"string\"}},\"required\":[\"path\"]}",
    },
    // The default outcome pieces have near and staged.
    .edit = EDIT[1][1],
    .powershell = @import("../harness/catalog.zig").schemas_for(.v7)[@backingInt(Kind.bash)],
    .bash = .{
        .name = "bash",
        .description = prompt_texts.embedded(.tools, .bash),
        .schema = "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"" ++
            "string\"},\"timeout\":{\"type\":\"number\"},\"background\":" ++
            "{\"type\":\"boolean\"},\"job\":{\"type\":\"string\"},\"status" ++
            "_only\":{\"type\":\"boolean\"},\"wait\":{\"type\":\"number\"}" ++
            ",\"kill\":{\"type\":\"boolean\"}}}",
    },
    .grep = .{
        .name = "grep",
        .description = prompt_texts.embedded(.tools, .grep),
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
        .description = prompt_texts.embedded(.tools, .find),
        .schema = "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"" ++
            "string\"},\"path\":{\"type\":\"string\"},\"limit\":{\"type\":" ++
            "\"integer\",\"minimum\":1,\"maximum\":4294967295,\"descri" ++
            "ption\":\"Maximum files (default 1000).\"}},\"required" ++
            "\":[\"pattern\"]}",
    },
    .ls = .{
        .name = "ls",
        .description = prompt_texts.embedded(.tools, .ls),
        .schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"str" ++
            "ing\"}}}",
    },
});

const EXTRA = std.EnumArray(Extra, ToolSchema).init(.{
    .check = .{
        .name = "check",
        .description = prompt_texts.embedded(.tools, .check),
        .schema = "{\"type\":\"object\",\"properties\":{\"paths\":{\"type\":\"ar" ++
            "ray\",\"items\":{\"type\":\"string\"},\"description\":\"file" ++
            "s/folders; empty = uncommitted changes\"}}}",
    },
});
