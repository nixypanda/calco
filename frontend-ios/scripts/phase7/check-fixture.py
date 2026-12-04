"""Future loopback health preflight. Never starts or mutates a fixture."""
import argparse
import json
import os
import time
import urllib.error
import urllib.request

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--port", type=int, required=True)
parser.add_argument("--pid", type=int, required=True)
args = parser.parse_args()
if not 1024 <= args.port <= 65535 or args.pid <= 0:
    parser.error("invalid port or pid")
deadline = time.monotonic() + 15
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
while True:
    try:
        os.kill(args.pid, 0)
    except OSError as error:
        raise SystemExit(f"fixture child is not alive: {error}")
    try:
        with opener.open(f"http://127.0.0.1:{args.port}/__qa/health", timeout=1) as response:
            payload = json.load(response)
            if response.status == 200 and payload.get("fixture") == "native-completion-qa":
                break
    except (OSError, urllib.error.URLError, ValueError):
        pass
    if time.monotonic() >= deadline:
        raise SystemExit("fixture health failed within 15 seconds")
    time.sleep(0.25)
