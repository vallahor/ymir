//! Pure helpers for card preview text normalization, grapheme-safe truncation,
//! live model+effort badges, and bounded issue/PR/subagent association chips.
const std = @import("std");
const titan = @import("titan");

const ColorToken = titan.command.ColorToken;

pub const MAX_ASSOCIATIONS: usize = 16;
pub const LABEL_BYTES_MAX: usize = 48;
pub const TITLE_BYTES_MAX: usize = 160;
pub const CHIP_BYTES_MAX: usize = 64;
pub const MODEL_BADGE_BYTES_MAX: usize = 64;

/// Closed set of linked entity kinds shown on sidebar/card association chips.
pub const AssociationKind = enum(u8) {
    issue,
    pr,
    subagent,

    pub fn caption(kind: AssociationKind) []const u8 {
        return switch (kind) {
            .issue => "Issue",
            .pr => "PR",
            .subagent => "Subagent",
        };
    }
};

/// Closed set of lifecycle states for an associated issue, PR, or subagent.
pub const AssociationState = enum(u8) {
    open,
    closed,
    merged,
    running,
    done,
    failed,

    pub fn tone(state: AssociationState) titan.badges.Tone {
        return switch (state) {
            .open, .running => .success,
            .merged, .done => .accent,
            .closed => .neutral,
            .failed => .danger,
        };
    }

    pub fn caption(state: AssociationState) []const u8 {
        return switch (state) {
            .open => "Open",
            .closed => "Closed",
            .merged => "Merged",
            .running => "Running",
            .done => "Done",
            .failed => "Failed",
        };
    }
};

/// Read-only view of one associated issue, PR, or subagent.
pub const Association = struct {
    kind: AssociationKind,
    number: u32 = 0,
    label: []const u8 = "",
    title: []const u8 = "",
    state: AssociationState = .open,
};

/// Inline-stored association entry (bounded, zero heap allocation).
pub const StoredAssociation = struct {
    kind: AssociationKind = .issue,
    number: u32 = 0,
    label_buf: [LABEL_BYTES_MAX]u8 = undefined,
    label_len: u8 = 0,
    title_buf: [TITLE_BYTES_MAX]u8 = undefined,
    title_len: u8 = 0,
    state: AssociationState = .open,

    pub fn view(self: *const StoredAssociation) Association {
        return .{
            .kind = self.kind,
            .number = self.number,
            .label = self.label_buf[0..self.label_len],
            .title = self.title_buf[0..self.title_len],
            .state = self.state,
        };
    }

    fn set_label(self: *StoredAssociation, text: []const u8) void {
        const clipped = clip_grapheme_safe(text, self.label_buf.len);
        @memcpy(self.label_buf[0..clipped.len], clipped);
        self.label_len = @intCast(clipped.len);
    }

    fn set_title(self: *StoredAssociation, text: []const u8) void {
        var stripped_buf: [TITLE_BYTES_MAX * 2]u8 = undefined;
        const stripped = strip_markdown_links_for_preview(text, &stripped_buf);
        const trimmed = std.mem.trim(u8, stripped, " \t\r\n");
        const clipped = clip_grapheme_safe(trimmed, self.title_buf.len);
        @memcpy(self.title_buf[0..clipped.len], clipped);
        self.title_len = @intCast(clipped.len);
    }
};

