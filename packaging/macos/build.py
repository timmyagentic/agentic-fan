#!/usr/bin/env python3
"""Build and verify a real Apple Silicon app/DMG on macOS (never cross-compile)."""
from __future__ import annotations

import argparse
from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import runpy
import shutil
import struct
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]


def run(*args, **kwargs):
    return subprocess.run([str(arg) for arg in args], check=True, **kwargs)


def verify_python_target(library):
    # PyInstaller embeds this exact library in both the CLI and the root worker.
    # Changing MACOSX_DEPLOYMENT_TARGET cannot lower a prebuilt dylib's minimum.
    result = run("xcrun", "vtool", "-arch", "arm64", "-show-build", library,
                 capture_output=True, text=True)
    targets = re.findall(r"^\s*minos\s+([\d.]+)\s*$", result.stdout, re.MULTILINE)
    if not targets or any(tuple(map(int, t.split("."))) > (15, 0, 0) for t in targets):
        raise RuntimeError(f"Embedded Python must support macOS 15.0 (found {', '.join(targets) or 'unknown'}). "
                           "Use a compatible arm64 Python distribution before packaging.")
    return targets[0]


def hook_smoke(executable: Path, directory: Path, env):
    with tempfile.TemporaryDirectory(prefix='hook-smoke-', dir=directory) as temporary:
        _hook_smoke(executable, Path(temporary), env)
    print('AGENTICFAN_HOOK_SMOKE_OK')


def _hook_smoke(executable: Path, directory: Path, env):
    config = directory / 'hook-check/rules.json'
    def command(action, *arguments, source=None):
        result = run(executable, '--demo', 'hook', action, '--config', config, *arguments,
                     input=source, cwd=directory, env=env, capture_output=True, text=True, timeout=15)
        message = json.loads(result.stdout)
        assert message['ok'] and message['simulated']
        return message['data']
    document = command('show')
    assert not config.parent.exists(), 'Hook discovery must not initialize files'
    command('validate', '--stdin', source=document['script']['content'])
    receipt = command('apply', '--stdin', '--if-revision', document['script']['revision'],
                      '--if-rules-revision', document['settings']['rules_revision'], source=document['script']['content'])
    assert receipt['script_saved'] and not receipt['document']['settings']['enabled']
    assert command('validate')['valid']
    state = command('status')
    assert state['script']['revision'] == receipt['script_saved_revision']
    assert not state['settings']['rules_enabled'] and 'content' not in state['script']
    # The frozen runtime must supply its own AST checker; this interpreter is never run.
    interpreter = directory / 'syntax-check/python3'
    interpreter.parent.mkdir()
    interpreter.write_text('#!/bin/sh\nexit 91\n'); interpreter.chmod(0o700)
    assert command('validate', '--stdin', source=f'#!{interpreter}\npass\n')['syntax']['status'] == 'passed'


