//! The navigation catalog contains only locations with editable fields in the live schema.
//! Row locations refer to schema entries, not copies of their effective values or write scopes.
const std = @import("std");
const ymui = @import("ymui");
const schema_file = @import("schema.zig");
const Schema = schema_file.Schema;

pub const Group = enum {
    preferences,
    agent,
    workspace,
    system,

    pub fn heading(group: Group) ?[]const u8 {
        return switch (group) {
            .agent => "Agent",
            .workspace => "Workspace",
            .preferences, .system => null,
        };
    }
};

/// The pages of Settings, in the order of the navigation. About has no page here: it reads
/// local credits, not the schema.
pub const Page = enum(u8) {
    general,
    appearance,
    chat,
    keyboard,
    providers,
    models,
    security,
    workers,
    code_checks,
    skills,
    plugins,
    voice,
    context,
    projects,
    status_bar,
    github,
    storage,
    advanced,

    pub fn title(page: Page) []const u8 {
        return switch (page) {
            .general => "General",
            .appearance => "Appearance",
            .chat => "Chat",
            .keyboard => "Keyboard",
            .providers => "Providers",
            .models => "Models",
            .security => "Security",
            .workers => "Workers",
            .code_checks => "Code checks",
            .skills => "Skills",
            .plugins => "Plugins",
            .voice => "Voice",
            .context => "Context",
            .projects => "Projects",
            .status_bar => "Status bar",
            .github => "GitHub",
            .storage => "Storage",
            .advanced => "Advanced",
        };
    }

    pub fn icon(page: Page) ymui.command.Icon {
        return switch (page) {
            .general => .settings,
            .appearance => .layout_grid,
            .chat => .message_square,
            .keyboard => .keyboard,
            .providers => .zap,
            .models => .cpu,
            .security => .shield,
            .workers => .box,
            .code_checks => .circle_check,
            .skills => .sparkles,
            .plugins => .package,
            .voice => .mic,
            .context => .layers,
            .projects => .folders,
            .status_bar => .stacked, // rows_3
            .github => .git_pull_request,
            .storage => .archive,
            .advanced => .wrench,
        };
    }

    pub fn group(page: Page) Group {
        return switch (page) {
            .general, .appearance, .chat, .keyboard => .preferences,
            .providers,
            .models,
            .security,
            .workers,
            .code_checks,
            .skills,
            .plugins,
            .voice,
            .context,
            => .agent,
            .projects, .status_bar, .github, .storage => .workspace,
            .advanced => .system,
        };
    }
};

/// The icon of About in the navigation.
pub const ABOUT_ICON: ymui.command.Icon = .info;

/// The sections in page order: a page shows its sections in this order.
const Section = enum(u8) {
    invocation,
    defaults,
    reasoning,
    files,
    colors,
    inference,
    model_tools,
    permissions,
    isolation,
    reviews,
    libraries,
    grammars,
    host,

    fn page(section: Section) Page {
        return switch (section) {
            .defaults, .reasoning, .invocation, .files => .general,
            .inference, .model_tools => .models,
            .permissions, .isolation => .security,
            .reviews => .workers,
            .libraries => .projects,
            .colors => .appearance,
            .grammars, .host => .advanced,
        };
    }

    fn title(section: Section) []const u8 {
        return switch (section) {
            .defaults => "Session defaults",
            .model_tools => "Model capabilities",
            .libraries => "Project libraries",
            .grammars => "Language grammars",
            .inference => "Model selection",
            .reasoning => "Reasoning",
            .permissions => "Permissions",
            .isolation => "Shell isolation",
            .invocation => "Tool calls",
            .files => "Search",
            .reviews => "Worker review",
            .colors => "Colors",
            .host => "Host settings",
        };
    }
};

