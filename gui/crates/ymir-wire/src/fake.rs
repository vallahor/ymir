//! An in-memory host for tests and scenes: it answers requests from a fixed list of sessions and
//! sends the events a test queues. No socket, no thread, no clock.
//!
//! It keeps one queue per session: `turn/start` in `queue` mode adds an entry, `queue/cancel` and
//! `queue/clear` take entries out, and each change sends `queue.updated` (without a seq, so the
//! timeline's order stays the test's).

use std::collections::{HashMap, HashSet, VecDeque};

use serde_json::{Value, json};

use crate::jsonrpc::{
    CODE_METHOD_NOT_FOUND, CODE_PARSE_ERROR, ErrorData, PROTOCOL_VERSION, Request, RpcError,
    decode_request, encode_error, encode_notification, encode_result,
};
use crate::transport::{ConnectionState, Inbound, Transport, TransportError};
use crate::types::{
    CommandsListResult, ErrorKind, Event, EventType, FilesFindParams, Item, Method, ModelInfo,
    QueueCancelParams, QueueEntry, Request as WireRequest, SearchBackend, ServerMethod, Session,
    SessionParams, Snapshot, SubscribeParams, SubscribeResult, TurnMode, TurnStartParams,
};
use crate::types::{
    KeySource, PluginAction, PluginInfo, PluginSetParams, ProvidersResult, SettingValue,
    SettingsWriteParams, UsageSummaryResult,
};

#[derive(Debug, Default)]
pub struct FakeHost {
    sessions: Vec<Session>,
    /// The items of each session's snapshot.
    items: HashMap<String, Vec<Item>>,
    /// The inputs each session keeps for later.
    queues: HashMap<String, Vec<QueueEntry>>,
    commands: CommandsListResult,
    models: Vec<ModelInfo>,
    /// The project's paths `x-ymir/files/find` searches.
    files: Vec<String>,
    /// The texts `fs/read` gives, by path.
    texts: HashMap<String, String>,
    /// The patch `vcs/diff` gives.
    diff: String,
    /// The settings in force `settings/read` gives; `settings/write` changes them.
    settings: Vec<SettingValue>,
    providers: ProvidersResult,
    /// The plugins `x-ymir/plugin/inspect` gives; `x-ymir/plugin/set` changes them.
    plugins: Vec<PluginInfo>,
    usage: UsageSummaryResult,
    /// The seq of the last queue change.
    seq: i64,
    /// The sessions whose turn runs, as the events pushed so far tell.
    running: HashSet<String>,
    /// The open requests of each session's snapshot, until a `request/respond` answers them.
    requests: HashMap<String, Vec<WireRequest>>,
    /// What the client gets next: the `Connected` state first, then lines.
    outbox: VecDeque<Inbound>,
    /// Every line the client sent, in order, without its LF.
    received: Vec<String>,
    connected: bool,
    closed: bool,
    /// The methods the host answers with an error, its message and kind.
    refusals: HashMap<Method, (String, ErrorKind)>,
    /// The replies of the methods with no state of their own here (`set_reply`).
    replies: HashMap<Method, Value>,
    /// The manual prices `x-ymir/usage.price_override` lists, sets and deletes.
    prices: Vec<Value>,
}

impl FakeHost {
    pub fn new(sessions: Vec<Session>) -> FakeHost {
        FakeHost {
            sessions,
            ..FakeHost::default()
        }
    }

    /// The items the snapshot of `session` gives.
    pub fn set_items(&mut self, session: &str, items: Vec<Item>) {
        self.items.insert(session.to_owned(), items);
    }

    /// The queue `queue/list` of `session` gives.
    pub fn set_queue(&mut self, session: &str, entries: Vec<QueueEntry>) {
        self.queues.insert(session.to_owned(), entries);
    }

    pub fn queue(&self, session: &str) -> &[QueueEntry] {
        self.queues.get(session).map_or(&[], Vec::as_slice)
    }