/// Bounded, stack-allocated list of linked issues, PRs, and subagents (zero heap leaks).
pub const AssociationList = struct {
    items: [MAX_ASSOCIATIONS]StoredAssociation = undefined,
    len: usize = 0,
    overflow: u32 = 0,

    pub fn clear(self: *AssociationList) void {
        self.len = 0;
        self.overflow = 0;
    }

    pub fn count(self: *const AssociationList) usize {
        return self.len;
    }

    pub fn total(self: *const AssociationList) usize {
        return self.len + self.overflow;
    }

    pub fn has_popover(self: *const AssociationList) bool {
        return self.total() >= 2;
    }

    pub fn get(self: *const AssociationList, index: usize) Association {
        return self.items[index].view();
    }

    /// Add one association, deduplicating by (kind, number) or (kind, label).
    /// Upgrades `#N` issue to `PR #N` when the same number is later identified as a PR.
    pub fn append(self: *AssociationList, raw: Association) void {
        var label_buf: [LABEL_BYTES_MAX]u8 = undefined;
        const canonical_label = format_canonical_label(raw, &label_buf);
        if (canonical_label.len == 0) return;

        for (self.items[0..self.len]) |*existing| {
            const same_num = raw.number > 0 and existing.number == raw.number and
                (existing.kind == raw.kind or
                    (existing.kind == .issue and raw.kind == .pr) or
                    (existing.kind == .pr and raw.kind == .issue));
            const same_label = raw.number == 0 and existing.kind == raw.kind and
                std.mem.eql(u8, existing.label_buf[0..existing.label_len], canonical_label);
            if (!same_num and !same_label) continue;

            if (existing.kind == .issue and raw.kind == .pr) {
                existing.kind = .pr;
                existing.set_label(canonical_label);
            }
            if (existing.title_len == 0 and raw.title.len > 0) {
                existing.set_title(raw.title);
            }
            return;
        }

        if (self.len >= MAX_ASSOCIATIONS) {
            self.overflow += 1;
            return;
        }
        var slot: StoredAssociation = .{
            .kind = raw.kind,
            .number = raw.number,
            .state = raw.state,
        };
        slot.set_label(canonical_label);
        if (raw.title.len > 0) slot.set_title(raw.title);
        self.items[self.len] = slot;
        self.len += 1;
    }

    /// Merge all entries from `other` into `self`, preserving deduplication and bounds.
    pub fn merge(self: *AssociationList, other: *const AssociationList) void {
        for (0..other.len) |i| {
            self.append(other.get(i));
        }
        self.overflow +|= other.overflow;
    }

    /// Format the single compact chip text:
    /// - 0 items -> ""
    /// - 1 item  -> "#123" or "PR #45"
    /// - N >= 2  -> "#123 +3" or "PR #45 +2"
    pub fn format_chip(self: *const AssociationList, buf: *[CHIP_BYTES_MAX]u8) []const u8 {
        if (self.len == 0) return "";
        const first = self.items[0].view();
        const extra = self.total() -| 1;
        if (extra == 0) {
            const clipped = clip_grapheme_safe(first.label, buf.len);
            @memcpy(buf[0..clipped.len], clipped);
            return buf[0..clipped.len];
        }
        return std.mem.print(buf, "{s} +{d}", .{ first.label, extra }) catch first.label;
    }

    /// Extract `#123`, `PR #45`, `pull/45`, `issues/123`, `fix{issue="#123"}`, and
    /// `fix{pr="#456"}` references from `text` into `self`.
    pub fn extract_from_text(
        self: *AssociationList,
        text: []const u8,
        default_title: []const u8,
        default_state: AssociationState,
    ) void {
        if (text.len == 0) return;
        var i: usize = 0;
        while (i < text.len) {
            // Pattern 1: explicit `fix{issue=...}`, `pr="#456"`, `issues/123`, `pull/45`.
            if (match_keyword_ref(text, i)) |hit| {
                self.append(.{
                    .kind = hit.kind,
                    .number = hit.number,
                    .title = default_title,
                    .state = default_state,
                });
                i = hit.next_index;
                continue;
            }
            // Pattern 2: `#123` (or `PR #45`)
            if (text[i] == '#') {
                if (i == 0 or is_ref_boundary_before(text[i - 1])) {
                    if (parse_ref_number(text, i + 1)) |parsed| {
                        const kind: AssociationKind = if (preceded_by_pr_word(text[0..i]))
                            .pr
                        else
                            .issue;
                        self.append(.{
                            .kind = kind,
                            .number = parsed.number,
                            .title = default_title,
                            .state = default_state,
                        });
                        i = parsed.end;
                        continue;
                    }
                }
            }
            i += 1;
        }
    }
};

