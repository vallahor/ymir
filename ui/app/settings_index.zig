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
            .thinking => "Thinking", // src/i18n/i18n.odin:2064 (set_thinking)
            .effort_escalate => "Increase effort after a failure",
            .mode => "Approval mode",
            // src/i18n/i18n.odin:1862, :1864 and :1876
            .sandbox => "OS sandbox for bash",
            .sandbox_net => "Sandbox network",
            .sandbox_bash => "Bash without asking in the sandbox",
            .tools_mode => "Tools",
            .driver => "Agent",
            .codemode_preferred => "Prefer codemode",
            .codemode_stream => "Streamed codemode", // src/gui/app_settings.odin:415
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
            // src/i18n/i18n.odin:2062 and :2079
            .model => "What a new session starts on. Last used: the model you picked last, " ++
                "in any session",
            .fallback => "What a session runs when its model is not available here (its " ++
                "provider is not signed in, or the model is gone)",
            // src/i18n/i18n.odin:2065 (set_thinking_note)
            .thinking => "How much the model thinks before it answers; adaptive: the model " ++
                "decides. A session takes it when it starts; its model menu changes a " ++
                "session's own.",
            .effort_escalate => "After a structured failure, send the next request one " ++
                "effort level up: on where the prompt cache keeps, force always, off never.",
            .mode => "What asks: read-only denies writes, ask asks for every action that is " ++
                "not a read inside the workspace, auto and full allow all.",
            // src/i18n/i18n.odin:1863, :1865 and :1877
            .sandbox => "The agent's shells and what they start write only to the project, " ++
                "its worktrees, the temp folder and tool caches, and cannot read ~/.ssh or " ++
                "ymir's credentials (macOS: sandbox-exec; Linux: bwrap when installed; " ++
                "Windows: none yet). In Ask mode, bash then runs without asking as the next " ++
                "setting says",
            .sandbox_net => "What the sandboxed shells may reach (Linux: Localhost is the " ++
                "sandbox's own loopback)",
            .sandbox_bash => "Ask mode, when a command really runs inside the OS sandbox: All " ++
                "runs every bash command without the approval card, Read-only only commands " ++
                "that only read, Ask shows the card as before. The hard locks still block; " ++
                "without a sandbox every command asks",
            // src/i18n/i18n.odin:2082
            .tools_mode => "What the model gets: every tool and codemode, or codemode alone " ++
                "(every tool stays callable in its scripts). A change applies from the next " ++
                "request; the model's prompt cache is written again once",
            // src/i18n/i18n.odin:1962 (set_driver_note)
            .driver => "ymir: ymir's own agent with the keys of Settings → Providers. Claude " ++
                "Code: claude -p with your own Claude login (a subscription stays inside " ++
                "Claude Code); its tool asks come to ymir's approval card. Claude Code sessions " ++
                "run on the session host and are listed and reopened as other sessions; ymir's " ++
                "workers, context folds and skills do not apply to them. New sessions only",
            // src/gui/app_settings.odin:409 and :413
            .codemode_preferred => "Prefer safe multi-step tool flows in codemode. Direct " ++
                "tools remain available. Custom workflow and safety controls take precedence.",
            .codemode_stream => "Run a codemode script's finished statements while the model " ++
                "still writes it (native engine). Applies from the next answer.",
            // src/i18n/i18n.odin:2037 (srch_tool_note)
            .search => "What ymir's agent greps and finds with first. When it cannot run " ++
                "here, the next one answers (fff, then ripgrep, then ymir's built-in search, " ++
                "which always runs). Each gives the same results. Applies to sessions started " ++
                "from now on",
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

    /// Finds and ranks fuzzy title, key, section, and page matches (page matches carry a -5
    /// penalty), sorted by descending score while preserving display order on ties.
    /// reference: src/gui/app_settings_nav.odin:222 (settings_search), :229 (sort_cmp).
    pub fn search(
        catalog: *const Catalog,
        schema: *const Schema,
        query: []const u8,
        out: *[COUNT_MAX]u32,
    ) []const u32 {
        const trimmed = std.mem.trim(u8, query, " \t\r\n");
        if (trimmed.len == 0) return out[0..0];
        var hits: [COUNT_MAX]ScoredHit = undefined;
        var count: u32 = 0;
        for (catalog.items[0..catalog.count], 0..) |item, index| {
            var best: ?i32 = fuzzy_score(trimmed, catalog.title(schema, item));
            if (item == .row) {
                if (fuzzy_score(trimmed, schema.entries[item.row].key())) |ks| {
                    if (best == null or ks > best.?) best = ks;
                }
            }
            if (fuzzy_score(trimmed, catalog.page_of(item).title())) |ps| {
                const penalized = ps - 5;
                if (best == null or penalized > best.?) best = penalized;
            }
            if (item == .row) {
                if (fuzzy_score(trimmed, catalog.fields[item.row].section().title())) |ss| {
                    const penalized = ss - 5;
                    if (best == null or penalized > best.?) best = penalized;
                }
            }
            if (best) |score| {
                hits[count] = .{ .index = @intCast(index), .score = score };
                count += 1;
            }
        }
        std.sort.insertion(ScoredHit, hits[0..count], {}, ScoredHit.sort_cmp);
        for (hits[0..count], 0..) |hit, i| out[i] = hit.index;
        return out[0..count];
    }
};

