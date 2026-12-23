//! Gallery page for `ymui.components`: shows every component and state on `ymui.elements`.

const std = @import("std");
const command = @import("ymui").command;
const components = @import("../components.zig");
const context = @import("ymui").context;
const elements = @import("ymui").elements;
const list_file = @import("../layout/List.zig");
const metrics = @import("ymui").metrics;

const Page = @This();
const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const Window = elements.Window;
const Button = components.Button;
const Label = components.Label;
const Icon = components.Icon;
const IconButton = components.IconButton;
const TextField = components.TextField;
const Editor = components.Editor;
const List = components.List;
const ScrollArea = components.ScrollArea;
const ListItem = components.ListItem;
const Popover = components.Popover;
const Menu = components.Menu;
const Tab = components.Tab;
const Tabs = components.Tabs;
const Gap = components.Gap;
const IconTile = components.IconTile;
const TextLink = components.TextLink;
const FoldSummary = components.FoldSummary;
const Badge = components.Badge;
const Clipboard = components.Clipboard;
const DiffStat = components.DiffStat;
const ListRow = components.ListRow;
const Markdown = components.Markdown;
const Picker = components.Picker;
const Spinner = components.Spinner;
const Tag = components.Tag;
const Toggle = components.Toggle;
const RaisedCard = components.RaisedCard;
const CenterRow = components.CenterRow;
const ButtonBar = components.ButtonBar;
const Chevron = components.Chevron;
const Rule = components.Rule;
const KeyHint = components.KeyHint;
const OptionRow = components.OptionRow;
const ChoiceRow = components.ChoiceRow;
const SideRow = components.SideRow;
const TextLine = components.TextLine;
const TabBody = components.TabBody;
const FoldEntry = components.FoldEntry;
const ShimmerLabel = components.ShimmerLabel;
const Select = components.Select;
const Segmented = components.Segmented;
const DialogHeader = components.DialogHeader;
const div = elements.div;

pub const Cx = elements.Cx(Page);

const MENU_ITEMS = [_]Menu.Item{
    .{ .label = "Copy", .shortcut = "Cmd+C", .tag = "comp_menu_copy" },
    .{ .label = "Duplicate", .shortcut = "Cmd+D", .tag = "comp_menu_dup" },
    .{ .kind = .separator },
    .{ .label = "Delete", .tag = "comp_menu_del" },
};

const TAB_LABELS = [_][]const u8{ "Overview", "States", "Disabled", "Notes" };
const TAB_DISABLED = [_]bool{ false, false, true, false };
const TAB_CLOSABLE = [_]bool{ false, false, false, true };
const PILL_LABELS = [_][]const u8{ "All", "Active", "Archived" };
const SELECT_LABELS = [_][]const u8{ "Targino", "Light", "Dim" };
const SEGMENT_LABELS = [_][]const u8{ "Compact", "Default", "Roomy" };
const SEGMENT_OFF = [_]bool{ false, false, true };
const CONTEXT_ITEMS = [_]Menu.Item{
    .{ .label = "Copy", .shortcut = "Cmd+C", .tag = "comp_context_copy" },
    .{ .label = "Wrap lines", .kind = .{ .checked = true }, .tag = "comp_context_wrap" },
    .{ .kind = .separator },
    .{ .label = "Move to", .kind = .submenu, .tag = "comp_context_move" },
    .{ .label = "Left pane", .parent = 3, .tag = "comp_context_left" },
    .{ .label = "Right pane", .parent = 3, .tag = "comp_context_right" },
    .{ .label = "Delete", .disabled = true, .tip = "Read-only sample", .tag = "comp_context_del" },
};
const EDIT_ROWS = [_]components.EditMenu.Row{
    .{ .label = "Cut", .tag = "comp_edit_cut", .enabled = false },
    .{ .label = "Copy", .tag = "comp_edit_copy" },
    .{ .label = "Paste", .tag = "comp_edit_paste" },
    .{ .label = "Select All", .tag = "comp_edit_select_all" },
};

