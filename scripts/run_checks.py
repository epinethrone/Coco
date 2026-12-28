#!/usr/bin/env python3
"""Every check that needs no Xcode. Install requirements first; see CONTRIBUTING.md."""
import os
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parent.parent
CONTRACT = ROOT / "contracts/personalization/v1"
UNIT = [sys.executable, "-m", "unittest"]
CHECKS = (
    ("privacy", [sys.executable, "scripts/check_privacy.py"], ROOT),
    ("source rules", [sys.executable, "scripts/verify_hermes.py", "--static-only"], ROOT),
    ("script tests", UNIT + ["discover", "-s", "scripts"], ROOT),
    ("host", UNIT + ["discover", "-s", "host/personalization"], ROOT),
    ("personalization", UNIT + ["discover", "-s", "personalization/tests"], ROOT),
    ("ideas", UNIT + ["discover", "-s", "personalization"], ROOT),
    ("contract", UNIT + ["test_contract", "test_execution"], CONTRACT),
)


def main():
    env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1", PYTHONPATH=os.pathsep.join(
        map(str, (ROOT, ROOT / "host/personalization", ROOT / "personalization"))))
    brew = "/opt/homebrew/opt/openssl@3/bin"  # macOS ships LibreSSL, which lacks Ed25519
    if os.path.isdir(brew):
        env["PATH"] = brew + os.pathsep + env["PATH"]
    failed = []
    for name, command, folder in CHECKS:
        result = subprocess.run(command, cwd=folder, env=env, capture_output=True, text=True)
        output = (result.stdout + result.stderr).strip().splitlines()
        ran = next((line for line in reversed(output) if line.startswith("Ran ")), "")
        ok = result.returncode == 0 and not ran.startswith("Ran 0 ")
        print("%-16s %s %s" % (name, "ok" if ok else "FAILED", ran), flush=True)
        if not ok:
            failed.append(name)
            print("\n".join(output[-40:]))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
