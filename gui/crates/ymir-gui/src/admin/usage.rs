//! The usage page's admin part: the account limits and their pace (`x-ymir/usage`), the
//! manual prices (`x-ymir/usage.price_override`) and the price refresh
//! (`x-ymir/usage.price_refresh`).

use rune::{El, col, row};
use rune_kit::{Button, Kit, TextInput};
use ymir_wire::Transport;
use ymir_wire::admin::{
    PriceOverrideAction, RATES, Rates, parse_rates, price_text, refresh_text, window_text,
};
use ymir_wire::types::Method;

use crate::State;
use crate::pages::{heading, muted};

/// Asks for the limits and the prices the first time the page opens.
pub fn load<T: Transport>(s: &mut State<T>) {
    let admin = s.client.admin();
    let limits = admin.limits.is_none() && admin.serves(Method::Usage);
    let prices = admin.prices.is_none();
    if limits {
        s.client.load_limits();
    }
    if prices {
        s.client.list_prices();
    }
}

pub fn panel<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    col()
        .key("usage-admin")
        .gap(8.0)
        .child(limits(s, k))
        .child(prices(s, k))
}

fn limits<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    let mut block = col()
        .key("usage-limits")
        .role("list")
        .label("Provider limits")
        .gap(2.0)
        .child(heading(k, "usage-limits-title", "Provider limits"));
    if !s.client.admin().serves(Method::Usage) {
        return block.child(muted(
            k,
            "usage-limits-unavailable",
            "Provider limits are not available on this host",
        ));
    }
    let Some(limit) = &s.client.admin().limits else {
        return block.child(muted(k, "usage-limits-loading", "Loading limits…"));
    };
    let provider = limit.provider.as_deref().unwrap_or("provider");
    block = block.child(muted(
        k,
        "usage-limits-state",
        &format!("{provider}: {}", limit.state),
    ));
    for window in &limit.windows {
        block = block.child(muted(
            k,
            &format!("limit-{}", window.kind),
            &window_text(window, s.pages.unix_ms),
        ));
    }
    if let Some(why) = limit.error.as_ref().or(limit.failure.as_ref()) {
        block = block.child(muted(k, "usage-limits-error", why));
    }
    block
}

fn prices<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    let forms = &s.pages.forms;
    let mut block = col()
        .key("usage-prices")
        .role("list")
        .label("Manual prices")
        .gap(4.0)
        .child(heading(k, "usage-prices-title", "Manual prices"));
    for price in s.client.admin().prices.iter().flatten() {
        let (provider, model) = (price.provider.clone(), price.model.clone());
        block = block.child(
            row()
                .key(format!("price-{}/{}", price.provider, price.model))
                .role("listitem")
                .label(format!("{}/{}", price.provider, price.model))
                .gap(8.0)
                .items_center()
                .child(muted(k, "line", &price_text(price)))
                .child(
                    Button::new("Delete")
                        .on_press(move |s: &mut State<T>| {
                            s.client.price_override(
                                PriceOverrideAction::Delete,
                                Some((&provider, &model)),
                                Rates::default(),
                            );
                        })
                        .build(k)
                        .key("delete"),
                ),
        );
    }
    let mut form = row()
        .key("price-form")
        .gap(6.0)
        .items_center()
        .child(
            TextInput::new(&forms.price_provider)
                .label("Provider")
                .placeholder("provider")
                .on_edit(|s: &mut State<T>| &mut s.pages.forms.price_provider)
                .build(k)
                .key("price-provider")
                .w(120.0),
        )
        .child(
            TextInput::new(&forms.price_model)
                .label("Model")
                .placeholder("model")
                .on_edit(|s: &mut State<T>| &mut s.pages.forms.price_model)
                .build(k)
                .key("price-model")
                .w(160.0),
        );
    for (at, (name, label)) in RATES.into_iter().enumerate() {
        form = form.child(
            TextInput::new(&forms.rates[at])
                .label(label)
                .placeholder(label)
                .on_edit(move |s: &mut State<T>| &mut s.pages.forms.rates[at])
                .build(k)
                .key(format!("price-{name}"))
                .w(90.0),
        );
    }
    form = form
        .child(
            Button::new("Set price")
                .on_press(set_price::<T>)
                .build(k)
                .key("price-set"),
        )
        .child(
            Button::new("Refresh prices")
                .on_press(|s: &mut State<T>| s.client.refresh_prices(true))
                .build(k)
                .key("price-refresh"),
        );
    block = block.child(form);
    if let Some(refresh) = &s.client.admin().refresh {
        block = block.child(muted(k, "price-refresh-result", &refresh_text(refresh)));
    }
    if let Some(why) = &forms.price_notice {
        block = block.child(muted(k, "price-notice", why));
    }
    block
}

fn set_price<T: Transport>(s: &mut State<T>) {
    let forms = &mut s.pages.forms;
    let provider = forms.price_provider.text.trim().to_owned();
    let model = forms.price_model.text.trim().to_owned();
    if provider.is_empty() || model.is_empty() {
        forms.price_notice = Some("A price needs a provider and a model".into());
        return;
    }
    let texts: [&str; RATES.len()] = std::array::from_fn(|at| forms.rates[at].text.as_str());
    match parse_rates(texts) {
        Ok(rates) => {
            forms.price_notice = None;
            s.client
                .price_override(PriceOverrideAction::Set, Some((&provider, &model)), rates);
        }
        Err(why) => forms.price_notice = Some(why),
    }
}
