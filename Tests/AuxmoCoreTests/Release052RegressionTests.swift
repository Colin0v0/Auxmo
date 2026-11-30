import AudioToolbox
import CoreAudio
import Foundation
import Testing
@testable import AuxmoCore

struct Release052RegressionTests {
    @Test(arguments: [false, true])
    func captureRestartExcludesOldSamplesForNewAndExistingReaders(existingReader: Bool) {
        let ring = AudioBroadcastRingBuffer(capacityFrames: 8_192, sampleRate: 48_000)
        let oldSamples = [Float](repeating: 0.5, count: 4_096)
        oldSamples.withUnsafeBufferPointer {
            ring.writeInterleaved($0.baseAddress!, frames: 2_048, channels: 2)
        }
        var reader = AudioSinkEdgeReader(sinkSampleRate: 48_000, initialGain: 1)
        if existingReader { _ = render(&reader, ring: ring) }

        ring.setActive(false)
        ring.markCaptureStarted(active: true)
        // 不再写入样本：全新 Sink 和保留的旧 Sink 都必须等待本代的新数据。
        #expect(render(&reader, ring: ring).allSatisfy { $0 == 0 })

        let freshSamples = [Float](repeating: -0.25, count: 1_024)
        freshSamples.withUnsafeBufferPointer {
            ring.writeInterleaved($0.baseAddress!, frames: 512, channels: 2)
        }
        #expect(render(&reader, ring: ring).contains { $0 < -0.01 })
    }

    @Test func captureEpochBoundaryAlsoClampsInterpolationHistory() {
        let ring = AudioBroadcastRingBuffer(capacityFrames: 8_192, sampleRate: 24_000)
        let oldSamples = [Float](repeating: 1, count: 1_024)
        oldSamples.withUnsafeBufferPointer {
            ring.writeInterleaved($0.baseAddress!, frames: 512, channels: 2)
        }
        ring.setActive(false)
        ring.markCaptureStarted(active: true)
        // 新代先提供恰够本次重采样的静音帧，强制读游标贴近代际边界。
        let silence = [Float](repeating: 0, count: 136)
        silence.withUnsafeBufferPointer {
            ring.writeInterleaved($0.baseAddress!, frames: 68, channels: 2)
        }
        var reader = AudioSinkEdgeReader(sinkSampleRate: 48_000, initialGain: 1)
        #expect(render(&reader, ring: ring).allSatisfy { $0 == 0 })
    }

    @Test @MainActor func migrationRetriesAfterStopOrDestroyFailureWithoutLosingSharedEdges() throws {
        for failsDuringDestroy in [false, true] {
            let format = AudioStreamBasicDescription(
                mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
                mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0
            )
            var injectFailure = true
            var createdDevices: [AudioDeviceID] = []
            let hw = AudioSinkHardware(
                outputFormat: { _ in format },
                createIO: { id, proc, _ in createdDevices.append(id); return proc },
                startIO: { _, _ in noErr },
                stopIO: { _, _ in
                    if injectFailure && !failsDuringDestroy { injectFailure = false; return -50 }
                    return noErr
                },
                destroyIO: { _, _ in
                    if injectFailure && failsDuringDestroy { injectFailure = false; return -50 }
                    return noErr
                },
                deviceExists: { _ in true }, validateOutput: { _ in }
            )
            let old = AudioOutput(id: 1, uid: "usb", name: "USB", transport: kAudioDeviceTransportTypeUSB)
            let next = AudioOutput(id: 2, uid: "usb", name: "USB", transport: kAudioDeviceTransportTypeUSB)
            let sink = AudioDeviceSink(output: old, hardware: hw)
            defer { try? sink.stop() }
            try sink.startIfNeeded()
            // 两个 App 共享 Sink，失败重试不能丢掉其中任意一条活跃边。
            try sink.attachSource(id: "music", ring: AudioBroadcastRingBuffer())
            try sink.attachSource(id: "browser", ring: AudioBroadcastRingBuffer())
            #expect(throws: (any Error).self) { try sink.startIfNeeded(updatedOutput: next) }
            #expect(sink.output.id == old.id)
            try sink.startIfNeeded(updatedOutput: next)
            try sink.checkHealth()
            #expect(sink.output.id == next.id)
            #expect(createdDevices == [old.id, next.id])
            #expect(sink.activeSourceIDs == ["browser", "music"])
        }
    }

