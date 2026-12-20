"""Exercise the local upgrade on two verified packages in disposable storage."""
import hashlib
import importlib.util
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("installer", ROOT / "Scripts/install-local.py")
install = importlib.util.module_from_spec(spec)
spec.loader.exec_module(install)


def check(scratch, receipt, previous):
    # Leave the real installer CLI and process guard intact. Substitute only
    # isolated paths and the process lookup for this copy in this interpreter.
    install.TARGET = scratch / "Applications/Open Scribe.app"
    install.LANDING = scratch / "receipts"
    install.BACKUPS = scratch / "backups"
    install.TARGET.parent.mkdir()
    run = install.LANDING / receipt.name
    run.mkdir(parents=True)
    for name in ("Open Scribe.zip", "SHA256SUMS", "result", "revision"):
        shutil.copyfile(receipt / name, run / name)
    for archive, folder in [(previous, scratch / "old"), (run / "Open Scribe.zip", scratch / "new")]:
        install.run("ditto", "-x", "-k", archive, folder)
    original = scratch / "old" / install.TARGET.name
    expected = scratch / "new" / install.TARGET.name
    install.run("ditto", original, install.TARGET)
    old = install.verify(original)
    new = install.verify(expected, os.environ["OPEN_SCRIBE_SIGN_ID"])
    install.require(old < new, "Need an older app for this check.")

    def unchanged(app=original):
        install.run("diff", "-qr", app, install.TARGET)
        if list(install.BACKUPS.rglob("*.app")):
            raise RuntimeError("A runnable staging bundle was left behind.")

    def attempt(*, apply=False, refusal=None):
        args = ["install-local.py", str(run)] + (["--install"] if apply else [])
        with patch.object(sys, "argv", args):
            try:
                install.main()
            except SystemExit as error:
                if refusal is None or refusal not in str(error):
                    raise
                print("REFUSED", refusal)
            else:
                if refusal:
                    raise RuntimeError("Expected refusal: " + refusal)

    attempt()
    unchanged()
    for name, reason in [("result", "Missing verification"), ("revision", "Revision mismatch"),
                         ("SHA256SUMS", "Package changed")]:
        (run / name).write_text("stale\n")
        attempt(apply=True, refusal=reason)
        shutil.copyfile(receipt / name, run / name)
        unchanged()
    with patch.dict(os.environ, OPEN_SCRIBE_SIGN_ID="invalid"):
        attempt(apply=True, refusal="Set OPEN_SCRIBE_SIGN_ID")
    with patch.dict(os.environ, OPEN_SCRIBE_SIGN_ID="0" * 40):
        try:
            attempt(apply=True)
        except subprocess.CalledProcessError as error:
            if error.cmd[0] != "codesign" or "-R" not in error.cmd:
                raise
            print("REFUSED nonmatching certificate by codesign")
        else:
            raise RuntimeError("Wrong certificate accepted.")
    unchanged()
    requirement = install.requirement
    with patch.object(install, "requirement", lambda app: "simulated changed requirement"
                      if app == install.TARGET else requirement(app)):
        attempt(apply=True, refusal="signing requirement would change")
    unchanged()
    with tempfile.TemporaryDirectory(dir=scratch) as folder:
        legacy = Path(folder) / original.name
        install.run("ditto", original, legacy)
        install.run("codesign", "--force", "--sign", "-", legacy)
        install.require(requirement(legacy).startswith("designated => cdhash "), "Unexpected ad hoc requirement.")
        print("Recognized ad hoc requirement on disposable copy")
    with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 0)):
        try:
            install.stopped()
        except SystemExit as error:
            if "is running" not in str(error):
                raise
        else:
            raise RuntimeError("Running process accepted.")

    verify = install.verify

    def fail_after_exchange(path, signer=None):
        build = verify(path, signer)
        if path == install.TARGET and build == new:
            raise SystemExit("Injected post-swap failure")
        return build

    with patch.object(install, "stopped") as stopped:
        with patch.object(install, "verify", fail_after_exchange):
            attempt(apply=True, refusal="Injected post-swap failure")
        unchanged()
        if stopped.call_count != 2:
            raise RuntimeError("Missing process check around staging.")
        attempt(apply=True)
        unchanged(expected)
        attempt(apply=True, refusal="Use a higher build")
        unchanged(expected)
    rollbacks = list(install.BACKUPS.glob("*/Rollback.zip"))
    if not rollbacks:
        raise RuntimeError("Missing rollback archive.")
    for i, backup in enumerate(rollbacks):
        digest = hashlib.sha256(backup.read_bytes()).hexdigest()
        install.require((backup.parent / "SHA256SUMS").read_text().strip() == digest + "  Rollback.zip",
                        "Bad rollback digest.")
        restore = scratch / f"rollback-{i}"
        install.run("ditto", "-x", "-k", backup, restore)
        restored = restore / original.name
        install.require(install.verify(restored) == old, "Bad restored build.")
        install.run("diff", "-qr", original, restored)
    print(f"INSTALL CHECK PASSED · isolated {old} → {new}, refusals, forced restore and verified rollback")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir=Path.cwd(), suffix=".noindex") as folder:
        check(Path(folder).resolve(), Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve())
