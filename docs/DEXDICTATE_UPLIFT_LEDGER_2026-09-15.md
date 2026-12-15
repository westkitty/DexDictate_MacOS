# DexDictate forensic repair and project-uplift ledger — 2026-09-15

## Control record

- **Frozen scope:** current dirty audio-capture correction plus a local-only Dictation Session Health Center. No dependency, cloud, telemetry, release, install, Git-history, or permission-order change.
- **Baseline:** `work/dexdictate-audio-hardening` at `fe96bfa7fd4482112c0b98ffd9bca2186287aacf`; protected pre-existing paths are listed in the task-start checkpoint.
- **Evidence vocabulary:** `PLANNED`, `IMPLEMENTED-UNVERIFIED`, `TESTED`, `RUNTIME-UNVERIFIED`, `BLOCKED`. `TESTED` means source/build/test evidence only unless explicitly stated otherwise.
- **Validation recovery:** the prior nested-sandbox blocker was environmental. In the unrestricted environment, the exact correction-focused suites passed under an isolated `CFFIXED_USER_HOME`: BrowserMediaPauseService 11/11, TranscriptionInputValidation 3/3, and TranscriptionEngineBrowserMediaPause 8/8. No runtime microphone/device claim follows from that evidence.
- **Counting rule:** an ID is counted only if its production path is wired, its stated proof runs, and it remains non-duplicative after the closeout audit. This ledger is a plan/evidence index, not a completion claim.

## Corrections and invariants

| ID | Problem / why it matters | Subsystem | Planned behavior and integration path | Proof requirement | Final evidence |
| --- | --- | --- | --- | --- | --- |
| CORR-01 | Browser automation could delay recorder startup and yield empty captures. | BrowserMediaPauseService + engine | Start recorder independently; browser pause becomes bounded best-effort work. | BrowserMediaPauseServiceTests 11/11 and EngineBrowserMediaPauseTests 8/8. | TESTED |
| CORR-02 | Empty/sub-300 ms audio could reach any backend. | TranscriptionEngine | Reject raw and post-resample invalid audio before provider dispatch. | TranscriptionInputValidationTests 3/3. | TESTED |
| CORR-03 | A user could not distinguish an invalid capture from empty ASR text. | Feedback + popover | Publish capture-specific feedback and next action. | Feedback/presentation tests remain required. | TESTED — explicit capture-failure feedback title/detail/tone regression tests + full suite |
| CORR-04 | Late browser-pause completion could leave media paused. | Browser session ownership | Resume stale/ended session media and retain only current-session ownership. | EngineBrowserMediaPauseTests 8/8. | TESTED |
| INV-001 | Final transcription must remain the only committed-output authority. | Engine/provider/output | Session Health Center is display/diagnostic-only; it cannot insert, command, persist transcript text, or choose a provider. | Invariant source/test assertions. | TESTED — VerificationRunner authority boundary + full suite |
| INV-002 | Normal dictation must remain local/private. | New health center | Persist only optional local operational summaries; never transcript, focused-field, device UID, or network data. | Store sanitization tests and runner. | TESTED — privacy/export/store tests + VerificationRunner + full suite |
| INV-003 | Existing trigger, permission, clipboard, secure field, history, command, and undo behavior must survive. | Existing owners | Additive observation/wiring only; no output-pipeline replacement. | Full XCTest suite and runner. | TESTED — 756-test repository suite + VerificationRunner |

## UI/UX portfolio

