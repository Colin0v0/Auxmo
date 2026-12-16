import CoreAudio
import Foundation
import Testing
@testable import AuxmoCore

/// 输出切换回归测试：使用内存 HAL 夹具与可控单调时钟验证准备、提交与失败清理。
@MainActor
struct OutputSwitchTransactionTests {
    @Test func missingCaptureObjectRequiresFreshFramesBeforeResumingSameTap() throws {
        let h = SwitchTransactionHarness()
        let (_, coordinator) = h.makeSystem()
        let app = AudioProcessGroup(id: "bundle:test.music", bundleID: "test.music",
                                    processIDs: [1001], objectIDs: [501])
        coordinator.reconcile(h.makeWorld(groups: [app]))
        let session = try #require(coordinator.sessions[app.id])
        h.captureReadError = AudioFailure("捕获对象换号", status: HAL.badObjectStatus)
        coordinator.reconcile(h.makeWorld(groups: [app]))
        #expect(session.isSuspendedForOutputChange && !session.isActive)
        h.captureReadError = nil
        coordinator.reconcile(h.makeWorld(groups: [app]))
        #expect(coordinator.hasPendingOutputSwitch)
        h.pumpSource(for: app.id, amplitude: 0.5, frames: 1024)
        let first = h.pullSink(deviceID: h.speaker.id, frames: 512)
        #expect(!first.isEmpty && first.allSatisfy { $0 == 0 })
        coordinator.reconcile(h.makeWorld(groups: [app]))
        #expect(session.isActive && h.createdTaps == 1)
        h.pumpSource(for: app.id, amplitude: 0.5, frames: 1024)
        #expect(h.pullSink(deviceID: h.speaker.id, frames: 512).contains { abs($0) > 0.05 })
        try coordinator.shutdown()
        #expect(h.liveCallbackCount == 0)
    }

    @Test func userSwitchCommitsOnlyAfterCallbackAndFreshEdgeFramesAndSharedSinkDoesNotFalseReady() throws {
        let harness = SwitchTransactionHarness()
        let (engine, coordinator) = harness.makeSystem()
        let app1 = AudioProcessGroup(id: "bundle:com.test.music", bundleID: "com.test.music",
                                     processIDs: [1001], objectIDs: [501])
        let app2 = AudioProcessGroup(id: "bundle:com.test.chat", bundleID: "com.test.chat",
                                     processIDs: [1002], objectIDs: [502])

        // 1. 两个应用先在 speaker 上启动并稳定出声。
        coordinator.reconcile(harness.makeWorld(groups: [app1, app2]))
        harness.pumpSource(for: app1.id, amplitude: 0.5, frames: 1_024)
        harness.pumpSource(for: app2.id, amplitude: 0.4, frames: 1_024)
        let beforeSwitchSpeaker = harness.pullSink(deviceID: harness.speaker.id, frames: 512)
        #expect(beforeSwitchSpeaker.contains { abs($0) > 0.05 })

        // 2. 用户主动从 speaker 切到 headphone。
        coordinator.authorizeUserOutputSwitch(.single(harness.headphone.uid), globalSafetyMute: false)
        harness.routing.request(.single(harness.headphone.uid), at: harness.clock)
        coordinator.reconcile(harness.makeWorld(groups: [app1, app2]))

        // 处于 awaitingEvidence：headphone 尚未收到回调与本代帧，必须保持纯静音，同时 speaker 继续合法出声。
        #expect(coordinator.hasPendingOutputSwitch)
        #expect(engine.sink(for: harness.headphone.uid)?.activeSourceIDs.isEmpty == true)
        #expect(engine.sink(for: harness.speaker.uid)?.activeSourceIDs.count == 2)
        harness.pumpSource(for: app1.id, amplitude: 0.5, frames: 1_024)
        // 只给 app1 推帧，app2 还没产生本代新帧，即便 headphone 产生了硬件回调也不能误判整批就绪。
        let mutedCandidate = harness.pullSink(deviceID: harness.headphone.id, frames: 512)
        #expect(mutedCandidate.allSatisfy { $0 == 0 })
        harness.advanceClock(by: 0.05)
        coordinator.reconcile(harness.makeWorld(groups: [app1, app2]))
        #expect(coordinator.hasPendingOutputSwitch)
        #expect(coordinator.outputSwitchEvents.contains { $0.stage == .firstCallback })
        #expect(!coordinator.outputSwitchEvents.contains { $0.stage == .commit })

        // 3. app2 也补齐本代帧后，headphone 再进一帧回调 → 事务原子提交，headphone 淡入出声，speaker 淡出退役。
        harness.pumpSource(for: app2.id, amplitude: 0.4, frames: 1_024)
        let stillMutedUntilCommit = harness.pullSink(deviceID: harness.headphone.id, frames: 512)
        #expect(stillMutedUntilCommit.allSatisfy { $0 == 0 })
        harness.advanceClock(by: 0.05)
        coordinator.reconcile(harness.makeWorld(groups: [app1, app2]))

        #expect(!coordinator.hasPendingOutputSwitch)
        #expect(coordinator.outputSwitchEvents.last?.stage == .commit)
        #expect(coordinator.diagnosticSnapshot.outputSwitchEvents?.last?.stage == .commit)
        #expect(engine.sink(for: harness.headphone.uid)?.activeSourceIDs.count == 2)
        // 提交后的下一轮回调：headphone 开始淡入出声；speaker 淡出至 0 并退役。
        harness.pumpSource(for: app1.id, amplitude: 0.5, frames: 1_024)
        harness.pumpSource(for: app2.id, amplitude: 0.4, frames: 1_024)
        let afterCommitHeadphone = harness.pullSink(deviceID: harness.headphone.id, frames: 512)
        #expect(afterCommitHeadphone.contains { abs($0) > 0.05 })
        for _ in 0..<6 {
            _ = harness.pullSink(deviceID: harness.speaker.id, frames: 512)
        }
        try engine.releaseIdleSinks()
        #expect(engine.sink(for: harness.speaker.uid) == nil)
        try coordinator.shutdown()
        #expect(harness.liveCallbackCount == 0)
    }

    @Test func userSwitchPrepareFailureAndCallbackTimeoutRollBackAndKeepPreviousPlayback() throws {
        let harness = SwitchTransactionHarness()
        let (engine, coordinator) = harness.makeSystem()
        let app = AudioProcessGroup(id: "bundle:com.test.rollback", bundleID: "com.test.rollback",
                                    processIDs: [1003], objectIDs: [503])
        var latchedFailures: [String] = []
        coordinator.onEvent = { event in
            if case .failure(_, let msg) = event { latchedFailures.append(msg) }
        }

        coordinator.reconcile(harness.makeWorld(groups: [app]))
        harness.pumpSource(for: app.id, amplitude: 0.5, frames: 1_024)
        #expect(harness.pullSink(deviceID: harness.speaker.id, frames: 512).contains { abs($0) > 0.05 })

        // 场景 A：目标 Sink startIO 直接失败 → 立刻回滚，不碰旧边、不锁存 App 永久失败、系统路由恢复原设备。
        harness.failSinkStartForDeviceID = harness.headphone.id
        coordinator.authorizeUserOutputSwitch(.single(harness.headphone.uid), globalSafetyMute: false)
        harness.routing.request(.single(harness.headphone.uid), at: harness.clock)
        coordinator.reconcile(harness.makeWorld(groups: [app]))

        #expect(!coordinator.hasPendingOutputSwitch)
        #expect(coordinator.outputSwitchEvents.last?.stage == .rollback)
        #expect(engine.sink(for: harness.headphone.uid) == nil)
        #expect(harness.liveSinkCallbackCount == 1)
        #expect(engine.sink(for: harness.speaker.uid)?.activeSourceIDs.count == 1)
        #expect(harness.routing.state.confirmed?.output.uid == harness.speaker.uid)
        #expect(latchedFailures.isEmpty)

        // 场景 B：目标 Sink 启动成功但超过 1 秒没有任何硬件回调 → 超时回滚并销毁新 Sink，旧边持续有声。
        harness.failSinkStartForDeviceID = nil
        coordinator.authorizeUserOutputSwitch(.single(harness.headphone.uid), globalSafetyMute: false)
        harness.routing.request(.single(harness.headphone.uid), at: harness.clock)
        coordinator.reconcile(harness.makeWorld(groups: [app]))
        #expect(coordinator.hasPendingOutputSwitch)

        harness.advanceClock(by: 1.05)
        coordinator.reconcile(harness.makeWorld(groups: [app]))
        #expect(!coordinator.hasPendingOutputSwitch)
        #expect(coordinator.outputSwitchEvents.last?.stage == .rollback)
        #expect(engine.sink(for: harness.headphone.uid) == nil)
        #expect(harness.liveSinkCallbackCount == 1)
        #expect(harness.routing.state.confirmed?.output.uid == harness.speaker.uid)
        harness.pumpSource(for: app.id, amplitude: 0.5, frames: 1_024)
        #expect(harness.pullSink(deviceID: harness.speaker.id, frames: 512).contains { abs($0) > 0.05 })
        #expect(latchedFailures.isEmpty)

        try coordinator.shutdown()
        #expect(harness.liveCallbackCount == 0)
    }

