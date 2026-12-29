use std::sync::LazyLock;

use argon2::Argon2;
use argon2::password_hash::{
    Error as PasswordHashError, PasswordHash as ParsedPasswordHash,
    PasswordHasher as ArgonPasswordHasher, PasswordVerifier as ArgonPasswordVerifier, SaltString,
};

use crate::auth::domain::{
    AuthError, CredentialVerifier, NewPassword, Password, PasswordHash, PasswordHasher,
};

pub struct Argon2Credentials;

impl Argon2Credentials {
    /// Hashes ahead of the first login, which would otherwise take twice as long for
    /// an unknown username.
    pub fn prepared() -> Self {
        LazyLock::force(&UNKNOWN_IDENTITY_HASH);
        Self
    }
}

static UNKNOWN_IDENTITY_HASH: LazyLock<Result<PasswordHash, AuthError>> =
    LazyLock::new(|| Argon2Credentials.hash(&NewPassword::new("no identity has this hash")?));

impl PasswordHasher for Argon2Credentials {
    fn hash(&self, password: &NewPassword) -> Result<PasswordHash, AuthError> {
        let salt = SaltString::generate(&mut rand::rngs::OsRng);

        Argon2::default()
            .hash_password(password.password().as_bytes(), &salt)
            .map(|hash| PasswordHash(hash.to_string()))
            .map_err(|_| AuthError::CredentialProcessingFailed)
    }
}

impl CredentialVerifier for Argon2Credentials {
    fn verify(&self, password: &Password, expected_hash: &PasswordHash) -> Result<bool, AuthError> {
        let parsed_hash = ParsedPasswordHash::new(&expected_hash.0)
            .map_err(|_| AuthError::CredentialProcessingFailed)?;

        match Argon2::default().verify_password(password.as_bytes(), &parsed_hash) {
            Ok(()) => Ok(true),
            Err(PasswordHashError::Password) => Ok(false),
            Err(_) => Err(AuthError::CredentialProcessingFailed),
        }
    }

    fn verify_unknown_identity(&self, password: &Password) -> Result<(), AuthError> {
        let hash = UNKNOWN_IDENTITY_HASH
            .as_ref()
            .map_err(|_| AuthError::CredentialProcessingFailed)?;
        self.verify(password, hash).map(|_| ())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_unknown_identity_is_checked_against_a_real_hash() {
        let password = Password::new("testpassword");
        assert!(Argon2Credentials.verify_unknown_identity(&password).is_ok());
    }

    #[test]
    fn malformed_hash_is_a_processing_error() {
        let result = Argon2Credentials.verify(
            &Password::new("testpassword"),
            &PasswordHash("not-a-password-hash".into()),
        );

        assert!(matches!(result, Err(AuthError::CredentialProcessingFailed)));
    }
}
