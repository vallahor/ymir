//! The scenes of the sidebar and of find in the timeline.

use ymir_wire::Transport;
use ymir_wire::roster::{SubagentInfo, WorktreeEntry};

use crate::{State, fixture, scene_timeline};

/// The menu of `s1` open.
pub fn session_menu<T: Transport>(s: &mut State<T>) {
    scene_timeline(s);
    s.sidebar.menu = Some(fixture::SESSION.into());
}

/// Two subagents under `s1`, the running one in the detail card.
pub fn subagents<T: Transport>(s: &mut State<T>) {
    scene_timeline(s);
    s.sidebar.roster.set_subagents(fixture::SESSION, runs());
    s.sidebar.subagent = Some("w_scout".into());
}

/// The worktrees of the project.
pub fn worktrees<T: Transport>(s: &mut State<T>) {
    scene_timeline(s);
    s.sidebar.roster.set_worktrees(trees());
}

/// Find open over the timeline with a query that matches.
pub fn timeline_find<T: Transport>(s: &mut State<T>) {
    scene_timeline(s);
    s.find.open = true;
    s.find.query = rune::TextEdit::new("the");
}

/// The fixtures these scenes and their tests share.
pub fn runs() -> Vec<SubagentInfo> {
    vec![
        SubagentInfo {
            session: "w_scout".into(),
            state: "running".into(),
            name: "scout".into(),
            task: "Map the session code".into(),
            agent: "scout".into(),
            model: "anthropic/claude-sonnet".into(),
            activity: "reading src/lib.rs".into(),
            parent_id: fixture::SESSION.into(),
            ..SubagentInfo::default()
        },
        SubagentInfo {
            session: "w_review".into(),
            state: "done".into(),
            name: "reviewer".into(),
            task: "Review the diff".into(),
            result: "No blockers".into(),
            parent_id: fixture::SESSION.into(),
            ..SubagentInfo::default()
        },
    ]
}

pub fn trees() -> Vec<WorktreeEntry> {
    vec![
        WorktreeEntry {
            path: "/project".into(),
            branch: "main".into(),
            is_main: true,
            ..WorktreeEntry::default()
        },
        WorktreeEntry {
            path: "/project/.worktrees/fix-framing".into(),
            branch: "fix-framing".into(),
            dirty: true,
            ahead: 2,
            ..WorktreeEntry::default()
        },
    ]
}