    @Test func rapidSwitchABCCancelsBWithoutLateCommitAndCommitsOnlyC() throws {
        let harness = SwitchTransactionHarness()
        let (engine, coordinator) = harness.makeSystem()
        let app = AudioProcessGroup(id: "bundle:com.test.abc", bundleID: "com.test.abc",
                                    processIDs: [1004], objectIDs: [504])

        coordinator.reconcile(harness.makeWorld(groups: [app]))
        harness.pumpSource(for: app.id, amplitude: 0.5, frames: 1_024)
        _ = harness.pullSink(deviceID: harness.speaker.id, frames: 512)

        // A → B：进入准备期（A 仍出声）。
        coordinator.authorizeUserOutputSwitch(.single(harness.headphone.uid), globalSafetyMute: false)
        harness.routing.request(.single(harness.headphone.uid), at: harness.clock)
        coordinator.reconcile(harness.makeWorld(groups: [app]))
        #expect(coordinator.hasPendingOutputSwitch)
        let genB = try #require(coordinator.outputSwitchEvents.last?.generation)

        // 200ms 内迅速切到 C：立即取消 B，销毁未提交的 B Sink，A 仍保持可播直到 C 就绪。
        harness.advanceClock(by: 0.2)
        coordinator.authorizeUserOutputSwitch(.single(harness.usb.uid), globalSafetyMute: false)
        #expect(coordinator.outputSwitchEvents.contains { $0.generation == genB && $0.stage == .cancelled })
        #expect(engine.sink(for: harness.headphone.uid) == nil)
        #expect(engine.sink(for: harness.speaker.uid)?.activeSourceIDs.count == 1)

        harness.routing.request(.single(harness.usb.uid), at: harness.clock)
        coordinator.reconcile(harness.makeWorld(groups: [app]))
        #expect(coordinator.hasPendingOutputSwitch)
        let genC = try #require(coordinator.outputSwitchEvents.last?.generation)
        #expect(genC > genB)

        // 给 C 推送本代帧与硬件回调 → 仅提交 C，B 无残留。
        harness.pumpSource(for: app.id, amplitude: 0.5, frames: 1_024)
        let cBefore = harness.pullSink(deviceID: harness.usb.id, frames: 512)
        #expect(cBefore.allSatisfy { $0 == 0 })
        harness.advanceClock(by: 0.05)
        coordinator.reconcile(harness.makeWorld(groups: [app]))

        #expect(!coordinator.hasPendingOutputSwitch)
        #expect(coordinator.outputSwitchEvents.last?.generation == genC)
        #expect(coordinator.outputSwitchEvents.last?.stage == .commit)
        #expect(engine.sink(for: harness.headphone.uid) == nil)
        #expect(engine.sink(for: harness.usb.uid)?.activeSourceIDs.count == 1)
        harness.pumpSource(for: app.id, amplitude: 0.5, frames: 1_024)
        #expect(harness.pullSink(deviceID: harness.usb.id, frames: 512).contains { abs($0) > 0.05 })

        try coordinator.shutdown()
        #expect(harness.liveCallbackCount == 0)
    }

    @Test func unplugSleepAndSafetyMuteDuringSwitchImmediatelyCancelAndCutWithoutAudioLeak() throws {
        // 子场景 1：等待 B 回调期间旧设备 A 突然拔线 → 立即撤销 A 播放许可并清理 A，B 仍可正常完成提交。
        do {
            let harness = SwitchTransactionHarness()
            let (engine, coordinator) = harness.makeSystem()
            let app = AudioProcessGroup(id: "bundle:com.test.unplug", bundleID: "com.test.unplug",
                                        processIDs: [1005], objectIDs: [505])
            coordinator.reconcile(harness.makeWorld(groups: [app]))
            coordinator.authorizeUserOutputSwitch(.single(harness.headphone.uid), globalSafetyMute: false)
            harness.routing.request(.single(harness.headphone.uid), at: harness.clock)
            coordinator.reconcile(harness.makeWorld(groups: [app]))
            #expect(coordinator.hasPendingOutputSwitch)
            #expect(coordinator.allowsKeepPreviousDuringSystemSwitch)

            harness.outputs = [harness.headphone, harness.usb]
            coordinator.observePhysicalOutputs(harness.outputs)
            #expect(engine.sink(for: harness.speaker.uid) == nil)
            #expect(!coordinator.allowsKeepPreviousDuringSystemSwitch)

            harness.pumpSource(for: app.id, amplitude: 0.5, frames: 1_024)
            _ = harness.pullSink(deviceID: harness.headphone.id, frames: 512)
            coordinator.reconcile(harness.makeWorld(groups: [app]))
            #expect(!coordinator.hasPendingOutputSwitch)
            #expect(engine.sink(for: harness.headphone.uid)?.activeSourceIDs.count == 1)
            try coordinator.shutdown()
            #expect(harness.liveCallbackCount == 0)
        }

        // 子场景 2：等待 B 回调期间触发全局安全静音 → 立刻取消 B、硬切断并保持静音无漏声。
        do {
            let harness = SwitchTransactionHarness()
            let (engine, coordinator) = harness.makeSystem()
            let app = AudioProcessGroup(id: "bundle:com.test.mute", bundleID: "com.test.mute",
                                        processIDs: [1006], objectIDs: [506])
            coordinator.reconcile(harness.makeWorld(groups: [app]))
            coordinator.authorizeUserOutputSwitch(.single(harness.headphone.uid), globalSafetyMute: false)
            harness.routing.request(.single(harness.headphone.uid), at: harness.clock)
            coordinator.reconcile(harness.makeWorld(groups: [app]))
            #expect(coordinator.hasPendingOutputSwitch)

            var states: [String: ApplicationMixState] = [:]
            var mix = ApplicationMixState()
            mix.enable(outputUID: harness.speaker.uid)
            states[app.id] = mix
            coordinator.applySafetyMute(true, states: states, keepingMixing: [app.id])

            #expect(!coordinator.hasPendingOutputSwitch)
            #expect(coordinator.outputSwitchEvents.last?.stage == .cancelled)
            #expect(engine.sink(for: harness.headphone.uid) == nil)
            let afterCutSpeaker = harness.pullSink(deviceID: harness.speaker.id, frames: 512)
            #expect(afterCutSpeaker.allSatisfy { $0 == 0 })
            try coordinator.shutdown()
            #expect(harness.liveCallbackCount == 0)
        }

        // 子场景 3：等待 B 回调期间系统睡眠 → 立刻取消 B、关闭所有 Sink、保留静音 Tap。
        do {
            let harness = SwitchTransactionHarness()
            let (engine, coordinator) = harness.makeSystem()
            let app = AudioProcessGroup(id: "bundle:com.test.sleep", bundleID: "com.test.sleep",
                                        processIDs: [1007], objectIDs: [507])
            coordinator.reconcile(harness.makeWorld(groups: [app]))
            coordinator.authorizeUserOutputSwitch(.single(harness.headphone.uid), globalSafetyMute: false)
            harness.routing.request(.single(harness.headphone.uid), at: harness.clock)
            coordinator.reconcile(harness.makeWorld(groups: [app]))
            #expect(coordinator.hasPendingOutputSwitch)

            coordinator.suspendForSleep()
            #expect(!coordinator.hasPendingOutputSwitch)
            #expect(coordinator.outputSwitchEvents.last?.stage == .cancelled)
            #expect(harness.liveSinkCallbackCount == 0)
            #expect(engine.activeSinkUIDs.isEmpty)
            #expect(coordinator.sessions[app.id]?.isSuspendedForOutputChange == true)
            try coordinator.shutdown()
            #expect(harness.liveCallbackCount == 0)
        }
    }