    /// What `commands/list` gives.
    pub fn set_commands(&mut self, commands: CommandsListResult) {
        self.commands = commands;
    }

    /// What `model/list` gives.
    pub fn set_models(&mut self, models: Vec<ModelInfo>) {
        self.models = models;
    }

    /// The paths `x-ymir/files/find` searches, best first.
    pub fn set_files(&mut self, files: Vec<String>) {
        self.files = files;
    }
    /// The text `fs/read` gives for `path`.
    pub fn set_text(&mut self, path: &str, text: &str) {
        self.texts.insert(path.to_owned(), text.to_owned());
    }

    /// The patch `vcs/diff` gives.
    pub fn set_diff(&mut self, diff: &str) {
        self.diff = diff.to_owned();
    }

    /// The settings `settings/read` gives.
    pub fn set_settings(&mut self, settings: Vec<SettingValue>) {
        self.settings = settings;
    }

    /// The settings in force, as the writes so far left them.
    pub fn settings(&self) -> &[SettingValue] {
        &self.settings
    }

    pub fn set_providers(&mut self, providers: ProvidersResult) {
        self.providers = providers;
    }

    pub fn set_plugins(&mut self, plugins: Vec<PluginInfo>) {
        self.plugins = plugins;
    }

    pub fn set_usage(&mut self, usage: UsageSummaryResult) {
        self.usage = usage;
    }

    /// What `method` gives, for a method this host keeps no state for.
    pub fn set_reply(&mut self, method: Method, result: Value) {
        self.replies.insert(method, result);
    }

    /// Opens `request` in the snapshot of its session, without sending it.
    pub fn open_request(&mut self, request: &WireRequest) {
        let open = self.requests.entry(request.session.clone()).or_default();
        open.retain(|kept| kept.request != request.request);
        open.push(request.clone());
    }

    /// Answers every later request of `method` with an `invalid_request` error of `message`.
    pub fn refuse(&mut self, method: Method, message: &str) {
        self.refuse_as(method, message, ErrorKind::InvalidRequest);
    }

    /// Answers every later request of `method` with an error of `kind` and `message`.
    pub fn refuse_as(&mut self, method: Method, message: &str, kind: ErrorKind) {
        self.refusals.insert(method, (message.to_owned(), kind));
    }

    /// The lines received so far, without their LF.
    pub fn received(&self) -> &[String] {
        &self.received
    }

    /// The requests of `method` received so far, decoded.
    pub fn requests(&self, method: Method) -> Vec<Request> {
        self.received
            .iter()
            .filter_map(|line| decode_request(line).ok())
            .filter(|request| request.method == method)
            .collect()
    }

    /// Queues an `event` notification for the client.
    pub fn push_event(&mut self, event: &Event) -> Result<(), TransportError> {
        match event.kind {
            EventType::TurnStarted => {
                self.running.insert(event.session.clone());
            }
            EventType::TurnCompleted => {
                self.running.remove(&event.session);
            }
            _ => {}
        }
        let params =
            serde_json::to_value(event).map_err(|error| TransportError::Encode(error.into()))?;
        let line = encode_notification(ServerMethod::Event, &params)?;
        self.queue_line(line);
        Ok(())
    }

    /// Opens `request` (`open_request`) and queues it as a `request/approval` (an approval kind)
    /// or a `request/dialog` for the client, with the id `h_<request>`.
    pub fn push_request(&mut self, request: &WireRequest) {
        self.open_request(request);
        let method = if request.kind.is_approval() {
            ServerMethod::RequestApproval
        } else {
            ServerMethod::RequestDialog
        };
        let line = json!({
            "jsonrpc": "2.0",
            "id": format!("h_{}", request.request),
            "method": method.as_str(),
            "params": request,
        });
        self.outbox.push_back(Inbound::Line(line.to_string()));
    }

