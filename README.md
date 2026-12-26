# Heatwave

A small macOS menu bar app that watches your Mac for heat, runaway processes, and crash loops, and offers one action for each problem.

It started after an iOS simulator stayed booted overnight with `PosterBoard` crashing and restarting in a loop, heating the Mac at ~44% of a core while nothing pointed at it. Heatwave never acts on its own: it alerts you and lets you kill a process or shut down a simulator in one click. An optional [steward](#the-steward), off by default, watches what parallel Claude Code sessions share.

<img alt="The Heatwave menu open from the menu bar: a heavy process, the top CPU and memory users" src="docs/screenshot.png" width="478">

## What it watches

- **Heat** — macOS thermal state above `nominal` (`fair` is a warning; `serious` and `critical` are critical), naming what used the most CPU over the last 5 minutes: an app, a simulator, or everything a Claude Code session started. With the steward on it also names the command, the session, and when a queued run usually ends.
- **Heavy process** — a process averaging at least 80% of one core over 5 minutes (warning).
- **Crash loop** — a process under `launchd_sim` or `launchd` spawning at least 4 new PIDs per 30 s and using at least 30% of one core together, averaged over 180 s (critical).

A problem clears once its condition fails for 60 s, or right away when the process or simulator exits.

## What you see

- **Menu bar icon** — a monochrome wave glyph when normal, amber on a warning, red on a critical problem. No numbers or text.
- **Menu** — current thermal state, total CPU, memory used, active problems with an `(x)` button for each action, Top CPU (3 rows with a `1m` / `5m` / `10m` switcher), Top Memory (3 rows), and Heatwave's own background CPU in the footer.
- **Notifications** — one notification per problem episode with an action button (`Kill <name>` or `Shut Down`), withdrawn automatically when the problem clears.

Actions re-check the target's PID and start time before acting, so a reused PID is never touched. Killing sends `SIGTERM` (only for processes owned by your user that are not part of macOS); stopping a simulator runs `xcrun simctl shutdown`.

## The steward

Several Claude Code sessions on one Mac run out of memory together and forget simulators, servers and hung tests. The steward is one long-lived Claude session that Heatwave starts and feeds with facts: memory pressure, which session started which process or simulator, when it was last used, what outlived its session, and who waits in the [`heavy`](https://github.com/mokevnin/heavy) queue.

**It is off by default. With it off, Heatwave starts no session, reads none of this and uses no tokens.** To turn it on:

```json5
{ steward: { enabled: true } }   // add dry_run: true to try it without messages to sessions
```

- It asks the session that owns a wasted resource one question. It tells you, in Russian and in a notification, about things without an owner; the buttons are Heatwave's own action (kill the process, shut down the simulator, quit the app it belongs to, but only an idle app that is no terminal or IDE and has no Claude session in it) and **Leave Alone**, which it remembers. The menu shows the same messages. While macOS does not show Heatwave's notifications, it also tells you there about a heavy process or a crash loop.
- It stops nothing. Its session has two tools, `ListAgents` and `SendMessage`; Heatwave ends a session that has any other, checks every answer, and ignores one it cannot read.
- Heatwave records each decision and measures what came of it. The steward writes a short use case for each known result, and after ten of them a stronger model proposes rules. Timings (inside `timing_bounds`) and facts about your Mac apply by themselves once every test case passes; new kinds of action wait for **Accept**. Each rule has **Roll Back**.
- The menu shows its last good run, what each session uses (with its app when it runs outside a terminal, and its folder in a tooltip), open questions, and why it does not work when it does not.

**Cost.** A quiet wake is about $0.005-0.01 at API prices, the first wake of a session about $0.015, and it wakes every 10 minutes: roughly $1 a day, more on a busy day; on a subscription it counts toward your limits. Learning adds about $0.1 per change of the rules. The session takes about 150 MB of memory. The menu shows the cost of the day. At `daily_cost_limit_usd` (5 by default, learning included), `max_messages_per_hour` (6) or `max_peer_turns_per_hour` (12) the session stops, the menu says why, and it starts again when the hour or the day is over.

**What it sends.** Snapshots go to Anthropic through your Claude Code login: names of sessions and processes, command lines, folder names. Values that look like secrets are hidden, but a secret in an unusual place can pass. Its files are in `~/Library/Application Support/Heatwave/steward/`.

**What it needs.** Claude Code, logged in (tested with 2.1.358), and sessions that accept messages from a session that skips permission prompts (others show you a dialog first). The owner and last use of a simulator come from the CoreSimulator debug log. If `defaults read com.apple.CoreSimulator DebugLogging` is not `1`, they may be unknown; `defaults write com.apple.CoreSimulator DebugLogging -bool true` turns it on.

## Install

Heatwave is built from source.

**Requirements:** macOS 26 or later, Apple silicon (`arm64`), Xcode 27, and XcodeGen (`brew install xcodegen`).

1. Clone the repo and open `project.yml`.
2. Replace `DEVELOPMENT_TEAM` with your own Apple development team ID.
3. Build and install:

```bash
bin/install
```

`bin/install` generates `Heatwave.xcodeproj`, builds the Release app, quits any running copy, installs it to `~/Applications/Heatwave.app`, and opens it. The build script calls `bin/heavy`, which runs the build immediately when the optional `heavy` queue tool is not installed.

## First run

- **Notifications** — allow notifications when prompted, then open **System Settings > Notifications > Heatwave** and set the style to **Alerts** (banners hide the action button).
- **Launch at login** — when opened from `~/Applications`, Heatwave registers itself as a login item. If macOS asks, or the menu footer says it needs approval, turn Heatwave on in **System Settings > General > Login Items**.

## Configuration

Heatwave reads `~/.config/heatwave/config.json5` (JSON5: comments and trailing commas are allowed). Click the gear button in the menu to create the file with all defaults and comments and open it in your editor.

Changes reload on the next sample without a restart. If the file has a syntax or range error, Heatwave keeps the last good config and shows the error in the menu. Delete any key to use its built-in default.

```json5
{
  heat: {
    minutes: 5,           // the cause is what used the most CPU over this long
    warmup_seconds: 60,   // no cause is named earlier after the start
    cpu_percent: 80,      // percent of one core that makes a cause
    share_percent: 50,    // or this part of all CPU, for a short run at that rate
  },
  heavy: {
    cpu_percent: 80,      // percent of one core
    minutes: 5,
  },
  loop: {
    min_pids: 4,          // new PIDs of one executable under one parent
    window_seconds: 30,
    cpu_percent: 30,      // combined CPU, percent of one core
    sustain_seconds: 180,
    parents: ["launchd_sim", "launchd"],
  },
  episode: {
    clear_seconds: 60,    // hold before clearing a problem
  },
  top: {
    windows: [1, 5, 10],  // minutes for the Top CPU switcher
  },
  ignore_processes: [],   // process names no rule reports, e.g. ["ffmpeg"]
  steward: {
    enabled: false,       // see The steward; the created file lists its other keys
    dry_run: false,
    timer_minutes: 10,
  },
}
```

## How it works

- Samples every 2 s with `sysctl(KERN_PROC_ALL)` and `proc_pid_rusage` for your own processes; quiet processes (< 0.5% CPU) are checked every fifth tick.
- Runs `/bin/ps` every 30 s to read root and other users' processes (every 10 s while the menu is open, and every tick while the thermal state is `serious` or `critical`).
- Polls children of any running `launchd_sim` every 1 s between ticks so short-lived crashing daemons are still counted; simulator names come from `xcrun simctl list -j devices` only when the set of booted simulators changes.
- Reads thermal state, total CPU, and memory through public macOS APIs (`ProcessInfo.thermalState`, `host_processor_info`, `host_statistics64`).
- Treats gaps longer than three sample intervals (sleep, or `sysctl` stalls while a simulator boots) as missing data and judges a rule only when at least 80% of its period was sampled.
- Costs about 0.3% of one core plus about 0.1% for `/bin/ps`, needs no root, makes no network requests itself (the steward's Claude session does), and is not sandboxed.

## Development

`project.yml` is the source of the Xcode project; `Heatwave.xcodeproj` and `Heatwave/Info.plist` are generated by `bin/build`.

```bash
bin/test                                                    # run HeatwaveCore tests
bin/build                                                   # build Release app into build/
cd HeatwaveCore && swift run heatwave-probe [--config PATH] # inspect samples and rule output
```

`heatwave-probe` prints snapshots, top processes, and active rules in the terminal (`--once`, `--quiet`, `--seconds N`). `--facts` prints the steward's snapshot and sends nothing; `--steward-cases` runs its test cases on a real model (about $0.1).

## Limitations

- The steward does not know the last request to a dev server or what runs in a container, and it knows the owner of a simulator only when Heatwave ran while it was booted or used.
- Requires macOS 26 or later on Apple silicon and must be signed with your own Apple development team.
- Cannot kill processes owned by `root` or other users; only a simulator's `launchd_sim` gets a Shut Down action (`launchd` loops are reported with no action).
- Root processes are sampled on the `/bin/ps` schedule (30 s by default), not every 2 s.
- Not sandboxed and not intended for the Mac App Store.

## License

MIT. See [LICENSE](LICENSE).