fn format_canonical_label(raw: Association, buf: *[LABEL_BYTES_MAX]u8) []const u8 {
    if (raw.label.len > 0) return raw.label;
    return switch (raw.kind) {
        .issue => if (raw.number > 0)
            std.mem.print(buf, "#{d}", .{raw.number}) catch ""
        else
            "",
        .pr => if (raw.number > 0)
            std.mem.print(buf, "PR #{d}", .{raw.number}) catch ""
        else
            "",
        .subagent => if (raw.title.len > 0)
            clip_grapheme_safe(raw.title, buf.len)
        else
            "subagent",
    };
}

const KeywordRef = struct {
    kind: AssociationKind,
    number: u32,
    next_index: usize,
};

fn match_keyword_ref(text: []const u8, start: usize) ?KeywordRef {
    if (start > 0 and std.ascii.isAlphanumeric(text[start - 1])) return null;
    const patterns = [_]struct { word: []const u8, kind: AssociationKind }{
        .{ .word = "issues/", .kind = .issue },
        .{ .word = "issue=", .kind = .issue },
        .{ .word = "pull/", .kind = .pr },
        .{ .word = "pulls/", .kind = .pr },
        .{ .word = "pr=", .kind = .pr },
    };
    for (patterns) |pat| {
        if (start + pat.word.len >= text.len) continue;
        if (!std.ascii.eqlIgnoreCase(text[start .. start + pat.word.len], pat.word)) continue;
        var pos = start + pat.word.len;
        if (pos < text.len and (text[pos] == '"' or text[pos] == '\'')) pos += 1;
        if (pos < text.len and text[pos] == '#') pos += 1;
        const parsed = parse_ref_number(text, pos) orelse continue;
        return .{
            .kind = pat.kind,
            .number = parsed.number,
            .next_index = parsed.end,
        };
    }
    return null;
}

const ParsedNumber = struct {
    number: u32,
    end: usize,
};

fn parse_ref_number(text: []const u8, start: usize) ?ParsedNumber {
    if (start >= text.len or !std.ascii.isDigit(text[start])) return null;
    var end = start;
    while (end < text.len and std.ascii.isDigit(text[end])) : (end += 1) {}
    // Reject hex colors (#123abc) or identifier suffixes (#123foo).
    if (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '_')) return null;
    if (end - start > 9) return null;
    const num = std.fmt.parseInt(u32, text[start..end], 10) catch return null;
    if (num == 0) return null;
    return .{ .number = num, .end = end };
}

fn is_ref_boundary_before(b: u8) bool {
    return switch (b) {
        ' ', '\t', '\r', '\n', '(', '[', '{', ',', ':', ';', '/', '"', '\'', '=', '-', '+' => true,
        else => false,
    };
}

fn preceded_by_pr_word(before: []const u8) bool {
    var end = before.len;
    while (end > 0 and (before[end - 1] == ' ' or before[end - 1] == '\t' or
        before[end - 1] == '"' or before[end - 1] == '\'' or before[end - 1] == '='))
    {
        end -= 1;
    }
    const trimmed = before[0..end];
    const tags = [_][]const u8{ "pr", "pull" };
    for (tags) |tag| {
        if (trimmed.len < tag.len) continue;
        const head = trimmed.len - tag.len;
        if (head > 0 and std.ascii.isAlphanumeric(trimmed[head - 1])) continue;
        if (std.ascii.eqlIgnoreCase(trimmed[head..], tag)) return true;
    }
    return false;
}

