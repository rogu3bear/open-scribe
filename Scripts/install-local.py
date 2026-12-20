#!/usr/bin/env python3
"""Preview or atomically upgrade the installed Studio app from a local verification run."""
import argparse
import ctypes
import fcntl
import hashlib
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
TARGET = Path("/Applications/Open Scribe.app")
LANDING = ROOT / ".build/landing"
BACKUPS = Path.home() / "Library/Application Support/Open Scribe Backups"
BUNDLE = "app.open-scribe.studio"


def run(*args):
    subprocess.run(args, check=True)


def require(condition, explanation):
    if not condition:
        raise SystemExit(explanation)


def stopped():
    require(subprocess.run(["pgrep", "-x", "OpenScribe"], stdout=subprocess.DEVNULL).returncode == 1,
            "Open Scribe is running. Finish work and quit before installing.")


def verified_revision(receipt):
    head = subprocess.check_output(["git", "-C", ROOT, "show", "-s", "--format=%H %T", "HEAD"], text=True).strip()
    revision = head.split()[0]
    require((receipt / "result").read_text().strip() == f"PASS {revision}", "Missing verification for this commit.")
    require((receipt / "revision").read_text().strip() == head, "Revision mismatch.")
    require(not subprocess.check_output(["git", "-C", ROOT, "status", "--porcelain"]), "Expected a clean checkout.")
    return revision


def requirement(app):
    output = subprocess.check_output(["codesign", "-d", "-r-", app], text=True, stderr=subprocess.STDOUT)
    for line in output.splitlines():
        # codesign comments out the implicit cdhash requirement of ad hoc apps.
        if line.removeprefix("# ").startswith("designated =>"):
            return line.removeprefix("# ")
    raise SystemExit("Missing signing requirement.")


def verify(app, signer=None):
    require(app.is_dir() and not app.is_symlink(), "Expected an installed app directory.")
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    require(info["CFBundleIdentifier"] == BUNDLE and info["CFBundleExecutable"] == "OpenScribe",
            "Wrong application identity.")
    args = ["codesign", "--verify", "--strict", "--deep"]
    if signer:
        args += ["-R", f'=anchor apple generic and certificate leaf = H"{signer}"']
    run(*args, app)
    return int(info["CFBundleVersion"])


def exchange(source, target):
    # macOS RENAME_SWAP on one volume. Both bundles survive any interrupted swap.
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.renamex_np(os.fsencode(source), os.fsencode(target), 2):
        raise OSError(ctypes.get_errno(), "Application exchange failed")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run", type=Path, help="Passing Scripts/verify.sh directory for the checked-out commit")
    parser.add_argument("--install", action="store_true", help="Apply after checking the archive. Default is preview.")
    args = parser.parse_args()
    signer = os.environ.get("OPEN_SCRIBE_SIGN_ID", "")
    require(re.fullmatch("[0-9A-Fa-f]{40}", signer), "Set OPEN_SCRIBE_SIGN_ID to the signing identity fingerprint.")
    receipt = args.run.resolve()
    require(receipt.parent == LANDING, "Unexpected verification directory.")
    revision = verified_revision(receipt)
    archive = receipt / TARGET.with_suffix(".zip").name
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    require((receipt / "SHA256SUMS").read_text().strip() == f"{digest}  {archive.name}", "Package changed.")
    BACKUPS.mkdir(parents=True, exist_ok=True, mode=0o700)
    with (TARGET.parent / ".open-scribe-local-install.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        old = verify(TARGET)
        stage = Path(tempfile.mkdtemp(prefix=f"before-upgrade-{old}-", suffix=".noindex", dir=BACKUPS))
        new = stage / TARGET.name
        try:
            run("ditto", "-x", "-k", archive, stage)
            build = verify(new, signer)
            require(build > old, "Use a higher build number for an upgrade.")
            previous = requirement(TARGET)
            require(previous.startswith("designated => cdhash ") or previous == requirement(new),
                    "The installed signing requirement would change.")
            print(f"Verified build {old} → {build} from {revision} ({digest})")
            if not args.install:
                print("Preview complete. Installed app unchanged.")
                shutil.rmtree(stage)
                return
            stopped()
            rollback = stage / "Rollback.zip"
            run("ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", TARGET, rollback)
            check = stage / "restore"
            run("ditto", "-x", "-k", rollback, check)
            restored = check / TARGET.name
            require(verify(restored) == old, "Rollback build mismatch.")
            run("diff", "-qr", TARGET, restored)
            shutil.rmtree(check)
            (stage / "SHA256SUMS").write_text(hashlib.sha256(rollback.read_bytes()).hexdigest() + "  Rollback.zip\n")
            (stage / "upgrade.txt").write_text(f"{revision} {digest} {old} -> {build}\n")
            print("Verified rollback", rollback, flush=True)
            require(verified_revision(receipt) == revision, "Checked-out revision changed.")
            require(hashlib.sha256(archive.read_bytes()).hexdigest() == digest, "Package changed.")
            stopped()
        except BaseException:
            # The installed app has not moved. Retire only this run's staging copy.
            shutil.rmtree(stage, ignore_errors=True)
            raise
        exchange(new, TARGET)
        try:
            require(verify(TARGET, signer) == build, "Installed build mismatch.")
            require(verify(new) == old, "Previous build changed.")
        except BaseException:
            exchange(new, TARGET)
            require(verify(TARGET) == old, "Could not verify restored installation.")
            shutil.rmtree(new)
            raise
        shutil.rmtree(new)
        print("Installed", TARGET, "build", build)


if __name__ == "__main__":
    main()
