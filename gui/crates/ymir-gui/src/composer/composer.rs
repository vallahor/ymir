//! The composer's state and view: the text area, the session pickers and Send/Stop, and the
//! State methods its presses call.

use std::collections::HashMap;

use rune::{El, TextEdit, Tx, col, row};
use rune_kit::{Button, ButtonVariant, Kit, Select, SelectOption, SelectState, TextArea};
use ymir_wire::client::ComposerNote;
use ymir_wire::fixtures::{event, item};
use ymir_wire::queue::{Action, Call, Outcome};
use ymir_wire::types::{Access, SettingKey, Thinking, TurnMode};
use ymir_wire::{EventType, ItemKind, ItemStatus, Transport};

use super::attachments::{self, Attachments};
use super::mention_popup::{self, Popup};
use super::queue_view::queue_view;
use crate::State;

const ROWS_MAX: usize = 8;
const COMPOSER: &str = "composer";

/// The access picker's text of each `mode` setting.
const fn access_label(access: Access) -> &'static str {
    match access {
        Access::ReadOnly => "Read-only",
        Access::Ask => "Ask",
        Access::Auto => "Auto",
        Access::Full => "Full access",
    }
}

/// The effort picker's text of each `thinking` setting.
const fn thinking_label(thinking: Thinking) -> &'static str {
    match thinking {
        Thinking::Adaptive => "Adaptive",
        Thinking::Off => "Off",
        Thinking::Low => "Low",
        Thinking::Medium => "Medium",
        Thinking::High => "High",
        Thinking::Xhigh => "Extra high",
    }
}

/// The open state of each picker of the dock.
#[derive(Clone, Copy, Debug, Default)]
pub struct Pickers {
    turn_mode: SelectState,
    model: SelectState,
    access: SelectState,
    thinking: SelectState,
}

impl<T: Transport> State<T> {
    /// Puts `id` in force as the session's model: the dock shows it and `settings/write` sends
    /// it. The composer's picker and the settings page both choose a model through it.
    pub(crate) fn choose_model(&mut self, id: &str) {
        self.dock.model = Some(id.to_owned());
        self.client.write_setting(SettingKey::Model, id);
    }
}

/// A session's composer text and images while another session is shown.
#[derive(Default)]
struct Draft {
    text: String,
    attachments: Attachments,
}

/// What the composer keeps beside its text.
pub struct Dock {
    /// How Enter sends while a turn runs: `Queue` keeps it for the turn's end, `Steer` sends it
    /// into the turn.
    pub turn_mode: TurnMode,
    /// The values the user picked this session (`settings/write` sends each one).
    pub model: Option<String>,
    pub access: Option<Access>,
    pub thinking: Option<Thinking>,
    pub popup: Popup,
    pub attachments: Attachments,
    /// The last queue refusal (`QueueError`), until the next send.
    pub notice: Option<String>,
    /// Milliseconds of the last poll, for the Stop guard.
    pub clock_ms: u64,
    pickers: Pickers,
    /// The draft of each session not shown (`ui/app/App.zig` keeps one per session).
    drafts: HashMap<String, Draft>,
}

impl Default for Dock {
    fn default() -> Dock {
        Dock {
            turn_mode: TurnMode::Queue,
            model: None,
            access: None,
            thinking: None,
            popup: Popup::default(),
            attachments: Attachments::default(),
            notice: None,
            clock_ms: 0,
            pickers: Pickers::default(),
            drafts: HashMap::new(),
        }
    }
}

