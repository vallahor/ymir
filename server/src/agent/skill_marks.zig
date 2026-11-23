//! The hidden session row kinds used by skill selection and the provider view.
const std = @import("std");

pub const Kind = enum {
    @"ymir-skill",
    @"ymir-skill-off",
    @"ymir-skill-select",
    @"ymir-skill-deselect",
    @"ymir-skill-drop",

    pub fn read(text: []const u8) ?Kind {
        return std.meta.stringToEnum(Kind, text);
    }
};
