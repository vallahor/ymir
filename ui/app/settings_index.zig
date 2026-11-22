//! The navigation catalog contains only locations with editable fields in the live schema.
//! Row locations refer to schema entries, not copies of their effective values or write scopes.
const std = @import("std");
const ymui = @import("ymui");
const schema_file = @import("schema.zig");
const Schema = schema_file.Schema;

pub const Group = enum { Agent, Environment };

pub const Page = enum(u8) {
    models,
    access,
    tools,
    appearance,
    advanced,

    pub fn title(page: Page) []const u8 {
        return switch (page) {
            .models => "Models",
            .access => "Access",
            .tools => "Tools",
            .appearance => "Appearance",
            .advanced => "Advanced",
        };
    }

    pub fn icon(page: Page) ymui.command.Icon {
        return switch (page) {
            .models => .message_square,
            .access => .check,
            .tools => .tree,
            .appearance => .eye,
            .advanced => .oct_gear,
        };
    }

    pub fn group(page: Page) Group {
        return switch (page) {
            .models, .access, .tools => .Agent,
            .appearance, .advanced => .Environment,
        };
    }
};

const Section = enum(u8) {
    inference,
    reasoning,
    permissions,
    isolation,
    invocation,
    files,
    reviews,
    colors,
    host,

    fn page(section: Section) Page {
        return switch (section) {
            .inference, .reasoning => .models,
            .permissions, .isolation => .access,
            .invocation, .files, .reviews => .tools,
            .colors => .appearance,
            .host => .advanced,
        };
    }

    fn title(section: Section) []const u8 {
        return switch (section) {
            .inference => "Model selection",
            .reasoning => "Reasoning",
            .permissions => "Permissions",
            .isolation => "Shell isolation",
            .invocation => "Tool calls",
            .files => "Project files",
            .reviews => "Worker review",
            .colors => "Colors",
            .host => "Host settings",
        };
    }
};

const Field = enum {
    model,
    fallback,
    thinking,
    effort_escalate,
    mode,
    sandbox,
    sandbox_net,
    sandbox_bash,
    tools_mode,
    codemode_preferred,
    codemode_stream,
    search,
    review_risky,
    review_model,
    review_timeout,
    theme,
    auto_download,
    grammar_offer,
    other,

    fn section(field: Field) Section {
        return switch (field) {
            .model, .fallback => .inference,
            .thinking, .effort_escalate => .reasoning,
            .mode => .permissions,
            .sandbox, .sandbox_net, .sandbox_bash => .isolation,
            .tools_mode, .codemode_preferred, .codemode_stream => .invocation,
            .search, .auto_download, .grammar_offer => .files,
            .review_risky, .review_model, .review_timeout => .reviews,
            .theme => .colors,
            .other => .host,
        };
    }

    fn title(field: Field, key: []const u8) []const u8 {
        return switch (field) {
            .model => "Session model",
            .fallback => "Fallback model",
            .thinking => "Thinking level",
            .effort_escalate => "Increase effort after a failure",
            .mode => "Approval mode",
            .sandbox => "Enable sandbox",
            .sandbox_net => "Sandbox network access",
            .sandbox_bash => "Shell approval rules",
            .tools_mode => "Available tools",
            .codemode_preferred => "Prefer codemode",
            .codemode_stream => "Stream codemode calls",
            .search => "File search backend",
            .auto_download => "Download missing grammars",
            .grammar_offer => "Offer grammar installation",
            .review_risky => "Review risky changes",
            .review_model => "Review model",
            .review_timeout => "Review timeout",
            .theme => "Color theme",
            .other => key,
        };
    }
};

pub const Location = union(enum) { page: Page, section: Section, row: u8 };
const page_count = std.enums.values(Page).len;
const section_count = std.enums.values(Section).len;
pub const COUNT_MAX = page_count + section_count + schema_file.ENTRIES_MAX;
pub const Catalog = struct {
    fields: [schema_file.ENTRIES_MAX]Field = undefined,
    items: [COUNT_MAX]Location = undefined,
    count: u32 = 0,

    pub fn init(schema: *const Schema) Catalog {
        var catalog: Catalog = .{};
        var sections: std.EnumSet(Section) = .empty;
        for (schema.slice(), 0..) |*entry, index| {
            const field = std.meta.stringToEnum(Field, entry.key()) orelse .other;
            catalog.fields[index] = field;
            sections.insert(field.section());
        }
        for (std.enums.values(Page)) |page| {
            var first = true;
            for (std.enums.values(Section)) |section| {
                if (section.page() != page or !sections.contains(section)) continue;
                if (first) catalog.append(.{ .page = page });
                first = false;
                catalog.append(.{ .section = section });
                for (catalog.fields[0..schema.len], 0..) |field, index| {
                    if (field.section() == section) catalog.append(.{ .row = @intCast(index) });
                }
            }
        }
        return catalog;
    }

    fn append(catalog: *Catalog, item: Location) void {
        std.debug.assert(catalog.count < COUNT_MAX);
        catalog.items[catalog.count] = item;
        catalog.count += 1;
    }

    pub fn page_of(catalog: *const Catalog, item: Location) Page {
        return switch (item) {
            .page => |page| page,
            .section => |section| section.page(),
            .row => |row| catalog.fields[row].section().page(),
        };
    }

    pub fn title(catalog: *const Catalog, schema: *const Schema, item: Location) []const u8 {
        return switch (item) {
            .page => |page| page.title(),
            .section => |section| section.title(),
            .row => |row| catalog.fields[row].title(schema.entries[row].key()),
        };
    }

    /// Direct matches precede the contents of a matching page or section. Keep display order
    /// within each set, so repeated searches lead to the same location.
    pub fn search(
        catalog: *const Catalog,
        schema: *const Schema,
        query: []const u8,
        out: *[COUNT_MAX]u32,
    ) []const u32 {
        var count: u32 = 0;
        for ([_]bool{ true, false }) |direct| {
            for (catalog.items[0..catalog.count], 0..) |item, index| {
                const title_hit = matches(catalog.title(schema, item), query) or
                    (item == .row and matches(schema.entries[item.row].key(), query));
                if (title_hit != direct) continue;
                if (!direct and !matches(catalog.page_of(item).title(), query)) {
                    if (item != .row or !matches(catalog.fields[item.row].section().title(), query))
                        continue;
                }
                out[count] = @intCast(index);
                count += 1;
            }
        }
        return out[0..count];
    }
};

fn matches(title: []const u8, query: []const u8) bool {
    return std.ascii.findIgnoreCase(title, query) != null;
}