impl<T: Transport> State<T> {
    /// Sends the composer's text: while a turn runs it is queued or steered (`Dock::turn_mode`),
    /// else it starts a turn. A text sent at once stays until the host accepts it (`pump`).
    pub fn submit(&mut self) {
        let prompt = self.composer.text.trim().to_owned();
        if prompt.is_empty() {
            return;
        }
        if self.offline {
            self.echo(&prompt);
            self.composer.clear();
            self.dock.attachments.clear();
            return;
        }
        let running = self.client.running();
        let mode = if running {
            self.dock.turn_mode
        } else {
            TurnMode::Steer
        };
        let images = self.dock.attachments.wire();
        match self.client.submit(&prompt, mode, images) {
            Ok(Outcome::Call(Call::Start { key: None, .. })) => self.dock.notice = None,
            Ok(Outcome::Edit(text)) => self.replace(text),
            Ok(_) => {
                self.dock.notice = None;
                self.composer.clear();
            }
            Err(error) => self.dock.notice = Some(error.to_string()),
        }
    }

    /// A press on a queue bubble's action.
    pub fn act(&mut self, action: Action) {
        match self.client.act(action) {
            Ok(Outcome::Edit(text)) => self.replace(text),
            Ok(_) => self.dock.notice = None,
            Err(error) => self.dock.notice = Some(error.to_string()),
        }
    }

    /// Shows `session`: the picks of the previous one go, its draft and queue wait for its
    /// return, and the draft of `session` comes back with the notes its replies left.
    pub fn select_session(&mut self, session: &str) {
        match self.client.selected().map(str::to_owned) {
            Some(previous) if previous == session => return,
            Some(previous) => {
                // A note not yet taken concerns the draft shown now.
                self.take_note();
                let shown = self.park_shown();
                self.dock.drafts.insert(previous, shown);
            }
            // With no session shown, the text typed stays unless `session` has a draft.
            None => {}
        }
        self.client.select(session);
        if let Some(mut restored) = self.dock.drafts.remove(session) {
            restored.attachments.adopt_waker(&self.dock.attachments);
            self.replace(restored.text);
            self.dock.attachments = restored.attachments;
        }
        for note in self.client.take_parked_notes(session) {
            self.apply_note(note);
        }
        self.reset_picks();
    }

    /// Shows no session, as after the close or trash of the selected one: its draft, images
    /// and picks go.
    pub fn deselect(&mut self) {
        let Some(session) = self.client.selected().map(str::to_owned) else {
            return;
        };
        self.client.deselect();
        self.park_shown();
        self.dock.drafts.remove(&session);
        self.reset_picks();
    }

    /// Takes the text and images shown; the empty composer keeps the image waker.
    fn park_shown(&mut self) -> Draft {
        let text = std::mem::take(&mut self.composer.text);
        self.replace(String::new());
        let attachments = std::mem::take(&mut self.dock.attachments);
        self.dock.attachments.adopt_waker(&attachments);
        Draft { text, attachments }
    }

    fn reset_picks(&mut self) {
        self.dock.model = None;
        self.dock.access = None;
        self.dock.thinking = None;
        self.dock.pickers = Pickers::default();
        self.dock.popup = Popup::default();
        self.dock.notice = None;
    }

    /// Attaches the dropped files the reader thread sent; a refused one shows in the notice.
    pub(crate) fn poll_attachments(&mut self) -> bool {
        match self.dock.attachments.poll() {
            Some(Ok(())) => true,
            Some(Err(error)) => {
                self.dock.notice = Some(error);
                true
            }
            None => false,
        }
    }

    /// The user checked the session: the held text comes back into an empty composer.
    pub fn release_hold(&mut self) {
        if let Some(hold) = self.client.queue_mut().release_hold()
            && self.composer.text.trim().is_empty()
        {
            self.replace(hold.text);
        }
    }

    /// Stop: withdraws the host's queue and interrupts; a second press waits for the turn.
    pub fn stop(&mut self) {
        if !self.offline
            && let Err(error) = self.client.stop(self.dock.clock_ms)
        {
            self.dock.notice = Some(error.to_string());
        }
    }

    /// What the last reply asks of the composer.
    pub(crate) fn take_note(&mut self) -> bool {
        match self.client.take_note() {
            Some(note) => self.apply_note(note),
            None => return false,
        }
        true
    }

