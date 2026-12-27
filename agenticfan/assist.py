"""Bounded observations and inert curve drafts shared by the app and agents."""
import json
import time

from . import curves, history, rules
from .errors import AgenticFanError, invalid
from .runtime import lock


def reading(frame, group):
    # temperature_overview already excludes invalid, unknown and reference points.
    return next((c["value"] for c in frame["temperature_overview"]
                 if c["group"] == group and curves.finite_number(c.get("value"))), None)


def analyze(frames, group):
    samples = []
    fans = {}
    for elapsed, frame in frames:
        temp = reading(frame, group)
        speeds = {}
        for fan in frame["fans"]:
            key = str(fan["id"])
            summary = fans.setdefault(key, {"id": fan["id"], "peak_rpm": None, "fastest_rise": None})
            rpm = fan.get("actual_rpm")
            if not curves.finite_number(rpm) or rpm < 0:
                continue
            speeds[key] = rpm
            summary["peak_rpm"] = max(summary["peak_rpm"] or 0, rpm)
            if samples and key in samples[-1]["rpm"]:
                prior = samples[-1]
                dt = elapsed - prior["seconds"]
                delta = rpm - prior["rpm"][key]
                best = summary["fastest_rise"]
                if 0 < dt <= 3 and delta > 0 and (not best or delta / dt > best["rpm_per_second"]):
                    summary["fastest_rise"] = {"from_seconds": prior["seconds"], "to_seconds": elapsed,
                        "delta_rpm": delta, "rpm_per_second": delta / dt,
                        "from_celsius": prior["celsius"], "to_celsius": temp}
        samples.append({"seconds": elapsed, "celsius": temp, "rpm": speeds})
    values = [row["celsius"] for row in samples if row["celsius"] is not None]
    return {"sensor_group": group, "samples": samples, "valid_count": len(values),
            "peak_celsius": max(values, default=None), "fans": list(fans.values()),
            "settings_changed": False}


def observe(snapshot, seconds, group):
    def frames():
        start = time.monotonic()
        for _ in range(seconds + 1):
            tick = time.monotonic()
            frame = snapshot()
            elapsed = time.monotonic() - start
            yield round(elapsed, 3), frame
            if elapsed >= seconds:
                break
            time.sleep(max(0, tick + 1 - time.monotonic()))
    return analyze(frames(), group)


def replay(recording, curve, fan):
    if recording is None:
        return []
    if (not isinstance(recording, dict) or recording.get("sensor_group") != curve["sensor_group"]
            or not isinstance(recording.get("samples"), list) or not 1 <= len(recording["samples"]) <= 301):
        raise invalid("Expected a bounded analysis for the same temperature source.")
    rows = []
    slew = None
    last = None
    for sample in recording["samples"]:
        if not isinstance(sample, dict) or not isinstance(sample.get("rpm"), dict):
            raise invalid("Invalid recording sample.")
        t = sample.get("seconds")
        temp = sample.get("celsius")
        rpm = sample["rpm"].get(str(fan["id"]))
        if not curves.finite_number(t) or not 0 <= t <= 3600 or (last is not None and t <= last):
            raise invalid("Recording time must increase.")
        if temp is None or rpm is None:
            slew = None
            last = t
            continue
        if (not curves.finite_number(temp) or temp == 0 or not -40 <= temp <= 150
                or not curves.finite_number(rpm) or not 0 <= rpm <= 16383):
            raise invalid("Invalid temperature or fan observation.")
        if slew is None or t - last > 3:
            slew = curves.Slew(min(fan["max_rpm"], max(fan["min_rpm"], rpm)), t)
        target = curves.interpolate(curve["nodes"], temp)
        projected = slew.step(target, t, curve.get("ramp_rpm_per_second", curves.DEFAULT_RAMP))
        rows.append({"seconds": t, "celsius": temp, "observed_rpm": rpm, "projected_rpm": projected})
        last = t
    if not rows:
        raise invalid("No usable paired samples for this fan and sensor group.")
    return rows


def checked_fan(config, frame):
    fan = next((f for f in frame["fans"] if f["id"] == config["fan"]), None)
    if not fan or fan.get("mode") not in ("auto", "manual"):
        raise AgenticFanError("RULE_FAN_UNAVAILABLE", "Selected fan or mode unavailable.")
    if config.get("mode") == "curve":
        curve = config["curve"]
        curves.validate_fan(curve, fan)
        if reading(frame, curve["sensor_group"]) is None:
            raise invalid("No valid live reading for the selected sensor group.")
    else:
        for rule in config["rules"]:
            if not rule["enabled"]:
                continue
            if reading(frame, rule["sensor_group"]) is None:
                raise invalid("A previous threshold source has no valid reading.")
            target = rule["target_rpm"] if rule["target_rpm"] != "max" else fan.get("max_rpm")
            curves.validate_fan({"nodes": [{"target_rpm": target}]}, fan)
    return fan


