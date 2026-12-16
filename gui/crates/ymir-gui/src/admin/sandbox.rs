//! The sandbox layers: the Policy switch and the OS sandbox switch of each scope layer, the
//! secret and policy grants with their revoke, and the policy log (`session/policy_log`).

use rune::{El, col, row, text};
use rune_kit::{Button, Kit, Switch};
use serde_json::Value;
use ymir_wire::Transport;
use ymir_wire::admin::{Scope, grants, layer_value, policy_row_text, revoked};
use ymir_wire::types::{Method, OnOff, SettingKey};

use crate::State;
use crate::pages::{heading, muted};

/// The two on/off keys each layer shows.
const SWITCHES: [(SettingKey, &str); 2] = [
    (SettingKey::PolicyEnabled, "Policy"),
    (SettingKey::Sandbox, "OS sandbox"),
];

const GRANTS: [(SettingKey, &str); 2] = [
    (SettingKey::SecretGrants, "Secret grants"),
    (SettingKey::PolicyGrants, "Policy grants"),
];

pub fn section<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    let mut layers = col()
        .key("sandbox-layers")
        .role("list")
        .label("Layers")
        .gap(6.0)
        .child(heading(k, "sandbox-layers-title", "Layers"));
    for scope in Scope::ALL {
        layers = layers.child(layer(s, k, scope));
    }
    col()
        .key("sandbox-admin")
        .gap(12.0)
        .child(layers)
        .child(policy_log(s, k))
}

fn layer<T: Transport + 'static>(s: &State<T>, k: &Kit, scope: Scope) -> El {
    let mut line = row().key("switches").gap(12.0).items_center().child(
        text(scope.label())
            .key("name")
            .font(k.ty.ui)
            .color(k.c.text_base)
            .w(80.0),
    );
    for (key, name) in SWITCHES {
        let set = super::known(s, key)
            .and_then(|v| layer_value(v, scope))
            .and_then(Value::as_str)
            .and_then(OnOff::parse);
        let next = if set == Some(OnOff::On) {
            OnOff::Off
        } else {
            OnOff::On
        };
        let words = format!("{name} ({})", set.map_or("inherit", OnOff::as_str));
        line = line.child(
            Switch::new(set == Some(OnOff::On))
                .label(format!("{} {name}", scope.label()))
                .description(words)
                .on_toggle(move |s: &mut State<T>| {
                    let value = Value::String(next.as_str().to_owned());
                    s.client.write_setting_in(scope.write_scope(), key, value);
                })
                .build(k)
                .key(key.as_str()),
        );
        if set.is_some() {
            line = line.child(
                Button::new("Inherit")
                    .on_press(move |s: &mut State<T>| {
                        s.client
                            .write_setting_in(scope.write_scope(), key, Value::Null);
                    })
                    .build(k)
                    .key(format!("{}-inherit", key.as_str())),
            );
        }
    }
    let mut block = col()
        .key(format!("layer-{}", scope.id()))
        .role("listitem")
        .label(scope.label())
        .gap(4.0)
        .child(line);
    if scope.allows_grants() {
        for (key, name) in GRANTS {
            let list = grants(super::known(s, key), scope);
            for grant in &list {
                let value = revoked(&list, grant);
                block = block.child(
                    Button::new(format!("Revoke {name}: {grant}"))
                        .on_press(move |s: &mut State<T>| {
                            s.client
                                .write_setting_in(scope.write_scope(), key, value.clone());
                            s.pages.forms.notice = Some(format!("{}: revoked", key.as_str()));
                        })
                        .build(k)
                        .key(format!("revoke-{}-{grant}", key.as_str())),
                );
            }
        }
    }
    block
}

fn policy_log<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    let admin = s.client.admin();
    let mut block = col()
        .key("policy-log")
        .role("list")
        .label("Policy log")
        .gap(2.0)
        .child(heading(k, "policy-log-title", "Policy log"))
        .child(
            Button::new("Refresh")
                .on_press(|s: &mut State<T>| s.client.load_policy_log())
                .build(k)
                .key("policy-log-refresh"),
        );
    if let Some(why) = &s.pages.forms.notice {
        block = block.child(muted(k, "sandbox-notice", why));
    }
    if !admin.serves(Method::SessionPolicyLog) {
        return block.child(muted(
            k,
            "policy-log-unsupported",
            "Server does not support session/policy_log.",
        ));
    }
    let Some(rows) = &admin.policy_log else {
        return block.child(muted(k, "policy-log-empty", "No policy log loaded"));
    };
    if rows.is_empty() {
        return block.child(muted(k, "policy-log-empty", "No policy decisions yet"));
    }
    for entry in rows {
        block = block.child(
            text(policy_row_text(entry))
                .key(format!("policy-{}", entry.id))
                .role("listitem")
                .label(policy_row_text(entry))
                .font(k.ty.ui)
                .color(k.c.text_base),
        );
    }
    block
}
