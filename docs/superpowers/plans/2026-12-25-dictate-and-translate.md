# Dictate & Translate: Design and Implementation Plan

**Status:** proposed; no product code written yet.

**Goal:** A second, separate trigger. Hold it, speak English, and the Spanish translation is
pasted at the cursor. The existing trigger keeps pasting English exactly as it does today.

**First language pair:** English → Spanish (`en` → `es`).

## 1. Recommended approach

| Question | Decision |
|---|---|
| How is it invoked? | Its own shortcut, separate from the dictation trigger |
| What translates? | Apple's Translation framework, on device |
| Minimum OS for this feature | macOS 26. The app itself stays at macOS 14 |
| If translation fails? | Paste nothing. Keep the English in history and say why |
| What does history store? | Both the English and the Spanish |

### Why Apple Translation

| Option | Verdict |
|---|---|
| **Apple Translation** | **Chosen.** Apple states translations are processed on the user's device and that usage metrics it may collect exclude the text itself. No bundled model or new package. |
| Whisper's `translate` task | Not possible: it only translates *into* English, and the bundled `tiny.en` is English-only. |
| Smart Cleanup's OpenAI-compatible server | Possible later backend. Needs a running server, and may send text off the Mac. |
| Bundled translation model | Adds a dependency and a model download. Reconsider only if quality fails. |

Availability, from Apple's documentation:

- `TranslationSession` and `LanguageAvailability`: macOS 15.
- `TranslationSession(installedSource:target:)`, which needs no SwiftUI view: **macOS 26.0**.
- The variant with `preferredStrategy` (`highFidelity` / `lowLatency`): macOS 26.4.
- The direct session throws on translate if a language is missing. Apple directs apps to a
  `.translationTask` session to ask permission to download languages.

On macOS 15, sessions come only from a SwiftUI view. Doing that from a menu-bar app with no
visible window is unproven, so macOS 15 is out of scope for v1. The project's docs record the
development Mac as macOS 26.5.1 with Xcode 26.

## 2. User experience

1. **Settings → Translation** (new page): enable the feature, download Spanish, record a
   shortcut, and run a "Translate a test phrase" check.
2. Hold the translation trigger and speak. The HUD reads `Listening → Spanish`.
3. Release. The HUD reads `Transcribing…`, then `Translating…`.
4. The Spanish is inserted, with the same focus, secure-field, per-app, clipboard-restore and
   undo behavior as normal dictation.

Rules:

- The feature is off, with no shortcut assigned, until the user sets it up. ⇧ + the current
  trigger is the suggested shortcut.
- It uses the same `Hold to Talk` / `Click to Toggle` setting as dictation.
- `Auto-paste` off still means nothing is pasted; the result goes to history.
- The live caption stays in English, because it shows speech in progress.

## 3. Data flow

```text
Dictation trigger ───┐
                     ├─► record ─► transcribe ─► commands, vocabulary, profanity filter
Translation trigger ─┘                                      │
                                      ┌─ dictate ───────────┤
                                      │                     └─ translate ─► Spanish
                                      ▼                                        │
                              history + focus check + OutputCoordinator ◄──────┘
```

Commands, vocabulary and the profanity filter run on the English first. "Scratch that" and
spoken punctuation therefore keep working, and corrected names reach the translator.

## 4. Components

New, in `Sources/DexDictateKit/Translation/`:

```swift
public enum DictationOutputMode: Equatable, Sendable {
    case dictate
    case translate(to: TranslationTarget)
}

/// v1 has one case. Adding a language means adding a case and testing it.
public enum TranslationTarget: String, Codable, CaseIterable, Sendable {
    case spanish = "es"
}

public enum TranslationReadiness: Equatable, Sendable {
    case ready, needsDownload, unsupportedPair, unsupportedOS
}

public protocol TextTranslating: Sendable {
    func readiness(for target: TranslationTarget) async -> TranslationReadiness
    func translate(_ text: String, to target: TranslationTarget) async throws -> String
}
```

- `AppleTextTranslator`: the `@available(macOS 26, *)` implementation.
- `UnavailableTextTranslator`: used on older systems; always reports `unsupportedOS`.
- `TranslationSettings`: enabled flag, target, shortcut. Separate from `AppSettings`, as
  `SmartCleanupSettings` is, but **Restore Defaults must reset it too**.

Changes to existing files:

| File | Change |
|---|---|
| `Permissions/InputMonitor.swift` | Match two shortcuts and pass the mode to the engine |
| `TriggerShortcutConflictChecker.swift` | Reject a translation shortcut identical to the dictation trigger, and vice versa |
| `TranscriptionEngine.swift` | Carry the mode per utterance; add the asynchronous translate step |
| `TranscriptionHistory.swift` | Optional `translation` (text + language) on `HistoryItem` |
| `HistoryDisplaySupport.swift`, `HistoryView.swift`, `HistoryWindow.swift` | Show, copy, search and export the translation, with the English beneath |
| `SmartCleanup/SmartCleanupCoordinator.swift` | Skip translated items |
| `TranscriptionFeedback.swift`, `Toast/` | Translation failure messages |
| `ShortcutRecorder.swift` | Accept either shortcut rather than only the dictation trigger |
| `SettingsWindow/` | New Translation page and sidebar entry |
| `FloatingHUD.swift` and popover status views | Translation states |

## 5. Details that are easy to get wrong