def curve_smoke(executable: Path, directory: Path, env):
    with tempfile.TemporaryDirectory(prefix='curve-smoke-', dir=directory) as temporary:
        root = Path(temporary)
        config = root / 'rules.json'
        document = {'version': 1, 'enabled': True, 'fan': 0, 'mode': 'curve',
                    'curve': {'sensor_group': 'cpu', 'ramp_rpm_per_second': 200,
                              'nodes': [{'temperature_celsius': 60, 'target_rpm': 1200},
                                        {'temperature_celsius': 100, 'target_rpm': 4500}]},
                    'rules': [{'id': 'cpu-hot', 'enabled': True, 'sensor_group': 'cpu',
                               'trigger_celsius': 99, 'release_celsius': 95, 'release_seconds': 5, 'target_rpm': 'max'}]}
        isolated = dict(env, AGENTICFAN_DEMO_DIR=str(root / 'runtime'), AGENTICFAN_RULES_PATH=str(config))
        run(executable, '--demo', 'rules', 'apply', '--stdin', input=json.dumps(document),
            env=isolated, cwd=directory, capture_output=True, text=True, timeout=15)
        # Keep the same session alive until the final target is acknowledged.
        # Fixed sample counts race with asynchronous feedback in a frozen runtime.
        state_file = config.with_name(config.name + '.state.json')
        command = [str(executable), '--demo', 'rules', 'run', '--parent-watch']
        with tempfile.TemporaryFile(mode='w+') as events, tempfile.TemporaryFile(mode='w+') as errors, \
                subprocess.Popen(command, cwd=directory, env=isolated, stdin=subprocess.PIPE,
                                 stdout=events, stderr=errors, text=True) as process:
            try:
                deadline = time.monotonic() + 15
                confirmed = False
                live = {}
                while process.poll() is None and time.monotonic() < deadline:
                    try:
                        live = json.loads(state_file.read_text())
                    except FileNotFoundError:
                        time.sleep(.05)
                        continue
                    feedback = live.get('control_feedback') or {}
                    if (live.get('running') and live.get('simulated') and live.get('desired_rpm') == 1200
                            and live.get('control_confirmed') and feedback.get('target_rpm') == 1200
                            and feedback.get('pending_update') is False):
                        confirmed = True
                        break
                    time.sleep(.05)
                # EOF requests graceful automatic-mode restoration, even on timeout.
                process.communicate(timeout=5)
            finally:
                if process.poll() is None:
                    process.kill()
                    process.wait()
            errors.seek(0)
            assert process.returncode == 0, errors.read()
            events.seek(0)
            messages = [json.loads(line) for line in events]
        assert messages and all(m['ok'] and m['simulated'] for m in messages)
        frames = [m['data'] for m in messages if m.get('event') == 'sample']
        samples = [f['rules'] for f in frames]
        targets = [s['desired_rpm'] for s in samples]
        assert targets[0] == 1800 and targets[-1] == 1200 and len(set(targets)) > 2
        # The nominal sampling interval is one second; the real interval can
        # differ on a busy machine. Check RPM/second against the timestamps
        # taken before evaluation, retaining the two-second catch-up cap.
        times = [datetime.fromisoformat(f['sensors'][0]['sampled_at']) for f in frames]
        rate = document['curve']['ramp_rpm_per_second']
        for i in range(1, len(targets)):
            dt = (times[i] - times[i-1]).total_seconds()
            assert 0 < dt and abs(targets[i] - targets[i-1]) <= rate * min(2, dt + .05) + 1, (targets, times)
        assert any(s['control_feedback']['status'] == 'tracking' and s['control_feedback']['pending_update']
                   and not s['control_confirmed'] for s in samples if s.get('control_feedback'))
        assert messages[-1]['event'] == 'rules_finished' and messages[-1]['data']['automatic_mode_verified'], messages[-1]
        stopped = json.loads(state_file.read_text())
        assert not stopped['running'] and stopped['automatic_mode_verified'] and not stopped['control_active'], stopped
        assert not stopped['control_confirmed'] and stopped['control_feedback']['status'] == 'stopped', stopped
        assert json.loads((root / 'runtime/state.json').read_text())['F0Md'] == '00'
        assert confirmed, f'Final target not confirmed within 15s: {live}'
        last = samples[-1]
        assert last['control_confirmed'] and last['control_feedback']['target_rpm'] == 1200, last
        assert not last['control_feedback']['pending_update'], last
    print('AGENTICFAN_CURVE_SMOKE_OK')


