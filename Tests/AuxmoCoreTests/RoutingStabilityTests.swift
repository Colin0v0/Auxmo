import CoreAudio
import Foundation
import Testing
@testable import AuxmoCore

@MainActor
struct RoutingStabilityTests {
    @Test func singleOutputSwitchAcceptsAirPlayAndVirtualDevicesWhileSimultaneousRejectsThem() throws {
        let speaker = AudioOutput(id: 1, uid: "speaker", name: "扬声器", transport: kAudioDeviceTransportTypeBuiltIn)
        let airplay = AudioOutput(id: 2, uid: "airplay", name: "HomePod", transport: kAudioDeviceTransportTypeAirPlay)
        let virtual = AudioOutput(id: 3, uid: "blackhole", name: "BlackHole 2ch", transport: kAudioDeviceTransportTypeVirtual)
        var selected: AudioDeviceID = 1
        var systemSelected: AudioDeviceID = 1

        let hw = MultiOutputHardware(
            snapshot: {
                SystemAudioSnapshot(outputs: [speaker, airplay, virtual], selectedID: selected, controls: [:])
            },
            selectedSystemOutputID: { systemSelected },
            activePlaybackDeviceIDs: { [] },
            sampleRate: { _ in 48_000 },
            isAlive: { _ in true },
            configuration: { _ in throw AudioFailure("无聚合") },
            create: { _ in throw AudioFailure("不应创建聚合") },
            select: { id in selected = id; systemSelected = id },
            destroy: { _ in },
            setMute: { _, _ in }
        )

        let controller = OutputRoutingController(hardware: hw)
        controller.observe(try hw.snapshot(), at: Date(timeIntervalSince1970: 100))
        controller.request(.single("airplay"), at: Date(timeIntervalSince1970: 101))
        #expect(controller.state.phase == .confirmed)
        #expect(controller.state.confirmed?.output.uid == "airplay")

        controller.request(.single("blackhole"), at: Date(timeIntervalSince1970: 102))
        #expect(controller.state.phase == .confirmed)
        #expect(controller.state.confirmed?.output.uid == "blackhole")

        controller.request(.simultaneous(["speaker", "airplay"]), at: Date(timeIntervalSince1970: 103))
        #expect(controller.state.phase == .failed)
    }

    @Test func refreshHandlesUpdatesAggregateIDWhenAMemberIsOfflineSoReleaseSucceeds() throws {
        let speaker = AudioOutput(id: 1, uid: "speaker", name: "扬声器", transport: kAudioDeviceTransportTypeBuiltIn)
        let airpods = AudioOutput(id: 2, uid: "airpods", name: "AirPods", transport: kAudioDeviceTransportTypeBluetooth)
        var aggregateID: AudioDeviceID = 100
        var aggregateUID: String?
        var createdComposition: [String: Any] = [:]
        var airpodsOnline = true
        var selected: AudioDeviceID = 1
        var destroyedIDs: [AudioDeviceID] = []

        let hw = MultiOutputHardware(
            snapshot: {
                var outputs = [speaker]
                if airpodsOnline { outputs.append(airpods) }
                if let aggregateUID {
                    outputs.append(AudioOutput(id: aggregateID, uid: aggregateUID, name: "Auxmo 多设备输出",
                                               transport: kAudioDeviceTransportTypeAggregate))
                }
                return SystemAudioSnapshot(outputs: outputs, selectedID: selected, controls: [:])
            },
            selectedSystemOutputID: { selected },
            activePlaybackDeviceIDs: { [] },
            sampleRate: { _ in 48_000 },
            isAlive: { id in id != 2 || airpodsOnline },
            configuration: { _ in
                try MultiOutputConfiguration(
                    composition: createdComposition,
                    activeOutputUIDs: airpodsOnline ? ["speaker", "airpods"] : ["speaker"]
                )
            },
            create: { comp in
                createdComposition = comp
                aggregateUID = comp[kAudioAggregateDeviceUIDKey] as? String
                return aggregateID
            },
            select: { selected = $0 },
            destroy: { id in
                destroyedIDs.append(id)
                if id == aggregateID { aggregateUID = nil }
            },
            setMute: { _, _ in }
        )

        let device = MultiOutputDevice(hardware: hw)
        try device.prepare(outputUIDs: ["speaker", "airpods"])
        #expect(device.route?.deviceID == 100)

        // 成员 AirPods 离线同时 HAL 给聚合重新分配新句柄 200。
        airpodsOnline = false
        aggregateID = 200
        _ = device.refreshHandles(snapshot: try hw.snapshot())
        #expect(device.route?.deviceID == 200)
        #expect(try device.release())
        #expect(destroyedIDs == [200])
        #expect(device.route == nil)
    }

