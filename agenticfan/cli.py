from __future__ import annotations

import argparse
import json
import math
import os
from pathlib import Path
import platform
import signal
import subprocess
import sys
import time

from . import __version__
from .errors import AgenticFanError, invalid
from .guardian import validate_duration
from .hardware import native_hardware
from .manifest import MANIFEST
from .launch import guardian_command
from .protocol import emit, failure, success
from .runtime import lock, runtime_directory
from .temperatures import sensor_report


class Parser(argparse.ArgumentParser):
    def error(self, message):
        raise invalid(message)


def parser():
    root = Parser(description="Local JSON-first Mac sensor monitoring and bounded fan control. Global options precede commands.",
                  epilog="Launch the desktop window separately with --gui (optionally --demo).")
    root.add_argument("--version", action="version", version=__version__)
    root.add_argument("--demo", action="store_true", help="use explicit synthetic hardware")
    commands = root.add_subparsers(dest="command", required=True)
    commands.add_parser("schema", help="print the machine-readable command contract")
    commands.add_parser("capabilities", help="inspect available hardware interfaces")
    commands.add_parser("doctor", help="produce read-only installation and hardware diagnostics")
    helper = commands.add_parser("helper", help="install, inspect or remove the local privileged helper")
    helper.add_argument("helper_action", choices=("install", "status", "uninstall", "reconcile", "prepare-update", "resume-update"))
    agent = commands.add_parser("agent", help="install the user-local CLI and Agent skill")
    integration = agent.add_subparsers(dest="agent_action", required=True)
    for action in ("status", "install"):
        install = integration.add_parser(action, help="check or configure Codex and Claude Code files")
        install.add_argument("--target", choices=("codex", "claude", "both"), default="codex")
        install.add_argument("--user-root", type=Path, default=Path.home(), help="user directory (defaults to the current home)")
    analysis = integration.add_parser("analyze", help="observe a bounded load, without changing fan settings")
    report = integration.add_parser("report", help="read the last explicitly shared load analysis")
    for cmd in (analysis, report):
        cmd.add_argument("--config", type=Path, help="rules location for the optional local report")
    analysis.add_argument("--share", action="store_true", help="replace the last local analysis for the app")
    analysis.add_argument("--seconds", type=int, default=60, help="1–300 seconds")
    from .rules import GROUPS as rule_groups
    analysis.add_argument("--sensor-group", choices=sorted(rule_groups), default="cpu")
    sensors = commands.add_parser("sensors", help="read raw temperature sensors")
    sensors.add_argument("--source", choices=("all", "smc", "iohid"), default="all")
    from .sensor_labels import GROUPS
    sensors.add_argument("--group", choices=("all", *GROUPS), default="all", help="filter identified component groups")
    commands.add_parser("snapshot", help="read temperatures and fan state")
    watch = commands.add_parser("watch", help="stream snapshots as NDJSON")
    watch.add_argument("--interval", type=float, default=1, help="seconds between samples (0.2..3600)")
    watch.add_argument("--count", type=int, help="stop after this many samples")
    fans = commands.add_parser("fans", help="inspect or control fans")
    actions = fans.add_subparsers(dest="action")
    actions.add_parser("list", help="read fan state (default)")
    set_fan = actions.add_parser("set", help="hold fixed RPM for a bounded foreground session, then restore auto")
    auto = actions.add_parser("auto", help="restore automatic control, including during a live session")
    for command in (set_fan, auto):
        command.add_argument("--fan", action="append", required=True, help="zero-based ID; repeat for several fans, or use all")
        command.add_argument("--experimental-ftst", action="store_true", help="explicitly enable unverified global Ftst protocol")
    set_fan.add_argument("--rpm", type=int, required=True)
    set_fan.add_argument("--duration", type=float, required=True, help="session duration in seconds (1..3600)")
    rules = commands.add_parser("rules", help="inspect, validate, edit and run local temperature rules")
    rule_actions = rules.add_subparsers(dest="rules_action", required=True)
    for name in ("show", "validate", "apply", "enable", "disable", "status", "run", "preview", "propose", "proposal", "history", "undo"):
        command = rule_actions.add_parser(name)
        command.add_argument("--config", type=Path, help="rules destination (default: AGENTICFAN_RULES_PATH or ~/Library/Application Support/AgenticFan/rules.json)")
        if name in ("apply", "enable", "disable", "undo"):
            command.add_argument("--wait", type=float, default=0, help="wait up to 10 seconds for the runner to load this exact generation")
            command.add_argument("--if-revision", required=name == "undo", help="reject instead of overwriting an externally edited revision")
        if name == "apply":
            command.add_argument("--checked", action="store_true", help="require a compatible curve, live runner and service")
        if name == "undo":
            command.add_argument("--entry", required=True, help="latest history entry ID")
            command.add_argument("--confirm-active", action="store_true", help="allow reactivation of the previous control policy")
            command.add_argument("--confirm-hook", action="store_true", help="also allow reactivating an existing threshold script")
        if name == "propose":
            command.add_argument("--if-revision", required=True)
        if name in ("preview", "propose"):
            command.add_argument("--recording", type=Path, help="optional JSON response from agent analyze")
        if name in ("validate", "apply", "preview", "propose"):
            source = command.add_mutually_exclusive_group(required=name != "validate")
            source.add_argument("--file", type=Path, help="input JSON file; --config remains the destination")
            source.add_argument("--stdin", action="store_true", help="read input JSON from stdin")
        if name == "run":
            command.add_argument("--parent-watch", action="store_true", help="stop and restore owned control when stdin closes")
            command.add_argument("--count", type=int, help="stop after this many one-second samples, then restore")
    hook = commands.add_parser("hook", help="inspect, edit, validate and observe the shared Hook script")
    hook_actions = hook.add_subparsers(dest="hook_action", required=True)
    for name in ("show", "apply", "validate", "status"):
        command = hook_actions.add_parser(name)
        command.add_argument("--config", type=Path, help="temperature rules file whose Hook is selected")
        command.add_argument("--default", action="store_true", help="select the managed default script without changing the active Hook")
        if name in ("apply", "validate"):
            source = command.add_mutually_exclusive_group()
            source.add_argument("--stdin", action="store_true", help="read UTF-8 script content, not JSON, from stdin")
            source.add_argument("--file", type=Path, help="read script content from this input file")
        if name == "apply":
            command.add_argument("--if-revision", required=name == "undo", help="script byte revision from hook show; required for content writes or enabling")
            command.add_argument("--if-rules-revision", required=True, help="rules revision from hook show")
            enabled = command.add_mutually_exclusive_group()
            enabled.add_argument("--enable", dest="hook_enabled", action="store_const", const=True, default=None)
            enabled.add_argument("--disable", dest="hook_enabled", action="store_const", const=False)
            command.add_argument("--timeout-seconds", type=float, help="Hook timeout, 0.1 through 60 seconds")
            command.add_argument("--wait", type=float, default=0, help="wait up to 10 seconds for rule settings, never execute the script")
    return root