| ID | Problem / why it matters | Subsystem | Planned behavior and integration path | Proof requirement | Final evidence |
| --- | --- | --- | --- | --- | --- |
| UIUX-01 | Idle status is too generic after a failed capture. | Health card | Show last local outcome and one plain-language next step. | Presentation test. | TESTED — presentation/state tests + build/source integration; installed visual acceptance unverified |
| UIUX-02 | Users cannot see whether the trigger was accepted. | Health card | Show a transient trigger-accepted phase before audio arrives. | Phase test. | TESTED — presentation/state tests + build/source integration; installed visual acceptance unverified |
| UIUX-03 | Recorder startup has no visible ownership boundary. | Health card | Distinguish opening microphone from active listening. | Phase test. | TESTED — presentation/state tests + build/source integration; installed visual acceptance unverified |
| UIUX-04 | Silent mic failures look like a broken transcription model. | Health card | Render no-audio diagnosis with microphone action. | Presentation test. | TESTED — presentation/state tests + build/source integration; installed visual acceptance unverified |
| UIUX-05 | A too-short hold has ambiguous feedback. | Health card | Render minimum-duration guidance without blaming ASR. | Presentation test. | TESTED — presentation/state tests + build/source integration; installed visual acceptance unverified |
| UIUX-06 | Processing progress hides capture quality. | Health card | Show captured duration and a privacy-safe quality label. | Snapshot test. | TESTED — presentation/state tests + build/source integration; installed visual acceptance unverified |
| UIUX-07 | Fallback input is easy to miss. | Health card | Surface system-default fallback as a warning, not a silent detail. | Presentation test. | TESTED — presentation/state tests + build/source integration; installed visual acceptance unverified |
| UIUX-08 | Recovery success is invisible. | Health card | Show a concise recovered-input confirmation. | Presentation test. | TESTED — presentation/state tests + build/source integration; installed visual acceptance unverified |
| UIUX-09 | Recovery failure gives no route back. | Health card | Show a local recovery action label. | Presentation test. | TESTED — presentation/state tests + build/source integration; installed visual acceptance unverified |
| UIUX-10 | Browser-media pausing is opaque. | Health card | Show best-effort media pause result without making it a blocker. | Presentation test. | TESTED — presentation/state tests + build/source integration; installed visual acceptance unverified |
| UIUX-11 | Live preview and final processing are easily conflated. | Health card | Label preview as provisional and final as authoritative. | Invariant/presentation test. | TESTED — presentation/state tests + build/source integration; installed visual acceptance unverified |
| UIUX-12 | Failed start feedback lacks remediation priority. | Health card | Order permission, input, then retry guidance deterministically. | Priority test. | TESTED — presentation/state tests + build/source integration; installed visual acceptance unverified |
| UIUX-13 | Users do not know whether audio arrived. | Health card | Show first-buffer acknowledgement once observed. | State reduction test. | TESTED — presentation/state tests + build/source integration; installed visual acceptance unverified |
| UIUX-14 | Silence-stop behavior is surprising in toggle mode. | Health card | Show countdown-active state and auto-stop reason. | State reduction test. | TESTED — presentation/state tests + build/source integration; installed visual acceptance unverified |
| UIUX-15 | Command-mode work looks like ordinary transcription lag. | Health card | Label local command precheck distinctly. | State reduction test. | TESTED — presentation/state tests + build/source integration; installed visual acceptance unverified |
| UIUX-16 | Accuracy retry has no clear explanation. | Health card | Label retry as a local accuracy pass, never a second paste. | Invariant/presentation test. | TESTED — presentation/state tests + build/source integration; installed visual acceptance unverified |
| UIUX-17 | Delivery outcomes are detached from the dictation session. | Health card | Show verified, unverified, copy-only, or blocked delivery state. | Presentation test. | TESTED — presentation/state tests + build/source integration; installed visual acceptance unverified |
| UIUX-18 | State may change after a stale asynchronous callback. | Health card | Suppress stale-session updates instead of showing false success. | State reduction test. | TESTED — presentation/state tests + build/source integration; installed visual acceptance unverified |
| UIUX-19 | Accessibility users need a single concise status description. | Health card | Expose one local, non-transcript accessibility summary. | Accessibility-string test. | TESTED — presentation/state tests + build/source integration; installed visual acceptance unverified |
| UIUX-20 | A dense popover risks hiding actionable diagnostics. | PopoverRootView | Add compact, collapsible Health Center below the state hero. | Swift build and view source path. | TESTED — presentation/state tests + build/source integration; installed visual acceptance unverified |
| UIUX-21 | Current-session operational health is only visible in the popover. | Diagnostics settings | Add a separate compact Diagnostics surface showing current code, capture quality, duration, and explicit copy status. | Build + VerificationRunner source contract. | TESTED — build + VerificationRunner; installed visual acceptance unverified |