    @Test func passiveExternalSwitchNeverKeepsPreviousPlaybackAndHardCutsOldEdge() throws {
        let harness = SwitchTransactionHarness()
        let (engine, coordinator) = harness.makeSystem()
        let app = AudioProcessGroup(id: "bundle:com.test.passive", bundleID: "com.test.passive",
                                    processIDs: [1008], objectIDs: [508])

        coordinator.reconcile(harness.makeWorld(groups: [app]))
        harness.pumpSource(for: app.id, amplitude: 0.5, frames: 1_024)
        #expect(harness.pullSink(deviceID: harness.speaker.id, frames: 512).contains { abs($0) > 0.05 })

        // 外部系统设置把默认输出切到 headphone（未经过 Auxmo 的 authorizeUserOutputSwitch）。
        harness.routing.isUserSelectingOutput = { true }
        harness.selectedID = harness.headphone.id
        harness.systemSelectedID = harness.headphone.id
        harness.routing.observe(harness.snapshot(), at: harness.clock)
        // 被动切换必须立即暂停旧播放，绝不保留旧边等待。
        #expect(coordinator.sessions[app.id]?.isSuspendedForOutputChange == true)
        #expect(!coordinator.allowsKeepPreviousDuringSystemSwitch)

        coordinator.reconcile(harness.makeWorld(groups: [app]))
        #expect(coordinator.hasPendingOutputSwitch)
        #expect(coordinator.outputSwitchEvents.last?.policy == .suspendImmediately)
        harness.pumpSource(for: app.id, amplitude: 0.5, frames: 1_024)
        _ = harness.pullSink(deviceID: harness.headphone.id, frames: 512)
        coordinator.reconcile(harness.makeWorld(groups: [app]))
        #expect(!coordinator.hasPendingOutputSwitch)
        #expect(engine.sink(for: harness.headphone.uid)?.activeSourceIDs.count == 1)
        try coordinator.shutdown()
        #expect(harness.liveCallbackCount == 0)
    }

    @Test func captureSampleRateChangeDuringSwitchRebuildsCaptureWithoutTearingDownTap() throws {
        let harness = SwitchTransactionHarness()
        let (engine, coordinator) = harness.makeSystem()
        let app = AudioProcessGroup(id: "bundle:com.test.rate", bundleID: "com.test.rate",
                                    processIDs: [1009], objectIDs: [509])

        coordinator.reconcile(harness.makeWorld(groups: [app]))
        #expect(harness.createdTaps == 1)

        // 用户从 48kHz speaker 切到 headphone，切换后 Tap 捕获采样率变为 44.1kHz。
        coordinator.authorizeUserOutputSwitch(.single(harness.headphone.uid), globalSafetyMute: false)
        harness.routing.request(.single(harness.headphone.uid), at: harness.clock)
        coordinator.reconcile(harness.makeWorld(groups: [app]))
        #expect(coordinator.hasPendingOutputSwitch)

        harness.captureSampleRate = 44_100
        coordinator.reconcile(harness.makeWorld(groups: [app]))
        // 仍在同代事务内：重建了捕获聚合但保留原 Tap，未触发错误回滚。
        #expect(coordinator.hasPendingOutputSwitch)
        #expect(harness.createdTaps == 1)
        #expect(!coordinator.outputSwitchEvents.contains { $0.stage == .rollback })

        harness.pumpSource(for: app.id, amplitude: 0.5, frames: 1_024)
        _ = harness.pullSink(deviceID: harness.headphone.id, frames: 512)
        coordinator.reconcile(harness.makeWorld(groups: [app]))
        #expect(!coordinator.hasPendingOutputSwitch)
        #expect(coordinator.outputSwitchEvents.last?.stage == .commit)
        #expect(engine.sink(for: harness.headphone.uid)?.activeSourceIDs.count == 1)
        try coordinator.shutdown()
        #expect(harness.liveCallbackCount == 0)
    }

    @Test func hundredConsecutiveSwitchAndStartupFailuresLeaveZeroLeakedObjectsOrCallbacks() throws {
        let harness = SwitchTransactionHarness()
        let (engine, coordinator) = harness.makeSystem()
        let app = AudioProcessGroup(id: "bundle:com.test.stress", bundleID: "com.test.stress",
                                    processIDs: [1010], objectIDs: [510])

        // 1. 100 次连续启动校验失败：零会话、零回调、零强引用残留。
        harness.validateOutputError = AudioFailure("连续校验失败")
        for _ in 0..<100 {
            coordinator.reconcile(harness.makeWorld(groups: [app]))
        }
        #expect(coordinator.sessions.isEmpty)
        #expect(engine.registeredSessionCount == 0)
        #expect(harness.liveCallbackCount == 0)

        // 2. 正常启动在 speaker，再连续压测 100 次切换失败（交替 startIO 失败与回调超时）。
        harness.validateOutputError = nil
        coordinator.reconcile(harness.makeWorld(groups: [app]))
        var weakSessionBox: (() -> EngineApplicationSession?)?
        do {
            let liveSession = try #require(coordinator.sessions[app.id] as? EngineApplicationSession)
            weakSessionBox = { [weak liveSession] in liveSession }
        }

        for attempt in 0..<100 {
            if attempt.isMultiple(of: 2) {
                harness.failSinkStartForDeviceID = harness.headphone.id
                coordinator.authorizeUserOutputSwitch(.single(harness.headphone.uid), globalSafetyMute: false)
                harness.routing.request(.single(harness.headphone.uid), at: harness.clock)
                coordinator.reconcile(harness.makeWorld(groups: [app]))
            } else {
                harness.failSinkStartForDeviceID = nil
                coordinator.authorizeUserOutputSwitch(.single(harness.headphone.uid), globalSafetyMute: false)
                harness.routing.request(.single(harness.headphone.uid), at: harness.clock)
                coordinator.reconcile(harness.makeWorld(groups: [app]))
                harness.advanceClock(by: 1.1)
                coordinator.reconcile(harness.makeWorld(groups: [app]))
            }
            #expect(!coordinator.hasPendingOutputSwitch)
            #expect(engine.sink(for: harness.headphone.uid) == nil)
            #expect(engine.sink(for: harness.speaker.uid)?.activeSourceIDs.count == 1)
            #expect(harness.liveSinkCallbackCount == 1)
        }
        #expect(coordinator.outputSwitchEvents.count <= 100)

        try coordinator.shutdown()
        #expect(coordinator.sessions.isEmpty)
        #expect(harness.liveCallbackCount == 0)
        #expect(engine.activeSinkUIDs.isEmpty)
        #expect(engine.registeredSessionCount == 0)
        // 关闭后协调器与引擎均不残留强引用，会话对象应已真正释放。
        #expect(weakSessionBox?() == nil)
    }

