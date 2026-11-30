# Supported Apps Reference

| App | process | port | checkin mechanism | notes |
| --- | --- | --- | --- | --- |
| Trae CN | `Trae CN` | 9410 | startup auto-pops a daily checkin dialog in the workbench DOM; button text is server-driven, usually 「签到」; done text 「已签到」 | Electron; default exe `%LOCALAPPDATA%\Programs\Trae CN\Trae CN.exe` |
| Qoder CN | `Qoder CN` | 9411 | app menu 「打开用户菜单」→「权益中心」→ iframe popup 「领取」(+100 Credits) | refreshes 10:00 UTC+8 → config uses `refreshAt: "10:05"`; credits valid 30 days |
| WorkBuddy | `WorkBuddy` | 9413 | bubble card in a closed shadow DOM carousel → `bubble: true` flow; verify via `localStorage['pcfc.lastClaimBjDay']` | default exe `D:\Program Files\WorkBuddy\WorkBuddy.exe` |
| 豆包 (Doubao) | `Doubao` | 9414 | first daily login pops a bottom-left checkin entry | the debug-port-capable exe is the `app\Doubao.exe` inside the install dir, not the launcher |
| Tuanjie Cowork | `cowork` | 9415 | bottom-left daily card, button 「今日签到」, auto-dismisses ~5s after claiming; persistent verify via `localStorage['codely.dailyCheckinCard.handledDays']` (`lsKey`) | **Tauri/WebView2** → `webview2: true`; the `--remote-debugging-port` CLI flag does NOT work, the tool sets `WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS` before launch; remove the app's own HKCU Run autostart or the tool can never manage it |

## Finding real install paths

- Check the running process: `Get-Process | Where-Object ProcessName -match '<name>'` → `Path`.
- Search common roots: `%LOCALAPPDATA%\Programs`, `C:\Program Files*`, `D:\`, `HKCU\Software\Microsoft\Windows\CurrentVersion\Run` (autostart entries usually point at the exe).
- If an app is running without a debug port, the tool SKIPs it. Close the app and re-run `checkin.ps1 -Mode run -Only '<name>'`.

## Result rules

- Each app keeps a per-day stamp `logs\lastrun_<app>.txt`. OK / ALREADY / NOTFOUND
  write the stamp; SKIP / FAIL / UNVERIFIED do not, so a later trigger retries.
- The scheduled task has two triggers (logon + daily 10:05). Early-refresh apps
  finish at logon; `refreshAt` apps run at the second trigger.
- `checkin.ps1` must stay ASCII-only inside comments: Windows PowerShell 5.1
  parses BOM-less UTF-8 as GBK and Chinese comment bytes can swallow newlines
  and break the parser.

## Troubleshooting

- `FAIL ... debug port never came up` — wrong `exe` path, or the app swallows
  launch args (e.g. a launcher exe). Point `exe` at the real binary.
- Always `NOTFOUND` for one app — the entry text is server-driven. Open the
  app manually, find the real button text, add it to `actions` (exact text).
- Repeatedly `UNVERIFIED` — the claim works but no `done` text appears. Add
  the post-claim text (e.g. 「已签到」) to `done`.
- Dashboard (optional): `node server.js` → `http://127.0.0.1:9420`; it only
  listens on 127.0.0.1.
