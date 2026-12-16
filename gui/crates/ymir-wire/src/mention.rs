//! The mentions and completion tokens of a prompt, as `ui/app/mention.zig` and
//! `ui/app/slash_menu.zig` read them. Pure text work on byte offsets; no I/O.
//!
//! A mention starts with a `files` trigger (`@` by default) at the start of the text or after a
//! space, outside code spans and fences. Its forms:
//! - `@path` and `@"path with spaces"`: a file of the project.
//! - `@path:name:name`: deferred symbol selectors; `@path:name@` (closing `@`) is eager.
//! - `@:name`: no path: the declarations of the whole project.
//!
//! `/word` as the whole first word is a slash command; `$name` (or `/name` mid-prompt) is a skill.

/// The bytes from the trigger to the caret that a mention may have: a longer one has no popup.
pub const SCAN_MAX: usize = 4096;
/// The server takes a query of at most 256 bytes.
pub const QUERY_BYTES_MAX: usize = 256;
/// A longer path is not kept.
pub const PATH_BYTES_MAX: usize = 1024;
/// The bytes a command or skill filter may have.
pub const FILTER_BYTES_MAX: usize = 64;
/// A fence of backquotes or tildes has at least three.
const FENCE_MIN: usize = 3;
/// A fence may have up to three spaces before it.
const FENCE_INDENT_MAX: usize = 3;
/// A session mention: its colon is part of the path.
const SESSION_PREFIX: &str = "ymir:";
/// A subagent mention (`@subagent:yw_…`): its colon is part of the path too.
const SUBAGENT_PREFIX: &str = "subagent:";

/// What a trigger symbol opens.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TriggerAction {
    Files,
    Commands,
    Skills,
    Bash,
    Off,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Trigger {
    pub symbol: char,
    pub action: TriggerAction,
}

/// The default trigger table (`ui/app/state.zig`).
pub const TRIGGERS_DEFAULT: [Trigger; 5] = [
    Trigger {
        symbol: '@',
        action: TriggerAction::Files,
    },
    Trigger {
        symbol: '/',
        action: TriggerAction::Commands,
    },
    Trigger {
        symbol: '$',
        action: TriggerAction::Skills,
    },
    Trigger {
        symbol: '!',
        action: TriggerAction::Bash,
    },
    Trigger {
        symbol: '#',
        action: TriggerAction::Off,
    },
];

/// The action of the row with this symbol; the last row wins; `Off` when none has it.
fn action_of(triggers: &[Trigger], symbol: char) -> TriggerAction {
    triggers
        .iter()
        .rev()
        .find(|row| row.symbol == symbol)
        .map_or(TriggerAction::Off, |row| row.action)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Status {
    /// A path alone.
    Plain,
    /// A path and selectors that each name a declaration or a kind.
    Valid,
    /// An open quote, no selector yet, or `$` alone.
    Incomplete,
    /// A selector that names no declaration and no kind.
    Invalid,
}

/// A mention in a text: byte offsets into it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Mention {
    pub start: usize,
    pub end: usize,
    /// The path, without its quotes.
    pub path_start: usize,
    pub path_end: usize,
    /// The selectors after the first colon, before a closing `@`; `None`: a path alone.
    pub selectors: Option<(usize, usize)>,
    /// A closing `@`: the source goes in the prompt.
    pub eager: bool,
    pub quoted: bool,
    pub status: Status,
}

impl Mention {
    pub fn path<'a>(&self, text: &'a str) -> &'a str {
        &text[self.path_start..self.path_end]
    }

    pub fn selectors<'a>(&self, text: &'a str) -> &'a str {
        self.selectors.map_or("", |(start, end)| &text[start..end])
    }
}

fn char_at(text: &str, at: usize) -> Option<char> {
    text[at..].chars().next()
}

fn char_before(text: &str, at: usize) -> Option<char> {
    text[..at].chars().next_back()
}