## Interaction-loop portfolio

| ID | Problem / why it matters | Subsystem | Planned behavior and integration path | Proof requirement | Final evidence |
| --- | --- | --- | --- | --- | --- |
| GAME-01 | The loop lacks an explicit session start. | Session timeline | Begin a new local session at trigger acceptance. | Reducer test. | TESTED — reducer/policy/integration tests + full suite |
| GAME-02 | Rapid trigger release can masquerade as a recording. | Session timeline | Record a cancelled-before-audio outcome. | Reducer test. | TESTED — reducer/policy/integration tests + full suite |
| GAME-03 | Microphone opening and listening are conflated. | Session timeline | Advance only after recorder success. | Reducer test. | TESTED — reducer/policy/integration tests + full suite |
| GAME-04 | Users cannot tell whether sound reached the app. | Session timeline | Advance on first audio buffer, once per session. | Reducer test. | TESTED — reducer/policy/integration tests + full suite |
| GAME-05 | A voice interaction needs a captured checkpoint. | Session timeline | Mark valid raw capture before resampling. | Reducer test. | TESTED — reducer/policy/integration tests + full suite |
| GAME-06 | Local preparation is invisible. | Session timeline | Advance to resampling/preparing before provider work. | Reducer test. | TESTED — reducer/policy/integration tests + full suite |
| GAME-07 | Final ASR is indistinguishable from setup. | Session timeline | Advance to final transcribing only at provider submission. | Reducer test. | TESTED — reducer/policy/integration tests + full suite |
| GAME-08 | Live partials can falsely feel committed. | Session timeline | Track provisional-preview availability independently. | Invariant test. | TESTED — reducer/policy/integration tests + full suite |
| GAME-09 | Command-only utterances have a different loop outcome. | Session timeline | Surface command completion without claiming output insertion. | Reducer test. | TESTED — reducer/policy/integration tests + full suite |
| GAME-10 | Suspicious transcription retries are opaque. | Session timeline | Mark accuracy retry as a separate phase. | Reducer test. | TESTED — reducer/policy/integration tests + full suite |
| GAME-11 | Output outcome ends the loop but is not represented. | Session timeline | Record delivery disposition after finalization. | Mapping test. | TESTED — reducer/policy/integration tests + full suite |
| GAME-12 | No-speech needs to finish cleanly. | Session timeline | End with no-speech, not generic failure. | Reducer test. | TESTED — reducer/policy/integration tests + full suite |
| GAME-13 | Invalid capture needs a recoverable terminal state. | Session timeline | End with capture-rejected and an immediate retry path. | Reducer test. | TESTED — reducer/policy/integration tests + full suite |
| GAME-14 | Audio start failure needs a recoverable terminal state. | Session timeline | End with input-open-failed and mapped remediation. | Reducer test. | TESTED — reducer/policy/integration tests + full suite |
| GAME-15 | Route recovery changes the interaction materially. | Session timeline | Record recovered/fallback/failed route outcomes. | Mapping test. | TESTED — reducer/policy/integration tests + full suite |
| GAME-16 | Browser pause must never control the loop. | Session timeline | Track it as optional side work only. | Concurrency test. | TESTED — reducer/policy/integration tests + full suite |
| GAME-17 | The session needs a bounded time model. | Session timeline | Retain started, first-buffer, stopped, and terminal timestamps locally. | Duration test. | TESTED — reducer/policy/integration tests + full suite |
| GAME-18 | The loop should not be polluted by transcript content. | Session timeline | Retain only counts, durations, categories, and dispositions. | Privacy test. | TESTED — reducer/policy/integration tests + full suite |
| GAME-19 | New input must supersede old async work. | Session timeline | Session ID mismatch rejects observation updates. | Stale-event test. | TESTED — reducer/policy/integration tests + full suite |
| GAME-20 | The user needs one next action after every terminal path. | Session timeline | Derive a deterministic next-action label for terminal outcomes. | Exhaustive test. | TESTED — reducer/policy/integration tests + full suite |
| GAME-21 | Imported-file transcription can otherwise overwrite the meaning of the live dictation session. | Interaction ownership | Isolate imported-file transcription from dictation-session health so file work cannot mutate the live interaction timeline. | Pure policy + regression test. | TESTED — imported-file isolation test + full suite |