    @Test func globalSafetyMuteSilencesNextCallbackEvenWithBufferedAudioInStablePlayback() throws {
        let harness = SwitchTransactionHarness()
        let (engine, coordinator) = harness.makeSystem()
        let app = AudioProcessGroup(id: "bundle:com.test.stablemute", bundleID: "com.test.stablemute",
                                    processIDs: [1011], objectIDs: [511])
        coordinator.reconcile(harness.makeWorld(groups: [app]))
        // 往环形缓冲灌入充足音频并验证当前稳定出声（不在切换事务中）。
        harness.pumpSource(for: app.id, amplitude: 0.8, frames: 4_096)
        #expect(harness.pullSink(deviceID: harness.speaker.id, frames: 512).contains { abs($0) > 0.1 })
        #expect(!coordinator.hasPendingOutputSwitch)

        // 开启全局安全静音后，下一次可控回调必须立即全零，不能继续吐出环形缓冲残余帧。
        var states: [String: ApplicationMixState] = [:]
        var mix = ApplicationMixState()
        mix.enable(outputUID: harness.speaker.uid)
        states[app.id] = mix
        coordinator.applySafetyMute(true, states: states, keepingMixing: [app.id])
        let mutedOutput = harness.pullSink(deviceID: harness.speaker.id, frames: 512)
        #expect(mutedOutput.allSatisfy { $0 == 0 })

        // 解除全局安全静音后，静音前旧缓冲不会回放，推入新帧后正常恢复出声。
        coordinator.applySafetyMute(false, states: states, keepingMixing: [app.id])
        let staleSkipped = harness.pullSink(deviceID: harness.speaker.id, frames: 512)
        #expect(staleSkipped.allSatisfy { $0 == 0 })
        harness.pumpSource(for: app.id, amplitude: 0.6, frames: 2_048)
        let resumed = harness.pullSink(deviceID: harness.speaker.id, frames: 512)
        #expect(resumed.contains { abs($0) > 0.05 })
        #expect(engine.sink(for: harness.speaker.uid)?.activeSourceIDs.count == 1)
        try coordinator.shutdown()
        #expect(harness.liveCallbackCount == 0)
    }

    @Test func multiOutputRouteExcludingSpeakerImmediatelyCutsSpeakerInsteadOfKeepingIt() throws {
        let harness = SwitchTransactionHarness()
        let (engine, coordinator) = harness.makeSystem()
        let app = AudioProcessGroup(id: "bundle:com.test.groupnarrow", bundleID: "com.test.groupnarrow",
                                    processIDs: [1012], objectIDs: [512])
        let aggregate = AudioOutput(id: 99, uid: "com.colin0v0.auxmo.multi.test",
                                    name: "Auxmo Multi", transport: kAudioDeviceTransportTypeAggregate)
        let multiRoute = MultiOutputRoute(deviceID: aggregate.id, uid: aggregate.uid,
                                          outputs: [harness.speaker, harness.headphone],
                                          mainOutputUID: harness.speaker.uid,
                                          previousOutputUID: harness.speaker.uid,
                                          sampleRate: 48_000)
        let confirmedMulti = ConfirmedOutputRoute(
            intent: .simultaneous([harness.speaker.uid, harness.headphone.uid]),
            output: aggregate,
            aggregate: multiRoute
        )
        let multiSnapshot = SystemAudioSnapshot(
            outputs: [harness.speaker, harness.headphone, harness.usb, aggregate],
            selectedID: aggregate.id,
            controls: [:]
        )

        func makeMultiWorld(storedRoute: AppAudioRoute) -> AudioEngineWorld {
            var mix = ApplicationMixState()
            mix.enable(outputUID: aggregate.uid)
            let row = ApplicationAudioRow(id: app.id, bundleID: app.bundleID, name: app.bundleID,
                                          applicationURL: nil, group: app, isRunningOutput: true)
            return AudioEngineWorld(
                excludedPID: 99_999,
                audioSnapshot: multiSnapshot,
                confirmedRoute: confirmedMulti,
                multiOutputRoute: multiRoute,
                configuredMemberUIDs: [harness.speaker.uid, harness.headphone.uid],
                applications: [row],
                mixStates: [app.id: mix],
                storedRoutes: ["bundle:\(app.bundleID)": storedRoute]
            )
        }

        // 先在 {speaker, headphone} 上稳定双端播放。
        coordinator.reconcile(makeMultiWorld(storedRoute: .allOutputs))
        harness.pumpSource(for: app.id, amplitude: 0.6, frames: 2_048)
        #expect(harness.pullSink(deviceID: harness.speaker.id, frames: 512).contains { abs($0) > 0.05 })
        #expect(harness.pullSink(deviceID: harness.headphone.id, frames: 512).contains { abs($0) > 0.05 })

        // 路由缩小为仅 headphone（排除 speaker）：即便 speaker 仍在多设备组里，也必须立刻切断，绝不能继续播放。
        coordinator.reconcile(makeMultiWorld(storedRoute: .custom(deviceUIDs: [harness.headphone.uid])))
        #expect(coordinator.outputSwitchEvents.last?.policy == .suspendImmediately)
        #expect(engine.sink(for: harness.speaker.uid)?.activeSourceIDs.isEmpty != false)
        let excludedSpeakerOutput = harness.pullSink(deviceID: harness.speaker.id, frames: 512)
        #expect(excludedSpeakerOutput.allSatisfy { $0 == 0 })
        try coordinator.shutdown()
        #expect(harness.liveCallbackCount == 0)
    }

    @Test func changingOneAppGainDuringBatchSwitchDoesNotSplitOrCancelBatch() throws {
        let harness = SwitchTransactionHarness()
        let (engine, coordinator) = harness.makeSystem()
        let app1 = AudioProcessGroup(id: "bundle:com.test.batch1", bundleID: "com.test.batch1",
                                     processIDs: [1013], objectIDs: [513])
        let app2 = AudioProcessGroup(id: "bundle:com.test.batch2", bundleID: "com.test.batch2",
                                     processIDs: [1014], objectIDs: [514])

        coordinator.reconcile(harness.makeWorld(groups: [app1, app2]))
        coordinator.authorizeUserOutputSwitch(.single(harness.headphone.uid), globalSafetyMute: false)
        harness.routing.request(.single(harness.headphone.uid), at: harness.clock)
        coordinator.reconcile(harness.makeWorld(groups: [app1, app2]))
        #expect(coordinator.hasPendingOutputSwitch)
        let generation = try #require(coordinator.outputSwitchEvents.last?.generation)

        // 批量切换等待期间单独调 app1 音量（reconcile(..., only: app1.id)）：不能取消或拆散整批事务。
        var world = harness.makeWorld(groups: [app1, app2])
        try world.mixStates[app1.id]?.setGain(0.35)
        coordinator.reconcile(world, only: app1.id)
        #expect(coordinator.hasPendingOutputSwitch)
        #expect(!coordinator.outputSwitchEvents.contains { $0.stage == .cancelled })
        let s1 = try #require(coordinator.sessions[app1.id] as? EngineApplicationSession)
        #expect(abs(s1.gain - 0.35) < 0.001)

        // 两个应用补齐本代帧 + headphone 回调后，在同一代事务内一起提交。
        harness.pumpSource(for: app1.id, amplitude: 0.5, frames: 1_024)
        harness.pumpSource(for: app2.id, amplitude: 0.5, frames: 1_024)
        _ = harness.pullSink(deviceID: harness.headphone.id, frames: 512)
        harness.advanceClock(by: 0.05)
        coordinator.reconcile(world)

        #expect(!coordinator.hasPendingOutputSwitch)
        #expect(coordinator.outputSwitchEvents.last?.generation == generation)
        #expect(coordinator.outputSwitchEvents.last?.stage == .commit)
        #expect(engine.sink(for: harness.headphone.uid)?.activeSourceIDs.count == 2)
        try coordinator.shutdown()
        #expect(harness.liveCallbackCount == 0)
    }

    @Test func processGroupChangeNeverBypassesFirstCallbackReadinessGate() throws {
        let harness = SwitchTransactionHarness()
        let (engine, coordinator) = harness.makeSystem()
        let initialGroup = AudioProcessGroup(id: "bundle:com.test.proc", bundleID: "com.test.proc",
                                             processIDs: [1015], objectIDs: [515])
        coordinator.reconcile(harness.makeWorld(groups: [initialGroup]))
        #expect(engine.sink(for: harness.speaker.uid)?.activeSourceIDs.count == 1)

        // 同一应用新增子进程（如浏览器新开渲染进程）：必须硬切断并进入切换事务等待首回调，绝不绕过门槛直接出声。
        let expandedGroup = AudioProcessGroup(id: "bundle:com.test.proc", bundleID: "com.test.proc",
                                              processIDs: [1015, 1016], objectIDs: [515, 516])
        let expandedWorld = harness.makeWorld(groups: [expandedGroup])
        coordinator.reconcile(expandedWorld)
        #expect(coordinator.hasPendingOutputSwitch)
        #expect(engine.sink(for: harness.speaker.uid)?.activeSourceIDs.isEmpty == true)
        #expect(coordinator.sessions[initialGroup.id]?.group.objectIDs == [515, 516])

        // 推送新代帧与真实输出回调后，事务提交恢复活跃。
        harness.pumpSource(for: initialGroup.id, amplitude: 0.5, frames: 1_024)
        let beforeCommit = harness.pullSink(deviceID: harness.speaker.id, frames: 512)
        #expect(beforeCommit.allSatisfy { $0 == 0 })
        harness.advanceClock(by: 0.05)
        coordinator.reconcile(expandedWorld)

        #expect(!coordinator.hasPendingOutputSwitch)
        #expect(coordinator.outputSwitchEvents.last?.stage == .commit)
        #expect(engine.sink(for: harness.speaker.uid)?.activeSourceIDs.count == 1)
        try coordinator.shutdown()
        #expect(harness.liveCallbackCount == 0)
    }

