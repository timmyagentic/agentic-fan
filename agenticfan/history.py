"""Policy changes only. Never capture script contents, sensor logs or credentials."""
import json
import os
import stat
import uuid

from . import rules
from .errors import AgenticFanError, invalid
from .hardware import now

LIMIT = 10


def read_private(path, default=None):
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return default
    with os.fdopen(fd, "rb") as stream:
        meta = os.fstat(fd)
        if (not stat.S_ISREG(meta.st_mode) or meta.st_uid != os.geteuid()
                or meta.st_mode & 0o077 or meta.st_nlink != 1 or meta.st_size > 2_000_000):
            raise invalid("Invalid private AgenticFan data file.")
        return json.load(stream)


def location(path):
    return path.with_name(path.name + ".history.json")


def mode(config):
    return config.get("mode", "rules") if config["enabled"] else "automatic"


def entries(path):
    data = read_private(location(path), [])
    if not isinstance(data, list) or len(data) > LIMIT:
        raise invalid("Invalid policy history.")
    for row in data:
        if not isinstance(row, dict) or not {"id", "before", "after", "time", "generation", "revision"} <= row.keys():
            raise invalid("Invalid policy history entry.")
        rules.validate(row["before"])
    return data


def record(before, staged, config):
    # Bind history to the inode about to be published. A failed rename cannot
    # make the pending record eligible for undo against an unrelated file.
    rows = entries(before.path)
    row = {"id": uuid.uuid4().hex, "time": now(), "before": before.config,
           "after": mode(config), "new_fan": config["fan"],
           "new_curve": config.get("curve") if mode(config) == "curve" else None,
           "generation": staged.generation, "revision": staged.revision}
    if rows and before.config == config and matches(rows[0], before):
        row["before"] = rows.pop(0)["before"]
    rules.atomic_json(location(before.path), [row] + rows[:LIMIT - 1], durable=True)


def matches(row, document):
    return row["revision"] == document.revision and row["generation"] == document.generation


def summary(row):
    old = row["before"]
    return {"id": row["id"], "time": row["time"], "before": mode(old), "after": row["after"],
            "new_fan": row.get("new_fan"), "new_curve": row.get("new_curve"),
            "fan": old["fan"], "curve": old.get("curve") if mode(old) == "curve" else None,
            "thresholds": [rule for rule in old["rules"] if rule["enabled"]] if mode(old) == "rules" else [],
            "hook_program": old["hook"]["program"] if mode(old) == "rules" and old.get("hook") else None,
            "active_confirmation": old["enabled"],
            "hook_confirmation": bool(mode(old) == "rules" and old.get("hook"))}


def list_changes(path):
    document = rules.load(path)
    rows = entries(document.path)
    return {"revision": document.revision, "can_undo": bool(rows and matches(rows[0], document)),
            "entries": [summary(row) for row in rows]}


def previous(path, key, revision, confirm_active, confirm_hook):
    document = rules.load(path)
    rows = entries(document.path)
    if (not rows or key != rows[0]["id"] or document.revision != revision or not matches(rows[0], document)):
        raise AgenticFanError("CONFIG_CONFLICT", "The current settings no longer match this change. Reload history.", 6)
    item = summary(rows[0])
    if item["active_confirmation"] and not confirm_active:
        raise invalid("Undo would reactivate fan control. Review and confirm the previous policy first.")
    if item["hook_confirmation"] and not confirm_hook:
        raise invalid("Undo would reactivate a threshold Hook. Review the current script and confirm it separately.")
    return document, rows[0]["before"]
