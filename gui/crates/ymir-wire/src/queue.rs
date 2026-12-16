//! The open session's pending inputs, as `ui/app/queue.zig` keeps them: the local queue (text
//! typed while a turn runs, sent when it ends) and the host's queue (`queue/list`,
//! `queue.updated`). Every entry has a stable `Key`; an action names a key, never an index into a
//! list that another client can change. A call whose reply is lost becomes a `Hold`: its text stays
//! out of the runnable list until the user checks the session, and it is never sent again.
//!
//! The reducer does no I/O: it says which wire call to make (`Call`), and the client reports the
//! reply (`accepted`, `refused`, `lost`).

use std::collections::hash_map::RandomState;
use std::fmt::{self, Write as _};
use std::hash::{BuildHasher, Hasher};
use std::sync::atomic::{AtomicU64, Ordering};

use crate::types::{QueueEntry, TurnMode};

/// The most entries each list holds.
pub const ROWS_MAX: usize = 64;
/// How long a Stop waits for the turn to end before another Stop goes out.
pub const STOP_WAIT_MS: u64 = 5000;

/// The stable name of an entry while it shows; never reused in one queue.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct Key(u32);

impl Key {
    pub fn get(self) -> u32 {
        self.0
    }
}

impl fmt::Display for Key {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.0.fmt(f)
    }
}

/// Which list an entry is in.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Source {
    /// Kept by this client until the turn ends.
    Local,
    /// Kept by the host.
    Remote,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ActionKind {
    Remove,
    /// Send now: steer into the running turn, else start a turn.
    Send,
    /// Take a steer back from the host into the local queue.
    Back,
    Edit,
    CancelEdit,
}

impl ActionKind {
    /// The name in element keys (`queue-<key>-<name>`).
    pub const fn as_str(self) -> &'static str {
        match self {
            ActionKind::Remove => "remove",
            ActionKind::Send => "send",
            ActionKind::Back => "back",
            ActionKind::Edit => "edit",
            ActionKind::CancelEdit => "cancel-edit",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Action {
    pub source: Source,
    pub key: Key,
    pub kind: ActionKind,
}

/// What the composer edits: a new prompt, or the text of a local entry.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Editor {
    #[default]
    None,
    /// A local entry: saving replaces its text.
    Queue(Key),
    /// A steer taken back to edit: saving steers it again while the turn runs.
    Steer(Key),
}

/// The call whose reply was lost.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HoldKind {
    /// `turn/start` of a local entry.
    Send,
    /// `turn/start` of the composer's text.
    DraftSend,
    Cancel,
    Clear,
    /// After a lost link, a host entry is gone from the new list and from the timeline: it may
    /// have run or have been withdrawn.
    Gap,
}

/// The known text of a call the host may have applied.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Hold {
    pub kind: HoldKind,
    pub text: String,
    /// The `client_request_id` the call went with.
    pub request: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Entry {
    pub key: Key,
    /// The host's id; empty for a local entry.
    pub id: String,
    pub text: String,
    pub mode: TurnMode,
    pub image_count: u8,
}

/// Where a cancelled host entry's text goes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Withdraw {
    Drop,
    Back,
    Edit,
}

/// A wire call the queue asks for. `request` is its `client_request_id`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Call {
    /// `turn/start` of a local entry, or of the composer when `key` is `None`.
    Start {
        key: Option<Key>,
        text: String,
        mode: TurnMode,
        request: String,
    },
    /// `queue/cancel` of a host entry.
    Cancel {
        key: Key,
        id: String,
        then: Withdraw,
        request: String,
    },
    /// `queue/clear`.
    Clear { request: String },
}

impl Call {
    pub fn request(&self) -> &str {
        match self {
            Call::Start { request, .. }
            | Call::Cancel { request, .. }
            | Call::Clear { request } => request,
        }
    }
}

/// What a submit or an action leads to.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Outcome {
    /// Nothing to send.
    Done,
    /// The composer's text went to the local queue as `Key`.
    Queued(Key),
    /// Send this call.
    Call(Call),
    /// Put this text in the composer to edit.
    Edit(String),
}

/// What Stop leaves: the local entries' texts go back to the composer, and `queue/clear` goes.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Stopped {
    /// The local entries' texts, joined; empty when there were none.
    pub restore: String,
    pub call: Call,
}

