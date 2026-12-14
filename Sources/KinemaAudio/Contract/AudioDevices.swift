// OWNER: lead (contract). The public API is fixed; the bodies are stand-ins the Audio owner replaces.
import Foundation
import CoreAudio

/// A sound output the Mac has.
public struct AudioOutputDevice: Hashable, Sendable, Identifiable {
    /// The device's persistent UID (survives restarts and reconnection), for saving the choice in settings.
    public var id: String
    public var name: String
    /// True for the device the system currently uses by default.
    public var isSystemDefault: Bool

    public init(id: String, name: String, isSystemDefault: Bool) {
        self.id = id
        self.name = name
        self.isSystemDefault = isSystemDefault
    }
}

/// Which output Kinema plays through.
public enum AudioDevices {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var preferred: String?

    static let preferenceChanged = Notification.Name("KinemaAudio.OutputPreferenceChanged")

    static func deviceList() -> [(AudioDeviceID, AudioOutputDevice)] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var bytes: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(OutputDevice.system, &address, 0, nil, &bytes) == noErr,
              bytes >= MemoryLayout<AudioDeviceID>.size else { return [] }
        var ids = Array(repeating: AudioDeviceID(0), count: Int(bytes) / MemoryLayout<AudioDeviceID>.stride)
        let status = ids.withUnsafeMutableBytes { AudioObjectGetPropertyData(OutputDevice.system, &address, 0, nil, &bytes, $0.baseAddress!) }
        guard status == noErr else { return [] }
        let systemDefault = OutputDevice.read(OutputDevice.system, kAudioHardwarePropertyDefaultOutputDevice, AudioDeviceID(0))
        return ids.compactMap { id in
            var streams = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
            var size: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &size) == noErr, size > 0,
                  let uid = string(id, kAudioDevicePropertyDeviceUID) else { return nil }
            return (id, AudioOutputDevice(id: uid, name: string(id, kAudioObjectPropertyName) ?? uid, isSystemDefault: id == systemDefault))
        }
    }

    private static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var bytes = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &bytes, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    static func selected() -> AudioDeviceID? {
        if let preferred = preferredOutputUID, let match = deviceList().first(where: { $0.1.id == preferred }) { return match.0 }
        return OutputDevice.read(OutputDevice.system, kAudioHardwarePropertyDefaultOutputDevice, AudioDeviceID(0))
    }

    /// Every output device connected now, in the system's order.
    public static func outputs() -> [AudioOutputDevice] { deviceList().map { $0.1 } }

    /// The UID of the output every `AudioOutput` plays through. Nil (the default) follows the
    /// system's default output. Setting it takes effect at once, also for outputs that are playing,
    /// without a click; a device that isn't connected falls back to the system default until it returns.
    public static var preferredOutputUID: String? {
        get { lock.withLock { preferred } }
        set {
            lock.withLock { preferred = newValue }
            NotificationCenter.default.post(name: preferenceChanged, object: nil)
        }
    }
}
