# AGENTS.md

Heatwave is a macOS menu bar app (Swift 6, strict concurrency) that shows heat, heavy
processes and crash loops. The README describes what it does.

## Commands

```bash
bin/test      # HeatwaveCore tests
bin/build     # xcodegen generate + Release build; prints the .app path last
bin/install   # build, install to ~/Applications/Heatwave.app, open it
cd HeatwaveCore && swift run heatwave-probe   # what the sampler sees, which rules fire
```

`bin/heavy` queues heavy commands when the `heavy` tool is installed and waits for a busy CPU,
else runs them at once.
App launch arguments for checks and screenshots are listed in `Heatwave/LaunchOptions.swift`;
`scripts/` holds short configs and a synthetic crash loop for them.

## Layout

- `project.yml` is the source of the Xcode project; `Heatwave.xcodeproj` and
  `Heatwave/Info.plist` are generated and ignored.
- `Heatwave/`: the app (AppKit status item, an `NSMenu` with one SwiftUI view).
- `HeatwaveCore/Sources/HeatwaveCore/Steward/`: the steward (facts, session, records,
  learning); its prompts and test cases are in `../Resources/Steward/`. After a change to
  `instructions.md`, run `heatwave-probe --steward-cases`. `ShippedCaseTests` writes the
  cases again when the form of the snapshot changes.
- `HeatwaveCore/`: the Swift package with the logic tests reach: config, sampling,
  rules, actions, `heatwave-probe`, and the tests (Swift Testing).

## Rules

- English everywhere: UI, code, comments, commits.
- Rules stay pure (no clock, no I/O); system readers sit behind protocols so tests use
  recorded fixtures.
- `ConventionTests` names the one place for each shared job (child processes, sizes, paths).
- Every threshold and interval comes from the config, with its default in `Config.swift`.
