import CoreAudio
import Foundation

/// Asks macOS which apps are using audio right now. Needs no permission and captures nothing.
public enum AudioProcessActivity {
    /// Whether an app whose bundle ID starts with `prefix` is recording or playing sound.
    /// `nil` if macOS can't say.
    public static func isActive(bundlePrefix prefix: String) -> Bool? {
        guard let processes = processObjects() else { return nil }
        return processes.contains { process in
            guard bundleID(of: process)?.hasPrefix(prefix) == true else { return false }
            return isRunning(process, kAudioProcessPropertyIsRunningInput)
                || isRunning(process, kAudioProcessPropertyIsRunningOutput)
        }
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func processObjects() -> [AudioObjectID]? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var property = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &property, 0, nil, &size) == noErr else { return nil }
        var processes = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &property, 0, nil, &size, &processes) == noErr else { return nil }
        return Array(processes.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    private static func bundleID(of process: AudioObjectID) -> String? {
        var property = address(kAudioProcessPropertyBundleID)
        var size = UInt32(MemoryLayout<CFString?>.size)
        var value: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(process, &property, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    private static func isRunning(_ process: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Bool {
        var property = address(selector)
        var size = UInt32(MemoryLayout<UInt32>.size)
        var value: UInt32 = 0
        return AudioObjectGetPropertyData(process, &property, 0, nil, &size, &value) == noErr && value != 0
    }
}