const VIRTUAL_ROWS = [_]list_file.Row{
    .{ .label = "ui/ymui/elements.zig", .tag = "comp_vr_0" },
    .{ .label = "ui/ymui/components.zig", .tag = "comp_vr_1" },
    .{ .label = "ui/app/diff_view.zig", .tag = "comp_vr_2" },
};

const MARKDOWN_SAMPLE =
    "## Shared Markdown\n" ++
    "Use **bold**, `code`, and [docs](https://ziglang.org).\n" ++
    "- [x] One parser\n" ++
    "- [x] Document mode\n" ++
    "> Quoted note\n" ++
    "---\n" ++
    "```zig\nconst ok = true;\n```\n" ++
    "| Key | Value |\n| --- | --- |\n| mode | chat |";

clicks: u32 = 0,
input_storage: [64]u8 = undefined,
input_buf: TextField.TextBuffer = undefined,
invalid_storage: [32]u8 = undefined,
invalid_buf: TextField.TextBuffer = undefined,
disabled_storage: [32]u8 = undefined,
disabled_buf: TextField.TextBuffer = undefined,
editor_storage: [128]u8 = undefined,
editor_buf: Editor.TextBuffer = undefined,
initialized: bool = false,
selected_item: u32 = 0,
virtual_selection: list_file.Selection = .{ .cursor = 1 },
dialog_open: bool = false,
dialog_size: @import("ymui").metrics.Size = .{ .width = 480, .height = 320 },
popover_open: bool = false,
menu_open: bool = false,
last_menu_pick: ?u32 = null,
tab_selected: u32 = 0,
pill_selected: u32 = 0,
kit_select: u32 = 0,
kit_segmented: u32 = 1,
edit_menu: components.EditMenu = .{},
last_edit_pick: ?u32 = null,
toasts: components.Toasts = .{},
context_open: bool = false,
last_context_pick: ?u32 = null,

fn ensure_init(page: *Page) void {
    if (page.initialized) return;
    page.initialized = true;
    page.input_buf = .init(&page.input_storage);
    page.input_buf.set("gpui-kit components") catch unreachable;
    page.invalid_buf = .init(&page.invalid_storage);
    page.invalid_buf.set("bad value") catch unreachable;
    page.disabled_buf = .init(&page.disabled_storage);
    page.disabled_buf.set("read-only value") catch unreachable;
    page.editor_buf = .init(&page.editor_storage);
    page.editor_buf.set("Line one\nLine two") catch unreachable;
}

pub fn draw(page: *Page, ctx: *Context) Error!void {
    page.ensure_init();
    try elements.mount(ctx, Page, page, Page.render);
    try page.draw_edit_menu(ctx);
    try page.draw_context_menu(ctx);
    const dialog = components.Dialog.new().title("Dialog").inset(.xxl)
        .resizable(&page.dialog_size);
    if ((try dialog.begin(ctx, @src(), &page.dialog_open)).card != null) dialog.end(ctx);
    _ = try components.ToastHost.new().show(ctx, @src(), &page.toasts);
}

pub fn render(page: *Page, window: *Window, cx: *Cx) Element {
    return div().flex_col().size_full().gap(.md).tag("components_page")
        .child(section_buttons(page, cx))
        .child(section_labels_icons())
        .child(section_icon_buttons(page, cx))
        .child(section_overlays_tabs(page, cx))
        .child(section_inputs(page, cx))
        .child(section_lists(page, cx))
        .child(section_kit(window))
        .child(section_kit_status(page))
        .child(section_markdown());
}

fn section_markdown() Element {
    return div().flex_col().w_full().gap(.sm).p(.md).bg(.surface).rounded(.card).border_1()
        .child(Label.h3("Markdown"))
        .child(Markdown.new(MARKDOWN_SAMPLE).tag("comp_kit_markdown"))
        .child(Markdown.with_options(
        "### Document preview\n" ++
            "Scrollable documents share `Markdown.Document` with `.mode = .document`.",
        .{ .mode = .document, .tag = "comp_kit_markdown_doc", .key = .{ .text = "doc" } },
    ));
}

