"""Future execution helper. Reads the selected worktree; never builds."""
import pathlib
import sys

sys.dont_write_bytecode = True
root = pathlib.Path(sys.argv[1]).resolve(strict=True)
sys.path.insert(0, str(root / "frontend-ios" / "scripts"))
import dev_simulator

raise SystemExit(0 if dev_simulator.audited_pins_match() else 1)
