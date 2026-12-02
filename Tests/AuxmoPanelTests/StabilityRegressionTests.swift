import CoreAudio
import Foundation
import Testing
@testable import Auxmo
@testable import AuxmoCore

@MainActor
struct StabilityRegressionTests {
    @Test func globalSafetyMuteReportsUncoveredPlayingAppThatHasPreexistingLatchedFailure() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let model = fixture.model

        // 模拟应用启动接管失败且没有建立静音 tap，失败已锁存。
        fixture.audio.startError = AudioFailure("注入：Tap 创建失败")
        model.setApplicationGain(0.5, for: fixture.id)
        #expect(model.mixStates[fixture.id]?.failure != nil)
        #expect(model.sessions[fixture.id] == nil)

        // 开启全局安全静音：不能悄悄清除原有真实故障，但必须显式暴露未覆盖的播放应用。
        model.setGlobalSafetyMute(true)
        #expect(model.globalSafetyMuteEnabled)
        #expect(model.mixStates[fixture.id]?.failure != nil)
        #expect(model.globalSafetyMuteUncoveredApplicationIDs == [fixture.id])
        #expect(model.operationError?.contains("全局安全静音未覆盖") == true)
    }

    @Test func systemSleepPreservesPreexistingRealFailureAndBlocksUnmanagedCustomRouteResumeDuringSleep() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let model = fixture.model

        let browserID = "bundle:test.browser"
        let browserGroup = AudioProcessGroup(id: browserID, bundleID: "test.browser", processIDs: [43], objectIDs: [43])
        let browserRow = ApplicationAudioRow(id: browserID, bundleID: "test.browser", name: "Chrome",
                                             applicationURL: nil, group: browserGroup, isRunningOutput: true)
        fixture.audio.additionalRows = [browserRow]
        model.refresh()

        #expect(model.startSimultaneousOutput(["speaker", "headphone"]))
        // Music 触发真实处理失败；Chrome 仅设置组内自定义路由（未手动调音量，managed == false）。
        fixture.audio.startError = AudioFailure("existing DSP failure")
        model.setApplicationGain(0.6, for: fixture.id)
        #expect(model.mixStates[fixture.id]?.failure == "existing DSP failure")
        fixture.audio.startError = nil

        model.setApplicationAudioRoute(.custom(deviceUIDs: ["headphone"]), for: browserID)
        let browserSession = try #require(model.sessions[browserID] as? MemoryAudioSession)
        #expect(browserSession.isActive && browserSession.playbackUIDs == ["headphone"])
        #expect(model.mixStates[browserID]?.managed == false)

        // 进入睡眠：Music 的真实错误不能被 `.systemSleep` 覆盖；Chrome 暂停后在睡眠期间调用 refresh() 绝不能提前恢复。
        model.handleSystemWillSleep()
        #expect(model.isSystemSleeping)
        #expect(model.mixStates[fixture.id]?.failure == "existing DSP failure")
        #expect(!browserSession.isActive && browserSession.isSuspendedForOutputChange)

        model.refresh()
        #expect(!browserSession.isActive)

        // 唤醒后：Music 原有真实故障依然保留（不被误清除）；Chrome 自动恢复独立路由。
        model.handleSystemDidWake()
        #expect(!model.isSystemSleeping)
        #expect(model.mixStates[fixture.id]?.failure == "existing DSP failure")
        #expect(browserSession.isActive && browserSession.playbackUIDs == ["headphone"])
    }

    @Test func delayedWakeConfirmationStillRecoversManagedAppsPausedForSleep() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let model = fixture.model

        model.setApplicationGain(0.4, for: fixture.id)
        let session = try #require(model.sessions[fixture.id] as? MemoryAudioSession)
        #expect(session.isActive)

        model.handleSystemWillSleep()
        #expect(model.mixStates[fixture.id]?.failureReason == .systemSleep)
        #expect(!session.isActive)

        // 唤醒首瞬间快照暂未收敛（confirmed == nil）。
        fixture.hardware.pendingSnapshot = true
        model.handleSystemDidWake()
        #expect(model.mixStates[fixture.id]?.failureReason == .systemSleep)

        // 稍后硬件快照收敛，应用必须自动从 `.systemSleep` 恢复而非永久卡死静音。
        fixture.hardware.pendingSnapshot = false
        model.refresh()
        #expect(model.mixStates[fixture.id]?.failure == nil)
        #expect(session.isActive)
    }

    @Test func simultaneousGroupMuteWritesToAllMembersEvenWhenFirstMemberReturnsPending() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let model = fixture.model

        #expect(model.startSimultaneousOutput(["speaker", "headphone", "usb"]))
        fixture.hardware.deferMute = true
        model.setSimultaneousOutputMuted(true)

        // 首台返回 AudioDeviceMutePending 后仍必须继续对另外两台下发静音写入，不能停在第一台。
        let writtenIDs = Set(fixture.hardware.muteWrites.filter { $0.0 == true }.map(\.1))
        #expect(writtenIDs == Set([1, 2, 3]))
        #expect(model.operationError == nil)
    }

    @Test func appModelRebindsActiveSessionWhenSameUIDChangesDeviceHandle() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let model = fixture.model

        model.setApplicationGain(0.5, for: fixture.id)
        let session = try #require(model.sessions[fixture.id] as? MemoryAudioSession)
        #expect(session.output.id == 1)

        // 同 UID `speaker` 被 HAL 换号成 101。
        fixture.hardware.outputs[0] = AudioOutput(id: 101, uid: "speaker", name: "测试扬声器",
                                                  transport: kAudioDeviceTransportTypeBuiltIn)
        fixture.hardware.selected = 101
        fixture.hardware.systemSelected = 101
        model.refresh()

        #expect(session.output.id == 101)
        #expect(session.isActive)
    }

    @Test func openMeteringPanelDoesNotBlockLegitimateExternalOutputSwitch() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let model = fixture.model

        model.setMeteringVisible(true, for: .popover)
        let meter = try #require(model.sessions[fixture.id] as? MemoryAudioSession)
        #expect(meter.mode == .metering && meter.isActive)

        // 用户外部切到耳机且进程迁移到耳机：只读电平会话不能被误判为本地发声而把输出抢回扬声器。
        fixture.hardware.selected = 2
        fixture.hardware.systemSelected = 2
        fixture.hardware.activePlayback = [2]
        model.refresh()

        #expect(model.outputRouting.confirmed?.output.uid == "headphone")
        #expect(!fixture.hardware.selections.contains(1))
    }

    @Test func appModelRecoversRealEngineSessionAfterTransientSinkTeardownWithoutLatchingFailure() throws {
        let hardware = RoutingTestHardware()
        let suite = "Auxmo.EngineRebind.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let format = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2,
            mBitsPerChannel: 32, mReserved: 0
        )
        var nextTap: AudioObjectID = 1
        var nextAgg: AudioDeviceID = 900
        var failSinkID: AudioDeviceID?
        var sourceCallbacks: [AudioDeviceID: (AudioDeviceIOProc, UnsafeMutableRawPointer)] = [:]
        var sinkCallbacks: [AudioDeviceID: (AudioDeviceIOProc, UnsafeMutableRawPointer)] = [:]
        var latestCaptureID: AudioDeviceID = 0
        let sourceHW = AudioSourceHardware(
            createTap: { _ in defer { nextTap += 1 }; return nextTap },
            updateTap: { _, _ in },
            tapFormat: { _ in format },
            createCaptureAggregate: { _ in
                let id = nextAgg
                nextAgg += 1
                latestCaptureID = id
                return id
            },
            captureFormat: { _ in format },
            createIO: { deviceID, proc, ctx in
                sourceCallbacks[deviceID] = (proc, ctx)
                return proc
            },
            startIO: { _, _ in noErr },
            stopIO: { _, _ in noErr },
            destroyIO: { deviceID, _ in sourceCallbacks.removeValue(forKey: deviceID); return noErr },
            destroyAggregate: { _ in noErr },
            destroyTap: { _ in noErr },
            deviceExists: { _ in false },
            tapExists: { _ in false },
            processRoutes: { _ in [] }
        )
        let sinkHW = AudioSinkHardware(
            outputFormat: { _ in format },
            createIO: { deviceID, proc, ctx in
                sinkCallbacks[deviceID] = (proc, ctx)
                return proc
            },
            startIO: { id, _ in failSinkID == id ? kAudioHardwareNotRunningError : noErr },
            stopIO: { _, _ in noErr },
            destroyIO: { deviceID, _ in sinkCallbacks.removeValue(forKey: deviceID); return noErr },
            deviceExists: { _ in false },
            validateOutput: { _ in }
        )
        let pumpSourceAndSink: (AudioDeviceID) -> Void = { sinkID in
            let frames = 1_024
            let inBuf = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
            let outBuf = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
            inBuf.initialize(repeating: 0.3, count: frames * 2)
            outBuf.initialize(repeating: 0, count: frames * 2)
            defer { inBuf.deallocate(); outBuf.deallocate() }
            let inList = AudioBufferList.allocate(maximumBuffers: 1)
            let outList = AudioBufferList.allocate(maximumBuffers: 1)
            defer { inList.unsafeMutablePointer.deallocate(); outList.unsafeMutablePointer.deallocate() }
            inList[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: inBuf)
            outList[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: outBuf)
            var ts = AudioTimeStamp()
            if let (proc, ctx) = sourceCallbacks[latestCaptureID] {
                _ = proc(latestCaptureID, &ts, inList.unsafePointer, &ts, outList.unsafeMutablePointer, &ts, ctx)
            }
            if let (proc, ctx) = sinkCallbacks[sinkID] {
                let sinkFrames = 512
                inList[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(sinkFrames * 8), mData: inBuf)
                outList[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(sinkFrames * 8), mData: outBuf)
                _ = proc(sinkID, &ts, inList.unsafePointer, &ts, outList.unsafeMutablePointer, &ts, ctx)
            }
        }
        let engine = AuxmoAudioEngine(sourceHardware: sourceHW, sinkHardware: sinkHW, excludedPID: 99_999)
        let group = AudioProcessGroup(id: "bundle:com.test.player", bundleID: "com.test.player",
                                      processIDs: [420], objectIDs: [920])
        let row = ApplicationAudioRow(id: group.id, bundleID: group.bundleID, name: "Player",
                                      applicationURL: nil, group: group, isRunningOutput: true)
        let env = ApplicationAudioEnvironment(
            readApplications: { _ in ([row], 1) },
            hasMixerConflict: { false },
            makeSession: { group, output, route, mode in
                engine.makeSession(group: group, output: output, playbackRoute: route, mode: mode)
            },
            now: { Date() },
            captureAccess: { .authorized }
        )
        let model = AppModel(outputHardware: hardware.hardware, startsMonitoring: false,
                             applicationAudio: env,
                             audioEngine: engine,
                             appAudioRouteStore: AppAudioRouteStore(defaults: defaults),
                             appAudioEffectStore: AppAudioEffectStore(defaults: defaults))
        defer { #expect(model.shutdown()) }

        model.setApplicationGain(0.5, for: row.id)
        #expect(engine.sink(for: "speaker")?.output.id == 1)
        #expect(model.mixStates[row.id]?.failure == nil)

        // 先模拟一次瞬态物理输出清空导致底层 Sink 被移除，随后同 ID/新 ID 恢复在线。
        failSinkID = 101
        hardware.outputs[0] = AudioOutput(id: 101, uid: "speaker", name: "测试扬声器",
                                          transport: kAudioDeviceTransportTypeBuiltIn)
        hardware.selected = 101
        hardware.systemSelected = 101
        model.sessionCoordinator.observePhysicalOutputs([hardware.outputs[0]])
        #expect(engine.sink(for: "speaker") == nil)

        // 下一轮硬件恢复正常后刷新：新句柄在收到真实回调与本代帧前不提前激活，收到后自动提交重绑，不锁死永久失败。
        failSinkID = nil
        model.refresh()
        #expect(model.mixStates[row.id]?.failure == nil)
        #expect(engine.sink(for: "speaker")?.output.id == 101)
        #expect(engine.sink(for: "speaker")?.activeSourceIDs.isEmpty == true)
        pumpSourceAndSink(101)
        model.refresh()
        #expect(model.mixStates[row.id]?.failure == nil)
        #expect(engine.sink(for: "speaker")?.output.id == 101)
        #expect(engine.sink(for: "speaker")?.activeSourceIDs.count == 1)
    }

    @Test func updateReadyHandshakeWritesOnlyExpectedReadyMarkerFile() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Auxmo.ReadyHandshake.\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let validMarker = dir.appendingPathComponent("ready.marker")
        AuxmoDelegate.signalUpdateReadyIfRequested(
            arguments: ["Auxmo", "--update-ready-file", validMarker.path],
            version: "0.5.5"
        )
        let content = try String(contentsOf: validMarker, encoding: .utf8)
        #expect(content.trimmingCharacters(in: .whitespacesAndNewlines) == "0.5.5")

        // 非 ready.marker 文件名必须被忽略，避免任意路径写入。
        let invalidMarker = dir.appendingPathComponent("other.txt")
        AuxmoDelegate.signalUpdateReadyIfRequested(
            arguments: ["Auxmo", "--update-ready-file", invalidMarker.path],
            version: "0.5.5"
        )
        #expect(!FileManager.default.fileExists(atPath: invalidMarker.path))
    }

    @Test func snapshotPendingDuringActiveSwitchImmediatelyRevokesPreviousOutputPlayback() throws {
        let hardware = RoutingTestHardware()
        let suite = "Auxmo.SnapshotLossDuringSwitch.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let format = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2,
            mBitsPerChannel: 32, mReserved: 0
        )
        var nextTap: AudioObjectID = 1
        var nextAgg: AudioDeviceID = 950
        var sourceCallbacks: [AudioDeviceID: (AudioDeviceIOProc, UnsafeMutableRawPointer)] = [:]
        var sinkCallbacks: [AudioDeviceID: (AudioDeviceIOProc, UnsafeMutableRawPointer)] = [:]
        var latestCaptureID: AudioDeviceID = 0
        let sourceHW = AudioSourceHardware(
            createTap: { _ in defer { nextTap += 1 }; return nextTap },
            updateTap: { _, _ in },
            tapFormat: { _ in format },
            createCaptureAggregate: { _ in
                let id = nextAgg
                nextAgg += 1
                latestCaptureID = id
                return id
            },
            captureFormat: { _ in format },
            createIO: { deviceID, proc, ctx in
                sourceCallbacks[deviceID] = (proc, ctx)
                return proc
            },
            startIO: { _, _ in noErr },
            stopIO: { _, _ in noErr },
            destroyIO: { deviceID, _ in sourceCallbacks.removeValue(forKey: deviceID); return noErr },
            destroyAggregate: { _ in noErr },
            destroyTap: { _ in noErr },
            deviceExists: { _ in false },
            tapExists: { _ in false },
            processRoutes: { _ in [] }
        )
        let sinkHW = AudioSinkHardware(
            outputFormat: { _ in format },
            createIO: { deviceID, proc, ctx in
                sinkCallbacks[deviceID] = (proc, ctx)
                return proc
            },
            startIO: { _, _ in noErr },
            stopIO: { _, _ in noErr },
            destroyIO: { deviceID, _ in sinkCallbacks.removeValue(forKey: deviceID); return noErr },
            deviceExists: { _ in false },
            validateOutput: { _ in }
        )
        let pullSink: (AudioDeviceID) -> [Float] = { sinkID in
            guard let (proc, ctx) = sinkCallbacks[sinkID] else { return [] }
            let frames = 512
            let inBuf = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
            let outBuf = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
            inBuf.initialize(repeating: 0, count: frames * 2)
            outBuf.initialize(repeating: 0, count: frames * 2)
            defer { inBuf.deallocate(); outBuf.deallocate() }
            let inList = AudioBufferList.allocate(maximumBuffers: 1)
            let outList = AudioBufferList.allocate(maximumBuffers: 1)
            defer { inList.unsafeMutablePointer.deallocate(); outList.unsafeMutablePointer.deallocate() }
            inList[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: inBuf)
            outList[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: outBuf)
            var ts = AudioTimeStamp()
            _ = proc(sinkID, &ts, inList.unsafePointer, &ts, outList.unsafeMutablePointer, &ts, ctx)
            return Array(UnsafeBufferPointer(start: outBuf, count: frames * 2))
        }
        let pumpSource: () -> Void = {
            guard let (proc, ctx) = sourceCallbacks[latestCaptureID] else { return }
            let frames = 2_048
            let inBuf = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
            let outBuf = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
            inBuf.initialize(repeating: 0.6, count: frames * 2)
            outBuf.initialize(repeating: 0, count: frames * 2)
            defer { inBuf.deallocate(); outBuf.deallocate() }
            let inList = AudioBufferList.allocate(maximumBuffers: 1)
            let outList = AudioBufferList.allocate(maximumBuffers: 1)
            defer { inList.unsafeMutablePointer.deallocate(); outList.unsafeMutablePointer.deallocate() }
            inList[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: inBuf)
            outList[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: outBuf)
            var ts = AudioTimeStamp()
            _ = proc(latestCaptureID, &ts, inList.unsafePointer, &ts, outList.unsafeMutablePointer, &ts, ctx)
        }

        let engine = AuxmoAudioEngine(sourceHardware: sourceHW, sinkHardware: sinkHW, excludedPID: 99_999)
        let group = AudioProcessGroup(id: "bundle:com.test.snaploss", bundleID: "com.test.snaploss",
                                      processIDs: [421], objectIDs: [921])
        let row = ApplicationAudioRow(id: group.id, bundleID: group.bundleID, name: "Player",
                                      applicationURL: nil, group: group, isRunningOutput: true)
        let env = ApplicationAudioEnvironment(
            readApplications: { _ in ([row], 1) },
            hasMixerConflict: { false },
            makeSession: { group, output, route, mode in
                engine.makeSession(group: group, output: output, playbackRoute: route, mode: mode)
            },
            now: { Date() },
            captureAccess: { .authorized }
        )
        let model = AppModel(outputHardware: hardware.hardware, startsMonitoring: false,
                             applicationAudio: env,
                             audioEngine: engine,
                             appAudioRouteStore: AppAudioRouteStore(defaults: defaults),
                             appAudioEffectStore: AppAudioEffectStore(defaults: defaults))
        defer {
            hardware.snapshotError = nil
            hardware.deferSelection = false
            hardware.commitSelection()
            #expect(model.shutdown())
        }

        model.setApplicationGain(0.6, for: row.id)
        pumpSource()
        #expect(pullSink(1).contains { abs($0) > 0.05 })

        // 用户主动从 speaker(1) 切到 headphone(2)，HAL 暂未确认（deferSelection = true），旧设备 speaker 暂被允许继续播放。
        hardware.deferSelection = true
        model.requestOutput(.single("headphone"))
        #expect(model.outputRouting.phase.isBusy)
        #expect(model.sessionCoordinator.allowsKeepPreviousDuringSystemSwitch)

        // 切换途中快照突然读取不到（AudioSnapshotPending）：路由继续等待，但必须立即撤销旧输出许可并静音 speaker。
        hardware.snapshotError = AudioSnapshotPending(AudioFailure("hal busy"))
        model.refresh()
        #expect(model.outputRouting.phase.isBusy)
        #expect(!model.sessionCoordinator.allowsKeepPreviousDuringSystemSwitch)
        #expect(model.sessions[row.id]?.isSuspendedForOutputChange == true)
        let afterSnapshotLoss = pullSink(1)
        #expect(afterSnapshotLoss.allSatisfy { $0 == 0 })
    }

    @Test func alignmentSnapshotPendingInsideRouterImmediatelyRevokesPreviousOutputPlayback() throws {
        let suite = "Auxmo.AlignmentSnapshotPending.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let hardware = RoutingTestHardware()
        let pcm = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0
        )
        var sourceCallback: (AudioDeviceIOProc, UnsafeMutableRawPointer)?
        var sinkCallbacks: [AudioDeviceID: (AudioDeviceIOProc, UnsafeMutableRawPointer)] = [:]
        var nextCaptureID: AudioDeviceID = 930

        func pumpSource() {
            guard let (proc, ctx) = sourceCallback else { return }
            let frames = 2_048
            let input = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
            let output = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
            input.initialize(repeating: 0.6, count: frames * 2)
            output.initialize(repeating: 0, count: frames * 2)
            defer { input.deallocate(); output.deallocate() }
            let inList = AudioBufferList.allocate(maximumBuffers: 1)
            let outList = AudioBufferList.allocate(maximumBuffers: 1)
            defer { inList.unsafeMutablePointer.deallocate(); outList.unsafeMutablePointer.deallocate() }
            inList[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: input)
            outList[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: output)
            var ts = AudioTimeStamp()
            _ = proc(930, &ts, inList.unsafePointer, &ts, outList.unsafeMutablePointer, &ts, ctx)
        }

        func pullSink(_ deviceID: AudioDeviceID) -> [Float] {
            guard let (proc, ctx) = sinkCallbacks[deviceID] else { return [] }
            let frames = 512
            let input = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
            let output = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
            input.initialize(repeating: 0, count: frames * 2)
            output.initialize(repeating: 0, count: frames * 2)
            defer { input.deallocate(); output.deallocate() }
            let inList = AudioBufferList.allocate(maximumBuffers: 1)
            let outList = AudioBufferList.allocate(maximumBuffers: 1)
            defer { inList.unsafeMutablePointer.deallocate(); outList.unsafeMutablePointer.deallocate() }
            inList[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: input)
            outList[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: output)
            var ts = AudioTimeStamp()
            _ = proc(deviceID, &ts, inList.unsafePointer, &ts, outList.unsafeMutablePointer, &ts, ctx)
            return Array(UnsafeBufferPointer(start: output, count: frames * 2))
        }

        var nextTap: AudioObjectID = 51
        var latestCaptureID: AudioDeviceID = 0
        let sourceHW = AudioSourceHardware(
            createTap: { _ in defer { nextTap += 1 }; return nextTap },
            updateTap: { _, _ in },
            tapFormat: { _ in pcm },
            createCaptureAggregate: { _ in
                let id = nextCaptureID
                nextCaptureID += 1
                latestCaptureID = id
                return id
            },
            captureFormat: { _ in pcm },
            createIO: { _, proc, ctx in
                sourceCallback = (proc, ctx)
                return proc
            },
            startIO: { _, _ in noErr },
            stopIO: { _, _ in noErr },
            destroyIO: { _, _ in sourceCallback = nil; return noErr },
            destroyAggregate: { _ in noErr },
            destroyTap: { _ in noErr },
            deviceExists: { _ in false },
            tapExists: { _ in false },
            processRoutes: { _ in [] }
        )
        let sinkHW = AudioSinkHardware(
            outputFormat: { _ in pcm },
            createIO: { deviceID, proc, ctx in
                sinkCallbacks[deviceID] = (proc, ctx)
                return proc
            },
            startIO: { _, _ in noErr },
            stopIO: { _, _ in noErr },
            destroyIO: { deviceID, _ in sinkCallbacks.removeValue(forKey: deviceID); return noErr },
            deviceExists: { _ in false },
            validateOutput: { _ in }
        )
        _ = latestCaptureID

        let engine = AuxmoAudioEngine(sourceHardware: sourceHW, sinkHardware: sinkHW, excludedPID: 99_999)
        let group = AudioProcessGroup(id: "bundle:com.test.alignloss", bundleID: "com.test.alignloss",
                                      processIDs: [422], objectIDs: [922])
        let row = ApplicationAudioRow(id: group.id, bundleID: group.bundleID, name: "Player",
                                      applicationURL: nil, group: group, isRunningOutput: true)
        let env = ApplicationAudioEnvironment(
            readApplications: { _ in ([row], 1) },
            hasMixerConflict: { false },
            makeSession: { group, output, route, mode in
                engine.makeSession(group: group, output: output, playbackRoute: route, mode: mode)
            },
            now: { Date() },
            captureAccess: { .authorized }
        )
        let model = AppModel(outputHardware: hardware.hardware, startsMonitoring: false,
                             applicationAudio: env,
                             audioEngine: engine,
                             appAudioRouteStore: AppAudioRouteStore(defaults: defaults),
                             appAudioEffectStore: AppAudioEffectStore(defaults: defaults))
        defer {
            hardware.snapshotError = nil
            hardware.deferSelection = false
            hardware.afterSelection = nil
            hardware.commitSelection()
            #expect(model.shutdown())
        }

        model.setApplicationGain(0.6, for: row.id)
        pumpSource()
        #expect(pullSink(1).contains { abs($0) > 0.05 })

        // 用户主动切到 headphone(2)，先让 HAL 暂未生效，旧扬声器暂获准续播。
        hardware.deferSelection = true
        model.requestOutput(.single("headphone"))
        #expect(model.outputRouting.phase.isBusy)
        #expect(model.sessionCoordinator.allowsKeepPreviousDuringSystemSwitch)

        // 随后 HAL 仅媒体切到了 headphone(2) 而提示音仍留在 speaker(1)，
        // 触发 OutputRoutingController 内部补写 select(2)，且补写后紧接着的 snapshot() 抛出 AudioSnapshotPending：
        // 路由控制器必须明确报告 hasPendingObservation，AppModel 立即撤销旧扬声器许可并静音。
        hardware.selected = 2
        hardware.systemSelected = 1
        hardware.afterSelection = { _ in
            hardware.snapshotError = AudioSnapshotPending(AudioFailure("alignment snapshot pending"))
        }
        model.refresh()

        #expect(model.outputRouting.phase.isBusy)
        #expect(!model.sessionCoordinator.allowsKeepPreviousDuringSystemSwitch)
        #expect(model.sessions[row.id]?.isSuspendedForOutputChange == true)
        #expect(pullSink(1).allSatisfy { $0 == 0 })
    }

    @Test func wallClockRollbackDoesNotExtendHALWaitOrKeepPreviousAuthorization() throws {
        let suite = "Auxmo.HALMonotonicTimeout.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let hardware = RoutingTestHardware()
        let pcm = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0
        )
        var sourceCallback: (AudioDeviceIOProc, UnsafeMutableRawPointer)?
        var sinkCallbacks: [AudioDeviceID: (AudioDeviceIOProc, UnsafeMutableRawPointer)] = [:]
        var nextCaptureID: AudioDeviceID = 940
        var nextTap: AudioObjectID = 61
        var wallClock = Date(timeIntervalSince1970: 20_000)
        var monoClock: TimeInterval = 1_000

        func pumpSource() {
            guard let (proc, ctx) = sourceCallback else { return }
            let frames = 2_048
            let input = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
            let output = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
            input.initialize(repeating: 0.6, count: frames * 2)
            output.initialize(repeating: 0, count: frames * 2)
            defer { input.deallocate(); output.deallocate() }
            let inList = AudioBufferList.allocate(maximumBuffers: 1)
            let outList = AudioBufferList.allocate(maximumBuffers: 1)
            defer { inList.unsafeMutablePointer.deallocate(); outList.unsafeMutablePointer.deallocate() }
            inList[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: input)
            outList[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: output)
            var ts = AudioTimeStamp()
            _ = proc(940, &ts, inList.unsafePointer, &ts, outList.unsafeMutablePointer, &ts, ctx)
        }

        func pullSink(_ deviceID: AudioDeviceID) -> [Float] {
            guard let (proc, ctx) = sinkCallbacks[deviceID] else { return [] }
            let frames = 512
            let input = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
            let output = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
            input.initialize(repeating: 0, count: frames * 2)
            output.initialize(repeating: 0, count: frames * 2)
            defer { input.deallocate(); output.deallocate() }
            let inList = AudioBufferList.allocate(maximumBuffers: 1)
            let outList = AudioBufferList.allocate(maximumBuffers: 1)
            defer { inList.unsafeMutablePointer.deallocate(); outList.unsafeMutablePointer.deallocate() }
            inList[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: input)
            outList[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: output)
            var ts = AudioTimeStamp()
            _ = proc(deviceID, &ts, inList.unsafePointer, &ts, outList.unsafeMutablePointer, &ts, ctx)
            return Array(UnsafeBufferPointer(start: output, count: frames * 2))
        }

        let sourceHW = AudioSourceHardware(
            createTap: { _ in defer { nextTap += 1 }; return nextTap },
            updateTap: { _, _ in },
            tapFormat: { _ in pcm },
            createCaptureAggregate: { _ in
                let id = nextCaptureID
                nextCaptureID += 1
                return id
            },
            captureFormat: { _ in pcm },
            createIO: { _, proc, ctx in
                sourceCallback = (proc, ctx)
                return proc
            },
            startIO: { _, _ in noErr },
            stopIO: { _, _ in noErr },
            destroyIO: { _, _ in sourceCallback = nil; return noErr },
            destroyAggregate: { _ in noErr },
            destroyTap: { _ in noErr },
            deviceExists: { _ in false },
            tapExists: { _ in false },
            processRoutes: { _ in [] }
        )
        let sinkHW = AudioSinkHardware(
            outputFormat: { _ in pcm },
            createIO: { deviceID, proc, ctx in
                sinkCallbacks[deviceID] = (proc, ctx)
                return proc
            },
            startIO: { _, _ in noErr },
            stopIO: { _, _ in noErr },
            destroyIO: { deviceID, _ in sinkCallbacks.removeValue(forKey: deviceID); return noErr },
            deviceExists: { _ in false },
            validateOutput: { _ in }
        )

        let engine = AuxmoAudioEngine(sourceHardware: sourceHW, sinkHardware: sinkHW, excludedPID: 99_999)
        let group = AudioProcessGroup(id: "bundle:com.test.halclock", bundleID: "com.test.halclock",
                                      processIDs: [423], objectIDs: [923])
        let row = ApplicationAudioRow(id: group.id, bundleID: group.bundleID, name: "Player",
                                      applicationURL: nil, group: group, isRunningOutput: true)
        let env = ApplicationAudioEnvironment(
            readApplications: { _ in ([row], 1) },
            hasMixerConflict: { false },
            makeSession: { group, output, route, mode in
                engine.makeSession(group: group, output: output, playbackRoute: route, mode: mode)
            },
            now: { wallClock },
            monotonicNow: { monoClock },
            captureAccess: { .authorized }
        )
        let model = AppModel(outputHardware: hardware.hardware, startsMonitoring: false,
                             applicationAudio: env,
                             audioEngine: engine,
                             appAudioRouteStore: AppAudioRouteStore(defaults: defaults),
                             appAudioEffectStore: AppAudioEffectStore(defaults: defaults))
        defer {
            hardware.deferSelection = false
            #expect(model.shutdown())
        }

        model.setApplicationGain(0.6, for: row.id)
        pumpSource()
        #expect(pullSink(1).contains { abs($0) > 0.05 })

        // 用户主动切向 headphone(2)，HAL 暂未确认，旧扬声器暂获准续播。
        hardware.deferSelection = true
        model.requestOutput(.single("headphone"))
        #expect(model.outputRouting.phase == .awaitingHAL)
        #expect(model.sessionCoordinator.allowsKeepPreviousDuringSystemSwitch)

        // 墙钟被 NTP 回拨 1 小时，同时单调时间走过 3.2 秒（超过 3 秒确认期限）：
        // HAL 等待必须按单调时钟超时失败，且立即撤销旧扬声器续播许可并静音。
        wallClock = wallClock.addingTimeInterval(-3_600)
        monoClock += 3.2
        model.refresh()

        #expect(model.outputRouting.phase == .failed)
        #expect(!model.sessionCoordinator.allowsKeepPreviousDuringSystemSwitch)
        #expect(model.sessions[row.id]?.isSuspendedForOutputChange == true)
        #expect(pullSink(1).allSatisfy { $0 == 0 })
    }

    @Test func singleDeviceUnwornAliveHeadphoneImmediatelySilencesPlayback() throws {
        let suite = "Auxmo.SingleDeviceUnworn.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let hardware = RoutingTestHardware()
        hardware.selected = 2
        hardware.systemSelected = 2
        hardware.worn[2] = true

        let pcm = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0
        )
        var sourceCallback: (AudioDeviceIOProc, UnsafeMutableRawPointer)?
        var sinkCallbacks: [AudioDeviceID: (AudioDeviceIOProc, UnsafeMutableRawPointer)] = [:]
        var nextCaptureID: AudioDeviceID = 950
        var nextTap: AudioObjectID = 71

        func pumpSource() {
            guard let (proc, ctx) = sourceCallback else { return }
            let frames = 2_048
            let input = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
            let output = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
            input.initialize(repeating: 0.6, count: frames * 2)
            output.initialize(repeating: 0, count: frames * 2)
            defer { input.deallocate(); output.deallocate() }
            let inList = AudioBufferList.allocate(maximumBuffers: 1)
            let outList = AudioBufferList.allocate(maximumBuffers: 1)
            defer { inList.unsafeMutablePointer.deallocate(); outList.unsafeMutablePointer.deallocate() }
            inList[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: input)
            outList[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: output)
            var ts = AudioTimeStamp()
            _ = proc(950, &ts, inList.unsafePointer, &ts, outList.unsafeMutablePointer, &ts, ctx)
        }

        func pullSink(_ deviceID: AudioDeviceID) -> [Float] {
            guard let (proc, ctx) = sinkCallbacks[deviceID] else { return [] }
            let frames = 512
            let input = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
            let output = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
            input.initialize(repeating: 0, count: frames * 2)
            output.initialize(repeating: 0, count: frames * 2)
            defer { input.deallocate(); output.deallocate() }
            let inList = AudioBufferList.allocate(maximumBuffers: 1)
            let outList = AudioBufferList.allocate(maximumBuffers: 1)
            defer { inList.unsafeMutablePointer.deallocate(); outList.unsafeMutablePointer.deallocate() }
            inList[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: input)
            outList[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: output)
            var ts = AudioTimeStamp()
            _ = proc(deviceID, &ts, inList.unsafePointer, &ts, outList.unsafeMutablePointer, &ts, ctx)
            return Array(UnsafeBufferPointer(start: output, count: frames * 2))
        }

        let sourceHW = AudioSourceHardware(
            createTap: { _ in defer { nextTap += 1 }; return nextTap },
            updateTap: { _, _ in },
            tapFormat: { _ in pcm },
            createCaptureAggregate: { _ in
                let id = nextCaptureID
                nextCaptureID += 1
                return id
            },
            captureFormat: { _ in pcm },
            createIO: { _, proc, ctx in
                sourceCallback = (proc, ctx)
                return proc
            },
            startIO: { _, _ in noErr },
            stopIO: { _, _ in noErr },
            destroyIO: { _, _ in sourceCallback = nil; return noErr },
            destroyAggregate: { _ in noErr },
            destroyTap: { _ in noErr },
            deviceExists: { _ in false },
            tapExists: { _ in false },
            processRoutes: { _ in [] }
        )
        let sinkHW = AudioSinkHardware(
            outputFormat: { _ in pcm },
            createIO: { deviceID, proc, ctx in
                sinkCallbacks[deviceID] = (proc, ctx)
                return proc
            },
            startIO: { _, _ in noErr },
            stopIO: { _, _ in noErr },
            destroyIO: { deviceID, _ in sinkCallbacks.removeValue(forKey: deviceID); return noErr },
            deviceExists: { _ in false },
            validateOutput: { _ in }
        )

        let engine = AuxmoAudioEngine(sourceHardware: sourceHW, sinkHardware: sinkHW, excludedPID: 99_999)
        let group = AudioProcessGroup(id: "bundle:com.test.singleunworn", bundleID: "com.test.singleunworn",
                                      processIDs: [424], objectIDs: [924])
        let row = ApplicationAudioRow(id: group.id, bundleID: group.bundleID, name: "Player",
                                      applicationURL: nil, group: group, isRunningOutput: true)
        let env = ApplicationAudioEnvironment(
            readApplications: { _ in ([row], 1) },
            hasMixerConflict: { false },
            makeSession: { group, output, route, mode in
                engine.makeSession(group: group, output: output, playbackRoute: route, mode: mode)
            },
            now: { Date() },
            captureAccess: { .authorized }
        )
        let model = AppModel(outputHardware: hardware.hardware, startsMonitoring: false,
                             applicationAudio: env,
                             audioEngine: engine,
                             appAudioRouteStore: AppAudioRouteStore(defaults: defaults),
                             appAudioEffectStore: AppAudioEffectStore(defaults: defaults))
        defer { #expect(model.shutdown()) }

        model.setApplicationGain(0.6, for: row.id)
        pumpSource()
        #expect(pullSink(2).contains { abs($0) > 0.05 })

        // 单设备模式下摘下仍在线且仍为系统默认的耳机：必须立即硬切断暂停，不能继续外放。
        hardware.worn[2] = false
        model.refresh()

        #expect(model.outputRouting.phase == .awaitingMembers)
        #expect(model.outputRouting.confirmed == nil)
        #expect(model.outputRouting.unavailableMemberUIDs == ["headphone"])
        #expect(model.sessions[row.id]?.isSuspendedForOutputChange == true)
        #expect(pullSink(2).allSatisfy { $0 == 0 })
    }

    @MainActor private final class Fixture {
        let hardware = RoutingTestHardware()
        let audio = SessionFixture()
        let suite = "Auxmo.StabilityRegression.\(UUID().uuidString)"
        let defaults: UserDefaults
        let model: AppModel
        var id: String { audio.row.id }

        init() throws {
            defaults = try #require(UserDefaults(suiteName: suite))
            model = AppModel(outputHardware: hardware.hardware, startsMonitoring: false,
                             applicationAudio: audio.environment,
                             appAudioRouteStore: AppAudioRouteStore(defaults: defaults),
                             appAudioEffectStore: AppAudioEffectStore(defaults: defaults))
        }

        func close() {
            #expect(model.shutdown())
            defaults.removePersistentDomain(forName: suite)
        }
    }
}