    @Test func routingTransactionSuspendedAcrossSleepDoesNotImmediatelyTimeoutOnWake() throws {
        let speaker = AudioOutput(id: 1, uid: "speaker", name: "扬声器", transport: kAudioDeviceTransportTypeBuiltIn)
        let headphone = AudioOutput(id: 2, uid: "headphone", name: "耳机", transport: kAudioDeviceTransportTypeBluetooth)
        var selected: AudioDeviceID = 1
        var systemSelected: AudioDeviceID = 1
        var deferSelect = true

        let hw = MultiOutputHardware(
            snapshot: { SystemAudioSnapshot(outputs: [speaker, headphone], selectedID: selected, controls: [:]) },
            selectedSystemOutputID: { systemSelected },
            activePlaybackDeviceIDs: { [] },
            sampleRate: { _ in 48_000 },
            isAlive: { _ in true },
            configuration: { _ in throw AudioFailure("无聚合") },
            create: { _ in throw AudioFailure("不应创建") },
            select: { id in if !deferSelect { selected = id; systemSelected = id } },
            destroy: { _ in },
            setMute: { _, _ in }
        )

        let t0 = Date(timeIntervalSince1970: 1_000)
        let controller = OutputRoutingController(hardware: hw, confirmationTimeout: 3)
        controller.observe(try hw.snapshot(), at: t0)
        controller.request(.single("headphone"), at: t0)
        #expect(controller.state.phase == .awaitingHAL)

        // 切换途中进入睡眠，一小时后唤醒：不应拿睡眠前的绝对截止时间立即判超时失败。
        controller.suspendForSystemSleep()
        let wake = t0.addingTimeInterval(3_600)
        controller.resumeFromSystemSleep(at: wake)
        controller.observe(try hw.snapshot(), at: wake)
        #expect(controller.state.phase == .awaitingHAL)

        // 硬件稍后完成确认，事务正常收敛为 confirmed。
        deferSelect = false
        selected = 2
        systemSelected = 2
        controller.observe(try hw.snapshot(), at: wake.addingTimeInterval(0.5))
        #expect(controller.state.phase == .confirmed)
        #expect(controller.state.confirmed?.output.uid == "headphone")
    }

    @Test func returningDisplayMonitorAfterScreenSleepIsNotMutedOrPreempted() throws {
        let speaker = AudioOutput(id: 1, uid: "speaker", name: "扬声器", transport: kAudioDeviceTransportTypeBuiltIn)
        let hdmi = AudioOutput(id: 2, uid: "hdmi", name: "Studio Display", transport: kAudioDeviceTransportTypeHDMI)
        var selected: AudioDeviceID = 1
        var systemSelected: AudioDeviceID = 1
        var mutedIDs: Set<AudioDeviceID> = []
        var selectCalls: [AudioDeviceID] = []

        let hw = MultiOutputHardware(
            snapshot: { SystemAudioSnapshot(outputs: [speaker, hdmi], selectedID: selected, controls: [:]) },
            selectedSystemOutputID: { systemSelected },
            activePlaybackDeviceIDs: { [1] },
            sampleRate: { _ in 48_000 },
            isAlive: { _ in true },
            configuration: { _ in throw AudioFailure("无聚合") },
            create: { _ in throw AudioFailure("不应创建") },
            select: { id in selectCalls.append(id); selected = id; systemSelected = id },
            destroy: { _ in },
            setMute: { muted, id in if muted { mutedIDs.insert(id) } }
        )

        let controller = OutputRoutingController(hardware: hw)
        controller.beforeAdoptingUnexpectedOutput = { output in try hw.setMute(true, output.id) }
        controller.observe(try hw.snapshot(), at: Date(timeIntervalSince1970: 100))
        controller.noteExpectedScreenWakeOutput("hdmi")

        // 亮屏后 HDMI 显示器重新成为默认输出：直接接回，不抢回扬声器、不静音显示器。
        selected = 2
        systemSelected = 2
        controller.observe(try hw.snapshot(), at: Date(timeIntervalSince1970: 101))
        #expect(controller.state.confirmed?.output.uid == "hdmi")
        #expect(selectCalls.isEmpty)
        #expect(!mutedIDs.contains(2))
    }
}
