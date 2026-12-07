# RigBar — design

RigBar is a macOS menu bar app that shows which heavy development things (Android emulators,
iOS simulators, Docker, Gradle daemons, local dev servers) are running, how much memory each
takes, and which coding-agent session started it. Later steps may add a small command (`rig`)
so that such things run only while some agent session or the human actually needs them.

## 1. Problem

Coding agents start heavy things and then wait, sometimes for hours, for their human or for a
background job. Nobody records who still needs the emulator, the simulator or the dev server
that a session started, and one agent session usually cannot stop another session's processes
(each agent may run in its own macOS sandbox, which only lets it signal its own children). The
result is a Mac that slowly runs out of memory and swaps until the terminal or the editor freezes.

The root cause is hygiene, not one bad process. RigBar first makes the problem visible: what
runs, how big it is, who started it, and whether that session is still working.

Agent usage is bursty: turns that run on their own for hours while a background job works, long
waits for the human (often overnight), and several sessions at once. So a "renew on every tool
call, lapse after N hours" rule would pull resources from under live overnight work. Any
automatic rule has to come from measured data (the sample log, section 6), not from guesses.

## 2. Key signal: Claude Code publishes session state

Each running Claude Code process writes `<config dir>/sessions/<pid>.json`, where the config dir
is `~/.claude` or any `~/.claude-<profile>` folder. Fields used: `pid`, `sessionId`, `cwd`,
`kind`, `entrypoint` (`cli` | `claude-desktop`), `name`, `status`, `statusUpdatedAt` (ms),
`startedAt`, `version`. Observed `status` values:

| status | meaning (observed) |
|---|---|
| `busy` | a turn is running |
| `shell` | turn ended, a background shell task of the session is still running |
| `idle` | turn ended, nothing running: waiting for the human |

`sessionId` survives `--resume` (the resumed process keeps the original id), so
`claude --resume <sessionId>` in `cwd` with the same config dir reopens it.

This file is internal to Claude Code and undocumented. RigBar treats it as best effort: it
checks that the record belongs to a live Claude process and shows "state unknown" rather than
guess. `shell` can last forever when the background task is a server or a `tail -f`.

## 3. Concepts

- **Resource**: one heavy thing, e.g. an Android emulator, an iOS simulator, Docker Desktop, a
  Compose project, a dev server on a port.
- **Owner**: the nearest agent session above a process: a Claude Code session (config dir +
  session id + process), or a Codex process with no Claude session above it.
- **Owner state**: `working` (`busy`), `own job` (`shell`), `waiting for you` (`idle`), `ended`
  (process gone and no live record of that session), or unknown.
- **Shared services** (Docker Desktop, the simulator service, virtual machines) never have an
  owner: every session may use them.

## 4. What is built (step 1 plus Stop)

- SwiftPM, macOS 14+: `RigCore` (logic and the read-only probe, tested), `RigBar` (menu bar app,
  LSUIElement), `rig-snapshot` (CLI printing the same snapshot as text or JSON).
- Probe (libproc, no root): all processes of this user — pid, ppid, executable path, start time,
  CPU time, **physical footprint** (`proc_pid_rusage`, `ri_phys_footprint`; RSS undercounts
  swapped-out memory), listening ports. System: RAM, swap (`vm.swapusage`), memory pressure
  (`kern.memorystatus_vm_pressure_level`).
- Command lines (`KERN_PROCARGS2`) are read only for the processes a recognizer needs
  (emulators, simulators, interpreters, Claude itself) and never reach the menu, the JSON output
  or the log: they can carry tokens. Server labels are a known tool name or the bare interpreter,
  never a free-form argument.
- Session records from every `~/.claude*/sessions/*.json`; Codex processes by executable.
- Ownership is remembered by process identity (pid + start time) from the first time RigBar sees
  a process, because ancestry is lost when a parent exits and the process is re-parented to
  launchd. Attribution says how it knows: "started by X", "[seen earlier]", or "no session known".
- Grouping: recognized resources (Android emulator by the SDK layout or `-avd`; iOS simulator by
  CoreSimulator device; Docker Desktop by bundle id plus its VM; dev servers = known tools or
  interpreters listening on TCP), then sessions with their descendants, then apps by outermost
  `.app`, then everything else. Each process is counted in exactly one group, so totals add up.
  A footprint the kernel refuses is shown as unavailable, never as zero.
- Docker: read-only GET requests to Docker Desktop's API (its own socket, `DOCKER_HOST`, then
  `/var/run/docker.sock`, or one socket from the settings; used only when `/info` says Docker
  Desktop, so another engine's list never stands for Docker Desktop's) for running containers,
  their memory and the VM's size.
  An empty list does not mean Docker is idle (a pull, hidden Kubernetes), so RigBar never calls
  Docker unused.
- Alerts follow the kernel's pressure level: critical at once, warn after 60 s, then quiet until
  five minutes of normal pressure, at most once an hour. No swap percentage: macOS adds and
  removes swap files, so "used of allocated" is not a fill level.
- **Stop** is a two-click action the user confirms. The first click fixes the exact target
  processes; the second re-reads the process table and refuses if the target changed (pid, start
  time and executable path). RigBar never offers Stop for agent sessions, apps an agent session
  runs inside (a terminal, the Claude app), any process with an agent below it, macOS's own apps,
  the adb server, or virtual machines it cannot name. Force (SIGKILL / force quit) is opt-in,
  reaches only the original targets, and is never offered for databases, simulators or Docker.

RigBar never starts or stops anything by itself.

## 5. Possible next steps (not built)

These are a direction, not a commitment. Each needs its own design review before it is built.

1. **Starts run inside the caller's sandbox.** A `rig need` / `rig ensure-ready` command starts
   the thing itself, as the calling agent. The app never runs project code: even a fixed command
   runs agent-editable code (server sources, compose files, package scripts).
2. **The app owns the claim ledger** (in its Application Support folder, not writable by
   agents). Agents reach it through local IPC that knows the caller's process, so a session can
   release only its own claims and no agent can pose as the human.
3. **Holder identity has two parts:** logical (config dir + session id, survives resume) and
   process (pid + start time). A missing or unreadable record means unknown; only a confirmed
   process exit means ended.
4. **Background work needs its own lease.** A session sitting in `shell` with no registered job
   is notify-only, so a forgotten `tail -f` cannot hold everything forever.
5. **Only managed or adopted instances can be stopped automatically.** Managed = started through
   `rig`; adopted = the user said so in the menu. Everything merely detected stays notify-only.
   Dependencies count (a Compose claim keeps Docker Desktop).
6. **A per-resource state machine** (starting / ready / stopping / failed, with a generation
   number), so a new claim during a stop waits and restarts instead of racing it.
7. **Recovery does not depend on hooks.** Scripts that use a resource call
   `rig ensure-ready <res>` (idempotent) before using it. A note to the session through a Claude
   Code hook is extra context only; the menu always shows the exact command as a fallback.
8. **One idle rule, tuned from data, dry run first.** A managed resource whose every holder has
   waited for the human for a confirmed period becomes a stop candidate. Before any real stop,
   RigBar logs "would stop now" events and whether the resource was needed again.

## 6. Sample log

Every 5 minutes RigBar appends one line to
`~/Library/Application Support/RigBar/samples/YYYY-MM-DD.jsonl`: labels and numbers only (no
command lines, no session names), kept 30 days. It never leaves the Mac; it is there so that any
future rule can be tuned from what actually happens.
