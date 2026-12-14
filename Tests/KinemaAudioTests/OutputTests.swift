import AudioToolbox
import CoreAudio
import Foundation
import Testing
import KinemaCore
@testable import KinemaAudio

@Suite struct OutputSimulation {
    // Drive the same callback state as AUHAL, with planar memory and synthetic timestamps.
    @Test func sampleRateShuttleMonitorAndFade() {
        let signal = memory((0..<80_000).map { Float(sin(Double($0) * 0.031)) })
        let p = timelineProgram(signal)
        for speed in [-4.0, -2, -1, -0.5, 0.75, 1, 2, 4] {
            for deviceRate in [44_100.0, 48_000] {
                let mixer = AudioMixer(), level = MonitorLevel(), clock = PresentationClock()
                mixer.setProgram(p)
                let start = 32_000
                let voice = DeviceVoice(mixer, clock, level, rate: deviceRate, speed: speed, start: sampleTime(start), latency: 0)
                let output = Planes(2, capacity: 1024)
                let list = AudioBufferList.allocate(maximumBuffers: 2)
                defer { list.unsafeMutablePointer.deallocate() }
                for c in 0..<2 { list[c] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 4096, mData: output[c]) }
                level.value.store(0.5, ordering: .relaxed)
                voice.render(0, 709, list)
                voice.render(0, 1024, list)
                var error: Float = 0
                for i in 0..<1024 {
                    let frame = Double(start) + Double(709 + i) * speed * testRate / deviceRate
                    let expected = abs(speed) > 2 ? 0 : 0.5 * Float(sin(frame * 0.031))
                    error = max(error, abs(expected - output[0][i]))
                }
                #expect(error < 0.001, "Rate \(deviceRate) shuttle \(speed)")
                voice.fadingOut.store(true, ordering: .releasing)
                voice.render(0, 1024, list)
                #expect(output[0][1023] == 0)
            }
        }
        #expect(mixed(p, 1000)[0][999] == Float(sin(999.0 * 0.031)))
    }

    @Test func audibleClockAnchorsIncludeLatencyAndNeverRegress() {
        let mixer = AudioMixer(), clock = PresentationClock(), level = MonitorLevel()
        let start = sampleTime(5000)
        let voice = DeviceVoice(mixer, clock, level, rate: testRate, speed: -2, start: start, latency: 0.02)
        let data = Planes(2), list = AudioBufferList.allocate(maximumBuffers: 2)
        defer { list.unsafeMutablePointer.deallocate() }
        for c in 0..<2 { list[c] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 1024, mData: data[c]) }
        clock.set(start, -2, running: true, device: true)
        let now = mach_absolute_time()
        voice.render(now, 128, list)
        #expect(clock.originNS.load(ordering: .acquiring) == AudioConvertHostTimeToNanos(now) + 20_000_000)
        let earlier = now - AudioConvertNanosToHostTime(40_000_000)
        voice.render(earlier, 128, list)
        let heard = clock.time()
        #expect(heard < start)
        voice.render(now, 128, list)
        #expect(clock.time() <= heard)
    }

    @Test func concurrentPublicationAndIndependentRenderers() async {
        let p = timelineProgram(memory(Array(repeating: 0.25, count: 100_000)))
        let m = AudioMixer()
        m.setProgram(p)
        let task = Task.detached {
            let plane = Planes(2)
            for i in 0..<700 {
                m.render(from: Int64(i * 128), frameCount: 128, into: plane.buffers)
                if plane[0][0] != 0.25 || plane[1][127] != 0.25 { return false }
            }
            return true
        }
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<2 { group.addTask { for _ in 0..<100 { m.setProgram(p); _ = m.takeTrackPeakLevels() } } }
        }
        #expect(await task.value)
    }
}

