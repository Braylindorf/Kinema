// AUHAL configuration and property observation adapted from SpectraEngine.
import AudioToolbox
import CoreAudio
import Foundation
import KinemaCore

enum OutputDevice {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    static func read<T>(_ object: AudioObjectID, _ key: AudioObjectPropertySelector, _ initial: T,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> T? {
        var address = AudioObjectPropertyAddress(mSelector: key, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var value = initial, size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0) }
        return status == noErr ? value : nil
    }

    static func latency(_ device: AudioObjectID) -> Double {
        let scope = kAudioObjectPropertyScopeOutput
        let latency = read(device, kAudioDevicePropertyLatency, UInt32(0), scope) ?? 0
        let safety = read(device, kAudioDevicePropertySafetyOffset, UInt32(0), scope) ?? 0
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        var stream: UInt32 = 0
        if AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 {
            var ids = Array(repeating: AudioStreamID(0), count: Int(size) / MemoryLayout<AudioStreamID>.stride)
            let status = ids.withUnsafeMutableBytes { AudioObjectGetPropertyData(device, &address, 0, nil, &size, $0.baseAddress!) }
            if status == noErr { stream = ids.map { read($0, kAudioStreamPropertyLatency, UInt32(0)) ?? 0 }.max() ?? 0 }
        }
        return Double(latency) + Double(safety) + Double(stream)
    }
}

let renderOutput: AURenderCallback = { reference, _, stamp, _, frames, data in
    guard let data else { return noErr }
    let voice = Unmanaged<DeviceVoice>.fromOpaque(reference).takeUnretainedValue()
    let host = stamp.pointee.mFlags.contains(.hostTimeValid) ? stamp.pointee.mHostTime : mach_absolute_time()
    voice.render(host, Int(frames), UnsafeMutableAudioBufferListPointer(data))
    return noErr
}

final class DeviceListener {
    private let object: AudioObjectID, queue: DispatchQueue, block: AudioObjectPropertyListenerBlock
    private var address: AudioObjectPropertyAddress
    init?(_ object: AudioObjectID, _ key: AudioObjectPropertySelector, _ queue: DispatchQueue, _ change: @escaping @Sendable () -> Void) {
        self.object = object; self.queue = queue
        address = AudioObjectPropertyAddress(mSelector: key, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        block = { _, _ in change() }
        guard AudioObjectAddPropertyListenerBlock(object, &address, queue, block) == noErr else { return nil }
    }
    deinit { AudioObjectRemovePropertyListenerBlock(object, &address, queue, block) }
}

final class HALOutput {
    let voice: DeviceVoice, unit: AudioUnit, device: AudioDeviceID
    private var initialized = false, started = false
    init(_ mixer: AudioMixer, _ clock: PresentationClock, _ level: MonitorLevel, _ time: MediaTime, _ speed: Double) throws {
        guard let id = AudioDevices.selected(), id != 0,
              let rate = OutputDevice.read(id, kAudioDevicePropertyNominalSampleRate, Double(0)),
              rate.isFinite, (1...768_000).contains(rate) else { throw KinemaError("The default sound output is unavailable.") }
        device = id
        voice = DeviceVoice(mixer, clock, level, rate: rate, speed: speed, start: time, latency: OutputDevice.latency(id) / rate)
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        var instance: AudioUnit?
        guard let component = AudioComponentFindNext(nil, &desc), AudioComponentInstanceNew(component, &instance) == noErr,
              let instance else { throw KinemaError("The sound output could not be opened.") }
        unit = instance
        try property(kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, id)
        var format = AudioStreamBasicDescription(), bytes = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &format, &bytes) == noErr,
              format.mChannelsPerFrame > 0 else { throw KinemaError("The output channel format is unavailable.") }
        let channels = min(format.mChannelsPerFrame, UInt32(max(2, mixer.channelCount)))
        let client = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: channels, mBitsPerChannel: 32, mReserved: 0)
        try property(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, client)
        try property(kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input,
                     AURenderCallbackStruct(inputProc: renderOutput, inputProcRefCon: Unmanaged.passUnretained(voice).toOpaque()))
        guard AudioUnitInitialize(unit) == noErr else { throw KinemaError("The sound output could not be initialized.") }
        initialized = true
    }
    func start() throws {
        guard AudioOutputUnitStart(unit) == noErr else { throw KinemaError("Playback could not start on the sound output.") }
        started = true
    }
    private func property<T>(_ key: AudioUnitPropertyID, _ scope: AudioUnitScope, _ value: T) throws {
        let status = withUnsafePointer(to: value) { AudioUnitSetProperty(unit, key, scope, 0, $0, UInt32(MemoryLayout<T>.size)) }
        guard status == noErr else { throw KinemaError("The sound output could not be configured (Core Audio \(status)).") }
    }
    deinit {
        if started { AudioOutputUnitStop(unit) }
        if initialized { AudioUnitUninitialize(unit) }
        AudioComponentInstanceDispose(unit)
    }
}

