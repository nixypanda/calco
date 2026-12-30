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
    setup: bool,
    username: String,
    password: String,
    busy: bool,
    error: Option<String>,
    expired: bool,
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
            expired: true,
            ..Self::new(false)
        }
    }

    pub fn new(setup: bool) -> Self {
        Self {
            setup,
            username: String::new(),
            password: String::new(),
            busy: false,
            error: None,
            expired: false,
        }
    }

    pub fn update(&mut self, event: SignInEvent, ctx: &mut Ctx) -> Cmd<SignInEvent> {
        match event {
            SignInEvent::Finished(Ok(login)) => ctx.signed_in = Some(login),
            // A wrong password is a 401 too, but there is no session to end.
            SignInEvent::Finished(Err(error)) => {
                (self.busy, self.error) = (false, Some(error.text(ctx.lang)))
            }
            _ if self.busy => {}
            SignInEvent::Server(base) => match Api::new(&base) {
                Some(api) => ctx.api = api,
                None => self.error = Some(ctx.t("ApiErrorBadUrl")),
            },
            SignInEvent::Username(v) => (self.username, self.error) = (v, None),
            SignInEvent::Password(v) => (self.password, self.error) = (v, None),
            SignInEvent::Submit => {
                let username = non_blank(&self.username);
                let problem = match &username {
                    None => Some("CommonUsernameRequired"),
                    _ if self.setup && self.password.chars().count() < MIN_ADMIN_PASSWORD => {
                        Some("SetupPasswordMinLength")
                    }
                    _ if self.password.is_empty() => Some("LoginPasswordRequired"),
                    _ => None,
                };
                self.error = problem.map(|key| ctx.t(key));
                if let (Some(username), None) = (username, problem) {
                    self.busy = true;
                    let body = Credentials {
                        username,
                        password: self.password.clone(),
                    };
                    return if self.setup {
                        ctx.api.bootstrap_admin(&body, SignInEvent::Finished)
                    } else {
                        ctx.api.login(&body, SignInEvent::Finished)
                    };
                }
            }
        }
        Cmd::done()
    }

    pub fn view(&self, ctx: &Ctx) -> SignInView {
        let keys = if self.setup {
            ["SetupTitle", "SetupSubmit", "SetupSubmitting"]
        } else {
            ["LoginTitle", "LoginSubmit", "LoginSubmitting"]
        };
        SignInView {
            title: ctx.t(keys[0]),
            description: self.setup.then(|| ctx.t("SetupDescription")),
            username: self.username.clone(),
            password: self.password.clone(),
            submit: ctx.t(if self.busy { keys[2] } else { keys[1] }),
            busy: self.busy,
            error: self.error.clone(),
            expired: self.expired && (self.error.is_none() || !ctx.is_native()),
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
        is_active: user.status == "active",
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
    busy: bool,
    error: Option<String>,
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
                ctx.store.users.invalidate(|_| true);
                ctx.replace(Route::Admin);
            }
            CreateUserEvent::Created(Err(error)) => {
                (self.busy, self.error) = (false, Some(ctx.failed(error)))
            }
            _ if self.busy => {}
            CreateUserEvent::Username(v) => (self.username, self.error) = (v, None),
            CreateUserEvent::DisplayName(v) => (self.display_name, self.error) = (v, None),
            CreateUserEvent::Password(v) => (self.password, self.error) = (v, None),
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
                        (self.busy, self.error) = (true, None);
                        return ctx.api.create_user(&body, CreateUserEvent::Created);
                    }
                    Err(key) => self.error = Some(ctx.t(key)),
                }
            }
        }
        Cmd::done()
    }

    pub fn view(&self) -> CreateUserView {
        CreateUserView {
            username: self.username.clone(),
            display_name: self.display_name.clone(),
            password: self.password.clone(),
            busy: self.busy,
            error: self.error.clone(),
        }
    }
}

#[derive(Debug)]
pub struct EditUser {
    id: UserId,
    password: String,
    busy: Option<UserAction>,
    confirming: bool,
    error: Option<String>,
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
            busy: None,
            confirming: false,
            error: None,
        }
    }

    pub fn sync(&mut self, ctx: &mut Ctx) {
        ctx.need_user(self.id.clone());
    }

    fn start(&mut self, action: UserAction) {
        (self.busy, self.confirming, self.error) = (Some(action), false, None);
    }

    pub fn update(&mut self, event: EditUserEvent, ctx: &mut Ctx) -> Cmd<EditUserEvent> {
        match event {
            EditUserEvent::Finished(reply) => {
                let action = self.busy.take();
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
                    Err(error) => self.error = Some(ctx.failed(error)),
                }
            }
            _ if self.busy.is_some() => {}
            EditUserEvent::Password(v) => (self.password, self.error) = (v, None),
            EditUserEvent::ResetPassword if self.password.is_empty() => {
                self.error = Some(ctx.t("UsersNewPasswordRequired"))
            }
            EditUserEvent::ResetPassword => {
                self.start(UserAction::ResetPassword);
                return ctx
                    .api
                    .reset_password(self.id.clone(), &self.password, |r| {
                        EditUserEvent::Finished(r.map(|_| ()))
                    });
            }
            EditUserEvent::Disable => self.confirming = true,
            EditUserEvent::CancelDisable => self.confirming = false,
            EditUserEvent::ConfirmDisable if self.confirming => {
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
            busy: self.busy,
            confirming_disable: self.confirming,
            error: self.error.clone(),
        }
    }
}
