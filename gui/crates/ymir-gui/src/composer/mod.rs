//! The composer dock: the queue above the text, the mention popup, the attached images, the
//! session pickers and Send/Stop. The wire logic is in `ymir_wire::queue` and
//! `ymir_wire::mention`; this module draws it and routes the presses.

mod attachments;
#[expect(
    clippy::module_inception,
    reason = "the dock's text area has its own file"
)]
mod composer;
mod mention_popup;
mod queue_view;

pub use attachments::{Attachment, Attachments};
pub use composer::{Dock, dock};
pub use mention_popup::KEY as MENTION_POPUP;
pub use ymir_wire::types::{Access, Thinking};
