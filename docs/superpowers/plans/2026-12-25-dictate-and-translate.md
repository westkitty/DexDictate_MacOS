# Two-Way Translation (Dictate & Highlight): Design and Implementation Plan

**Status:** proposed; no product code written yet.

**Goal:** hold a text conversation with a Spanish speaker, entirely on this Mac.

- **Speak → Spanish.** Hold ⇧ (Shift) with the usual dictation trigger, speak English, and the
  Spanish is pasted at the cursor. The trigger without ⇧ keeps pasting English as it does today.
- **Highlight → English.** Highlight a Spanish reply in any app to see it in English.

**Where it will be used:** mainly the text chat in Zoom and in browser meetings in Brave;
occasionally X (Twitter) and similar sites, also in Brave.

**Part of DexDictate:** both features are built into the existing app, not a companion app,
and are switched on in its Settings.

**Hard requirement:** all speech and text are processed on the Mac. The one network use is
downloading language files, once, after the user asks for it.

**Speed:** this is for live conversation, so translation must feel immediate. Targets, to be
checked in Phase 0: a short message translates in under 0.5 seconds, and the English panel
appears within 0.7 seconds of the shortcut.

**Who tests and decides:** the project owner. An assistant must never open, control, click or
type in Zoom, Brave, X or any other app, join or start a call, or take over the Mac's screen,
mouse or keyboard. It writes code, runs builds and automated tests that do not touch other
apps, and gives the owner short steps to try. Each phase starts only when the owner says so.

## 1. Recommended approach

| Question | Decision |
|---|---|
| How is speech translated? | ⇧ + the usual dictation trigger |
| How are replies translated? | Highlight + shortcut; optionally, highlighting alone |
| What translates? | Apple's Translation framework, on device |
| Minimum OS for these features | macOS 26. The app itself stays at macOS 14 |
| If translation fails? | Paste nothing. Keep the English in history and say why |
| What does history store? | Both the English and the Spanish |

### Why Apple Translation

| Option | Verdict |
|---|---|
| **Apple Translation** | **Chosen.** Handles both directions with no bundled model or new package. Apple states translations are processed on the user's device. It may collect usage metrics (app ID and language pair), not the text. |
| Ollama on this Mac, as used by Dex Vox | Ruled out by the project owner as too slow for live conversation. |
| **OPUS-MT, as used by Dexterpreter** | **Only fallback.** Fully self-contained, but needs a model per direction and an inference runtime added to this app. |
| Whisper's `translate` task | Only translates *into* English, and the bundled `tiny.en` is English-only. |
| A server on another machine, including a remote Smart Cleanup address | Ruled out: text would leave the Mac. |

### What the existing projects contribute

