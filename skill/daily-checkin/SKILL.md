---
name: daily-checkin
description: Set up and run a Windows daily auto-checkin tool that claims AI app credits (Trae CN, Qoder CN, WorkBuddy, Doubao, Tuanjie Cowork). Use when the user says 签到, 领积分, 自动签到 or wants daily point claiming. Not for macOS or Linux.
---

# Daily Checkin Setup

Claim daily credits from AI desktop apps automatically. Everything runs locally
via Chrome DevTools Protocol — no account passwords are read or stored.

## Steps

1. **Prerequisites** — Windows 10/11, `node.exe` on PATH (`node -v` must work),
   PowerShell 5.1+. Stop if any is missing.

2. **Install dir** — default `%USERPROFILE%\daily-checkin`. Confirm with the
   user if they prefer another folder, then copy EVERYTHING from this skill's
   `assets/` into it (checkin.ps1, cdp.js, install.ps1, detect_apps.ps1,
   server.js, apps_config.example.json, public/).

3. **Configure** — run `powershell -NoProfile -ExecutionPolicy Bypass -File detect_apps.ps1`
   in the install dir. It auto-detects installed clients (running processes,
   well-known install dirs on all fixed drives, Start Menu/Desktop shortcuts,
   registry uninstall entries) and writes `apps_config.json`; undetected apps
   are disabled. Only for apps still missing afterwards:
   - Verify the app is actually installed; keep `enabled: false` for missing ones.
   - Fix `exe` manually (default paths and how to detect them
     are in [references/apps.md](references/apps.md)).
   - Keep ports unique (one per app); change them if they collide with anything.
   - Only edit `exe`, `enabled`, `port` unless the user asks for rule changes.

4. **Register automation** — run
   `powershell -NoProfile -ExecutionPolicy Bypass -File install.ps1`.
   This registers scheduled task `DailyCheckin` (fires at logon + daily 10:05).
   Verify with `Get-ScheduledTask -TaskName DailyCheckin`.

5. **First run** — run
   `powershell -NoProfile -ExecutionPolicy Bypass -File checkin.ps1 -Mode run -Force`,
   then read `logs\checkin.log` (UTF-8) and report each app's `RESULT` line.
   Optional: `node server.js` starts a local dashboard at
   `http://127.0.0.1:9420` (toggles, per-app runs, rule editing, live log).

## Interpreting results

- `OK / ALREADY` — claimed or already claimed today. Success.
- `NOTFOUND` — no checkin entry found this run. Usually means the daily popup
  did not appear (already consumed or no activity). NOT a failure.
- `CLICKED ... UNVERIFIED` — clicked but the completion text was not seen.
  Usually fine; next day's run will confirm via ALREADY.
- `SKIP (already running without debug port)` — the app was already open, the
  tool refuses to touch user-owned instances. Close the app and re-run, or let
  tomorrow's logon run handle it.

## Constraints

- Never kill user-launched app instances; only the tool closes apps it started.
- Do not run two checkin passes concurrently (per-app stamps + single-run lock).
- Qoder credits refresh at 10:00 UTC+8; `refreshAt` skips earlier runs so the
  previous day's claimed state is not mistaken for today's.
- `apps_config.json` contains machine-specific paths — never commit it; the
  repo ships `apps_config.example.json` instead.

Details, per-app quirks and troubleshooting: [references/apps.md](references/apps.md)
