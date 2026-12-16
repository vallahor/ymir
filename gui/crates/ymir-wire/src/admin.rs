//! The model of the admin pages: providers (keys, browser sign-in, custom providers, models,
//! the credential pool), grammars, the settings schema and its search, the sandbox layers and
//! grants, the policy log, and the price override, price refresh and provider limits of usage
//! (`ui/app/settings_*.zig`, `SettingsPages.zig`, `SandboxView.zig`, `UsagePage.zig`,
//! `model_prices.zig`, `spend_watch.zig`). The records mirror `ui/client/wire.zig`.
//!
//! A key or a custom provider's key is a secret: the records that carry one redact it in
//! `Debug`, and nothing here returns it as display text.

use std::fmt;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::types::{
    EventType, Method, ModelInfo, ProvidersResult, SettingKey, SettingLayer, SettingValue,
    WriteScope, wire_enum,
};

/// The rows one `session/policy_log` asks for (`SandboxView.zig`, `POLICY_LOG_MAX`).
pub const POLICY_LOG_MAX: i64 = 50;

/// What a `Debug` of a secret shows.
const REDACTED: &str = "<redacted>";

// ---- providers -------------------------------------------------------------------------------

wire_enum!(
    /// What `x-ymir/providers/signin` does.
    SigninAction { SignIn = "sign_in", Cancel = "cancel", SignOut = "sign_out" }
);

wire_enum!(
    /// The state of the browser sign-in.
    SigninPhase { None = "none", Waiting = "waiting", SignedIn = "signed_in", Failed = "failed" }
);

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Signin {
    #[serde(default)]
    pub phase: Option<SigninPhase>,
    #[serde(default)]
    pub message: String,
}

/// A custom OpenAI-compatible provider of ymir's env file.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct CustomProvider {
    pub name: String,
    #[serde(default)]
    pub url: String,
}

/// Claude Code's own login.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct ClaudeLogin {
    #[serde(default)]
    pub known: bool,
    #[serde(default)]
    pub logged_in: bool,
    #[serde(default)]
    pub method: String,
    #[serde(default)]
    pub email: String,
    #[serde(default)]
    pub plan: String,
}

/// `x-ymir/providers/key`. `key: None` removes the key of ymir's env file.
#[derive(Clone, PartialEq, Serialize)]
pub struct ProviderKeyParams {
    pub session: String,
    pub provider: String,
    pub key: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub root: Option<String>,
}

impl fmt::Debug for ProviderKeyParams {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ProviderKeyParams")
            .field("session", &self.session)
            .field("provider", &self.provider)
            .field("key", &self.key.as_ref().map(|_| REDACTED))
            .field("root", &self.root)
            .finish()
    }
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct ProviderSigninParams {
    pub session: String,
    pub provider: String,
    pub action: SigninAction,
}

#[derive(Clone, Debug, Default, PartialEq, Deserialize)]
pub struct ProviderSigninResult {
    #[serde(default)]
    pub url: Option<String>,
    #[serde(default)]
    pub list: ProvidersResult,
}

/// `x-ymir/providers/custom`: adds `name` (empty `key` for a local server), or removes it.
#[derive(Clone, PartialEq, Serialize)]
pub struct ProviderCustomParams {
    pub session: String,
    pub name: String,
    pub url: String,
    pub key: String,
    /// Model ids, comma separated.
    pub models: String,
    pub remove: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub root: Option<String>,
}

impl fmt::Debug for ProviderCustomParams {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ProviderCustomParams")
            .field("session", &self.session)
            .field("name", &self.name)
            .field("url", &self.url)
            .field("key", &REDACTED)
            .field("models", &self.models)
            .field("remove", &self.remove)
            .finish()
    }
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct ProviderModelsParams {
    pub session: String,
    pub provider: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub root: Option<String>,
}

#[derive(Clone, Debug, Default, PartialEq, Deserialize)]
pub struct ProviderModelsResult {
    #[serde(default)]
    pub models: Vec<ModelInfo>,
    /// Why no list came; empty when one came.
    #[serde(default)]
    pub message: String,
}

wire_enum!(
    PoolAction {
        List = "list",
        AddSlot = "add_slot",
        RemoveSlot = "remove_slot",
        ClearAuth = "clear_auth",
        AddFailover = "add_failover",
        RemoveFailover = "remove_failover",
        SetSafetyCap = "set_safety_cap",
        ImportEnv = "import_env",
    }
);

wire_enum!(PoolSlotKind { ApiKey = "api_key", OauthToken = "oauth_token", CliAccount = "cli_account" });

/// `x-ymir/providers/pool` of an action that names no slot.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct PoolParams {
    pub action: PoolAction,
}

/// A credential of the pool; `credential_hint` is the host's masked hint, never the secret.
#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct PoolSlot {
    pub id: String,
    pub provider: String,
    pub kind: PoolSlotKind,
    #[serde(default)]
    pub batch: String,
    #[serde(default)]
    pub priority: i32,
    #[serde(default)]
    pub active_leases: i64,
    #[serde(default)]
    pub auth_failed: bool,
    #[serde(default)]
    pub last_error: String,
    #[serde(default)]
    pub credential_hint: String,
}