/// What the client does with the text a reply gives back.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Reply {
    Done,
    /// Put this text in the composer to edit.
    Edit(String),
    /// Restore this text into the composer (withdrawn by a clear).
    Restore(String),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum QueueError {
    /// A list is at `ROWS_MAX`.
    Full,
    /// The host sent an entry without an id, or one id twice.
    Invalid,
    /// A call waits for its reply; one goes at a time.
    Busy,
    /// A held call waits for the user to check the session.
    CheckDelivery,
    /// The composer edits an entry: save or cancel it first.
    FinishEdit,
}

impl fmt::Display for QueueError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            QueueError::Full => "the queue is full",
            QueueError::Invalid => "the host sent an invalid queue",
            QueueError::Busy => "a message is on its way",
            QueueError::CheckDelivery => "check the session: a message may have been delivered",
            QueueError::FinishEdit => "save or cancel the edit first",
        })
    }
}

impl std::error::Error for QueueError {}

#[derive(Clone, Debug)]
pub struct Queue {
    local: Vec<Entry>,
    remote: Vec<Entry>,
    /// The local entries taken back from the host come first: this many.
    pulled: usize,
    next: u32,
    hold: Option<Hold>,
    flight: Option<Call>,
    editor: Editor,
    /// A turn ended: the first local entry may go.
    due: bool,
    /// A `queue.updated` older than this sequence number is stale.
    floor_seq: i64,
    /// The link was lost: the next host list may miss entries the queue knew (`snapshot`).
    needs_snapshot: bool,
}

/// A fresh `client_request_id`: 16 random bytes in lowercase hex, as `ui/app/queue.zig` makes
/// it. The host replays a cached answer for a known id, so an id must never come back after a
/// restart. The first `RandomState` of each thread takes its keys from the OS's random source,
/// so the ids of two starts differ; a later one on the same thread only adds one to those keys,
/// so the process-wide counter in the hashed input makes each call's id differ from the others.
pub fn request_id() -> String {
    static CALLS: AtomicU64 = AtomicU64::new(0);
    let call = CALLS.fetch_add(1, Ordering::Relaxed);
    let mut id = String::with_capacity(32);
    for half in 0..2u8 {
        let mut hasher = RandomState::new().build_hasher();
        hasher.write_u64(call);
        hasher.write_u8(half);
        // Writing into a String does not fail.
        let _written = write!(id, "{:016x}", hasher.finish()).is_ok();
    }
    id
}

impl Default for Queue {
    fn default() -> Queue {
        Queue {
            local: Vec::new(),
            remote: Vec::new(),
            pulled: 0,
            next: 1,
            hold: None,
            flight: None,
            editor: Editor::None,
            due: false,
            floor_seq: 0,
            needs_snapshot: false,
        }
    }
}

impl Queue {
    pub fn new() -> Queue {
        Queue::default()
    }

    pub fn local(&self) -> &[Entry] {
        &self.local
    }

    pub fn remote(&self) -> &[Entry] {
        &self.remote
    }

    pub fn hold(&self) -> Option<&Hold> {
        self.hold.as_ref()
    }

    pub fn editor(&self) -> Editor {
        self.editor
    }

    /// The call that waits for its reply.
    pub fn flight(&self) -> Option<&Call> {
        self.flight.as_ref()
    }

    pub fn is_empty(&self) -> bool {
        self.local.is_empty() && self.remote.is_empty() && self.hold.is_none()
    }

    /// The entry of `key` in either list.
    pub fn entry(&self, source: Source, key: Key) -> Option<&Entry> {
        self.list(source).iter().find(|e| e.key == key)
    }

    fn list(&self, source: Source) -> &[Entry] {
        match source {
            Source::Local => &self.local,
            Source::Remote => &self.remote,
        }
    }

    /// Nothing waits: no entry, hold, edit or call in flight. A session's queue that is idle
    /// need not be kept when another session opens.
    pub fn idle(&self) -> bool {
        self.is_empty() && self.flight.is_none() && self.editor == Editor::None
    }

    fn key(&mut self) -> Result<Key, QueueError> {
        let key = Key(self.next);
        self.next = self.next.checked_add(1).ok_or(QueueError::Full)?;
        Ok(key)
    }

    fn request(&mut self) -> String {
        request_id()
    }