**[`westkitty/Dex_Vox`](https://github.com/westkitty/Dex_Vox)** already translates typed text
English ↔ Spanish with a local Ollama model, in `cast_desk/text_translation.py`.

It is not used here: a general chat model is too slow for this, and Dex Vox's documented
installation runs its models on a separate Mac over SSH. Its spoken call translation through
BlackHole is a separate feature (voice, not chat) and stays in Dex Vox.

[`westkitty/spanish_translator`](https://github.com/westkitty/spanish_translator)
(Dexterpreter) is an offline Android app: React and TypeScript, with models running through
Transformers.js. It turns Spanish **audio** into Spanish text and then English.

| Piece | Use here |
|---|---|
| Translation model `Xenova/opus-mt-es-en` | Right direction for highlighted replies, wrong one for speech. The `Xenova/opus-mt-en-es` counterpart exists. |
| `transcriber.worker.ts` | Not directly reusable: it runs in a web view, not in Swift. |
| `chrf.ts` and the `eval/` format | **Reuse** to score Apple against OPUS-MT in Phase 0. Its only case is a demo, so real sentences are needed. |
| `sanitizeTranslation`, `restoreInvertedMarks` | Small enough to port to Swift, and needed only if OPUS-MT is used. |
| `glossary.ts` | Not needed; DexDictate already has vocabulary correction. |

OPUS-MT would replace Apple Translation if the direct API fails in the background, Apple is too
slow, its quality is clearly worse, or no Apple component is acceptable. The OPUS-MT weights appear to be
CC BY 4.0, so shipping them would need attribution; confirm
the license first.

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

### Speaking English, sending Spanish

1. **Settings → Translation** (new page): enable the feature, download Spanish, record the
   Translate Selection shortcut, and run a "Translate a test phrase" check.
2. Hold the translation trigger and speak. The HUD reads `Listening → Spanish`.
3. Release. The HUD reads `Transcribing…`, then `Translating…`.
4. The Spanish is inserted, with the same focus, secure-field, per-app, clipboard-restore and
   undo behavior as normal dictation.

### Highlighting Spanish, reading English

1. Highlight the reply in any app.
2. Press the **Translate Selection** shortcut (suggested: ⌃⌥T).
3. A small panel near the pointer shows the English, with a **Copy** button. Esc or a click
   elsewhere closes it.

**Translate on highlight** is an optional switch that removes step 2: the panel appears when
the highlight is finished. It is off by default because it checks selections as you work. It
acts only on text detected as Spanish.

The panel never takes keyboard focus, so the reply box stays ready for the next dictation. The
highlighted text is never changed, and neither text is saved to history.

Rules:

- Both features are off until the user turns them on. The speaking shortcut is then always ⇧ +
  the current dictation trigger, and follows it if the trigger changes. There is nothing extra
  to record. If the dictation trigger already includes ⇧, Settings asks for a different one.
- Speaking uses the same `Hold to Talk` / `Click to Toggle` setting as dictation.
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

Highlighted text ─► read selection ─► translate ─► English panel
```

Commands, vocabulary and the profanity filter run on the English first. "Scratch that" and
spoken punctuation therefore keep working, and corrected names reach the translator.

Translating a selection does not touch the dictation engine, so it works while the engine is
busy and cannot interrupt a recording.

## 4. Components

New, in `Sources/DexDictateKit/Translation/`:

```swift
public enum DictationOutputMode: Equatable, Sendable {
    case dictate
    case translate(TranslationPair)
}

/// Adding a language means adding pairs and testing them.
public struct TranslationPair: Hashable, Codable, Sendable {
    public let source: String
    public let target: String
    public static let englishToSpanish = Self(source: "en", target: "es")
    public static let spanishToEnglish = Self(source: "es", target: "en")
}

public enum TranslationReadiness: Equatable, Sendable {
    case ready, needsDownload, unsupportedPair, unsupportedOS
}

public protocol TextTranslating: Sendable {
    func readiness(for pair: TranslationPair) async -> TranslationReadiness
    func translate(_ text: String, using pair: TranslationPair) async throws -> String
}
```

- `AppleTextTranslator`: the `@available(macOS 26, *)` implementation.
- `UnavailableTextTranslator`: used on older systems; always reports `unsupportedOS`.
- `SelectedTextReader`: gets the highlighted text from the frontmost app.
- `SelectionTranslationController`: read, translate, show; a new request cancels the last.
- `TranslationSettings`: enabled flags and shortcuts. Separate from `AppSettings`, as
  `SmartCleanupSettings` is, but **Restore Defaults must reset it too**.

New, in `Sources/DexDictate/`: `TranslationPanel`, a non-activating panel like the floating HUD.

Changes to existing files:

| File | Change |
|---|---|
| `Permissions/InputMonitor.swift` | Match three shortcuts; pass the mode to the engine or start a selection translation |
| `TriggerShortcutConflictChecker.swift` | Reject shortcuts identical to one another |
| `TranscriptionEngine.swift` | Carry the mode per utterance; add the asynchronous translate step |
| `TranscriptionHistory.swift` | Optional `translation` (text + language) on `HistoryItem` |
| `HistoryDisplaySupport.swift`, `HistoryView.swift`, `HistoryWindow.swift` | Show, copy, search and export the translation, with the English beneath |
| `SmartCleanup/SmartCleanupCoordinator.swift` | Skip translated items |
| `TranscriptionFeedback.swift`, `Toast/` | Translation failure messages |
| `ShortcutRecorder.swift` | Also record the Translate Selection shortcut |
| `SettingsWindow/` | New Translation page and sidebar entry |
| `FloatingHUD.swift` and popover status views | Translation states |

## 5. Details that are easy to get wrong

**Shortcut overlap.** Modifiers match as a *subset* today: a plain Middle Mouse trigger also
fires on ⇧ Middle Mouse. With several shortcuts, `InputMonitor` must choose the match with the most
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

**Reading the selection.** Ask Accessibility for `kAXSelectedText` first. Many chat windows and
web pages do not expose it, so the *shortcut* path falls back to a simulated ⌘C: save the
clipboard, copy, wait up to 0.3 seconds for it to change, read, restore. If it never changes,
say "Nothing is highlighted". Expect this in Brave, whose Accessibility tree
stays off until requested (`activateApplicationAccessibility`), and test Zoom's chat early. Never do either in a password field. A clipboard-history app may
still record the copied text; the settings page should say so.

**Translate on highlight.** Use a listen-only monitor for mouse release, active only while the
switch is on; do not add left clicks to the event tap that can block input. Use Accessibility
only, **never simulated ⌘C**, which would disturb the clipboard on every highlight. Apps that
hide their selection therefore still need the shortcut. Detect Spanish on device with
`NLLanguageRecognizer`, and ignore single words, where detection is unreliable.

**Speed.** Do not create a session per message. Keep one per direction, and prepare the
English → Spanish session when the trigger is pressed, so it warms up while the user speaks.

**Long selections.** Cap at about 5,000 characters and say when text was cut.

## 6. Failure behavior

Untranslated English is never pasted from the translation trigger: it could land in a message
to someone expecting Spanish. The clipboard is also left alone.

| Situation | Result |
|---|---|
| Spanish not downloaded | "Spanish isn't downloaded", with a button to the Translation page |
| macOS older than 26 | Page explains the requirement; shortcut cannot be enabled |
| Error, empty result or timeout | English saved to history; "Translation failed. Nothing was pasted." |
| Focus moved or secure field | Same handling as dictation, using the Spanish text |
| Selection cannot be read or translated | The panel says why; the source app is untouched |

Check readiness when the app starts, when the page opens and after a download. If the cached
state is not ready, refuse at trigger press, before the user speaks.

## 7. Implementation phases

Each phase should build and pass tests on its own. Phase 4 depends only on Phase 1 and the
shortcut matching in Phase 3, so it can ship before the speaking half if replies matter more.

- [ ] **Phase 0: spike on the Mac.** The assistant adds a minimal version to DexDictate
  itself, on this branch and off by default; the owner tries it and reports back. Before it is
  installed, keep a copy of the current app so the owner can go back, and sign it with the same
  identity, or macOS may ask for its permissions again. Questions to answer:
  - the direct session translates while DexDictate is in the background;
  - translation still works with Wi-Fi off once the language files are installed;
  - highlighted *received* messages can be read in Zoom chat, a Brave meeting's chat and X,
    and whether each needs the ⌘C fallback;
  - about 20 real sentences each way, Apple against OPUS-MT,
    scored with chrF and read by a
    Spanish speaker;
  - the Spanish download prompt works from the Settings window;
  - time to translate a short sentence, first call and later calls, against the speed targets;
  - which strategy to use on macOS 26.4 or later: `lowLatency` unless `highFidelity` also meets
    the targets;
  - `otool -L` shows Translation weak-linked, so macOS 14 still launches;
  - the CI image's SDK includes the macOS 26 API.

  Stop and revisit section 1 if the first check fails.
- [ ] **Phase 1: translation service.** Protocol, Apple backend, settings, line splitting,
  timeout, fake translator and tests.
- [ ] **Phase 2: engine.** Per-utterance mode, the prepare/translate/commit split, failure
  handling, history field. Dictation-mode behavior must not change.
- [ ] **Phase 3: trigger.** Two-shortcut matching, release tracking, conflict checks.
- [ ] **Phase 4: highlight to translate.** Selection reader, panel, shortcut, then the
  "Translate on highlight" switch.
- [ ] **Phase 5: interface.** Settings page, HUD and popover states, history display.
- [ ] **Phase 6: release work.** README, help, bible ledger, feature matrix, manual checks.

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
- Selection: Accessibility is tried first; the clipboard is restored after ⌘C; an unchanged
  clipboard reports nothing highlighted; password fields are never read.
- Translate on highlight never sends ⌘C and ignores non-Spanish text.
- A new selection request replaces an unfinished one.
- History saved by older versions still loads.
- Restore Defaults clears translation settings.

Manual, done only by the owner: Zoom chat, a Brave meeting's chat, X in Brave, Notes and a password field;
Zoom in full screen and while sharing the screen (is the panel visible to others?); Undo; Spanish
not downloaded; Wi-Fi off after the download; and a Spanish speaker's review of about 20
representative sentences, including questions, names, numbers and informal phrasing.

## 9. Not in v1

Speaking Spanish to get English, replacing highlighted text with its translation, choosing formal or informal address or a regional variety, languages other than Spanish, and
macOS 15 support.

Adding a language later should need only new `TranslationPair` values, a language picker
and testing. Speaking another language is a larger project: `WhisperService` fixes the language
to English, and the bundled model only understands English.

## 10. Open decisions

1. **Failure:** is "paste nothing" right, or should it offer a one-click "Paste English"?

2. **Highlighting:** should "Translate on highlight" stay off by default?

None blocks Phases 0 or 1.

## References

- [TranslationSession](https://developer.apple.com/documentation/translation/translationsession)
- [init(installedSource:target:)](https://developer.apple.com/documentation/translation/translationsession/init(installedsource:target:))
- [LanguageAvailability](https://developer.apple.com/documentation/translation/languageavailability)
- [Dexterpreter](https://github.com/westkitty/spanish_translator)
- [Xenova/opus-mt-en-es](https://huggingface.co/Xenova/opus-mt-en-es)
- [Developer forum: "Offline models not available" despite `.installed`](https://developer.apple.com/forums/thread/813109).
  Only the title was seen, as the page would not load. Read it during Phase 0.