fn section_buttons(page: *Page, cx: *Cx) Element {
    return div().flex_col().w_full().gap(.sm).p(.md).bg(.surface).rounded(.card).border_1()
        .child(Label.h3("Buttons (sizes, styles, states)"))
        .child(
            div().flex_row().gap(.sm).items_center()
                .child(Label.small("Sizes:").text_color(.muted))
                .child(Button.new("b_xs").tag("comp_b_xs").label("Compact 18").size(.xs))
                .child(Button.new("b_sm").tag("comp_b_sm").label("Default 22").size(.sm))
                .child(Button.new("b_md").tag("comp_b_md").label("Medium 28").size(.md))
                .child(Button.new("b_lg").tag("comp_b_lg").label("Large 32").size(.lg)),
        )
        .child(
            div().flex_row().gap(.sm).items_center()
                .child(Label.small("Styles:").text_color(.muted))
                .child(Button.primary("st_pri").label("Primary").size(.md).icon(.check))
                .child(Button.secondary("st_sec").label("Secondary").size(.md))
                .child(Button.subtle("st_sub").label("Subtle").size(.md))
                .child(Button.danger("st_dng").label("Danger").size(.md).icon(.circle_x))
                .child(Button.link("st_lnk").label("Link action").size(.md))
                .child(
                    Button.new("add-message")
                        .tag("comp_add_msg")
                        .label("Add message")
                        .icon(.plus)
                        .trailing_icon(.chevron_down)
                        .size(.md)
                        .style(.filled)
                        .on_click(cx.listener(Page.on_add)),
                )
                .child(cx.fmt("Clicks: {d}", .{page.clicks}).text_color(.muted)),
        )
        .child(
        div().flex_row().gap(.sm).items_center()
            .child(Label.small("States:").text_color(.muted))
            .child(Button.subtle("s_sel").label("Selected").size(.md).selected(true))
            .child(Button.primary("s_load").label("Saving").size(.md).loading(true))
            .child(Button.danger("s_dload").label("Deleting").size(.md).loading(true))
            .child(Button.secondary("s_off").label("Disabled").size(.md).disabled(true)),
    );
}

fn section_labels_icons() Element {
    return div().flex_row().w_full().gap(.md)
        .child(
            div().flex_col().flex_1().gap(.xs).p(.md).bg(.surface).rounded(.card).border_1()
                .child(Label.h3("Labels & Text Roles"))
                .child(
                    div().flex_row().gap(.md).items_center()
                        .child(Label.h1("H1"))
                        .child(Label.h2("H2"))
                        .child(Label.h3("H3"))
                        .child(Label.bold("Bold"))
                        .child(Label.ui("UI body"))
                        .child(Label.small("Small").text_color(.muted))
                        .child(Label.mono("const x = 42;")),
                )
                .child(
                div().flex_row().gap(.md).items_center()
                    .child(Label.styled("Email", .{ .secondary = "(required)" }))
                    .child(Label.styled("Secret", .{ .masked = true }))
                    .child(Label.new("Underlined").underline().text_color(.accent_text)),
            ),
        )
        .child(
        div().flex_col().flex_1().gap(.xs).p(.md).bg(.surface).rounded(.card).border_1()
            .child(Label.h3("Icons"))
            .child(
            div().flex_row().gap(.md).items_center()
                .child(Icon.new(.search).size(.xs).text_color(.muted))
                .child(Icon.new(.folder).size(.sm).text_color(.text))
                .child(Icon.new(.check).size(.md).text_color(.success))
                .child(Icon.new(.triangle_alert).size(.md).text_color(.warning))
                .child(Icon.new(.circle_x).size(.lg).text_color(.danger))
                .child(Icon.new(.sparkles).size(.lg).text_color(.accent))
                .child(Icon.new(.loader_circle).size(.md).spin(true).text_color(.accent)),
        ),
    );
}

