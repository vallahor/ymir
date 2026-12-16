//! The providers section: each provider's key source, a masked key form, the browser sign-in,
//! the custom providers, a provider's models and the credential pool; and the first run's
//! "Set up a provider" when no provider is set.

use rune::{El, col, row, secret_input, text};
use rune_kit::{Button, Kit, TextInput};
use ymir_wire::Transport;
use ymir_wire::admin::{SigninAction, SigninPhase, custom_params, key_text, no_provider};
use ymir_wire::settings::Section;
use ymir_wire::types::KeySource;

use crate::State;
use crate::pages::{Page, heading, muted};

pub fn section<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    let Some(result) = &s.client.panels().providers else {
        return muted(k, "providers-loading", "Loading providers…");
    };
    let title = if no_provider(result) {
        "Add a provider"
    } else {
        "Connected"
    };
    let mut list = col()
        .key("providers")
        .role("list")
        .label("Providers")
        .gap(6.0)
        .child(heading(k, "providers-heading", title));
    for provider in &result.providers {
        let id = provider.id.clone();
        let mut line = row()
            .key(format!("provider-{}", provider.id))
            .role("listitem")
            .label(provider.name.as_str())
            .gap(8.0)
            .items_center()
            .child(
                text(format!("{} · {}", provider.name, key_text(provider)))
                    .key("key-source")
                    .font(k.ty.ui)
                    .color(k.c.text_base),
            )
            .child(
                Button::new("Set key")
                    .on_press(move |s: &mut State<T>| open_key(s, &id))
                    .build(k)
                    .key(format!("provider-key-{}", provider.id)),
            );
        if provider.key == KeySource::File {
            let id = provider.id.clone();
            line = line.child(
                Button::new("Remove key")
                    .on_press(move |s: &mut State<T>| s.client.set_provider_key(&id, None))
                    .build(k)
                    .key(format!("provider-unset-{}", provider.id)),
            );
        }
        if provider.sign_in {
            let id = provider.id.clone();
            line = line.child(
                Button::new("Sign in")
                    .on_press(move |s: &mut State<T>| {
                        s.pages.forms.signin_for = Some(id.clone());
                        s.client.provider_signin(&id, SigninAction::SignIn);
                    })
                    .build(k)
                    .key(format!("provider-signin-{}", provider.id)),
            );
        }
        let id = provider.id.clone();
        line = line.child(
            Button::new("Models")
                .on_press(move |s: &mut State<T>| s.client.load_provider_models(&id))
                .build(k)
                .key(format!("provider-models-{}", provider.id)),
        );
        list = list.child(line);
        if s.pages.forms.key_for.as_deref() == Some(provider.id.as_str()) {
            list = list.child(key_form(s, k, &provider.key_env));
        }
    }
    if let Some(phase) = result.signin.phase {
        let words = format!("Sign-in: {} {}", phase.as_str(), result.signin.message);
        list = list.child(muted(k, "signin-state", words.trim_end()));
        if let (SigninPhase::Waiting, Some(id)) = (phase, s.pages.forms.signin_for.clone()) {
            list = list.child(
                Button::new("Cancel sign-in")
                    .on_press(move |s: &mut State<T>| {
                        s.client.provider_signin(&id, SigninAction::Cancel);
                    })
                    .build(k)
                    .key("signin-cancel"),
            );
        }
    }
    if let Some(url) = &s.client.admin().signin_url {
        list = list.child(muted(k, "signin-url", &format!("Sign-in page: {url}")));
    }
    if result.claude.known {
        let words = if result.claude.logged_in {
            format!("Claude Code: signed in ({})", result.claude.email)
        } else {
            "Claude Code: not signed in".to_owned()
        };
        list = list.child(muted(k, "claude-login", &words));
    }
    if !result.message.is_empty() {
        list = list.child(muted(k, "providers-message", &result.message));
    }
    list.child(custom(s, k))
        .child(models(s, k))
        .child(pool(s, k))
        .child(notice(s, k))
}

fn open_key<T: Transport>(s: &mut State<T>, id: &str) {
    let forms = &mut s.pages.forms;
    forms.key.clear();
    forms.provider_notice = None;
    forms.key_for = (forms.key_for.as_deref() != Some(id)).then(|| id.to_owned());
}

fn key_form<T: Transport + 'static>(s: &State<T>, k: &Kit, env: &str) -> El {
    let field = secret_input(&s.pages.forms.key, k.ty.ui)
        .on_secret_edit(|s: &mut State<T>| &mut s.pages.forms.key)
        .key("provider-key-input")
        .label(format!("API key ({env})"))
        .w(320.0);
    row()
        .key("provider-key-form")
        .gap(8.0)
        .items_center()
        .child(field)
        .child(
            Button::new("Save key")
                .on_press(save_key::<T>)
                .build(k)
                .key("provider-key-save"),
        )
        .child(
            Button::new("Cancel")
                .on_press(|s: &mut State<T>| {
                    s.pages.forms.key.clear();
                    s.pages.forms.key_for = None;
                })
                .build(k)
                .key("provider-key-cancel"),
        )
}

/// Sends the typed key; the key is read only into the sent params, and the form closes when
/// the host acknowledges it (`super::sync`).
fn save_key<T: Transport>(s: &mut State<T>) {
    let Some(id) = s.pages.forms.key_for.clone() else {
        return;
    };
    if s.pages
        .forms
        .key
        .expose_secret(|text| text.trim().is_empty())
    {
        s.pages.forms.provider_notice = Some("Type a key first".into());
        return;
    }
    s.pages.forms.provider_notice = None;
    let key = s
        .pages
        .forms
        .key
        .expose_secret(|text| text.trim().to_owned());
    s.client.set_provider_key(&id, Some(key));
}

