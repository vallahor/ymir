//! The card scenes: `s1` selected with fixtures, and no host.

use ymir_wire::types::Request;
use ymir_wire::{Snapshot, Transport};

use crate::{State, fixture, scene_sessions};

fn load<T: Transport>(s: &mut State<T>, snapshot: Snapshot, requests: Vec<Request>) {
    scene_sessions(s);
    s.client.select(fixture::SESSION);
    if let Some(timeline) = s.client.timeline_mut() {
        timeline.load(snapshot);
        for request in requests {
            timeline.open_request(request);
        }
    }
}

/// Tool calls in each status, the edit open on its diff, and a btw note.
pub fn tools<T: Transport>(s: &mut State<T>) {
    load(s, fixture::tools_turn(), Vec::new());
    s.cards.toggle("c2");
    s.cards.btw = Some(fixture::btw_note());
}

/// A command waits for its approval.
pub fn approval<T: Transport>(s: &mut State<T>) {
    load(s, fixture::tools_turn(), vec![fixture::approval()]);
}

/// The agent asks to pick an option and to type a name.
pub fn ask<T: Transport>(s: &mut State<T>) {
    load(s, fixture::finished_turn(), fixture::asks());
}

/// The plan as a checklist with two steps done.
pub fn plan<T: Transport>(s: &mut State<T>) {
    load(s, fixture::plan_turn(), Vec::new());
}