/// The kit of list rows: tiles, hover actions, the marks of a folded group, a text link and
/// sidebar rows (a hot header, a hot row and a selected row).
fn section_kit(window: *Window) Element {
    const ctx = window.context();
    const card = RaisedCard.new().tag("comp_kit_card").child(CenterRow.new()
        .child(Label.small("RaisedCard, CenterRow:").text_color(.muted))
        .child(FoldSummary.new(.accent, 2))
        .child(ButtonBar.new().tag("comp_kit_bar").child(Label.small("ButtonBar:"))
            .child(Label.small("Start chat")).child(Label.small("Start worktree")))
        .child(DialogHeader.new("DialogHeader", .{
            .width = .{ .fixed = 240 },
            .title_tag = "comp_kit_dialog_title",
        }).child(DialogHeader.close("comp_kit_dialog_close").tag("comp_kit_dialog_close")))
        .child(Label.small("Tab:").text_color(.muted))
        .child(div().tag("comp_kit_tabs").h(.{ .fixed = 30 }).gap(.tab_gap).bg(.tab_bar)
        .child(Tab.new("Main", .{
            .active = true,
            .icon = .file,
            .close_tag = "comp_kit_tab_close",
            .join = .flush_left,
        }).tag("comp_kit_tab_main"))
        .child(Tab.new("Notes", .{
        .icon = .file,
        .close_tag = "comp_kit_tab_close_notes",
        .join = .curved,
    }).tag("comp_kit_tab_notes"))));
    const head_id = ctx.make_id(@src(), .none) catch return .none;
    const hot_id = ctx.make_id(@src(), .none) catch return .none;
    const picked_id = ctx.make_id(@src(), .none) catch return .none;
    return div().flex_col().w_full().gap(.sm).p(.md).bg(.surface).rounded(.card).border_1()
        .child(Label.h3("Kit: list rows")).child(card)
        .child(TabBody.new().bg(.raised).tag("comp_kit_tab_body")
            .child(Label.small("TabBody, FoldEntry:").text_color(.muted))
            .child(FoldEntry.new().child(Label.new("main")).child(FoldEntry.actions()
            .child(Label.small("New on").text_color(.muted))
            .child(Label.small("Copy name").text_color(.muted)))))
        .child(OptionRow.new(.{ .hint = "1", .label = "SQLite", .description = "a file" }))
        .child(OptionRow.new(.{ .hint = "2", .label = "Postgres", .keyed = true }))
        .child(ChoiceRow.new(.{ .height = ctx.metrics.line + 4, .keyed = true })
            .child(Label.new("Main")).child(Label.muted("idle")))
        .child(
        div().flex_row().gap(.sm).items_center()
            .child(Label.small("IconTile:").text_color(.muted))
            .child(IconTile.new(.oct_folder, 20).text_color(.muted))
            .child(IconTile.new(.square, 20).icon_size(.small).text_color(.accent))
            .child(Gap.w(16))
            .child(Label.small("IconButton.action:").text_color(.muted))
            .child(IconButton.action("comp_kit_pin", .oct_pin, IconButton.DEFAULT_SIDE)
                .tooltip("Pin"))
            .child(IconButton.action("comp_kit_new", .square_pen, IconButton.DEFAULT_SIDE))
            .child(IconButton.round("comp_kit_send", .arrow_up, IconButton.DEFAULT_SIDE).primary()
                .tooltip("Send"))
            .child(Gap.w(16))
            .child(Label.small("FoldSummary:").text_color(.muted))
            .child(FoldSummary.new(.warning, 3))
            .child(Gap.w(16))
            .child(TextLink.new(elements.text("Show 4 more")).tag("comp_kit_link"))
            .child(Gap.w(16))
            .child(Label.small("Chevron open, shut:").text_color(.muted))
            .child(Chevron.new(true).text_color(.muted))
            .child(Chevron.new(false).text_color(.muted))
            .child(Gap.w(16))
            .child(Label.small("KeyHint:").text_color(.muted))
            .child(KeyHint.new("Cmd+K"))
            .child(Gap.w(16))
            .child(Label.small("IconTile.lane:").text_color(.muted))
            .child(div().h(.{ .fixed = 24 }).child(IconTile.lane(.brain).text_color(.accent)))
            .child(Gap.w(16))
            .child(Label.small("Rule:").text_color(.muted))
            .child(div().w(.{ .fixed = 40 }).h(.{ .fixed = 16 }).items_center()
                .child(Rule.h(1)))
            .child(Gap.w(16))
            .child(div().w(.{ .fixed = 120 }).child(SideRow.header(head_id, .{ .id = head_id }, .{
                .height = 30,
                .hot = true,
            }).tag("comp_side_head").child(SideRow.icon(.oct_folder, 16, .text))
                .child(SideRow.label("ymir", .bold, .strong))))
            .child(div().w(.{ .fixed = 140 }).child(SideRow.new(hot_id, .{ .id = hot_id }, .{
                .height = 30,
                .hot = true,
            }).tag("comp_side_hot").child(SideRow.icon(.circle, 16, .muted))
                .child(SideRow.label("Session", .medium, .strong))
                .child(SideRow.meta("3m", .faint))))
            .child(div().w(.{ .fixed = 140 }).child(SideRow.new(picked_id, .{ .id = picked_id }, .{
                .height = 30,
                .selected = true,
            }).tag("comp_side_selected").child(SideRow.icon(.circle, 16, .focus))
                .child(SideRow.label("Open", .medium, .strong)).child(SideRow.meta("now", .faint))))
            .child(TextLine.new(Label.small("TextLine: a centered line").text_color(.muted), 24))
            .child(Label.small("ShimmerLabel:").text_color(.muted))
            .child(ShimmerLabel.new("Running", .{ .phase = 0.4, .width = 72 })),
    );
}