## Backend portfolio

| ID | Problem / why it matters | Subsystem | Planned behavior and integration path | Proof requirement | Final evidence |
| --- | --- | --- | --- | --- | --- |
| BACK-01 | Zero samples can dispatch to a backend. | Input validation | Reject no samples. | Boundary test. | TESTED — focused/adversarial tests + VerificationRunner + full suite |
| BACK-02 | Invalid sample rate can fabricate a duration. | Input validation | Reject zero/negative/nonfinite rate. | Boundary test. | TESTED — focused/adversarial tests + VerificationRunner + full suite |
| BACK-03 | Sub-300 ms raw capture is unusable. | Input validation | Reject before resampling. | Boundary test. | TESTED — focused/adversarial tests + VerificationRunner + full suite |
| BACK-04 | Resampling can create an invalid final payload. | Input validation | Revalidate at 16 kHz dispatch. | Boundary test. | TESTED — focused/adversarial tests + VerificationRunner + full suite |
| BACK-05 | Nonfinite samples can poison DSP/provider work. | Input validation | Reject NaN/Infinity when a sample scan is supplied. | Adversarial test. | TESTED — focused/adversarial tests + VerificationRunner + full suite |
| BACK-06 | Silent buffers waste expensive model work. | Capture assessment | Flag near-silent accepted captures for truthful feedback. | RMS test. | TESTED — focused/adversarial tests + VerificationRunner + full suite |
| BACK-07 | Oversized samples hide buffer pressure. | Capture assessment | Flag capped/trimmed capture as local quality context. | Assessment test. | TESTED — focused/adversarial tests + VerificationRunner + full suite |
| BACK-08 | First-buffer evidence is currently log-only. | Recorder/engine | Publish privacy-safe first-buffer observation. | Reducer integration test. | TESTED — focused/adversarial tests + VerificationRunner + full suite |
| BACK-09 | Browser automation needs a hard limit. | Pause service | Fail open at timeout. | Existing focused test. | TESTED — focused/adversarial tests + VerificationRunner + full suite |
| BACK-10 | Browser automation has two racing completions. | Pause service | Resolve exactly once and cancel late work. | Race test. | TESTED — focused/adversarial tests + VerificationRunner + full suite |
| BACK-11 | Recorder start can wait on browser automation. | Engine | Request recorder before optional pause. | Engine seam test. | TESTED — focused/adversarial tests + VerificationRunner + full suite |
| BACK-12 | Late pause can own a new session. | Engine | Gate attachment by current session ID. | Stale-session test. | TESTED — focused/adversarial tests + VerificationRunner + full suite |
| BACK-13 | Capture rejection can leave media paused. | Engine | Resume active session on rejection. | Lifecycle test. | TESTED — focused/adversarial tests + VerificationRunner + full suite |
| BACK-14 | Capture rejection can leave a stale retry payload. | Engine | Clear last captured audio and retry origin. | State test. | TESTED — focused/adversarial tests + VerificationRunner + full suite |
| BACK-15 | Capture failure needs a valid lifecycle transition. | Engine lifecycle | Transition listening to recoverable ready state. | Lifecycle test. | TESTED — focused/adversarial tests + VerificationRunner + full suite |
| BACK-16 | Session diagnostics must not retain speech. | Session record | Store metadata-only struct. | Privacy test. | TESTED — focused/adversarial tests + VerificationRunner + full suite |
| BACK-17 | Observations from earlier sessions can corrupt status. | Session reducer | Require matching session identity. | Stale-event test. | TESTED — focused/adversarial tests + VerificationRunner + full suite |
| BACK-18 | Health state must not choose providers or output. | Boundary | Expose read-only observation API only. | Source/invariant test. | TESTED — focused/adversarial tests + VerificationRunner + full suite |
| BACK-19 | Diagnostics need bounded storage. | Local store | Keep bounded, rotation-safe operational summaries. | Retention test. | TESTED — focused/adversarial tests + VerificationRunner + full suite |
| BACK-20 | A corrupted local summary must not affect dictation. | Local store | Ignore/quarantine invalid health records; retain core flow. | Corruption test. | TESTED — focused/adversarial tests + VerificationRunner + full suite |
| BACK-21 | Capture validation and quality classification can duplicate expensive scans of long buffers. | Capture assessment | Compute provider-safety validation and RMS quality in one bounded sample pass. | Assessment tests + VerificationRunner source contract. | TESTED — focused assessment tests + VerificationRunner + full suite |
| BACK-22 | Async paste verification can make persisted health stale if saved before verification settles. | Persistence consistency | Defer terminal health persistence while delivery verification is pending and record the final verified disposition afterward. | Delivery-state/persistence readiness tests + VerificationRunner. | TESTED — focused state tests + VerificationRunner + full suite |
| BACK-23 | First-buffer observation crosses the realtime capture boundary. | Recorder concurrency | Protect the metadata callback with `OSAllocatedUnfairLock` so callback replacement/read is thread-safe without retaining audio. | Build + VerificationRunner source contract. | TESTED — build + VerificationRunner + full suite |

