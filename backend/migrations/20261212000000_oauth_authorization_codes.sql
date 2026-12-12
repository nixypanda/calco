CREATE TABLE IF NOT EXISTS oauth_authorization_codes (
    code_hash TEXT PRIMARY KEY,
    identity_id UUID NOT NULL REFERENCES identities(id),
    client_id TEXT NOT NULL,
    client_name TEXT NOT NULL,
    redirect_uri TEXT NOT NULL,
    code_challenge TEXT NOT NULL,
    scope TEXT NOT NULL CHECK (scope IN ('read', 'read_write')),
    resource TEXT,
    created_at TIMESTAMPTZ NOT NULL,
    expires_at TIMESTAMPTZ NOT NULL,
    consumed_at TIMESTAMPTZ,
    replayed_at TIMESTAMPTZ,
    api_key_id UUID
);

CREATE INDEX IF NOT EXISTS oauth_authorization_codes_expires_at_idx
    ON oauth_authorization_codes (expires_at);
