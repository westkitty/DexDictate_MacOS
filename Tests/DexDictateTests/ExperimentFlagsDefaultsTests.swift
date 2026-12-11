import XCTest
@testable import DexDictateKit

final class ExperimentFlagsDefaultsTests: XCTestCase {
    func testTrimDefaultsKeepLeadingTrimOffAndTrailingTrimOn() {
        XCTAssertFalse(ExperimentFlags.enableSilenceTrim)
        XCTAssertTrue(ExperimentFlags.enableTrailingTrim)
    }

    /// The persisted "Trim Leading/Trailing Silence" toggle must not re-enable the leading
    /// trim heuristic that clipped speech onsets, even when the user has it switched on.
    @MainActor
    func testApplyRuntimeSettingsNeverEnablesLeadingTrim() {
        let settings = AppSettings.shared
        let savedSilenceTrim = settings.enableSilenceTrim
        let savedTrailing = settings.enableTrailingTrimExperiment
        let savedPreset = settings.utteranceEndPreset
        defer {
            settings.enableSilenceTrim = savedSilenceTrim
            settings.enableTrailingTrimExperiment = savedTrailing
            settings.utteranceEndPreset = savedPreset
            ExperimentFlags.applyRuntimeSettings(settings)
        }

        settings.enableSilenceTrim = true
        settings.enableTrailingTrimExperiment = false
        ExperimentFlags.applyRuntimeSettings(settings)

        XCTAssertFalse(ExperimentFlags.enableSilenceTrim)
        XCTAssertFalse(ExperimentFlags.enableTrailingTrim, "persisted trailing-trim setting must be applied")
        XCTAssertEqual(ExperimentFlags.stopTailDelayMs, settings.utteranceEndPreset.stopTailDelayMs)
    }
}