/// Pure helper: replaces Markdown `[label](url)` links (including `file:///...` and `https://...`)
/// with `label` before preview truncation so long paths never eat the preview or drop a verdict.
pub fn strip_markdown_links_for_preview(text: []const u8, out: []u8) []const u8 {
    if (out.len == 0 or text.len == 0) return "";
    var written: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '[') {
            if (parse_markdown_link(text, i)) |link| {
                const avail = out.len - written;
                if (avail == 0) break;
                const clipped = clip_grapheme_safe(link.label, avail);
                @memcpy(out[written..][0..clipped.len], clipped);
                written += clipped.len;
                i = link.end;
                continue;
            }
        }
        const seq = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const step_end = @min(text.len, i + seq);
        const bytes = text[i..step_end];
        if (written + bytes.len > out.len) {
            return clip_grapheme_safe(out[0..written], written);
        }
        @memcpy(out[written..][0..bytes.len], bytes);
        written += bytes.len;
        i = step_end;
    }
    return clip_grapheme_safe(out[0..written], written);
}

const MarkdownLink = struct {
    label: []const u8,
    end: usize,
};

fn parse_markdown_link(text: []const u8, open_bracket: usize) ?MarkdownLink {
    if (open_bracket >= text.len or text[open_bracket] != '[') return null;
    // Find matching ']' on the same line, allowing balanced inner brackets.
    var bracket_depth: usize = 1;
    var pos = open_bracket + 1;
    while (pos < text.len and bracket_depth > 0) : (pos += 1) {
        const b = text[pos];
        if (b == '\n' or b == '\r') return null;
        if (b == '\\' and pos + 1 < text.len) {
            pos += 1;
            continue;
        }
        if (b == '[') {
            bracket_depth += 1;
        } else if (b == ']') {
            bracket_depth -= 1;
            if (bracket_depth == 0) break;
        }
    }
    if (bracket_depth != 0 or pos >= text.len or text[pos] != ']') return null;
    const label = text[open_bracket + 1 .. pos];
    if (label.len == 0) return null;
    const open_paren = pos + 1;
    if (open_paren >= text.len or text[open_paren] != '(') return null;

    // Find matching ')' with balanced inner parentheses (e.g., Wikipedia or file paths).
    var paren_depth: usize = 1;
    var u = open_paren + 1;
    while (u < text.len and paren_depth > 0) : (u += 1) {
        const b = text[u];
        if (b == '\n' or b == '\r') return null;
        if (b == '\\' and u + 1 < text.len) {
            u += 1;
            continue;
        }
        if (b == '(') {
            paren_depth += 1;
        } else if (b == ')') {
            paren_depth -= 1;
            if (paren_depth == 0) break;
        }
    }
    if (paren_depth != 0 or u >= text.len or text[u] != ')') return null;
    const url = text[open_paren + 1 .. u];
    if (url.len == 0) return null;
    return .{
        .label = label,
        .end = u + 1,
    };
}

/// Grapheme-cluster-safe UTF-8 prefix truncation: never splits UTF-8 codepoints,
/// combining marks (e.g. `e` + U+0301), ZWJ sequences, emoji modifiers, or
/// regional-indicator flag pairs (`🇺🇸`) in half.
pub fn clip_grapheme_safe(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    if (max_bytes == 0) return "";

    var safe_end: usize = 0;
    var i: usize = 0;
    var prev_cp: ?u21 = null;
    var ri_odd = false;

    while (i < text.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(text[i]) catch {
            // Invalid UTF-8 byte: stop before splitting or emitting invalid data.
            break;
        };
        if (i + seq_len > text.len) break;
        const cp = std.unicode.utf8Decode(text[i .. i + seq_len]) catch break;

        const starts_new_cluster = if (prev_cp) |prev|
            !continues_grapheme_cluster(prev, cp, ri_odd)
        else
            true;

        if (starts_new_cluster) {
            if (i <= max_bytes) {
                safe_end = i;
            }
            if (i >= max_bytes) {
                return text[0..safe_end];
            }
        }

        if (is_regional_indicator(cp)) {
            ri_odd = if (starts_new_cluster) true else !ri_odd;
        } else {
            ri_odd = false;
        }
        prev_cp = cp;
        i += seq_len;

        if (i > max_bytes) {
            return text[0..safe_end];
        }
    }
    if (i <= max_bytes) return text[0..i];
    return text[0..safe_end];
}

