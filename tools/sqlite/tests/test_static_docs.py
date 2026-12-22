"""Static documentation, flake, and SQLite toolchain tests."""

from __future__ import annotations

import shutil
import sqlite3
import tempfile
import unittest
from pathlib import Path

import support


def _forbidden(name: str) -> str:
    return "db-" + name


class FlakeAndCliTests(unittest.TestCase):
    def test_sqlite_cli_from_nix(self) -> None:
        sqlite3_path = shutil.which("sqlite3")
        self.assertIsNotNone(sqlite3_path)
        self.assertTrue(
            str(sqlite3_path).startswith("/nix/store/"),
            f"sqlite3 resolved outside nix store: {sqlite3_path}",
        )
        version = support.run(["sqlite3", "--version"])
        self.assertEqual(version.returncode, 0, version.stderr)
        self.assertRegex(version.stdout, r"^\d+\.\d+\.\d+")
        with tempfile.TemporaryDirectory(prefix="calco-nix-sqlite-") as tmp:
            db = Path(tmp) / "fresh.db"
            support.migrate_temp_db(db)
            proc = support.run_sqlite_cli(
                db,
                ".mode list\n.separator |\n.headers off\n"
                "SELECT code FROM nutrients_v WHERE code='ENERGY_KCAL';\n",
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(proc.stdout.strip(), "ENERGY_KCAL")

    def test_sqlx_cli_sqlite_migrate(self) -> None:
        version = support.run(["sqlx", "--version"])
        self.assertEqual(version.returncode, 0, version.stderr)
        with tempfile.TemporaryDirectory(prefix="calco-sqlx-sqlite-") as tmp:
            db = Path(tmp) / "fresh.db"
            # sqlx-cli 0.9 requires the target file to exist unless mode=rwc is
            # in the URL; create an empty fresh target for this check.
            db.touch(mode=0o600)
            proc = support.run(
                [
                    "sqlx",
                    "migrate",
                    "run",
                    "--source",
                    "backend/migrations",
                    "--database-url",
                    f"sqlite://{db.resolve()}",
                ]
            )
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            conn = sqlite3.connect(str(db))
            try:
                self.assertEqual(
                    conn.execute(
                        "SELECT count(*) FROM _sqlx_migrations "
                        "WHERE version=1 AND description='baseline' AND success=1"
                    ).fetchone()[0],
                    1,
                )
                self.assertEqual(
                    conn.execute("SELECT count(*) FROM units").fetchone()[0], 12
                )
                self.assertEqual(
                    conn.execute("SELECT count(*) FROM nutrients").fetchone()[0],
                    26,
                )
            finally:
                conn.close()
            info = support.run(
                [
                    "sqlx",
                    "migrate",
                    "info",
                    "--source",
                    "backend/migrations",
                    "--database-url",
                    f"sqlite://{db.resolve()}",
                ]
            )
            self.assertEqual(info.returncode, 0, info.stdout + info.stderr)
            self.assertIn("1/installed", info.stdout)
            self.assertNotIn("/pending", info.stdout)

    def test_flake_static(self) -> None:
        flake = (support.REPO_ROOT / "flake.nix").read_text(encoding="utf-8")
        start = flake.index("devShells.default")
        dev_shell = flake[start:]
        self.assertRegex(dev_shell, r"\bsqlite\b")
        self.assertIn("sqlxCli", dev_shell)
        self.assertIn("sqlx-cli.overrideAttrs", flake)
        self.assertIn("pkgs.sqlite", flake)
        hook_start = dev_shell.index("shellHook")
        shell_hook = dev_shell[hook_start:]
        for name in ("up", "wait", "down"):
            self.assertNotIn("db-" + name, shell_hook)
        for command in (
            "migrate-backend",
            "dev-backend",
            "dev-frontend",
        ):
            self.assertIn(command, shell_hook)
        result = support.run(
            ["nix", "develop", "-c", "true"],
            cwd=support.REPO_ROOT,
            timeout=180,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


class DocsStaticTests(unittest.TestCase):
    ACTIVE_DOCS = (
        "AGENTS.md",
        "backend/AGENTS.md",
        "docs/local-development.md",
        "docs/testing.md",
        "docs/backend.md",
        "docs/imports.md",
        "docs/scripts/check-skeleton-stability.mjs",
    )
    # Recipes, flags and phrases removed with the PostgreSQL engine.
    REMOVED_TOKENS = (
        *(_forbidden(name) for name in ("up", "wait", "down")),
        "import-dev-db",
        "test-backend-pg",
        "test-backend-sqlite",
        "check-backend-sqlite-sql",
        "check-engine-test-parity",
        "check-schema-parity",
        "test-importers-oracle",
        "validation-build",
        "sqlite-migrate",
        "engine-postgres",
        "engine-sqlite",
        "until cleanup",
        "postgres://",
    )

    def test_required_sqlite_doc_text(self) -> None:
        required = {
            "AGENTS.md": (
                "DATABASE_URL=sqlite://data/calco.db",
                "just migrate-backend",
            ),
            "docs/local-development.md": (
                "DATABASE_URL=sqlite://data/calco.db",
                "just db-shell",
                "just migrate-backend",
            ),
        }
        for relative, needles in required.items():
            text = (support.REPO_ROOT / relative).read_text(encoding="utf-8")
            for needle in needles:
                self.assertIn(needle, text, f"{relative} is missing {needle!r}")

    def test_active_docs_and_scripts_have_no_removed_references(self) -> None:
        for relative in self.ACTIVE_DOCS:
            text = (support.REPO_ROOT / relative).read_text(encoding="utf-8")
            for token in self.REMOVED_TOKENS:
                self.assertNotIn(
                    token, text, f"{relative} still references {token}"
                )
        flake = (support.REPO_ROOT / "flake.nix").read_text(encoding="utf-8")
        shell_hook = flake[flake.index("shellHook") :]
        justfile = (support.REPO_ROOT / "justfile").read_text(encoding="utf-8")
        for token in self.REMOVED_TOKENS:
            self.assertNotIn(token, shell_hook)
            self.assertNotIn(token, justfile)
        skeleton_script = (
            support.REPO_ROOT / "docs" / "scripts" / "check-skeleton-stability.mjs"
        ).read_text(encoding="utf-8")
        self.assertNotIn("PostgreSQL", skeleton_script)


if __name__ == "__main__":
    unittest.main()