#[derive(Clone, Debug, Default, PartialEq, Deserialize)]
pub struct PoolResult {
    #[serde(default)]
    pub slots: Vec<PoolSlot>,
    #[serde(default)]
    pub imported: u32,
    #[serde(default)]
    pub message: String,
}

/// No provider has a key or a login and no custom provider is set: the first run's state.
pub fn no_provider(result: &ProvidersResult) -> bool {
    result
        .providers
        .iter()
        .all(|p| p.key == crate::types::KeySource::None)
        && result.custom.is_empty()
        && !result.claude.logged_in
}

/// What a provider row says of its key: where it comes from, never the key.
pub fn key_text(provider: &crate::types::ProviderInfo) -> String {
    use crate::types::KeySource;
    match provider.key {
        KeySource::None => format!("No key ({})", provider.key_env),
        KeySource::Shell => format!("Key from the shell ({})", provider.key_env),
        KeySource::File => format!("Key in ymir's env file ({})", provider.key_env),
    }
}

/// The custom provider of the form: a trimmed name and URL, and the comma separated models.
pub fn custom_params(
    session: String,
    root: Option<String>,
    name: &str,
    url: &str,
    key: String,
    models: &str,
) -> Result<ProviderCustomParams, &'static str> {
    let name = name.trim();
    if name.is_empty() {
        return Err("A custom provider needs a name");
    }
    let url = url.trim();
    if !(url.starts_with("http://") || url.starts_with("https://")) {
        return Err("The base URL starts with http:// or https://");
    }
    let models = models
        .split(',')
        .map(str::trim)
        .filter(|m| !m.is_empty())
        .collect::<Vec<_>>()
        .join(",");
    Ok(ProviderCustomParams {
        session,
        name: name.to_owned(),
        url: url.to_owned(),
        key,
        models,
        remove: false,
        root,
    })
}

// ---- grammars --------------------------------------------------------------------------------

wire_enum!(
    /// `builtin`: in the server; `installed`: in the grammar store; `missing`: pinned, not
    /// installed; `unknown`: no grammar.
    GrammarStatus { Builtin = "builtin", Installed = "installed", Missing = "missing", Unknown = "unknown" }
);

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct GrammarLanguage {
    pub name: String,
    pub status: GrammarStatus,
    #[serde(default)]
    pub files: i64,
    #[serde(default)]
    pub version: Option<String>,
    #[serde(default)]
    pub bytes: Option<i64>,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct GrammarsStatusResult {
    #[serde(default)]
    pub languages: Vec<GrammarLanguage>,
    #[serde(default)]
    pub files: i64,
    #[serde(default)]
    pub truncated: bool,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct GrammarsInstallParams {
    pub session: String,
    pub ids: Vec<String>,
}

wire_enum!(GrammarProgressState { Running = "running", Installed = "installed", Failed = "failed" });

/// One grammar of an install (`x-ymir/grammar.progress`); `note` says why it failed.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct GrammarProgressData {
    pub id: String,
    pub state: GrammarProgressState,
    #[serde(default)]
    pub note: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct GrammarFailure {
    pub id: String,
    #[serde(default)]
    pub note: String,
}

/// The end of an install (`x-ymir/grammars.installed`).
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct GrammarsInstalledData {
    #[serde(default)]
    pub installed: Vec<String>,
    #[serde(default)]
    pub failed: Vec<GrammarFailure>,
}

/// The pinned grammars an install can fetch.
pub fn missing_grammars(status: &GrammarsStatusResult) -> Vec<String> {
    status
        .languages
        .iter()
        .filter(|l| l.status == GrammarStatus::Missing)
        .map(|l| l.name.clone())
        .collect()
}

// ---- settings schema and search --------------------------------------------------------------

wire_enum!(
    SettingType {
        String = "string",
        Integer = "integer",
        Number = "number",
        Boolean = "boolean",
        Array = "array",
        Object = "object",
    }
);

/// A key the server knows: its JSON type, the layers that may set it and its default.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct SettingSchema {
    pub key: String,
    #[serde(rename = "type")]
    pub kind: SettingType,
    #[serde(default)]
    pub scopes: Vec<SettingLayer>,
    #[serde(default)]
    pub default: Value,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct SettingsSchemaResult {
    #[serde(default)]
    pub settings: Vec<SettingSchema>,
}

/// The label of a setting key: `sandbox_level` is "Sandbox level".
pub fn label(key: &str) -> String {
    let words = key.replace(['_', '.'], " ");
    let mut chars = words.chars();
    match chars.next() {
        Some(first) => first.to_uppercase().chain(chars).collect(),
        None => String::new(),
    }
}

/// The settings whose label or key holds every word of `query`, ignoring case; all for an
/// empty query.
pub fn search<'a>(schema: &'a [SettingSchema], query: &str) -> Vec<&'a SettingSchema> {
    let words: Vec<String> = query.split_whitespace().map(str::to_lowercase).collect();
    schema
        .iter()
        .filter(|s| {
            let hay = format!("{} {}", label(&s.key).to_lowercase(), s.key.to_lowercase());
            words.iter().all(|w| hay.contains(w.as_str()))
        })
        .collect()
}