def smoke(executable: Path, directory: Path, gui=True):
    """Exercise the bundled runtime outside the checkout, without system Python."""
    env = dict(os.environ, AGENTICFAN_DEMO_DIR=str(directory / "demo"),
               AGENTICFAN_RULES_PATH=str(directory / "demo/rules.json"), PATH="/usr/bin:/bin:/usr/sbin:/sbin")
    for key in ("PYTHONPATH", "PYTHONHOME", "VIRTUAL_ENV"):
        env.pop(key, None)
    run(executable.parent / "AgenticFanService", "--verify-worker", cwd=directory, env=env, timeout=15)
    service = json.loads(run(executable.parent / "AgenticFanControlWorker", "--service-info", cwd=directory, env=env, capture_output=True, text=True, timeout=20).stdout)
    assert service["protocol"] == 3
    for arguments in (
        ["schema"], ["--demo", "snapshot"],
        ["--demo", "fans", "set", "--fan", "all", "--rpm", "3000", "--duration", "1"],
    ):
        result = run(executable, *arguments, cwd=directory, env=env, capture_output=True, text=True, timeout=30)
        messages = [json.loads(line) for line in result.stdout.splitlines()]
        if not messages or not all(message["ok"] for message in messages):
            raise RuntimeError(f"Packaged CLI failed: {result.stdout}")
        if "set" in arguments and not messages[-1]["data"].get("automatic_mode_verified"):
            raise RuntimeError("Packaged guardian did not confirm restoration")
        if "--demo" in arguments and not all(message["simulated"] for message in messages):
            raise RuntimeError("Packaged smoke test was not explicitly simulated")
    hook_smoke(executable, directory, env)
    curve_smoke(executable, directory, env)
    # Exercise rejection and presentation in the frozen app as well as source tests.
    # This file belongs exclusively to the explicitly simulated transport above.
    state_path = directory / "demo" / "state.json"
    state = json.loads(state_path.read_text())
    state["TCDX"] = struct.pack("<f", -9200.0).hex()
    state["Tg0D"] = struct.pack("<f", 115.6).hex()
    state_path.write_text(json.dumps(state))
    diagnostic = run(executable, "--demo", "doctor", cwd=directory, env=env, capture_output=True, text=True, timeout=30)
    message = json.loads(diagnostic.stdout)
    report = message["data"]
    if (message["schema_version"] != 2 or not message["simulated"] or report["status"] != "limited" or
            report["valid_sensor_count"] != 2 or report["sensor_summary"]["invalid"] != 1 or
            not any(row["raw_value"] == -9200 and row["value"] is None for row in report["sensor_issues"])):
        raise RuntimeError("Packaged app failed temperature-quality regression")
    if gui:
        for operation in ("status", "enable", "disable"):
            login = run(executable.parent / "AgenticFanUI", "--demo", "--login-item", operation,
                        cwd=directory, env=env, capture_output=True, text=True, timeout=30)
            report = json.loads(login.stdout)
            if not report["simulated"] or report["enabled"] or report["error"]:
                raise RuntimeError("Demo login item command was not isolated")
        run(executable, "--gui", "--demo", "--gui-smoke-test", cwd=directory, env=env, timeout=30)
        # Also exercise the exact native entry selected by LaunchServices/Finder.
        run(executable.parent / "AgenticFanUI", "--demo", "--smoke", cwd=directory, env=env, timeout=30)
        startup = run(executable.parent / "AgenticFanUI", "--demo", "--startup-smoke",
                      cwd=directory, env=env, capture_output=True, text=True, timeout=30)
        if "AGENTICFAN_STARTUP_SMOKE_OK" not in startup.stdout:
            raise RuntimeError(f"Native menu-bar startup failed: {startup.stdout}\n{startup.stderr}")


SERVICE_PLIST = 'io.github.timmyagentic.agenticfan.control.plist'


def bundle_service(app, work, identity, env, signed_worker=None):
    """Keep the user CLI fast; bundle a dedicated one-file worker for root."""
    macos = app / 'Contents/MacOS'
    worker = macos / 'AgenticFanControlWorker'
    signing = ['--options', 'runtime', '--timestamp'] if identity else []
    if signed_worker:
        shutil.copy2(signed_worker, worker)
        run('codesign', '--verify', '--strict', '-R',
            '=anchor apple generic and certificate leaf[subject.OU] = "4356B4HF9R" '
            'and identifier "io.github.timmyagentic.agenticfan.worker"', worker)
        run(worker, '--service-info')
    else:
        run(sys.executable, '-m', 'PyInstaller', '--onefile', '--clean', '--noconfirm',
            '--name', 'AgenticFanControlWorker', '--target-arch', 'arm64',
            '--specpath', work / 'service-spec', '--workpath', work / 'service-build',
            '--distpath', work / 'service-product', '--paths', ROOT,
            *(['--codesign-identity', identity] if identity else []),
            ROOT / 'packaging/macos/service_launcher.py', cwd=ROOT, env=env)
        shutil.copy2(work / 'service-product' / worker.name, worker)
        run('codesign', '--force', '--sign', identity or '-', *signing, worker)
    digest = hashlib.sha256(worker.read_bytes()).hexdigest()
    bootstrap = macos / 'AgenticFanService'
    run('xcrun', 'clang', '-O2', '-Wall', '-Werror', '-Wno-deprecated-declarations',
        '-target', 'arm64-apple-macos15.0', f'-DWORKER_SHA256="{digest}"',
        ROOT / 'native/ServiceBootstrap.c', '-o', bootstrap)
    run('codesign', '--force', '--sign', identity or '-', *signing, bootstrap)
    definitions = app / 'Contents/Library/LaunchDaemons'
    definitions.mkdir(parents=True, exist_ok=True)
    shutil.copy2(ROOT / 'packaging/macos' / SERVICE_PLIST, definitions / SERVICE_PLIST)
    run(bootstrap, '--verify-worker')
    return digest