fn continues_grapheme_cluster(prev: u21, next: u21, ri_odd: bool) bool {
    // CRLF stays one grapheme cluster.
    if (prev == '\r' and next == '\n') return true;
    // Never join across line breaks or controls.
    if (prev == '\n' or prev == '\r' or next == '\n' or next == '\r') return false;
    // ZWJ joins both before and after (e.g. family, technologist, flag emoji).
    if (prev == 0x200D or next == 0x200D) return true;
    // Regional indicator pairs (flags like 🇺🇸): odd RI joins the second RI.
    if (is_regional_indicator(prev) and is_regional_indicator(next) and ri_odd) return true;
    // Extending characters: combining marks, variation selectors, skin tones, tags.
    if (is_grapheme_extend(next)) return true;
    return false;
}

fn is_regional_indicator(cp: u21) bool {
    return cp >= 0x1F1E6 and cp <= 0x1F1FF;
}

fn is_grapheme_extend(cp: u21) bool {
    return switch (cp) {
        // Combining Diacritical Marks & Extended/Supplement/Symbols/Half Marks
        0x0300...0x036F,
        0x0483...0x0489,
        0x0591...0x05BD,
        0x05BF,
        0x05C1...0x05C2,
        0x05C4...0x05C5,
        0x05C7,
        0x0610...0x061A,
        0x064B...0x065F,
        0x0670,
        0x0900...0x0903,
        0x093A...0x094F,
        0x0951...0x0957,
        0x0962...0x0963,
        0x1AB0...0x1AFF,
        0x1DC0...0x1DFF,
        0x200C, // ZWNJ
        0x20D0...0x20FF, // Combining marks for symbols (incl. keycap U+20E3)
        0xFE00...0xFE0F, // Variation selectors VS1..VS16
        0xFE20...0xFE2F, // Combining half marks
        0x1F3FB...0x1F3FF, // Emoji skin-tone Fitzpatrick modifiers
        0xE0020...0xE007F, // Tag characters (subdivision flags)
        0xE0100...0xE01EF, // Variation selectors supplement
        => true,
        else => false,
    };
}

/// Format a compact live model + effort badge (e.g. "Neon High", "Opus High", "Sonnet Medium").
/// Returns "" when `model` is empty so rows without model metadata stay unchanged.
pub fn format_model_effort_badge(
    model: []const u8,
    effort: []const u8,
    out: *[MODEL_BADGE_BYTES_MAX]u8,
) []const u8 {
    const trimmed_model = std.mem.trim(u8, model, " \t\r\n");
    if (trimmed_model.len == 0) return "";
    const short_model = compact_model_display(trimmed_model);
    const trimmed_effort = std.mem.trim(u8, effort, " \t\r\n");
    const effort_display = format_effort_display(trimmed_effort);
    if (effort_display.len == 0) {
        const clipped = clip_grapheme_safe(short_model, out.len);
        @memcpy(out[0..clipped.len], clipped);
        return out[0..clipped.len];
    }
    return std.mem.print(out, "{s} {s}", .{ short_model, effort_display }) catch
        clip_grapheme_safe(short_model, out.len);
}

fn compact_model_display(raw_model: []const u8) []const u8 {
    const stripped = if (std.mem.indexOfScalar(u8, raw_model, '/')) |slash|
        if (slash + 1 < raw_model.len) raw_model[slash + 1 ..] else raw_model
    else
        raw_model;

    const known = [_]struct { needle: []const u8, display: []const u8 }{
        .{ .needle = "neon", .display = "Neon" },
        .{ .needle = "opus", .display = "Opus" },
        .{ .needle = "sonnet", .display = "Sonnet" },
        .{ .needle = "haiku", .display = "Haiku" },
        .{ .needle = "astra", .display = "Astra" },
        .{ .needle = "codex", .display = "Codex" },
        .{ .needle = "flash", .display = "Flash" },
    };
    for (known) |entry| {
        if (contains_ascii_icase(stripped, entry.needle)) return entry.display;
    }
    return stripped;
}