/// Serializes lifecycle and device changes. DeviceVoice is retained until AUHAL has stopped.
final class OutputTransport: @unchecked Sendable {
    let clock = PresentationClock(), level = MonitorLevel()
    private let mixer: AudioMixer, usesDevice: Bool
    private let queue = DispatchQueue(label: "Kinema.audio.output.control", qos: .userInitiated)
    private var hal: HALOutput?, listeners: [DeviceListener] = []
    private var rate = 1.0, generation: UInt64 = 0
    private var preferenceObserver: NSObjectProtocol?
    init(_ mixer: AudioMixer, _ device: Bool) {
        self.mixer = mixer
        usesDevice = device
        if device {
            preferenceObserver = NotificationCenter.default.addObserver(forName: AudioDevices.preferenceChanged, object: nil, queue: nil) { [weak self] _ in
                self?.queue.async { [weak self] in self?.routeChanged() }
            }
        }
    }
    deinit { if let preferenceObserver { NotificationCenter.default.removeObserver(preferenceObserver) } }

    private func routeChanged() {
        guard !listeners.isEmpty else { return }
        if let hal, AudioDevices.selected() == hal.device,
           OutputDevice.read(hal.device, kAudioDevicePropertyNominalSampleRate, Double(0)) == hal.voice.deviceRate { return }
        let token = generation
        hal?.voice.fadingForSwitch.store(true, ordering: .releasing)
        let drain = hal.map { output in
            let frames = OutputDevice.read(output.device, kAudioDevicePropertyBufferFrameSize, UInt32(512)) ?? 512
            return 0.004 + 2 * Double(frames) / output.voice.deviceRate
        } ?? 0
        queue.asyncAfter(deadline: .now() + drain) { [weak self] in
            guard let self, generation == token else { return }
            try? begin(clock.time(), rate, recovering: true)
        }
    }
    func start(_ time: MediaTime, _ rate: Double) throws {
        guard rate.isFinite else { throw KinemaError("The playback rate is invalid.") }
        try queue.sync { try begin(time, rate) }
    }
    private func begin(_ time: MediaTime, _ rate: Double, recovering: Bool = false) throws {
        generation &+= 1
        let token = generation
        listeners.removeAll()
        hal = nil
        clock.set(time, rate, running: true, device: usesDevice)
        self.rate = rate
        guard usesDevice else { return }
        let changed: @Sendable () -> Void = { [weak self] in
            guard let self, generation == token else { return }
            routeChanged()
        }
        if let watch = DeviceListener(OutputDevice.system, kAudioHardwarePropertyDefaultOutputDevice, queue, changed) {
            listeners.append(watch)
        }
        if let watch = DeviceListener(OutputDevice.system, kAudioHardwarePropertyDevices, queue, changed) { listeners.append(watch) }
        do {
            let output = try HALOutput(mixer, clock, level, time, rate)
            try output.start()
            hal = output
            if let watch = DeviceListener(output.device, kAudioDevicePropertyNominalSampleRate, queue, changed) {
                listeners.append(watch)
            }
        } catch {
            // During unplug/replug the default can temporarily be unknown. Freeze at the
            // last heard frame and let the next default-device notification resume it.
            clock.set(time, 0, running: false, device: false)
            if !recovering { listeners.removeAll() }
            throw error
        }
    }
    func stop() {
        queue.sync {
            let time = clock.time()
            generation &+= 1
            let token = generation
            listeners.removeAll()
            hal?.voice.fadingOut.store(true, ordering: .releasing)
            clock.set(time, 0, running: false, device: false)
            if let hal {
                let buffer = OutputDevice.read(hal.device, kAudioDevicePropertyBufferFrameSize, UInt32(512)) ?? 512
                let drain = 0.004 + 2 * Double(buffer) / hal.voice.deviceRate
                queue.asyncAfter(deadline: .now() + drain) { [weak self] in
                    guard let self, generation == token else { return }
                    self.hal = nil
                }
            }
        }
    }
}