    /// The host's list (`queue/list`, `queue.updated`). An entry keeps its key by id.
    pub fn load(&mut self, rows: Vec<QueueEntry>) -> Result<(), QueueError> {
        if rows.len() > ROWS_MAX {
            return Err(QueueError::Full);
        }
        for (i, row) in rows.iter().enumerate() {
            if row.id.is_empty() || rows[..i].iter().any(|prior| prior.id == row.id) {
                return Err(QueueError::Invalid);
            }
        }
        let mut entries = Vec::with_capacity(rows.len());
        for row in rows {
            let known = self.remote.iter().find(|e| e.id == row.id).map(|e| e.key);
            let key = match known {
                Some(key) => key,
                None => self.key()?,
            };
            entries.push(Entry {
                key,
                id: row.id,
                text: row.text,
                mode: row.mode,
                image_count: row.image_count,
            });
        }
        self.remote = entries;
        Ok(())
    }

    /// The host's list after a lost link (`queue/list`). An entry the queue knew that is in
    /// neither the new list nor the timeline (`delivered`) may have run or have been withdrawn:
    /// its text joins the hold (`HoldKind::Gap`), as `ui/app/link.zig` installs a snapshot.
    pub fn snapshot(
        &mut self,
        rows: Vec<QueueEntry>,
        delivered: impl Fn(&str) -> bool,
    ) -> Result<(), QueueError> {
        let missing: Vec<String> = if self.needs_snapshot {
            self.remote
                .iter()
                .filter(|e| !rows.iter().any(|row| row.id == e.id) && !delivered(&e.id))
                .map(|e| e.text.clone())
                .collect()
        } else {
            Vec::new()
        };
        self.load(rows)?;
        self.needs_snapshot = false;
        if missing.is_empty() {
            return Ok(());
        }
        let missing = missing.join("\n\n");
        match self.hold.as_mut() {
            Some(hold) => {
                if !hold.text.is_empty() {
                    hold.text.push_str("\n\n");
                }
                hold.text.push_str(&missing);
            }
            None => {
                self.hold = Some(Hold {
                    kind: HoldKind::Gap,
                    text: missing,
                    request: String::new(),
                });
            }
        }
        Ok(())
    }

    /// The link was lost: the call in flight may have reached the host (`lost`), and the next
    /// host list is a snapshot (`snapshot`).
    pub fn link_lost(&mut self) {
        self.lost();
        self.needs_snapshot = true;
    }

    /// A reply with the host's `seq` (`turn/start` with `queued: true`): an older
    /// `queue.updated` is stale.
    pub fn floor(&mut self, seq: i64) {
        self.floor_seq = self.floor_seq.max(seq);
    }

    /// A `queue.updated` event; one older than the last mutation's reply is stale.
    pub fn updated(&mut self, seq: Option<i64>, rows: Vec<QueueEntry>) -> Result<bool, QueueError> {
        // After a lost link only the `queue/list` snapshot may drop a known entry.
        if self.needs_snapshot || seq.is_some_and(|seq| seq < self.floor_seq) {
            return Ok(false);
        }
        self.load(rows)?;
        Ok(true)
    }

    /// The composer's text. While a turn runs, `Queue` keeps it here until the turn ends; else
    /// it goes as `turn/start` (`Steer` while a turn runs sends it into the turn).
    pub fn submit(
        &mut self,
        text: &str,
        mode: TurnMode,
        running: bool,
    ) -> Result<Outcome, QueueError> {
        if self.editor != Editor::None {
            return self.save(text, running);
        }
        if matches!(
            self.hold.as_ref().map(|h| h.kind),
            Some(HoldKind::DraftSend)
        ) {
            return Err(QueueError::CheckDelivery);
        }
        if mode == TurnMode::Queue && (running || self.flight.is_some()) {
            return self.push(text).map(Outcome::Queued);
        }
        if self.flight.is_some() {
            return Err(QueueError::Busy);
        }
        Ok(self.start(None, text, mode))
    }

    fn push(&mut self, text: &str) -> Result<Key, QueueError> {
        if self.local.len() >= ROWS_MAX {
            return Err(QueueError::Full);
        }
        let key = self.key()?;
        self.local.push(Entry {
            key,
            id: String::new(),
            text: text.to_owned(),
            mode: TurnMode::Queue,
            image_count: 0,
        });
        Ok(key)
    }

    /// A text taken back from the host goes after earlier ones and before ordinary entries.
    fn push_pulled(&mut self, text: &str, mode: TurnMode) -> Result<Key, QueueError> {
        let key = self.push(text)?;
        if let Some(mut entry) = self.local.pop() {
            entry.mode = mode;
            self.local.insert(self.pulled.min(self.local.len()), entry);
        }
        self.pulled += 1;
        Ok(key)
    }

