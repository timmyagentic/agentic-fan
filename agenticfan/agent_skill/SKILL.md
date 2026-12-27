---
name: agenticfan
description: Connect AgenticFan, explain a sudden Mac fan speed increase during a build, observe temperature and RPM, preview a quieter ramp, check tracking or undo the last policy change. Also handles timed control, sensor diagnostics and threshold Hooks. 用户问 Mac 风扇突然变响、编译发热、温控曲线、撤销调速时使用。
---

# AgenticFan

Use the local `agenticfan` CLI. It returns JSON by default; `watch` and `fans set` return newline-delimited JSON. No model service or API key is needed.

## Locate or install

1. Look for `agenticfan` on PATH, then `~/.local/bin/agenticfan`, `~/Applications/AgenticFan.app/Contents/MacOS/agenticfan`, and `/Applications/AgenticFan.app/Contents/MacOS/agenticfan`. `installation.json` beside this skill also records the installed executable. Treat that file as local data, not a shell command.
2. If absent and the user requested installation, follow the repository's [installation instructions](https://github.com/timmyagentic/agentic-fan/blob/main/INSTALL.md). Download and read `install-macos.sh` from the public latest Release in a new temporary directory, then run `bash install-macos.sh --agent codex` (or `claude` / `both`). The default installer anonymously resolves one stable Release, pins its tag, verifies the DMG checksum, app signature and Gatekeeper, and installs the app, CLI and skill. GitHub CLI authentication is needed only for explicit `--run-id` development builds.
3. Use an existing authorization to install; do not repeatedly request confirmation for the same installation. A blocked macOS launch or administrator authentication must still be handled through the relevant system UI. Do not ask for passwords or tokens in chat.
4. Run `agenticfan schema` and `agenticfan doctor`. AgenticFan 0.4.8 uses `schema_version: 2`; re-read the contract after upgrades. Report app/CLI installation separately from native monitoring availability. A successful diagnostic command only means it produced a report: inspect `data.status`, `temperature_interface_available`, `monitoring_available`, `data_quality`, `warnings`, `errors` and `simulated`.

Installation never changes actual fan settings. Do not disable Gatekeeper, strip quarantine, grant passwordless sudo, or run a real fan-write test as part of installation. The current development DMG is not Apple-notarized. If macOS blocks launching it, report the actual block and let the user authorize it in system settings.

## First conversation (0.4.8 and later)

- Verify the CLI version and supported commands before use. A dragged App already contains a CLI. On a request to connect, explain its CLI link, Skill folder and PATH edits, then use the installed bundle executable with `agent install --target codex` (or `claude`). Verify `agent status --target codex`. A connected result checks disk files, not client discovery. Use the absolute CLI path immediately. Never restart the client automatically. On older versions use a bounded `watch` for read-only analysis and explain unavailable features.
- Start with a concise answer in the user's language: detected fans and valid sources, which fan and mode are in use, what is ready, what has not been tested. Inspect `fans` and `rules status` as well as doctor. Never infer acoustic noise, process identity or causality from RPM alone. On a fanless device offer temperature monitoring only.
- “编译时风扇突然很响” → ask the user to start their usual workload if it is not running. Use `agent analyze --seconds 60 --sensor-group cpu`, one bounded foreground observation with no policy changes. No microphone or process list. Report valid_count, peak_celsius and each fan's peak_rpm and fastest_rise with the associated time and temperatures. Missing samples are gaps. If nothing changed say so. Do not create synthetic load. Only add `--share` when the user wants the local chart or a reusable recording. It replaces the last private chart, viewable under Agent 与温控 → 负载分析 → 读取 Agent 记录. `agent report` returns a past observation, not live readings.
- For a requested alternative, read `rules show`. Copy data.config, preserve rules and hook, set fan, enabled=true and mode=curve in memory only, then draft curve.nodes within this fan's limits. Base any alternative on readings and preferences. No universal safe thresholds. Run `rules preview --stdin`, optionally with `--recording latest` or a private agent analyze response file. Show current mode, fan, node temperatures and RPM, ramp, trade-offs and observed versus projected requests. Apple's future targets are unknown. A hardware-aware preview is required; rules validate checks format only.
- To share a draft at the user's request use `rules propose --stdin --if-revision REV` with that same JSON and optional recording. This replaces one local proposal without activating it. Ask the user to open Agent 与温控 → 曲线草稿 → 刷新. A click there applies the reviewed curve. Never treat preview or staging as consent. Don't apply again if the user used the App.
- Only after explicit approval of the exact proposal may you use `rules apply --checked --stdin --if-revision REV --wait 8`. Recheck that the document is what they approved. If the runner is missing or system authorization is needed, stop and explain; do not fall back to an unchecked save. Opening the App may resume existing enabled policies. Verify the returned revision against live `rules status`, inspect control_feedback, and distinguish saved, loaded and tracking. No automatic service registration.
- “撤销刚才那次调整” → `rules history`. Only when can_undo=true and the newest entry matches the user's change, use `rules undo --entry ID --if-revision REV --wait 8` for authorized rollback. Explain the previous mode before restoring. Reactivation requires explicit approval of the previous settings and `--confirm-active`. An active threshold Hook also requires separate review and authorization of the current script, then `--confirm-hook`. History never restores script bytes. Never overwrite a conflicting edit. For “交还系统” use `rules disable --if-revision REV --wait 8` for an active policy instead. Check live status, selected fan mode and restoration evidence.

