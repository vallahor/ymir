//! Leaf JSON serializers for provider message blocks shared by agent transcripts and plugin hooks.
//! Kept free of agent/runner/codemode imports so provider leaf test roots stay isolated.

const std = @import("std");
const types = @import("types.zig");
const codec = @import("../wire/codec.zig");
const scan = @import("../wire/scan.zig");

const Writer = std.Io.Writer;
const Block = types.Block;

pub fn write_block(w: *Writer, block: Block) Writer.Error!void {
    switch (block) {
        .text => |text| try write_text(w, text),
        .skill_text => |skill| {
            try w.writeAll("{\"type\":\"text\",\"text\":");
            try codec.write_string(w, skill.text);
            try w.writeAll(",\"ymirSkillAction\":");
            try codec.write_string(w, @tagName(skill.provenance.action));
            try w.writeAll(",\"ymirSkillName\":");
            try codec.write_string(w, skill.provenance.name);
            try w.writeByte('}');
        },
        .image => |image| try write_image(w, image),
        .thinking => |thinking| {
            try w.writeAll("{\"type\":\"thinking\",\"thinking\":");
            try codec.write_string(w, thinking.text);
            if (thinking.signature.len > 0) {
                try w.writeAll(",\"thinkingSignature\":");
                try codec.write_string(w, thinking.signature);
            }
            try w.writeByte('}');
        },
        .redacted_thinking => |data| {
            try w.writeAll("{\"type\":\"thinking\",\"thinking\":\"\",\"redacted\":");
            try codec.write_string(w, data);
            try w.writeByte('}');
        },
        .tool_call => |call| {
            try w.writeAll("{\"type\":\"toolCall\",\"id\":");
            try codec.write_string(w, call.id);
            try w.writeAll(",\"name\":");
            try codec.write_string(w, call.name);
            try w.writeAll(",\"arguments\":");
            try write_args(w, call.args_json);
            try w.writeByte('}');
        },
        // The callers write each result as a row of its own.
        .tool_result => unreachable,
        .tool_addition => |tool| {
            try w.writeAll("{\"type\":\"toolAddition\",\"name\":");
            try codec.write_string(w, tool.name);
            try w.writeAll(",\"description\":");
            try codec.write_string(w, tool.description);
            try w.writeAll(",\"schema\":");
            try codec.write_string(w, tool.schema);
            try w.writeByte('}');
        },
        .tool_removal => |name| {
            try w.writeAll("{\"type\":\"toolRemoval\",\"name\":");
            try codec.write_string(w, name);
            try w.writeByte('}');
        },
        .compaction => |comp| {
            try w.writeAll("{\"type\":\"compaction\",\"content\":");
            try codec.write_string(w, comp.content);
            try w.writeAll(",\"signature\":");
            try codec.write_string(w, comp.signature);
            try w.writeByte('}');
        },
    }
}

pub fn write_text(w: *Writer, text: []const u8) Writer.Error!void {
    try w.writeAll("{\"type\":\"text\",\"text\":");
    try codec.write_string(w, text);
    try w.writeByte('}');
}

pub fn write_image(w: *Writer, image: types.Image) Writer.Error!void {
    try w.writeAll("{\"type\":\"image\",\"data\":");
    try codec.write_string(w, image.data);
    try w.writeAll(",\"mimeType\":");
    try codec.write_string(w, image.media_type);
    if (image.label.len > 0) {
        try w.writeAll(",\"label\":");
        try codec.write_string(w, image.label);
    }
    try w.writeByte('}');
}

/// An object goes as it is, so the load gives the same bytes back (the request after a
/// restart is byte-equal); any other text goes as a JSON string.
pub fn write_args(w: *Writer, args: []const u8) Writer.Error!void {
    if (is_object(args)) return w.writeAll(args);
    try codec.write_string(w, args);
}

pub fn is_object(text: []const u8) bool {
    if (text.len == 0 or text[0] != '{') return false;
    const end = scan.value_end(text, 0) catch return false;
    return end == text.len;
}
