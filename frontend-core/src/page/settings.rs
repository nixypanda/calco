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
    busy: bool,
    saved: bool,
    error: Option<String>,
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
            SlotsEvent::Toggle(slot) if !self.busy && ctx.store.prefs.get(&()).is_some() => {
                let now = self.enabled(ctx);
                self.enabled = Some(
                    MealSlot::ALL
                        .into_iter()
                        .filter(|s| now.contains(s) != (*s == slot))
                        .collect(),
                );
                (self.saved, self.error) = (false, None);
            }
            SlotsEvent::Submit if !self.busy => {
                let Some(enabled_meal_slots) = MealSlotSet::new(self.enabled(ctx)) else {
                    self.error = Some(ctx.t("DiarySettingsSelectAtLeastOne"));
                    return Cmd::done();
                };
                (self.busy, self.saved, self.error) = (true, false, None);
                return ctx
                    .api
                    .save_diary_prefs(&DiaryPrefs { enabled_meal_slots }, SlotsEvent::Saved);
            }
            SlotsEvent::Toggle(_) | SlotsEvent::Submit => {}
            SlotsEvent::Saved(reply) => {
                self.busy = false;
                match reply {
                    Ok(prefs) => {
                        ctx.store.prefs.put(&(), prefs);
                        (self.enabled, self.saved) = (None, true);
                        ctx.notice = Some(ctx.t("DiarySettingsSaved"));
                        ctx.close();
                    }
                    Err(error) => self.error = Some(ctx.failed(error)),
                }
            }
        }
        Cmd::done()
    }

    pub fn view(&self, ctx: &Ctx) -> SlotsView {
        let enabled = self.enabled(ctx);
        SlotsView {
            status: ctx.status(&ctx.store.prefs.load(&())),
            slots: MealSlot::ALL
                .map(|slot| SlotView {
                    slot,
                    label: slot.label(ctx.lang),
                    enabled: enabled.contains(&slot),
                })
                .into(),
            can_save: self.is_dirty() && !self.busy && !enabled.is_empty(),
            busy: self.busy,
            saved: self.saved,
            error: self.error.clone().or_else(|| {
                (self.is_dirty() && enabled.is_empty())
                    .then(|| ctx.t("DiarySettingsSelectAtLeastOne"))
            }),
        }
    }
}

#[derive(Debug, Default)]
pub struct Keys {
    confirming: Option<ApiKeyId>,
    revoking: bool,
    error: Option<String>,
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
            KeysEvent::Revoke(id) if !self.revoking => {
                (self.confirming, self.error) = (Some(ApiKeyId::from(id)), None)
            }
            KeysEvent::CancelRevoke if !self.revoking => self.confirming = None,
            KeysEvent::ConfirmRevoke if !self.revoking => {
                if let Some(id) = self.confirming.clone() {
                    self.revoking = true;
                    let key = id.to_string();
                    return ctx
                        .api
                        .revoke_api_key(id, move |r| KeysEvent::Revoked(key, r));
                }
            }
            KeysEvent::Revoke(_) | KeysEvent::CancelRevoke | KeysEvent::ConfirmRevoke => {}
            KeysEvent::Revoked(id, reply) => {
                self.revoking = false;
                match reply {
                    Err(error) if error.status() != Some(404) => {
                        self.error = Some(ctx.failed(error))
                    }
                    _ => {
                        self.confirming = None;
                        let id = ApiKeyId::from(id);
                        ctx.store
                            .api_keys
                            .patch(&(), |keys| keys.retain(|k| k.id != id));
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
        let target = keys
            .iter()
            .find(|k| self.confirming.as_ref() == Some(&k.id));
        KeysView {
            status,
            keys: keys.iter().map(|k| key_view(ctx, k)).collect(),
            limit_reached: keys.iter().filter(|k| !is_expired(ctx, k)).count() >= MAX_ACTIVE_KEYS,
            confirming: target.map(|k| k.id.to_string()),
            confirm_text: target
                .map(|k| ctx.tf("ApiKeysRevokeDescription", &[&k.name, &k.token_hint])),
            revoking: self.revoking,
            error: self.error.clone(),
        }
    }
}

#[derive(Debug)]
pub struct NewKey {
    name: String,
    scope: KeyScope,
    expires_in_days: Option<u32>,
    busy: bool,
    error: Option<String>,
    uncertain: bool,
    created: Option<CreatedApiKey>,
    copy: CopyState,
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
            busy: false,
            error: None,
            uncertain: false,
            created: None,
            copy: CopyState::Idle,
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
            NewKeyEvent::Created(reply) => {
                self.busy = false;
                match reply {
                    Ok(created) => {
                        ctx.store.api_keys.invalidate(|_| true);
                        self.created = Some(created);
                    }
                    Err(error) => {
                        self.uncertain = error.may_have_saved();
                        ctx.store.api_keys.invalidate(|_| self.uncertain);
                        self.error = Some(ctx.failed(error));
                    }
                }
            }
            NewKeyEvent::Copied(ok) => {
                self.copy = if ok {
                    CopyState::Copied
                } else {
                    CopyState::Failed
                }
            }
            NewKeyEvent::Copy => {
                if let Some(created) = self
                    .created
                    .as_ref()
                    .filter(|_| self.copy != CopyState::Copying)
                {
                    self.copy = CopyState::Copying;
                    return ask(ShellOp::CopyText(created.token.clone()), |r| {
                        NewKeyEvent::Copied(r == ShellReply::Done)
                    });
                }
            }
            NewKeyEvent::Done => ctx.replace(Route::ApiKeys),
            _ if self.busy || self.created.is_some() => {}
            NewKeyEvent::Name(v) => (self.name, self.error) = (v, None),
            NewKeyEvent::Scope(v) => (self.scope, self.error) = (v, None),
            NewKeyEvent::ExpiresInDays(v) => (self.expires_in_days, self.error) = (v, None),
            NewKeyEvent::Submit => {
                self.name = self.name.trim().to_owned();
                match check_name(&self.name) {
                    Err(key) => self.error = Some(ctx.t(key)),
                    Ok(()) => {
                        (self.busy, self.uncertain, self.error) = (true, false, None);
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
            busy: self.busy,
            uncertain: self.uncertain,
            error: self.error.clone(),
            token: self.created.as_ref().map(|c| c.token.clone()),
            copy: self.copy,
        }
    }
}
