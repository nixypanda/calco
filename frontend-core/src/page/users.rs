//! Signing in, first-time setup and user administration.
use crate::{
    api::{Api, Cmd, Reply},
    cache::Load,
    ctx::{Ctx, Status},
    date::display_timestamp,
    model::*,
    route::Route,
    text::non_blank,
};
use facet::Facet;
use serde::{Deserialize, Serialize};

const MIN_ADMIN_PASSWORD: usize = 8;

#[derive(Debug)]
pub struct SignIn {
    mode: SignInMode,
    username: String,
    password: String,
    submit: SubmitStatus,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum SignInMode {
    Setup,
    Login,
    Expired,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
enum SubmitStatus {
    #[default]
    Idle,
    Submitting,
    Failed(String),
}

impl SubmitStatus {
    fn is_submitting(&self) -> bool {
        matches!(self, Self::Submitting)
    }

    fn error(&self) -> Option<&str> {
        match self {
            Self::Failed(message) => Some(message),
            Self::Idle | Self::Submitting => None,
        }
    }
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug)]
#[repr(C)]
pub enum SignInEvent {
    /// Native apps choose their server here, just before `Submit`.
    Server(String),
    Username(String),
    Password(String),
    Submit,
    #[serde(skip)]
    #[facet(skip)]
    Finished(#[facet(opaque)] Reply<LoginSession>),
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct SignInView {
    pub title: String,
    pub description: Option<String>,
    pub username: String,
    pub password: String,
    pub submit: String,
    pub busy: bool,
    pub error: Option<String>,
    /// The last session ended by itself.
    pub expired: bool,
}

impl SignIn {
    pub fn expired() -> Self {
        Self {
            mode: SignInMode::Expired,
            username: String::new(),
            password: String::new(),
            submit: SubmitStatus::Idle,
        }
    }

    pub fn new(setup: bool) -> Self {
        Self {
            mode: if setup {
                SignInMode::Setup
            } else {
                SignInMode::Login
            },
            username: String::new(),
            password: String::new(),
            submit: SubmitStatus::Idle,
        }
    }

    pub fn update(&mut self, event: SignInEvent, ctx: &mut Ctx) -> Cmd<SignInEvent> {
        match event {
            SignInEvent::Finished(Ok(login)) => {
                self.submit = SubmitStatus::Idle;
                ctx.signed_in = Some(login);
            }
            // A wrong password is a 401 too, but there is no session to end.
            SignInEvent::Finished(Err(error)) => {
                self.submit = SubmitStatus::Failed(error.text(ctx.lang));
            }
            _ if self.submit.is_submitting() => {}
            SignInEvent::Server(base) => match Api::new(&base) {
                Some(api) => ctx.api = api,
                None => self.submit = SubmitStatus::Failed(ctx.t("ApiErrorBadUrl")),
            },
            SignInEvent::Username(v) => {
                self.username = v;
                self.clear_error();
            }
            SignInEvent::Password(v) => {
                self.password = v;
                self.clear_error();
            }
            SignInEvent::Submit => {
                let username = non_blank(&self.username);
                let setup = self.mode == SignInMode::Setup;
                let problem = match &username {
                    None => Some("CommonUsernameRequired"),
                    _ if setup && self.password.chars().count() < MIN_ADMIN_PASSWORD => {
                        Some("SetupPasswordMinLength")
                    }
                    _ if self.password.is_empty() => Some("LoginPasswordRequired"),
                    _ => None,
                };
                match problem {
                    Some(key) => self.submit = SubmitStatus::Failed(ctx.t(key)),
                    None => {
                        let username = username.expect("a valid username");
                        self.submit = SubmitStatus::Submitting;
                        let body = Credentials {
                            username,
                            password: self.password.clone(),
                        };
                        return if setup {
                            ctx.api.bootstrap_admin(&body, SignInEvent::Finished)
                        } else {
                            ctx.api.login(&body, SignInEvent::Finished)
                        };
                    }
                }
            }
        }
        Cmd::done()
    }

    fn clear_error(&mut self) {
        if matches!(self.submit, SubmitStatus::Failed(_)) {
            self.submit = SubmitStatus::Idle;
        }
    }

    pub fn view(&self, ctx: &Ctx) -> SignInView {
        let setup = self.mode == SignInMode::Setup;
        let keys = if setup {
            ["SetupTitle", "SetupSubmit", "SetupSubmitting"]
        } else {
            ["LoginTitle", "LoginSubmit", "LoginSubmitting"]
        };
        let busy = self.submit.is_submitting();
        let error = self.submit.error().map(str::to_owned);
        SignInView {
            title: ctx.t(keys[0]),
            description: setup.then(|| ctx.t("SetupDescription")),
            username: self.username.clone(),
            password: self.password.clone(),
            submit: ctx.t(if busy { keys[2] } else { keys[1] }),
            busy,
            expired: self.mode == SignInMode::Expired && (error.is_none() || !ctx.is_native()),
            error,
        }
    }
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug)]
#[repr(C)]
pub enum UsersEvent {
    Open(String),
    Create,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct UsersView {
    pub status: Status,
    pub users: Vec<UserView>,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct UserView {
    pub id: String,
    pub username: String,
    pub display_name: String,
    pub is_admin: bool,
    pub is_active: bool,
    pub created: String,
}

fn user_view(ctx: &Ctx, user: &User) -> UserView {
    UserView {
        id: user.id.to_string(),
        username: user.username.clone(),
        display_name: user.display_name.clone(),
        is_admin: user.role == Role::Admin,
        is_active: user.status == UserStatus::Active,
        created: display_timestamp(ctx.lang, &user.created_at),
    }
}

pub fn update_users(event: UsersEvent, ctx: &mut Ctx) {
    ctx.go(match event {
        UsersEvent::Open(id) => Route::AdminEditUser(id.into()),
        UsersEvent::Create => Route::AdminCreateUser,
    });
}

pub fn view_users(ctx: &Ctx) -> UsersView {
    let load = ctx.store.users.load(&());
    UsersView {
        status: ctx.status(&load),
        users: if let Load::Ready(users) = load {
            users.iter().map(|u| user_view(ctx, u)).collect()
        } else {
            Vec::new()
        },
    }
}

#[derive(Debug, Default)]
pub struct CreateUser {
    username: String,
    display_name: String,
    password: String,
    submit: SubmitStatus,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug)]
#[repr(C)]
pub enum CreateUserEvent {
    Username(String),
    DisplayName(String),
    Password(String),
    Submit,
    #[serde(skip)]
    #[facet(skip)]
    Created(#[facet(opaque)] Reply<LoginSession>),
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct CreateUserView {
    pub username: String,
    pub display_name: String,
    pub password: String,
    pub busy: bool,
    pub error: Option<String>,
}

impl CreateUser {
    pub fn update(&mut self, event: CreateUserEvent, ctx: &mut Ctx) -> Cmd<CreateUserEvent> {
        match event {
            CreateUserEvent::Created(Ok(_)) => {
                self.submit = SubmitStatus::Idle;
                ctx.store.users.invalidate(|_| true);
                ctx.replace(Route::Admin);
            }
            CreateUserEvent::Created(Err(error)) => {
                self.submit = SubmitStatus::Failed(ctx.failed(error));
            }
            _ if self.submit.is_submitting() => {}
            CreateUserEvent::Username(v) => {
                self.username = v;
                self.clear_error();
            }
            CreateUserEvent::DisplayName(v) => {
                self.display_name = v;
                self.clear_error();
            }
            CreateUserEvent::Password(v) => {
                self.password = v;
                self.clear_error();
            }
            CreateUserEvent::Submit => {
                let request = non_blank(&self.username)
                    .ok_or("CommonUsernameRequired")
                    .and_then(|username| {
                        let display_name =
                            non_blank(&self.display_name).ok_or("UsersDisplayNameRequired")?;
                        let password = Some(self.password.clone())
                            .filter(|p| !p.is_empty())
                            .ok_or("UsersInitialPasswordRequired")?;
                        Ok(NewUser {
                            username,
                            display_name,
                            initial_password: password,
                        })
                    });
                match request {
                    Ok(body) => {
                        self.submit = SubmitStatus::Submitting;
                        return ctx.api.create_user(&body, CreateUserEvent::Created);
                    }
                    Err(key) => self.submit = SubmitStatus::Failed(ctx.t(key)),
                }
            }
        }
        Cmd::done()
    }

    fn clear_error(&mut self) {
        if matches!(self.submit, SubmitStatus::Failed(_)) {
            self.submit = SubmitStatus::Idle;
        }
    }

    pub fn view(&self) -> CreateUserView {
        CreateUserView {
            username: self.username.clone(),
            display_name: self.display_name.clone(),
            password: self.password.clone(),
            busy: self.submit.is_submitting(),
            error: self.submit.error().map(str::to_owned),
        }
    }
}

#[derive(Debug)]
pub struct EditUser {
    id: UserId,
    password: String,
    action: EditAction,
}

#[derive(Debug, Default)]
enum EditAction {
    #[default]
    Idle,
    ConfirmDisable {
        error: Option<String>,
    },
    Busy(UserAction),
    Failed(String),
}

impl EditAction {
    fn error(&self) -> Option<&str> {
        match self {
            Self::ConfirmDisable {
                error: Some(message),
            }
            | Self::Failed(message) => Some(message),
            Self::ConfirmDisable { error: None } | Self::Idle | Self::Busy(_) => None,
        }
    }
}

#[derive(Facet, Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
#[repr(C)]
pub enum UserAction {
    ResetPassword,
    Disable,
    Enable,
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug)]
#[repr(C)]
pub enum EditUserEvent {
    Password(String),
    ResetPassword,
    Disable,
    CancelDisable,
    ConfirmDisable,
    Enable,
    #[serde(skip)]
    #[facet(skip)]
    Finished(#[facet(opaque)] Reply<()>),
}

#[derive(Facet, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct EditUserView {
    pub status: Status,
    pub user: Option<UserView>,
    pub password: String,
    pub busy: Option<UserAction>,
    pub confirming_disable: bool,
    pub error: Option<String>,
}

impl EditUser {
    pub fn new(id: UserId) -> Self {
        Self {
            id,
            password: String::new(),
            action: EditAction::Idle,
        }
    }

