//! The admin pages: providers and the first run, grammars, the settings search with its scope
//! layers, the prices and limits of usage, and the sandbox layers, grants and policy log. The
//! model is `ymir_wire::admin`; this module draws it and keeps the form state.

pub mod grammars;
pub mod providers;
pub mod sandbox;
pub mod scenes;
pub mod search;
pub mod usage;

use rune::{SecretInput, TextEdit};
use ymir_wire::Transport;
use ymir_wire::admin::{Call, Outcome, RATES, is_security, write_notice};
use ymir_wire::types::{SettingKey, SettingValue};

use crate::State;

/// What the admin forms keep between frames. A key lives only in a `SecretInput`, which
/// masks it and redacts it in `Debug`.
pub struct Forms {
    /// The provider whose key form is open.
    pub key_for: Option<String>,
    pub key: SecretInput,
    pub custom_open: bool,
    pub custom_name: TextEdit,
    pub custom_url: TextEdit,
    pub custom_models: TextEdit,
    pub custom_key: SecretInput,
    /// The provider whose browser sign-in was started, for its Cancel.
    pub signin_for: Option<String>,
    /// Why the last provider form was not sent.
    pub provider_notice: Option<String>,
    /// Why the last price form was not sent.
    pub price_notice: Option<String>,
    /// What the last acknowledged security write did.
    pub sandbox_notice: Option<String>,
    /// The filter of the settings search.
    pub search: TextEdit,
    pub price_provider: TextEdit,
    pub price_model: TextEdit,
    /// The rates of the price form, in `RATES` order.
    pub rates: [TextEdit; RATES.len()],
    /// `x-ymir/providers/list` was asked once for the first run.
    providers_asked: bool,
}

impl Default for Forms {
    fn default() -> Forms {
        Forms {
            key_for: None,
            key: SecretInput::empty().single_line(),
            custom_open: false,
            custom_name: TextEdit::new(""),
            custom_url: TextEdit::new(""),
            custom_models: TextEdit::new(""),
            custom_key: SecretInput::empty().single_line(),
            signin_for: None,
            provider_notice: None,
            price_notice: None,
            sandbox_notice: None,
            search: TextEdit::new(""),
            price_provider: TextEdit::new(""),
            price_model: TextEdit::new(""),
            rates: std::array::from_fn(|_| TextEdit::new("")),
            providers_asked: false,
        }
    }
}

/// Asks for the providers once the handshake is done, for the first run (at most once), and
/// tells each security write the host acknowledged.
pub fn sync<T: Transport>(s: &mut State<T>) {
    let acked = std::mem::take(&mut s.client.admin_mut().acked);
    if let Some(last) = acked.iter().rev().find(|w| is_security(w.key)) {
        s.pages.forms.sandbox_notice = Some(write_notice(last));
    }
    let outcomes = std::mem::take(&mut s.client.admin_mut().outcomes);
    let forms = &mut s.pages.forms;
    for outcome in outcomes {
        match outcome {
            Outcome::Acked(Call::ProviderKey) => {
                forms.key.clear();
                forms.key_for = None;
            }
            Outcome::Acked(Call::Custom { remove: false }) => {
                forms.custom_open = false;
                forms.custom_name = TextEdit::new("");
                forms.custom_url = TextEdit::new("");
                forms.custom_models = TextEdit::new("");
                forms.custom_key.clear();
            }
            Outcome::Refused(Call::ProviderKey | Call::Custom { .. } | Call::Signin, why) => {
                forms.provider_notice = Some(why);
            }
            Outcome::Refused(Call::PriceOverride | Call::PriceRefresh, why) => {
                forms.price_notice = Some(why);
            }
            Outcome::Acked(_) | Outcome::Refused(..) => {}
        }
    }
    if !s.offline
        && s.client.ready()
        && s.client.panels().providers.is_none()
        && !s.pages.forms.providers_asked
    {
        s.pages.forms.providers_asked = true;
        s.client.load_providers();
    }
}

/// The setting `key` as the host gave it, with its chain.
pub fn setting<'a, T: Transport>(s: &'a State<T>, key: &str) -> Option<&'a SettingValue> {
    s.client
        .panels()
        .settings
        .as_ref()?
        .iter()
        .find(|setting| setting.key == key)
}

/// The setting of a known key.
pub fn known<T: Transport>(s: &State<T>, key: SettingKey) -> Option<&SettingValue> {
    setting(s, key.as_str())
}
