"""One bounded control session, isolated from the invoking CLI's process group.

The parent keeps stdin open. EOF, a stop byte, a signal, expiry, an observation
gap, or an I/O failure all lead through the same automatic-mode restoration.
"""
from __future__ import annotations

import json
import math
import os
import select
import signal
import sys
import time
from datetime import datetime, timezone

from .errors import AgenticFanError, invalid
from .hardware import Hardware, native_hardware
from .protocol import emit, failure, success
from .runtime import lock, runtime_directory


class StopDuringReadback(Exception):
    """Unwind a partially applied write through verified restoration."""


def validate_duration(duration):
    if not isinstance(duration, (int, float)) or isinstance(duration, bool) or not math.isfinite(duration) or not 1 <= duration <= 3600:
        raise invalid("Duration must be finite and between 1 and 3600 seconds.")


def session_duration(config):
    """Bounded sessions carry duration. Rule sessions carry only a heartbeat lease."""
    if not isinstance(config, dict):
        raise invalid("Control configuration must be an object.")
    present = "duration" in config and config["duration"] is not None
    if present:
        validate_duration(config["duration"])
    if not present and config.get("lease_seconds") is None:
        raise invalid("A control session requires a finite duration or a heartbeat lease.")
    return config["duration"] if present else None


def run_session(hw: Hardware, directory, indices, rpm, duration, experimental_ftst, output,
                wait_stop, monotonic=time.monotonic, wall_clock=time.time, target_update=None):
    if duration is not None:
        validate_duration(duration)
    if not isinstance(rpm, int) or isinstance(rpm, bool):
        raise invalid("RPM must be an integer.")
    if not isinstance(indices, list) or not all(isinstance(i, int) and not isinstance(i, bool) for i in indices):
        raise invalid("Fan IDs must be integers.")
    reason = "expired"
    confirmed = False
    sequence = 0
    primary_error = None
    armed = False
    with lock(directory, "session.lock", blocking=False):
        try:
            with lock(directory, "write.lock"):
                hw.validate_control(indices, rpm, experimental_ftst)
                stop = wait_stop(0)
                if stop:
                    if not all(hw.mode(i) == "auto" for i in indices):
                        raise AgenticFanError("RESTORE_UNCONFIRMED", "Fan mode changed before control started.", 7)
                    output(success({"fans": indices, "reason": stop if isinstance(stop, str) else "cancelled",
                                    "automatic_mode_verified": True, "target_observed": False}, hw.simulated, "control_finished"))
                    return
                start = monotonic()
                start_wall = wall_clock()
                unconfirmed_since = start
                def elapsed():
                    return monotonic() - start
                def wait_apply(delay):
                    # A bounded deadline crossed during readback is expiry, not a
                    # failed RPM confirmation. Leased sessions have no wall deadline.
                    if duration is not None and elapsed() >= duration:
                        raise StopDuringReadback("expired")
                    timeout = delay if duration is None else min(delay, max(0, duration - elapsed()))
                    stop = wait_stop(timeout)
                    if stop:
                        raise StopDuringReadback(stop if isinstance(stop, str) else "cancelled")
                armed = True
                hw.apply(indices, rpm, experimental_ftst, wait=wait_apply)
            last_mono = monotonic()
            next_sample = last_mono
            expires_at = None if duration is None else datetime.fromtimestamp(start_wall + duration, timezone.utc).isoformat()
            output(success({"fans": indices, "target_rpm": rpm, "duration_seconds": duration,
                            "expires_at": expires_at,
                            "guardian_pid": os.getpid(), "status": "target_written", "sequence": sequence,
                            "experimental_ftst": experimental_ftst}, hw.simulated, "control_started"))
            while True:
                current, current_wall = monotonic(), wall_clock()
                if current - last_mono > 3:
                    reason = "observation_gap"
                    break
                last_mono = current
                if current >= next_sample:
                    sampled_at = datetime.fromtimestamp(current_wall, timezone.utc).isoformat()
                    modes = [hw.mode(i) for i in indices]
                    if all(mode == "auto" for mode in modes):
                        reason = "external_auto"
                        break
                    if any(mode != "manual" for mode in modes):
                        raise AgenticFanError("CONTROL_LOST", "Selected fan modes changed during control.")
                    if any(abs(hw.number(f"F{i}Tg") - rpm) > 1 for i in indices):
                        raise AgenticFanError("CONTROL_LOST", "A target RPM changed during control; another controller may be active.")
                    # Observe the target that was in effect during this interval,
                    # before writing the next target. A receipt never describes a
                    # just-written target using measurements of its predecessor.
                    actual = {str(i): hw.number(f"F{i}Ac") for i in indices}
                    within_target = all(abs(value - rpm) <= max(100, rpm * 0.08) for value in actual.values())
                    if target_update is not None:
                        output(success({'actual_rpm': actual, 'target_rpm': rpm, 'sequence': sequence,
                                        'sampled_monotonic': current, 'sampled_at': sampled_at,
                                        'tolerance_rpm': max(100, rpm * .08), 'within_tolerance': within_target},
                                       hw.simulated, 'control_feedback'))
                    if within_target:
                        unconfirmed_since = None
                        if not confirmed:
                            output(success({"actual_rpm": actual, "target_rpm": rpm, "sequence": sequence}, hw.simulated, "control_confirmed"))
                    elif unconfirmed_since is None:
                        unconfirmed_since = current
                    confirmed = within_target
                    updated = target_update() if target_update is not None else None
                    if updated is not None and (duration is None or elapsed() < duration):
                        validate_update(updated)
                        if updated['sequence'] <= sequence:
                            raise invalid('Control update sequences must increase.')
                        if updated['rpm'] != rpm:
                            with lock(directory, "write.lock"):
                                hw.update_target(indices, updated['rpm'], rpm, wait=wait_apply)
                        rpm, sequence, confirmed = updated['rpm'], updated['sequence'], False
                        output(success({"fans": indices, "target_rpm": rpm, "sequence": sequence}, hw.simulated, "control_target_updated"))
                    next_sample = current + 1
                mismatch_limit = 15 if duration is None else min(15, duration)
                if unconfirmed_since is not None and current - unconfirmed_since >= mismatch_limit:
                    raise AgenticFanError("CONTROL_NOT_CONFIRMED", "Actual RPM did not reach the target tolerance before the confirmation deadline.",
                                      target_rpm=rpm, tolerance_rpm=max(100, rpm * 0.08))
                if duration is not None and elapsed() >= duration:
                    break
                remaining = None if duration is None else max(0, duration - elapsed())
                stop = wait_stop(0.25 if remaining is None else min(0.25, remaining))
                if stop:
                    reason = stop if isinstance(stop, str) else "cancelled"
                    break
        except StopDuringReadback as stop:
            reason, confirmed = str(stop), False
        except BaseException as exc:
            primary_error = exc
        finally:
            if armed:
                try:
                    with lock(directory, "write.lock"):
                        hw.restore(indices, experimental_ftst)
                except AgenticFanError as restore_error:
                    if primary_error:
                        restore_error.details["initial_error"] = (primary_error.as_dict()
                            if isinstance(primary_error, AgenticFanError) else str(primary_error))
                    elif reason != "expired":
                        restore_error.details["stop_reason"] = reason
                    primary_error = restore_error
        if primary_error:
            raise primary_error
        if armed:
            output(success({"fans": indices, "reason": reason, "automatic_mode_verified": True,
                            "target_observed": confirmed}, hw.simulated, "control_finished"))


