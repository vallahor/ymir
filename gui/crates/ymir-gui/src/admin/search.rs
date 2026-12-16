//! The settings search: a filter over the `settings/schema` labels. Each match shows its value
//! in the global, project and session layers and writes each layer on its own.

use rune::{El, col, row, text};
use rune_kit::{Button, Kit, Switch, TextInput};
use serde_json::Value;
use ymir_wire::Transport;
use ymir_wire::admin::{Scope, SettingSchema, SettingType, label, layer_value, search, value_text};
use ymir_wire::types::SettingKey;

use crate::State;
use crate::pages::muted;

pub fn field<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    TextInput::new(&s.pages.forms.search)
        .label("Search settings")
        .placeholder("Search settings")
        .on_edit(|s: &mut State<T>| &mut s.pages.forms.search)
        .build(k)
        .key("settings-search")
}

/// The matches of the search, or `None` when the filter is empty.
pub fn results<T: Transport + 'static>(s: &State<T>, k: &Kit) -> Option<El> {
    let query = s.pages.forms.search.text.trim();
    if query.is_empty() {
        return None;
    }
    let Some(schema) = &s.client.admin().schema else {
        return Some(muted(k, "search-loading", "Loading the settings schema…"));
    };
    let found = search(schema, query);
    let mut list = col()
        .key("search-results")
        .role("list")
        .label("Settings found")
        .gap(4.0);
    if found.is_empty() {
        list = list.child(muted(k, "search-empty", "No setting matches"));
    }
    for setting in found {
        list = list.child(setting_row(s, k, setting));
    }
    Some(list)
}

fn setting_row<T: Transport + 'static>(s: &State<T>, k: &Kit, schema: &SettingSchema) -> El {
    let value = super::setting(s, &schema.key);
    let mut line = row()
        .key(format!("setting-{}", schema.key))
        .role("listitem")
        .label(label(&schema.key))
        .gap(12.0)
        .items_center()
        .child(
            text(label(&schema.key))
                .key("label")
                .font(k.ty.ui)
                .color(k.c.text_base)
                .w(200.0),
        );
    for scope in Scope::ALL {
        let current = value.and_then(|v| layer_value(v, scope));
        let allowed = schema.scopes.is_empty()
            || schema
                .scopes
                .iter()
                .any(|l| Scope::of_layer(*l) == Some(scope));
        line = line.child(cell::<T>(k, schema, scope, current, allowed));
    }
    line
}

fn cell<T: Transport + 'static>(
    k: &Kit,
    schema: &SettingSchema,
    scope: Scope,
    current: Option<&Value>,
    allowed: bool,
) -> El {
    let key = SettingKey::parse(&schema.key).filter(|_| allowed);
    let words = format!("{}: {}", scope.label(), value_text(current));
    let mut cell = row()
        .key(scope.id())
        .role("group")
        .label(words.as_str())
        .gap(4.0)
        .items_center();
    match (key, schema.kind) {
        (Some(key), SettingType::Boolean) => {
            let on = current.and_then(Value::as_bool).unwrap_or(false);
            cell = cell.child(
                Switch::new(on)
                    .label(format!("{} {}", scope.label(), label(&schema.key)))
                    .on_toggle(move |s: &mut State<T>| {
                        s.client
                            .write_setting_in(scope.write_scope(), key, Value::Bool(!on));
                    })
                    .build(k)
                    .key("toggle"),
            );
        }
        (key, _) => {
            cell = cell.child(muted(k, "value", &words));
            if let (Some(key), Some(_)) = (key, current) {
                cell = cell.child(
                    Button::new("Clear")
                        .on_press(move |s: &mut State<T>| {
                            s.client
                                .write_setting_in(scope.write_scope(), key, Value::Null);
                        })
                        .build(k)
                        .key("clear"),
                );
            }
        }
    }
    cell
}
