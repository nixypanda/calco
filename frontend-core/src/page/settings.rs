//! Diary meal slots and API keys.
use crate::{
    api::{Cmd, Reply},
    cache::Load,
    ctx::{Ctx, ShellOp, ShellReply, Status, ask},
    date::{LocalDate, display_timestamp},
    model::*,
    route::Route,
};
use facet::Facet;
use serde::{Deserialize, Serialize};

const MAX_NAME: usize = 64;
const MAX_ACTIVE_KEYS: usize = 10;

#[derive(Debug, Default)]
pub struct Slots {
    /// `None` until the user changes something.
    enabled: Option<Vec<MealSlot>>,
    save: SaveStatus,
}

#[derive(Debug, Default)]
enum SaveStatus {
    #[default]
    Idle,
    Saving,
    Saved,
    Failed(String),
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug)]
#[repr(C)]
pub enum SlotsEvent {
    Toggle(MealSlot),
    Submit,
    #[serde(skip)]
    #[facet(skip)]
    Saved(#[facet(opaque)] Reply<DiaryPrefs>),
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct SlotsView {
    pub status: Status,
    pub slots: Vec<SlotView>,
    pub can_save: bool,
    pub busy: bool,
    pub saved: bool,
    pub error: Option<String>,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct SlotView {
    pub slot: MealSlot,
    pub label: String,
    pub enabled: bool,
}

impl Slots {
    pub fn sync(&mut self, ctx: &mut Ctx) {
        ctx.need_prefs(());
    }

    pub fn is_dirty(&self) -> bool {
        self.enabled.is_some()
    }

    fn enabled(&self, ctx: &Ctx) -> Vec<MealSlot> {
        self.enabled
            .clone()
            .or_else(|| {
                ctx.store
                    .prefs
                    .get(&())
                    .map(|p| p.enabled_meal_slots.as_slice().to_vec())
            })
            .unwrap_or_default()
    }

    pub fn update(&mut self, event: SlotsEvent, ctx: &mut Ctx) -> Cmd<SlotsEvent> {
        match event {
            SlotsEvent::Toggle(slot)
                if !matches!(self.save, SaveStatus::Saving)
                    && ctx.store.prefs.get(&()).is_some() =>
            {
                let now = self.enabled(ctx);
                self.enabled = Some(
                    MealSlot::ALL
                        .into_iter()
                        .filter(|s| now.contains(s) != (*s == slot))
                        .collect(),
                );
                self.save = SaveStatus::Idle;
            }
            SlotsEvent::Submit if !matches!(self.save, SaveStatus::Saving) => {
                let Some(enabled_meal_slots) = MealSlotSet::new(self.enabled(ctx)) else {
                    self.save = SaveStatus::Failed(ctx.t("DiarySettingsSelectAtLeastOne"));
                    return Cmd::done();
                };
                self.save = SaveStatus::Saving;
                return ctx
                    .api
                    .save_diary_prefs(&DiaryPrefs { enabled_meal_slots }, SlotsEvent::Saved);
            }
            SlotsEvent::Toggle(_) | SlotsEvent::Submit => {}
            SlotsEvent::Saved(reply) => match reply {
                Ok(prefs) => {
                    ctx.store.prefs.put(&(), prefs);
                    self.enabled = None;
                    self.save = SaveStatus::Saved;
                    ctx.notice = Some(ctx.t("DiarySettingsSaved"));
                    ctx.close();
                }
                Err(error) => self.save = SaveStatus::Failed(ctx.failed(error)),
            },
        }
        Cmd::done()
    }

    pub fn view(&self, ctx: &Ctx) -> SlotsView {
        let enabled = self.enabled(ctx);
        let busy = matches!(self.save, SaveStatus::Saving);
        SlotsView {
            status: ctx.status(&ctx.store.prefs.load(&())),
            slots: MealSlot::ALL
                .map(|slot| SlotView {
                    slot,
                    label: slot.label(ctx.lang),
                    enabled: enabled.contains(&slot),
                })
                .into(),
            can_save: self.is_dirty() && !busy && !enabled.is_empty(),
            busy,
            saved: matches!(self.save, SaveStatus::Saved),
            error: match &self.save {
                SaveStatus::Failed(message) => Some(message.clone()),
                SaveStatus::Idle | SaveStatus::Saving | SaveStatus::Saved => None,
            }
            .or_else(|| {
                (self.is_dirty() && enabled.is_empty())
                    .then(|| ctx.t("DiarySettingsSelectAtLeastOne"))
            }),
        }
    }
}

#[derive(Debug, Default)]
pub struct Keys {
    action: KeysAction,
}

#[derive(Debug, Default)]
enum KeysAction {
    #[default]
    Idle,
    Confirming(ApiKeyId),
    Revoking {
        target: ApiKeyId,
        error: Option<String>,
    },
    Failed {
        target: Option<ApiKeyId>,
        message: String,
    },
}

impl KeysAction {
    fn is_revoking(&self) -> bool {
        matches!(self, Self::Revoking { .. })
    }

    fn target(&self) -> Option<&ApiKeyId> {
        match self {
            Self::Confirming(target) => Some(target),
            Self::Revoking { target, .. } => Some(target),
            Self::Failed {
                target: Some(target),
                ..
            } => Some(target),
            Self::Idle | Self::Failed { target: None, .. } => None,
        }
    }

    fn error(&self) -> Option<&str> {
        match self {
            Self::Failed { message, .. } => Some(message),
            Self::Revoking { error, .. } => error.as_deref(),
            Self::Idle | Self::Confirming(_) => None,
        }
    }
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug)]
#[repr(C)]
pub enum KeysEvent {
    Create,
    Revoke(String),
    CancelRevoke,
    ConfirmRevoke,
    #[serde(skip)]
    #[facet(skip)]
    Revoked(String, #[facet(opaque)] Reply<()>),
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct KeysView {
    pub status: Status,
    pub keys: Vec<KeyView>,
    /// The server allows no more keys until one expires or is revoked.
    pub limit_reached: bool,
    pub confirming: Option<String>,
    pub confirm_text: Option<String>,
    pub revoking: bool,
    pub error: Option<String>,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct KeyView {
    pub id: String,
    pub name: String,
    pub scope: String,
    pub hint: String,
    pub created: String,
    pub last_used: String,
    pub expires: String,
    pub expired: bool,
}

fn scope_label(ctx: &Ctx, scope: KeyScope) -> String {
    ctx.t(match scope {
        KeyScope::Read => "ApiKeysScopeRead",
        KeyScope::ReadWrite => "ApiKeysScopeReadWrite",
        KeyScope::Unknown => "ApiKeysScopeUnknown",
    })
}

fn is_expired(ctx: &Ctx, key: &ApiKey) -> bool {
    let day = |at: &String| at.get(..10).and_then(|d| d.parse::<LocalDate>().ok());
    key.expires_at
        .as_ref()
        .and_then(day)
        .is_some_and(|d| d < ctx.today)
}

fn key_view(ctx: &Ctx, key: &ApiKey) -> KeyView {
    let on = |template, raw: &str| ctx.tf(template, &[&display_timestamp(ctx.lang, raw)]);
    KeyView {
        id: key.id.to_string(),
        name: key.name.clone(),
        scope: scope_label(ctx, key.scope),
        hint: ctx.tf("ApiKeysHint", &[&key.token_hint]),
        created: on("ApiKeysCreatedOn", &key.created_at),
        last_used: key
            .last_used_at
            .as_deref()
            .map_or_else(|| ctx.t("ApiKeysNeverUsed"), |at| on("ApiKeysLastUsed", at)),
        expires: key.expires_at.as_deref().map_or_else(
            || ctx.t("ApiKeysNeverExpires"),
            |at| on("ApiKeysExpires", at),
        ),
        expired: is_expired(ctx, key),
    }
}

impl Keys {
    pub fn sync(&mut self, ctx: &mut Ctx) {
        ctx.need_api_keys(());
    }

    pub fn update(&mut self, event: KeysEvent, ctx: &mut Ctx) -> Cmd<KeysEvent> {
        match event {
            KeysEvent::Create => ctx.go(Route::ApiKeyCreate),
            KeysEvent::Revoke(id) if !self.action.is_revoking() => {
                self.action = KeysAction::Confirming(ApiKeyId::from(id));
            }
            KeysEvent::CancelRevoke if !self.action.is_revoking() => {
                self.action = match std::mem::replace(&mut self.action, KeysAction::Idle) {
                    KeysAction::Confirming(_) => KeysAction::Idle,
                    KeysAction::Failed { message, .. } => KeysAction::Failed {
                        target: None,
                        message,
                    },
                    other => other,
                };
            }
            KeysEvent::ConfirmRevoke if !self.action.is_revoking() => {
                let target = self.action.target().cloned();
                if let Some(target) = target {
                    let error = self.action.error().map(str::to_owned);
                    self.action = KeysAction::Revoking {
                        target: target.clone(),
                        error,
                    };
                    let key = target.to_string();
                    return ctx
                        .api
                        .revoke_api_key(target, move |r| KeysEvent::Revoked(key, r));
                }
            }
            KeysEvent::Revoke(_) | KeysEvent::CancelRevoke | KeysEvent::ConfirmRevoke => {}
            KeysEvent::Revoked(id, reply) => {
                let target = match &self.action {
                    KeysAction::Revoking { target, .. } => Some(target.clone()),
                    _ => None,
                };
                match reply {
                    Err(error) if error.status() != Some(404) => {
                        self.action = KeysAction::Failed {
                            target: target.or_else(|| Some(ApiKeyId::from(id))),
                            message: ctx.failed(error),
                        };
                    }
                    _ => {
                        let stale_error =
                            match std::mem::replace(&mut self.action, KeysAction::Idle) {
                                KeysAction::Revoking { error, .. } => error,
                                _ => None,
                            };
                        let id = ApiKeyId::from(id);
                        ctx.store
                            .api_keys
                            .patch(&(), |keys| keys.retain(|k| k.id != id));
                        if let Some(message) = stale_error {
                            self.action = KeysAction::Failed {
                                target: None,
                                message,
                            };
                        }
                    }
                }
            }
        }
        Cmd::done()
    }

    pub fn view(&self, ctx: &Ctx) -> KeysView {
        let load = ctx.store.api_keys.load(&());
        let status = ctx.status(&load);
        let keys: &[ApiKey] = if let Load::Ready(keys) = load {
            keys
        } else {
            &[]
        };
        let target = keys.iter().find(|k| self.action.target() == Some(&k.id));
        KeysView {
            status,
            keys: keys.iter().map(|k| key_view(ctx, k)).collect(),
            limit_reached: keys.iter().filter(|k| !is_expired(ctx, k)).count() >= MAX_ACTIVE_KEYS,
            confirming: target.map(|k| k.id.to_string()),
            confirm_text: target
                .map(|k| ctx.tf("ApiKeysRevokeDescription", &[&k.name, &k.token_hint])),
            revoking: self.action.is_revoking(),
            error: self.action.error().map(str::to_owned),
        }
    }
}

#[derive(Debug)]
pub struct NewKey {
    name: String,
    scope: KeyScope,
    expires_in_days: Option<u32>,
    phase: Phase,
}

#[derive(Debug)]
enum Phase {
    Editing { uncertain: bool },
    Submitting,
    Failed { message: String, uncertain: bool },
    Created { key: CreatedApiKey, copy: CopyState },
}

#[derive(Facet, Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
#[repr(C)]
pub enum CopyState {
    Idle,
    Copying,
    Copied,
    Failed,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug)]
#[repr(C)]
pub enum NewKeyEvent {
    Name(String),
    Scope(KeyScope),
    ExpiresInDays(Option<u32>),
    Submit,
    Copy,
    Done,
    #[serde(skip)]
    #[facet(skip)]
    Created(#[facet(opaque)] Reply<CreatedApiKey>),
    #[serde(skip)]
    #[facet(skip)]
    Copied(bool),
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct NewKeyView {
    pub name: String,
    pub scope: KeyScope,
    pub scope_description: String,
    pub expires_in_days: Option<u32>,
    pub expiries: Vec<ExpiryView>,
    pub busy: bool,
    pub error: Option<String>,
    /// The key may exist although no answer came, so the list is worth a look first.
    pub uncertain: bool,
    pub token: Option<String>,
    pub copy: CopyState,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct ExpiryView {
    pub days: Option<u32>,
    pub label: String,
}

impl Default for NewKey {
    fn default() -> Self {
        Self {
            name: String::new(),
            scope: KeyScope::Read,
            expires_in_days: Some(90),
            phase: Phase::Editing { uncertain: false },
        }
    }
}

/// Mirrors the backend: no control, bidirectional or invisible characters, and something visible.
fn check_name(name: &str) -> Result<(), &'static str> {
    let forbidden = |c: char| {
        c.is_control()
            || matches!(
                c,
                '\u{ad}'
                    | '\u{61c}'
                    | '\u{180e}'
                    | '\u{200b}'
                    | '\u{200e}'
                    | '\u{200f}'
                    | '\u{2028}'
                    | '\u{2029}'
                    | '\u{feff}'
            )
            || matches!(c, '\u{202a}'..='\u{202e}' | '\u{2060}'..='\u{206f}' | '\u{fff9}'..='\u{fffb}')
    };
    let joiner = |c: char| matches!(c, '\u{200c}' | '\u{200d}');
    match name {
        "" => Err("ApiKeysNameRequired"),
        _ if name.chars().count() > MAX_NAME => Err("ApiKeysNameTooLong"),
        _ if name.chars().any(forbidden) || name.chars().all(joiner) => Err("ApiKeysNameInvalid"),
        _ => Ok(()),
    }
}

impl NewKey {
    pub fn update(&mut self, event: NewKeyEvent, ctx: &mut Ctx) -> Cmd<NewKeyEvent> {
        match event {
            NewKeyEvent::Created(reply) => match reply {
                Ok(created) => {
                    ctx.store.api_keys.invalidate(|_| true);
                    self.phase = Phase::Created {
                        key: created,
                        copy: CopyState::Idle,
                    };
                }
                Err(error) => {
                    let uncertain = error.may_have_saved();
                    ctx.store.api_keys.invalidate(|_| uncertain);
                    self.phase = Phase::Failed {
                        message: ctx.failed(error),
                        uncertain,
                    };
                }
            },
            NewKeyEvent::Copied(ok) => {
                if let Phase::Created { copy, .. } = &mut self.phase {
                    *copy = if ok {
                        CopyState::Copied
                    } else {
                        CopyState::Failed
                    };
                }
            }
            NewKeyEvent::Copy => {
                if let Phase::Created { key, copy } = &mut self.phase
                    && *copy != CopyState::Copying
                {
                    *copy = CopyState::Copying;
                    let token = key.token.clone();
                    return ask(ShellOp::CopyText(token), |r| {
                        NewKeyEvent::Copied(r == ShellReply::Done)
                    });
                }
            }
            NewKeyEvent::Done => ctx.replace(Route::ApiKeys),
            _ if matches!(self.phase, Phase::Submitting | Phase::Created { .. }) => {}
            NewKeyEvent::Name(v) => {
                self.name = v;
                self.edit();
            }
            NewKeyEvent::Scope(v) => {
                self.scope = v;
                self.edit();
            }
            NewKeyEvent::ExpiresInDays(v) => {
                self.expires_in_days = v;
                self.edit();
            }
            NewKeyEvent::Submit => {
                self.name = self.name.trim().to_owned();
                match check_name(&self.name) {
                    Err(key) => {
                        let uncertain = self.uncertain();
                        self.phase = Phase::Failed {
                            message: ctx.t(key),
                            uncertain,
                        };
                    }
                    Ok(()) => {
                        self.phase = Phase::Submitting;
                        let body = NewApiKey {
                            name: self.name.clone(),
                            scope: self.scope,
                            expires_in_days: self.expires_in_days,
                        };
                        return ctx.api.create_api_key(&body, NewKeyEvent::Created);
                    }
                }
            }
        }
        Cmd::done()
    }

    fn edit(&mut self) {
        if !matches!(self.phase, Phase::Created { .. } | Phase::Submitting) {
            let uncertain = self.uncertain();
            self.phase = Phase::Editing { uncertain };
        }
    }

    fn uncertain(&self) -> bool {
        match &self.phase {
            Phase::Editing { uncertain } | Phase::Failed { uncertain, .. } => *uncertain,
            Phase::Submitting | Phase::Created { .. } => false,
        }
    }

    pub fn view(&self, ctx: &Ctx) -> NewKeyView {
        let expiries = [
            (Some(30), "ApiKeysExpiry30Days"),
            (Some(90), "ApiKeysExpiry90Days"),
            (Some(365), "ApiKeysExpiry365Days"),
            (None, "ApiKeysExpiryNever"),
        ];
        NewKeyView {
            name: self.name.clone(),
            scope: self.scope,
            scope_description: ctx.t(if self.scope == KeyScope::Read {
                "ApiKeysScopeReadDescription"
            } else {
                "ApiKeysScopeReadWriteDescription"
            }),
            expires_in_days: self.expires_in_days,
            expiries: expiries
                .map(|(days, key)| ExpiryView {
                    days,
                    label: ctx.t(key),
                })
                .into(),
            busy: matches!(self.phase, Phase::Submitting),
            uncertain: self.uncertain(),
            error: match &self.phase {
                Phase::Failed { message, .. } => Some(message.clone()),
                Phase::Editing { .. } | Phase::Submitting | Phase::Created { .. } => None,
            },
            token: match &self.phase {
                Phase::Created { key, .. } => Some(key.token.clone()),
                Phase::Editing { .. } | Phase::Submitting | Phase::Failed { .. } => None,
            },
            copy: match &self.phase {
                Phase::Created { copy, .. } => *copy,
                Phase::Editing { .. } | Phase::Submitting | Phase::Failed { .. } => CopyState::Idle,
            },
        }
    }
}
