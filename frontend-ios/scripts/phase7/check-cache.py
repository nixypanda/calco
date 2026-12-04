"""Read-only audit of the exact copied cache used by an offline build."""
import hashlib
import json
import pathlib
import subprocess
import sys

root, cache = (pathlib.Path(value).resolve(strict=True) for value in sys.argv[1:])
lock = root / "frontend-ios/CalCo.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
pins = json.loads(lock.read_text())["pins"]
state = json.loads((cache / "workspace-state.json").read_text())
dependencies = {item["packageRef"]["identity"]: item for item in state["object"]["dependencies"]}
for pin in pins:
    dependency = dependencies[pin["identity"]]
    checkout = cache / "checkouts" / dependency["subpath"]
    head = subprocess.check_output(["git", "-C", str(checkout), "rev-parse", "HEAD"], text=True).strip()
    status = subprocess.check_output(["git", "-C", str(checkout), "status", "--porcelain"], text=True)
    assert head == pin["state"]["revision"], pin["identity"]
    assert dependency["state"]["checkoutState"]["revision"] == head, pin["identity"]
    assert not status, f"Dirty dependency: {pin['identity']}"
print(json.dumps({"pins": len(pins), "lockfileSHA256": hashlib.sha256(lock.read_bytes()).hexdigest(), "pass": True}))