// ---- scope layers, sandbox and grants --------------------------------------------------------

/// A layer the user writes: global, project or session (`SandboxView.zig`, `TargetScope`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Scope {
    Global,
    Project,
    Session,
}

impl Scope {
    pub const ALL: [Scope; 3] = [Scope::Global, Scope::Project, Scope::Session];

    pub fn id(self) -> &'static str {
        self.write_scope().as_str()
    }

    pub fn label(self) -> &'static str {
        match self {
            Scope::Global => "Global",
            Scope::Project => "Project",
            Scope::Session => "Session",
        }
    }

    pub fn write_scope(self) -> WriteScope {
        match self {
            Scope::Global => WriteScope::Global,
            Scope::Project => WriteScope::Project,
            Scope::Session => WriteScope::Session,
        }
    }

    /// The default and the shared project file are not written here.
    pub fn of_layer(layer: SettingLayer) -> Option<Scope> {
        match layer {
            SettingLayer::Global => Some(Scope::Global),
            SettingLayer::Project => Some(Scope::Project),
            SettingLayer::Session => Some(Scope::Session),
            SettingLayer::Default | SettingLayer::ProjectShared => None,
        }
    }

    fn layer(self) -> SettingLayer {
        match self {
            Scope::Global => SettingLayer::Global,
            Scope::Project => SettingLayer::Project,
            Scope::Session => SettingLayer::Session,
        }
    }

    /// `secret_grants` and `policy_grants` hold for a project or a session only.
    pub fn allows_grants(self) -> bool {
        matches!(self, Scope::Project | Scope::Session)
    }
}

/// The value `setting` has in the layer `scope`: from its chain (a refused entry does not
/// count), or from `scope` when the host sent no chain.
pub fn layer_value(setting: &SettingValue, scope: Scope) -> Option<&Value> {
    if setting.chain.is_empty() {
        return (setting.scope == Some(scope.layer())).then_some(&setting.value);
    }
    setting
        .chain
        .iter()
        .find(|entry| entry.scope == scope.layer() && !entry.refused)
        .map(|entry| &entry.value)
        .filter(|value| !value.is_null())
}

/// The text a layer cell shows.
pub fn value_text(value: Option<&Value>) -> String {
    match value {
        None => "—".to_owned(),
        Some(Value::String(text)) => text.clone(),
        Some(other) => other.to_string(),
    }
}

/// The grants of a layer: the strings of its array.
pub fn grants(setting: Option<&SettingValue>, scope: Scope) -> Vec<String> {
    setting
        .and_then(|s| layer_value(s, scope))
        .and_then(Value::as_array)
        .map(|list| {
            list.iter()
                .filter_map(Value::as_str)
                .map(str::to_owned)
                .collect()
        })
        .unwrap_or_default()
}

/// The value a revoke of `grant` writes: the others, or null when none is left.
pub fn revoked(grants: &[String], grant: &str) -> Value {
    let left: Vec<Value> = grants
        .iter()
        .filter(|g| g.as_str() != grant)
        .map(|g| Value::String(g.clone()))
        .collect();
    if left.is_empty() {
        Value::Null
    } else {
        Value::Array(left)
    }
}

// ---- policy log ------------------------------------------------------------------------------

wire_enum!(PolicyDecision { Deny = "deny", Ask = "ask", SandboxDeny = "sandbox_deny" });

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct PolicyLogParams {
    pub session: String,
    pub limit: Option<i64>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct PolicyLogRow {
    #[serde(default)]
    pub id: i64,
    #[serde(default)]
    pub at: i64,
    #[serde(default)]
    pub run: String,
    pub call_id: String,
    #[serde(default)]
    pub tool: String,
    pub action: String,
    pub decision: PolicyDecision,
    #[serde(default)]
    pub rule: String,
    #[serde(default)]
    pub layer: String,
    #[serde(default)]
    pub answer: String,
    #[serde(default)]
    pub answered_by: String,
    #[serde(default)]
    pub answered_at: i64,
    #[serde(default)]
    pub note: String,
}

#[derive(Clone, Debug, Default, PartialEq, Deserialize)]
pub struct PolicyLogResult {
    #[serde(default)]
    pub events: Vec<PolicyLogRow>,
}

/// The line of a policy log row.
pub fn policy_row_text(row: &PolicyLogRow) -> String {
    let mut words = format!("{} · {} · {}", row.decision.as_str(), row.tool, row.action);
    if !row.rule.is_empty() {
        words.push_str(&format!(" · rule {}", row.rule));
    }
    if !row.layer.is_empty() {
        words.push_str(&format!(" ({})", row.layer));
    }
    if !row.answer.is_empty() {
        words.push_str(&format!(" → {}", row.answer));
    }
    words
}

// ---- prices and limits -----------------------------------------------------------------------

wire_enum!(PriceOverrideAction { List = "list", Set = "set", Delete = "delete" });

/// `x-ymir/usage.price_override`. Rates are US dollars per million tokens.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct PriceOverrideParams {
    pub session: String,
    pub action: PriceOverrideAction,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub provider: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(flatten)]
    pub rates: Rates,
}