extension OutputSimulation {
    @Test func callbackClockAcrossRateSwitchAndOverload() {
        let mixer = AudioMixer(), clock = PresentationClock(), level = MonitorLevel()
        mixer.setProgram(timelineProgram(memory(Array(repeating: 0.5, count: 50000))))
        let planes = Planes(2, capacity: 512)
        let list = AudioBufferList.allocate(maximumBuffers: 2)
        defer { list.unsafeMutablePointer.deallocate() }
        for c in 0..<2 { list[c] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 2048, mData: planes[c]) }
        var flags = AudioUnitRenderActionFlags()
        var host = AudioConvertHostTimeToNanos(mach_absolute_time())
        var time = MediaTime.zero, lastSample: Float = 0
        for rate in [48000.0, 44100, 96000] {
            let base = time
            clock.set(base, 1, running: true, device: true)
            let voice = DeviceVoice(mixer, clock, level, rate: rate, speed: 1, start: base, latency: 0)
            var emitted = 0
            for (i, n) in [128, 512, 240, 512, 512].enumerated() {
                if i == 2 { // Callback delivered two buffer periods late.
                    host += UInt64(2 * 512e9 / rate)
                    #expect(abs((clock.time(atNanoseconds: host) - time).seconds) <= 1 / testRate)
                }
                if i == 4 { voice.fadingForSwitch.store(true, ordering: .releasing) }
                var stamp = AudioTimeStamp()
                stamp.mHostTime = AudioConvertNanosToHostTime(host)
                stamp.mSampleTime = Double(emitted)
                stamp.mFlags = [.hostTimeValid, .sampleTimeValid]
                let status = renderOutput(Unmanaged.passUnretained(voice).toOpaque(), &flags, &stamp, 0, UInt32(n), list.unsafeMutablePointer)
                #expect(status == noErr)
                for j in 0..<n {
                    #expect(abs(planes[0][j] - lastSample) < 0.01)
                    lastSample = planes[0][j]
                }
                emitted += n
                host += UInt64(Double(n) * 1e9 / rate)
                let next = clock.time(atNanoseconds: host)
                #expect(next >= time)
                #expect(abs((next - base).seconds - Double(emitted) / rate) < 1 / testRate)
                time = next
            }
            #expect(lastSample == 0)
        }
    }
}

extension OutputSimulation {
    /// Queries an already-running HAL clock without starting any device or creating an I/O proc.
    /// Replays the captured timestamps into the same C callback used by the output unit.
    @Test func replayAvailableHALClock() async throws {
        guard let device = OutputDevice.selectedForRecording,
              let rate = OutputDevice.read(device, kAudioDevicePropertyNominalSampleRate, Double(0)), rate > 0 else {
            print("HAL timestamp replay unavailable: no default output clock.")
            return
        }
        func record() -> AudioTimeStamp? {
            var value = AudioTimeStamp()
            guard AudioDeviceGetCurrentTime(device, &value) == noErr,
                  value.mFlags.contains([.sampleTimeValid, .hostTimeValid]) else { return nil }
            return value
        }
        guard let first = record() else {
            print("HAL timestamp replay unavailable: the device clock is stopped.")
            return
        }
        var trace = [first]
        let deadline = ContinuousClock.now + .milliseconds(150)
        while trace.count < 4, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
            if let value = record(), let previous = trace.last, value.mSampleTime > previous.mSampleTime,
               value.mHostTime > previous.mHostTime { trace.append(value) }
        }
        guard trace.count == 4 else { print("HAL timestamp replay unavailable: clock did not advance."); return }
        let clock = PresentationClock(), mixer = AudioMixer()
        let voice = DeviceVoice(mixer, clock, MonitorLevel(), rate: rate, speed: 1, start: .zero, latency: 0)
        clock.set(.zero, 1, running: true, device: true)
        let deltas = zip(trace, trace.dropFirst()).map { Int(($1.mSampleTime - $0.mSampleTime).rounded()) }
        guard let capacity = deltas.max(), capacity <= 32768, deltas.allSatisfy({ $0 > 0 }) else { return }
        let planes = Planes(2, capacity: capacity), list = AudioBufferList.allocate(maximumBuffers: 2)
        defer { list.unsafeMutablePointer.deallocate() }
        for c in 0..<2 { list[c] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(capacity * 4), mData: planes[c]) }
        var flags = AudioUnitRenderActionFlags(), emitted = 0
        for (i, n) in deltas.enumerated() {
            var stamp = trace[i]
            #expect(renderOutput(Unmanaged.passUnretained(voice).toOpaque(), &flags, &stamp, 0, UInt32(n), list.unsafeMutablePointer) == noErr)
            let time = clock.time(atNanoseconds: AudioConvertHostTimeToNanos(stamp.mHostTime))
            #expect(abs(time.seconds - Double(emitted) / rate) < 1 / rate)
            emitted += n
        }
        print("Replayed", trace.count, "HAL timestamps at", rate, "Hz.")
    }
}

private extension OutputDevice {
    static var selectedForRecording: AudioDeviceID? {
        read(system, kAudioHardwarePropertyDefaultOutputDevice, AudioDeviceID(0))
    }
}