fn is_space(c: char) -> bool {
    c.is_whitespace()
}

fn fence_line_start(text: &str, at: usize) -> bool {
    let bytes = text.as_bytes();
    let mut start = at;
    while start > 0 && at - start <= FENCE_INDENT_MAX && bytes[start - 1] == b' ' {
        start -= 1;
    }
    at - start <= FENCE_INDENT_MAX && (start == 0 || bytes[start - 1] == b'\n')
}

/// The first mention that starts at or after `from`. The scan starts at the text's start, so a
/// code span before `from` still hides the mentions in it.
pub fn next(text: &str, from: usize, triggers: &[Trigger]) -> Option<Mention> {
    let bytes = text.as_bytes();
    let mut fence = 0u8;
    let mut fence_width = 0usize;
    let mut at = 0usize;
    while at < bytes.len() {
        let byte = bytes[at];
        if byte == b'`' || (byte == b'~' && fence_line_start(text, at)) {
            let mut end = at;
            while end < bytes.len() && bytes[end] == byte {
                end += 1;
            }
            let width = end - at;
            if byte == b'`' || width >= FENCE_MIN {
                if fence == 0 {
                    fence = byte;
                    fence_width = width;
                } else if fence == byte
                    && (fence_width == width
                        || (fence_width >= FENCE_MIN
                            && width >= fence_width
                            && fence_line_start(text, at)))
                {
                    fence = 0;
                    fence_width = 0;
                }
                at = end;
                continue;
            }
        }
        let c = char_at(text, at)?;
        let boundary = char_before(text, at).is_none_or(is_space);
        if fence == 0 && boundary && action_of(triggers, c) == TriggerAction::Files {
            let found = mention_at(text, at, c.len_utf8());
            if found.start >= from {
                return Some(found);
            }
            at = found.end.max(at + c.len_utf8());
            continue;
        }
        at += c.len_utf8();
    }
    None
}

/// The mention whose trigger, `symbol_len` bytes, is at `start`.
fn mention_at(text: &str, start: usize, symbol_len: usize) -> Mention {
    let bytes = text.as_bytes();
    let len = bytes.len();
    let mut at = start + symbol_len;
    let mut mention = Mention {
        start,
        end: at,
        path_start: at,
        path_end: at,
        selectors: None,
        eager: false,
        quoted: false,
        status: Status::Plain,
    };
    if at < len && bytes[at] == b'"' {
        mention.quoted = true;
        at += 1;
        mention.path_start = at;
        while at < len && bytes[at] != b'"' && bytes[at] != b'\n' {
            at += 1;
        }
        mention.path_end = at;
        if at == len || bytes[at] != b'"' {
            mention.end = at;
            mention.status = Status::Incomplete;
            return mention;
        }
        at += 1;
    } else {
        let prefixed = |prefix: &str| {
            text[at..]
                .get(..prefix.len())
                .is_some_and(|p| p.eq_ignore_ascii_case(prefix))
        };
        let session = prefixed(SESSION_PREFIX) || prefixed(SUBAGENT_PREFIX);
        while let Some(c) = char_at(text, at) {
            if is_space(c) || c == '`' {
                break;
            }
            if c == ':' && !session {
                // Only a first ASCII drive letter before a slash keeps its colon.
                let drive = at == mention.path_start + 1
                    && bytes[mention.path_start].is_ascii_alphabetic()
                    && at + 1 < len
                    && (bytes[at + 1] == b'/' || bytes[at + 1] == b'\\');
                if !drive {
                    break;
                }
            }
            at += c.len_utf8();
        }
        mention.path_end = at;
    }
    if at >= len || bytes[at] != b':' {
        mention.end = at;
        return mention;
    }
    at += 1;
    let selectors_start = at;
    while let Some(c) = char_at(text, at) {
        if is_space(c) || c == '`' {
            break;
        }
        at += c.len_utf8();
    }
    mention.end = at;
    let mut last = at;
    if last > selectors_start && bytes[last - 1] == b'@' {
        mention.eager = true;
        last -= 1;
    }
    mention.selectors = Some((selectors_start, last));
    mention.status = Status::Valid;
    let selectors = &text[selectors_start..last];
    let mut any = false;
    for selector in selectors.split(':').filter(|s| !s.is_empty()) {
        any = true;
        if selector == "$" {
            mention.status = Status::Incomplete;
        } else if !selector_valid(selector) {
            mention.status = Status::Invalid;
            return mention;
        }
    }
    if !any {
        mention.status = Status::Incomplete;
    }
    mention
}