def preview(document, config, frame, recording=None):
    rules.validate(config)
    current = document.config
    if (not config["enabled"] or config.get("mode") != "curve" or
            config["rules"] != current["rules"] or config.get("hook") != current.get("hook")):
        raise invalid("Preview only a curve. Preserve the current threshold rules and Hook.")
    fan = checked_fan(config, frame)
    curve = config["curve"]
    temp = reading(frame, curve["sensor_group"])
    old = current.get("curve") if history.mode(current) == "curve" else None
    comparable = old and old["sensor_group"] == curve["sensor_group"] and current["fan"] == config["fan"]
    return {"config": config, "revision": document.revision, "current_mode": history.mode(current),
            "current_fan": current["fan"], "current_curve": old,
            "previous_target_rpm": curves.interpolate(old["nodes"], temp) if comparable else None,
            "target_rpm": curves.interpolate(curve["nodes"], temp),
            "celsius": temp, "observed_rpm": fan.get("actual_rpm"),
            "min_rpm": fan["min_rpm"], "max_rpm": fan["max_rpm"],
            "replay": replay(recording, curve, fan), "applied": False}


def require_ready(document, config, frame, demo):
    fan = checked_fan(config, frame)
    runtime = rules.status(document.path)
    if (not runtime.get("running") or runtime.get("simulated") is not demo or
            runtime.get("loaded_generation") != document.generation or runtime.get("status") == "restoring"):
        raise AgenticFanError("RUNNER_NOT_READY", "Open AgenticFan and check the loaded policy before applying.", 6)
    if (runtime.get("automatic_mode_verified") is not True and not runtime.get("control_active")):
        raise AgenticFanError("RESTORE_UNCONFIRMED", "Verify automatic mode before applying a new policy.", 7)
    if fan["mode"] != "auto" and not (runtime.get("control_active") and document.config["fan"] == config["fan"]):
        raise AgenticFanError("CONTROL_BUSY", "Fan already under manual control.", 6)
    if not demo:
        from .helper_install import describe
        if not describe().get("ready"):
            raise AgenticFanError("SERVICE_NOT_READY", "Authorize fan control in AgenticFan first.", 4)


def stage(document, config, recording, demo):
    path = document.path
    if recording:
        fan = str(config["fan"])
        recording = {"sensor_group": recording["sensor_group"], "samples": [
            {"seconds": row["seconds"], "celsius": row.get("celsius"),
             "rpm": {fan: row["rpm"].get(fan)}} for row in recording["samples"]]}
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with lock(path.parent, "." + path.name + ".writer.lock"):
        if rules.load(path).generation != document.generation:
            raise AgenticFanError("CONFIG_CONFLICT", "Reload the settings before proposing.", 6)
        rules.atomic_json(path.with_name(path.name + ".proposal.json"),
            {"revision": document.revision, "generation": document.generation, "config": config,
             "recording": recording, "simulated": demo}, durable=True)


def proposal(document, demo):
    path = document.path
    item = history.read_private(path.with_name(path.name + ".proposal.json"))
    if item is None:
        raise AgenticFanError("NO_PROPOSAL", "No pending curve draft.", 6)
    if (not isinstance(item, dict) or item.get("simulated") is not demo or
            item.get("revision") != document.revision or item.get("generation") != document.generation):
        raise AgenticFanError("CONFIG_CONFLICT", "This draft is outdated. Ask for a new preview.", 6)
    return item.get("config"), item.get("recording")


def report_path(path):
    return path.with_name(path.name + ".analysis.json")


def shared_report(path, demo):
    report = history.read_private(report_path(path))
    if (not isinstance(report, dict) or report.get("simulated") is not demo
            or not isinstance(report.get("data"), dict)):
        raise AgenticFanError("NO_ANALYSIS", "No matching shared load analysis.", 6)
    return report["data"]


def load_recording(path, demo, config_path):
    if not path:
        return None
    if str(path) == "latest":
        return shared_report(config_path, demo)
    with path.open("rb") as source:
        raw = source.read(512001)
    if len(raw) > 512000:
        raise invalid("Analysis file exceeds 512000 bytes.")
    report = json.loads(raw)
    if (not isinstance(report, dict) or report.get("ok") is not True or report.get("simulated") is not demo or
            not isinstance(report.get("data"), dict)):
        raise invalid("Use an agent analyze response from the same real or simulated environment.")
    return report["data"]
