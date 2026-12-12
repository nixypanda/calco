"""Run either revision's loopback fixture with minimal, serialized request proof.

Future execution only. No headers, cookies, query strings or bodies are logged.
"""
import argparse
import importlib.util
import json
import pathlib
import re
import sys
import threading
from http.server import ThreadingHTTPServer
from urllib.parse import urlsplit

sys.dont_write_bytecode = True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fixture", type=pathlib.Path, required=True)
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--requests", type=pathlib.Path, required=True)
    args = parser.parse_args()
    if not 1024 <= args.port <= 65535:
        parser.error("port must be in 1024...65535")
    spec = importlib.util.spec_from_file_location("calco_recorded_fixture", args.fixture.resolve(strict=True))
    if spec is None or spec.loader is None:
        parser.error("could not load fixture module")
    fixture = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = fixture
    spec.loader.exec_module(fixture)
    lock = threading.Lock()

    # Exclusive creation prevents mixing runs or overwriting previous proof.
    with args.requests.open("x", encoding="utf-8") as requests:
        class RecordedHandler(fixture.Handler):
            def do_GET(self):
                # Host-readable measurement boundaries without bodies or IDs.
                path = urlsplit(self.path).path
                if re.fullmatch(r"/__qa/proof/(start|end)/(recent|catalog|edit|delete|repeat|goals|swipe)", path):
                    self.send_response(200)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                super().do_GET()

            def send_response(self, code, message=None):
                record = {
                    "method": self.command,
                    "path": urlsplit(self.path).path,
                    "status": int(code),
                }
                with lock:
                    requests.write(json.dumps(record, separators=(",", ":")) + "\n")
                    requests.flush()
                super().send_response(code, message)

            def log_message(self, fmt, *values):
                # BaseHTTPRequestHandler diagnostics can contain request text.
                pass

        server = ThreadingHTTPServer(("127.0.0.1", args.port), RecordedHandler)
        server.state = fixture.FixtureState()
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass
        finally:
            server.server_close()


if __name__ == "__main__":
    main()
