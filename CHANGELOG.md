# Changelog

## Unreleased

## 0.4.11 — 2026-12-31

- Wait for the exact final target feedback in packaged curve smoke tests before requesting automatic-mode restoration. Keep the unpublished 0.4.10 candidate tag; publish the next patch instead.

- Keep the original control failure in rules status. Resume an interrupted curve only after two fresh automatic-mode readings and the guardian ownership checks. Respect external stops and conflicts.

## 0.4.9 — 2026-12-29

- Sign the runtime libraries and fan control worker before building the native service. Verify that the notarized DMG contains the exact worker the service expects. Fan control policies are unchanged.

## 0.4.8 — 2026-12-28

- Connect Codex or Claude Code from the app, analyze a bounded workload, compare a local draft against observed RPM, and undo the last matching policy change. Checked curve application verifies the device, runner and service.

- Show the menu bar, available readings, fan limits and login setting on first launch. Open a curve draft directly, separate timed controls, and return to system automatic from the menu while retaining saved nodes. Show live feedback after applying and preserve RPM on horizontal drags.

- **Contributor guide.** Explain how agents in Tingjun Workspace keep confirmed product decisions up to date in local notes.

- **Contributor guide.** Clarify when to open a pull request and how to continue local work in the same worktree.

- Use `main` as the default branch for CI, installation instructions and in-app documentation links.

- Move official website maintenance and deployment to the shared websites repository.

- Restore the original website layout and keep the existing installation prompt available to keyboard users.


## 0.4.7 — 2026-11-15

- Validate wire protocol 3 in the packaged service smoke check so the leased-control app can complete DMG build and installation verification.
- Keep an enabled temperature curve or threshold rule in control for the life of the running app. Rule sessions use the heartbeat lease and no longer expire after 3600 seconds or pause when a readback crosses that deadline. Manual `fans set` stays limited to 1–3600 seconds. The menu bar restarts a rules runner that exits after verified automatic mode, and stops retrying when restoration is unverified.
- Let the website fill the browser width and adapt its opening layout to the available height, including wide monitors and phone orientations.
- Download the current stable Apple Silicon DMG from the website and show fan-equipped Mac compatibility before installation.

## 0.4.6 — 2026-11-01

- Reject a bundled Python runtime that cannot load on the supported macOS 15 minimum.
- Bundle the permission-isolated fan service and manage registration, idle upgrades and migration from 0.4.5 with the app. Preserve the existing user grant, rules, curves and Hooks. Recover known sampling/lease interruptions after verified automatic mode and two fresh observations; leave external stops and hardware failures paused.

## 0.4.5 — 2026-11-01

- Fix curve tracking feedback in 0.4.5: report fresh hardware observations of the applied target independently of pending requests, expire stale feedback, and revoke confirmation when RPM drifts after an earlier success. Keep exact sequence confirmation and continuous mismatch deadlines. Show applied/actual RPM and tracking state in the native UI; stop retaining healthy feedback after control ends.

## 0.4.4 — 2026-10-31

- Add an editable temperature/RPM curve with draggable nodes, numeric add/edit/delete controls, linear interpolation, endpoint clamping and smooth time-based RPM changes. Native UI and CLI share revision-protected configuration; keep system automatic mode and existing threshold rules. Retarget the same leased guardian session, validate every node against fan limits, and tie confirmation to update sequences without extending control deadlines.

- Share Hook file discovery, atomic writes, independent revision checks, non-executing validation and status between the native editor and new `hook show/apply/validate/status` CLI commands. Execution receipts report file revisions observed before and after execution and remain available after the runner stops; update the machine-readable contract and bundled Agent skill.

- Make general-purpose threshold Hooks visible in the main window and menu bar, with a directly editable script file that starts as a no-op template. Save code without choosing a path or setting executable permissions; preserve existing text scripts, detect external edits, and show event JSON, timeout and execution status.
- Retry unsuccessful first-launch login-item registration on a later launch while preserving explicit and system opt-outs; explain that login startup resumes saved rules and custom Hooks.

- Simplify daily CI to one Python version and one core gate while retaining the macOS DMG build and installation contract.

- Standardize squash PR merging and automatic remote task-branch deletion while retaining local branches and worktrees for the existing archive workflow.

## 0.4.3 — 2026-10-25

- Keep control confirmation tied to the current fan and requested RPM when a higher-priority rule replaces an active target.

- Add continuously observed high-temperature trigger delays and opt-in fixed-program rule hooks with bounded asynchronous execution, status reporting and a dry-run-first Lark CLI example.

- Show the native app and menu bar with labeled demonstration data, make the signed DMG easier to find, and improve mobile installation text and link previews.

- Clarify the Agent installation prompt, current-Agent Skill selection and installed CLI path while retaining read-only hardware acceptance.

- Point the Clash Verge Monitor website link to its renamed canonical domain.

- Update the related-project website link label to Clash Verge Monitor.

- Correct the stale AgenticFan product name in website design QA documentation.

- Add the project MIT license, retain it in the app and DMG, and document the separate third-party code and font licenses.

## 0.4.2 — 2026-10-23

- Install the public stable Release anonymously, pin its downloads to one tag, and require Gatekeeper verification; retain explicit development builds and isolated installation checks.


- Refresh the product website with the timmyagentic visual style while preserving installation, download and documentation paths.

- Add the public AgenticFan website with installation guidance, compatibility limits and deployment configuration.

- Rename the product to AgenticFan and the repository to agentic-fan. The app, CLI, Python module, skill, configuration and Helper identifiers use the new name directly, without legacy aliases or migration.

Version **0.4.2** follows the previous release, 0.4.1.
The earlier 0.5.0/0.5.1 development version labels were never published and are
corrected here; existing release tags and historical measurements are unchanged.

### Added

- Shared, editable temperature rules with bounded control and automatic restoration.
- Login-item settings and continued monitoring when the main window is closed.
- Repository contribution, review, merge and release rules adapted from QuotaMonitor,
  a PR template, bilingual changelogs, and a CI check enforcing patch-sized updates.

### Fixed

- Unbounded temporary JSON retention and queued samples in native monitoring.
- Intermittent native model test termination and isolation of user rules during
  packaging smoke tests.

### Version policy

- Routine updates keep the published version or target its next patch. Minor and
  major increments require explicit user authorization recorded in the PR.