**Shortcut overlap.** Modifiers match as a *subset* today: a plain Middle Mouse trigger also
fires on ⇧ Middle Mouse. With two triggers, `InputMonitor` must choose the match with the most
required modifiers.

**Releasing the trigger.** In Hold to Talk, letting go of ⇧ before the button means the release
no longer matches the translation shortcut. Remember which trigger started the recording and
end it on that key or button's release, ignoring modifiers.

**Mode belongs to the utterance.** Set it in `startListening(mode:)` and never re-read settings
later. `pendingStartRequest` (a press queued while busy) must become an optional *mode*, or a
queued translation would start as plain dictation. `LastUtteranceSnapshot` needs it too, so an
accuracy retry of a translated utterance is translated again.

**`finalizeTranscription` is synchronous.** Its `defer` ends the transcription cycle and clears
the target app and focus snapshot. Starting a `Task` inside it would lose both. Split it:

1. `prepare`: existing command, vocabulary and filter handling.
2. `translate`: only in translate mode, awaited, with an 8-second limit.
3. `commit`: history, focus check and delivery, with the existing `defer`.

The engine stays in `.transcribing` throughout, plus a new `ActivityPhase.translating`. No new
`EngineState` is needed. After the await, check `currentSessionId` and `state` again, as the
Parakeet path does, so a stopped session cannot paste late. The focus check runs *after*
translation, so it covers the longer wait. `stopSystem()` cancels the task.

**Line breaks.** Split on newlines, translate non-empty lines as a batch, then rejoin, so
"new paragraph" survives.

**Custom commands.** A "Dex [keyword]" snippet is inserted exactly as saved, not translated.

**Profanity filter.** It filters the English. The Spanish output is not separately filtered.

**Undo and tuning.** Undo must target the inserted Spanish. Tail-delay tuning and
`originalTranscript` keep using the English.

## 6. Failure behavior

Untranslated English is never pasted from the translation trigger: it could land in a message
to someone expecting Spanish. The clipboard is also left alone.

| Situation | Result |
|---|---|
| Spanish not downloaded | "Spanish isn't downloaded", with a button to the Translation page |
| macOS older than 26 | Page explains the requirement; shortcut cannot be enabled |
| Error, empty result or timeout | English saved to history; "Translation failed. Nothing was pasted." |
| Focus moved or secure field | Same handling as dictation, using the Spanish text |

Check readiness when the app starts, when the page opens and after a download. If the cached
state is not ready, refuse at trigger press, before the user speaks.

## 7. Implementation phases

Each phase should build and pass tests on its own.

- [ ] **Phase 0: spike on the Mac.** In a throwaway build of the *signed app*, confirm:
  - the direct session translates while DexDictate is in the background;
  - the Spanish download prompt works from the Settings window;
  - time to translate a short sentence, first call and later calls;
  - `otool -L` shows Translation weak-linked, so macOS 14 still launches;
  - the CI image's SDK includes the macOS 26 API.

  Stop and revisit section 1 if the first check fails.
- [ ] **Phase 1: translation service.** Protocol, Apple backend, settings, line splitting,
  timeout, fake translator and tests.
- [ ] **Phase 2: engine.** Per-utterance mode, the prepare/translate/commit split, failure
  handling, history field. Dictation-mode behavior must not change.
- [ ] **Phase 3: trigger.** Two-shortcut matching, release tracking, conflict checks.
- [ ] **Phase 4: interface.** Settings page, HUD and popover states, history display.
- [ ] **Phase 5: release work.** README, help, bible ledger, feature matrix, manual checks.

## 8. Tests

Automated, using a fake `TextTranslating`:

- Dictation mode never calls the translator, and its output is unchanged.
- Translate mode delivers the Spanish; history holds both texts.
- Error, empty result and timeout: no delivery, clipboard unchanged, engine returns to `ready`.
- Stopping mid-translation: a late result is dropped.
- A press queued while busy keeps its mode; an accuracy retry keeps its mode.
- "Scratch that" and custom commands do not call the translator.
- Paragraph breaks survive.
- ⇧ + trigger selects translation; the plain trigger selects dictation; releasing ⇧ first
  still ends the recording; identical shortcuts are rejected.
- History saved by older versions still loads.
- Restore Defaults clears translation settings.

Manual, on the Mac: Notes, a browser text box, a chat app and a password field; Undo; Spanish
not downloaded; Wi-Fi off after the download; and a Spanish speaker's review of about 20
representative sentences, including questions, names, numbers and informal phrasing.

## 9. Not in v1

Speaking Spanish to get English, automatic language detection, translating selected text,
choosing formal or informal address or a regional variety, languages other than Spanish, and
macOS 15 support.

Adding a target language later should need only a `TranslationTarget` case, a language picker
and testing. Speaking another language is a larger project: `WhisperService` fixes the language
to English, and the bundled model only understands English.

## 10. Open decisions

1. **Shortcut:** is ⇧ + the current trigger a comfortable suggestion?
2. **Failure:** is "paste nothing" right, or should it offer a one-click "Paste English"?

Neither blocks Phases 0 or 1.

## References

- [TranslationSession](https://developer.apple.com/documentation/translation/translationsession)
- [init(installedSource:target:)](https://developer.apple.com/documentation/translation/translationsession/init(installedsource:target:))
- [LanguageAvailability](https://developer.apple.com/documentation/translation/languageavailability)
- [Developer forum: "Offline models not available" despite `.installed`](https://developer.apple.com/forums/thread/813109).
  Only the title was seen, as the page would not load. Read it during Phase 0.
