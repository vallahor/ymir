//! The calls of the admin pages: providers, grammars, the settings schema, the policy log,
//! prices and limits. Each reply lands in `Admin` (`crate::admin`).

use serde_json::Value;

use super::{Client, Pending};
use crate::admin::{
    Admin, After, Call, GrammarsInstallParams, POLICY_LOG_MAX, PolicyLogParams, PoolAction,
    PoolParams, PriceOverrideAction, PriceOverrideParams, PriceRefreshParams, ProviderCustomParams,
    ProviderKeyParams, ProviderModelsParams, ProviderSigninParams, Rates, SigninAction,
};
use crate::transport::Transport;
use crate::types::{EventType, HostParams, SessionParams};

impl<T: Transport> Client<T> {
    pub fn admin(&self) -> &Admin {
        &self.admin
    }

    /// The admin state, for a scene or a test that fills it without a host.
    pub fn admin_mut(&mut self) -> &mut Admin {
        &mut self.admin
    }

    fn session_params(&self) -> SessionParams {
        SessionParams {
            session: self.selected().unwrap_or_default().to_owned(),
        }
    }

    fn admin_call(&mut self, call: Call, params: &impl serde::Serialize) {
        self.load(call.method(), params, Pending::Admin(call));
    }

    /// `settings/schema`: the keys the server knows, for the settings search.
    pub fn load_schema(&mut self) {
        let params = self.session_params();
        self.admin_call(Call::Schema, &params);
    }

    pub fn load_grammars(&mut self) {
        let params = self.session_params();
        self.admin_call(Call::Grammars, &params);
    }

    /// `x-ymir/grammars/install` of `ids`; the progress comes as events.
    pub fn install_grammars(&mut self, ids: Vec<String>) {
        let params = GrammarsInstallParams {
            session: self.selected().unwrap_or_default().to_owned(),
            ids,
        };
        self.admin_call(Call::GrammarsInstall, &params);
    }

    /// `session/policy_log` of the selected session.
    pub fn load_policy_log(&mut self) {
        let Some(session) = self.selected().map(str::to_owned) else {
            return;
        };
        let params = PolicyLogParams {
            session,
            limit: Some(POLICY_LOG_MAX),
        };
        self.admin_call(Call::PolicyLog, &params);
    }

    /// `x-ymir/providers/key`: sets `provider`'s key in ymir's env file, or removes it.
    pub fn set_provider_key(&mut self, provider: &str, key: Option<String>) {
        let HostParams { session, root } = self.host_params();
        let params = ProviderKeyParams {
            session,
            provider: provider.to_owned(),
            key,
            root,
        };
        self.admin_call(Call::ProviderKey, &params);
    }

    pub fn provider_signin(&mut self, provider: &str, action: SigninAction) {
        let params = ProviderSigninParams {
            session: self.selected().unwrap_or_default().to_owned(),
            provider: provider.to_owned(),
            action,
        };
        self.admin_call(Call::Signin, &params);
    }

    /// `x-ymir/providers/custom` of a form `crate::admin::custom_params` checked.
    pub fn set_custom_provider(&mut self, params: &ProviderCustomParams) {
        self.admin_call(Call::Custom { remove: false }, params);
    }

    pub fn remove_custom_provider(&mut self, name: &str) {
        let HostParams { session, root } = self.host_params();
        let params = ProviderCustomParams {
            session,
            name: name.to_owned(),
            url: String::new(),
            key: String::new(),
            models: String::new(),
            remove: true,
            root,
        };
        self.admin_call(Call::Custom { remove: true }, &params);
    }

    /// The parameters a custom provider form sends.
    pub fn custom_target(&self) -> HostParams {
        self.host_params()
    }

    pub fn load_provider_models(&mut self, provider: &str) {
        let HostParams { session, root } = self.host_params();
        let params = ProviderModelsParams {
            session,
            provider: provider.to_owned(),
            root,
        };
        self.admin_call(
            Call::Models {
                provider: provider.to_owned(),
            },
            &params,
        );
    }

    pub fn load_pool(&mut self) {
        self.admin_call(
            Call::Pool,
            &PoolParams {
                action: PoolAction::List,
            },
        );
    }

    pub fn list_prices(&mut self) {
        self.price_override(PriceOverrideAction::List, None, Rates::default());
    }

    /// `x-ymir/usage.price_override` of `provider`/`model`; a set or delete lists again.
    pub fn price_override(
        &mut self,
        action: PriceOverrideAction,
        target: Option<(&str, &str)>,
        rates: Rates,
    ) {
        let params = PriceOverrideParams {
            session: self.selected().unwrap_or_default().to_owned(),
            action,
            provider: target.map(|(p, _)| p.to_owned()),
            model: target.map(|(_, m)| m.to_owned()),
            rates,
        };
        self.admin_call(Call::PriceOverride, &params);
    }

    pub fn refresh_prices(&mut self, force: bool) {
        let params = PriceRefreshParams {
            session: self.selected().unwrap_or_default().to_owned(),
            force,
        };
        self.admin_call(Call::PriceRefresh, &params);
    }

    /// `x-ymir/usage`: the account limits of the session's provider.
    pub fn load_limits(&mut self) {
        let params = self.session_params();
        self.admin_call(Call::Limits, &params);
    }

    pub(super) fn admin_reply(&mut self, call: Call, value: Value) -> bool {
        let name = call.method().as_str();
        match self.admin.reply(call, value, &mut self.panels.providers) {
            Ok(After::Nothing) => {}
            Ok(After::ListPrices) => self.list_prices(),
            Ok(After::ReadGrammars) => self.load_grammars(),
            Err(error) => self.error = Some(format!("{name}: {error}")),
        }
        true
    }

    pub(super) fn admin_event(&mut self, kind: EventType, data: &Value) -> bool {
        match self.admin.event(kind, data) {
            Ok(changed) => changed,
            Err(error) => {
                self.error = Some(format!("{}: {error}", kind.as_str()));
                true
            }
        }
    }
}