    /// Ends the connection: after the queued lines the client reads `Disconnected`, then a send
    /// is `Closed`.
    pub fn close(&mut self) {
        self.closed = true;
        self.outbox
            .push_back(Inbound::State(ConnectionState::Disconnected {
                reason: "the fake host closed".into(),
            }));
    }

    fn queue_line(&mut self, mut line: String) {
        line.pop();
        self.outbox.push_back(Inbound::Line(line));
    }

    fn reply(&mut self, line: &str) -> Result<Option<String>, TransportError> {
        let request = match decode_request(line) {
            Ok(request) => request,
            Err(error) => {
                let message = serde_json::from_str::<Value>(line).ok();
                if message
                    .as_ref()
                    .is_some_and(|m| m.get("id").is_none() && m.get("method").is_some())
                {
                    // A notification (`initialized`): no reply.
                    return Ok(None);
                }
                let id = message
                    .and_then(|v| v.get("id").cloned())
                    .unwrap_or(Value::Null);
                let error = rpc_error(CODE_PARSE_ERROR, error.to_string(), ErrorKind::Parse);
                return Ok(Some(encode_error(&id, &error)?));
            }
        };
        let id = json!(request.id);
        if let Some((message, kind)) = self.refusals.get(&request.method) {
            let error = rpc_error(-32600, message.clone(), *kind);
            return Ok(Some(encode_error(&id, &error)?));
        }
        let line = match request.method {
            Method::Initialize => {
                encode_result(&id, &json!({ "protocol_version": PROTOCOL_VERSION }))?
            }
            Method::ProjectSessions => encode_result(&id, &json!({ "sessions": self.sessions }))?,
            Method::SessionSubscribe => match self.subscribe(&request.params) {
                Some(result) => encode_result(&id, &json!(result))?,
                None => encode_error(
                    &id,
                    &rpc_error(-32602, "no such session".into(), ErrorKind::NotFound),
                )?,
            },
            Method::TurnStart => {
                let result = self.start(&request)?;
                encode_result(&id, &result)?
            }
            Method::QueueList => {
                let queue = self
                    .session_of(&request)
                    .map_or(&[][..], |s| self.queue(&s));
                encode_result(&id, &json!({ "queue": queue }))?
            }
            Method::QueueCancel => {
                let params: Option<QueueCancelParams> =
                    serde_json::from_value(request.params.clone()).ok();
                if let Some(params) = params {
                    let entries = self.queues.entry(params.session.clone()).or_default();
                    entries.retain(|entry| entry.id != params.id);
                    self.queue_changed(&params.session)?;
                }
                encode_result(&id, &json!({ "seq": self.seq }))?
            }
            Method::QueueClear => {
                let session = self.session_of(&request).unwrap_or_default();
                let withdrawn = self.queues.remove(&session).unwrap_or_default();
                self.queue_changed(&session)?;
                encode_result(&id, &json!({ "withdrawn": withdrawn, "seq": self.seq }))?
            }
            Method::CommandsList => encode_result(&id, &json!(self.commands))?,
            Method::ModelList => encode_result(&id, &json!({ "models": self.models }))?,
            Method::FilesFind => {
                let params: Option<FilesFindParams> =
                    serde_json::from_value(request.params.clone()).ok();
                let query = params
                    .as_ref()
                    .and_then(|p| p.query.clone())
                    .unwrap_or_default();
                let limit = params.and_then(|p| p.limit).unwrap_or(50);
                let paths: Vec<&String> = self
                    .files
                    .iter()
                    .filter(|path| crate::mention::fuzzy_match(path, &query))
                    .take(usize::try_from(limit).unwrap_or(0))
                    .collect();
                let backend = SearchBackend::Builtin;
                encode_result(&id, &json!({ "paths": paths, "backend": backend }))?
            }
            Method::SettingsWrite => {
                if let Ok(params) =
                    serde_json::from_value::<SettingsWriteParams>(request.params.clone())
                {
                    let key = params.key.as_str();
                    match self.settings.iter_mut().find(|s| s.key == key) {
                        Some(setting) => setting.value = params.value,
                        None => self.settings.push(SettingValue {
                            scope: None,
                            key: key.to_owned(),
                            value: params.value,
                            chain: Vec::new(),
                        }),
                    }
                }
                encode_result(&id, &json!({}))?
            }
            Method::TurnInterrupt | Method::SessionUnsubscribe => encode_result(&id, &json!({}))?,
            Method::FsRead => {
                let path = request
                    .params
                    .get("path")
                    .and_then(Value::as_str)
                    .unwrap_or_default();
                match self.texts.get(path) {
                    Some(text) => encode_result(&id, &json!({ "text": text, "size": text.len() }))?,
                    None => encode_error(
                        &id,
                        &rpc_error(-32602, "no such file".into(), ErrorKind::NotFound),
                    )?,
                }
            }
            Method::VcsDiff => encode_result(&id, &json!({ "diff": self.diff }))?,
            Method::SettingsRead => encode_result(&id, &json!({ "settings": self.settings }))?,
            Method::ProvidersList => encode_result(&id, &json!(self.providers))?,
            Method::PluginInspect => {
                encode_result(&id, &json!({ "value": { "plugins": self.plugins } }))?
            }
            Method::PluginSet => {
                if let Ok(params) =
                    serde_json::from_value::<PluginSetParams>(request.params.clone())
                    && let Some(plugin) = self.plugins.iter_mut().find(|p| p.id == params.plugin)
                {
                    match params.action {
                        PluginAction::Enable => plugin.enabled = true,
                        PluginAction::Disable => plugin.enabled = false,
                        PluginAction::Trust => plugin.trusted = true,
                        PluginAction::Install => {}
                    }
                    plugin.active = plugin.trusted && plugin.enabled;
                }
                encode_result(&id, &json!({ "value": { "plugins": self.plugins } }))?
            }
            Method::UsageSummary => encode_result(&id, &json!(self.usage))?,
            Method::ProvidersKey => {
                let provider = request.params.get("provider").and_then(Value::as_str);
                let has_key = request.params.get("key").is_some_and(Value::is_string);
                if let Some(info) = self
                    .providers
                    .providers
                    .iter_mut()
                    .find(|p| Some(p.id.as_str()) == provider)
                {
                    info.key = if has_key {
                        KeySource::File
                    } else {
                        KeySource::None
                    };
                }
                encode_result(&id, &json!(self.providers))?
            }
            Method::UsagePriceOverride => {
                let params = &request.params;
                let action = params
                    .get("action")
                    .and_then(Value::as_str)
                    .unwrap_or("list");
                let same = |row: &Value| {
                    row.get("provider") == params.get("provider")
                        && row.get("model") == params.get("model")
                };
                match action {
                    "set" => {
                        self.prices.retain(|row| !same(row));
                        let rates: serde_json::Map<String, Value> = params
                            .as_object()
                            .into_iter()
                            .flatten()
                            .filter(|(k, _)| {
                                k.starts_with("input")
                                    || k.starts_with("output")
                                    || k.starts_with("cache")
                            })
                            .map(|(k, v)| (k.clone(), v.clone()))
                            .collect();
                        self.prices.push(json!({ "provider": params.get("provider"), "model": params.get("model"),
                            "currency": "USD", "unit": "per_million_tokens", "snapshot": { "rates": rates } }));
                    }
                    "delete" => self.prices.retain(|row| !same(row)),
                    _ => {}
                }
                encode_result(
                    &id,
                    &json!({ "action": action, "overrides": self.prices, "deleted": action == "delete" }),
                )?
            }
            other if self.replies.contains_key(&other) => {
                encode_result(&id, &self.replies[&other])?
            }
            Method::RequestRespond => {
                let answered = request.params.get("request").and_then(Value::as_str);
                for open in self.requests.values_mut() {
                    open.retain(|kept| Some(kept.request.as_str()) != answered);
                }
                encode_result(&id, &json!({ "seq": 0 }))?
            }
            other => {
                let message = format!("the fake host does not serve {}", other.as_str());
                encode_error(
                    &id,
                    &rpc_error(CODE_METHOD_NOT_FOUND, message, ErrorKind::MethodNotFound),
                )?
            }
        };
        Ok(Some(line))
    }