def select_fans(selection, count):
    if selection == ["all"]:
        indices = list(range(count))
    else:
        try:
            indices = [int(value) for value in selection]
        except ValueError:
            raise invalid("Use integer fan IDs or --fan all.") from None
    if not indices or len(set(indices)) != len(indices) or any(i < 0 or i >= count for i in indices):
        raise invalid("Select existing, distinct fan IDs; this machine may have no fans.", fan_count=count)
    return indices


def snapshot(hw):
    sensors = hw.temperatures()
    fans = hw.fans()
    report = sensor_report(sensors, hw.warnings)
    report.update(fans=fans, partial=report["partial"] or any(row["errors"] for row in fans))
    return report


def control_process(config):
    process = subprocess.Popen(guardian_command(), stdin=subprocess.PIPE,
                               stdout=subprocess.PIPE, text=True, start_new_session=True)
    interrupted = False
    last_message = None
    old_handler = signal.getsignal(signal.SIGTERM)

    def forward(line):
        nonlocal last_message
        last_message = json.loads(line)
        sys.stdout.write(line)
        sys.stdout.flush()

    def stop(signum, frame):
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, stop)
    try:
        process.stdin.write(json.dumps(config) + "\n")
        process.stdin.flush()
        for line in process.stdout:
            forward(line)
    except KeyboardInterrupt:
        interrupted = True
        process.stdin.close()
        # Continue consuming the restoration result. A second Ctrl-C may leave
        # the isolated guardian running, with stdin closed and its own deadline.
        for line in process.stdout:
            forward(line)
    finally:
        signal.signal(signal.SIGTERM, old_handler)
        if not process.stdin.closed:
            process.stdin.close()
        process.stdout.close()
        # Never terminate the guardian on a parent timeout: that would suppress
        # restoration. It observes EOF even if this process is killed.
    result = process.wait()
    if result < 0 or (not interrupted and (not last_message or
            (last_message.get("ok") and last_message.get("event") != "control_finished"))):
        emit(failure(AgenticFanError("RESTORE_UNCONFIRMED", "The control process exited without a verified restoration result. Run fans auto and inspect the hardware.",
                                7, guardian_exit_status=result), config["demo"]))
        return 7
    return 130 if interrupted and result == 0 else result