    fn start(&mut self, key: Option<Key>, text: &str, mode: TurnMode) -> Outcome {
        let request = self.request();
        let call = Call::Start {
            key,
            text: text.to_owned(),
            mode,
            request,
        };
        self.flight = Some(call.clone());
        Outcome::Call(call)
    }

    fn remove_local(&mut self, key: Key) -> Option<Entry> {
        let i = self.local.iter().position(|e| e.key == key)?;
        if i < self.pulled {
            self.pulled -= 1;
        }
        Some(self.local.remove(i))
    }

    fn remove_remote(&mut self, key: Key) -> Option<Entry> {
        let i = self.remote.iter().position(|e| e.key == key)?;
        Some(self.remote.remove(i))
    }

    /// An action on a bubble.
    pub fn act(&mut self, action: Action, running: bool) -> Result<Outcome, QueueError> {
        if action.kind == ActionKind::CancelEdit {
            self.cancel_edit();
            return Ok(Outcome::Done);
        }
        if self.editor != Editor::None {
            return Err(QueueError::FinishEdit);
        }
        let in_flight = |call: &Call| match call {
            Call::Start { key, .. } => *key == Some(action.key),
            Call::Cancel { key, .. } => *key == action.key,
            Call::Clear { .. } => true,
        };
        if self.flight.as_ref().is_some_and(in_flight) {
            return Ok(Outcome::Done);
        }
        let Some(entry) = self.entry(action.source, action.key).cloned() else {
            return Ok(Outcome::Done);
        };
        match (action.source, action.kind) {
            (Source::Local, ActionKind::Remove) => {
                self.remove_local(action.key);
                Ok(Outcome::Done)
            }
            (Source::Local, ActionKind::Send) => {
                if self.hold.is_some() {
                    return Err(QueueError::CheckDelivery);
                }
                if self.flight.is_some() {
                    return Err(QueueError::Busy);
                }
                let mode = if running {
                    TurnMode::Steer
                } else {
                    TurnMode::Queue
                };
                Ok(self.start(Some(action.key), &entry.text, mode))
            }
            (Source::Local, ActionKind::Edit) => {
                self.editor = Editor::Queue(action.key);
                Ok(Outcome::Edit(entry.text))
            }
            (Source::Local, _) | (Source::Remote, ActionKind::Send) => Ok(Outcome::Done),
            (Source::Remote, kind) => {
                let then = match kind {
                    ActionKind::Back => Withdraw::Back,
                    ActionKind::Edit => Withdraw::Edit,
                    _ => Withdraw::Drop,
                };
                if then != Withdraw::Drop && entry.mode != TurnMode::Steer {
                    return Ok(Outcome::Done);
                }
                if self.hold.is_some() {
                    return Err(QueueError::CheckDelivery);
                }
                if self.flight.is_some() {
                    return Err(QueueError::Busy);
                }
                let request = self.request();
                let call = Call::Cancel {
                    key: action.key,
                    id: entry.id,
                    then,
                    request,
                };
                self.flight = Some(call.clone());
                Ok(Outcome::Call(call))
            }
        }
    }

    /// Saves the edited text into its entry; a steer taken back to edit steers again while the
    /// turn runs.
    fn save(&mut self, text: &str, running: bool) -> Result<Outcome, QueueError> {
        let (Editor::Queue(key) | Editor::Steer(key)) = self.editor else {
            return Ok(Outcome::Done);
        };
        let steer = matches!(self.editor, Editor::Steer(_));
        self.editor = Editor::None;
        let Some(entry) = self.local.iter_mut().find(|e| e.key == key) else {
            return Ok(Outcome::Done);
        };
        text.clone_into(&mut entry.text);
        if steer && running && self.flight.is_none() && self.hold.is_none() {
            return Ok(self.start(Some(key), text, TurnMode::Steer));
        }
        Ok(Outcome::Done)
    }

    pub fn cancel_edit(&mut self) {
        self.editor = Editor::None;
    }

    /// `queue/clear`: Stop withdraws the host's entries back into the composer.
    pub fn clear(&mut self) -> Result<Outcome, QueueError> {
        if self.hold.is_some() {
            return Err(QueueError::CheckDelivery);
        }
        if self.flight.is_some() {
            return Err(QueueError::Busy);
        }
        Ok(Outcome::Call(self.clear_call()))
    }

    /// The `queue/clear` call, now in flight.
    fn clear_call(&mut self) -> Call {
        let request = self.request();
        let call = Call::Clear { request };
        self.flight = Some(call.clone());
        call
    }