/// A kind (`$` and letters), or a name: dotted parts of letters, `_` and `$`, with digits after
/// the first character.
fn selector_valid(selector: &str) -> bool {
    if let Some(kind) = selector.strip_prefix('$') {
        return !kind.is_empty() && kind.chars().all(is_letter);
    }
    let mut first = true;
    for c in selector.chars() {
        if !first && c == '.' {
            first = true;
            continue;
        }
        let later = !first && c.is_ascii_digit();
        if !(is_letter(c) || c == '_' || c == '$' || later) {
            return false;
        }
        first = false;
    }
    !first
}

fn is_letter(c: char) -> bool {
    c.is_alphanumeric() && !c.is_ascii_digit()
}

/// A path that a quoted mention can hold: quotes have no escape.
pub fn path_representable(path: &str) -> bool {
    !path.contains(['"', '\n', '\r'])
}

fn path_needs_quotes(path: &str) -> bool {
    path.chars().any(|c| is_space(c) || c == ':' || c == '`')
}

/// The mention part the caret is in: the path, or one selector.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Active {
    pub mention: Mention,
    pub caret: usize,
    /// The typed part: from here to the caret.
    pub query_start: usize,
    /// The selector that holds the caret, whole; `None`: the caret is in the path.
    pub selector: Option<(usize, usize)>,
}

impl Active {
    pub fn query<'a>(&self, text: &'a str) -> &'a str {
        &text[self.query_start..self.caret]
    }
}

/// The mention part the caret is in, or `None`.
pub fn active_at(text: &str, caret: usize, triggers: &[Trigger]) -> Option<Active> {
    if caret > text.len() || !text.is_char_boundary(caret) {
        return None;
    }
    let bytes = text.as_bytes();
    let mut from = 0;
    loop {
        let mention = next(text, from, triggers)?;
        if mention.start >= caret {
            return None;
        }
        from = mention.end.max(mention.start + 1);
        if caret > mention.end {
            continue;
        }
        if caret - mention.start > SCAN_MAX {
            return None;
        }
        let mut active = Active {
            mention,
            caret,
            query_start: mention.path_start,
            selector: None,
        };
        if let Some((selectors_start, selectors_end)) = mention.selectors
            && caret >= selectors_start
        {
            if caret > selectors_end {
                return None;
            }
            let mut start = caret;
            while start > selectors_start && bytes[start - 1] != b':' {
                start -= 1;
            }
            let mut end = caret;
            while end < selectors_end && bytes[end] != b':' {
                end += 1;
            }
            active.selector = Some((start, end));
            active.query_start = start;
            return Some(active);
        }
        if caret < mention.path_start || caret > mention.path_end {
            return None;
        }
        return Some(active);
    }
}

/// A text change: the bytes from `start` to `end` become `text`, and the caret goes to `caret`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Edit {
    pub start: usize,
    pub end: usize,
    pub text: String,
    pub caret: usize,
}

impl Edit {
    /// `text` with the edit made.
    pub fn apply(&self, text: &str) -> String {
        let mut out = String::with_capacity(text.len() + self.text.len());
        out.push_str(&text[..self.start]);
        out.push_str(&self.text);
        out.push_str(&text[self.end..]);
        out
    }
}