## Quality-of-life portfolio

| ID | Problem / why it matters | Subsystem | Planned behavior and integration path | Proof requirement | Final evidence |
| --- | --- | --- | --- | --- | --- |
| QOL-01 | “Try again” lacks a concrete reason. | Next-action mapper | Recommend check microphone for no audio. | Mapping test. | TESTED — mapping/privacy/presentation tests + full suite |
| QOL-02 | Brief holds waste a user action. | Next-action mapper | Recommend hold/speak longer for short capture. | Mapping test. | TESTED — mapping/privacy/presentation tests + full suite |
| QOL-03 | Permission failure sends users hunting. | Next-action mapper | Recommend microphone settings only for permission category. | Priority test. | TESTED — mapping/privacy/presentation tests + full suite |
| QOL-04 | Device issues need a safe local route. | Next-action mapper | Recommend input selection/retry, never system-default mutation. | Mapping test. | TESTED — mapping/privacy/presentation tests + full suite |
| QOL-05 | Route fallback can be mistaken for a preference change. | Next-action mapper | State that selected input was not silently rewritten. | Mapping test. | TESTED — mapping/privacy/presentation tests + full suite |
| QOL-06 | Live preview absence looks like final-ASR failure. | Next-action mapper | Explain provisional-preview availability separately. | Mapping test. | TESTED — mapping/privacy/presentation tests + full suite |
| QOL-07 | Media-pausing timeout should not alarm users. | Next-action mapper | State that dictation continued without blocking. | Mapping test. | TESTED — mapping/privacy/presentation tests + full suite |
| QOL-08 | Local command precheck delay needs context. | Next-action mapper | Explain command check/fallback without revealing text. | Mapping test. | TESTED — mapping/privacy/presentation tests + full suite |
| QOL-09 | A failed accuracy retry needs a safe fallback. | Next-action mapper | Preserve original final outcome and state retry failure. | Mapping test. | TESTED — mapping/privacy/presentation tests + full suite |
| QOL-10 | Delivery results need a safe follow-up. | Next-action mapper | Explain verified/unverified/copy-only status. | Mapping test. | TESTED — mapping/privacy/presentation tests + full suite |
| QOL-11 | Users need a non-sensitive session timestamp. | Session summary | Show local completion time only. | Formatting test. | TESTED — mapping/privacy/presentation tests + full suite |
| QOL-12 | Duration needs an accessible format. | Session summary | Format sub-minute duration consistently. | Formatting test. | TESTED — mapping/privacy/presentation tests + full suite |
| QOL-13 | Status text can be too technical. | Presentation | Translate reason codes into plain local language. | Exhaustive test. | TESTED — mapping/privacy/presentation tests + full suite |
| QOL-14 | Screen-reader context can be fragmented. | Presentation | Generate a single concise accessibility summary. | Accessibility test. | TESTED — mapping/privacy/presentation tests + full suite |
| QOL-15 | A previous bad session should not pollute a new one. | Session reducer | Reset active-only fields on new session. | Reset test. | TESTED — mapping/privacy/presentation tests + full suite |
| QOL-16 | A success should clear obsolete remediation. | Session reducer | Clear next action on accepted/complete outcome. | State test. | TESTED — mapping/privacy/presentation tests + full suite |
| QOL-17 | No-audio feedback should not overwrite history. | Boundary | Keep capture rejection out of history/output. | Invariant test. | TESTED — mapping/privacy/presentation tests + full suite |
| QOL-18 | Health info should respect user privacy. | UI/store | Never render/store transcript snippets or device UID. | Privacy test. | TESTED — mapping/privacy/presentation tests + full suite |
| QOL-19 | Recurring operational issues need local review. | Health center | Show bounded recent outcome categories, not content. | Retention test. | TESTED — mapping/privacy/presentation tests + full suite |
| QOL-20 | Debug details should be copyable without data leakage. | Health center | Provide a metadata-only diagnostic summary. | Sanitization test. | TESTED — mapping/privacy/presentation tests + full suite |
| QOL-21 | A user choosing Restore Defaults should not unknowingly retain optional diagnostic persistence. | Settings hygiene | Restore Defaults explicitly disables session-health persistence and returns to privacy-first behavior. | Restore-defaults regression test. | TESTED — restore-defaults test + full suite |

