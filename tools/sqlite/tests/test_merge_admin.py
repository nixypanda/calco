from __future__ import annotations

import sqlite3
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / "tools" / "sqlite" / "merge_admin.sh"
MIGRATIONS = sorted((ROOT / "backend" / "migrations" / "sqlite").glob("*.sql"))

ADMIN, USER, USER_PROFILE = b"a" * 16, b"u" * 16, b"p" * 16


class MergeAdminTest(unittest.TestCase):
    def setUp(self) -> None:
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name) / "calco.db"
        self.db = sqlite3.connect(self.path, isolation_level=None)
        self.addCleanup(self.db.close)

        baseline, *later = MIGRATIONS
        self.db.executescript(baseline.read_text())
        for identity, name, role in ((ADMIN, "admin", "admin"), (USER, "o'sam", "user")):
            self.db.execute(
                "INSERT INTO identities VALUES (?, ?, 'hash', ?, 'active', 1, 1, ?)",
                (identity, name, role, b"s" * 16),
            )
            self.db.execute(
                "INSERT INTO sessions VALUES (randomblob(16), ?, ?, 1, 1, 9, NULL, ?)",
                (identity, name, b"s" * 16),
            )
        self.db.execute(
            "INSERT INTO user_profiles VALUES (?, ?, 'Sam', 1, 1)", (USER_PROFILE, USER)
        )
        self.add_goal(USER_PROFILE)
        for migration in later:
            self.db.executescript(migration.read_text())

    def add_goal(self, profile: bytes) -> None:
        self.db.execute(
            "INSERT INTO diary_preferences (user_id, created_at, updated_at) VALUES (?, 1, 1)",
            (profile,),
        )

    def merge(self, admin: str, user: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [SCRIPT, self.path, admin, user], capture_output=True, text=True, check=False
        )

    def snapshot(self) -> list[str]:
        return list(self.db.iterdump())

    def test_promotes_the_user_and_removes_the_old_admin(self) -> None:
        result = self.merge("admin", "o'sam")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.db.execute("SELECT id, role FROM identities").fetchall(), [(USER, "admin")]
        )
        self.assertEqual(
            self.db.execute("SELECT id FROM user_profiles").fetchall(), [(USER_PROFILE,)]
        )
        self.assertEqual(
            self.db.execute("SELECT identity_id FROM sessions").fetchall(), [(USER,)]
        )
        self.assertEqual(
            self.db.execute("SELECT user_id FROM diary_preferences").fetchall(), [(USER_PROFILE,)]
        )
        self.assertEqual(self.db.execute("PRAGMA foreign_key_check").fetchall(), [])

    def test_changes_nothing_when_the_accounts_do_not_match(self) -> None:
        before = self.snapshot()
        for admin, user in (("admin", "nobody"), ("nobody", "o'sam"), ("o'sam", "admin")):
            with self.subTest(admin=admin, user=user):
                self.assertNotEqual(self.merge(admin, user).returncode, 0)
                self.assertEqual(self.snapshot(), before)

    def test_changes_nothing_when_the_old_admin_owns_app_data(self) -> None:
        (profile,) = self.db.execute(
            "SELECT id FROM user_profiles WHERE identity_id = ?", (ADMIN,)
        ).fetchone()
        self.add_goal(profile)
        before = self.snapshot()
        self.assertNotEqual(self.merge("admin", "o'sam").returncode, 0)
        self.assertEqual(self.snapshot(), before)

    def test_covers_every_table_that_references_an_account(self) -> None:
        tables = [
            name for (name,) in self.db.execute("SELECT name FROM sqlite_master WHERE type='table'")
        ]
        references = {
            (table, row[3])
            for table in tables
            for row in self.db.execute(f"PRAGMA foreign_key_list({table})")
            if row[2] in ("identities", "user_profiles")
        }
        self.assertEqual(
            references,
            {
                ("user_profiles", "identity_id"),
                ("sessions", "identity_id"),
                ("api_keys", "identity_id"),
                ("auth_audit_events", "actor_identity_id"),
                ("auth_audit_events", "target_identity_id"),
                ("products", "user_id"),
                ("food_logs", "user_id"),
                ("meals", "user_id"),
                ("goal_target_versions", "user_id"),
                ("diary_preferences", "user_id"),
                ("imports", "created_by"),
            },
            "teach merge_admin.sh about the new reference, then update this list",
        )


if __name__ == "__main__":
    unittest.main()