/// The kit of status marks and small controls: counts, chips, the spinner, the switch, the
/// copy button, the fixed and row icon buttons, a picker, a select and a list row.
fn section_kit_status(page: *Page) Element {
    return div().flex_col().w_full().gap(.sm).p(.md).bg(.surface).rounded(.card).border_1()
        .child(Label.h3("Kit: status and small controls"))
        .child(
            div().flex_row().gap(.sm).items_center()
                .child(Label.small("DiffStat:").text_color(.muted))
                .child(DiffStat.new(1234, 56, 4))
                .child(Gap.w(16))
                .child(Badge.new("Online", .success).tag("comp_kit_badge"))
                .child(Badge.new("Failed", .danger))
                .child(Tag.new("Zig", .accent).tag("comp_kit_tag"))
                .child(Gap.w(16))
                .child(Spinner.new("comp_kit_spinner").size(.md).tag("comp_kit_spinner"))
                .child(Toggle.new("comp_kit_toggle").label("Wrap").selected(true)
                    .tag("comp_kit_toggle"))
                .child(Clipboard.new("ui/ymui/components.zig").tag("comp_kit_copy")),
        )
        .child(
        div().flex_row().gap(.sm).items_center()
            .child(Label.small("IconButton.fixed, .row:").text_color(.muted))
            .child(IconButton.fixed("comp_kit_fixed", .refresh, IconButton.DEFAULT_SIDE)
                .tooltip("Refresh").tag("comp_kit_fixed"))
            .child(IconButton.row("comp_kit_row", .close, IconButton.DEFAULT_SIDE).tooltip("Close")
                .tag("comp_kit_row"))
            .child(Gap.w(16))
            .child(Picker.new("comp_kit_picker").label("main").tag("comp_kit_picker"))
            .child(Gap.w(16))
            .child(Select.new(&page.kit_select, &SELECT_LABELS).element().tag("comp_kit_select")
                .accessible_label("Theme"))
            .child(Gap.w(16))
            .child(Segmented.new(&page.kit_segmented, &SEGMENT_LABELS)
                .disabled_items(&SEGMENT_OFF).element().tag("comp_kit_segmented")
                .accessible_label("Density"))
            .child(Gap.w(16))
            .child(elements.widget(.{ .lower = lower_number_input, .data = 0 }))
            .child(Gap.w(16))
            .child(
                ListRow.new().tag("comp_kit_list_row").h(.{ .fixed = 24 }).px(.md).bg(.raised)
                    .child(Label.small("ListRow")),
            )
            .child(Gap.w(16))
            .child(Label.small("OverlayBar:").text_color(.muted))
            .child(elements.widget(.{ .lower = lower_overlay_bar, .data = 0 }))
            .child(Gap.w(16))
            .child(
                ListRow.new().tag("comp_kit_edit_menu").h(.{ .fixed = 24 }).px(.md).bg(.raised)
                    .child(Label.small("EditMenu: right-click")),
            )
            .child(Gap.w(16))
            .child(
            ListRow.new().tag("comp_kit_context_menu").h(.{ .fixed = 24 }).px(.md).bg(.raised)
                .child(Label.small("ContextMenu: right-click")),
        ),
    );
}

