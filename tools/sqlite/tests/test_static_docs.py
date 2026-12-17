"""Static documentation, flake, and toolchain tests for Phase 8."""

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
                    "backend/migrations/sqlite",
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
                    "backend/migrations/sqlite",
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
        self.assertIn("sqlx-cli.overrideAttrs", dev_shell)
        self.assertIn("pkgs.sqlite", dev_shell)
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

    def test_agent_rules_and_required_doc_text(self) -> None:
        backend_agents = (
            support.REPO_ROOT / "backend" / "AGENTS.md"
        ).read_text(encoding="utf-8")
        for required in (
            "ids are 16-byte BLOBs. Never compare them to text; use `X'…'` literals or `just db-id`. An empty result for a pasted id is a query bug until proven otherwise.",
            "datetime(x/1e6,'unixepoch','subsec')",
            "unixepoch('2026-12-01','subsec')*1000000",
            "Never compare timestamp columns to date strings.",
            "single writer: never hold a write transaction across an `await` on network I/O.",
            "just test-backend-pg",
            "just test-backend-sqlite",
            "just test-backend",
        ):
            self.assertIn(required, backend_agents)

        local_dev = (
            support.REPO_ROOT / "docs" / "local-development.md"
        ).read_text(encoding="utf-8")
        for required in (
            "DATABASE_URL=sqlite://data/calco.db?mode=rwc",
            "just db-shell",
            "just db-reset",
            "just import-dev-db",
            "backend/migrations/sqlite",
            "just migrate-backend",
            "just dev",
            "until cleanup",
        ):
            self.assertIn(required, local_dev)
        self.assertNotIn("DATABASE_URL=postgres://", local_dev)

        testing = (
            support.REPO_ROOT / "docs" / "testing.md"
        ).read_text(encoding="utf-8")
        for required in (
            "just test-backend-sqlite",
            "just test-backend-pg",
            "just test-backend",
            "docker compose up -d",
            "until cleanup",
            "stopped",
            "DATABASE_URL` unset",
        ):
            self.assertIn(required, testing)
        self.assertNotIn("DATABASE_URL=postgres://calco:calco@localhost:5432/calco just migrate-backend", testing)

        backend_doc = (
            support.REPO_ROOT / "docs" / "backend.md"
        ).read_text(encoding="utf-8")
        for required in (
            "DATABASE_URL=sqlite://data/calco.db?mode=rwc just migrate-backend",
            "backend/migrations/sqlite",
            "engine-postgres",
            "engine-sqlite",
            "just db-id",
            "datetime(x/1e6,'unixepoch','subsec')",
            "single-writer/no-network-await",
        ):
            self.assertIn(required, backend_doc)

        imports_doc = (
            support.REPO_ROOT / "docs" / "imports.md"
        ).read_text(encoding="utf-8")
        for required in (
            "test-importers-e2e",
            "reachable PostgreSQL",
            "docker compose up -d",
            "until cleanup",
        ):
            self.assertIn(required, imports_doc)

        root_agents = (support.REPO_ROOT / "AGENTS.md").read_text(
            encoding="utf-8"
        )
        for required in (
            "DATABASE_URL=sqlite://data/calco.db?mode=rwc",
            "just dev",
            "just migrate-backend",
            "just test-backend-sqlite",
            "until cleanup",
        ):
            self.assertIn(required, root_agents)

    def test_active_docs_and_scripts_have_no_removed_recipe_references(self) -> None:
        forbidden_tokens = [_forbidden(name) for name in ("up", "wait", "down")]
        for relative in self.ACTIVE_DOCS:
            text = (support.REPO_ROOT / relative).read_text(encoding="utf-8")
            for token in forbidden_tokens:
                self.assertNotIn(
                    token, text, f"{relative} still references {token}"
                )
        flake = (support.REPO_ROOT / "flake.nix").read_text(encoding="utf-8")
        hook_start = flake.index("shellHook")
        shell_hook = flake[hook_start:]
        for token in forbidden_tokens:
            self.assertNotIn(token, shell_hook)
        justfile = (support.REPO_ROOT / "justfile").read_text(encoding="utf-8")
        for token in forbidden_tokens:
            self.assertNotIn(token, justfile)
        # just dev must not claim to require Docker/Postgres in active docs.
        local_dev = (
            support.REPO_ROOT / "docs" / "local-development.md"
        ).read_text(encoding="utf-8")
        self.assertIn("No Docker or database service is needed", local_dev)
        skeleton_script = (
            support.REPO_ROOT / "docs" / "scripts" / "check-skeleton-stability.mjs"
        ).read_text(encoding="utf-8")
        self.assertNotIn("PostgreSQL and the backend running", skeleton_script)
        self.assertNotIn("PostgreSQL", skeleton_script)


if __name__ == "__main__":
    unittest.main()