    pub fn sync(&mut self, ctx: &mut Ctx) {
        ctx.need_user(self.id.clone());
    }

    fn is_busy(&self) -> bool {
        matches!(self.action, EditAction::Busy(_))
    }

    fn start(&mut self, action: UserAction) {
        self.action = EditAction::Busy(action);
    }

    fn set_error(&mut self, message: String) {
        self.action = if matches!(self.action, EditAction::ConfirmDisable { .. }) {
            EditAction::ConfirmDisable {
                error: Some(message),
            }
        } else {
            EditAction::Failed(message)
        };
    }

    pub fn update(&mut self, event: EditUserEvent, ctx: &mut Ctx) -> Cmd<EditUserEvent> {
        match event {
            EditUserEvent::Finished(reply) => {
                let action = match &self.action {
                    EditAction::Busy(action) => {
                        let action = *action;
                        self.action = EditAction::Idle;
                        Some(action)
                    }
                    _ => None,
                };
                match reply {
                    Ok(()) => {
                        ctx.store.users.invalidate(|_| true);
                        ctx.store.user.invalidate(|id| id == &self.id);
                        if action == Some(UserAction::ResetPassword) {
                            self.password.clear();
                        }
                        if !ctx.is_native() {
                            ctx.go(Route::Admin);
                        }
                    }
                    Err(error) => self.set_error(ctx.failed(error)),
                }
            }
            _ if self.is_busy() => {}
            EditUserEvent::Password(v) => {
                self.password = v;
                self.action = match std::mem::replace(&mut self.action, EditAction::Idle) {
                    EditAction::Failed(_) => EditAction::Idle,
                    EditAction::ConfirmDisable { .. } => EditAction::ConfirmDisable { error: None },
                    other => other,
                };
            }
            EditUserEvent::ResetPassword if self.password.is_empty() => {
                self.set_error(ctx.t("UsersNewPasswordRequired"));
            }
            EditUserEvent::ResetPassword => {
                self.start(UserAction::ResetPassword);
                return ctx
                    .api
                    .reset_password(self.id.clone(), &self.password, |r| {
                        EditUserEvent::Finished(r.map(|_| ()))
                    });
            }
            EditUserEvent::Disable => {
                self.action = match std::mem::replace(&mut self.action, EditAction::Idle) {
                    EditAction::ConfirmDisable { error } => EditAction::ConfirmDisable { error },
                    EditAction::Failed(message) => EditAction::ConfirmDisable {
                        error: Some(message),
                    },
                    _ => EditAction::ConfirmDisable { error: None },
                };
            }
            EditUserEvent::CancelDisable => {
                self.action = match std::mem::replace(&mut self.action, EditAction::Idle) {
                    EditAction::ConfirmDisable {
                        error: Some(message),
                    } => EditAction::Failed(message),
                    EditAction::ConfirmDisable { error: None } | EditAction::Idle => {
                        EditAction::Idle
                    }
                    other => other,
                };
            }
            EditUserEvent::ConfirmDisable
                if matches!(self.action, EditAction::ConfirmDisable { .. }) =>
            {
                self.start(UserAction::Disable);
                return ctx
                    .api
                    .disable_user(self.id.clone(), EditUserEvent::Finished);
            }
            EditUserEvent::ConfirmDisable => {}
            EditUserEvent::Enable => {
                self.start(UserAction::Enable);
                return ctx
                    .api
                    .enable_user(self.id.clone(), EditUserEvent::Finished);
            }
        }
        Cmd::done()
    }

    pub fn view(&self, ctx: &Ctx) -> EditUserView {
        let load = ctx.store.user.load(&self.id);
        EditUserView {
            status: ctx.status(&load),
            user: if let Load::Ready(user) = load {
                Some(user_view(ctx, user))
            } else {
                None
            },
            password: self.password.clone(),
            busy: match self.action {
                EditAction::Busy(action) => Some(action),
                _ => None,
            },
            confirming_disable: matches!(self.action, EditAction::ConfirmDisable { .. }),
            error: self.action.error().map(str::to_owned),
        }
    }
}
