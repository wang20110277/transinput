# TRANS.md

## Project Overview

TransInput is a macOS background voice-input agent (Swift/AppKit, v1.0.0,
Universal Binary, min macOS 13.0): a floating orb listens continuously without
a wake word, transcribes speech via the system `Speech` framework, and types
text into the focused input box with Enter-to-send. The roadmap upgrades it
into a voice-driven screen agent ("say it, it plans, executes, verifies") with
fail-closed safety gates; the v2.0 Agent layer is already in the tree.

## Commands

No SwiftPM/XCTest/lint tooling exists — build is a plain shell script.

```bash
./macos/Scripts/Build.command    # kill app → swiftc arm64 + x86_64 → lipo → codesign → macos/TransInput.app
./macos/Scripts/Diagnose.command # version/arch/signature + tail -80 /tmp/TransInput.log
```

- Signing: local cert "VoiceWake Dev" if present (keeps permissions across
  rebuilds), else ad-hoc (permissions reset each rebuild); cert steps in
  `macos/docs/Development.md`. First launch needs Accessibility + Microphone +
  Speech Recognition permissions.
- Verify a change: rebuild → Diagnose → voice test → `/tmp/TransInput.log`.

## Architecture

- `macos/Sources/main.swift` (~2200 lines) — v1.0 dictation pipeline:
  AVAudioEngine input tap → volume detection + SFSpeechRecognition →
  listening/capturing state machine → 1.5s pause ends utterance →
  Accessibility paste into focused field + optional Enter; mic watchdog
  auto-reconnects on Bluetooth switch.
- `macos/Sources/Agent/` — v2.0 screen-agent layer, layered per `docs/Roadmap.md`:
  - `IntentRouter.swift` — "typing vs acting" routing; conservative, fails to
    dictation when unsure (mistyping is undoable, wrong actions are not)
  - `Planner.swift` — produces `AgentCommand` stream (protocol, model-backed later)
  - `AgentLoop.swift` — plan → safety gate → execute → verify → re-plan with
    failure feedback (max 6 rounds); send/delete/pay need confirmation;
    user switching apps aborts
  - `ScreenAgent.swift` — `ScreenEye` (screenshot + OCR), `ScreenHand`
    (CGEvent click/type), `SafetyGate` (whitelist + hotkey hard-deny);
    `ConfirmCapsule/Command/AgentSession/AgentSettings.swift` — UI + support
- `macos/Config/` (Info.plist, icon), `macos/Scripts/` (build/diagnose),
  `macos/docs/`, `windows/` (v2.0+), `docs/Roadmap.md`, `CHANGELOG.md` + `VERSION`.

## Conventions

- Swift 5, AppKit/NSPanel (no SwiftUI); v1.0 core intentionally single-file;
  Agent layer one concern per file. Comments/docs in Chinese; `on*` callbacks
  all run on the main thread.
- Safety: fail-closed everywhere — unconfirmed = not executed;
  recognize-nothing falls back to dictation; hard-deny dangerous shortcuts.
- Version bump must sync FOUR places: root `VERSION`,
  `macos/Config/Info.plist` `CFBundleVersion`, the source menu version string,
  and `CHANGELOG.md`. Semver: minor = feature, patch = fix, major = platform.
- Commit style: `feat(scope): 中文描述` for feature work (e.g.
  `feat(screen-agent): v2.0 通用任务循环 + 意图分路层`); plain English
  for chores. Roadmap direction: macOS monolithic Swift, no Python
  brain; v1.0 dictation stays model-free.
- License: Apache-2.0 (root `LICENSE`); keep the LICENSE file intact
  when forking or redistributing.