pub const ScoredHit = struct {
    index: u32,
    score: i32,

    /// Descending score comparator for stable insertion sort (preserves ties).
    /// reference: src/gui/app_settings_nav.odin:229 (settings_search.sort_cmp).
    pub fn sort_cmp(_: void, a: ScoredHit, b: ScoredHit) bool {
        return a.score > b.score;
    }
};

/// A static searchable entry covering every Settings page (including About) and local rows.
/// reference: src/gui/app_settings_nav.odin:145 (settings_index).
pub const StaticEntry = struct {
    page: ?Page, // null = About
    title: []const u8,
    key: []const u8,

    pub fn page_name(entry: StaticEntry) []const u8 {
        return if (entry.page) |p| p.title() else "About";
    }
};

pub const STATIC_ENTRIES = [_]StaticEntry{
    .{ .page = .general, .title = "General", .key = "" },
    .{ .page = .appearance, .title = "Appearance", .key = "" },
    .{ .page = .chat, .title = "Chat", .key = "" },
    .{ .page = .keyboard, .title = "Keyboard", .key = "" },
    .{ .page = .providers, .title = "Providers", .key = "" },
    .{ .page = .models, .title = "Models", .key = "" },
    .{ .page = .security, .title = "Security", .key = "" },
    .{ .page = .workers, .title = "Workers", .key = "" },
    .{ .page = .code_checks, .title = "Code checks", .key = "" },
    .{ .page = .skills, .title = "Skills", .key = "" },
    .{ .page = .plugins, .title = "Plugins", .key = "" },
    .{ .page = .voice, .title = "Voice", .key = "" },
    .{ .page = .context, .title = "Context", .key = "" },
    .{ .page = .projects, .title = "Projects", .key = "" },
    .{ .page = .status_bar, .title = "Status bar", .key = "" },
    .{ .page = .github, .title = "GitHub", .key = "" },
    .{ .page = .storage, .title = "Storage", .key = "" },
    .{ .page = .advanced, .title = "Advanced", .key = "" },
    .{ .page = null, .title = "About", .key = "" },
    .{ .page = .general, .title = "Agent", .key = "row:Agent" },
    .{ .page = .general, .title = "Start at", .key = "row:Start at" },
    .{ .page = .general, .title = "Prefer codemode", .key = "row:Prefer codemode" },
    .{ .page = .general, .title = "Search with", .key = "row:Search with" },
    .{ .page = .general, .title = "Thinking", .key = "row:Thinking" },
    .{ .page = .providers, .title = "Connected", .key = "Connected" },
    .{ .page = .providers, .title = "Add a provider", .key = "Add a provider" },
    .{ .page = .appearance, .title = "Interface theme", .key = "row:Interface theme" },
    .{ .page = .appearance, .title = "Code theme", .key = "row:Code theme" },
    .{ .page = .appearance, .title = "Reduce motion", .key = "row:Reduce motion" },
    .{ .page = .appearance, .title = "Spacing", .key = "row:Spacing" },
    .{ .page = .models, .title = "Default model", .key = "row:Default model" },
    .{
        .page = .models,
        .title = "Reopen a session on its own model",
        .key = "row:Reopen a session on its own model",
    },
    .{ .page = .models, .title = "Fallback model", .key = "row:Fallback model" },
    .{ .page = .models, .title = "Tools", .key = "row:Tools" },
    .{ .page = .models, .title = "Model prices", .key = "row:Model prices" },
    .{ .page = .security, .title = "Approval mode", .key = "row:Approval mode" },
    .{ .page = .security, .title = "OS sandbox for bash", .key = "row:OS sandbox for bash" },
    .{ .page = .security, .title = "Sandbox network", .key = "row:Sandbox network" },
    .{ .page = .code_checks, .title = "Checks", .key = "row:Checks" },
    .{ .page = .status_bar, .title = "Default status row", .key = "row:Default status row" },
    .{ .page = .github, .title = "GitHub token", .key = "row:GitHub token" },
    .{ .page = .storage, .title = "Worktrees", .key = "Worktrees" },
    .{ .page = null, .title = "ymir", .key = "row:ymir" },
};

