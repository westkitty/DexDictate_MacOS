import SwiftUI
import DexDictateKit

/// Settings → Audio & Microphone. Migrated verbatim (same bindings, same storage keys)
/// from the popover's "Input" / "Accuracy & Speed" cards: input device selection and
/// silence trimming. No input level meter exists in the popover's card to migrate.
struct AudioSettingsPage: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject var scanner: AudioDeviceScanner

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: SurfaceTokens.settingsSectionSpacing) {
                Text(SettingsPage.audioMicrophone.title)
                    .font(.title2.bold())

                HStack {
                    Text("Input Device")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("", selection: $settings.inputDeviceUID) {
                        Text("System Default").tag("")
                        ForEach(scanner.availableDevices) { device in
                            Text(device.name).tag(device.uid)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 220)
                }

                Divider()

                SettingToggleWithInfo(
                    title: "Trim Leading/Trailing Silence",
                    info: "Currently has no effect. Leading-silence trimming is disabled because its noise-floor estimate clipped the first words of hold-to-talk recordings; it stays off until it is redesigned with a pre-trigger calibration window. Trailing silence is still trimmed according to the Utterance End setting.",
                    isOn: $settings.enableSilenceTrim
                )
            }
            .padding(SurfaceTokens.settingsPagePadding)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }
}