    /// Stop while a turn runs (`ui/app/queue_link.zig` `clear`): `queue/clear` withdraws the
    /// host's entries, and its reply puts them and every local entry back in the composer, so
    /// nothing goes when the interrupted turn ends. While a hold or another call waits, the
    /// host's entries could run after the interrupt: Stop refuses with `CheckDelivery` and
    /// changes nothing.
    pub fn stop(&mut self) -> Result<Stopped, QueueError> {
        if self.hold.is_some() || self.flight.is_some() {
            return Err(QueueError::CheckDelivery);
        }
        self.due = false;
        // The entry the composer edits is already in the composer.
        let editing = match self.editor {
            Editor::Queue(key) | Editor::Steer(key) => Some(key),
            Editor::None => None,
        };
        let texts: Vec<String> = self
            .local
            .drain(..)
            .filter(|e| Some(e.key) != editing && !e.text.is_empty())
            .map(|e| e.text)
            .collect();
        self.pulled = 0;
        self.editor = Editor::None;
        Ok(Stopped {
            restore: texts.join("\n\n"),
            call: self.clear_call(),
        })
    }

    /// The host took the call in flight. `turn/start` takes no text back; `queue/cancel` with
    /// its `seq` and `queue/clear` with its `withdrawn` texts and `seq` do.
    pub fn accepted(&mut self, seq: i64, withdrawn: &[QueueEntry]) -> Reply {
        let Some(call) = self.flight.take() else {
            return Reply::Done;
        };
        match call {
            Call::Start { key, .. } => {
                if let Some(key) = key {
                    self.remove_local(key);
                }
                Reply::Done
            }
            Call::Cancel { key, then, .. } => {
                self.floor_seq = self.floor_seq.max(seq);
                let Some(entry) = self.remove_remote(key) else {
                    return Reply::Done;
                };
                if then == Withdraw::Drop {
                    return Reply::Done;
                }
                let Ok(local) = self.push_pulled(&entry.text, entry.mode) else {
                    return Reply::Restore(entry.text);
                };
                if then == Withdraw::Edit {
                    self.editor = Editor::Steer(local);
                    return Reply::Edit(entry.text);
                }
                Reply::Done
            }
            Call::Clear { .. } => {
                self.floor_seq = self.floor_seq.max(seq);
                let texts: Vec<&str> = withdrawn
                    .iter()
                    .map(|e| e.text.as_str())
                    .chain(self.local.iter().map(|e| e.text.as_str()))
                    .filter(|t| !t.is_empty())
                    .collect();
                let restored = texts.join("\n\n");
                self.remote.clear();
                self.local.clear();
                self.pulled = 0;
                Reply::Restore(restored)
            }
        }
    }

    /// The host refused the call in flight: everything stays, and nothing is retried.
    pub fn refused(&mut self) {
        self.flight = None;
        self.due = false;
    }

    /// The call in flight may or may not have reached the host (a failed write, a link that
    /// dropped before the reply): its text is held out of the lists and never sent again.
    pub fn lost(&mut self) {
        let Some(call) = self.flight.take() else {
            return;
        };
        self.due = false;
        let request = call.request().to_owned();
        let (kind, text) = match call {
            Call::Start {
                key: None, text, ..
            } => (HoldKind::DraftSend, text),
            Call::Start {
                key: Some(key),
                text,
                ..
            } => {
                self.remove_local(key);
                (HoldKind::Send, text)
            }
            Call::Cancel { key, .. } => {
                let text = self.remove_remote(key).map(|e| e.text).unwrap_or_default();
                (HoldKind::Cancel, text)
            }
            Call::Clear { .. } => {
                let texts: Vec<String> = self.remote.drain(..).map(|e| e.text).collect();
                (HoldKind::Clear, texts.join("\n\n"))
            }
        };
        self.hold = Some(Hold {
            kind,
            text,
            request,
        });
    }

    /// The user checked the session: the held text goes back to them.
    pub fn release_hold(&mut self) -> Option<Hold> {
        self.hold.take()
    }

    /// The turn ended: the first local entry may go.
    pub fn turn_ended(&mut self) {
        self.due = true;
    }