    fn subscribe(&self, params: &Value) -> Option<SubscribeResult> {
        let params: SubscribeParams = serde_json::from_value(params.clone()).ok()?;
        let session = self.sessions.iter().find(|s| s.id == params.session)?;
        Some(SubscribeResult {
            last_seq: session.last_seq,
            snapshot: Some(Snapshot {
                snapshot_seq: session.last_seq,
                session: session.clone(),
                turn: None,
                items: self.items.get(&session.id).cloned().unwrap_or_default(),
                requests: self.requests.get(&session.id).cloned().unwrap_or_default(),
            }),
        })
    }

    fn session_of(&self, request: &Request) -> Option<String> {
        serde_json::from_value::<SessionParams>(request.params.clone())
            .ok()
            .map(|params| params.session)
    }

    /// `turn/start`: a `queue` input is kept while a turn runs; any other one goes into the
    /// session.
    fn start(&mut self, request: &Request) -> Result<Value, TransportError> {
        let item = format!("u{}", request.id);
        let params: Option<TurnStartParams> = serde_json::from_value(request.params.clone()).ok();
        let Some(params) =
            params.filter(|p| p.mode == Some(TurnMode::Queue) && self.running.contains(&p.session))
        else {
            return Ok(json!({ "item": item, "queued": false, "seq": self.seq }));
        };
        let entry = QueueEntry {
            id: format!("q{}", request.id),
            author: None,
            text: params.input.text,
            mode: TurnMode::Queue,
            at: String::new(),
            image_count: params
                .input
                .images
                .map_or(0, |images| u8::try_from(images.len()).unwrap_or(u8::MAX)),
        };
        let id = entry.id.clone();
        self.queues
            .entry(params.session.clone())
            .or_default()
            .push(entry);
        self.queue_changed(&params.session)?;
        Ok(json!({ "item": id, "queued": true, "seq": self.seq }))
    }