    @Test @MainActor func explicitSelectionRevokesOldDisplayReturnExemption() throws {
        let h = DisplayRoutingFixture()
        h.controller.observe(try h.hardware.snapshot(), at: h.now)
        h.controller.noteExpectedScreenWakeOutput("hdmi")
        h.controller.request(.single("usb"), at: h.now)
        h.selected = 2
        h.controller.observe(try h.hardware.snapshot(), at: h.now)
        #expect(h.mutedIDs == [2])
    }

    @Test @MainActor func displayReturnExemptionExpiresAfterWakeConfirmationWindow() throws {
        let h = DisplayRoutingFixture()
        h.controller.observe(try h.hardware.snapshot(), at: h.now)
        h.controller.noteExpectedScreenWakeOutput("hdmi")
        h.controller.beginScreenWakeObservation(at: h.now)
        h.selected = 2
        h.controller.observe(try h.hardware.snapshot(), at: h.now.addingTimeInterval(4))
        #expect(h.mutedIDs == [2])
    }

    @Test @MainActor func displayReturnsWithinWakeWindowWithoutUnexpectedMute() throws {
        let h = DisplayRoutingFixture()
        h.controller.observe(try h.hardware.snapshot(), at: h.now)
        h.controller.noteExpectedScreenWakeOutput("hdmi")
        h.controller.beginScreenWakeObservation(at: h.now)
        h.selected = 2
        h.controller.observe(try h.hardware.snapshot(), at: h.now.addingTimeInterval(1))
        #expect(h.mutedIDs.isEmpty)
        #expect(h.controller.state.confirmed?.output.uid == "hdmi")
    }

    private func render(_ reader: inout AudioSinkEdgeReader, ring: AudioBroadcastRingBuffer) -> [Float] {
        var left = [Float](repeating: 0, count: 128)
        var right = left
        _ = reader.mixIntoBus(from: ring, leftBus: &left, rightBus: &right,
                              frames: 128, sinkSampleRate: 48_000, disconnecting: false)
        return left + right
    }
}

@MainActor
private final class DisplayRoutingFixture {
    var selected: AudioDeviceID = 1
    var mutedIDs: [AudioDeviceID] = []
    let now = Date(timeIntervalSince1970: 1_000)
    private let outputs = [
        AudioOutput(id: 1, uid: "speaker", name: "扬声器", transport: kAudioDeviceTransportTypeBuiltIn),
        AudioOutput(id: 2, uid: "hdmi", name: "显示器", transport: kAudioDeviceTransportTypeHDMI),
        AudioOutput(id: 3, uid: "usb", name: "USB", transport: kAudioDeviceTransportTypeUSB)
    ]
    lazy var hardware = MultiOutputHardware(
        snapshot: { SystemAudioSnapshot(outputs: self.outputs, selectedID: self.selected, controls: [:]) },
        selectedSystemOutputID: { self.selected }, activePlaybackDeviceIDs: { [] },
        sampleRate: { _ in 48_000 }, isAlive: { _ in true },
        configuration: { _ in throw AudioFailure("测试不创建聚合") },
        create: { _ in throw AudioFailure("测试不创建聚合") },
        select: { self.selected = $0 }, destroy: { _ in },
        setMute: { _, id in self.mutedIDs.append(id) }
    )
    lazy var controller: OutputRoutingController = {
        let c = OutputRoutingController(hardware: hardware, confirmationTimeout: 3)
        c.beforeAdoptingUnexpectedOutput = { [weak self] output in
            self?.mutedIDs.append(output.id)
        }
        return c
    }()
}