    /// The local entry to send now that no turn runs, at most once per turn end.
    pub fn next_due(&mut self, running: bool) -> Option<Call> {
        if !self.due || running || self.hold.is_some() || self.flight.is_some() {
            return None;
        }
        let entry = self.local.first()?;
        if matches!(self.editor, Editor::Queue(key) | Editor::Steer(key) if key == entry.key) {
            return None;
        }
        self.due = false;
        let (key, text) = (entry.key, entry.text.clone());
        match self.start(Some(key), &text, TurnMode::Queue) {
            Outcome::Call(call) => Some(call),
            _ => None,
        }
    }
}

/// What a Stop does.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StopDecision {
    /// A Stop waits for the turn to end.
    Ignored,
    AbortOnly,
    /// Withdraw the host's queue, then interrupt.
    ClearAndAbort,
}

/// Suppresses a second Stop for `STOP_WAIT_MS` while an abort is pending.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct StopGuard {
    stopping_ms: u64,
}

impl StopGuard {
    pub fn pending(&self, busy: bool, now_ms: u64) -> bool {
        self.stopping_ms != 0 && busy && now_ms < self.stopping_ms + STOP_WAIT_MS
    }

    /// When the pending Stop expires, for a wake-up.
    pub fn wake_deadline(&self, busy: bool, now_ms: u64) -> Option<u64> {
        self.pending(busy, now_ms)
            .then_some(self.stopping_ms + STOP_WAIT_MS)
    }

    pub fn request_stop(&mut self, busy: bool, now_ms: u64) -> StopDecision {
        if self.pending(busy, now_ms) {
            return StopDecision::Ignored;
        }
        if busy {
            self.stopping_ms = now_ms.max(1);
            return StopDecision::ClearAndAbort;
        }
        StopDecision::AbortOnly
    }