    fn apply_note(&mut self, note: ComposerNote) {
        match note {
            ComposerNote::Sent(sent) => {
                // Text typed while the send was in flight stays.
                let text = &self.composer.text;
                if let Some(rest) = text.trim_start().strip_prefix(sent.as_str()) {
                    let rest = rest.trim_start().to_owned();
                    self.replace(rest);
                }
                self.dock.attachments.clear();
            }
            ComposerNote::Replace(text) => self.replace(text),
            ComposerNote::Restore(text) => {
                let draft = self.composer.text.trim();
                let text = if draft.is_empty() {
                    text
                } else {
                    format!("{text}\n\n{draft}")
                };
                self.replace(text);
            }
        }
    }

    fn replace(&mut self, text: String) {
        let end = text.len();
        self.composer = TextEdit::new(text);
        self.composer.set_caret(end);
        self.dock.popup = Popup::default();
    }

    /// A scene has no host to echo the prompt: the timeline adds it as the host would.
    fn echo(&mut self, prompt: &str) {
        let Some(timeline) = self.client.timeline_mut() else {
            return;
        };
        let id = format!("local-{}", timeline.rows().len());
        let message = item(
            &id,
            "local",
            ItemKind::UserMessage,
            ItemStatus::Completed,
            prompt,
        );
        let session = timeline.session().to_owned();
        let data = serde_json::to_value(message).unwrap_or_default();
        timeline.apply(&event(None, &session, EventType::ItemStarted, data));
    }

    /// A draft `turn/start` waits for its reply.
    fn starting(&self) -> bool {
        matches!(
            self.client.queue().flight(),
            Some(Call::Start { key: None, .. })
        )
    }
}

/// The dock under the timeline; overlays (popups, the image preview) go into `overlays`.
pub fn dock<T: Transport + 'static>(
    s: &State<T>,
    k: &Kit,
    window: (f32, f32),
    overlays: &mut Vec<El>,
) -> El {
    let running = s.running();
    let mut dock = col()
        .key("composer-dock")
        .role("form")
        .label("Composer")
        .w_full()
        .px(24.0)
        .pb(16.0)
        .gap(8.0)
        .accepts_extensions(&["png"])
        .on_drop_files(
            |s: &mut State<T>, files: &[std::path::PathBuf], _: &mut Tx| {
                s.dock.notice = s.dock.attachments.drop_files(files).err();
            },
        );
    if let Some(queue) = queue_view(s, k) {
        dock = dock.child(queue);
    }
    if let Some(thumbs) = attachments::thumbnails(s, k) {
        dock = dock.child(thumbs);
    }
    if let Some(preview) = attachments::preview(s, k, window) {
        overlays.push(preview);
    }
    mention_popup::popup(s, k, COMPOSER, overlays);
    let placeholder = if running {
        "Queue a message, or steer the turn…"
    } else {
        "Ask anything… (@ files, / commands, $ skills)"
    };
    let area = TextArea::new(&s.composer)
        .label("Message")
        .placeholder(placeholder)
        .width(None)
        .auto_grow(1, ROWS_MAX)
        .on_edit(|s: &mut State<T>| &mut s.composer)
        .on_change(|s: &mut State<T>, _: &mut Tx| mention_popup::changed(s))
        .on_key_preview(mention_popup::key::<T>)
        .on_input_paste(
            |s: &mut State<T>, content: &rune::ClipboardContent, _: &mut Tx| {
                let Some(image) = content.image() else {
                    return false;
                };
                s.dock.notice = s
                    .dock
                    .attachments
                    .add_png("Pasted image", image.png().to_vec())
                    .err();
                true
            },
        )
        .on_submit(|s: &mut State<T>, _: &mut Tx| s.submit())
        .build(k)
        .key(COMPOSER)
        .grow(1.0);
    let action = if running {
        Button::new("Stop")
            .variant(ButtonVariant::Danger)
            .on_press(|s: &mut State<T>| s.stop())
            .build(k)
            .key("stop")
    } else {
        Button::new("Send")
            .variant(ButtonVariant::Contrast)
            .disabled(s.composer.text.trim().is_empty() || s.starting())
            .on_press(|s: &mut State<T>| s.submit())
            .build(k)
            .key("send")
    };
    let mut input = row()
        .key("composer-row")
        .w_full()
        .gap(8.0)
        .center_y()
        .child(area);
    if running {
        input = input.child(
            Button::new("Steer")
                .variant(ButtonVariant::Outline)
                .disabled(s.composer.text.trim().is_empty())
                .on_press(|s: &mut State<T>| {
                    let mode = s.dock.turn_mode;
                    s.dock.turn_mode = TurnMode::Steer;
                    s.submit();
                    s.dock.turn_mode = mode;
                })
                .build(k)
                .key("steer"),
        );
    }
    dock.child(input.child(action))
        .child(pickers(s, k, overlays))
}

