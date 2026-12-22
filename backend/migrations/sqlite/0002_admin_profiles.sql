-- Admins used to be account-management identities without a profile. They now use
-- the app like any other user, and all app data hangs off user_profiles.
INSERT INTO user_profiles (id, identity_id, display_name, created_at, updated_at)
SELECT randomblob(16), identities.id, identities.username, identities.created_at, identities.created_at
FROM identities
LEFT JOIN user_profiles ON user_profiles.identity_id = identities.id
WHERE identities.role = 'admin'
    AND user_profiles.id IS NULL;
