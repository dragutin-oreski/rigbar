# RigBar

A menu bar app that shows what is eating your Mac's memory while coding agents work: which
heavy development things run (iOS simulators, Android emulators, Docker, Gradle daemons, local
servers), which Claude Code or Codex session started each one, and whether that session is
working, waiting on its own background job, or waiting for you.

Agents start emulators, simulators, containers and dev servers, then wait for hours for you or
for a background job. Nobody remembers who still needs what, and the Mac swaps until the
terminal freezes. RigBar makes that visible: what runs, how big it is, who started it, and
whether anyone is still using it.

RigBar never starts or stops anything **by itself**. You can stop a row yourself (two clicks,
see below).

## Install

You need macOS 14 or later and Xcode 16 (or the Swift 6 command line tools).

```sh
git clone https://github.com/dragutin-oreski/rigbar.git && cd rigbar
scripts/bundle.sh release
open build/RigBar.app
```

To keep it, copy `build/RigBar.app` to `/Applications` (or run
`INSTALL_TO=~/Applications scripts/bundle.sh release`) and add it to System Settings → General →
Login Items. The build is signed ad-hoc, which is enough to run it on the Mac that built it; set
`SIGN_IDENTITY` to one of your code-signing identities to sign with that instead.

There is also a terminal view of the same data:

```sh
.build/release/rig-snapshot          # text
.build/release/rig-snapshot --cpu    # with CPU use (samples twice, a second apart)
.build/release/rig-snapshot --json
```

## What you see

- **Memory**: used of physical, swap in bytes, compressed, and the kernel's pressure level.
- **Development resources**, biggest first, each with how long it has run and who started it.
  Orange means nobody is actively using it: no session known, its session ended, or its
  session is waiting for you.
- **Agent sessions** from every `~/.claude*` config folder (terminal and desktop app), with
  their state and how long they have been in it. Terminal sessions waiting for you have a
  "Copy resume command" link.
- **Big apps and other processes.**

**Sort by** memory, running time, or idle time. Idle time is how long since the row last used
the processor noticeably (an estimate from 10-second samples, with a higher bar for Android
emulators and Docker, which burn CPU even when idle). "idle 25 min+" means at least that long:
RigBar has not seen it busy since it started measuring that row.

**Stop…** appears on development resources and big apps. The first click shows what will happen,
the second does it. Just before acting, RigBar reads the process list again and refuses if the
target changed. What a stop does:

| Row | Stop | Force step offered (10 s later, if still running) |
|---|---|---|
| iOS simulator | `xcrun simctl shutdown <device>` | no |
| iOS Simulator service | shut down all simulators, quit Simulator | no |
| Docker Desktop | quit the app normally | no |
| Android emulator, Gradle daemon, local server | normal stop request (SIGTERM) | yes, only to the same process |
| Database server (PostgreSQL, Redis, …) | normal stop request; waits for open connections | no |
| Big app | quit normally (it may ask to save) | yes, only to the same app instance |

Never offered: agent sessions, apps an agent session runs inside (a terminal, the Claude app),
macOS's own apps, the adb server (your USB phone needs it), unnamed virtual machines.

A notification goes out when memory pressure turns critical, or stays at warn for a minute;
then it stays quiet until pressure has been normal for five minutes, and at most once an hour.

## How it knows

- Processes, memory footprint (what Activity Monitor calls "Memory", including swapped-out
  memory), parents, listening ports: from the kernel (libproc), no root needed.
- Session state: Claude Code writes `<config>/sessions/<pid>.json` with `busy` / `shell` /
  `idle`. That file is internal to Claude Code; RigBar checks it belongs to a live Claude
  process and shows "state unknown" when it cannot tell.
- Who started what: the nearest Claude session above a process. When the parent has exited
  before RigBar saw it, RigBar says "no session known" instead of guessing.
- Docker containers: every 10 seconds while Docker Desktop answers (once a minute after it did
  not), RigBar asks Docker Desktop's API for the running containers, their memory (as
  `docker stats` counts it) and the memory Docker's Linux machine was given. It tries
  `~/.docker/run/docker.sock`, the Unix socket in `DOCKER_HOST`, then `/var/run/docker.sock`
  (or only `dockerSocket` from the settings), and uses a socket only when the engine behind it
  says it is Docker Desktop. Colima, OrbStack and other engines show up as a virtual machine or
  an app with their memory, but without a container list. The Docker row then
  says how much the containers use and how much is Docker's own machine ("at least" when one
  could not be measured). Inside an agent sandbox the socket is closed and the row shows no
  container line.