def validate_update(value):
    if (not isinstance(value, dict) or set(value) != {'rpm', 'sequence'}
            or type(value['rpm']) is not int or not 1 <= value['rpm'] <= 16383
            or type(value['sequence']) is not int or not 1 <= value['sequence'] <= 2147483647):
        raise invalid('A control update accepts only positive integer rpm and sequence fields.')


class LeaseInput:
    """Bounded stream: '.' renews liveness; sequenced JSON updates only RPM."""
    def __init__(self):
        self.buffer = bytearray()
        self.pending = None
        self.stopped = False
        self.sequence = 0

    def feed(self, raw):
        heartbeat = False
        for byte in raw:
            if not self.buffer:
                if byte == ord('.'):
                    heartbeat = True
                    continue
                if byte == ord('x'):
                    self.stopped = True
                    return heartbeat
                if byte != ord('{'):
                    raise invalid('Invalid control update frame.')
            self.buffer.append(byte)
            if len(self.buffer) > 128:
                raise invalid('Oversized control update frame.')
            if byte == ord('\n'):
                try:
                    pairs = json.loads(self.buffer, object_pairs_hook=list)
                except (ValueError, UnicodeError):
                    raise invalid('Invalid control update JSON.') from None
                if not isinstance(pairs, list) or len(pairs) != 2:
                    raise invalid('Unexpected or duplicate control update fields.')
                value = dict(pairs)
                validate_update(value)
                if value['sequence'] <= self.sequence:
                    raise invalid('Control update sequences must increase.')
                self.sequence = value['sequence']
                self.pending = value
                self.buffer.clear()
        return heartbeat

    def take_target(self):
        target, self.pending = self.pending, None
        return target


