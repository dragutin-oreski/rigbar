# Contributing

## Build and test

```sh
swift build                 # everything
swift test                  # the RigCore tests; they use synthetic process tables and throwaway folders
scripts/bundle.sh           # build/RigBar.app, signed ad-hoc
```

`.build/debug/rig-snapshot` prints what the app would show; `.build/debug/RigBar --snapshot
out.png` renders the panel to a PNG without opening the menu.

## The one rule

**RigBar never starts or stops anything by itself.** The probe in `RigCore` only reads. The only
things that change the machine are a Stop the user confirms with a second click (through
`StopPlanner` and the identity re-check against a fresh process table) and opening an app or a
folder the user clicked. A change that would act without that click needs a discussion first.

Two more rules follow from that:

- Never show, log or write out a command line: it can carry tokens. A test checks the JSON
  output and the sample log for that.
- Never offer Stop for an agent session, for an app or process an agent runs inside, or for
  anything RigBar cannot name. Every change to `Stopping.swift` comes with a test.

## Style

- Core logic goes in `RigCore` with tests; the app and CLI stay thin.
- No third-party dependencies.
- Comments say why, in plain sentences.
- Test fixtures use made-up names and paths (`/Users/u/…`), never real ones.
