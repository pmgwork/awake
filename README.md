# Awake

**English** | [日本語](README.ja.md) | [简体中文](README.zh-CN.md)

A macOS menu bar app that keeps your Mac awake while AI coding agents are running — even with the lid closed.

![Platform](https://img.shields.io/badge/platform-macOS%2026%2B-black)
![Latest release](https://img.shields.io/github/v/release/PMGWork/awake)
![License](https://img.shields.io/badge/license-MIT-blue)

## Features

- **Agent-driven keep awake** — follows Codex, Claude Code, Antigravity, and OpenCode through their own hook events. No process polling.
- **Independent controls** — enable agent, download, and rendering conditions together, and optionally start manual Keep Awake for a fixed duration (15m–2h) or indefinitely.
- **Cooling** — optional fan control while Keep Awake is on with the lid closed, plus manual cooling in any display setup (Apple Silicon). With an external display connected and the lid closed, automatic cooling leaves fans to macOS. Cooling can also follow rendering in Blender, Adobe After Effects, Adobe Media Encoder, and Houdini.
- **Battery protection** — turns Keep Awake and automatic cooling off and restores automatic fan control at a configurable battery level (Off, 5–25%, default 20%). Automatic starts stay paused below that level, but you can still start Awake manually.
- **Display control** — **Keep Screen On** keeps an available display on during a session and prevents the screen saver and automatic idle lock. You can still lock the Mac manually.
- **Closed-lid Low Power Mode** — optionally turns on macOS Low Power Mode while the lid is closed during a session, and restores your previous setting afterwards.
- **Notifications** — tells you when Awake stops automatically or a protection mechanism fails.
- **In-app updates** — checks GitHub Releases and installs new versions inside the app (Sparkle, EdDSA-verified); no account required.

## Requirements

- macOS 26 (Tahoe) or later. macOS 27 (Golden Gate) is supported; macOS 27 itself runs only on Apple silicon.
- Apple Silicon Mac recommended: closed-lid fan control is built for Apple Silicon. The other features also work on Intel Macs running macOS 26.
- The app UI is available in English and Japanese.

## Installation

1. Download `Awake-x.y.z.zip` from the [latest release](https://github.com/PMGWork/awake/releases/latest). Each release also includes `Awake-x.y.z.dmg`, which opens as a drag-to-Applications window.
2. Unzip it and move `Awake.app` to `/Applications`.
3. Builds are not notarized (no paid Apple Developer account), so the first launch needs one Gatekeeper step:
   - Try to open `Awake.app` once and dismiss the warning, then go to **System Settings → Privacy & Security**, scroll to **Security**, and click **Open Anyway**, or
   - Clear the quarantine attribute: `xattr -r -d com.apple.quarantine /Applications/Awake.app`
   - With the DMG, macOS asks for the same approval of the disk image when you open it (that dialog has no *Open* button; use **System Settings → Privacy & Security**), then for the app after copying it to `/Applications`.

Beta releases are marked **Pre-release** on the [releases page](https://github.com/PMGWork/awake/releases) (for example, `v0.6.0-beta.1`). Enable **Settings → General → Receive Beta Updates** to include them in in-app update checks. This is off by default. The beta feed includes stable releases too, so you can update to the matching stable version when it is released. Turning the setting off stops future beta updates and does not downgrade your installed version. You can also install a beta manually using the steps above.

Awake runs only in the menu bar (no Dock icon).

## Usage

- **Left-click** the menu bar cup to open the menu. **Right-click** to start or stop manual Keep Awake. The cup fills with orange while manual Keep Awake is active (or monochrome when started automatically), and shows a top-right blue dot while cooling is active.
- Automatic Keep Awake: each condition has its own ON/OFF switch. All three can be enabled together; the Mac stays awake while any automatic condition or manual Keep Awake is active. An orange dot indicates an active condition. Hover over a condition to see whether it is waiting or keeping the Mac awake. Agent, download, and rendering details appear while that condition is active.
  - *While Agent Is Running* — keeps the Mac awake while a linked agent has an active session. Settings → Keep Awake → **Keep Awake After Agents Finish** extends this after the last agent finishes (default: 3 minutes; Off, 1, 2, 3, 5, or 10 minutes). New activity resets the countdown; turning this condition off ends its contribution immediately. The battery cutoff stops all Keep Awake. Earlier saved durations are preserved.
  - *While Downloading* — watches a folder (default `~/Downloads`) for unfinished downloads.
  - *While Rendering* — keeps the Mac awake while a monitored app (Blender, Adobe After Effects, Adobe Media Encoder, or Houdini) is rendering. Configure monitored apps and integrations in Settings → Monitor.
- Manual Keep Awake: choose a preset (∞ for Indefinitely / 15m / 30m / 1h / 2h, remembered across launches), then start or stop it independently. When the timer ends, enabled automatic conditions continue to work.
- Existing installs preserve the previously selected automatic condition and its paused state. Other conditions stay OFF until enabled.
- Settings:
  - **General** — language (system default, English, or Japanese), launch at login, notifications, and updates.
  - **Keep Awake** — Keep Screen On, closed-lid operation, Low Power Mode with the lid closed, and battery cutoff.
  - **Monitor** lets you select agents, rendering apps and a download folder. Turning on an unlinked agent or Blender asks you to link it. For After Effects, you can choose to monitor only `aerender`.
  - **Cooling** — separate automatic and manual fan speeds, and the "Only When Plugged In" option for automatic cooling.
  - **Permissions** — install, update, or remove the shared helper.

## Command line

The app bundles an `awake` command. After moving Awake.app to `/Applications`, add it to your PATH once:

```sh
mkdir -p "$HOME/.local/bin"
ln -s /Applications/Awake.app/Contents/Helpers/awake "$HOME/.local/bin/awake"
```

Ensure `~/.local/bin` is on your PATH. If that command name already exists, choose another location instead of replacing it. The symlink continues to work after app updates at the same location. Remove the symlink to uninstall the command.

```sh
awake start                 # Start using the selected manual mode
awake start --duration 30m  # Start for 30 minutes
awake stop                  # Stop manual Keep Awake
awake stop --all            # Stop manual Keep Awake and turn off automatic conditions
awake status                # Show state, mode, remaining seconds, and sleep-prevention health
awake status --json         # Machine-readable status (ISO 8601 timer end date)
awake --help
```

The command launches its containing app in the background if needed and controls the same session shown in the menu bar. `start` uses the selected manual mode unless `--mode` or `--duration` is given; `start --duration` selects For Duration and saves the duration. Repeating `start` resets the manual timer while preserving automatic conditions. Durations accept positive whole numbers followed by `s`, `m`, or `h`, up to 7 days. `stop` ends only manual Keep Awake; `stop --all` also turns all automatic conditions OFF. Cooling remains independent. CLI starts follow the same rules as manual starts, including the low-battery override. Existing hardware permissions still apply. Status includes the actual sleep-prevention health; an active session can report degraded or failed protection. Commands return 0 on success and nonzero on invalid input, connection failure, or a rejected command. The CLI requires the app and a logged-in macOS GUI session.

Actions print a one-line result. Input errors stay brief; `awake --help` shows the full help. Use `status` for details or `status --json` for scripts.

Mode selection, automatic switches, and cooling are also available:

```sh
awake auto agent on
awake auto download off
awake auto render on
awake mode timer --duration 1h
awake start --mode indefinitely
awake cooling start --mode indefinitely
awake cooling start --duration 10m
awake cooling auto awake on
awake cooling auto render on
awake cooling speed automatic 75
awake cooling speed manual 60
awake cooling stop
awake cooling stop --all
awake cooling status --json
```

Manual Keep Awake and manual cooling modes accept `indefinitely` and `timer`. `awake mode` and `awake cooling mode` without a value show the current state. `status --json` reports the selected manual mode (`indefinitely` or `timer`) in `mode`, and the selected manual cooling mode in `cooling.mode`. Selecting `timer` or `indefinitely` stops only the previous manual session and waits for Start. `awake start --mode timer` and `awake cooling start` use the saved duration when `timer` is selected. `awake auto <agent|download|render> <on|off>` and `awake cooling auto <awake|render> <on|off>` toggle each automatic condition independently without changing manual sessions or the other conditions. `cooling stop` stops only manual cooling; `cooling stop --all` also turns off both automatic cooling switches. A duration implies `timer`; combining a duration with `indefinitely` is rejected.

Cooling durations match the app presets: `5m`, `10m`, `15m`, or `30m`. Automatic speeds accept `50`, `75`, or `100` percent. Manual speeds accept `40`, `50`, `60`, `75`, `80`, or `100` percent. Starting cooling, enabling automatic cooling, or changing speed requires the installed helper; CLI commands do not install it or request authorization. Battery protection, the lid state, and external-display rules still apply. A rejected start leaves the selected mode and timer unchanged. `status` includes nested `cooling` state: `armed` means either automatic or manual cooling is enabled, `active` means policy currently requests cooling, and `fanControl` reports the controller's applied mode (`auto` or a percentage), not a measured RPM. Fan commands are asynchronous; inspect `status` again to see the result and any error. Keep Awake's `waitingForActivity` indicates that automation is enabled while Keep Awake is idle. `manualActive`, `agentMonitoringEnabled`, `downloadMonitoringEnabled`, `renderMonitoringEnabled`, `agentActive`, `downloadActive`, and `renderActive` report the independent Keep Awake controls. `automaticEnabled` / `automaticActive`, `renderEnabled` / `renderActive`, and `manualArmed` / `manualActive` report each cooling state separately. Cooling commands leave Keep Awake independent.

## Agent integrations

Awake links a provider by adding the bundled `AwakeHookBridge` command (installed at `~/Library/Application Support/Awake/bin`) to that provider's own configuration:

| Provider | Configuration file |
| --- | --- |
| Codex | `~/.codex/hooks.json` |
| Claude Code | `~/.claude/settings.json` |
| Antigravity | `~/.gemini/config/hooks.json` |
| OpenCode | `~/.config/opencode/opencode.json` (or `opencode.jsonc`), plus a plugin in `~/Library/Application Support/Awake/integrations/opencode` |

- Only entries owned by Awake (marked with `--owner pmgwork.awake`) are added or removed.
- Before the first change, Awake backs up the original file next to it as `<file>.awake-backup`. If the file is a symbolic link, Awake updates its target and keeps the link in place.
- To unlink, choose **Unlink** from the circled **…** next to the agent in Settings → Monitor. This removes only Awake’s entries and stops monitoring that agent. Other agents and manual timers continue. The same menu offers **Reinstall** and **Test**. Test checks the required hooks or plugin configuration and verifies event delivery. If the status is **Needs repair**, choose **Repair**.
- Monitoring uses filesystem change notifications and cached session snapshots to keep idle CPU usage low. Pausing or disabling a monitor stops its watcher.
- Awake removes a session from the running list as soon as it detects that the agent has finished or was interrupted. If it cannot confirm this, it removes the session after 15 minutes without further events following a tool completion. If no other agents are running, the configured grace period starts then.
- Choosing **Reinstall** for a linked agent keeps monitoring on or off as you set it.
- If you linked Antigravity or OpenCode in an earlier version, choose **Reinstall** from the **…** menu next to each agent in Settings → Monitor to update the hooks or plugin that report tool starts and completions.
- If you already linked a native installation of Claude Code 2.1.335 or later, choose **Reinstall** from the **…** menu next to Claude Code in Settings → Monitor to add the `Interrupt` hook.
- Session events are stored as JSON files under `~/Library/Application Support/Awake/agent-sessions/v1` (permissions 0700). The latest event per session is retained after completion to reject delayed older events, and is replaced when a new turn starts.

## Cooling

Automatic cooling follows Keep Awake; manual cooling runs independently. Both can be enabled together: choosing a manual duration leaves the automatic switch unchanged. Manual cooling uses the manual fan speed while it runs; automatic cooling continues afterward if its conditions apply. Use the **While Keep Awake Is On** switch for automatic cooling. For manual cooling, choose a duration (∞ / 5m / 10m / 15m / 30m), then click or drag the slider to **40%, 60%, 80%, or 100%**. Cooling starts on release. Changing speed preserves the remaining time. **Auto** stops manual cooling and leaves automatic conditions unchanged. The slider also shows 50% or 75% when that speed is active through Settings or the CLI. Settings → Cooling has separate fan speeds for **Automatic Cooling** (While Keep Awake Is On and While Rendering) and **Manual Cooling** (Indefinitely and For Duration), both defaulting to 100% on new installations. Existing fan-speed settings are carried over to both. While cooling is stopped or paused, macOS controls the fans.

| Mode | Behavior |
|---|---|
| Indefinitely | Fans stay up until you stop cooling |
| For Duration | 5 / 10 / 15 / 30 minutes, then fans go back to macOS |
| While Keep Awake Is On | Follows Keep Awake in every mode, with the lid closed. A 30-minute Keep Awake timer also gives 30 minutes of cooling. Enable or disable it with its switch; it remains independent of manual cooling (default: on) |
| While Rendering | Cools while a supported app is rendering, with the lid open or closed (see below). While it runs, the menu shows which apps are rendering. Turn individual apps on or off in Settings → Monitor. Uses the automatic fan speed and stops at the low-battery cutoff (default: off) |

- Check authorization and install or update the shared privileged helper under Settings → Permissions. Closed-lid operation and fan control use the same helper. It comes with Awake and can be installed without Xcode or Command Line Tools.
- Installing or updating `/Library/PrivilegedHelperTools/pmgwork.awake.smc` (`root:admin`, setuid root) requires administrator authorization. The CLI and automatic cooling never install the helper or ask for an administrator password.
- The helper watches Awake and returns fans to automatic control if Awake exits or crashes. If it cannot confirm the switch to automatic control, it keeps the last target speed and reports an error.
- With **Stay Awake with the Lid Closed** on, the helper enables the macOS `disablesleep` setting while the lid is closed to prevent sleep if you unplug power or an external display. It turns the setting off when you open the lid or Keep Awake stops, provided Awake enabled it. If protection cannot be confirmed, check the warning in the menu or `sleepPreventionHealth` in the CLI. Awake retries failed sleep and Low Power Mode restoration at launch and keeps the warning visible until recovery succeeds.
- Automatic cooling stops when the battery reaches the low-battery cutoff, with a notification, and can't be resumed until the battery recovers or the Mac is plugged in. Indefinite and timed cooling keep running because you started them yourself. Indefinite and timed cooling are not kept after a relaunch.
- "While Keep Awake Is On" option: "Only When Plugged In". Automatic cooling runs only with the lid closed. It includes **Keep Awake After Agents Finish** and stops whenever Keep Awake stops. Saved automatic cooling modes and their paused state are preserved.
- With the lid closed and an external display connected, automatic cooling leaves fan control to macOS; manual cooling keeps running. Awake does not enable Low Power Mode in this state. Automatic cooling resumes when this state ends if Keep Awake is still on.
- Use Remove… in Settings → Permissions to remove the helper. Awake stops the current session, restores automatic fan control, removes the shared helper, and turns off closed-lid operation and cooling.

## Privacy

- Awake detects agent activity from local hook events in `~/Library/Application Support/Awake`. While waiting for a stop event from Codex, Claude Code, or Antigravity, Awake checks up to 64 KiB from the end of the transcript specified by the hook. For Codex, it matches the turn ID. For Claude Code, it checks the timestamp and stop reason of the latest message in the same session’s main conversation. For Antigravity, it checks the last step’s status and whether more tools are scheduled.
- If a Codex session still appears to be running after 15 minutes without events and its hook provided no transcript path, Awake checks the local Codex log database (`logs_2.sqlite`) in read-only mode. It removes the session only if it can match the turn to an exit record for the same thread and server process.
- While waiting for OpenCode v2 to report completion, Awake opens the local `opencode.db` in read-only mode to check the session’s end time and outcome. It does not read conversation content from this database.
- Awake does not store or transmit conversation content or read transcripts or databases of disabled agents. Agent monitoring does not poll the process list or scan project or document files.
- Download detection only looks at file names (`.download`, `.crdownload`, `.part`, …, skipping hidden files) and modification dates in the folder you choose. Such files count only if they changed in the last 10 minutes, so interrupted downloads and leftovers in extracted archives don't keep your Mac awake.
- Render detection runs only while **While Rendering** is on and checks running processes every 3 seconds. Nothing is sent anywhere.
  - Render processes start cooling at once and stop it about 10 seconds after they exit: `aerender` (Adobe After Effects), `husk` and `mantra` (Houdini, including renders started from its window), and Blender started with `-b` and `-f` or `-a`.
  - Blender gives no outside signal for renders started from its window. In Settings → Monitor, turning Blender on for the first time asks before adding `awake_render_monitor.py` to `scripts/startup` of each existing version under `~/Library/Application Support/Blender`. Restart Blender after linking. The script creates a file named after Blender’s process ID in `~/Library/Application Support/Awake/render-sessions` while a render runs. Turning monitoring off keeps the integration. Use the circled **…** next to Blender to reinstall or unlink it, then restart Blender. Unlinking removes only scripts created by Awake. After installing and opening a new Blender version, use **Repair** to add the script to that version.
  - With Adobe After Effects monitoring on, Awake detects `aerender` without linking. To include renders started in the app, choose **Link** when turning monitoring on or from the circled **…** next to Adobe After Effects in Settings → Monitor. Allow macOS Automation access and enable **Allow Scripts to Write Files and Access Network** in Adobe After Effects. Awake attaches a session-only script to each running AE instance and observes render queue item states without saving the project. Pausing, stopping, errors, and completion stop cooling after the same 10-second grace period. Turning monitoring off or choosing **Unlink** removes session files. Callback cleanup waits until AE is no longer rendering or paused. Use **Reconnect** after changing permissions. Linking persists across Awake restarts. A render already in progress when Awake connects may be missed until AE becomes available.
  - Except for Media Encoder, only explicit render processes and Blender/Adobe After Effects render notifications trigger cooling. For these apps, preview rendering and editing activity are excluded; CPU load is not used. Awake reads executable names, Blender’s command-line arguments, and linked apps’ render notifications.
  - Adobe Media Encoder uses sustained CPU or GPU load from its own process and child processes. Cooling starts after about 10 seconds at one CPU core or 20% GPU time, and stops after about 30 seconds below half a CPU core and 10% GPU time. This is a load heuristic, so imports or analysis can also trigger it. GPU counters are driver-dependent; when unavailable, only CPU load is used. Device-wide GPU load is never used. No integration script or administrator authorization is required.
- No analytics, no telemetry, no account. Awake reads update feeds hosted on `raw.githubusercontent.com` and downloads updates from GitHub Releases after you agree to install them. Anonymous system profiling is disabled.

## Building from source

Requires Xcode 16 or later. Release builds are made with Xcode 27 and the macOS 27 SDK, so the app adopts the macOS 26/27 appearance and behavior changes. The only third-party dependency is [Sparkle](https://sparkle-project.org) for in-app updates, resolved with Swift Package Manager.

```sh
git clone https://github.com/PMGWork/awake.git
cd awake
open awake.xcodeproj
```

Or build from the command line:

```sh
xcodebuild -project awake.xcodeproj -scheme awake -configuration Debug build
```

Run the unit tests from Xcode with **Product ▸ Test** (target `awakeTests`). The app target uses a file-system synchronized group, so new files under `awake/` are picked up automatically.

Release (distribution) steps are documented in `docs/DISTRIBUTION.md`.

## Project layout

| Path | Contents |
| --- | --- |
| `awake/` | App sources (Models, Services, State, Views, localized strings) |
| `AwakeHookBridge/` | Command line tool that agent hooks invoke |
| `awakeTests/` | Unit tests |
| `docs/` | Distribution notes and design documents |
| `scripts/` | Packaging and data-reset helpers |

## Troubleshooting

| Symptom | Fix |
| --- | --- |
| macOS blocks the first launch | System Settings → Privacy & Security → **Open Anyway**, or clear the quarantine attribute (see Installation) |
| In-app updates fail | Replace the app with the latest release from GitHub |
| Fan control is unavailable | Settings → Permissions → **Install** / **Update** |
| Cooling or closed-lid operation stopped after an update | The update replaced the hardware helper. Click **Update…** in the menu or in Settings → Permissions |
| Agents are not detected | Settings → Monitor → **Link** for that provider, then **Test** |

## License

MIT License. See [LICENSE](LICENSE).

Copyright (c) 2026 PMGWork