    /// Sends `queue.updated` of `session` after a change.
    fn queue_changed(&mut self, session: &str) -> Result<(), TransportError> {
        self.seq += 1;
        let data = json!(self.queue(session));
        let event = crate::fixtures::event(None, session, EventType::QueueUpdated, data);
        self.push_event(&event)
    }
}

fn rpc_error(code: i64, message: String, kind: ErrorKind) -> RpcError {
    RpcError {
        code,
        message,
        data: Some(ErrorData {
            kind,
            capability: String::new(),
        }),
    }
}

impl Transport for FakeHost {
    fn send_line(&mut self, line: &str) -> Result<(), TransportError> {
        if self.closed {
            return Err(TransportError::Closed);
        }
        let line = line.strip_suffix('\n').unwrap_or(line);
        self.received.push(line.to_owned());
        if let Some(reply) = self.reply(line)? {
            self.queue_line(reply);
        }
        Ok(())
    }

    fn poll(&mut self) -> Option<Inbound> {
        if !self.connected && !self.closed {
            self.connected = true;
            return Some(Inbound::State(ConnectionState::Connected { generation: 1 }));
        }
        self.outbox.pop_front()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::fixtures;
    use crate::jsonrpc::{Incoming, decode_line, encode_request};
    use crate::types::{EventType, SessionStatus};

    fn session(id: &str, title: &str) -> Session {
        fixtures::session(id, title, SessionStatus::Idle)
    }

    fn next(host: &mut FakeHost) -> Incoming {
        match host.poll() {
            Some(Inbound::Line(line)) => decode_line(&line).unwrap(),
            other => panic!("a line, not {other:?}"),
        }
    }

    #[test]
    fn the_fake_host_connects_then_lists_its_sessions() {
        let mut host = FakeHost::new(vec![session("s1", "One"), session("s2", "Two")]);
        assert_eq!(
            host.poll(),
            Some(Inbound::State(ConnectionState::Connected { generation: 1 }))
        );
        assert_eq!(host.poll(), None);
        host.send_line(&encode_request(1, Method::Initialize, &json!({})).unwrap())
            .unwrap();
        host.send_line(crate::jsonrpc::INITIALIZED_LINE).unwrap();
        host.send_line(
            &encode_request(2, Method::ProjectSessions, &json!({ "root": "/p" })).unwrap(),
        )
        .unwrap();
        assert_eq!(
            next(&mut host),
            Incoming::Reply {
                id: 1,
                result: Ok(json!({ "protocol_version": 1 }))
            }
        );
        let Incoming::Reply {
            id: 2,
            result: Ok(result),
        } = next(&mut host)
        else {
            panic!("the sessions reply")
        };
        let sessions: Vec<Session> = serde_json::from_value(result["sessions"].clone()).unwrap();
        assert_eq!(sessions, vec![session("s1", "One"), session("s2", "Two")]);
        assert_eq!(host.received().len(), 3);
        assert_eq!(host.requests(Method::ProjectSessions).len(), 1);
    }

    #[test]
    fn a_queue_turn_start_is_kept_only_while_a_turn_runs() {
        let mut host = FakeHost::new(vec![session("s1", "One")]);
        host.poll();
        let params = json!({ "session": "s1", "input": { "text": "x" }, "mode": "queue" });
        host.send_line(&encode_request(1, Method::TurnStart, &params).unwrap())
            .unwrap();
        let Incoming::Reply {
            result: Ok(idle), ..
        } = next(&mut host)
        else {
            panic!("the turn/start reply")
        };
        assert_eq!(idle["queued"], json!(false));
        assert!(host.queue("s1").is_empty());
        let turn = json!({ "id": "t1", "status": "running" });
        host.push_event(&fixtures::event(
            Some(1),
            "s1",
            EventType::TurnStarted,
            turn,
        ))
        .unwrap();
        next(&mut host);
        host.send_line(&encode_request(2, Method::TurnStart, &params).unwrap())
            .unwrap();
        next(&mut host);
        let Incoming::Reply {
            result: Ok(busy), ..
        } = next(&mut host)
        else {
            panic!("the turn/start reply")
        };
        assert_eq!(busy["queued"], json!(true));
        assert_eq!(host.queue("s1").len(), 1);
    }

    #[test]
    fn the_fake_host_refuses_a_method_it_does_not_serve() {
        let mut host = FakeHost::new(Vec::new());
        host.send_line(&encode_request(7, Method::SessionCreate, &json!({})).unwrap())
            .unwrap();
        host.poll();
        let Incoming::Reply {
            id: 7,
            result: Err(error),
        } = next(&mut host)
        else {
            panic!("an error reply")
        };
        assert_eq!(error.code, CODE_METHOD_NOT_FOUND);
        assert_eq!(
            error.data.map(|data| data.kind),
            Some(ErrorKind::MethodNotFound)
        );
    }

    #[test]
    fn the_fake_host_sends_queued_events_then_closes() {
        let mut host = FakeHost::new(Vec::new());
        host.poll();
        let event = fixtures::event(Some(1), "s1", EventType::SessionUpdated, json!({}));
        host.push_event(&event).unwrap();
        host.close();
        assert_eq!(next(&mut host), Incoming::Event(event));
        assert!(matches!(
            host.poll(),
            Some(Inbound::State(ConnectionState::Disconnected { .. }))
        ));
        assert_eq!(host.poll(), None);
        assert!(matches!(
            host.send_line("{}\n"),
            Err(TransportError::Closed)
        ));
    }
}