def main():
    demo = False
    hw = None
    stopped = False
    lease_seconds = None
    last_heartbeat = time.monotonic()
    updates = LeaseInput()

    def stop(signum, frame):
        nonlocal stopped
        stopped = True

    def wait_stop(timeout):
        nonlocal last_heartbeat
        if stopped:
            return "signal"
        if lease_seconds is not None and time.monotonic() - last_heartbeat >= lease_seconds:
            return "lease_expired"
        readable, _, _ = select.select([sys.stdin.fileno()], [], [], timeout)
        if readable:
            raw = os.read(sys.stdin.fileno(), 1024)
            if lease_seconds is not None and raw:
                if updates.feed(raw):
                    last_heartbeat = time.monotonic()
                return "cancelled" if updates.stopped else False
            return "client_disconnected"  # EOF or non-leased caller stopping.
        return "signal" if stopped else False

    def output(message):
        # Losing the consumer must not skip restoration.
        try:
            emit(message)
        except BrokenPipeError:
            pass

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    try:
        raw = bytearray()
        while len(raw) < 65536:
            byte = os.read(sys.stdin.fileno(), 1)
            if not byte or byte == b"\n":
                break
            raw.extend(byte)
        config = json.loads(raw)
        lease_seconds = config.get('lease_seconds')
        if lease_seconds is not None and (type(lease_seconds) not in (int, float)
                                         or not math.isfinite(lease_seconds) or not 1 <= lease_seconds <= 10):
            raise invalid('A heartbeat lease must be finite and between 1 and 10 seconds.')
        last_heartbeat = time.monotonic()
        demo = config.get("demo") is True
        if config.get("experimental_ftst") not in (True, False):
            raise invalid("experimental_ftst must be boolean.")
        if not demo and os.geteuid() != 0:
            raise AgenticFanError("PERMISSION_DENIED", "Fan control requires sudo.", 4)
        if demo:
            from .demo import demo_hardware
            hw = demo_hardware()
        else:
            hw = native_hardware(include_temperatures=False)
        run_session(hw, runtime_directory(demo), config["fans"], config["rpm"], session_duration(config),
                    config["experimental_ftst"], output, wait_stop,
                    target_update=updates.take_target if lease_seconds is not None else None)
        return 0
    except AgenticFanError as exc:
        output(failure(exc, demo))
        return exc.exit_code
    except Exception as exc:
        output(failure(AgenticFanError("INTERNAL_ERROR", str(exc)), demo))
        return 5
    finally:
        if hw:
            hw.close()


if __name__ == "__main__":
    raise SystemExit(main())