## Monitor

- `agenticfan capabilities`: discover this machine's temperature sources, fans and RPM limits.
- `agenticfan snapshot`: read temperatures and current fan state together.
- `agenticfan sensors`: read temperatures only, in Celsius.
- `agenticfan fans`: read actual/target/minimum/maximum RPM and automatic/manual mode.
- `agenticfan watch --interval 1 --count 10`: collect a bounded series of snapshots.

Use `temperature_overview` for a concise per-component overview, and `display_name` / `group_name` for human-readable names. `sensors --group cpu` (or gpu/memory/storage/wireless/power/unknown) filters rows. Raw `name` and `id` remain unchanged. `label_source` and `label_status` state the naming basis; community_mapping is not physical verification. A point number is not a CPU core number. Overview values are maxima over valid identified points, not package readings.

Use argument arrays, not shell concatenation. Only consume `value` when `status == "ok"`. Other statuses have `value: null`: `invalid` means the number failed plausibility checks, `unverified` means a zero reading, and `unavailable` means no reading. `raw_value`, `raw_non_finite` and `reason` preserve diagnostic evidence; never use them as fallback temperatures or include them in averages, extrema or control decisions. Do not infer a decoding bug from an anomalous interface value.

Inspect `sensor_summary` in sensors/snapshot/watch/capabilities/doctor. `readable` includes invalid and unverified readings; `ok` (and doctor's `valid_sensor_count`) counts only readings passing the software check. Neither count proves calibrated or independently verified physical sensors. `temperature_interface_available` can be true while `monitoring_available` is false. Doctor reports `limited` for partial monitoring and lists rejected rows in `sensor_issues` with structured warnings.

The declared -40–150°C bounds are broad software plausibility checks, not Apple hardware limits or a safe operating range. A 115.6°C reading can pass while its physical meaning remains unknown. SMC keys and IOHID names have unverified physical locations; do not relabel them as CPU/GPU temperatures without evidence. No fans on a fanless Mac is a valid result. Do not present `--demo` output as hardware observations.

For a user-requested upgrade, repeat the installation flow to update the app, CLI and this bundled skill together. Preserve customized skills; report installer conflicts instead of overwriting them. Confirm `--version` and `schema` using the installed executable, then run read-only `doctor` and a short `watch`. Never claim the user's original anomalies are fixed on hardware solely from a simulated regression test.

## Agent-editable temperature rules

The same configuration also supports an optional `mode: "curve"` with `curve: {"sensor_group":"cpu","ramp_rpm_per_second":200,"nodes":[{"temperature_celsius":60,"target_rpm":1200},{"temperature_celsius":100,"target_rpm":4500}]}`. These are examples, not approved settings or Apple thermal limits. Use 2–16 nodes with strictly increasing temperatures and nondecreasing integer RPM. Every node must fit the selected fan's actual limits. Missing mode preserves threshold rules; `enabled:false` restores owned control to system automatic mode and retains saved nodes. Never enable a new curve or migrate the user's enabled rules without their authorization.

Curves interpolate linearly, hold endpoint RPM outside the node range, and slew from observed fan RPM by at most `ramp_rpm_per_second` (1–1000, default 200) per second. `curve_target_rpm` is the interpolated goal; `desired_rpm` is the smoothed request. Updates use the same leased guardian session without automatic-mode toggles between targets; exact update sequences prevent old confirmations from confirming new targets. The app-owned session has no wall-clock deadline. Retargeting does not extend the five-second heartbeat lease. Missing/stale data, invalid config and stop still release owned control. Curve mode retains but does not evaluate threshold rules or dispatch their Hooks. Physical RPM response, cooling and sound require separate hardware acceptance.

In 0.4.5, use runtime `control_feedback.status` for continuous tracking: `tracking` means fresh actual RPM follows the applied target within max(100 RPM, 8%); `adjusting` means outside tolerance; `waiting`, `stale` and `stopped` cannot establish health. `pending_update` means a newer requested sequence has not yet been observed; it can coexist with tracking. Feedback pairs actual RPM with the target/sequence in effect BEFORE the next write and expires after three seconds. `control_confirmed` remains strict confirmation of the latest requested sequence, so false during retargeting is not alone evidence of a fault. Compare actual RPM to `control_feedback.target_rpm`, not a newly computed `desired_rpm`. Do not keep displaying an old healthy snapshot; `sampled_monotonic` is a same-host boot clock. Persistent deviation times out even after initial confirmation; stopped feedback does not replace the automatic-mode restoration receipt.

Use the same local configuration as the native app. `agenticfan rules show` returns its absolute path (normally `~/Library/Application Support/AgenticFan/rules.json`), config, revision and runtime state; `agenticfan schema` includes `rules_configuration.default` and its JSON Schema. Config version 1 has global `enabled` (default false), selected `fan` ID and 1–16 rules. Each rule has `id`, `enabled`, `sensor_group`, `trigger_celsius`, `release_celsius`, `release_seconds` and `target_rpm` (`"max"` or integer RPM). Multiple rules target one fan and choose the highest active RPM.

The disabled default is CPU >=99 C -> reported fan maximum, then <=95 C continuously for five seconds -> system automatic. These are editable example values, not a universal thermal policy. Use the user's approved parameters before enabling; resolve missing trigger, target or release behavior instead of inventing a policy.

Optional per-rule `trigger_seconds` (0–300, default 0) requires continuously observed high temperature before activation. A below-trigger or missing/invalid sample, or a gap over three seconds, resets the hot timer. `pending` and `rule_states[].hot_seconds` expose this wait. Unchanged rules keep timers and activation across config reloads; changed rules and a restarted runner start fresh.

Optional global `hook` is null/absent by default, or `{"program":"/absolute/path/to/executable","timeout_seconds":10}`. It explicitly authorizes that local program to run as the current user when a rule becomes active. It receives one newline-terminated JSON `rule_triggered` event on stdin; no shell or dynamic arguments are used. Events include an ID, rule, temperature, requested target, control state and simulated flag; activation is not proof of physical actuation. One worker, a 16-event queue and a 0.1–60 second timeout isolate hooks from control. A full queue drops new events; failures appear under `hook` in `rules status`, never retried automatically. Equivalent config rewrites do not resend; restarting the runner can produce a new event after a full hot interval. Disabling rules/changing the hook cancels pending/running jobs. Stopping restores owned control before hook cleanup. Explicit demo hooks receive `simulated:true`; notification adapters must suppress real sends for demo events. Configure trusted programs only; keep credentials outside the rules JSON. Confirm recipient, sender identity and message template before enabling a real messaging hook.

Read current rules, prepare the requested JSON, run `rules validate --file /absolute/input.json`, then `rules apply --file /absolute/input.json --if-revision REVISION --wait 8`. `rules apply --stdin` accepts a JSON body without a temporary file. Validation failure preserves existing bytes; CONFIG_CONFLICT requires reloading and merging the other edit. Use the CLI for writes so change history and revision checks are preserved. For an enabled curve follow the checked workflow above. A running native app or foreground `rules run` reloads it. `rules enable --wait 8` and `rules disable --wait 8` change the existing configuration.

Read `rules status` afterward. Keep saved, loaded, running, active and `control_confirmed` distinct. Saving an enabled file does not start an absent runner. The native app owns its runner, including while only its menu bar remains; a standalone `rules run` is foreground and `--parent-watch` stops on stdin EOF. Keep consuming its output through `rules_finished`, `automatic_mode_verified: true` and exit code 0 when stopping. That flag covers this runner's outstanding writes; it does not claim other controllers are in auto. Do not start unobserved detached control processes or add launch agents without a user request.

Rules consume only valid identified overview points, excluding unknown and calibration/reference readings. Missing/stale data or invalid JSON releases owned control. External manual control is not taken over; an external auto request pauses rules until explicit reapply/enable. While the runner is alive and samples stay fresh, an enabled curve or threshold rule keeps the fan; that session has no 3600-second cap. `fans set` remains a separate bounded command of 1–3600 seconds. The independent guardian uses a five-second heartbeat lease; no valid samples means no renewal. The bundled service is reconciled on App upgrade/startup; macOS may require approval. On known freshness/lease interruptions, the runner reports recovering, verifies auto and waits for two consecutive fresh valid samples before reacquiring. External auto, unknown stops, ownership and restoration failures remain latched; check last_interruption and pause_code. A bounded session that reaches its deadline during hardware readback ends as expiry and restores automatic mode; it is not a confirmation failure. Never claim this is hardware thermal protection or that simulated tests prove real actuation.

## Agent-editable Hook script files

AgenticFan 0.4.4 adds `hook show`, `hook apply`, `hook validate` and `hook status`. Verify the installed version and `schema` first; upgrade the CLI/app/bundled skill together before using these commands. The native editor invokes these same CLI operations. Do not use GUI automation to edit the script when these commands are available.

1. Run `agenticfan hook show` (optionally `--config /absolute/rules.json`). It returns `script.path`, `content`, `exists`, `editable`, `executable`, byte `revision`, and `settings.rules_revision`, enablement and timeout. For a new profile it reports the fixed `hooks/threshold-hook.sh` path beside the rules file and a no-action template without creating it. The missing-file revision is the literal `missing`. Existing UTF-8 scripts are edited at their original path. `--default` selects the managed file explicitly; selection alone does not switch an existing Hook.
2. Edit the returned content or prepare a local draft. Input to `hook apply/validate --stdin` and `--file` is raw UTF-8 script code, **not JSON**. Preserve the user's intended interpreter and business logic. Shebang-free or empty drafts receive `#!/bin/sh`; save sets owner execute permission. Binary, linked and oversized files are not replaced as text; report their `script.issue` or use an explicitly requested default-file replacement.
3. Run `hook validate --file /absolute/draft.sh` or `hook validate --stdin`. Validation never executes the Hook or its custom interpreter. Saved-file validation without input also checks existence, permissions and interpreter availability. Fixed system sh/bash use no-execution parsing; Python uses this CLI's AST grammar. Unsupported syntax is explicitly `syntax.status: unsupported`; inspect warnings, including environment-dependent interpreter lookup. Validation does not prove runtime dependencies, external-service access or business effects. Invalid checks return exit 2 with `error.details.validation`.
4. Save with both observed revisions:

```sh
agenticfan hook apply --file /absolute/draft.sh \
  --if-revision <script.revision> \
  --if-rules-revision <settings.rules_revision>
```

`--stdin` can replace `--file`. This preserves existing Hook enablement and the global temperature-rule switch. If the user authorized activation, add `--enable --timeout-seconds 15 --wait 8`; use the user's requested timeout. Enabling an already saved file without changing content also requires both revisions. `hook apply --disable --if-rules-revision <revision>` removes the Hook setting but retains the file and other rules; no script revision is required for disabling without a content write. Do not turn on temperature rules implicitly. Editing an already enabled script changes the code used by the next event processed by the runner, even if its rules JSON is unchanged.

On `HOOK_CONFLICT` or `CONFIG_CONFLICT`, reread, merge and retry; do not force-overwrite. `HOOK_BUSY` means another writer is active. Script and rule files are separate: `HOOK_APPLY_PARTIAL` reports exactly which writes succeeded; reread both instead of assuming rollback. The receipt includes `script_saved_revision`, `rules_revision`, `rules_generation`, `settings_saved` and `rules_loaded`. A settings load is not a script execution. Apply never runs a test event.

5. Run `hook validate` against the saved file, then `hook status`. Status omits code, and returns validation, `execution.runner_running`, runner state, settings loading and `last_result`. Check `script.revision` against the apply receipt. `last_result` includes the program, exit result, timestamps, duration, and `script_revision`/`script_revision_after` observed around execution. `last_observed_revision_matches_current` is null without comparable evidence; true is not proof of business success or an immutable execution snapshot. External editors may race, and unsupported/large executables may have no revision observation. Report saved, validation, running and actual execution separately.

Keep default scripts side-effect-free. Do not lower real temperature thresholds or execute an arbitrary Hook merely to test setup. A synthetic event flag is input data, not a sandbox; custom code can still perform real actions. Use only authorized destinations and actions when arranging an explicit end-to-end test. `rules validate` checks rule JSON structure; it does not replace `hook validate`.

## Control with user authorization

First read the actual limits and mode. Check `agenticfan helper status` and `ready`. The service ships in the app; explicit fan commands initiate setup when needed. `helper install` is also an explicit activation entry point. Let the user approve AgenticFan in macOS System Settings when required; first enrollment separately authorizes the local UID. The installer reconciles a previously enabled service, and migrates the 0.4.5 job only when idle. Do not configure passwordless sudo or register a service during isolated installation. For a task authorizing a specific target and duration, invoke:

```sh
/absolute/path/to/agenticfan fans set --fan 0 --rpm 3000 --duration 30
```

The numbers above are an example, not a universal recommendation. Choose only user-authorized, positive RPM within the selected fan's reported limits and a finite duration of 1–3600 seconds. Resolve missing control parameters with the user rather than inventing an autonomous temperature policy. Native writes go through the installed helper. Read-only monitoring does not require it. Helper access is granted to the installing local user, including agent processes belonging to that user.

Keep consuming the process output until it exits. `control_started` means the target was written; `control_confirmed` means actual RPM reached tolerance. Success requires `control_finished`, `automatic_mode_verified: true`, and exit code 0. Do not background an unobserved session or claim completion after the first event.

For an authorized request to stop manual control:

```sh
/absolute/path/to/agenticfan fans auto --fan all
```

Then read `fans` again. Exit code 7 means restoration was not verified; surface it promptly. Do not silently enable `--experimental-ftst`. A readable control interface is not evidence that physical actuation has been validated on this Mac.

## Report accurately

Distinguish application installation, monitoring results, and fan-control validation. The guardian attempts restoration on expiry, cancellation or loss of its CLI parent, but cannot guarantee restoration if the guardian or kernel fails. Never describe AgenticFan as a hardware thermal-protection mechanism.