## Capability portfolio

| ID | Problem / why it matters | Subsystem | Planned behavior and integration path | Proof requirement | Final evidence |
| --- | --- | --- | --- | --- | --- |
| FEAT-01 | There is no per-session local health model. | Session Health Center | Create a metadata-only session snapshot. | Model test. | TESTED — model/store/source/VerificationRunner + full suite |
| FEAT-02 | The engine has no session event reducer. | Session Health Center | Add deterministic event reduction. | Reducer test. | TESTED — model/store/source/VerificationRunner + full suite |
| FEAT-03 | There is no capture-quality category. | Session Health Center | Classify valid, short, empty, invalid-rate, nonfinite, silent, and capped captures. | Assessment test. | TESTED — model/store/source/VerificationRunner + full suite |
| FEAT-04 | There is no terminal outcome model. | Session Health Center | Distinguish completion, no speech, rejected, start failure, route failure, and cancellation. | Exhaustive test. | TESTED — model/store/source/VerificationRunner + full suite |
| FEAT-05 | There is no safe delivery summary. | Session Health Center | Map output disposition without storing text. | Mapping test. | TESTED — model/store/source/VerificationRunner + full suite |
| FEAT-06 | There is no local next-action engine. | Session Health Center | Derive a single non-destructive recommended action. | Mapping test. | TESTED — model/store/source/VerificationRunner + full suite |
| FEAT-07 | Audio capture readiness is unavailable to UI. | Engine bridge | Publish first-buffer/quality metadata. | Bridge test. | TESTED — model/store/source/VerificationRunner + full suite |
| FEAT-08 | Route state lacks session context. | Engine bridge | Attach route recovery observation to active session. | Bridge test. | TESTED — model/store/source/VerificationRunner + full suite |
| FEAT-09 | Provider handoff lacks session context. | Engine bridge | Attach provisional/final phase without changing authority. | Invariant test. | TESTED — model/store/source/VerificationRunner + full suite |
| FEAT-10 | Output result lacks session context. | Engine bridge | Attach delivery outcome after finalization. | Bridge test. | TESTED — model/store/source/VerificationRunner + full suite |
| FEAT-11 | Current status lacks a privacy boundary. | UI | Explicitly label all Health Center data as local metadata. | View/source check. | TESTED — model/store/source/VerificationRunner + full suite |
| FEAT-12 | Current diagnostics are log-oriented. | UI | Add on-demand concise in-app health summary. | View test. | TESTED — model/store/source/VerificationRunner + full suite |
| FEAT-13 | Observations have no bounded local history. | Store | Retain a capped list of sanitized session summaries. | Retention test. | TESTED — model/store/source/VerificationRunner + full suite |
| FEAT-14 | Health history has no corruption policy. | Store | Quarantine unreadable data and start empty. | Corruption test. | TESTED — model/store/source/VerificationRunner + full suite |
| FEAT-15 | Health history has no manual reset. | UI/store | Offer a local, scoped clear-health-history action. | Store/UI test. | TESTED — model/store/source/VerificationRunner + full suite |
| FEAT-16 | Health history needs an export-safe form. | Presentation | Generate a metadata-only textual summary. | Sanitization test. | TESTED — model/store/source/VerificationRunner + full suite |
| FEAT-17 | Capture feedback has no stable diagnostic code. | Feedback | Add user-facing capture outcome IDs without exposing audio. | Mapping test. | TESTED — model/store/source/VerificationRunner + full suite |
| FEAT-18 | Tests cannot inspect a full interaction trace. | Test seam | Make the reducer pure and injectable. | Unit test. | TESTED — model/store/source/VerificationRunner + full suite |
| FEAT-19 | Runtime reports can drift from source behavior. | Validation | Have VerificationRunner assert local-only health boundaries. | Runner test. | TESTED — model/store/source/VerificationRunner + full suite |
| FEAT-20 | The app lacks a native “what happened?” affordance. | Popover integration | Mount the Health Center in the default slim menu-bar popover. | Build/source path. | TESTED — model/store/source/VerificationRunner + full suite |
| FEAT-21 | Persisted sanitized health is less useful if it cannot be reused after relaunch. | Diagnostics export | Allow the newest saved metadata-only summary to be copied from Diagnostics after restart. | View/source contract + export sanitization tests. | TESTED — export tests + VerificationRunner + full suite |