/// The model, access, effort and turn-mode pickers.
fn pickers<T: Transport + 'static>(s: &State<T>, k: &Kit, overlays: &mut Vec<El>) -> El {
    let models: Vec<SelectOption> = s
        .client
        .catalog()
        .models
        .iter()
        .map(|m| {
            let label = if m.name.is_empty() { &m.id } else { &m.name };
            SelectOption::new(format!("{}/{}", m.provider, m.id), label.as_str())
        })
        .collect();
    let access: Vec<SelectOption> = Access::ALL
        .iter()
        .map(|&a| SelectOption::new(a.as_str(), access_label(a)))
        .collect();
    let thinking: Vec<SelectOption> = Thinking::ALL
        .iter()
        .map(|&t| SelectOption::new(t.as_str(), thinking_label(t)))
        .collect();
    let turn_modes = [
        SelectOption::new(TurnMode::Queue.as_str(), "Queue while running"),
        SelectOption::new(TurnMode::Steer.as_str(), "Steer while running"),
    ];
    let model = Select::options("model", &models)
        .label("Model")
        .placeholder("Model")
        .current(s.dock.model.as_deref())
        .open_state(&s.dock.pickers.model, |s: &mut State<T>| {
            &mut s.dock.pickers.model
        })
        .on_choose(|s: &mut State<T>, id, _| s.choose_model(id))
        .build(k, overlays)
        .key("model");
    let access = Select::options("access", &access)
        .label("Access")
        .placeholder("Access")
        .current(s.dock.access.map(Access::as_str))
        .open_state(&s.dock.pickers.access, |s: &mut State<T>| {
            &mut s.dock.pickers.access
        })
        .on_choose(|s: &mut State<T>, id, _| {
            s.dock.access = Access::parse(id);
            s.client.write_setting(SettingKey::Mode, id);
        })
        .build(k, overlays)
        .key("access");
    let thinking = Select::options("thinking", &thinking)
        .label("Effort")
        .placeholder("Effort")
        .current(s.dock.thinking.map(Thinking::as_str))
        .open_state(&s.dock.pickers.thinking, |s: &mut State<T>| {
            &mut s.dock.pickers.thinking
        })
        .on_choose(|s: &mut State<T>, id, _| {
            s.dock.thinking = Thinking::parse(id);
            s.client.write_setting(SettingKey::Thinking, id);
        })
        .build(k, overlays)
        .key("thinking");
    let turn_mode = Select::options("turn-mode", &turn_modes)
        .label("While a turn runs")
        .current(Some(s.dock.turn_mode.as_str()))
        .open_state(&s.dock.pickers.turn_mode, |s: &mut State<T>| {
            &mut s.dock.pickers.turn_mode
        })
        .on_choose(|s: &mut State<T>, id, _| {
            if let Some(mode) = TurnMode::parse(id) {
                s.dock.turn_mode = mode;
            }
        })
        .build(k, overlays)
        .key("turn-mode");
    row()
        .key("pickers")
        .gap(8.0)
        .center_y()
        .child(model)
        .child(access)
        .child(thinking)
        .child(turn_mode)
}