/// ContextMenu: a right-click or Shift+F10 on its box opens the menu, with a check item, a
/// submenu, a separator and a disabled row.
fn draw_context_menu(page: *Page, ctx: *Context) Error!void {
    const target = ctx.find_tag("comp_kit_context_menu") orelse .none;
    const result = try components.ContextMenu.new().tag("comp_kit_context_menu_card")
        .show(ctx, @src(), target, &page.context_open, &CONTEXT_ITEMS);
    if (result.picked) |index| page.last_context_pick = index;
}

/// EditMenu: a right-click on its box opens the menu at the pointer.
fn draw_edit_menu(page: *Page, ctx: *Context) Error!void {
    if (page.edit_menu.open) {
        _ = page.edit_menu.take_input(ctx);
    } else if (ctx.find_tag("comp_kit_edit_menu")) |host| {
        const box = ctx.box_of(host) orelse return;
        for (ctx.frame_events()) |*event| {
            if (event.handled or event.data != .mouse) continue;
            const mouse = event.data.mouse;
            if (mouse.action != .press or mouse.button != .right) continue;
            if (!box.contains(mouse.position)) continue;
            page.edit_menu.open_at(mouse.position);
            ctx.handle(event, @src());
            ctx.refresh(@src());
            break;
        }
    }
    const picked = try page.edit_menu.draw(ctx, @src(), "comp_kit_edit_menu_card", &EDIT_ROWS);
    if (picked) |index| page.last_edit_pick = index;
}

/// NumberInput: step buttons and an editable numeric field in one control.
fn lower_number_input(ctx: *Context, _: *Window, id: @import("ymui").id.Id, _: Element) Error!void {
    const value = try ctx.state(f64, id, 0, 10);
    _ = try components.NumberInput.new(.none)
        .value(value)
        .min(1)
        .max(100)
        .suffix("s")
        .label("Duration")
        .tag("comp_kit_number")
        .show(ctx, @src());
}

/// OverlayBar: the sideways thumb over the bottom of a code box three times as wide as its view.
fn lower_overlay_bar(ctx: *Context, _: *Window, _: @import("ymui").id.Id, _: Element) Error!void {
    const host = try ctx.make_id(@src(), .none);
    const bar_id = try ctx.make_id(@src(), .none);
    const tree = try elements.open(ctx).begin_and_close(ctx, div().with_id(host)
        .tag("comp_kit_overlay_bar").w(.{ .fixed = 160 }).h(.{ .fixed = 24 }).bg(.code));
    defer tree.end(ctx);
    const target = ctx.target_of(host) orelse return;
    const bar: components.OverlayBar = .{ .offset = 40, .view_width = 160, .content_width = 480 };
    try components.OverlayBar.draw(ctx, bar_id, "comp_kit_overlay_thumb", target.box, true, bar);
}