/// The rates of a price, in the order of `RATES`.
#[derive(Clone, Debug, Default, PartialEq, Serialize)]
pub struct Rates {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub input: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub output: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cache_read: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cache_write: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cache_write_1h: Option<f64>,
}

/// The rate fields of the price form: the wire name and the label.
pub const RATES: [(&str, &str); 5] = [
    ("input", "Input $/M"),
    ("output", "Output $/M"),
    ("cache_read", "Cache read $/M"),
    ("cache_write", "Cache write $/M"),
    ("cache_write_1h", "Cache write 1h $/M"),
];

/// The rates of the form texts, in `RATES` order: an empty text sends no rate; a text that is
/// not a number of zero or more is refused. Input and output are needed.
pub fn parse_rates(texts: [&str; 5]) -> Result<Rates, String> {
    let mut values = [None; 5];
    for (at, text) in texts.iter().enumerate() {
        let text = text.trim();
        if text.is_empty() {
            continue;
        }
        match text.parse::<f64>() {
            Ok(v) if v.is_finite() && v >= 0.0 => values[at] = Some(v),
            _ => return Err(format!("{}: not a price", RATES[at].1)),
        }
    }
    if values[0].is_none() || values[1].is_none() {
        return Err("A price needs the input and output rates".to_owned());
    }
    let [input, output, cache_read, cache_write, cache_write_1h] = values;
    Ok(Rates {
        input,
        output,
        cache_read,
        cache_write,
        cache_write_1h,
    })
}

/// One manual price; `snapshot` holds the rates as JSON (`{"rates":{...}}`).
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct PriceOverrideRow {
    #[serde(default)]
    pub provider: String,
    #[serde(default)]
    pub model: String,
    #[serde(default)]
    pub currency: String,
    #[serde(default)]
    pub unit: String,
    #[serde(default)]
    pub fetched_at: i64,
    #[serde(default)]
    pub snapshot: Value,
}

#[derive(Clone, Debug, Default, PartialEq, Deserialize)]
pub struct PriceOverrideResult {
    #[serde(default)]
    pub action: Option<PriceOverrideAction>,
    #[serde(default)]
    pub overrides: Vec<PriceOverrideRow>,
    #[serde(default)]
    pub deleted: bool,
}

/// The line of a manual price: the model and its input and output rates.
pub fn price_text(row: &PriceOverrideRow) -> String {
    let rate = |name: &str| {
        row.snapshot
            .get("rates")
            .and_then(|r| r.get(name))
            .and_then(Value::as_f64)
            .map_or_else(|| "?".to_owned(), |v| format!("{v}"))
    };
    format!(
        "{}/{} · in {} · out {} $/M",
        row.provider,
        row.model,
        rate("input"),
        rate("output")
    )
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct PriceRefreshParams {
    pub session: String,
    pub force: bool,
}

#[derive(Clone, Debug, Default, PartialEq, Deserialize)]
pub struct PriceSourceRefresh {
    #[serde(default)]
    pub source_url: String,
    #[serde(default)]
    pub rows_written: u32,
    #[serde(default)]
    pub failure: Option<String>,
}

#[derive(Clone, Debug, Default, PartialEq, Deserialize)]
pub struct PriceRefreshResult {
    #[serde(default)]
    pub skipped: bool,
    #[serde(default)]
    pub any_ok: bool,
    #[serde(default)]
    pub primary: Option<PriceSourceRefresh>,
    #[serde(default)]
    pub secondary: Option<PriceSourceRefresh>,
}

/// What a price refresh tells.
pub fn refresh_text(result: &PriceRefreshResult) -> String {
    if result.skipped {
        return "Prices are fresh: the refresh was skipped".to_owned();
    }
    let rows: u32 = [&result.primary, &result.secondary]
        .into_iter()
        .flatten()
        .map(|s| s.rows_written)
        .sum();
    let failure = [&result.primary, &result.secondary]
        .into_iter()
        .flatten()
        .find_map(|s| s.failure.clone());
    match (result.any_ok, failure) {
        (true, _) => format!("Prices refreshed: {rows} rows"),
        (false, Some(why)) => format!("The price refresh failed: {why}"),
        (false, None) => "The price refresh failed".to_owned(),
    }
}

#[derive(Clone, Debug, Default, PartialEq, Deserialize)]
pub struct UsageLimitWindow {
    #[serde(default)]
    pub kind: String,
    #[serde(default)]
    pub label: String,
    #[serde(default)]
    pub used_fraction: Option<f64>,
    #[serde(default)]
    pub resets_at_ms: Option<i64>,
    #[serde(default)]
    pub period_ms: Option<i64>,
    #[serde(default)]
    pub amount: Option<f64>,
    #[serde(default)]
    pub unit: Option<String>,
}

/// The account limits of the session's provider (`x-ymir/usage`).
#[derive(Clone, Debug, Default, PartialEq, Deserialize)]
pub struct UsageLimit {
    #[serde(default)]
    pub provider: Option<String>,
    #[serde(default)]
    pub state: String,
    #[serde(default)]
    pub updated_at_ms: Option<i64>,
    #[serde(default)]
    pub windows: Vec<UsageLimitWindow>,
    #[serde(default)]
    pub error: Option<String>,
    #[serde(default)]
    pub failure: Option<String>,
    #[serde(default)]
    pub retry_in_ms: Option<u32>,
}

#[derive(Clone, Debug, Default, PartialEq, Deserialize)]
pub struct UsageLimitResult {
    #[serde(default)]
    pub value: UsageLimit,
}

/// Where the use of a window stands against an even pace over its period.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Pace {
    Under,
    Over,
}

