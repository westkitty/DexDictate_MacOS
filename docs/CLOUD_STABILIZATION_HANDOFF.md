# DexDictate Cloud Stabilization Handoff

Campaign date: 2026-12-09 / 2026-12-10. Executed in a Linux cloud container (no Swift toolchain, no
microphone, no macOS UI). GitHub Actions `macos-latest` is the only compiler/test environment used.

## Completion gates

| Gate | Status | Basis |
|---|---|---|
| CLOUD IMPLEMENTATION COMPLETE | **Yes, for the scope below** | Phases 1–9 and 11 implemented; Phase 10 has a procedure only (see "Measurements") |
| MACOS CI VERIFIED | **Yes, on `026a5cb`; latest head `f023d77` also green** | lint + build-and-test success, run 48451945825; 781 tests, 11 skipped, 0 failures |
| MACBOOK RUNTIME VERIFIED | **No** | Pre-install backup taken 2026-12-11 (below). Nothing installed. Live-provider checks passed 10/0/0 via `LiveProviderProbe` (XCTest unavailable). On-screen captions in the installed app not tested |
| PRODUCTION READY | **No** | Requires MacBook runtime acceptance first |

**Live transcription is not claimed fixed.** Several real defects on the caption path were fixed
(below). Whether words now appear while speaking on the installed app is unknown until the
physical acceptance procedure is run.

## Resume here (next session, on the MacBook)