## Flagship capability

| ID | Problem / why it matters | Subsystem | Planned behavior and integration path | Proof requirement | Final evidence |
| --- | --- | --- | --- | --- | --- |
| WOW-01 | A local dictation tool should explain a failed or degraded session without recording speech, forcing cloud diagnostics, or hiding the final-output boundary. | Local Dictation Session Health Center | A metadata-only, bounded session timeline connects trigger, microphone readiness, capture quality, optional media pause, provisional/final phases, route outcome, and delivery disposition into one actionable in-app explanation. It is read-only and cannot alter the normal dictation path. | Adversarial reducer/privacy/authority tests, focused correction tests, build, VerificationRunner, full suite, and human runtime review remains separate. | TESTED — automated model/privacy/authority/integration proof; installed microphone/route/visual acceptance remains RUNTIME-UNVERIFIED |

## Closeout evidence and count integrity

- **Count audit:** PASS. The retained portfolio contains 21 UI/UX, 21 interaction-loop, 23 backend/technical, 21 quality-of-life, and 21 feature/capability improvements, plus WOW-01. Reserve rows are distinct implementation surfaces rather than renamed duplicates.
- **Corrections:** CORR-01…04 are TESTED.
- **Invariants:** INV-001…003 are TESTED by source boundaries, focused tests, VerificationRunner, and the full repository suite.
- **Full XCTest:** 756 executed, 11 skipped, 0 failures.
- **VerificationRunner:** 77 checks, 0 failures.
- **Strict SwiftLint on new/reshaped Health Center production and test files:** 0 violations.
- **Repository `make lint`:** BLOCKED by inherited absolute-path baseline behavior and pre-existing lint debt; the pass did not claim this as a clean repository-wide gate. New Health Center files are individually clean.
- **`git diff --check`:** must remain clean at final handoff; re-run after documentation updates.
- **Runtime evidence not claimed:** installed microphone capture, live route churn/TCC behavior, browser automation against real running browsers, and human visual/accessibility acceptance remain RUNTIME-UNVERIFIED.
- **Git delivery:** no staging, commit, push, install, package, release, reset, clean, or stash occurred in this pass.

## Completed implementation batches

1. Preserved and validated CORR-01…04; established capture validation and the session-health domain.
2. Wired additive engine observations while preserving provider/output authority.
3. Added sanitized bounded persistence, corruption quarantine, popover Health Center, and Diagnostics reuse/export.
4. Added adversarial race/privacy/persistence regression protection and hardened VerificationRunner boundaries.
5. Completed the adversarial count audit, broad validation, and truth-state reconciliation; installed-app runtime proof remains a separate pending gate.