/// The pace of `window` at `now_ms`: over when the used share is above the elapsed share.
pub fn pace(window: &UsageLimitWindow, now_ms: i64) -> Option<Pace> {
    let used = window.used_fraction?;
    let (resets, period) = (window.resets_at_ms?, window.period_ms?);
    if period <= 0 {
        return None;
    }
    #[allow(clippy::cast_precision_loss)]
    let elapsed = 1.0 - ((resets - now_ms).clamp(0, period) as f64 / period as f64);
    Some(if used > elapsed {
        Pace::Over
    } else {
        Pace::Under
    })
}

/// The line of a limit window: its use, its reset and its pace.
pub fn window_text(window: &UsageLimitWindow, now_ms: i64) -> String {
    let name = if window.label.is_empty() {
        &window.kind
    } else {
        &window.label
    };
    let mut words = name.clone();
    if let Some(used) = window.used_fraction {
        words.push_str(&format!(": {:.0}% used", used * 100.0));
    }
    if let Some(resets) = window.resets_at_ms {
        let minutes = (resets - now_ms).max(0) / 60_000;
        words.push_str(&format!(
            ", resets in {}h {:02}m",
            minutes / 60,
            minutes % 60
        ));
    }
    match pace(window, now_ms) {
        Some(Pace::Over) => words.push_str(" · ahead of pace"),
        Some(Pace::Under) => words.push_str(" · within pace"),
        None => {}
    }
    words
}

// ---- the client's admin state ----------------------------------------------------------------

/// A call of the admin pages in flight.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Call {
    Schema,
    Grammars,
    GrammarsInstall,
    PolicyLog,
    ProviderKey,
    Signin,
    /// `x-ymir/providers/custom`: an add, or a remove of a listed one.
    Custom {
        remove: bool,
    },
    Models {
        provider: String,
    },
    Pool,
    PriceOverride,
    PriceRefresh,
    Limits,
}

impl Call {
    /// A read the pages gate on the methods the host serves: a host that does not serve it
    /// gets a "not available" line, not an error.
    pub fn is_gated_read(&self) -> bool {
        matches!(self, Call::Limits | Call::Grammars | Call::PolicyLog)
    }

    /// A write a page form sends: its form waits for the outcome.
    pub fn is_write(&self) -> bool {
        matches!(
            self,
            Call::ProviderKey
                | Call::Signin
                | Call::Custom { .. }
                | Call::PriceOverride
                | Call::PriceRefresh
                | Call::GrammarsInstall
        )
    }

    pub fn method(&self) -> Method {
        match self {
            Call::Schema => Method::SettingsSchema,
            Call::Grammars => Method::GrammarsStatus,
            Call::GrammarsInstall => Method::GrammarsInstall,
            Call::PolicyLog => Method::SessionPolicyLog,
            Call::ProviderKey => Method::ProvidersKey,
            Call::Signin => Method::ProvidersSignin,
            Call::Custom { .. } => Method::ProvidersCustom,
            Call::Models { .. } => Method::ProvidersModels,
            Call::Pool => Method::ProvidersPool,
            Call::PriceOverride => Method::UsagePriceOverride,
            Call::PriceRefresh => Method::UsagePriceRefresh,
            Call::Limits => Method::Usage,
        }
    }
}

/// What the client does after an admin reply.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum After {
    Nothing,
    /// A price was set or deleted: list the prices again.
    ListPrices,
    /// An install started: read the grammar status again.
    ReadGrammars,
}

/// What the admin pages read from the host. `None`: not loaded yet.
#[derive(Clone, Debug, Default)]
pub struct Admin {
    pub schema: Option<Vec<SettingSchema>>,
    pub grammars: Option<GrammarsStatusResult>,
    /// The grammars of the install in progress, by id.
    pub progress: Vec<GrammarProgressData>,
    pub installed: Option<GrammarsInstalledData>,
    pub policy_log: Option<Vec<PolicyLogRow>>,
    pub prices: Option<Vec<PriceOverrideRow>>,
    pub refresh: Option<PriceRefreshResult>,
    pub limits: Option<UsageLimit>,
    /// The provider whose models were asked, and its list.
    pub models: Option<(String, ProviderModelsResult)>,
    pub pool: Option<PoolResult>,
    /// The sign-in page the host opened, to show its address.
    pub signin_url: Option<String>,
    /// The methods the host answered as not found or unsupported.
    pub unsupported: Vec<Method>,
    /// The outcomes of the page writes, oldest first, until the pages take them.
    pub outcomes: Vec<Outcome>,
    /// The `settings/write` calls the host acknowledged, oldest first, until the pages take
    /// them (`std::mem::take`).
    pub acked: Vec<Written>,
}