fn custom<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    let mut block = col().key("custom-providers").gap(6.0);
    if let Some(result) = &s.client.panels().providers {
        for provider in &result.custom {
            let name = provider.name.clone();
            block = block.child(
                row()
                    .key(format!("custom-{}", provider.name))
                    .role("listitem")
                    .label(provider.name.as_str())
                    .gap(8.0)
                    .items_center()
                    .child(muted(
                        k,
                        "url",
                        &format!("{} · {}", provider.name, provider.url),
                    ))
                    .child(
                        Button::new("Remove")
                            .on_press(move |s: &mut State<T>| {
                                s.client.remove_custom_provider(&name)
                            })
                            .build(k)
                            .key("remove"),
                    ),
            );
        }
    }
    let forms = &s.pages.forms;
    if !forms.custom_open {
        return block.child(
            Button::new("Add a custom provider")
                .on_press(|s: &mut State<T>| s.pages.forms.custom_open = true)
                .build(k)
                .key("custom-open"),
        );
    }
    block
        .child(
            TextInput::new(&forms.custom_name)
                .label("Name")
                .placeholder("Name")
                .on_edit(|s: &mut State<T>| &mut s.pages.forms.custom_name)
                .build(k)
                .key("custom-name"),
        )
        .child(
            TextInput::new(&forms.custom_url)
                .label("Base URL")
                .placeholder("https://host/v1")
                .on_edit(|s: &mut State<T>| &mut s.pages.forms.custom_url)
                .build(k)
                .key("custom-url"),
        )
        .child(
            TextInput::new(&forms.custom_models)
                .label("Models")
                .placeholder("model-a, model-b")
                .on_edit(|s: &mut State<T>| &mut s.pages.forms.custom_models)
                .build(k)
                .key("custom-models"),
        )
        .child(
            secret_input(&forms.custom_key, k.ty.ui)
                .on_secret_edit(|s: &mut State<T>| &mut s.pages.forms.custom_key)
                .key("custom-key")
                .label("API key (empty for a local server)")
                .w(320.0),
        )
        .child(
            Button::new("Save provider")
                .on_press(save_custom::<T>)
                .build(k)
                .key("custom-save"),
        )
}

fn save_custom<T: Transport>(s: &mut State<T>) {
    let target = s.client.custom_target();
    let forms = &mut s.pages.forms;
    // The form is checked first; the key is read only into the sent params, and the form
    // resets when the host acknowledges it (`super::sync`).
    match custom_params(
        target.session,
        target.root,
        &forms.custom_name.text,
        &forms.custom_url.text,
        String::new(),
        &forms.custom_models.text,
    ) {
        Ok(mut params) => {
            forms.provider_notice = None;
            params.key = forms.custom_key.expose_secret(str::to_owned);
            s.client.set_custom_provider(&params);
        }
        // The typed key stays in its masked field only.
        Err(why) => forms.provider_notice = Some(why.to_owned()),
    }
}

fn models<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    let Some((provider, result)) = &s.client.admin().models else {
        return col().key("provider-models");
    };
    let mut list = col()
        .key("provider-models")
        .role("list")
        .label(format!("Models of {provider}"))
        .gap(2.0)
        .child(heading(
            k,
            "provider-models-title",
            &format!("Models of {provider}"),
        ));
    for model in &result.models {
        list = list.child(muted(k, &format!("model-{}", model.id), &model.id));
    }
    if !result.message.is_empty() {
        list = list.child(muted(k, "provider-models-message", &result.message));
    }
    list
}

fn pool<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    let mut block = col().key("pool").gap(2.0).child(
        Button::new("Credential pool")
            .on_press(|s: &mut State<T>| s.client.load_pool())
            .build(k)
            .key("pool-load"),
    );
    if let Some(pool) = &s.client.admin().pool {
        for slot in &pool.slots {
            let mut words = format!(
                "{} · {} · {}",
                slot.provider,
                slot.kind.as_str(),
                slot.credential_hint
            );
            if slot.auth_failed {
                words.push_str(" · auth failed");
            }
            block = block.child(muted(k, &format!("pool-{}", slot.id), &words));
        }
        if pool.slots.is_empty() {
            block = block.child(muted(k, "pool-empty", "No credentials in the pool"));
        }
    }
    block
}

fn notice<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    match &s.pages.forms.provider_notice {
        Some(why) => text(why.as_str())
            .key("admin-notice")
            .role("alert")
            .font(k.ty.ui)
            .color(k.c.danger.fg),
        None => col().key("admin-notice"),
    }
}

/// The first run, in the start view (no session selected): no provider has a key or a login.
/// `None` once one has, or while a session shows.
pub fn first_run<T: Transport + 'static>(s: &State<T>, k: &Kit) -> Option<El> {
    let result = s.client.panels().providers.as_ref()?;
    if s.client.timeline().is_some() || !no_provider(result) {
        return None;
    }
    let project = s
        .client
        .root()
        .and_then(|root| root.rsplit(['/', '\\']).find(|part| !part.is_empty()))
        .unwrap_or("Ymir");
    Some(
        col()
            .key("first-run")
            .role("group")
            .label("First run")
            .grow(1.0)
            .h_full()
            .center()
            .gap(12.0)
            .child(heading(k, "first-run-project", project))
            .child(muted(
                k,
                "first-run-hint",
                "No model provider is set up. Add a key or sign in to start.",
            ))
            .child(
                Button::new("Set up a provider")
                    .on_press(|s: &mut State<T>| {
                        s.pages.section = Section::Providers;
                        s.open_page(Page::Settings);
                    })
                    .build(k)
                    .key("first-run-setup"),
            ),
    )
}
