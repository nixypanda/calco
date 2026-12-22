#!/usr/bin/env bash
# Promote a normal account to admin and delete the old management-only admin.
# See docs/deployment.md, "Merging a separate admin login into a user account".
set -euo pipefail

if [ "$#" -ne 3 ]; then
    echo "usage: $0 DATABASE OLD_ADMIN_USERNAME USERNAME" >&2
    exit 2
fi

database=$1
old_admin=$2
user=$3

[ -f "$database" ] || { echo "no such database: $database" >&2; exit 2; }

quote() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/''/g")"
}

echo "Merging admin '$old_admin' into '$user'. Usernames are case-sensitive."
echo "A constraint error below means a check failed and nothing was changed."

# `.bail on` exits on the first error with the transaction still open, which
# rolls everything back. Foreign keys are enforced, so an old admin that owns
# app data makes its profile delete fail rather than orphan or drop anything.
# meals, goals and preferences cascade, so those are checked explicitly.
"${SQLITE3:-sqlite3}" "$database" <<SQL
.bail on
.timeout 30000
PRAGMA foreign_keys = ON;
BEGIN IMMEDIATE;

CREATE TEMP TABLE merge (
    old_identity BLOB NOT NULL,
    old_profile BLOB,
    new_identity BLOB NOT NULL
);
INSERT INTO merge VALUES (
    (SELECT id FROM identities WHERE username = $(quote "$old_admin") AND role = 'admin'),
    (SELECT p.id FROM user_profiles p JOIN identities i ON i.id = p.identity_id
      WHERE i.username = $(quote "$old_admin")),
    (SELECT i.id FROM identities i JOIN user_profiles p ON p.identity_id = i.id
      WHERE i.username = $(quote "$user") AND i.role = 'user' AND i.status = 'active')
);

CREATE TEMP TABLE old_admin_app_data (
    owned INTEGER CONSTRAINT old_admin_must_own_no_app_data CHECK (owned = 0)
);
INSERT INTO old_admin_app_data
SELECT (SELECT count(*) FROM meals WHERE user_id = old_profile)
     + (SELECT count(*) FROM goal_target_versions WHERE user_id = old_profile)
     + (SELECT count(*) FROM diary_preferences WHERE user_id = old_profile)
     + (SELECT count(*) FROM food_logs WHERE user_id = old_profile)
     + (SELECT count(*) FROM products WHERE user_id = old_profile)
FROM merge;

UPDATE auth_audit_events SET actor_identity_id = (SELECT new_identity FROM merge)
 WHERE actor_identity_id = (SELECT old_identity FROM merge);
UPDATE auth_audit_events SET target_identity_id = (SELECT new_identity FROM merge)
 WHERE target_identity_id = (SELECT old_identity FROM merge);
UPDATE imports SET created_by = NULL WHERE created_by = (SELECT old_profile FROM merge);
DELETE FROM api_keys WHERE identity_id = (SELECT old_identity FROM merge);
DELETE FROM sessions WHERE identity_id = (SELECT old_identity FROM merge);
DELETE FROM user_profiles WHERE id = (SELECT old_profile FROM merge);
DELETE FROM identities WHERE id = (SELECT old_identity FROM merge);

UPDATE identities
   SET role = 'admin', updated_at = CAST(unixepoch('subsec') * 1000000 AS INTEGER)
 WHERE id = (SELECT new_identity FROM merge);

COMMIT;
SELECT username || ' is now ' || role FROM identities WHERE role = 'admin';
SQL