    @Test func lateFirstCallbackAfterDeadlineRollsBackInsteadOfCommitting() throws {
        let harness = SwitchTransactionHarness()
        let (engine, coordinator) = harness.makeSystem()
        let app = AudioProcessGroup(id: "bundle:com.test.late", bundleID: "com.test.late",
                                    processIDs: [1017], objectIDs: [517])
        coordinator.reconcile(harness.makeWorld(groups: [app]))
        harness.pumpSource(for: app.id, amplitude: 0.5, frames: 1_024)
        _ = harness.pullSink(deviceID: harness.speaker.id, frames: 512)

        coordinator.authorizeUserOutputSwitch(.single(harness.headphone.uid), globalSafetyMute: false)
        harness.routing.request(.single(harness.headphone.uid), at: harness.clock)
        coordinator.reconcile(harness.makeWorld(groups: [app]))
        #expect(coordinator.hasPendingOutputSwitch)

        // 先越过 1.0 秒截止时间，再到达迟到的本代帧与目标首回调：必须回滚，绝不允许提交过期代际。
        harness.advanceClock(by: 1.05)
        harness.pumpSource(for: app.id, amplitude: 0.5, frames: 1_024)
        let lateCandidate = harness.pullSink(deviceID: harness.headphone.id, frames: 512)
        #expect(lateCandidate.allSatisfy { $0 == 0 })
        coordinator.reconcile(harness.makeWorld(groups: [app]))

        #expect(!coordinator.hasPendingOutputSwitch)
        #expect(coordinator.outputSwitchEvents.last?.stage == .rollback)
        #expect(!coordinator.outputSwitchEvents.contains { $0.stage == .commit })
        #expect(engine.sink(for: harness.headphone.uid) == nil)
        #expect(harness.routing.state.confirmed?.output.uid == harness.speaker.uid)
        #expect(engine.sink(for: harness.speaker.uid)?.activeSourceIDs.count == 1)
        try coordinator.shutdown()
        #expect(harness.liveCallbackCount == 0)
    }

    @Test func globalSafetyMuteClosesRealtimeGateBeforeBlockingCandidateHALTeardown() throws {
        let harness = SwitchTransactionHarness()
        let (engine, coordinator) = harness.makeSystem()
        let app = AudioProcessGroup(id: "bundle:com.test.muteorder", bundleID: "com.test.muteorder",
                                    processIDs: [1018], objectIDs: [518])
        coordinator.reconcile(harness.makeWorld(groups: [app]))
        harness.pumpSource(for: app.id, amplitude: 0.8, frames: 4_096)
        #expect(harness.pullSink(deviceID: harness.speaker.id, frames: 512).contains { abs($0) > 0.1 })

        // 进入 speaker → headphone 切换准备期，speaker 仍在出声。
        coordinator.authorizeUserOutputSwitch(.single(harness.headphone.uid), globalSafetyMute: false)
        harness.routing.request(.single(harness.headphone.uid), at: harness.clock)
        coordinator.reconcile(harness.makeWorld(groups: [app]))
        #expect(coordinator.hasPendingOutputSwitch)

        // 在候选设备 headphone 执行 stopIO（模拟可能阻塞的 HAL 清理）瞬间抓取旧设备 speaker 的实时回调：
        // 静音门控必须已经先于 HAL 清理关闭，此时 speaker 输出必须全零。
        var sampledDuringTeardown: [Float]?
        harness.onSinkStopIO = { deviceID in
            if deviceID == harness.headphone.id {
                sampledDuringTeardown = harness.pullSink(deviceID: harness.speaker.id, frames: 512)
            }
        }
        var states: [String: ApplicationMixState] = [:]
        var mix = ApplicationMixState()
        mix.enable(outputUID: harness.speaker.uid)
        states[app.id] = mix
        coordinator.applySafetyMute(true, states: states, keepingMixing: [app.id])

        let samples = try #require(sampledDuringTeardown)
        #expect(!samples.isEmpty)
        #expect(samples.allSatisfy { $0 == 0 })
        #expect(engine.sink(for: harness.headphone.uid) == nil)
        try coordinator.shutdown()
        #expect(harness.liveCallbackCount == 0)
    }

    @Test func switchingDevicesDuringGlobalSafetyMuteDoesNotChurnCandidateSinks() throws {
        let harness = SwitchTransactionHarness()
        let (engine, coordinator) = harness.makeSystem()
        let app = AudioProcessGroup(id: "bundle:com.test.mutechurn", bundleID: "com.test.mutechurn",
                                    processIDs: [1019], objectIDs: [519])
        coordinator.reconcile(harness.makeWorld(groups: [app]))

        var states: [String: ApplicationMixState] = [:]
        var mix = ApplicationMixState()
        mix.enable(outputUID: harness.speaker.uid)
        states[app.id] = mix
        coordinator.applySafetyMute(true, states: states, keepingMixing: [app.id])

        // 全局静音期间切换到 headphone，连续多次刷新绝不能反复创建并销毁候选 Sink。
        harness.routing.request(.single(harness.headphone.uid), at: harness.clock)
        for _ in 0..<5 {
            coordinator.reconcile(harness.makeWorld(groups: [app], globalSafetyMute: true))
        }
        #expect(harness.sinkCreateCount(for: harness.headphone.id) == 0)
        #expect(!coordinator.hasPendingOutputSwitch)
        #expect(engine.sink(for: harness.headphone.uid) == nil)
        #expect(coordinator.sessions[app.id]?.isSuspendedForOutputChange == true)

        // 解除全局静音后才执行一次正常切换事务并完成提交。
        coordinator.applySafetyMute(false, states: states, keepingMixing: [app.id])
        coordinator.reconcile(harness.makeWorld(groups: [app], globalSafetyMute: false))
        #expect(harness.sinkCreateCount(for: harness.headphone.id) == 1)
        #expect(coordinator.hasPendingOutputSwitch)
        harness.pumpSource(for: app.id, amplitude: 0.5, frames: 1_024)
        _ = harness.pullSink(deviceID: harness.headphone.id, frames: 512)
        harness.advanceClock(by: 0.05)
        coordinator.reconcile(harness.makeWorld(groups: [app], globalSafetyMute: false))
        #expect(!coordinator.hasPendingOutputSwitch)
        #expect(engine.sink(for: harness.headphone.uid)?.activeSourceIDs.count == 1)
        try coordinator.shutdown()
        #expect(harness.liveCallbackCount == 0)
    }