/// A file row: `@path` (quoted when it needs) in place of the mention's trigger and path, and a
/// space after it so the next key does not extend the path; the caret after them.
pub fn file_edit(text: &str, active: &Active, path: &str) -> Option<Edit> {
    if path.is_empty() || path.len() > PATH_BYTES_MAX || !path_representable(path) {
        return None;
    }
    let mention = active.mention;
    let mut end = mention.path_end;
    if mention.quoted && text.as_bytes().get(end) == Some(&b'"') {
        end += 1;
    }
    let quote = if path_needs_quotes(path) { "\"" } else { "" };
    // The mention keeps the trigger it was typed with.
    let opening = if mention.quoted {
        mention.path_start - 1
    } else {
        mention.path_start
    };
    let space = if text[end..].starts_with(' ') {
        ""
    } else {
        " "
    };
    let insert = format!(
        "{}{quote}{path}{quote}{space}",
        &text[mention.start..opening]
    );
    let caret = mention.start + insert.len() + usize::from(space.is_empty());
    Some(Edit {
        start: mention.start,
        end,
        text: insert,
        caret,
    })
}

/// The command word of a text that starts with a `commands` trigger: what follows it, when it
/// has no space.
pub fn slash_word<'a>(text: &'a str, triggers: &[Trigger]) -> Option<&'a str> {
    let first = text.chars().next()?;
    if action_of(triggers, first) != TriggerAction::Commands {
        return None;
    }
    let typed = &text[first.len_utf8()..];
    if typed.len() > FILTER_BYTES_MAX || typed.chars().any(char::is_whitespace) {
        return None;
    }
    Some(typed)
}

/// A skill trigger token: `start` is the byte of the trigger symbol, `query` what follows it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SkillToken<'a> {
    pub start: usize,
    pub query: &'a str,
}

/// The skill prefix of a `/` token at the start of the text.
const SKILL_PREFIX: &str = "skill:";

/// The skill token the caret ends: at the start or after whitespace, with the skills symbol
/// (`$`), or the commands symbol (`/`) mid-prompt, followed by name bytes. A leading digit or a
/// path (`src/foo`, `/usr/local`) does not match.
pub fn skill_token<'a>(
    text: &'a str,
    caret: usize,
    triggers: &[Trigger],
) -> Option<SkillToken<'a>> {
    if caret > text.len() || !text.is_char_boundary(caret) {
        return None;
    }
    let start = text[..caret]
        .rfind(|c: char| c.is_ascii_whitespace())
        .map_or(0, |i| i + 1);
    if start == caret || caret - start > SCAN_MAX {
        return None;
    }
    let first = char_at(text, start)?;
    let query = &text[start + first.len_utf8()..caret];
    let allowed = match action_of(triggers, first) {
        TriggerAction::Skills => true,
        TriggerAction::Commands => start > 0 || query.starts_with(SKILL_PREFIX),
        TriggerAction::Files | TriggerAction::Bash | TriggerAction::Off => false,
    };
    let name = query
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b':') || b >= 0x80);
    let digit = query.bytes().next().is_some_and(|b| b.is_ascii_digit());
    (allowed && query.len() <= FILTER_BYTES_MAX && !digit && name)
        .then_some(SkillToken { start, query })
}

/// Accepting a skill or command row: the token from `start` to `caret` becomes `insert`; a
/// trailing space of `insert` is not doubled.
pub fn token_edit(text: &str, start: usize, caret: usize, insert: &str) -> Edit {
    let trailing_space = insert.ends_with(' ');
    let space_after = text[caret..].starts_with(' ');
    let end = if trailing_space && space_after {
        caret + 1
    } else {
        caret
    };
    Edit {
        start,
        end,
        text: insert.to_owned(),
        caret: start + insert.len(),
    }
}