State at `f023d77`: all work is on `claude/dexdictate-cloud-stabilization-dojtn4` (draft PR #8),
nothing merged, released or installed. The Mac has only Command Line Tools (no Xcode, no XCTest);
use `LiveProviderProbe` with `DEXDICTATE_SKIP_ASSET_CATALOG=1` and `--manifest-cache none`.
The local clone is `~/DexDictate-stabilization` (not `~/DexDictate_MacOS`); `~` contains an
unrelated stray `Package.swift`, so never run `swift` from the home directory.

1. **PERF-001 (open).** Run
   `DEXDICTATE_SKIP_ASSET_CATALOG=1 swift run --manifest-cache none LiveProviderProbe --nemotron-compute-compare`.
   If the warmed `pass2` on cpuOnly or cpuAndGPU has an rtf well under 1 and every chunk call well
   under 2240 ms, with 0 word edits, propose (do not apply without approval) running the Nemotron
   encoder off the Neural Engine plus a warm-up prediction at load. Otherwise keep the Neural
   Engine and show a clear "live captions loading" status. Test with more than one clip before
   claiming accuracy is unchanged.
2. **Legacy files awaiting a decision:** `Assets.xcassets/dexdictatebanner.webp` (35 MB third copy
   of the banner, unreferenced, inside the app's build inputs); unreferenced art in `assets/`; five
   `assets/*.mp4` byte-identical to runtime videos. Remove only with approval.
3. **Physical acceptance** (below) and installation (needs approval; backup is at
   `~/DexDictate-backup-20261211T114558`).

## Exact revisions

| Ref | SHA | Notes |
|---|---|---|
| MacBook checkpoint `checkpoint/dexdictate-20261209T192209Z` | `161aa38245f528c8e76140ff07fbece1d6d53698` | Untouched |
| Previously audited `main` | `7cb739208ea11af6e20beccd9907affbe4500444` | Untouched, not merged into |
| `work/dexdictate-audio-hardening` | `1fb52e43dc53f5fa1726dfd22fc06c8bb1ea2be6` | Untouched; merged (non-destructively) into the stabilization branch |
| Stabilization branch `claude/dexdictate-cloud-stabilization-dojtn4` | see commits | Draft PR #8 → `main` (not merged) |

Topology: `main 7cb7392 ⊂ fe96bfa`; checkpoint = `fe96bfa` + 1 commit; audio-hardening = `fe96bfa` + 1
docs-only commit. No reset, rebase, force-push or branch deletion occurred.

Stabilization commits (oldest first):

1. `39c111e088f0b219154e0fb3c135a1c5b2428036`: merge of `1fb52e4` (adds only
   `docs/audio_hardening/PHASE_2A_CODEX_LIVE_PATH_OBSERVABILITY.md`).
2. `c2d7dbb2c531d911f14a0635c7d9ef3812526f0e`: Phases 2–4, 6: session ownership, Whisper request ownership, Stop.
3. `72eeba3cfb5743fdc457be811281863cf15bb86e`: Phases 5, 7, 8, 11: cold start, caption recovery, packaging/lint.
4. `b8ab3f5`: removed the four lint violations introduced by this campaign; release validation checks all four privacy keys. (Contained a compile error, fixed in 7.)
5. `03cdd3b`: Bible Section 27 and OPERATIONAL_STATE revision 5.
6. `7ab486d`: SwiftLint baseline refresh (see "Lint baseline").
7. `026a5cb`: compile fix (misplaced `@discardableResult`). **First CI-verified candidate.**
8. Later: documentation only (this file's CI evidence).

## Root causes confirmed in source (old findings verified)

| # | Finding | Verdict | Fix |
|---|---|---|---|
| 1 | A trigger press while `transcribing` minted a new `currentSessionId`, orphaning the in-flight Whisper callback and leaving the engine stuck in Transcribing | **Confirmed** | Session identity is minted only when a recording is accepted (`startListening`); presses during transcription only record pending intent |
| 2 | Warm-up and a real request collided; SwiftWhisper's `instanceBusy` became `""` and was treated as no speech | **Confirmed** | Serial request queue; busy is retried (bounded) and otherwise surfaced as `.busy` → "Transcription failed", never silence |
| 3 | Cancel produced a duplicate completion (delegate `didErrorWith` + completion failure) | **Confirmed** (pinned SwiftWhisper `deb1cb6`) | Delegate removed; `PendingRequest` completion is nil'd on first delivery (exactly-once) |
| 4 | Swapping `whisper.params` / freeing `initial_prompt` while native `whisper_full` ran was a use-after-free hazard | **Confirmed** | Fresh params per request; prompt `strdup`'d and freed after the native call returns |
| 5 | Stop did not cancel pending paste dispatch / delivery verification; a late verification could rearm undo | **Confirmed** | Work token retired on Stop; `cancelPendingDeliveries()` → `ClipboardManager.cancelPendingPasteDispatches()` generation check |
| 6 | Cold launch skipped HUD setup, Live Preview start, vocabulary sync, runtime flags, history persistence and settings observers until the popover opened | **Confirmed** | `AppRuntime.bootstrapEssentialServices()` from launch / onboarding completion / popover (idempotent) |
| 7 | `LivePreviewController.isKilledForSession` never reset, so one outage disabled captions until relaunch | **Confirmed** | Reset when the next `.listening` begins |
| 8 | Toggle mode never began session health | **Confirmed** | `sessionHealth.begin` moved into `startListening` |
| 9 | Finishing onboarding left the hotkey dead until the popover was opened | **Confirmed** | Onboarding completion observer starts the engine through the launch path |
| 10 | `--release` packaging also stopped/replaced/removed/launched installed apps and deleted all prior `_releases` artifacts | **Confirmed** | Install separated; no deletion; refuses to overwrite same-version artifacts |
| 11 | `make lint` suppressed nothing outside CI's checkout path | **Confirmed** | `scripts/swiftlint_portable.sh` |
| 12 | Settings "Trim Leading/Trailing Silence" toggle is disconnected | **Confirmed, kept disconnected** | Leading trim clips speech onsets; copy now states it has no effect; test pins it |

## Changes by phase

**Phase 1: Baseline.** Dedicated branch; audio-hardening merged with a merge commit; the checkpoint and
`main` are untouched.

**Phase 2: Session ownership** (`TranscriptionEngine`). `activeWorkToken` is minted on accepted
recording and checked by every async continuation (`isCurrentWork`). `handleTrigger`/`toggleListening` are
explicit state switches. While transcribing, presses set or toggle `pendingStartRequest` only. A re-press
while listening continues the session. A release with no session is ignored.

**Phase 3: Whisper ownership** (`WhisperService`). `WhisperRequestOutcome`
(`transcribed/busy/failed/cancelled/modelUnavailable`) is delivered exactly once per `WhisperRequestID`.
A serial queue lets native work drain before the next request starts. `cancel(_:)`/`cancelAllRequests()`
deliver `.cancelled` immediately while native inference finishes and is discarded. Warm-up is enqueued
only when idle and never steals a real request's result. The prompt is snapshotted at submit. Imports and
manual and automatic retries mint their own work token; a failed automatic retry finalizes the original
text. Parakeet and Moonshine results are discarded by the same token guard. Their native inference is not
interruptible and drains.

**Phase 4: Stop.** Stop retires the token and cancels `stopTask`, all Whisper requests, pending paste
dispatches and delivery verification. It clears the pending delivery ID, focus snapshot and last captured
utterance, and stops the live provider. A paste already dispatched to the OS cannot be recalled. Only
not-yet-dispatched work is cancelled. Restart after Stop is covered by tests.

**Phase 5: Cold start** (`Sources/DexDictate/AppRuntime.swift`, `DexDictateApp.swift`). Controllers are
owned for the app lifetime. Bootstrap order is: runtime flags → vocabulary → HUD setup → history window
wiring → SmartCleanup (probes only when enabled) → Live Preview (inert unless enabled) → adaptive
benchmark (schedules only in auto-idle mode) → HUD visibility. Settings observers use a UserDefaults
snapshot diff instead of popover `.onChange`.

**Phase 6: Start-failure cleanup.** `tearDownFailedListeningSession(context:)` covers recorder start
failure, route-recovery failure and Core Audio reset failure. It retires the token and cleans up the live
provider, callbacks, timers, focus target, media pause and activity phase. The undo supersession policy is
unchanged.

**Phase 7: Runtime settings.** `ExperimentFlags.applyRuntimeSettings` now runs at launch. Leading trim
remains off by design (`ExperimentFlagsDefaultsTests.testApplyRuntimeSettingsNeverEnablesLeadingTrim`).

**Phase 8: Live captions.** The engine publishes `activeLivePreviewProviderID` (actually started) and
`livePreviewDiagnostics`, separate from the registry's `lastResolution` (selected). Diagnostics record
requested provider, active provider, start failure, last error (domain#code only), buffers forwarded,
partial count and first-partial latency. **No dictated text is logged.** Partials are accepted only for
the current work token while listening. The controller resets the kill switch per session, explains
"selected provider failed to start" separately from "no streaming provider", and health-watches the
provider that actually started. Final output remains Whisper/Parakeet only, exactly once.

**Phase 11: Lint and packaging.** See findings 10–11. `validate_release.sh` now checks all four usage
descriptions (Microphone, Accessibility, Speech Recognition, Apple Events) and that the bundle version
matches `VERSION`. `build.sh` checks VERSION/plist drift before building. Signing, checksums and
`validate_release.sh` invocation are unchanged.

## Tests added

- `WhisperRequestOwnershipTests`: queued-behind-warm-up, busy/failed ≠ silence, cancel exactly-once with
  drain, cancelAll, legacy callback captured at submit, prompt snapshot, no-model refusal, and a real
  tiny.en request during warm-up.
- `TranscriptionSessionOwnershipTests`: queued hold press, repeated presses yield one result, toggle
  intent, idle release ignored, failure/busy → transcriptionFailed, empty → noSpeech, Stop discards late
  result and restart works, Stop waits for drain, late verification after Stop cannot rearm undo.
- `LivePreviewRecoveryTests`: kill switch resets, captions flow after a killed session, and the
  unavailable-reason decision table.
- `ExperimentFlagsDefaultsTests`: leading trim is never enabled by settings.
- `scripts/test_release_packaging_safety.sh`: 13 checks (install separation, drift, historical
  artifacts). Passes locally on Linux; also runs in CI.
- CI step: portable lint from a non-canonical path containing a space.

## CI evidence

| SHA | Run | lint | build-and-test |
|---|---|---|---|
| `39c111e` | 48391330024 | cancelled: no runner assigned in 15 min, 0 steps (infrastructure) | **success** |
| `c2d7dbb` | 48394045041 | cancelled: no runner assigned in 15 min, 0 steps (infrastructure) | **success** |
| `72eeba3` | 48450954109 | failure: stale baseline counts (see below) | **success**: 781 tests, 11 skipped, 0 failures |
| `b8ab3f5` | 48451489280 | failure: stale baseline counts | failure: my compile error (`@discardableResult` on a struct) |
| `03cdd3b` | 48451653772 | failure: same as b8ab3f5 | failure: same compile error |
| `7ab486d` | 48451681727 | **success** | failure: same compile error |
| **`026a5cb`** | **48451945825** | **success** (strict lint, gate test, portable lint from a path with a space, packaging safety test) | **success**: 781 tests, 11 skipped, 0 failures |

All 26 tests added by this campaign passed on `026a5cb`; none were skipped. That includes the real
`tiny.en` request issued during warm-up.

**Skipped is not passed.** All 11 skips are live-streaming provider tests that need models or
permissions CI does not have: `LiveStreamingStatusVocabularyTests` (3), `NemotronDirectManagerDiagnosticTests`
(2), `NemotronRealAudioPartialPipelineTests` (3), and `TranscriptionProviderRegistryAutoLoadTests` (3).
**CI therefore exercises none of the real live-caption provider path.** Run these on the MacBook, where
the models are installed:

```bash
swift test --filter 'LiveStreamingStatusVocabularyTests|NemotronDirectManagerDiagnosticTests|NemotronRealAudioPartialPipelineTests|TranscriptionProviderRegistryAutoLoadTests'
```

### Lint baseline

`main` (`7cb7392`) lint was already failing. SwiftLint baseline matching includes the `reason` text,
which embeds counts ("currently spans N lines"), so any edit to a file with baselined debt un-suppresses
it. In addition, debt added on `main` by `6c2e227` was never baselined. `7ab486d` applied the repo's
precedent (`0c47bbb`):
- 25 entries refreshed: same file, rule and declaration text, only the count changed.
- 5 entries added for three test files unchanged since `main`.
- **0** violations introduced by this campaign were baselined. They were fixed in code (`b8ab3f5`).

`026a5cb` adjusted two WhisperService counts by one line for the compile fix.

## Remaining defects and risks

1. **Nemotron buffer threading (pre-existing, not changed).** `audioService.onRawAudioBuffer` calls the
   `@MainActor` `NemotronTranscriptionProvider.appendAudioBuffer` from the audio tap thread. Its
   `pendingSessionTask` chain can race with `start`/`stopTranscription` on the main actor. Apple
   Speech's equivalent is a synchronous `SFSpeechAudioBufferRecognitionRequest.append`, which is the
   documented tap-thread usage. Recommended fix (requires local compile and runtime check): make the
   buffer chain state lock-protected and `nonisolated`, or copy on the tap thread and hop to the main
   actor.
2. The Session Health `Stage` enum has no "transcription failed" case. Failures show user feedback but
   are not recorded as a distinct health stage.
3. Parakeet and Moonshine native inference cannot be interrupted. Stop discards their results, but CPU
   work continues until they return.
4. `scripts/test_build_install_safety.sh` reports 9 failures on Linux, both before and after this
   campaign. It depends on macOS process semantics and was not run on macOS here.
5. Whether live words appear on the installed app is **unknown**. The likeliest remaining causes, in
   order: provider not authorized/downloaded (Apple Speech permission, Nemotron model); Live Preview or
   Live Transcription setting off; provider start failure (now visible in the HUD reason and the log
   line `Live preview — … failed to start`); and zero partials despite buffers (log line `Live preview —
   session summary`).

## Protected capability status

| Capability | Automated status | Runtime status |
|---|---|---|
| Final dictation (Whisper) | Covered by new and existing tests | Unverified on MacBook |
| Accuracy / latency | No algorithm or decode-parameter change (`makeParams` unchanged) | Unmeasured |
| Hotkeys, hold-to-talk, toggle | Trigger semantics tests | Unverified |
| Microphone / route recovery | Existing suites unchanged | Unverified |
| Offline operation | No network code added | n/a |
| Models / preferences | No migration, key or default changes | n/a |
| Accessibility / clipboard insertion | Paste path changed only by an added generation check | Unverified (Brave, native editor) |
| History, vocabulary, undo | History persistence moved to app lifetime; undo policy unchanged | Unverified |
| Privacy | Diagnostics are metadata only; optional features keep their gates | n/a |
| Interface | Only the silence-trim info copy and the "Transcription failed" feedback state changed | Unverified visually |

## Measurements (Phase 10)

No measurements were taken. The cloud has no matched hardware, and CI runner numbers do not predict
MacBook behavior. No performance optimization was made, because there was no evidence to justify one.
On the MacBook, with the same model (`tiny.en` unless the user's active model differs), decode profile
and audio:

```bash
./scripts/benchmark.sh --audio sample_corpus/sample.wav --model tiny.en --decode-profile accuracy --iterations 5 --build release
./scripts/benchmark_regression.sh          # compares against benchmark_baseline.json
```

Run each on the checkpoint build (`161aa38`) and on the candidate, and compare. For startup, hotkey
readiness, model load, first partial and final latency, use the unified log with the category
`transcription`/`lifecycle` lines (`AppRuntime — essential services bootstrapped`, model load, `Live
preview — first partial after Nms`, metrics `t_trigger_up` → completion). Sample CPU and memory with
Activity Monitor or `top -pid <pid> -l 30` during ten consecutive utterances.

## Verified commands (cloud)

```bash
bash scripts/test_release_packaging_safety.sh                       # 13 passed, 0 failed (Linux)
DEXDICTATE_LINT_ROOT="/Users/me/My Projects/Dex" scripts/swiftlint_portable.sh --rewrite-only out.json
# → 169/169 entries rewritten; only file paths differ from the committed baseline;
#   canonical path round-trips byte-identically (jq -S)
bash -n build.sh scripts/validate_release.sh                         # syntax OK
```

Swift sources were compiled only by CI.

## MacBook continuation: backup and rollback (do before installing anything)

### Recorded result: backup taken 2026-12-11 (commit `bfd1ace`)

User ran `scripts/macbook_backup.sh` on the MacBook Air (macOS 27.2.1, arm64). Output reported:

| Item | Value |
|---|---|
| Backup folder | `~/DexDictate-backup-20261211T114558` (contains `MANIFEST.txt`, `ROLLBACK.txt`) |
| Installed app | `/Applications/DexDictate.app` (only copy), 387 MiB |
| Version | 1.8.0 (build 1.8.0) |
| Executable sha256 | `ac7d4dc6617ed21cdfdfb27a70b7b4441aac5d87f415a1a66780763b64978f0e` |
| Signing | Identifier `com.westkitty.dexdictate.macos`, Authority `DexDictate Development`, TeamIdentifier not set; copy signature valid |
| Preferences | `com.westkitty.dexdictate.macos` exported; `…smartcleanup` domain absent (never written) |
| Data | `Application Support/DexDictate` 71 files / 2,201,912 KiB; `FluidAudio/Models` 45 files / 1,084,848 KiB |
| Free space | 10,606 MiB before the backup (about 7 GiB after) |

Installed models: `nemotron-streaming`, `parakeet-tdt-0.6b-v3` (FluidAudio); `ggml-base.bin`,
`ggml-small.bin`, `medium.en.bin`, `Moonshine` (DexDictate). Rollback has not been exercised
(nothing has been installed yet, so there is nothing to roll back).

### Recorded result: live-provider tests did NOT run (2026-12-11)

`scripts/run_live_provider_tests.sh` resolved packages and then failed at build planning:
`xcode-select: error: tool 'actool' requires Xcode, but active developer directory
'/Library/Developer/CommandLineTools' is a command line tools instance`. `DexDictateKit` ships
`Resources/Assets.xcassets`, so SwiftPM needs `actool`, which only full Xcode provides. Zero tests
executed; the 11 tests remain **unrun**, not passed. The script now uses an installed
`/Applications/Xcode*.app` via `DEVELOPER_DIR` for its own process (system `xcode-select` is not
changed) and, if no Xcode is installed, sets `DEXDICTATE_SKIP_ASSET_CATALOG=1`: an opt-in `Package.swift`
switch that excludes `Resources/Assets.xcassets` so the package builds with Command Line Tools.
None of the 11 tests uses images. Such a build lacks the app's images and must not be used to
build or install the app; with the variable unset the manifest is unchanged. `build.sh` (the app
build) still needs full Xcode.

Second attempt (`b1c54f8`, 2026-12-11): the library, app and dependencies compiled with Command
Line Tools, but the test target failed: `unable to resolve module dependency: 'XCTest'` (this
CLT install ships no XCTest). Zero tests executed. Added `LiveProviderProbe`, a developer-only
executable target that performs the same checks as those XCTest cases without XCTest, using
only installed models, no downloads and no permission requests, printing lengths and
keyword-match flags rather than recognized text. On a CLT-only Mac the runner script now runs
it via `swift run LiveProviderProbe`. Probe results are equivalent checks, not the XCTest suite
itself; the XCTest versions still run only where XCTest exists (CI, or a Mac with Xcode).

### Recorded result: LiveProviderProbe on the MacBook, 2026-12-11 (commit `62df86b`)

MacBook Air M1, 8 GB, macOS 27.2.1, Command Line Tools only. **10 passed, 0 failed, 0 skipped.**

| Check | Result | Detail (no recognized text logged) |
|---|---|---|
| NemotronDirectManager.oneShotProcessOnRealAudio | PASS | 137 chars, expected words present |
| NemotronDirectManager.chunkedAppendAtTapBufferSize | PASS | 94 × 4096-frame buffers; partial 118 chars, final 137 chars, expected words present |
| NemotronProvider.emitsRecognizablePartialForRealAudio | PASS | first partial 35 chars, expected words present |
| NemotronProvider.secondSessionAfterStopAlsoProducesPartials | PASS | |
| NemotronProvider.startThrowsWhenModelNotLoaded | PASS | |
| NemotronProvider.zeroFrameBufferIsSafe | PASS | |
| Registry.installedNemotronAutoLoads+statusReadyNemotron | PASS | status "Ready — Nemotron" |
| Registry.nemotronNotLoadedWhenLiveTranscriptionOff | PASS | |
| Registry.installedParakeetAutoLoads | PASS | |
| Status.installedButNotLoadedFallsBackToSpeechPermissionRequired | PASS | |

What this establishes: with the real installed models and real recorded speech fed through the
app's own Nemotron provider in production call order, partial captions are produced, contain the
expected words, survive stop/restart, and the provider registry auto-loads installed models.
What it does **not** establish: that captions appear on screen while speaking into the installed
app (microphone tap, HUD/preview display, permissions). That remains the physical acceptance step.

**Measurement finding (not fixed): Nemotron model load is very slow on this Mac.** Each of the
five Nemotron loads in the run took, from "Loading Nemotron CoreML models" to "loaded
successfully": 8m09s, 7m34s, 5m36s, 2m32s, 7m30s. Parakeet's encoder compiled in 52s the first
time and ~0.1s afterwards (compiled model cached); Nemotron showed no such caching between loads.
In the app this means that after each launch live captions are unavailable for minutes while the
model loads, and dictations in that window get final text only. Cause not yet diagnosed (candidates:
CoreML recompilation of the Nemotron package on every load, or memory pressure on an 8 GB machine).
This is a likely contributor to "live transcription doesn't work" reports and should be measured in
the installed app before any fix is attempted.

**Source reading (FluidAudio 0.15.4, revision `b9d4372`).** Nemotron already ships precompiled
`.mlmodelc` bundles; FluidAudio does no `.mlpackage` compilation for it. `loadModels(from:)` calls
`MLModel.load` four or five times (preprocessor, int8 encoder, decoder, joint, fused decoder_joint)
with `computeUnits = .cpuAndNeuralEngine`. The whole gap in the log sits inside those calls, so the
time is spent in Core ML / the Neural Engine compiler preparing the models for this device, not in
FluidAudio or DexDictate code. In the app, `TranscriptionProviderRegistry` creates one provider and
`downloadModelsIfNeeded()` returns early once loaded, so the app loads Nemotron once per launch (the
probe loaded it five times by design). Which model and which compute unit are slow is not yet known.

**Next measurement (diagnostic only, changes no app code):**
`DEXDICTATE_SKIP_ASSET_CATALOG=1 swift run --manifest-cache none LiveProviderProbe --nemotron-load-timing`
loads each Nemotron `.mlmodelc` on its own: twice with `.cpuAndNeuralEngine`, then once with
`.cpuOnly` and once with `.cpuAndGPU`, printing `TIME`/`TOTAL` lines in milliseconds. It decides
between the candidate fixes: if the second Neural Engine pass is fast, the cost is a per-process
first load and can be hidden by loading in the background (already the case) plus a clear status;
if the encoder is slow on every pass, the options are a different compute-unit setting for the
encoder (needs an accuracy and latency check) or reporting upstream. No fix is applied until this
measurement exists.

**Measured on the MacBook (commit `95c7071`, 2026-12-11).** Per-model `MLModel.load` times:

| Compute units | encoder_int8 (563 MiB) | other four models | Total |
|---|---|---|---|
| cpuAndNeuralEngine, 1st load | 305,848 ms | 689 ms | 306.5 s |
| cpuAndNeuralEngine, 2nd load (same process) | 287,445 ms | 679 ms | 288.1 s |
| cpuOnly | 4,767 ms | 390 ms | 5.2 s |
| cpuAndGPU | 5,941 ms | 444 ms | 6.4 s |

The whole delay is the int8 encoder being prepared for the Neural Engine, about 5 minutes on every
load, with no reuse even inside one process. CPU or GPU loads take about 5-6 seconds. FluidAudio
chose the Neural Engine for inference speed, so a CPU/GPU setting can't be adopted until its
streaming speed and transcript accuracy are measured:
`DEXDICTATE_SKIP_ASSET_CATALOG=1 swift run --manifest-cache none LiveProviderProbe --nemotron-compute-compare`
prints load time, per-call and total processing time, real-time factor, and word edits versus the
Neural Engine transcript (no transcript text). Any change to the app's compute-unit setting is a
behaviour change under the feature freeze and needs approval.

**Compute-unit comparison, first run (commit `475d214`, 8.0 s of sample speech, one pass each):**

| Setting | Load | Processing | Worst single call | Real-time factor | Word edits vs Neural Engine |
|---|---|---|---|---|---|
| cpuOnly | 26.6 s | 10.6 s | 10.1 s | 1.34 | 0 of 25 |
| cpuAndGPU | 5.9 s | 8.5 s | 7.6 s | 1.12 | 0 of 25 |
| cpuAndNeuralEngine | 99.6 s | 1.7 s | 0.76 s | 0.26 | baseline |

Same transcript on all three. On CPU/GPU almost all processing time was one call, most likely Core
ML's one-off first-prediction cost, which a load-time warm-up would absorb. The probe now runs the
sample twice per setting to measure the warmed steady state before any recommendation. The Neural
Engine load took 99.6 s here versus 288-306 s earlier, so that load time varies widely between runs.


**Scripted:** `scripts/macbook_backup.sh --dry-run` first (shows sizes and checks free space), then
`scripts/macbook_backup.sh`. It only copies into `~/DexDictate-backup-<timestamp>`: the app with its
signature, executable hash, version and signing identity, both preference domains,
`~/Library/Application Support/DexDictate` and `~/Library/Application Support/FluidAudio/Models`.
It verifies the copies and writes `ROLLBACK.txt` and `MANIFEST.txt`. It has not been run on macOS
from the cloud (syntax-checked only). The manual equivalent follows.

The 11 CI-skipped live-provider tests: `scripts/run_live_provider_tests.sh` (logs to
`artifacts/live-provider-tests/`, reports passed/failed/skipped per test).

```bash
APP="/Applications/DexDictate.app"; [ -d "$APP" ] || APP="$HOME/Applications/DexDictate.app"
BK="$HOME/DexDictate-backup-$(date +%Y%m%dT%H%M%S)"; mkdir -p "$BK"
df -h "$HOME"                                         # need several GB free (bundle + models)
/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist" | tee "$BK/version.txt"
shasum -a 256 "$APP/Contents/MacOS/DexDictate" | tee "$BK/executable.sha256"
codesign -dvv "$APP" 2>&1 | tee "$BK/codesign.txt"    # record Authority / TeamIdentifier / CDHash
ditto "$APP" "$BK/DexDictate.app"                     # preserves signature
defaults export com.westkitty.dexdictate.macos "$BK/preferences.plist"
ls -la "$HOME/Library/Application Support" | grep -i dex   # then ditto each DexDictate dir (models, history) into $BK
shasum -a 256 "$BK/DexDictate.app/Contents/MacOS/DexDictate"   # must equal executable.sha256
```

Rollback: quit DexDictate, `ditto "$BK/DexDictate.app" "$APP"`, then
`defaults import com.westkitty.dexdictate.macos "$BK/preferences.plist"`, and relaunch. Rehearse it once
before installing the candidate. If the signing identity changed, macOS may ask again for Accessibility
and Microphone access.

## Candidate installation (requires separate approval)

```bash
git fetch origin claude/dexdictate-cloud-stabilization-dojtn4 && git checkout <CI-verified SHA>
swift test                        # expect 0 failures; record skips separately
make lint                         # now portable
./build.sh --no-install           # builds and signs .build/DexDictate.app only
./build.sh --user                 # or --system; install is now an explicit step
```

## Physical acceptance procedure

Record pass/fail with evidence (screen recording or log excerpt) for each item:

1. Cold launch (reboot or quit and relaunch) **without opening the popover**. The hotkey works, and with
   Live Preview on the HUD caption surface appears.
2. Words are visible during speech (record which provider: check `livePreviewDiagnostics` and the log
   line `Live preview — <provider> session started`).
3. No focus stealing from the target app.
4. Final output appears exactly once.
5. Ten successive utterances complete with no stuck Transcribing state.
6. Rapid hold-to-talk presses, and toggle mode with presses during transcription.
7. Provider failure recovery: revoke Speech Recognition (or remove the Nemotron model) mid-use. A reason
   is shown, final dictation still works, and captions return in the next session after restoring.
8. Stop during transcription inserts nothing late, and restart works.
9. Brave and a native editor (TextEdit) both receive text.
10. No final-dictation regression against the checkpoint build: same audio, same text, and comparable
    latency.
