//! Distinct identities keep a project key out of a session list or a model map.
const std = @import("std");

const Domain = enum {
    project,
    session,
    model,
    theme,
    status,
    skill,
    draft,
    strip,
    tab,
    mic_model,
    language,
};
fn Id(comptime domain: Domain) type {
    return struct {
        pub const identity = domain;
        bytes: []const u8 = "",
        pub fn jsonStringify(self: @This(), out: *std.json.Stringify) !void {
            try out.write(self.bytes);
        }
    };
}
pub const ProjectId = Id(.project);
pub const SessionId = Id(.session);
pub const ModelId = Id(.model);
pub const ThemeId = Id(.theme);
pub const StatusId = Id(.status);
pub const SkillId = Id(.skill);
pub const DraftKey = Id(.draft);
pub const Strip = enum { center_tabs, panel_tabs };
pub const StripKey = struct {
    strip: Strip,
    session: SessionId,

    pub fn write_field(key: StripKey, out: *std.json.Stringify) !void {
        try out.beginObjectFieldRaw();
        try out.writer.print("\"{s}|", .{@tagName(key.strip)});
        try std.json.Stringify.encodeJsonStringChars(key.session.bytes, out.options, out.writer);
        try out.writer.writeByte('"');
        out.endObjectFieldRaw();
    }
};
pub const TabId = union(enum) { subagent: SessionId, panel: Id(.tab) };
pub const MicModelId = Id(.mic_model);
pub const LanguageId = Id(.language);