/// What the popup lists for the caret.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Completion<'a> {
    /// The project's files for the mention's path.
    Files(Active),
    /// The commands for the first word (`/word`).
    Commands { query: &'a str },
    /// The skills for a `$name` token.
    Skills(SkillToken<'a>),
}

/// The completion at the caret, in the order the composer checks: a mention path, the first
/// word's command, a skill token.
pub fn completion_at<'a>(
    text: &'a str,
    caret: usize,
    triggers: &[Trigger],
) -> Option<Completion<'a>> {
    if let Some(active) = active_at(text, caret, triggers)
        && active.selector.is_none()
    {
        return Some(Completion::Files(active));
    }
    if caret == text.len()
        && let Some(query) = slash_word(text, triggers)
    {
        return Some(Completion::Commands { query });
    }
    skill_token(text, caret, triggers).map(Completion::Skills)
}

/// Whether `candidate` holds the characters of `query` in order, ignoring ASCII case.
pub fn fuzzy_match(candidate: &str, query: &str) -> bool {
    let mut rest = candidate.chars().map(|c| c.to_ascii_lowercase());
    query
        .chars()
        .map(|c| c.to_ascii_lowercase())
        .all(|q| rest.any(|c| c == q))
}

#[cfg(test)]
mod tests {
    use super::*;

    const T: &[Trigger] = &TRIGGERS_DEFAULT;

    fn expect_mention(text: &str, path: &str, selectors: &str, status: Status) {
        let mention = next(text, 0, T).expect("a mention");
        assert_eq!(mention.path(text), path, "{text}");
        assert_eq!(mention.selectors(text), selectors, "{text}");
        assert_eq!(mention.status, status, "{text}");
    }

    #[test]
    fn paths_quoted_paths_and_selectors() {
        expect_mention("see @src/main.zig now", "src/main.zig", "", Status::Plain);
        expect_mention("@\"my dir/a b.zig\" x", "my dir/a b.zig", "", Status::Plain);
        expect_mention(
            "@src/a.zig:Parser.next",
            "src/a.zig",
            "Parser.next",
            Status::Valid,
        );
        expect_mention(
            "@src/a.zig:$functions:main",
            "src/a.zig",
            "$functions:main",
            Status::Valid,
        );
        expect_mention("@C:/x/a.zig:main", "C:/x/a.zig", "main", Status::Valid);
        expect_mention("@ymir:s_1", "ymir:s_1", "", Status::Plain);
        expect_mention("@subagent:yw_1", "subagent:yw_1", "", Status::Plain);
        expect_mention("@SUBAGENT:yw_2", "SUBAGENT:yw_2", "", Status::Plain);
        expect_mention("@:main", "", "main", Status::Valid);
        expect_mention("@a.zig:", "a.zig", "", Status::Incomplete);
        expect_mention("@a.zig:$", "a.zig", "$", Status::Incomplete);
        expect_mention("@a.zig:9lives", "a.zig", "9lives", Status::Invalid);
        expect_mention("@\"open quote", "open quote", "", Status::Incomplete);
    }

    #[test]
    fn the_closing_at_makes_it_eager() {
        let text = "@src/a.zig:main@ and @b.zig:run";
        let eager = next(text, 0, T).unwrap();
        assert!(eager.eager);
        assert_eq!(eager.selectors(text), "main");
        assert_eq!(eager.end, 16);
        let deferred = next(text, eager.end, T).unwrap();
        assert!(!deferred.eager);
        assert_eq!(deferred.selectors(text), "run");
    }

    #[test]
    fn no_mention_inside_a_word_a_code_span_or_a_fence() {
        assert_eq!(next("mail@host.org", 0, T), None);
        assert_eq!(next("`@src/a.zig`", 0, T), None);
        assert_eq!(next("```\n@src/a.zig\n```", 0, T), None);
        let after = "`x` @b.zig";
        assert_eq!(next(after, 0, T).unwrap().path(after), "b.zig");
        assert_eq!(next("~~~\n@a\n~~~", 0, T), None);
    }