def monitoring_device(demo):
    if demo:
        from .demo import demo_hardware
        return demo_hardware()
    return native_hardware()


def main(argv=None):
    hw = None
    args = None
    raw_args = list(sys.argv[1:] if argv is None else argv)
    try:
        args = parser().parse_args(raw_args)
        if args.command == "schema":
            emit(success(MANIFEST, args.demo))
            return 0
        if args.command == "hook":
            from . import hook_files, rules
            path = args.config.expanduser().absolute() if args.config else rules.default_path(args.demo, create_runtime=False)
            content = None
            if getattr(args, 'stdin', False):
                content = sys.stdin.buffer.read(hook_files.MAX_BYTES + 1)
            elif getattr(args, 'file', None):
                with args.file.open('rb') as stream:
                    content = stream.read(hook_files.MAX_BYTES + 1)
            if args.hook_action == 'show':
                data = hook_files.show(path, default=args.default)
            elif args.hook_action == 'status':
                data = hook_files.status(path, default=args.default)
            elif args.hook_action == 'validate':
                data = hook_files.validate(path, content, default=args.default)
                if not data['valid']:
                    raise AgenticFanError('HOOK_VALIDATION_FAILED', 'Hook validation failed. The script was not executed.', 2, validation=data)
            else:
                data = hook_files.apply(path, content, if_revision=args.if_revision,
                                        if_rules_revision=args.if_rules_revision, enabled=args.hook_enabled,
                                        timeout_seconds=args.timeout_seconds, default=args.default, wait=args.wait)
            emit(success(data, args.demo))
            return 0
        if args.command == "doctor":
            from .doctor import diagnose
            emit(success(diagnose(args.demo), args.demo))
            return 0
        if args.command == "helper":
            if args.demo:
                raise invalid("Helper management cannot be combined with --demo.")
            if args.helper_action == "status":
                from .helper_install import describe
                emit(success(describe()))
            else:
                from .helper_install import manage
                emit(success(manage(args.helper_action)))
            return 0
        if args.command == "agent":
            if args.agent_action in ("analyze", "report"):
                from . import assist, rules
                path = args.config.expanduser().absolute() if args.config else rules.default_path(args.demo, create_runtime=False)
                if args.agent_action == "report":
                    emit(success(assist.shared_report(path, args.demo), args.demo))
                    return 0
                if not 1 <= args.seconds <= 300:
                    raise invalid("Choose 1–300 seconds.")
                hw = monitoring_device(args.demo)
                result = success(assist.observe(lambda: snapshot(hw), args.seconds, args.sensor_group), args.demo)
                result["data"]["finished_at"] = result["timestamp"]
                if args.share:
                    rules.atomic_json(assist.report_path(path), result)
                emit(result)
                return 0
            if args.agent_action == "status":
                from .agent import connection
                if args.demo:
                    raise invalid("File integration status requires a non-demo CLI.")
                emit(success(connection(Path(sys.executable), args.user_root, args.target)))
                return 0
            if args.demo:
                raise invalid("Agent installation cannot be combined with --demo.")
            if os.geteuid() == 0:
                raise invalid("Install Agent integration as the current user, without sudo.")
            if not getattr(sys, "frozen", False):
                raise invalid("Run agent install using the executable inside the installed AgenticFan.app.")
            from .agent import integrate
            emit(success(integrate(Path(sys.executable), args.user_root, args.target)))
            return 0
        if args.command == "rules":
            from . import rules
            path = (args.config.expanduser().absolute() if args.config else rules.default_path(args.demo))
            action = args.rules_action
            if action in ("apply", "enable", "disable", "undo") and (not math.isfinite(args.wait) or not 0 <= args.wait <= 10):
                raise invalid("--wait must be finite and between 0 and 10 seconds.")
            if action == "show":
                document = rules.load(path)
                emit(success({"path": str(path), "config": document.config, "revision": document.revision,
                              "generation": document.generation, "exists": document.exists, "runtime": rules.status(path)}, args.demo))
                return 0
            if action == "status":
                emit(success(rules.status(path), args.demo))
                return 0
            from . import assist, history
            if action == "history":
                emit(success(history.list_changes(path), args.demo))
                return 0
            if action == "undo":
                document, previous = history.previous(path, args.entry, args.if_revision,
                                                       args.confirm_active, args.confirm_hook)
                if previous["enabled"]:
                    hw = monitoring_device(args.demo)
                    assist.require_ready(document, previous, snapshot(hw), args.demo)
                saved = rules.save(path, previous, document.revision, expected_generation=document.generation)
                emit(success(rules.saved_result(saved, args.wait), args.demo))
                return 0
            if action == "proposal":
                document = rules.load(path)
                config, recording = assist.proposal(document, args.demo)
                hw = monitoring_device(args.demo)
                emit(success(assist.preview(document, config, snapshot(hw), recording), args.demo))
                return 0
            if action in ("validate", "apply", "preview", "propose"):
                if args.stdin:
                    raw = sys.stdin.buffer.read(rules.MAX_BYTES + 1)
                    config = rules.decode(raw)
                elif args.file:
                    with args.file.open("rb") as stream:
                        config = rules.decode(stream.read(rules.MAX_BYTES + 1))
                else:
                    config = rules.load(path).config
                if action == "validate":
                    emit(success({"valid": True, "config": config, "path": str(path)}, args.demo))
                elif action == "apply" and not args.checked:
                    document = rules.save(path, config, args.if_revision)
                    emit(success(rules.saved_result(document, args.wait), args.demo))
                else:
                    document = rules.load(path)
                    if action != "preview" and args.if_revision != document.revision:
                        raise AgenticFanError("CONFIG_CONFLICT", "Supply the current --if-revision from rules show.", 6)
                    recording = assist.load_recording(getattr(args, "recording", None), args.demo, path)
                    hw = monitoring_device(args.demo)
                    frame = snapshot(hw)
                    result = assist.preview(document, config, frame, recording)
                    if action == "apply":
                        assist.require_ready(document, config, frame, args.demo)
                        saved = rules.save(path, config, document.revision, expected_generation=document.generation)
                        result = rules.saved_result(saved, args.wait)
                    elif action == "propose":
                        assist.stage(document, config, recording, args.demo)
                        result["staged"] = True
                    emit(success(result, args.demo))
                return 0
            if action in ("enable", "disable"):
                document = rules.load(path)
                document.config["enabled"] = action == "enable"
                # Protect the read/modify/write even if no explicit CAS was requested.
                document = rules.save(path, document.config, args.if_revision or document.revision)
                emit(success(rules.saved_result(document, args.wait), args.demo))
                return 0
            if args.count is not None and args.count < 1:
                raise invalid("Count must be positive.")
            if args.demo:
                from .demo import demo_hardware
                hw = demo_hardware()
            else:
                hw = native_hardware()
            return rules.run(path, hw, snapshot, emit, demo=args.demo,
                             parent_watch=args.parent_watch, count=args.count)
        if args.command == "watch":
            if not math.isfinite(args.interval) or not 0.2 <= args.interval <= 3600:
                raise invalid("Watch interval must be finite and between 0.2 and 3600 seconds.")
            if args.count is not None and args.count < 1:
                raise invalid("Count must be positive.")
        if args.command == "fans" and args.action == "set":
            validate_duration(args.duration)
        if args.demo:
            from .demo import demo_hardware
            hw = demo_hardware()
        else:
            hw = native_hardware(include_temperatures=args.command != "fans")
        if args.command == "fans":
            if args.action in ("set", "auto"):
                indices = select_fans(args.fan, hw.count())
                if not args.demo and os.geteuid() != 0:
                    hw.close()
                    hw = None
                    from .helper import request
                    from .helper_install import describe, manage
                    if not describe().get('ready'):
                        service = manage('install')
                        if not service.get('ready'):
                            raise AgenticFanError('SERVICE_NOT_READY', 'Authorize fan control in AgenticFan and macOS System Settings.', 4,
                                                  service_state=service.get('state'))
                    parameters = {"fans": indices, "experimental_ftst": args.experimental_ftst}
                    if args.action == "set":
                        parameters.update(rpm=args.rpm, duration=args.duration)
                    return request(args.action, **parameters)
                if args.action == "set":
                    hw.close()
                    hw = None
                    return control_process({"fans": indices, "rpm": args.rpm, "duration": args.duration,
                                            "demo": args.demo, "experimental_ftst": args.experimental_ftst})
                with lock(runtime_directory(args.demo), "write.lock"):
                    hw.restore(indices, args.experimental_ftst)
                emit(success({"fans": indices, "automatic_mode_verified": True}, args.demo))
            else:
                emit(success({"fans": hw.fans(), "warnings": hw.warnings}, args.demo))
        elif args.command == "sensors":
            sensors = [row for row in hw.temperatures() if args.source in ("all", row["source"])
                       and args.group in ("all", row.get("group", "unknown"))]
            if not sensors:
                raise AgenticFanError("NO_TEMPERATURE_SENSORS", "No temperature sensors matched the requested source and component group.", 3, warnings=hw.warnings)
            emit(success(sensor_report(sensors, hw.warnings), args.demo))
        elif args.command == "snapshot":
            emit(success(snapshot(hw), args.demo))
        elif args.command == "capabilities":
            sensors = hw.temperatures()
            fans = hw.fans()
            model = None
            if sys.platform == "darwin" and not args.demo:
                result = subprocess.run(["/usr/sbin/sysctl", "-n", "hw.model"], capture_output=True, text=True, timeout=5)
                if result.returncode == 0:
                    model = result.stdout.strip()
            temperatures = sensor_report(sensors, hw.warnings)
            temperatures.pop("sensors")
            temperatures["partial"] = temperatures["partial"] or any(row["errors"] for row in fans)
            emit(success({**temperatures, "platform": sys.platform, "architecture": platform.machine(),
                          "os_version": platform.mac_ver()[0] if sys.platform == "darwin" else platform.release(),
                          "model": model, "sensor_count": len(sensors), "fan_count": len(fans),
                          "temperature_sources": sorted({row["source"] for row in sensors}),
                          "fans": fans, "write_requires_root": False,
                          "hardware_write_requires_privilege": not args.demo,
                          "requires_helper": not args.demo and os.geteuid() != 0,
                          "running_as_root": os.geteuid() == 0,
                          "experimental_ftst_present": hw.optional_info("Ftst") is not None}, args.demo))
        elif args.command == "watch":
            count = 0
            while args.count is None or count < args.count:
                started = time.monotonic()
                emit(success(snapshot(hw), args.demo, "sample"))
                count += 1
                if args.count is None or count < args.count:
                    time.sleep(max(0, args.interval - (time.monotonic() - started)))
        return 0
    except AgenticFanError as exc:
        emit(failure(exc, args.demo if args else "--demo" in raw_args))
        return exc.exit_code
    except KeyboardInterrupt:
        return 130
    except BrokenPipeError:
        # The control subprocess sees EOF and restores independently.
        sys.stdout = open(os.devnull, "w")
        return 0
    except (OSError, ValueError) as exc:
        emit(failure(AgenticFanError("IO_ERROR", str(exc)), args.demo if args else False))
        return 5
    finally:
        if hw:
            hw.close()
