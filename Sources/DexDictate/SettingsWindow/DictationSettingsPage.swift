import SwiftUI
import DexDictateKit

/// Settings → Dictation. Migrated verbatim (same bindings, same storage keys) from the
/// popover's pinned Trigger Mode control and the "Input" / "Accuracy & Speed" cards:
/// trigger style, the shortcut recorder, silence timeout, and the adaptive tail preset.
/// "Pause browser media during dictation" (Packet 08B) also lives here — it was an
/// orphaned Input-card control with no home until Andrew assigned it during Packet 08.
struct DictationSettingsPage: View {
    @ObservedObject private var settings = AppSettings.shared
    @AppStorage(InlineDictationPreference.storageKey) private var inlineLivePreview = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: SurfaceTokens.settingsSectionSpacing) {
                DexPageTitle(SettingsPage.dictation.title)

                triggerModeSection

                ShortcutRecorder(settings: settings)

                Divider()

                silenceTimeoutSection

                Divider()

                controlRow(label: "End Preset") {
                    Picker("", selection: $settings.utteranceEndPreset) {
                        ForEach(AppSettings.UtteranceEndPreset.allCases) { preset in
                            Text(preset.rawValue).tag(preset)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 180)
                }

                SettingToggleWithInfo(
                    title: "Adaptive Tail Delay",
                    info: "After you stop speaking, DexDictate waits a moment before cutting off the recording. Adaptive Tail Delay learns how long you typically pause between words and adjusts this wait automatically — so it doesn't clip the end of what you said or make you wait too long before transcription starts.",
                    isOn: $settings.adaptiveTailDelayEnabled
                )

                Divider()

                DexSectionTitle("During Dictation")
                SettingToggleWithInfo(
                    title: "Pause browser media during dictation",
                    info: "Pauses video and audio in Chrome, Brave, or Edge tabs when recording starts, then resumes them when you stop. macOS will ask for Automation permission the first time it runs. Skips automatically while you're in a Zoom room with audio. In the browser, View → Developer → Allow JavaScript from Apple Events must be on. Safari and Firefox are not supported.",
                    isOn: $settings.pauseBrowserMediaDuringDictation
                )

                Divider()

                SettingToggleWithInfo(
                    title: "Live Preview",
                    info: "Shows a floating caption while you speak — it appears on its own the moment you start dictating and disappears when you're done, with no other setting required. Sourced from whichever engine \"Live Transcription\" (Settings → Models & Accuracy) resolved. Display-only — batch Whisper remains the only source of the text that actually gets inserted, and this never changes it. Requires Live Transcription to also be on, and a streaming-capable engine (Nemotron downloaded, or Apple Speech permission granted) to actually have words to show — otherwise the caption explains why instead of staying silently blank. \"Show Floating HUD\" (Settings → General) is a separate, always-on status window and has no effect on whether this caption appears.",
                    isOn: $settings.livePreviewEnabled
                )
                SettingToggleWithInfo(
                    title: "Type live at the cursor (experimental)",
                    info: "Uses the selected field instead of the floating preview when Live Transcription and Auto-Paste are on. If the field cannot safely accept the draft, the final result stays in History. No clipboard changes in this mode.",
                    isOn: $inlineLivePreview
                )
                .disabled(!settings.livePreviewEnabled)
            }
            .padding(SurfaceTokens.settingsPagePadding)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    private var triggerModeSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Trigger Mode")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 0) {
                TriggerSegment(
                    title: "Hold",
                    isSelected: settings.triggerMode == .holdToTalk
                ) {
                    settings.triggerMode = .holdToTalk
                }
                Divider().frame(width: 1)
                TriggerSegment(
                    title: "Toggle",
                    isSelected: settings.triggerMode == .toggle
                ) {
                    settings.triggerMode = .toggle
                }
            }
            .frame(width: 220)
            .background(Color.gray.opacity(0.15))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .disabled(settings.safeModeEnabled)

            DexSecondaryText(settings.triggerMode == .holdToTalk
                 ? "Hold: records only while the trigger is pressed."
                 : "Toggle: first press starts, second press stops.")
        }
    }

    private var silenceTimeoutSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Silence Timeout")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(settings.silenceTimeout == 0 ? "Disabled" : "\(Int(settings.silenceTimeout))s")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: $settings.silenceTimeout, in: 0...15, step: 1)
                .tint(.cyan)
                .disabled(settings.triggerMode == .holdToTalk)
            DexSecondaryText(settings.triggerMode == .holdToTalk
                ? "Only applies in Toggle mode — Hold-to-Talk already stops when you release the key."
                : "For long dictation, raise this or turn it off.")
        }
    }

    private func controlRow<Content: View>(label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            content()
        }
    }
}