fn section_icon_buttons(page: *Page, cx: *Cx) Element {
    _ = page;
    return div().flex_col().w_full().gap(.sm).p(.md).bg(.surface).rounded(.card).border_1()
        .child(Label.h3("IconButton & Tooltip"))
        .child(
        div().flex_row().gap(.sm).items_center()
            .child(
                IconButton.new("ib_xs", .refresh)
                    .size(.xs)
                    .tooltip("Refresh (compact 18 px)")
                    .on_click(cx.listener(Page.on_add)),
            )
            .child(
                IconButton.new("ib_sm", .settings)
                    .tag("comp_ib_sm")
                    .size(.sm)
                    .tooltip("Settings (default 22 px)")
                    .on_click(cx.listener(Page.on_add)),
            )
            .child(
                IconButton.new("ib_md", .plus)
                    .size(.md)
                    .primary()
                    .tooltip("Add item (medium 28 px)")
                    .on_click(cx.listener(Page.on_add)),
            )
            .child(
                IconButton.new("ib_lg", .copy)
                    .size(.lg)
                    .secondary()
                    .tooltip("Copy (large 32 px)")
                    .on_click(cx.listener(Page.on_add)),
            )
            .child(IconButton.new("ib_sel", .split).size(.md).selected(true).tooltip("Split"))
            .child(IconButton.new("ib_load", .refresh).size(.md).loading(true).tooltip("Sync"))
            .child(IconButton.new("ib_off", .close).size(.md).disabled(true).tooltip("Off")),
    );
}

fn section_inputs(page: *Page, cx: *Cx) Element {
    return div().flex_col().w_full().gap(.sm).p(.md).bg(.surface).rounded(.card).border_1()
        .child(Label.h3("TextField & Editor"))
        .child(
            div().flex_row().w_full().gap(.md)
                .child(
                    TextField.new(.none).value(&page.input_buf).placeholder("Enter text...")
                        .clear_button(true).element().id("in_plain")
                        .tag("comp_input")
                        .on_change(cx.listener(Page.on_noop)),
                )
                .child(
                    TextField.new(.none).value(&page.invalid_buf).placeholder("Invalid")
                        .invalid(true).element().id("in_err"),
                )
                .child(
                TextField.new(.none).value(&page.disabled_buf).placeholder("Disabled")
                    .disabled(true).element().id("in_off"),
            ),
        )
        .child(
        Editor.new(.none).value(&page.editor_buf).placeholder("Multiline notes...")
            .lines(3).element().id("ed_notes")
            .tag("comp_editor")
            .on_change(cx.listener(Page.on_noop)),
    );
}

fn section_lists(page: *Page, cx: *Cx) Element {
    return div().flex_row().w_full().gap(.md)
        .child(
            div().flex_col().flex_1().gap(.xs).p(.md).bg(.surface).rounded(.card).border_1()
                .child(Label.h3("List & ListItem"))
                .child(
                List.new("simple_list")
                    .child(
                        ListItem.new("li_0")
                            .tag("comp_li_0")
                            .label("Active item")
                            .icon(.file)
                            .selected(page.selected_item == 0)
                            .on_click(cx.listener(Page.pick_item_0)),
                    )
                    .child(
                        ListItem.menu("li_1", "Open command", "Cmd+K")
                            .icon(.search)
                            .selected(page.selected_item == 1)
                            .on_click(cx.listener(Page.pick_item_1)),
                    )
                    .child(
                    ListItem.new("li_2")
                        .label("Disabled row")
                        .icon(.lock)
                        .disabled(true),
                ),
            ),
        )
        .child(
            div().flex_col().flex_1().gap(.xs).p(.md).bg(.surface).rounded(.card).border_1()
                .child(Label.h3("Virtual List"))
                .child(
                List.virtual(Page, "vlist", &VIRTUAL_ROWS, &page.virtual_selection, .{
                    .rows = 3,
                }, page, render_virtual_row).tag("comp_vlist"),
            ),
        )
        .child(
        div().flex_col().flex_1().gap(.xs).p(.md).bg(.surface).rounded(.card).border_1()
            .child(Label.h3("ScrollArea"))
            .child(ScrollArea.new(.{
            .height = .{ .fixed = 96 },
            .content_size = .{ .width = 360, .height = 240 },
            .vertical_tag = "comp_scroll_bar",
        }).tag("comp_scroll").child(
            div().flex_col().gap(.xs)
                .child(Label.small("Wheel or drag the bars to pan both axes."))
                .child(Label.small("The content plane is wider and taller than the view."))
                .child(Label.small("Tracks show only on an axis that overflows.")),
        )),
    );
}