    @Test func halValidationCrossingDeadlineRollsBackInsteadOfCommitting() throws {
        let harness = SwitchTransactionHarness()
        let (engine, coordinator) = harness.makeSystem()
        let app = AudioProcessGroup(id: "bundle:com.test.haldeadline", bundleID: "com.test.haldeadline",
                                    processIDs: [1020], objectIDs: [520])
        coordinator.reconcile(harness.makeWorld(groups: [app]))
        harness.pumpSource(for: app.id, amplitude: 0.5, frames: 1_024)
        _ = harness.pullSink(deviceID: harness.speaker.id, frames: 512)

        coordinator.authorizeUserOutputSwitch(.single(harness.headphone.uid), globalSafetyMute: false)
        harness.routing.request(.single(harness.headphone.uid), at: harness.clock)
        coordinator.reconcile(harness.makeWorld(groups: [app]))
        #expect(coordinator.hasPendingOutputSwitch)

        // 候选边数据与回调在截止前到达，但 HAL outputFormat 校验耗时把时钟推过 1.0 秒截止点：必须回滚不提交。
        harness.pumpSource(for: app.id, amplitude: 0.5, frames: 1_024)
        _ = harness.pullSink(deviceID: harness.headphone.id, frames: 512)
        harness.advanceClock(by: 0.98)
        harness.onSinkOutputFormat = { deviceID in
            if deviceID == harness.headphone.id {
                harness.advanceClock(by: 0.05)
            }
        }
        coordinator.reconcile(harness.makeWorld(groups: [app]))

        #expect(!coordinator.hasPendingOutputSwitch)
        #expect(coordinator.outputSwitchEvents.last?.stage == .rollback)
        #expect(!coordinator.outputSwitchEvents.contains { $0.stage == .commit })
        #expect(engine.sink(for: harness.headphone.uid) == nil)
        #expect(harness.routing.state.confirmed?.output.uid == harness.speaker.uid)
        #expect(engine.sink(for: harness.speaker.uid)?.activeSourceIDs.count == 1)
        try coordinator.shutdown()
        #expect(harness.liveCallbackCount == 0)
    }

    @Test func candidateTargetHandleRenumberCancelsOldHandleWithoutRevertingUserChoice() throws {
        let harness = SwitchTransactionHarness()
        let (engine, coordinator) = harness.makeSystem()
        let app = AudioProcessGroup(id: "bundle:com.test.candrenum", bundleID: "com.test.candrenum",
                                    processIDs: [1021], objectIDs: [521])
        coordinator.reconcile(harness.makeWorld(groups: [app]))
        harness.pumpSource(for: app.id, amplitude: 0.5, frames: 1_024)
        _ = harness.pullSink(deviceID: harness.speaker.id, frames: 512)

        // 用户主动切到 headphone(id: 12)，进入准备期。
        coordinator.authorizeUserOutputSwitch(.single(harness.headphone.uid), globalSafetyMute: false)
        harness.routing.request(.single(harness.headphone.uid), at: harness.clock)
        coordinator.reconcile(harness.makeWorld(groups: [app]))
        #expect(coordinator.hasPendingOutputSwitch)

        // 准备期间 headphone 蓝牙重连换了新句柄 id: 102（UID 不变，仍在线）：
        // 不能回滚覆盖用户选择回 speaker；应取消旧句柄候选并保留用户选择，在下一轮用新句柄 102 完成提交。
        let renumberedHeadphone = AudioOutput(id: 102, uid: harness.headphone.uid,
                                              name: harness.headphone.name,
                                              transport: kAudioDeviceTransportTypeBluetooth)
        harness.outputs = [harness.speaker, renumberedHeadphone, harness.usb]
        harness.selectedID = renumberedHeadphone.id
        harness.systemSelectedID = renumberedHeadphone.id
        harness.routing.observe(harness.snapshot(), at: harness.clock)
        coordinator.observePhysicalOutputs(harness.outputs)

        #expect(harness.routing.state.confirmed?.output.uid == harness.headphone.uid)
        #expect(harness.routing.state.confirmed?.output.id == 102)
        #expect(coordinator.outputSwitchEvents.last?.stage == .cancelled)
        #expect(!coordinator.outputSwitchEvents.contains { $0.stage == .rollback })
        #expect(engine.sink(for: harness.speaker.uid)?.activeSourceIDs.count == 1)

        // 下一轮 reconcile 用新句柄 102 重新准备，收到新句柄回调与本代帧后成功提交到 102。
        coordinator.reconcile(harness.makeWorld(groups: [app]))
        #expect(coordinator.hasPendingOutputSwitch)
        #expect(engine.sink(for: harness.headphone.uid)?.output.id == 102)
        harness.pumpSource(for: app.id, amplitude: 0.5, frames: 1_024)
        _ = harness.pullSink(deviceID: 102, frames: 512)
        harness.advanceClock(by: 0.05)
        coordinator.reconcile(harness.makeWorld(groups: [app]))

        #expect(!coordinator.hasPendingOutputSwitch)
        #expect(coordinator.outputSwitchEvents.last?.stage == .commit)
        #expect(engine.sink(for: harness.headphone.uid)?.output.id == 102)
        #expect(engine.sink(for: harness.headphone.uid)?.activeSourceIDs.count == 1)
        try coordinator.shutdown()
        #expect(harness.liveCallbackCount == 0)
    }

    @Test func continuousStartFailuresBackOffInsteadOfRebuildingCandidateEveryRefresh() throws {
        let harness = SwitchTransactionHarness()
        let (engine, coordinator) = harness.makeSystem()
        let app = AudioProcessGroup(id: "bundle:com.test.backoff", bundleID: "com.test.backoff",
                                    processIDs: [1022], objectIDs: [522])
        var latchedFailures: [String] = []
        coordinator.onEvent = { event in
            if case .failure(_, let message) = event { latchedFailures.append(message) }
        }

        coordinator.reconcile(harness.makeWorld(groups: [app]))
        // 外部被动切到持续 startIO 失败的 headphone（不可保留 speaker）。
        harness.routing.isUserSelectingOutput = { true }
        harness.selectedID = harness.headphone.id
        harness.systemSelectedID = harness.headphone.id
        harness.routing.observe(harness.snapshot(), at: harness.clock)
        harness.failSinkStartForDeviceID = harness.headphone.id

        // 连续 5 次短周期刷新（同一冷却窗口内）：只在第 1 次尝试创建，后续 4 次不再反复拆建候选 Sink。
        for _ in 0..<5 {
            coordinator.reconcile(harness.makeWorld(groups: [app]))
            harness.advanceClock(by: 0.05)
        }
        #expect(harness.sinkCreateCount(for: harness.headphone.id) == 1)
        #expect(engine.sink(for: harness.headphone.uid) == nil)
        #expect(latchedFailures.isEmpty)

        // 超过冷却期再持续失败满 3 次后明确锁存失败提示，不再无限静音重试。
        harness.advanceClock(by: 0.6)
        coordinator.reconcile(harness.makeWorld(groups: [app]))
        #expect(harness.sinkCreateCount(for: harness.headphone.id) == 2)
        harness.advanceClock(by: 1.1)
        coordinator.reconcile(harness.makeWorld(groups: [app]))
        #expect(harness.sinkCreateCount(for: harness.headphone.id) == 3)
        #expect(!latchedFailures.isEmpty)

        try coordinator.shutdown()
        #expect(harness.liveCallbackCount == 0)
    }

    @Test func wallClockRollbackDoesNotDelayOrExtendSwitchTimeout() throws {
        let harness = SwitchTransactionHarness()
        let (engine, coordinator) = harness.makeSystem(useSeparateMonotonicClock: true)
        let app = AudioProcessGroup(id: "bundle:com.test.clockrollback", bundleID: "com.test.clockrollback",
                                    processIDs: [1023], objectIDs: [523])
        coordinator.reconcile(harness.makeWorld(groups: [app]))

        coordinator.authorizeUserOutputSwitch(.single(harness.headphone.uid), globalSafetyMute: false)
        harness.routing.request(.single(harness.headphone.uid), at: harness.clock)
        coordinator.reconcile(harness.makeWorld(groups: [app]))
        #expect(coordinator.hasPendingOutputSwitch)

        // 系统墙钟被 NTP 回拨 1 小时，同时单调时钟推进 1.05 秒：切换必须按单调时钟准时超时回滚。
        harness.clock = harness.clock.addingTimeInterval(-3_600)
        harness.monotonicClock += 1.05
        coordinator.reconcile(harness.makeWorld(groups: [app]))

        #expect(!coordinator.hasPendingOutputSwitch)
        #expect(coordinator.outputSwitchEvents.last?.stage == .rollback)
        #expect(engine.sink(for: harness.headphone.uid) == nil)
        #expect(harness.routing.state.confirmed?.output.uid == harness.speaker.uid)
        try coordinator.shutdown()
        #expect(harness.liveCallbackCount == 0)
    }

