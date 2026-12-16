//! The command palette and the quick switcher: their entries and how a filter ranks them
//! (`ui/app/palette.zig`, `ui/app/quick_switcher.zig`).

use crate::rank::{best_score, ranked};
use crate::types::Session;

/// The filter the palette and the switcher keep at most, in bytes (`palette.zig`).
pub const FILTER_BYTES_MAX: usize = 64;

/// `filter` with `typed` added, or `None` when the result would pass `FILTER_BYTES_MAX`.
pub fn typed_filter(filter: &str, typed: &str) -> Option<String> {
    (filter.len() + typed.len() <= FILTER_BYTES_MAX).then(|| [filter, typed].concat())
}

/// The row Up (`forward` false) or Down moves the cursor to among `count` rows: it wraps at
/// the ends, and a cursor past the last row counts as the last (`palette.zig`).
pub fn step(cursor: usize, count: usize, forward: bool) -> usize {
    let Some(last) = count.checked_sub(1) else {
        return 0;
    };
    let at = cursor.min(last);
    match (forward, at) {
        (true, at) if at == last => 0,
        (true, at) => at + 1,
        (false, 0) => last,
        (false, at) => at - 1,
    }
}

/// The palette's commands that the GUI has a feature for, with the labels of `palette.zig`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Command {
    Settings,
    Usage,
    ToggleDiff,
    OpenFiles,
    PreviousSession,
    NextSession,
    Model,
    Theme,
}

impl Command {
    pub const ALL: [Command; 8] = [
        Command::Settings,
        Command::Usage,
        Command::ToggleDiff,
        Command::OpenFiles,
        Command::PreviousSession,
        Command::NextSession,
        Command::Model,
        Command::Theme,
    ];

    pub fn label(self) -> &'static str {
        match self {
            Command::Settings => "Settings",
            Command::Usage => "Usage",
            Command::ToggleDiff => "Toggle Diff panel",
            Command::OpenFiles => "Open Files",
            Command::PreviousSession => "Previous session",
            Command::NextSession => "Next session",
            Command::Model => "Model…",
            Command::Theme => "theme",
        }
    }

    /// The stable id of its row.
    pub fn id(self) -> &'static str {
        match self {
            Command::Settings => "settings",
            Command::Usage => "usage",
            Command::ToggleDiff => "diff",
            Command::OpenFiles => "files",
            Command::PreviousSession => "previous-session",
            Command::NextSession => "next-session",
            Command::Model => "model",
            Command::Theme => "theme",
        }
    }
}

/// The commands that match `needle`, best first.
pub fn commands(needle: &str) -> Vec<Command> {
    ranked(&Command::ALL, needle, |c, n| best_score(&[c.label()], n))
        .into_iter()
        .map(|i| Command::ALL[i])
        .collect()
}

/// A quick switcher entry.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Target {
    /// A session by id.
    Session(String),
    /// A project path.
    File(String),
}

impl Target {
    /// The stable id of its row.
    pub fn id(&self) -> String {
        match self {
            Target::Session(id) => format!("session:{id}"),
            Target::File(path) => format!("file:{path}"),
        }
    }
}

/// The sessions (by title, then id) and the files that match `needle`, best first; a hit on an
/// entry's first field ranks it higher.
pub fn targets(sessions: &[Session], files: &[String], needle: &str) -> Vec<(Target, String)> {
    let mut all: Vec<(Target, String)> = sessions
        .iter()
        .map(|s| {
            let title = if s.title.is_empty() {
                s.id.clone()
            } else {
                s.title.clone()
            };
            (Target::Session(s.id.clone()), title)
        })
        .collect();
    all.extend(
        files
            .iter()
            .map(|path| (Target::File(path.clone()), path.clone())),
    );
    let order = ranked(&all, needle, |(target, label), n| match target {
        Target::Session(id) => best_score(&[label, id], n),
        Target::File(_) => best_score(&[label], n),
    });
    order.into_iter().map(|i| all[i].clone()).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn session(id: &str, title: &str) -> Session {
        serde_json::from_value(serde_json::json!({
            "id": id, "title": title, "status": "idle", "last_seq": 0, "lock": "free"
        }))
        .unwrap()
    }

    #[test]
    fn the_filter_ranks_the_commands() {
        assert_eq!(commands("").len(), Command::ALL.len());
        assert_eq!(commands("set")[0], Command::Settings);
        assert_eq!(commands("diff"), vec![Command::ToggleDiff]);
        // The shorter label ranks first.
        assert_eq!(
            commands("sess"),
            vec![Command::NextSession, Command::PreviousSession]
        );
        assert!(commands("zzz").is_empty());
    }

    #[test]
    fn the_switcher_ranks_sessions_and_files() {
        let sessions = [
            session("s1", "Fix the parser"),
            session("s2", "Release notes"),
        ];
        let files = ["src/parser.rs".to_owned(), "README.md".to_owned()];
        let found = targets(&sessions, &files, "pars");
        assert_eq!(found[0].0, Target::Session("s1".into()));
        assert_eq!(found[1].0, Target::File("src/parser.rs".into()));
        assert_eq!(found.len(), 2);
        assert_eq!(
            targets(&sessions, &files, "s2")[0].0,
            Target::Session("s2".into())
        );
        assert_eq!(found[0].0.id(), "session:s1");
    }

    #[test]
    fn the_cursor_wraps_and_stays_in_range() {
        assert_eq!(step(0, 3, false), 2);
        assert_eq!(step(2, 3, true), 0);
        assert_eq!(step(1, 3, true), 2);
        assert_eq!(
            step(9, 3, true),
            0,
            "a cursor past the end counts as the last row"
        );
        assert_eq!(step(9, 3, false), 1);
        assert_eq!(step(4, 0, true), 0);
        let full = "x".repeat(FILTER_BYTES_MAX);
        assert_eq!(typed_filter(&full, "y"), None);
        assert_eq!(typed_filter("us", "e").as_deref(), Some("use"));
    }
}