/// What the host did with a page write: a form closes on its ack and shows its refusal.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Outcome {
    Acked(Call),
    Refused(Call, String),
}

/// A `settings/write` the host acknowledged.
#[derive(Clone, Debug, PartialEq)]
pub struct Written {
    pub scope: WriteScope,
    pub key: SettingKey,
    pub value: Value,
}

/// The note of a session sandbox turned on (`security_flow.zig`).
pub const SANDBOX_CMD_ON: &str = "OS sandbox on for this session";
/// The note of a session sandbox turned off (`security_flow.zig`).
pub const SANDBOX_CMD_OFF: &str =
    "OS sandbox off for this session: bash runs without the OS boundary";

/// The keys of the sandbox view, whose every acknowledged write is told.
pub fn is_security(key: SettingKey) -> bool {
    matches!(
        key,
        SettingKey::PolicyEnabled
            | SettingKey::Sandbox
            | SettingKey::SandboxLevel
            | SettingKey::SandboxNet
            | SettingKey::SecretGrants
            | SettingKey::PolicyGrants
    )
}

/// What an acknowledged write tells (`link.zig`, `write_sandbox`): a grants write is a
/// revoke; a session sandbox gets the sandbox command wording.
pub fn write_notice(written: &Written) -> String {
    let key = written.key.as_str();
    let place = match written.scope {
        WriteScope::Global => "globally",
        WriteScope::Project => "for the project",
        WriteScope::Session => "for this session",
    };
    match (written.key, written.scope, &written.value) {
        (SettingKey::SecretGrants | SettingKey::PolicyGrants, _, _) => format!("{key}: revoked"),
        (SettingKey::Sandbox, WriteScope::Session, Value::String(mode)) => if mode == "on" {
            SANDBOX_CMD_ON
        } else {
            SANDBOX_CMD_OFF
        }
        .to_owned(),
        (_, _, Value::Null) => format!("{key}: reset {place}"),
        (_, _, value) => format!("{key}: {} {place}", value_text(Some(value))),
    }
}

impl Admin {
    /// The host serves `method`, as far as its replies tell.
    pub fn serves(&self, method: Method) -> bool {
        !self.unsupported.contains(&method)
    }

    /// Takes an error reply of `call`: a method the host does not know or does not serve
    /// (kind `unsupported`, as `x-ymir/usage` with no usage reader) is kept. True when the
    /// error only tells that: the page shows "not available", not an error.
    pub fn failed(&mut self, call: &Call, error: &crate::jsonrpc::RpcError) -> bool {
        use crate::types::ErrorKind;
        let unserved = error.code == crate::jsonrpc::CODE_METHOD_NOT_FOUND
            || error.data.as_ref().is_some_and(|d| {
                matches!(d.kind, ErrorKind::MethodNotFound | ErrorKind::Unsupported)
            });
        let method = call.method();
        if unserved && self.serves(method) {
            self.unsupported.push(method);
        }
        if call.is_write() {
            self.outcomes
                .push(Outcome::Refused(call.clone(), error.message.clone()));
        }
        unserved && call.is_gated_read()
    }

    /// Takes the reply of `call`; a key, sign-in or custom provider reply gives the providers.
    pub fn reply(
        &mut self,
        call: Call,
        value: Value,
        providers: &mut Option<ProvidersResult>,
    ) -> Result<After, serde_json::Error> {
        if call.is_write() {
            self.outcomes.push(Outcome::Acked(call.clone()));
        }
        match call {
            Call::Schema => {
                let result: SettingsSchemaResult = serde_json::from_value(value)?;
                self.schema = Some(result.settings);
            }
            Call::Grammars => self.grammars = Some(serde_json::from_value(value)?),
            Call::GrammarsInstall => return Ok(After::ReadGrammars),
            Call::PolicyLog => {
                let result: PolicyLogResult = serde_json::from_value(value)?;
                self.policy_log = Some(result.events);
            }
            Call::ProviderKey | Call::Custom { .. } => {
                *providers = Some(serde_json::from_value(value)?)
            }
            Call::Signin => {
                let result: ProviderSigninResult = serde_json::from_value(value)?;
                self.signin_url = result.url;
                *providers = Some(result.list);
            }
            Call::Models { provider } => {
                self.models = Some((provider, serde_json::from_value(value)?));
            }
            Call::Pool => self.pool = Some(serde_json::from_value(value)?),
            Call::PriceOverride => {
                let result: PriceOverrideResult = serde_json::from_value(value)?;
                match result.action {
                    Some(PriceOverrideAction::Set | PriceOverrideAction::Delete) => {
                        return Ok(After::ListPrices);
                    }
                    Some(PriceOverrideAction::List) | None => {
                        self.prices = Some(result.overrides);
                    }
                }
            }
            Call::PriceRefresh => self.refresh = Some(serde_json::from_value(value)?),
            Call::Limits => {
                let result: UsageLimitResult = serde_json::from_value(value)?;
                self.limits = Some(result.value);
            }
        }
        Ok(After::Nothing)
    }

