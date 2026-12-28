"""Collect/sign native dependencies *before* PyInstaller embeds them in the root worker."""
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys

from PyInstaller import __main__ as pyinstaller
from PyInstaller.building import api

ROOT = Path(__file__).resolve().parents[2]
WORK = ROOT / "build" / "service"
RUNTIME = WORK / "WorkerRuntime"
NAME = "AgenticFanControlWorker"
REQUIREMENT = ('=anchor apple generic and certificate leaf[subject.OU] = "4356B4HF9R" '
               'and certificate leaf[field.1.2.840.113635.100.6.1.13] exists')


def build(mode):
    if mode == "collect":
        RUNTIME.mkdir(parents=True)
    elif mode != "embed":
        raise ValueError("expected collect or embed")
    original = api.process_collected_binary
    used = set()

    def native(source, destination, **options):
        # Run PyInstaller's dependency rewriting and architecture selection first.
        processed = Path(original(source, destination, **options))
        entry = hashlib.sha256(destination.encode()).hexdigest()
        used.add(entry)
        if mode == "collect":
            shutil.copy2(processed, RUNTIME / entry)
            return str(processed)
        signed = WORK / "signed" / "WorkerRuntime" / entry
        subprocess.run(["codesign", "--verify", "--strict", "-R", REQUIREMENT, signed], check=True)
        subprocess.run(["lipo", signed, "-verify_arch", "arm64"], check=True)
        return str(signed)

    api.process_collected_binary = native
    try:
        os.environ["PYINSTALLER_CONFIG_DIR"] = str(WORK / mode / "cache")
        pyinstaller.run(["--onefile", "--clean", "--noconfirm", "--name", NAME,
                         "--target-arch", "arm64", "--specpath", str(WORK / mode / "spec"),
                         "--workpath", str(WORK / mode / "build"), "--distpath", str(WORK / mode),
                         "--paths", str(ROOT), str(ROOT / "packaging/macos/service_launcher.py")])
    finally:
        api.process_collected_binary = original
    if not used or used != {p.name for p in RUNTIME.iterdir()}:
        raise RuntimeError("Worker dependency set changed between passes")


if __name__ == "__main__":
    build(sys.argv[1])