fn contains_ascii_icase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn format_effort_display(effort: []const u8) []const u8 {
    if (effort.len == 0) return "";
    const EffortTag = enum {
        adaptive,
        none,
        off,
        minimal,
        low,
        medium,
        high,
        xhigh,
        max,
    };
    const parsed = std.meta.stringToEnum(EffortTag, effort) orelse {
        if (std.ascii.eqlIgnoreCase(effort, "adaptive") or
            std.ascii.eqlIgnoreCase(effort, "none") or
            std.ascii.eqlIgnoreCase(effort, "off")) return "";
        if (std.ascii.eqlIgnoreCase(effort, "minimal")) return "Minimal";
        if (std.ascii.eqlIgnoreCase(effort, "low")) return "Low";
        if (std.ascii.eqlIgnoreCase(effort, "medium")) return "Medium";
        if (std.ascii.eqlIgnoreCase(effort, "high")) return "High";
        if (std.ascii.eqlIgnoreCase(effort, "xhigh")) return "XHigh";
        if (std.ascii.eqlIgnoreCase(effort, "max")) return "Max";
        return effort;
    };
    return switch (parsed) {
        .adaptive, .none, .off => "",
        .minimal => "Minimal",
        .low => "Low",
        .medium => "Medium",
        .high => "High",
        .xhigh => "XHigh",
        .max => "Max",
    };
}

const testing = std.testing;

test "card_associations: strip_markdown_links_for_preview preserves labels and final verdict" {
    var out: [96]u8 = undefined;
    const input =
        "Reviewed [sidebar_card.zig](file:///Users/dev/workspace/super/long/nested/" ++
        "directory/tree/ui/app/sidebar_card.zig#L120-L180) and " ++
        "[PR #45](https://github.com/org/repo/pull/45) — PASS";
    const stripped = strip_markdown_links_for_preview(input, &out);
    try testing.expectEqualStrings("Reviewed sidebar_card.zig and PR #45 — PASS", stripped);

    // Truncating after stripping keeps the final verdict intact.
    const clipped = clip_grapheme_safe(stripped, 64);
    try testing.expect(std.mem.indexOf(u8, clipped, "PASS") != null);
    try testing.expect(std.mem.indexOf(u8, clipped, "file:///") == null);

    // Balanced parentheses in URL and malformed bracket preserved safely.
    var out2: [128]u8 = undefined;
    const nested = "See [Spec](https://example.com/a_(b)) and [unclosed(url";
    try testing.expectEqualStrings(
        "See Spec and [unclosed(url",
        strip_markdown_links_for_preview(nested, &out2),
    );
}

test "card_associations: clip_grapheme_safe never splits UTF-8, combining marks, ZWJ, or flags" {
    // ASCII
    try testing.expectEqualStrings("hel", clip_grapheme_safe("hello", 3));
    try testing.expectEqualStrings("hello", clip_grapheme_safe("hello", 10));

    // Precomposed accented UTF-8: "café" = 5 bytes (é = C3 A9)
    const cafe_pre = "caf\u{00E9}";
    try testing.expectEqualStrings("caf", clip_grapheme_safe(cafe_pre, 4));
    try testing.expectEqualStrings(cafe_pre, clip_grapheme_safe(cafe_pre, 5));

    // Combining mark: "cafe" + U+0301 = 6 bytes; e + combining acute is bytes 3..6
    const cafe_comb = "cafe\u{0301}";
    try testing.expectEqualStrings("caf", clip_grapheme_safe(cafe_comb, 4));
    try testing.expectEqualStrings("caf", clip_grapheme_safe(cafe_comb, 5));
    try testing.expectEqualStrings(cafe_comb, clip_grapheme_safe(cafe_comb, 6));

    // ZWJ family emoji: "a👨‍👩‍👧b"
    const zwj = "a\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}b";
    try testing.expectEqualStrings("a", clip_grapheme_safe(zwj, 1));
    try testing.expectEqualStrings("a", clip_grapheme_safe(zwj, 5));
    try testing.expectEqualStrings("a", clip_grapheme_safe(zwj, 12));
    try testing.expectEqualStrings("a", clip_grapheme_safe(zwj, 18));
    try testing.expectEqualStrings(
        "a\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}",
        clip_grapheme_safe(zwj, 19),
    );
    try testing.expectEqualStrings(zwj, clip_grapheme_safe(zwj, 20));

    // Regional-indicator flags: "🇺🇸🇬🇧" (8 bytes each)
    const flags = "\u{1F1FA}\u{1F1F8}\u{1F1EC}\u{1F1E7}";
    try testing.expectEqualStrings("", clip_grapheme_safe(flags, 4));
    try testing.expectEqualStrings("", clip_grapheme_safe(flags, 7));
    try testing.expectEqualStrings("\u{1F1FA}\u{1F1F8}", clip_grapheme_safe(flags, 8));
    try testing.expectEqualStrings("\u{1F1FA}\u{1F1F8}", clip_grapheme_safe(flags, 12));
    try testing.expectEqualStrings(flags, clip_grapheme_safe(flags, 16));
}