- Simulator names come from CoreSimulator's `device.plist` files. Simulator drawing helpers
  (`SimMetalHost`, `SimRenderServer`) are started by macOS for one simulator but record no link
  to it; RigBar counts them with the simulator that started in the same second, and leaves them
  with the shared service when that is ambiguous.
- "Nothing uses it": the simulator service with no simulator running gets an orange line saying
  so. Docker with none of your containers running only says that, in grey: a download, a build
  or Docker's hidden Kubernetes may still use it, and Docker Desktop hides some of its own
  containers from its API.

## Privacy

RigBar runs entirely on your Mac and sends nothing anywhere: it makes no network connections.
What it reads, all locally:

- **The process list** of your user (names, executable paths, memory, CPU time, parents,
  listening ports). Command lines are read only for emulators, simulators, interpreters and
  Claude itself, to recognise them; they are never shown, written to JSON or logged, because they
  can carry tokens.
- **Claude Code session records** in `~/.claude*/sessions/*.json` (session id, folder, name,
  state). Never the conversations themselves.
- **Docker Desktop's API** on a local Unix socket, with read-only GET requests on fixed paths:
  container names, Compose labels and memory. Never environment variables, commands or mounts.
- **iOS simulator device names** from `~/Library/Developer/CoreSimulator/Devices/*/device.plist`.
- **Its own optional settings file** (see Settings).

What it writes, all locally:

- Every 5 minutes one line to `~/Library/Application Support/RigBar/samples/YYYY-MM-DD.jsonl`:
  labels and numbers only, no command lines and no session names, kept 30 days. It is there so
  later rules can be tuned from real data; delete the folder at any time.
- Local notifications when memory pressure is high.

## Resume commands

For a terminal session waiting for you, **Copy resume command** builds
`cd <folder> && <launcher> --resume <session id>`. By default the launcher is plain `claude` for
sessions in `~/.claude`, and `CLAUDE_CONFIG_DIR=<dir> claude` for any other config folder, so the
command works with a stock Claude Code install.

A session that runs inside a macOS sandbox (for example started through a `sandbox-exec`
wrapper) gets no copy button unless you name its launcher in the settings: a resume must never
quietly drop the session's sandbox. The same goes for a session whose sandbox RigBar cannot read.

## Settings

RigBar works without any settings. To change them, create
`~/Library/Application Support/RigBar/config.json` (every key is optional; RigBar only reads it,
once a minute):

```json
{
  "resumeTemplates": {
    "plain": "claude{profile}",
    "sandboxed": "safe-claude{profile}",
    "sandboxed-skip": "safe-claude-yolo{profile}"
  },
  "resumeLaunchers": { ".claude-work|sandboxed|skip": "my-sandboxed-claude" },
  "claudeConfigDirs": ["~/work/claude-config"],
  "dockerSocket": "~/.docker/run/docker.sock"
}
```

- `resumeTemplates` — your own launcher commands, by kind of session: `plain`, `plain-skip`,
  `sandboxed` and `sandboxed-skip` (`-skip` = started with `--dangerously-skip-permissions`; when
  there is no `-skip` template the one without it is used). `{profile}` becomes `-<name>` for
  `~/.claude-<name>` and nothing for `~/.claude`, so the example above gives
  `safe-claude-yolo-work` for a sandboxed, permission-skipping session in `~/.claude-work`.
- `resumeLaunchers` — one exact launcher per case, keyed `<config dir name>|sandboxed|skip` with
  `plain` and `ask` as the alternatives. It wins over a template.
- `claudeConfigDirs` — Claude Code config folders outside `~/.claude*` to read sessions from
  (`CLAUDE_CONFIG_DIR` is also read when RigBar or `rig-snapshot` is started from a shell).
- `dockerSocket` — the only socket to ask Docker Desktop's API on (see below).

Launchers must come out as plain command names (letters, digits, `-`, `_`, `.`); anything else,
a key RigBar does not know, or a value of the wrong type is ignored, the rest still applies, and
the menu (and `rig-snapshot`) says what was ignored.

## Development

```sh
swift build
swift test
.build/debug/RigBar --snapshot /tmp/panel.png [--dark]   # render the panel with live data to a PNG
```

- [docs/DESIGN.md](docs/DESIGN.md) — how it is built, and where it may go next.
- [CONTRIBUTING.md](CONTRIBUTING.md) — build, test, and the one rule.

MIT licensed; see [LICENSE](LICENSE).