    #[test]
    fn the_files_rows_of_the_trigger_table_start_a_mention() {
        let mut table = TRIGGERS_DEFAULT;
        table[4] = Trigger {
            symbol: '#',
            action: TriggerAction::Files,
        };
        let active = active_at("a #src", 6, &table).unwrap();
        assert_eq!(active.query("a #src"), "src");
        let edit = file_edit("a #src", &active, "src/main.zig").unwrap();
        assert_eq!(edit.text, "#src/main.zig ");
        table[0].action = TriggerAction::Off;
        assert_eq!(active_at("@x", 2, &table), None);
        let two = [Trigger {
            symbol: '¿',
            action: TriggerAction::Files,
        }];
        assert_eq!(active_at("¿ab", 4, &two).unwrap().query("¿ab"), "ab");
    }

    #[test]
    fn the_active_part_is_the_path_or_the_selector_at_the_caret() {
        let text = "see @src/ma";
        let path = active_at(text, 11, T).unwrap();
        assert_eq!(path.query(text), "src/ma");
        assert_eq!(path.selector, None);
        let symbol = "@a.zig:first:par:last@";
        let selector = active_at(symbol, 16, T).unwrap();
        assert_eq!(selector.query(symbol), "par");
        assert_eq!(selector.selector, Some((13, 16)));
        assert_eq!(active_at(symbol, 22, T), None);
        assert_eq!(active_at("see @a.zig now", 14, T), None);
        assert_eq!(active_at("see @a.zig", 3, T), None);
    }

    #[test]
    fn a_file_row_takes_the_trigger_and_the_path_and_quotes_a_space() {
        let text = "see @sr more";
        let active = active_at(text, 7, T).unwrap();
        let edit = file_edit(text, &active, "src/main.zig").unwrap();
        assert_eq!((edit.start, edit.end), (4, 7));
        assert_eq!(edit.text, "@src/main.zig");
        assert_eq!(edit.caret, 18);
        assert_eq!(edit.apply(text), "see @src/main.zig more");
        let spaced = file_edit(text, &active, "my dir/a.zig").unwrap();
        assert_eq!(spaced.text, "@\"my dir/a.zig\"");
        assert_eq!(file_edit(text, &active, "bad\"quote"), None);
        let end = "@ma";
        let at_end = file_edit(end, &active_at(end, 3, T).unwrap(), "main.rs").unwrap();
        assert_eq!((at_end.apply(end).as_str(), at_end.caret), ("@main.rs ", 9));
    }

    #[test]
    fn the_first_word_is_a_command_and_a_dollar_token_a_skill() {
        assert_eq!(slash_word("/rev", T), Some("rev"));
        assert_eq!(slash_word("/review this", T), None);
        assert_eq!(slash_word("rev", T), None);
        let text = "use $plan";
        let token = skill_token(text, text.len(), T).unwrap();
        assert_eq!((token.start, token.query), (4, "plan"));
        assert_eq!(skill_token("pay $20", 7, T), None);
        assert_eq!(skill_token("see src/foo", 11, T), None);
        assert_eq!(skill_token("/usr", 4, T), None);
        assert_eq!(skill_token("go /plan", 8, T).map(|t| t.query), Some("plan"));
        let edit = token_edit("use $pl now", 4, 7, "$plan ");
        assert_eq!(edit.apply("use $pl now"), "use $plan now");
        assert_eq!(edit.caret, 10);
    }

    #[test]
    fn the_completion_at_the_caret_picks_files_commands_or_skills() {
        assert!(matches!(
            completion_at("@", 1, T),
            Some(Completion::Files(_))
        ));
        assert_eq!(
            completion_at("/co", 3, T),
            Some(Completion::Commands { query: "co" })
        );
        assert!(matches!(
            completion_at("x $sk", 5, T),
            Some(Completion::Skills(_))
        ));
        assert_eq!(completion_at("plain", 5, T), None);
        assert!(fuzzy_match("src/main.rs", "smr"));
        assert!(!fuzzy_match("src/main.rs", "zz"));
    }
}