test "card_associations: AssociationList formats 0, 1, and multi-item chips and extracts fix refs" {
    var list: AssociationList = .{};
    var chip_buf: [CHIP_BYTES_MAX]u8 = undefined;

    // 0 items -> empty
    try testing.expectEqualStrings("", list.format_chip(&chip_buf));
    try testing.expect(!list.has_popover());

    // 1 item -> direct chip
    list.append(.{ .kind = .issue, .number = 123, .title = "Fix card preview", .state = .open });
    try testing.expectEqual(@as(usize, 1), list.count());
    try testing.expectEqualStrings("#123", list.format_chip(&chip_buf));
    try testing.expect(!list.has_popover());

    // 4 items -> "#123 +3" + popover enabled
    list.append(.{ .kind = .pr, .number = 45, .title = "Sidebar polish", .state = .merged });
    list.append(.{ .kind = .issue, .number = 200, .title = "Waiting indicator", .state = .open });
    list.append(.{
        .kind = .subagent,
        .label = "reviewer",
        .title = "Review diff",
        .state = .running,
    });
    try testing.expectEqual(@as(usize, 4), list.count());
    try testing.expectEqualStrings("#123 +3", list.format_chip(&chip_buf));
    try testing.expect(list.has_popover());
    try testing.expectEqualStrings("PR #45", list.get(1).label);
    try testing.expectEqual(AssociationState.merged, list.get(1).state);

    // Extraction from fix{issue=...}, fix{pr=...}, PR #45, and hex rejection
    var extracted: AssociationList = .{};
    extracted.extract_from_text(
        "fix{pr=\"#456\"} fix{issue=\"#123\"} refs PR #45 color #123abc #fff",
        "Lane task",
        .open,
    );
    try testing.expectEqual(@as(usize, 3), extracted.count());
    try testing.expectEqualStrings("PR #456", extracted.get(0).label);
    try testing.expectEqual(AssociationKind.pr, extracted.get(0).kind);
    try testing.expectEqualStrings("#123", extracted.get(1).label);
    try testing.expectEqual(AssociationKind.issue, extracted.get(1).kind);
    try testing.expectEqualStrings("PR #45", extracted.get(2).label);
    try testing.expectEqualStrings("PR #456 +2", extracted.format_chip(&chip_buf));
}

test "card_associations: format_model_effort_badge formats live model and effort" {
    var buf: [MODEL_BADGE_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings(
        "Neon High",
        format_model_effort_badge("antigravity/gemini-4-neon", "high", &buf),
    );
    try testing.expectEqualStrings(
        "Opus High",
        format_model_effort_badge("anthropic/claude-opus-4-6", "high", &buf),
    );
    try testing.expectEqualStrings(
        "Sonnet",
        format_model_effort_badge("anthropic/claude-sonnet-4-5", "adaptive", &buf),
    );
    try testing.expectEqualStrings("", format_model_effort_badge("", "high", &buf));
}