    @Test func healthySiblingRefreshDoesNotClearFailingAppsRetryBackoff() throws {
        let harness = SwitchTransactionHarness()
        let (_, coordinator) = harness.makeSystem(useSeparateMonotonicClock: true)
        let failingApp = AudioProcessGroup(id: "bundle:com.test.fail-sibling", bundleID: "com.test.fail-sibling",
                                           processIDs: [601], objectIDs: [1601])
        let healthyApp = AudioProcessGroup(id: "bundle:com.test.healthy-sibling", bundleID: "com.test.healthy-sibling",
                                           processIDs: [602], objectIDs: [1602])
        let customRoutes: [String: AppAudioRoute] = [
            failingApp.id: .custom(deviceUIDs: [harness.headphone.uid]),
            healthyApp.id: .allOutputs
        ]

        func worldWithCustomRoute() -> AudioEngineWorld {
            let confirmed = harness.routing.state.confirmed
            var mixStates: [String: ApplicationMixState] = [:]
            let rows = [failingApp, healthyApp].map { group -> ApplicationAudioRow in
                var mix = ApplicationMixState()
                mix.enable(outputUID: confirmed?.output.uid ?? harness.speaker.uid)
                mixStates[group.id] = mix
                return ApplicationAudioRow(id: group.id, bundleID: group.bundleID, name: group.bundleID,
                                           applicationURL: nil, group: group, isRunningOutput: true)
            }
            return AudioEngineWorld(
                excludedPID: 99_999,
                routingPolicy: .independentPhysicalOutputs,
                audioSnapshot: harness.snapshot(),
                confirmedRoute: confirmed,
                routingBusy: harness.routing.state.phase.isBusy,
                routingFailed: harness.routing.state.phase == .failed,
                applications: rows,
                mixStates: mixStates,
                storedRoutes: customRoutes
            )
        }

        // 先让两个应用稳定启动在各自输出；然后把耳机 Sink 下线并设置启动持续失败。
        coordinator.reconcile(harness.makeWorld(groups: [failingApp, healthyApp]))
        harness.failSinkStartForDeviceID = harness.headphone.id

        // failingApp 切向持续启动失败的 headphone(12)，healthyApp 保持在 speaker(11) 正常刷新：
        // healthyApp 每次 applyImmediate 成功后调用 resetRouteWait(for: healthyApp.id)，绝不能清掉 failingApp 的退避窗口。
        coordinator.reconcile(worldWithCustomRoute())
        #expect(harness.sinkCreateCount(for: harness.headphone.id) == 1)

        for _ in 0..<5 {
            harness.monotonicClock += 0.05
            coordinator.reconcile(worldWithCustomRoute())
        }
        #expect(harness.sinkCreateCount(for: harness.headphone.id) == 1)

        try coordinator.shutdown()
        #expect(harness.liveCallbackCount == 0)
    }

    @Test func safetyMutedSinkRetiresDisconnectedSlotsWithoutExhaustingCapacity() throws {
        let harness = SwitchTransactionHarness()
        let (engine, coordinator) = harness.makeSystem()
        let resident = AudioProcessGroup(id: "bundle:com.test.resident", bundleID: "com.test.resident",
                                         processIDs: [701], objectIDs: [1701])

        // 常驻应用持有共享 Sink(speaker)，开启全局安全静音。
        coordinator.reconcile(harness.makeWorld(groups: [resident]))
        let residentSession = try #require(coordinator.sessions[resident.id] as? EngineApplicationSession)
        engine.setGlobalSafetyMuted(true)
        let sink = try #require(engine.sink(for: harness.speaker.uid))

        // 静音持续期间 70 个临时应用反复加入和离开（超过 64 槽上限）：
        // 每次静音回调必须保持全零，同时推进退场槽位退役回收，绝不能占满 64 槽导致后续挂接被拒。
        for index in 0..<70 {
            let transientID = "bundle:com.test.transient.\(index)"
            let ring = AudioBroadcastRingBuffer(capacityFrames: 4_096, sampleRate: 48_000)
            ring.setActive(true)
            var pcm = [Float](repeating: 0.7, count: 512 * 2)
            pcm.withUnsafeMutableBufferPointer { buf in
                ring.writeInterleaved(buf.baseAddress!, frames: 512, channels: 2)
            }
            try sink.attachSource(id: transientID, ring: ring)
            sink.detachSource(id: transientID)

            let rendered = harness.pullSink(deviceID: harness.speaker.id, frames: 256)
            #expect(rendered.allSatisfy { $0 == 0 })
        }

        #expect(sink.snapshot.fadingOutSourceIDs.isEmpty)
        #expect(sink.activeSourceIDs == [residentSession.sourceKey])

        try coordinator.shutdown()
        #expect(harness.liveCallbackCount == 0)
    }

    @Test func independentFailingTargetsPreserveSeparateRetryBackoffs() throws {
        let harness = SwitchTransactionHarness()
        let (_, coordinator) = harness.makeSystem(useSeparateMonotonicClock: true)
        let appA = AudioProcessGroup(id: "bundle:com.test.fail-a", bundleID: "com.test.fail-a",
                                     processIDs: [711], objectIDs: [1711])
        let appB = AudioProcessGroup(id: "bundle:com.test.fail-b", bundleID: "com.test.fail-b",
                                     processIDs: [712], objectIDs: [1712])
        let customRoutes: [String: AppAudioRoute] = [
            appA.id: .custom(deviceUIDs: [harness.headphone.uid]),
            appB.id: .custom(deviceUIDs: [harness.usb.uid])
        ]

        func worldForBoth() -> AudioEngineWorld {
            let confirmed = harness.routing.state.confirmed
            var mixStates: [String: ApplicationMixState] = [:]
            let rows = [appA, appB].map { group -> ApplicationAudioRow in
                var mix = ApplicationMixState()
                mix.enable(outputUID: confirmed?.output.uid ?? harness.speaker.uid)
                mixStates[group.id] = mix
                return ApplicationAudioRow(id: group.id, bundleID: group.bundleID, name: group.bundleID,
                                           applicationURL: nil, group: group, isRunningOutput: true)
            }
            return AudioEngineWorld(
                excludedPID: 99_999,
                routingPolicy: .independentPhysicalOutputs,
                audioSnapshot: harness.snapshot(),
                confirmedRoute: confirmed,
                routingBusy: harness.routing.state.phase.isBusy,
                routingFailed: harness.routing.state.phase == .failed,
                applications: rows,
                mixStates: mixStates,
                storedRoutes: customRoutes
            )
        }

        coordinator.reconcile(harness.makeWorld(groups: [appA, appB]))
        harness.failSinkStartDeviceIDs = [harness.headphone.id, harness.usb.id]

        // 两个应用分别切到不同的故障目标，在单调时钟不推进的前提下交替刷新 5 轮：
        // 各自的退避记录必须独立保存、互不覆盖，每个故障目标只尝试创建 1 次。
        for _ in 0..<5 {
            coordinator.reconcile(worldForBoth(), only: appA.id)
            coordinator.reconcile(worldForBoth(), only: appB.id)
        }

        #expect(harness.sinkCreateCount(for: harness.headphone.id) == 1)
        #expect(harness.sinkCreateCount(for: harness.usb.id) == 1)

        try coordinator.shutdown()
        #expect(harness.liveCallbackCount == 0)
    }
}

@MainActor
private final class SwitchTransactionHarness {
    let speaker = AudioOutput(id: 11, uid: "speaker", name: "Mac 扬声器", transport: kAudioDeviceTransportTypeBuiltIn)
    let headphone = AudioOutput(id: 12, uid: "headphone", name: "蓝牙耳机", transport: kAudioDeviceTransportTypeBluetooth)
    let usb = AudioOutput(id: 13, uid: "usb", name: "USB 声卡", transport: kAudioDeviceTransportTypeUSB)

    var outputs: [AudioOutput]
    var selectedID: AudioDeviceID
    var systemSelectedID: AudioDeviceID
    var clock = Date(timeIntervalSince1970: 10_000)
    var monotonicClock: TimeInterval = 500
    var captureReadError: AudioFailure?
    var captureSampleRate: Double = 48_000
    var validateOutputError: Error?
    var failSinkStartForDeviceID: AudioDeviceID?
    var failSinkStartDeviceIDs: Set<AudioDeviceID> = []
    var onSinkStopIO: ((AudioDeviceID) -> Void)?
    var onSinkOutputFormat: ((AudioDeviceID) -> Void)?
    var createdTaps = 0

