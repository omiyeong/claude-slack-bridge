# claude-slack-bridge

[![check](https://github.com/omiyeong/claude-slack-bridge/actions/workflows/check.yml/badge.svg)](https://github.com/omiyeong/claude-slack-bridge/actions/workflows/check.yml)
[![license](https://img.shields.io/github/license/omiyeong/claude-slack-bridge)](LICENSE)
![platform](https://img.shields.io/badge/platform-Windows-0078d4)
![powershell](https://img.shields.io/badge/PowerShell-5.1-5391fe)

[中文](README.md) | English

Take over Claude desktop app sessions (Code tab) from Slack. Use `/claude` to connect a session to your DM; its replies, questions and permission requests show up in a thread, and whatever you reply there is typed back into the same session on your PC. Walk away, keep working.

Windows only. Pure Windows PowerShell 5.1 and .NET Framework, no dependencies to install.

> Personal project. Not affiliated with Anthropic or Slack.

<p align="center"><img src="docs/screenshot.jpg" alt="A session thread in a Slack DM: recent messages, Claude's reply and a question with answer buttons" width="640"></p>

## Features

- **Pick a session with `/claude`**: a dropdown in your DM lists every non-archived desktop session, grouped by project (sessions without a folder get their own group), most recently active first. Pick one to connect: a new thread opens with its last 5 messages.
- **Pushes while connected**: every stop, question and permission request of a connected session goes to its thread. Sessions that aren't connected never post to Slack.
- **Reply from Slack**: thread replies are pasted into the right session. If the session is busy the reply is queued (⏳) and marked ✅ once delivered.
- **Buttons**: answer questions (single, multi, free text) and allow/deny tool permissions right in Slack.
- **Auto disconnect**: after the session has been quiet for an hour it disconnects and says so in the thread. Replying in that thread reconnects it; `/claude` again opens a fresh thread.
- **`/slack` on the desktop**: typing `/slack` in a session does the same as picking it in Slack.

Thread titles are `project.session-title`; sessions without a folder show just the title, worktree sessions use their repository name.

## How it works

```
Claude desktop ──hooks──▶ spool dir ──▶ listener (resident) ◀──Socket Mode──▶ Slack
       ▲                                     │
       └──────── open session, paste, Enter ◀┘
```

- Hooks only write events to a spool directory; they never call Slack and never slow the session down.
- The listener is the only process talking to Slack, over Socket Mode straight to Slack's servers: no public endpoint, no Slack desktop app needed.
- The session list comes from the metadata the desktop app keeps per session (`%LOCALAPPDATA%\Claude-Data\...\claude-code-sessions\`), so sessions that never fired a hook are listed too.
- "Quiet" is measured from the last write to the session transcript, so a session that is still working is never cut off.
- For connected sessions, questions and permissions go through the `PermissionRequest` hook, which blocks for up to 9 minutes waiting for your Slack answer, then falls back to the desktop dialog.
- Before typing, the listener waits until you've been idle for 30 s and checks the session has no open dialog.

## Requirements

- Windows 10 1809+ or Windows 11
- Claude desktop app, sessions in the Code tab
- A Slack workspace where you can create apps (free plan is fine)

## Install

1. **Create the Slack app**: Create New App → From a manifest, paste `manifest.yml`, install to your workspace. The manifest includes the `/claude` slash command. If you already have the app, replace its App Manifest with the new `manifest.yml` and reinstall (it adds the `commands` scope).
2. **Tokens**: the Bot Token (`xoxb-`) from OAuth & Permissions; an App-Level Token (`xapp-`) with `connections:write` from Basic Information.
3. **Config**: copy `.env.example` to `%USERPROFILE%\.claude-slack-bridge\.env` and fill in both tokens and your own Slack member ID.
4. **Register the background task and `/slack`**:

   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -RegisterTask
   ```

   This registers the logon task `claude-slack-bridge` (hosted by headless `conhost`, no window), installs `/slack` into `~/.claude/commands`, and prints the hooks config.

5. **Hooks**: merge the printed `Stop` / `PermissionRequest` / `Notification` / `UserPromptSubmit` entries into `hooks` in `~/.claude/settings.json`.
6. **Start**:

   ```powershell
   Start-ScheduledTask claude-slack-bridge
   ```

   `%USERPROFILE%\.claude-slack-bridge\logs\listener.log` should show `Socket Mode 已连接` (connected). Type `/claude` in Slack and the session picker should appear in your DM.

## Configuration

Optional keys in `.env`:

| Key | Default | Meaning |
|---|---|---|
| `CONNECT_IDLE_SECONDS` | 3600 | Quiet seconds after which a connected session disconnects |
| `INJECT_IDLE_SECONDS` | 30 | Idle seconds required before typing into a session |

Runtime data (state, spool, pending questions, logs) lives in `%USERPROFILE%\.claude-slack-bridge\`.

## Uninstall

```powershell
Unregister-ScheduledTask claude-slack-bridge -Confirm:$false
```

```powershell
Remove-Item "$env:USERPROFILE\.claude\commands\slack.md"
```

Then remove the four hooks pointing at `hook.ps1` from `~/.claude/settings.json`, and delete `%USERPROFILE%\.claude-slack-bridge\` if you no longer need the data.

## Known limitations

- Only desktop app sessions are relayed; `claude` in a terminal is ignored.
- Question/permission buttons expire after 9 minutes; after that, handle it at the PC.
- Slack turns straight quotes into curly ones; wrap commands in backticks to send them verbatim.
- The session list relies on the desktop app's undocumented metadata format; if an update breaks it, only sessions that fired a hook are listed.
- A session you haven't connected won't notify you when it finishes; check its activity time in `/claude`.
- Typing brings the desktop app to the foreground and borrows the clipboard briefly (restored afterwards).
- Messages and docs are in Chinese.

## Contributing

Issues and PRs welcome. See [CONTRIBUTING.md](CONTRIBUTING.md), report security issues per [SECURITY.md](SECURITY.md), changes in [CHANGELOG.md](CHANGELOG.md).

## License

[MIT](LICENSE)
