use std::sync::Arc;

use chrono::Utc;

use super::LoginResult;
use crate::auth::domain::*;

#[derive(Clone)]
pub struct AuthBootstrapService {
    identity_repo: Arc<dyn IdentityRepo>,
    session_repo: Arc<dyn SessionRepo>,
    password_hasher: Arc<dyn PasswordHasher>,
    session_policy: SessionPolicy,
}

impl AuthBootstrapService {
    pub fn new(
        identity_repo: Arc<dyn IdentityRepo>,
        session_repo: Arc<dyn SessionRepo>,
        password_hasher: Arc<dyn PasswordHasher>,
        session_policy: SessionPolicy,
    ) -> Self {
        Self {
            identity_repo,
            session_repo,
            password_hasher,
            session_policy,
        }
    }

    pub async fn admin_exists(&self) -> Result<bool, AuthError> {
        self.identity_repo.exists_admin().await
    }

    pub async fn create_bootstrap_admin(
        &self,
        username: &str,
        password: &str,
    ) -> Result<LoginResult, AuthError> {
        if self.identity_repo.exists_admin().await? {
            return Err(AuthError::AdminAlreadyExists);
        }

        let username = Username::new(username)?;
        let password = NewPassword::new(password)?;
        let password_hash = self.password_hasher.hash(&password)?;

        let now = Utc::now();
        let identity = Identity::new_admin(username, password_hash, now);

        let profile = UserProfile::new(identity.id, identity.username.as_str(), now);
        self.identity_repo
            .create_with_profile(&identity, &profile)
            .await?;

        let (session_token, session) = create_session(&identity, &self.session_policy, now)?;
        self.session_repo.create(&session).await?;

        Ok(LoginResult {
            identity,
            profile: Some(profile),
            session_token,
        })
    }
}
