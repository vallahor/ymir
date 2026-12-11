const std = @import("std");
const recall_file = @import("recall.zig");

const testing = std.testing;
const gpa = testing.allocator;
const Recall = recall_file.Recall;

test "state recall: the prompt list" {
    const list = try recall_file.prompt_list(gpa, &.{ "a", "b", "b", "  ", "c", " b ", "", "c" });
    defer gpa.free(list);
    // Consecutive equals (after a trim) and blanks go; newest first.
    try testing.expectEqual(5, list.len);
    try testing.expectEqualStrings("c", list[0]);
    try testing.expectEqualStrings("b", list[1]);
    try testing.expectEqualStrings("c", list[2]);
    try testing.expectEqualStrings("b", list[3]);
    try testing.expectEqualStrings("a", list[4]);
    const none = try recall_file.prompt_list(gpa, &.{});
    defer gpa.free(none);
    try testing.expectEqual(0, none.len);
}

test "state recall: a walk and the draft" {
    var r: Recall = .{};
    defer r.deinit(gpa);
    const list: []const []const u8 = &.{ "third", "second\nline", "first" }; // newest first
    var shown = (try r.up(gpa, list, "my draft", 3)).?;
    try testing.expect(r.active);
    try testing.expectEqualStrings("third", shown.text);
    try testing.expectEqual(5, shown.caret);
    shown = (try r.up(gpa, list, "third", 5)).?;
    try testing.expectEqualStrings("second\nline", shown.text);
    shown = (try r.up(gpa, list, shown.text, 0)).?;
    try testing.expectEqualStrings("first", shown.text);
    // The oldest: it stays.
    try testing.expect(try r.up(gpa, list, shown.text, 0) == null);
    try testing.expect(r.active);
    shown = r.down(list).?;
    try testing.expectEqualStrings("second\nline", shown.text);
    try testing.expectEqual("second\nline".len, shown.caret);
    shown = r.down(list).?;
    try testing.expectEqualStrings("third", shown.text);
    // Past the newest: the draft, its text and caret as left.
    shown = r.down(list).?;
    try testing.expectEqualStrings("my draft", shown.text);
    try testing.expectEqual(3, shown.caret);
    try testing.expect(!r.active);
    // Not browsing: nothing.
    try testing.expect(r.down(list) == null);
}

test "state recall: a cancel and an edit" {
    var r: Recall = .{};
    defer r.deinit(gpa);
    const list: []const []const u8 = &.{ "p1", "p0" };
    _ = try r.up(gpa, list, "draft", 2);
    _ = try r.up(gpa, list, "p1", 2);
    // Escape.
    var shown = r.cancel().?;
    try testing.expect(!r.active);
    try testing.expectEqualStrings("draft", shown.text);
    try testing.expectEqual(2, shown.caret);
    try testing.expect(r.cancel() == null);
    // An edit leaves browsing: the shown text stays, the draft is dropped, and the next Up
    // starts again from the newest.
    _ = try r.up(gpa, list, "draft", 0);
    r.set_shown(111);
    try testing.expect(!r.edited(111));
    try testing.expect(r.active);
    try testing.expect(r.edited(222));
    try testing.expect(!r.active);
    try testing.expectEqualStrings("", r.draft.items);
    shown = (try r.up(gpa, list, "p1 edited", 9)).?;
    try testing.expectEqualStrings("p1", shown.text);
    shown = r.down(list).?;
    try testing.expectEqualStrings("p1 edited", shown.text);
    // Not browsing: never an edit.
    try testing.expect(!r.edited(5));
}

test "state recall: an empty list" {
    var r: Recall = .{};
    defer r.deinit(gpa);
    const shown = try r.up(gpa, &.{}, "draft", 1);
    try testing.expect(shown == null);
    try testing.expect(!r.active);
}

test "state recall: an empty draft comes back" {
    // An empty composer: Up shows the newest, Down gives the empty text back.
    var r: Recall = .{};
    defer r.deinit(gpa);
    const list: []const []const u8 = &.{"p"};
    _ = try r.up(gpa, list, "", 0);
    const shown = r.down(list).?;
    try testing.expectEqualStrings("", shown.text);
    try testing.expectEqual(0, shown.caret);
}

test "state recall: the line conditions" {
    try testing.expect(recall_file.up_ok(true, 3, false)); // an empty composer
    try testing.expect(recall_file.up_ok(false, 0, false)); // the first visual line
    try testing.expect(!recall_file.up_ok(false, 1, false)); // in a text of many lines: plain Up
    try testing.expect(!recall_file.up_ok(false, 0, true)); // a selection keeps its Up
    try testing.expect(!recall_file.up_ok(true, 0, true));
    try testing.expect(recall_file.down_ok(true, 2, 3, false)); // browsing, the last line
    try testing.expect(recall_file.down_ok(true, 0, 1, false));
    try testing.expect(!recall_file.down_ok(true, 1, 3, false));
    try testing.expect(!recall_file.down_ok(false, 2, 3, false)); // not browsing: plain Down
    try testing.expect(!recall_file.down_ok(true, 2, 3, true));
}
