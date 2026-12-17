"""No-Docker dev server smoke tests (non-3001 test ports only)."""

from __future__ import annotations

import contextlib
import os
import shutil
import signal
import subprocess
import tempfile
import time
import unittest
from pathlib import Path
from typing import Iterator

import support


@contextlib.contextmanager
def _cargo_target_env() -> Iterator[dict[str, str]]:
    env: dict[str, str] = {}
    target = support.REPO_ROOT / "backend" / "target"
    if target.is_dir():
        env["CARGO_TARGET_DIR"] = str(target)
    yield env


def _stop_process_group(proc: subprocess.Popen[bytes]) -> None:
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except ProcessLookupError:
        return
    try:
        proc.wait(timeout=8)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        proc.wait(timeout=5)


def _wait_port_closed(port: int, timeout: float = 8.0) -> bool:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if not support.port_listening(port):
            return True
        time.sleep(0.1)
    return not support.port_listening(port)


class DevSmokeTests(unittest.TestCase):
    def _add_assistant_key(self, wt: Path) -> None:
        # The dev recipe keeps the repository's default CALCO_CONFIG_FILE,
        # whose bearer key file is intentionally untracked/gitignored.
        key = wt / "assistant-config" / "opencode-go-api-key"
        key.write_text("dummy-secret\n", encoding="utf-8")
        os.chmod(key, 0o600)

    def _start(
        self, args: list[str], wt: Path, env: dict[str, str]
    ) -> tuple[subprocess.Popen[bytes], tempfile._TemporaryFileWrapper]:
        log = tempfile.NamedTemporaryFile(
            prefix="calco-dev-smoke-", suffix=".log", delete=True
        )
        proc = subprocess.Popen(
            args,
            cwd=str(wt),
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=log,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        return proc, log

    def _read_log(self, log) -> str:
        try:
            log.flush()
            log.seek(0)
            data = log.read()
        except Exception:
            return ""
        return data.decode("utf-8", "replace")[-4000:]

    def test_dev_backend_health_no_docker(self) -> None:
        with support.fresh_worktree() as wt, _cargo_target_env() as extra_env:
            self._add_assistant_key(wt)
            env = support.clean_env(
                {
                    "APP_PORT": "3110",
                    "APP_HOST": "127.0.0.1",
                    "DOCKER_HOST": "unix:///nonexistent/docker.sock",
                    **extra_env,
                }
            )
            stale = "DATABASE_URL=postgres://calco:calco@127.0.0.1:1/calco\n"
            (wt / ".env").write_text(stale, encoding="utf-8")
            (wt / "backend" / ".env").write_text(stale, encoding="utf-8")
            migrated = support.run_just("migrate-backend", cwd=wt, env=env)
            self.assertEqual(
                migrated.returncode,
                0,
                migrated.stdout + migrated.stderr,
            )
            proc, log = self._start(["just", "dev-backend"], wt, env)
            try:
                try:
                    status, body = support.wait_http(
                        "http://127.0.0.1:3110/api/health", timeout=180.0
                    )
                except AssertionError:
                    self.fail(
                        "dev-backend health failed:\n" + self._read_log(log)
                    )
                self.assertEqual(status, 200)
                self.assertEqual(body, "ok")
                self.assertFalse(support.port_listening(3001))
                self.assertFalse(
                    (wt / "backend" / "data" / "calco.db").exists()
                )
            finally:
                _stop_process_group(proc)
                log.close()
            self.assertTrue(_wait_port_closed(3110))
            self.assertFalse(support.port_listening(3001))

    def test_just_dev_smoke_no_docker(self) -> None:
        if support.port_listening(1234) or support.port_listening(3110):
            self.skipTest("ports 1234/3110 must be free for the dev smoke test")
        with support.fresh_worktree() as wt, _cargo_target_env() as extra_env:
            self._add_assistant_key(wt)
            node_modules = support.REPO_ROOT / "frontend-web" / "node_modules"
            if node_modules.is_dir() and not (
                wt / "frontend-web" / "node_modules"
            ).exists():
                os.symlink(
                    node_modules, wt / "frontend-web" / "node_modules"
                )
            if not (wt / "frontend-web" / "node_modules").exists():
                self.skipTest("frontend-web/node_modules is not installed")
            env = support.clean_env(
                {
                    "APP_PORT": "3110",
                    "APP_HOST": "127.0.0.1",
                    "API_TARGET": "http://127.0.0.1:3110",
                    "DOCKER_HOST": "unix:///nonexistent/docker.sock",
                    **extra_env,
                }
            )
            stale = "DATABASE_URL=postgres://calco:calco@127.0.0.1:1/calco\n"
            (wt / ".env").write_text(stale, encoding="utf-8")
            (wt / "backend" / ".env").write_text(stale, encoding="utf-8")
            migrated = support.run_just("migrate-backend", cwd=wt, env=env)
            self.assertEqual(
                migrated.returncode,
                0,
                migrated.stdout + migrated.stderr,
            )
            proc, log = self._start(["just", "dev"], wt, env)
            try:
                try:
                    status, body = support.wait_http(
                        "http://127.0.0.1:3110/api/health", timeout=180.0
                    )
                    self.assertEqual((status, body), (200, "ok"))
                    vite_status, html = support.wait_http(
                        "http://127.0.0.1:1234/", timeout=60.0
                    )
                    self.assertEqual(vite_status, 200)
                    self.assertIn("<html", html.lower())
                    proxy_status, proxy_body = support.wait_http(
                        "http://127.0.0.1:1234/api/health", timeout=30.0
                    )
                    self.assertEqual((proxy_status, proxy_body), (200, "ok"))
                except AssertionError:
                    self.fail(
                        "just dev smoke failed:\n" + self._read_log(log)
                    )
                self.assertFalse(support.port_listening(3001))
                self.assertFalse(
                    (wt / "backend" / "data" / "calco.db").exists()
                )
            finally:
                _stop_process_group(proc)
                log.close()
            self.assertTrue(_wait_port_closed(3110))
            self.assertTrue(_wait_port_closed(1234))
            self.assertFalse(support.port_listening(3001))


if __name__ == "__main__":
    unittest.main()