fn section_overlays_tabs(page: *Page, cx: *Cx) Element {
    return div().flex_row().w_full().gap(.md)
        .child(
            div().flex_col().flex_1().gap(.sm).p(.md).bg(.surface).rounded(.card).border_1()
                .child(Label.h3("Popover & Menu"))
                .child(
                    div().flex_row().gap(.sm).items_center()
                        .child(Button.secondary("dialog").label("Open Dialog")
                            .on_click(cx.listener(Page.open_dialog)))
                        .child(Button.secondary("toast").tag("comp_toast_btn")
                        .label("Show Toast")
                        .on_click(cx.listener(Page.push_toast))),
                )
                .child(
                div().flex_row().gap(.sm).items_center()
                    .child(
                        Popover.new().width(200).height(72).element(
                            "comp_pop",
                            &page.popover_open,
                            Button.secondary("pop_trig")
                                .tag("comp_pop_btn")
                                .label("Open Popover")
                                .size(.md)
                                .on_click(cx.listener(Page.toggle_popover)),
                        ).child(Label.new("Anchored popover content")),
                    )
                    .child(
                    Menu.new().element(
                        "comp_menu",
                        &page.menu_open,
                        Button.secondary("menu_trig")
                            .tag("comp_menu_btn")
                            .label("Actions")
                            .trailing_icon(.chevron_down)
                            .size(.md)
                            .on_click(cx.listener(Page.toggle_menu)),
                        &MENU_ITEMS,
                    ).on_pick(cx.listener(Page.on_menu_pick)),
                ),
            ),
        )
        .child(
        div().flex_col().flex_1().gap(.sm).p(.md).bg(.surface).rounded(.card).border_1()
            .child(Label.h3("Tabs"))
            .child(
                Tabs.new(&page.tab_selected, &TAB_LABELS)
                    .variant(.underline)
                    .disabled_items(&TAB_DISABLED)
                    .closable_items(&TAB_CLOSABLE)
                    .element().id("comp_tabs").tag("comp_tabs").size(.md),
            )
            .child(
                Tabs.panel(page.tab_selected, 0).id("tp0")
                    .child(Label.small("Overview tab content").text_color(.muted)),
            )
            .child(
                Tabs.panel(page.tab_selected, 1).id("tp1")
                    .child(Label.small("States tab content").text_color(.muted)),
            )
            .child(
            Tabs.new(&page.pill_selected, &PILL_LABELS).variant(.pill)
                .element().id("comp_pills").size(.sm),
        ),
    );
}

fn render_virtual_row(page: *Page, index: u32, slot: list_file.RowSlot) Element {
    _ = page;
    return div().flex_row().gap(.xs).items_center()
        .child(Icon.new(.file).size(.xs).text_color(slot.color))
        .child(Label.new(VIRTUAL_ROWS[index].label).text_color(slot.color).whitespace_nowrap());
}

fn on_add(page: *Page, cx: *Cx) void {
    page.clicks += 1;
    cx.notify();
}

fn on_noop(_: *Page, cx: *Cx) void {
    cx.notify();
}

fn pick_item_0(page: *Page, cx: *Cx) void {
    page.selected_item = 0;
    cx.notify();
}

fn pick_item_1(page: *Page, cx: *Cx) void {
    page.selected_item = 1;
    cx.notify();
}

fn open_dialog(page: *Page, cx: *Cx) void {
    page.dialog_open = true;
    cx.notify();
}

fn push_toast(page: *Page, cx: *Cx) void {
    _ = page.toasts.push(.{ .text = "Saved changes", .tone = .success }) catch return;
    cx.notify();
}

fn toggle_popover(page: *Page, cx: *Cx) void {
    page.popover_open = !page.popover_open;
    cx.notify();
}

fn toggle_menu(page: *Page, cx: *Cx) void {
    page.menu_open = !page.menu_open;
    cx.notify();
}

fn on_menu_pick(page: *Page, cx: *Cx) void {
    switch (cx.event()) {
        .picked => |idx| page.last_menu_pick = idx,
        else => {},
    }
    cx.notify();
}