    pub fn clear(&mut self) {
        self.stopping_ms = 0;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn row(id: &str, text: &str, mode: TurnMode) -> QueueEntry {
        QueueEntry {
            id: id.into(),
            author: None,
            text: text.into(),
            mode,
            at: String::new(),
            image_count: 0,
        }
    }

    #[test]
    fn request_ids_are_random_hex_and_a_new_queue_does_not_repeat_them() {
        let (a, b) = (request_id(), request_id());
        assert_eq!(a.len(), 32);
        assert!(
            a.bytes()
                .all(|c| c.is_ascii_hexdigit() && !c.is_ascii_uppercase())
        );
        assert_ne!(a, b);
        let many: std::collections::HashSet<String> = (0..1000).map(|_| request_id()).collect();
        assert_eq!(many.len(), 1000);
        let first = Queue::new().submit("x", TurnMode::Steer, false).unwrap();
        let again = Queue::new().submit("x", TurnMode::Steer, false).unwrap();
        let (Outcome::Call(first), Outcome::Call(again)) = (first, again) else {
            panic!("two calls")
        };
        assert_ne!(first.request(), again.request());
    }

    #[test]
    fn stop_puts_the_local_entries_back_and_clears_the_host() {
        let mut q = Queue::new();
        q.load(vec![row("h1", "R", TurnMode::Queue)]).unwrap();
        q.submit("A", TurnMode::Queue, true).unwrap();
        q.submit("B", TurnMode::Queue, true).unwrap();
        let stopped = q.stop().unwrap();
        assert_eq!(stopped.restore, "A\n\nB");
        assert!(matches!(stopped.call, Call::Clear { .. }));
        assert!(q.local().is_empty());
        q.turn_ended();
        assert!(q.next_due(false).is_none());
    }

    #[test]
    fn stop_with_a_hold_or_a_call_in_flight_refuses_and_keeps_the_queue() {
        let mut q = Queue::new();
        q.submit("A", TurnMode::Queue, true).unwrap();
        q.submit("now", TurnMode::Steer, true).unwrap();
        assert_eq!(q.stop(), Err(QueueError::CheckDelivery));
        q.lost();
        assert!(q.hold().is_some());
        assert_eq!(q.stop(), Err(QueueError::CheckDelivery));
        assert_eq!(q.local().len(), 1);
        assert!(q.flight().is_none());
    }

    #[test]
    fn a_snapshot_after_a_lost_link_holds_the_entries_it_misses() {
        let mut q = Queue::new();
        let rows = ["A", "B", "C"].map(|t| row(&format!("h{t}"), t, TurnMode::Queue));
        q.load(rows.to_vec()).unwrap();
        q.link_lost();
        // Only the snapshot may drop a known entry.
        assert!(!q.updated(Some(9), Vec::new()).unwrap());
        q.snapshot(vec![rows[1].clone()], |id| id == "hC").unwrap();
        let hold = q.hold().unwrap();
        assert_eq!((hold.kind, hold.text.as_str()), (HoldKind::Gap, "A"));
        assert_eq!(q.remote().len(), 1);
        // A later list is no snapshot.
        q.snapshot(Vec::new(), |_| false).unwrap();
        assert_eq!(q.hold().map(|h| h.text.as_str()), Some("A"));
    }

    fn local(q: &Queue, key: Key, kind: ActionKind) -> Action {
        assert!(q.entry(Source::Local, key).is_some());
        Action {
            source: Source::Local,
            key,
            kind,
        }
    }

    #[test]
    fn a_reload_keeps_each_key_by_id_not_by_index() {
        let mut q = Queue::new();
        q.load(vec![
            row("a", "A", TurnMode::Queue),
            row("b", "B", TurnMode::Steer),
        ])
        .unwrap();
        let (a, b) = (q.remote()[0].key, q.remote()[1].key);
        q.load(vec![
            row("b", "B", TurnMode::Steer),
            row("c", "C", TurnMode::Queue),
            row("a", "A", TurnMode::Queue),
        ])
        .unwrap();
        assert_eq!(q.remote()[0].key, b);
        assert_eq!(q.remote()[2].key, a);
        assert!(q.remote()[1].key != a && q.remote()[1].key != b);
        assert_eq!(
            q.load(vec![
                row("x", "", TurnMode::Queue),
                row("x", "", TurnMode::Queue)
            ]),
            Err(QueueError::Invalid)
        );
    }

    #[test]
    fn typing_while_a_turn_runs_queues_locally_and_steer_goes_at_once() {
        let mut q = Queue::new();
        let Outcome::Queued(key) = q.submit("later", TurnMode::Queue, true).unwrap() else {
            panic!("queued")
        };
        assert_eq!(q.local()[0].key, key);
        let Outcome::Call(Call::Start {
            key: None,
            mode,
            request,
            ..
        }) = q.submit("now", TurnMode::Steer, true).unwrap()
        else {
            panic!("a steer")
        };
        assert_eq!((mode, request.len()), (TurnMode::Steer, 32));
        assert_eq!(q.accepted(0, &[]), Reply::Done);
        assert_eq!(q.next_due(true), None);
        q.turn_ended();
        let Some(Call::Start {
            key: Some(sent),
            mode: TurnMode::Queue,
            ..
        }) = q.next_due(false)
        else {
            panic!("the queued entry goes when the turn ends")
        };
        assert_eq!(sent, key);
        assert_eq!(q.next_due(false), None);
        q.accepted(0, &[]);
        assert!(q.local().is_empty());
    }

    #[test]
    fn send_now_remove_and_edit_act_on_their_key() {
        let mut q = Queue::new();
        let Outcome::Queued(a) = q.submit("A", TurnMode::Queue, true).unwrap() else {
            panic!()
        };
        let Outcome::Queued(b) = q.submit("B", TurnMode::Queue, true).unwrap() else {
            panic!()
        };
        q.act(local(&q, a, ActionKind::Remove), true).unwrap();
        assert_eq!(q.local().len(), 1);
        assert_eq!(
            q.act(local(&q, b, ActionKind::Edit), true).unwrap(),
            Outcome::Edit("B".into())
        );
        assert_eq!(q.editor(), Editor::Queue(b));
        assert_eq!(
            q.act(local(&q, b, ActionKind::Send), true),
            Err(QueueError::FinishEdit)
        );
        assert_eq!(
            q.submit("B2", TurnMode::Queue, true).unwrap(),
            Outcome::Done
        );
        assert_eq!(q.local()[0].text, "B2");
        let Outcome::Call(Call::Start { key, mode, .. }) =
            q.act(local(&q, b, ActionKind::Send), true).unwrap()
        else {
            panic!("send now")
        };
        assert_eq!((key, mode), (Some(b), TurnMode::Steer));
        // A second press while it is on its way does nothing.
        assert_eq!(
            q.act(local(&q, b, ActionKind::Send), true).unwrap(),
            Outcome::Done
        );
        q.accepted(0, &[]);
        assert!(q.local().is_empty());
    }

    #[test]
    fn a_lost_reply_holds_the_text_and_it_is_never_resent() {
        let mut q = Queue::new();
        let Outcome::Queued(a) = q.submit("A", TurnMode::Queue, true).unwrap() else {
            panic!()
        };
        q.act(local(&q, a, ActionKind::Send), true).unwrap();
        q.lost();
        let hold = q.hold().unwrap();
        assert_eq!((hold.kind, hold.text.as_str()), (HoldKind::Send, "A"));
        assert!(q.local().is_empty());
        q.turn_ended();
        assert_eq!(q.next_due(false), None);
        let Outcome::Queued(b) = q.submit("B", TurnMode::Queue, true).unwrap() else {
            panic!()
        };
        assert_eq!(
            q.act(local(&q, b, ActionKind::Send), false),
            Err(QueueError::CheckDelivery)
        );
        assert_eq!(q.release_hold().map(|h| h.text), Some("A".into()));
    }

    #[test]
    fn a_refusal_keeps_the_entry_and_does_not_retry() {
        let mut q = Queue::new();
        let Outcome::Queued(_) = q.submit("A", TurnMode::Queue, true).unwrap() else {
            panic!()
        };
        q.turn_ended();
        assert!(q.next_due(false).is_some());
        q.refused();
        assert_eq!(q.local().len(), 1);
        assert_eq!(q.next_due(false), None);
        assert!(q.hold().is_none());
    }

    #[test]
    fn a_steer_taken_back_or_edited_returns_to_the_local_queue() {
        let mut q = Queue::new();
        q.load(vec![
            row("s1", "steer one", TurnMode::Steer),
            row("q1", "queued", TurnMode::Queue),
        ])
        .unwrap();
        let (s1, q1) = (q.remote()[0].key, q.remote()[1].key);
        let remote = |key, kind| Action {
            source: Source::Remote,
            key,
            kind,
        };
        // Only a steer goes back; a host entry cannot be sent now.
        assert_eq!(
            q.act(remote(q1, ActionKind::Back), true).unwrap(),
            Outcome::Done
        );
        assert_eq!(
            q.act(remote(q1, ActionKind::Send), true).unwrap(),
            Outcome::Done
        );
        let Outcome::Call(Call::Cancel { id, then, .. }) =
            q.act(remote(s1, ActionKind::Edit), true).unwrap()
        else {
            panic!("a cancel")
        };
        assert_eq!((id.as_str(), then), ("s1", Withdraw::Edit));
        assert_eq!(q.accepted(9, &[]), Reply::Edit("steer one".into()));
        let pulled = q.local()[0].key;
        assert_eq!(q.editor(), Editor::Steer(pulled));
        // A stale `queue.updated` from before the cancel is ignored.
        assert!(
            !q.updated(Some(8), vec![row("s1", "steer one", TurnMode::Steer)])
                .unwrap()
        );
        let Outcome::Call(Call::Start { key, mode, .. }) =
            q.submit("steer two", TurnMode::Queue, true).unwrap()
        else {
            panic!("saving steers again")
        };
        assert_eq!((key, mode), (Some(pulled), TurnMode::Steer));
    }

    #[test]
    fn a_clear_restores_every_text_and_a_lost_clear_holds_them() {
        let mut q = Queue::new();
        q.load(vec![row("a", "A", TurnMode::Steer)]).unwrap();
        q.submit("L", TurnMode::Queue, true).unwrap();
        q.clear().unwrap();
        assert_eq!(
            q.accepted(3, &[row("a", "A", TurnMode::Steer)]),
            Reply::Restore("A\n\nL".into())
        );
        assert!(q.is_empty());

        q.load(vec![row("b", "B", TurnMode::Queue)]).unwrap();
        q.clear().unwrap();
        q.lost();
        assert_eq!(
            q.hold().map(|h| (h.kind, h.text.as_str())),
            Some((HoldKind::Clear, "B"))
        );
        assert!(q.remote().is_empty());
    }

    #[test]
    fn the_stop_guard_waits_before_a_second_stop() {
        let mut guard = StopGuard::default();
        assert_eq!(guard.request_stop(false, 10), StopDecision::AbortOnly);
        assert_eq!(guard.request_stop(true, 0), StopDecision::ClearAndAbort);
        assert!(guard.pending(true, 1));
        assert_eq!(guard.wake_deadline(true, 1), Some(1 + STOP_WAIT_MS));
        assert_eq!(guard.request_stop(true, 100), StopDecision::Ignored);
        assert!(!guard.pending(false, 100));
        assert_eq!(
            guard.request_stop(true, 1 + STOP_WAIT_MS),
            StopDecision::ClearAndAbort
        );
        guard.clear();
        assert!(!guard.pending(true, 2));
    }
}