def notarize(path: Path, profile: str):
    run("xcrun", "notarytool", "submit", path, "--keychain-profile", profile, "--wait")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=ROOT / "dist" / "macos")
    parser.add_argument("--identity", help="Installed Developer ID Application signing identity")
    parser.add_argument("--notary-profile", help="Existing notarytool keychain profile; requires --identity")
    parser.add_argument("--central-worker", type=Path, help="Use a centrally signed worker and stage the app only")
    args = parser.parse_args(argv)
    if args.central_worker and (args.identity or args.notary_profile):
        parser.error("Central and local signing modes are mutually exclusive")
    if sys.platform != "darwin" or platform.machine() != "arm64":
        parser.error("DMG builds require an Apple Silicon Mac running macOS 15 or later; Linux cannot produce this artifact.")
    if int(platform.mac_ver()[0].split(".")[0]) < 15:
        parser.error("This build targets macOS 15 or later.")
    if args.notary_profile and not args.identity:
        parser.error("--notary-profile requires --identity")
    for tool in ("hdiutil", "codesign", "ditto", "xcrun"):
        if not shutil.which(tool):
            parser.error(f"Required macOS build tool is missing: {tool}")
    import PyInstaller
    from PyInstaller.depend.bindepend import get_python_library_path
    python_minos = verify_python_target(get_python_library_path())

    version = runpy.run_path(str(ROOT / "agenticfan" / "__init__.py"))["__version__"]
    flavor = "" if args.notary_profile else "-signed-unnotarized" if args.identity else "-dev"
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    dmg = output / f"AgenticFan-{version}-arm64{flavor}.dmg"
    if dmg.exists():
        parser.error(f"Output already exists; choose a clean --output directory: {dmg}")
    with tempfile.TemporaryDirectory(prefix="agenticfan-build-") as temporary:
        work = Path(temporary).resolve()
        from build_native import build as build_native
        native = build_native(work / "AgenticFanUI")
        products = work / "products"
        env = dict(os.environ)
        env["PYINSTALLER_CONFIG_DIR"] = str(work / "pyinstaller-cache")
        env.pop("AGENTICFAN_CODESIGN_IDENTITY", None)
        if args.identity:
            env["AGENTICFAN_CODESIGN_IDENTITY"] = args.identity
        run(sys.executable, "-m", "PyInstaller", "--clean", "--noconfirm",
            "--distpath", products, "--workpath", work / "build", ROOT / "packaging/macos/agenticfan.spec",
            cwd=ROOT, env=env)
        app = products / "AgenticFan.app"
        executable = app / "Contents/MacOS/agenticfan"
        if not executable.is_file():
            raise RuntimeError("PyInstaller did not produce the expected application bundle")
        shutil.copy2(native, app / "Contents/MacOS/AgenticFanUI")
        (app / "Contents/Resources").mkdir(exist_ok=True)
        shutil.copy2(ROOT / "LICENSE", app / "Contents/Resources/LICENSE")
        # The OS must register the actual Cocoa executable, not an exec() trampoline.
        # Otherwise modern macOS rejects the status-item scene after Finder launch.
        info_path = app / "Contents/Info.plist"
        info = plistlib.loads(info_path.read_bytes())
        info['CFBundleExecutable'] = 'AgenticFanUI'
        info['AgenticFanDevelopmentService'] = not bool(args.notary_profile or args.central_worker)
        info['AgenticFanServiceBuild'] = bundle_service(app, work, args.identity, env, args.central_worker)
        info_path.write_bytes(plistlib.dumps(info))
        signing = ["--options", "runtime", "--timestamp"] if args.identity else []
        run("codesign", "--force", "--sign", args.identity or "-", *signing, executable)
        run("codesign", "--force", "--sign", args.identity or "-", *signing, app / "Contents/MacOS/AgenticFanUI")
        run("codesign", "--force", "--sign", args.identity or "-", *signing, app)
        run("codesign", "--verify", "--deep", "--strict", app)
        smoke(executable, work)
        if args.central_worker:
            run("ditto", app, output / "AgenticFan.app")
            return 0
        if args.notary_profile:
            archive = work / "AgenticFan.zip"
            run("ditto", "-c", "-k", "--keepParent", app, archive)
            notarize(archive, args.notary_profile)
            run("xcrun", "stapler", "staple", app)
            run("xcrun", "stapler", "validate", app)

        staging = work / "image"
        staging.mkdir()
        shutil.copy2(ROOT / "LICENSE", staging / "LICENSE")
        run("ditto", app, staging / "AgenticFan.app")
        (staging / "Applications").symlink_to("/Applications", target_is_directory=True)
        staged_dmg = work / dmg.name
        run("hdiutil", "create", "-volname", "AgenticFan", "-srcfolder", staging,
            "-format", "UDZO", "-fs", "HFS+", staged_dmg)
        if args.identity:
            run("codesign", "--sign", args.identity, "--timestamp", staged_dmg)
        if args.notary_profile:
            notarize(staged_dmg, args.notary_profile)
            run("xcrun", "stapler", "staple", staged_dmg)
            run("xcrun", "stapler", "validate", staged_dmg)
        run("hdiutil", "verify", staged_dmg)
        mount = work / "mounted"
        mount.mkdir()
        attachment = run("hdiutil", "attach", staged_dmg, "-readonly", "-nobrowse",
                         "-mountpoint", mount, "-plist", capture_output=True)
        try:
            info = plistlib.loads(attachment.stdout)
            if not any(entity.get("mount-point") and Path(entity["mount-point"]).resolve() == mount
                       for entity in info["system-entities"]):
                raise RuntimeError("DMG did not mount at the expected path")
            if not (mount / "Applications").is_symlink() or os.readlink(mount / "Applications") != "/Applications":
                raise RuntimeError("DMG is missing the Applications installation link")
            for notice in (mount / "LICENSE", mount / "AgenticFan.app/Contents/Resources/LICENSE"):
                if notice.read_bytes() != (ROOT / "LICENSE").read_bytes():
                    raise RuntimeError("Packaged project license does not match source")
            run("codesign", "--verify", "--deep", "--strict", mount / "AgenticFan.app")
            smoke(mount / "AgenticFan.app/Contents/MacOS/agenticfan", work)
        finally:
            run("hdiutil", "detach", mount)
        shutil.copy2(staged_dmg, dmg)
    digest = hashlib.sha256(dmg.read_bytes()).hexdigest()
    dmg.with_suffix(".dmg.sha256").write_text(f"{digest}  {dmg.name}\n")
    metadata = {
        "artifact": dmg.name, "version": version, "architecture": "arm64", "minimum_macos": "15.0",
        "python": platform.python_version(), "python_minimum_macos": python_minos, "pyinstaller": PyInstaller.__version__,
        "signing": "developer_id" if args.identity else "ad_hoc", "notarized": bool(args.notary_profile),
        "verified": ["bundled_service_digest", "isolated_service_entry", "project_license", "codesign", "hdiutil", "mounted_app", "bundled_cli", "hook_file_workflow", "temperature_curve_workflow", "demo_guardian", "demo_gui", "demo_temperature_quality", "demo_menu_bar_startup"],
        "hardware_verified": False, "sha256": digest,
    }
    dmg.with_suffix(".build.json").write_text(json.dumps(metadata, indent=2) + "\n")
    shutil.copy2(ROOT / "scripts/install-macos.sh", output / "install-macos.sh")
    shutil.copy2(ROOT / "INSTALL.md", output / "INSTALL.md")
    shutil.copy2(ROOT / "LICENSE", output / "LICENSE")
    print(dmg)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
