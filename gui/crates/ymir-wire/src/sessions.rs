//! The session list: the `project/sessions` result, kept current by `session.updated` and
//! `status.updated` events. Pure: no I/O, no clock.

use std::collections::HashSet;

use crate::types::{
    Event, EventType, ProjectSessionsResult, Session, SessionStatus, SessionUpdatedData,
    StatusUpdatedData,
};

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Sessions {
    list: Vec<Session>,
    /// The sessions whose last `status.updated` said busy.
    busy: HashSet<String>,
}

impl Sessions {
    pub fn list(&self) -> &[Session] {
        &self.list
    }

    pub fn get(&self, id: &str) -> Option<&Session> {
        self.list.iter().find(|session| session.id == id)
    }

    /// A session runs a turn, or its status says it is busy.
    pub fn busy(&self, id: &str) -> bool {
        self.busy.contains(id)
            || self
                .get(id)
                .is_some_and(|session| session.status == SessionStatus::Running)
    }

    /// Replaces the list with a `project/sessions` result.
    pub fn set(&mut self, result: ProjectSessionsResult) {
        self.list = result.sessions;
        self.busy.retain(|id| result_has(&self.list, id));
    }

    /// Applies one event; returns whether the list changed. A `session.updated` of a session the
    /// list does not hold adds it first; an event with data that does not decode changes nothing.
    pub fn apply(&mut self, event: &Event) -> bool {
        match event.kind {
            EventType::SessionUpdated => {
                let Ok(data) = serde_json::from_value::<SessionUpdatedData>(event.data.clone())
                else {
                    return false;
                };
                let at = match self.list.iter().position(|s| s.id == event.session) {
                    Some(at) => at,
                    None => {
                        self.list.insert(0, new_session(&event.session, &data));
                        return true;
                    }
                };
                let session = &mut self.list[at];
                let before = (session.title.clone(), session.status);
                if let Some(title) = data.title {
                    session.title = title;
                }
                if let Some(status) = data.status {
                    session.status = status;
                }
                before != (session.title.clone(), session.status)
            }
            EventType::StatusUpdated => {
                let Ok(data) = serde_json::from_value::<StatusUpdatedData>(event.data.clone())
                else {
                    return false;
                };
                if data.busy {
                    self.busy.insert(event.session.clone())
                } else {
                    self.busy.remove(&event.session)
                }
            }
            _ => false,
        }
    }

    /// Sets the title of `id`; returns whether it changed.
    pub fn set_title(&mut self, id: &str, title: &str) -> bool {
        match self.list.iter_mut().find(|session| session.id == id) {
            Some(session) if session.title != title => {
                title.clone_into(&mut session.title);
                true
            }
            _ => false,
        }
    }

    /// Takes `id` out of the list.
    pub fn take(&mut self, id: &str) -> Option<Session> {
        let at = self.list.iter().position(|session| session.id == id)?;
        self.busy.remove(id);
        Some(self.list.remove(at))
    }

    /// Puts `session` on top of the list, in place of a session of the same id.
    pub fn put(&mut self, session: Session) {
        self.list.retain(|kept| kept.id != session.id);
        self.list.insert(0, session);
    }
}

/// A session the list learns of from its first `session.updated`.
fn new_session(id: &str, data: &SessionUpdatedData) -> Session {
    Session {
        id: id.to_owned(),
        project: String::new(),
        title: data.title.clone().unwrap_or_default(),
        created_at: String::new(),
        status: data.status.unwrap_or(SessionStatus::Idle),
        settings_rev: 0,
        last_seq: 0,
        held: false,
        held_outside: false,
    }
}

fn result_has(list: &[Session], id: &str) -> bool {
    list.iter().any(|session| session.id == id)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::fixtures::{event, session};
    use serde_json::json;

    fn sessions() -> Sessions {
        let mut sessions = Sessions::default();
        let result: ProjectSessionsResult = serde_json::from_value(json!({
            "sessions": [
                { "id": "s1", "title": "One", "status": "idle", "last_active": "t" },
                { "id": "s2", "title": "Two", "status": "running" }
            ]
        }))
        .unwrap();
        sessions.set(result);
        sessions
    }

    #[test]
    fn the_result_of_project_sessions_fills_the_list() {
        let sessions = sessions();
        assert_eq!(sessions.list().len(), 2);
        assert_eq!(sessions.get("s1").map(|s| s.title.as_str()), Some("One"));
        assert!(!sessions.busy("s1"));
        assert!(sessions.busy("s2"));
    }

    #[test]
    fn session_updated_sets_the_title_and_the_status() {
        let mut sessions = sessions();
        let updated = event(
            None,
            "s1",
            EventType::SessionUpdated,
            json!({ "title": "Renamed", "status": "running" }),
        );
        assert!(sessions.apply(&updated));
        assert_eq!(
            sessions.get("s1").map(|s| s.title.as_str()),
            Some("Renamed")
        );
        assert!(sessions.busy("s1"));
        assert!(!sessions.apply(&updated));
        let unknown = event(
            None,
            "s9",
            EventType::SessionUpdated,
            json!({ "title": "x" }),
        );
        assert!(sessions.apply(&unknown));
        assert_eq!(sessions.list().len(), 3);
        let added = &sessions.list()[0];
        assert_eq!(
            (added.id.as_str(), added.title.as_str(), added.status),
            ("s9", "x", SessionStatus::Idle)
        );
    }

    #[test]
    fn status_updated_marks_a_session_busy_and_then_free() {
        let mut sessions = sessions();
        let busy = event(
            None,
            "s1",
            EventType::StatusUpdated,
            json!({ "busy": true }),
        );
        assert!(sessions.apply(&busy));
        assert!(sessions.busy("s1"));
        let free = event(
            None,
            "s1",
            EventType::StatusUpdated,
            json!({ "busy": false }),
        );
        assert!(sessions.apply(&free));
        assert!(!sessions.busy("s1"));
        let bad = event(None, "s1", EventType::StatusUpdated, json!({ "busy": "x" }));
        assert!(!sessions.apply(&bad));
    }

    #[test]
    fn a_new_list_drops_the_busy_mark_of_a_gone_session() {
        let mut sessions = sessions();
        sessions.apply(&event(
            None,
            "s1",
            EventType::StatusUpdated,
            json!({ "busy": true }),
        ));
        sessions.set(ProjectSessionsResult {
            sessions: vec![session("s2", "Two", SessionStatus::Idle)],
        });
        assert!(!sessions.busy("s1"));
        assert!(!sessions.busy("s2"));
    }
}