    /// Takes a grammar event: a progress row replaces the row of its id; the end of an install
    /// marks its grammars installed and clears the progress.
    pub fn event(&mut self, kind: EventType, data: &Value) -> Result<bool, serde_json::Error> {
        match kind {
            EventType::GrammarProgress => {
                let row: GrammarProgressData = serde_json::from_value(data.clone())?;
                match self.progress.iter_mut().find(|p| p.id == row.id) {
                    Some(kept) => *kept = row,
                    None => self.progress.push(row),
                }
                Ok(true)
            }
            EventType::GrammarsInstalled => {
                let done: GrammarsInstalledData = serde_json::from_value(data.clone())?;
                if let Some(status) = self.grammars.as_mut() {
                    for language in &mut status.languages {
                        if done.installed.contains(&language.name) {
                            language.status = GrammarStatus::Installed;
                        }
                    }
                }
                self.progress.clear();
                self.installed = Some(done);
                Ok(true)
            }
            _ => Ok(false),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::types::{KeySource, ProviderInfo, SettingLayerValue};
    use serde_json::json;

    fn written(scope: WriteScope, key: SettingKey, value: Value) -> String {
        write_notice(&Written { scope, key, value })
    }

    #[test]
    fn write_notices_tell_the_layer_the_revoke_and_the_session_sandbox() {
        assert_eq!(
            written(WriteScope::Session, SettingKey::Sandbox, json!("off")),
            SANDBOX_CMD_OFF
        );
        assert_eq!(
            written(WriteScope::Project, SettingKey::Sandbox, json!("off")),
            "sandbox: off for the project"
        );
        assert_eq!(
            written(WriteScope::Global, SettingKey::PolicyEnabled, Value::Null),
            "policy_enabled: reset globally"
        );
        assert_eq!(
            written(WriteScope::Session, SettingKey::PolicyGrants, json!([])),
            "policy_grants: revoked"
        );
        assert!(is_security(SettingKey::SecretGrants));
    }

    #[test]
    fn an_unsupported_error_marks_the_method_unserved() {
        let mut admin = Admin::default();
        let error: crate::jsonrpc::RpcError = serde_json::from_value(json!({
            "code": -32000, "message": "no reader", "data": {"kind": "unsupported"}
        }))
        .unwrap();
        assert!(admin.failed(&Call::Limits, &error));
        assert!(!admin.serves(Method::Usage));
        assert!(
            !admin.failed(&Call::PriceOverride, &error),
            "a write keeps its error"
        );
        assert_eq!(
            admin.outcomes,
            vec![Outcome::Refused(Call::PriceOverride, "no reader".into())]
        );
    }

    fn schema(key: &str) -> SettingSchema {
        SettingSchema {
            key: key.into(),
            kind: SettingType::String,
            scopes: vec![SettingLayer::Global],
            default: Value::Null,
        }
    }

    #[test]
    fn the_search_matches_labels_and_keys_by_every_word() {
        let all = [
            schema("sandbox_level"),
            schema("theme"),
            schema("policy_enabled"),
        ];
        assert_eq!(label("sandbox_level"), "Sandbox level");
        assert_eq!(search(&all, "").len(), 3);
        let found: Vec<&str> = search(&all, "SAND lev")
            .iter()
            .map(|s| s.key.as_str())
            .collect();
        assert_eq!(found, ["sandbox_level"]);
        assert!(search(&all, "nothing").is_empty());
    }

    #[test]
    fn a_secret_never_shows_in_debug() {
        let params = ProviderKeyParams {
            session: "s1".into(),
            provider: "openai".into(),
            key: Some("sk-secret".into()),
            root: None,
        };
        let shown = format!("{params:?}");
        assert!(!shown.contains("sk-secret"), "{shown}");
        assert_eq!(
            serde_json::to_value(&params).unwrap()["key"],
            json!("sk-secret")
        );
        let custom = custom_params(
            "s1".into(),
            None,
            " Local ",
            "http://x/v1",
            "k-1".into(),
            "a, b,",
        )
        .unwrap();
        assert!(!format!("{custom:?}").contains("k-1"));
        assert_eq!(custom.name, "Local");
        assert_eq!(custom.models, "a,b");
        assert!(custom_params("s1".into(), None, "", "http://x", String::new(), "").is_err());
        assert!(custom_params("s1".into(), None, "x", "ftp://x", String::new(), "").is_err());
    }

    #[test]
    fn the_first_run_has_no_key_no_login_and_no_custom_provider() {
        let mut result = ProvidersResult {
            providers: vec![ProviderInfo {
                id: "openai".into(),
                name: "OpenAI".into(),
                key_env: "OPENAI_API_KEY".into(),
                key: KeySource::None,
                sign_in: false,
            }],
            ..ProvidersResult::default()
        };
        assert!(no_provider(&result));
        assert_eq!(key_text(&result.providers[0]), "No key (OPENAI_API_KEY)");
        result.providers[0].key = KeySource::File;
        assert!(!no_provider(&result));
    }

    #[test]
    fn a_layer_reads_its_chain_entry_and_skips_a_refused_one() {
        let setting = SettingValue {
            scope: Some(SettingLayer::Session),
            key: "sandbox".into(),
            value: json!("on"),
            chain: vec![
                SettingLayerValue {
                    scope: SettingLayer::Global,
                    value: json!("off"),
                    refused: false,
                },
                SettingLayerValue {
                    scope: SettingLayer::Session,
                    value: json!("on"),
                    refused: true,
                },
            ],
        };
        assert_eq!(layer_value(&setting, Scope::Global), Some(&json!("off")));
        assert_eq!(layer_value(&setting, Scope::Session), None);
        let bare = SettingValue {
            chain: Vec::new(),
            ..setting
        };
        assert_eq!(layer_value(&bare, Scope::Session), Some(&json!("on")));
        assert_eq!(layer_value(&bare, Scope::Project), None);
        assert_eq!(Scope::of_layer(SettingLayer::ProjectShared), None);
        assert!(!Scope::Global.allows_grants());
    }

    #[test]
    fn a_revoke_writes_the_other_grants_or_null() {
        let setting = SettingValue {
            scope: Some(SettingLayer::Project),
            key: "secret_grants".into(),
            value: json!(["GH_TOKEN", "NPM_TOKEN"]),
            chain: Vec::new(),
        };
        let list = grants(Some(&setting), Scope::Project);
        assert_eq!(list, ["GH_TOKEN", "NPM_TOKEN"]);
        assert_eq!(revoked(&list, "GH_TOKEN"), json!(["NPM_TOKEN"]));
        assert_eq!(revoked(&list[1..], "NPM_TOKEN"), Value::Null);
    }

    #[test]
    fn the_rates_need_input_and_output_and_numbers() {
        let rates = parse_rates(["3", "15", "", "0.3", ""]).unwrap();
        let params = PriceOverrideParams {
            session: "s1".into(),
            action: PriceOverrideAction::Set,
            provider: Some("anthropic".into()),
            model: Some("claude".into()),
            rates,
        };
        assert_eq!(
            serde_json::to_value(&params).unwrap(),
            json!({"session": "s1", "action": "set", "provider": "anthropic", "model": "claude",
                   "input": 3.0, "output": 15.0, "cache_write": 0.3})
        );
        assert!(parse_rates(["", "15", "", "", ""]).is_err());
        assert!(parse_rates(["x", "15", "", "", ""]).is_err());
        assert!(parse_rates(["-1", "15", "", "", ""]).is_err());
    }

    #[test]
    fn the_pace_compares_use_with_elapsed_time() {
        let window = UsageLimitWindow {
            label: "5h".into(),
            used_fraction: Some(0.8),
            resets_at_ms: Some(10_000_000),
            period_ms: Some(18_000_000),
            ..UsageLimitWindow::default()
        };
        // 8e6 of 1.8e7 ms elapsed: 44% of the period, 80% used.
        assert_eq!(pace(&window, 2_000_000), Some(Pace::Over));
        assert_eq!(pace(&window, 9_900_000), Some(Pace::Under));
        assert!(window_text(&window, 2_000_000).starts_with("5h: 80% used, resets in 2h 13m"));
    }

    #[test]
    fn grammar_events_track_an_install() {
        let mut admin = Admin {
            grammars: Some(GrammarsStatusResult {
                languages: vec![GrammarLanguage {
                    name: "rust".into(),
                    status: GrammarStatus::Missing,
                    files: 3,
                    version: None,
                    bytes: None,
                }],
                ..GrammarsStatusResult::default()
            }),
            ..Admin::default()
        };
        let running = json!({"id": "rust", "state": "running"});
        assert!(admin.event(EventType::GrammarProgress, &running).unwrap());
        assert_eq!(admin.progress.len(), 1);
        let done = json!({"installed": ["rust"]});
        assert!(admin.event(EventType::GrammarsInstalled, &done).unwrap());
        assert!(admin.progress.is_empty());
        assert_eq!(
            admin.grammars.as_ref().unwrap().languages[0].status,
            GrammarStatus::Installed
        );
        assert!(!admin.event(EventType::QueueUpdated, &json!([])).unwrap());
    }

    #[test]
    fn a_price_set_lists_the_prices_again() {
        let mut admin = Admin::default();
        let mut providers = None;
        let set = json!({"action": "set"});
        assert_eq!(
            admin
                .reply(Call::PriceOverride, set, &mut providers)
                .unwrap(),
            After::ListPrices
        );
        let list = json!({"action": "list", "overrides": [{"provider": "a", "model": "m",
            "snapshot": {"rates": {"input": 1.0, "output": 2.0}}}]});
        admin
            .reply(Call::PriceOverride, list, &mut providers)
            .unwrap();
        let prices = admin.prices.as_ref().unwrap();
        assert_eq!(price_text(&prices[0]), "a/m · in 1 · out 2 $/M");
        let signin = json!({"url": "https://example.test/signin", "list": {"providers": []}});
        admin.reply(Call::Signin, signin, &mut providers).unwrap();
        assert!(providers.is_some());
        assert_eq!(Call::Limits.method().as_str(), "x-ymir/usage");
    }
}