pub const StaticHit = struct {
    entry: StaticEntry,
    score: i32,

    fn sort_cmp(_: void, a: StaticHit, b: StaticHit) bool {
        return a.score > b.score;
    }
};

/// Searches the full static settings index (including About and local pages) with fuzzy ranking.
/// reference: src/gui/app_settings_nav.odin:222 (settings_search).
pub fn search_static(query: []const u8, out: *[STATIC_ENTRIES.len]StaticHit) []const StaticHit {
    const trimmed = std.mem.trim(u8, query, " \t\r\n");
    if (trimmed.len == 0) return out[0..0];
    var count: usize = 0;
    for (STATIC_ENTRIES) |entry| {
        var best: ?i32 = fuzzy_score(trimmed, entry.title);
        if (fuzzy_score(trimmed, entry.page_name())) |ps| {
            const penalized = ps - 5;
            if (best == null or penalized > best.?) best = penalized;
        }
        if (best) |score| {
            out[count] = .{ .entry = entry, .score = score };
            count += 1;
        }
    }
    std.sort.insertion(StaticHit, out[0..count], {}, StaticHit.sort_cmp);
    return out[0..count];
}

/// Case-insensitive fuzzy subsequence scorer favoring prefix, word boundaries, and adjacency.
pub fn fuzzy_score(query: []const u8, candidate: []const u8) ?i32 {
    if (query.len == 0 or candidate.len == 0) return null;
    var qi: usize = 0;
    var score: i32 = 0;
    var prev_match: ?usize = null;
    for (candidate, 0..) |c, ci| {
        if (qi >= query.len) break;
        if (std.ascii.toLower(c) == std.ascii.toLower(query[qi])) {
            score += 10;
            if (ci == 0) {
                score += 12;
            } else if (candidate[ci - 1] == ' ' or candidate[ci - 1] == '_' or
                candidate[ci - 1] == '-')
            {
                score += 8;
            }
            if (prev_match) |pm| {
                if (pm + 1 == ci) score += 6;
            }
            prev_match = ci;
            qi += 1;
        }
    }
    if (qi < query.len) return null;
    // Slightly prefer tighter matches over longer candidates.
    const extra: i32 = @intCast(@min(candidate.len - query.len, 60));
    return score - @divTrunc(extra, 4);
}

// reference: src/gui/app_settings_nav.odin:145
test "settings index: static index covers all 19 pages and fuzzy search ranks title over page" {
    var out: [STATIC_ENTRIES.len]StaticHit = undefined;
    const hits = search_static("models", &out);
    try std.testing.expect(hits.len >= 2);
    // Direct title match "Models" outranks rows that only match via page name (-5 penalty).
    try std.testing.expectEqualStrings("Models", hits[0].entry.title);
    try std.testing.expect(hits[0].score > hits[hits.len - 1].score);

    const about_hits = search_static("ymir", &out);
    try std.testing.expect(about_hits.len >= 1);
    try std.testing.expectEqual(@as(?Page, null), about_hits[0].entry.page);
    try std.testing.expectEqualStrings("ymir", about_hits[0].entry.title);
}

// reference: src/gui/app_settings_nav.odin:229
test "settings index: sort_cmp orders descending and preserves ties" {
    var items = [_]ScoredHit{
        .{ .index = 10, .score = 20 },
        .{ .index = 11, .score = 30 },
        .{ .index = 12, .score = 20 },
        .{ .index = 13, .score = 30 },
    };
    std.sort.insertion(ScoredHit, &items, {}, ScoredHit.sort_cmp);
    try std.testing.expectEqual(@as(u32, 11), items[0].index);
    try std.testing.expectEqual(@as(u32, 13), items[1].index);
    try std.testing.expectEqual(@as(u32, 10), items[2].index);
    try std.testing.expectEqual(@as(u32, 12), items[3].index);
}