/// A key of the schema that Settings knows by name; the order is the order of the rows in a
/// section. `other` is a key the server added later: it shows under Host settings.
pub const Field = enum {
    model,
    fallback,
    thinking,
    effort_escalate,
    mode,
    sandbox,
    sandbox_net,
    sandbox_bash,
    tools_mode,
    driver,
    codemode_preferred,
    codemode_stream,
    search,
    review_risky,
    review_model,
    review_timeout,
    theme,
    session_start,
    roots_file,
    auto_download,
    grammar_offer,
    other,

    fn section(field: Field) Section {
        return switch (field) {
            .model, .fallback => .inference,
            .thinking, .effort_escalate => .reasoning,
            .mode => .permissions,
            .sandbox, .sandbox_net, .sandbox_bash => .isolation,
            .session_start => .defaults,
            .roots_file => .libraries,
            .tools_mode => .model_tools,
            .driver, .codemode_preferred, .codemode_stream => .invocation,
            .search => .files,
            .auto_download, .grammar_offer => .grammars,
            .review_risky, .review_model, .review_timeout => .reviews,
            .theme => .colors,
            .other => .host,
        };
    }

    fn title(field: Field, key: []const u8) []const u8 {
        return switch (field) {
            .model => "Default model",
            .fallback => "Fallback model",
            .thinking => "Thinking level",
            .effort_escalate => "Increase effort after a failure",
            .mode => "Approval mode",
            .sandbox => "Enable sandbox",
            .sandbox_net => "Sandbox network access",
            .sandbox_bash => "Shell approval rules",
            .tools_mode => "Available tools",
            .driver => "Agent",
            .codemode_preferred => "Prefer codemode",
            .codemode_stream => "Stream codemode calls",
            .search => "Search with",
            .session_start => "Starting folder",
            .roots_file => "Library roots file",
            .auto_download => "Download missing grammars",
            .grammar_offer => "Offer grammar installation",
            .review_risky => "Review risky changes",
            .review_model => "Review model",
            .review_timeout => "Review timeout",
            .theme => "Color theme",
            .other => key,
        };
    }

    pub fn description(field: Field) []const u8 {
        return switch (field) {
            .model => "What a new session starts on. Last used: the model you picked last, " ++
                "in any session.",
            .fallback => "What a session runs when its model is not available here (its " ++
                "provider is not signed in, or the model is gone).",
            .thinking => "The thinking level of requests.",
            .effort_escalate => "After a structured failure, send the next request one " ++
                "effort level up: on where the prompt cache keeps, force always, off never.",
            .mode => "What asks: read-only denies writes, ask asks for every action that is " ++
                "not a read inside the workspace, auto and full allow all.",
            .sandbox => "The OS sandbox around the agent's shells, in every mode.",
            .sandbox_net => "The network of sandboxed shells: off, localhost only, the hosts " ++
                "of the allowlist, or open.",
            .sandbox_bash => "In ask mode, which sandboxed bash calls run without a card: " ++
                "none, read-only commands, or all.",
            .tools_mode => "The tools the provider gets: all sends every tool and codemode, " ++
                "codemode sends codemode alone.",
            .driver => "The agent for new sessions. Claude Code uses your own Claude login.",
            .codemode_preferred => "Prefer safe multi-step tool flows in codemode. Direct " ++
                "tools remain available. It is prompt text only: it allows or refuses no tool.",
            .codemode_stream => "What a codemode call runs while the model still writes it: " ++
                "on runs each complete statement at once, reads starts its reads early, off " ++
                "runs it all at the end.",
            .search => "What ymir's agent greps and finds with first. When it cannot run " ++
                "here, the next one answers (fff, then ripgrep, then ymir's built-in search, " ++
                "which always runs). Each gives the same results.",
            .session_start => "Where a new session starts: the folder where ymir was started, " ++
                "or the project root (the first folder at or above it with a .git entry).",
            .roots_file => "The user's library roots file, in place of ~/.ymir/roots.json.",
            .auto_download => "Install a pinned tree-sitter grammar the first time a file " ++
                "needs it. Off, nothing downloads or compiles by itself.",
            .grammar_offer => "Whether the client offers the missing tree-sitter grammars of " ++
                "the project's languages when it opens the project.",
            .review_risky => "A risky diff in a worker's report gets an independent review.",
            .review_model => "The model of that review; unset: the next model of the worker's " ++
                "provider, else the worker's own model.",
            .review_timeout => "Minutes before a review counts as failed.",
            .theme => "The color theme of the clients.",
            .other => "",
        };
    }
};

pub const Location = union(enum) { page: Page, section: Section, row: u8 };
const PAGE_COUNT = std.enums.values(Page).len;
const SECTION_COUNT = std.enums.values(Section).len;
pub const COUNT_MAX = PAGE_COUNT + SECTION_COUNT + schema_file.ENTRIES_MAX;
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
                catalog.append_rows(schema.len, section);
            }
        }
        return catalog;
    }

    /// The rows of `section`: the known keys in the order of Field, then the others in the
    /// order of the schema.
    fn append_rows(catalog: *Catalog, count: u8, section: Section) void {
        for (std.enums.values(Field)) |wanted| {
            if (wanted.section() != section) continue;
            for (catalog.fields[0..count], 0..) |field, index| {
                if (field == wanted) catalog.append(.{ .row = @intCast(index) });
            }
        }
    }

    /// The Field of the row at `row` of the schema.
    pub fn field_of(catalog: *const Catalog, row: u8) Field {
        return catalog.fields[row];
    }

    /// The description of the row at `row` of the schema; empty: none.
    pub fn description(catalog: *const Catalog, row: u8) []const u8 {
        return catalog.fields[row].description();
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