    private var nextTapID: AudioObjectID = 1
    private var nextCaptureID: AudioDeviceID = 700
    private var appCaptureIDs: [String: AudioDeviceID] = [:]
    private var lastTapOwnerAppID: String?
    private var sourceCallbacks: [AudioDeviceID: (AudioDeviceIOProc, UnsafeMutableRawPointer)] = [:]
    private var sinkCallbacks: [AudioDeviceID: (AudioDeviceIOProc, UnsafeMutableRawPointer)] = [:]
    private var sinkCreateCounts: [AudioDeviceID: Int] = [:]
    private(set) var routing: OutputRoutingController!

    var liveSinkCallbackCount: Int { sinkCallbacks.count }
    var liveCallbackCount: Int { sourceCallbacks.count + sinkCallbacks.count }
    func sinkCreateCount(for deviceID: AudioDeviceID) -> Int { sinkCreateCounts[deviceID, default: 0] }

    init() {
        outputs = [speaker, headphone, usb]
        selectedID = speaker.id
        systemSelectedID = speaker.id
    }

    func advanceClock(by seconds: TimeInterval) {
        clock = clock.addingTimeInterval(seconds)
    }

    private func pcmFormat(sampleRate: Double) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
    }

    func snapshot() -> SystemAudioSnapshot {
        SystemAudioSnapshot(outputs: outputs, selectedID: selectedID, controls: [:])
    }

    func makeSystem(useSeparateMonotonicClock: Bool = false) -> (AuxmoAudioEngine, AudioSessionCoordinator) {
        let sourceHW = AudioSourceHardware(
            createTap: { _ in
                defer { self.nextTapID += 1 }
                self.createdTaps += 1
                return self.nextTapID
            },
            updateTap: { _, _ in },
            tapFormat: { _ in self.pcmFormat(sampleRate: self.captureSampleRate) },
            createCaptureAggregate: { _ in
                let id = self.nextCaptureID
                self.nextCaptureID += 1
                if let appID = self.lastTapOwnerAppID {
                    self.appCaptureIDs[appID] = id
                }
                return id
            },
            captureFormat: { _ in
                if let error = self.captureReadError { throw error }
                return self.pcmFormat(sampleRate: self.captureSampleRate)
            },
            createIO: { deviceID, proc, ctx in
                self.sourceCallbacks[deviceID] = (proc, ctx)
                return proc
            },
            startIO: { _, _ in noErr },
            stopIO: { _, _ in noErr },
            destroyIO: { deviceID, _ in self.sourceCallbacks.removeValue(forKey: deviceID); return noErr },
            destroyAggregate: { _ in noErr },
            destroyTap: { _ in noErr },
            deviceExists: { _ in false },
            tapExists: { _ in false },
            processRoutes: { _ in [] }
        )
        let sinkHW = AudioSinkHardware(
            outputFormat: { deviceID in
                self.onSinkOutputFormat?(deviceID)
                return self.pcmFormat(sampleRate: 48_000)
            },
            createIO: { deviceID, proc, ctx in
                self.sinkCreateCounts[deviceID, default: 0] += 1
                self.sinkCallbacks[deviceID] = (proc, ctx)
                return proc
            },
            startIO: { deviceID, _ in
                if self.failSinkStartForDeviceID == deviceID || self.failSinkStartDeviceIDs.contains(deviceID) {
                    return kAudioHardwareNotRunningError
                }
                return noErr
            },
            stopIO: { deviceID, _ in
                self.onSinkStopIO?(deviceID)
                return noErr
            },
            destroyIO: { deviceID, _ in self.sinkCallbacks.removeValue(forKey: deviceID); return noErr },
            deviceExists: { _ in false },
            validateOutput: { output in
                if let error = self.validateOutputError { throw error }
                if output.isAggregate { throw AudioFailure("不允许聚合作为物理 Sink") }
            }
        )
        let engine = AuxmoAudioEngine(sourceHardware: sourceHW, sinkHardware: sinkHW, excludedPID: 99_999)
        let routingHW = MultiOutputHardware(
            snapshot: { self.snapshot() },
            selectedSystemOutputID: { self.systemSelectedID },
            sampleRate: { _ in 48_000 },
            isAlive: { id in self.outputs.contains { $0.id == id } },
            configuration: { _ in throw AudioFailure("测试未创建聚合") },
            create: { _ in throw AudioFailure("测试未创建聚合") },
            select: { id in
                self.selectedID = id
                self.systemSelectedID = id
            },
            destroy: { _ in }
        )
        let router = OutputRoutingController(hardware: routingHW)
        router.observe(snapshot(), at: clock)
        self.routing = router
        let coordinator = AudioSessionCoordinator(
            engine: engine,
            routing: router,
            now: { self.clock },
            monotonicNow: useSeparateMonotonicClock ? { self.monotonicClock } : nil
        ) { group, output, route, mode in
            self.lastTapOwnerAppID = group.id
            return engine.makeSession(group: group, output: output, playbackRoute: route, mode: mode)
        }
        coordinator.observePhysicalOutputs(outputs)
        return (engine, coordinator)
    }

    func makeWorld(groups: [AudioProcessGroup], globalSafetyMute: Bool = false) -> AudioEngineWorld {
        let confirmed = routing.state.confirmed
        var mixStates: [String: ApplicationMixState] = [:]
        let rows = groups.map { group -> ApplicationAudioRow in
            var mix = ApplicationMixState()
            mix.enable(outputUID: confirmed?.output.uid ?? speaker.uid)
            mixStates[group.id] = mix
            return ApplicationAudioRow(id: group.id, bundleID: group.bundleID, name: group.bundleID,
                                       applicationURL: nil, group: group, isRunningOutput: true)
        }
        return AudioEngineWorld(
            excludedPID: 99_999,
            globalSafetyMute: globalSafetyMute,
            audioSnapshot: snapshot(),
            confirmedRoute: confirmed,
            routingBusy: routing.state.phase.isBusy,
            routingFailed: routing.state.phase == .failed,
            applications: rows,
            mixStates: mixStates
        )
    }

    func pumpSource(for appID: String, amplitude: Float, frames: Int) {
        guard let deviceID = appCaptureIDs[appID],
              let (proc, ctx) = sourceCallbacks[deviceID] else { return }
        let inputSamples = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
        let outputSamples = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
        inputSamples.initialize(repeating: amplitude, count: frames * 2)
        outputSamples.initialize(repeating: 0, count: frames * 2)
        defer { inputSamples.deallocate(); outputSamples.deallocate() }

        let inList = AudioBufferList.allocate(maximumBuffers: 1)
        let outList = AudioBufferList.allocate(maximumBuffers: 1)
        defer { inList.unsafeMutablePointer.deallocate(); outList.unsafeMutablePointer.deallocate() }
        inList[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: inputSamples)
        outList[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: outputSamples)
        var ts = AudioTimeStamp()
        _ = proc(deviceID, &ts, inList.unsafePointer, &ts, outList.unsafeMutablePointer, &ts, ctx)
    }

    func pullSink(deviceID: AudioDeviceID, frames: Int) -> [Float] {
        guard let (proc, ctx) = sinkCallbacks[deviceID] else { return [] }
        let inputSamples = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
        let outSamples = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
        inputSamples.initialize(repeating: 0, count: frames * 2)
        outSamples.initialize(repeating: 0, count: frames * 2)
        defer { inputSamples.deallocate(); outSamples.deallocate() }

        let inList = AudioBufferList.allocate(maximumBuffers: 1)
        let outList = AudioBufferList.allocate(maximumBuffers: 1)
        defer { inList.unsafeMutablePointer.deallocate(); outList.unsafeMutablePointer.deallocate() }
        inList[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: inputSamples)
        outList[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: outSamples)
        var ts = AudioTimeStamp()
        _ = proc(deviceID, &ts, inList.unsafePointer, &ts, outList.unsafeMutablePointer, &ts, ctx)
        return Array(UnsafeBufferPointer(start: outSamples, count: frames * 2))
    }
}
