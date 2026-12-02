import AudioToolbox
import CoreAudio
import Foundation
import Testing
@testable import AuxmoCore

struct AuxmoAudioEngineTests {
    private let speaker = AudioOutput(id: 11, uid: "speaker", name: "Mac 扬声器", transport: kAudioDeviceTransportTypeBuiltIn)
    private let headphone = AudioOutput(id: 12, uid: "headphone", name: "蓝牙耳机", transport: kAudioDeviceTransportTypeBluetooth)
    private let usb = AudioOutput(id: 13, uid: "usb", name: "USB 声卡", transport: kAudioDeviceTransportTypeUSB)

    @Test func plannerCompilesNodesSinksAndCausalExplanations() throws {
        let aggregate = AudioOutput(id: 99, uid: "com.colin0v0.auxmo.multi.1", name: "Auxmo 多设备输出",
                                    transport: kAudioDeviceTransportTypeAggregate)
        let multiRoute = MultiOutputRoute(deviceID: 99, uid: aggregate.uid,
                                          outputs: [speaker, headphone, usb],
                                          mainOutputUID: speaker.uid,
                                          previousOutputUID: speaker.uid,
                                          sampleRate: 48_000)
        let confirmed = ConfirmedOutputRoute(
            intent: .simultaneous([speaker.uid, headphone.uid, usb.uid]),
            output: aggregate,
            aggregate: multiRoute
        )
        let snapshot = SystemAudioSnapshot(outputs: [speaker, headphone, usb, aggregate],
                                           selectedID: aggregate.id,
                                           controls: [:])

        let musicGroup = AudioProcessGroup(id: "bundle:test.music", bundleID: "test.music",
                                           processIDs: [101], objectIDs: [201])
        let browserGroup = AudioProcessGroup(id: "bundle:test.browser", bundleID: "test.browser",
                                             processIDs: [102], objectIDs: [202])
        let idleGroup = AudioProcessGroup(id: "bundle:test.podcast", bundleID: "test.podcast",
                                          processIDs: [103], objectIDs: [203])

        let musicRow = ApplicationAudioRow(id: musicGroup.id, bundleID: musicGroup.bundleID, name: "Music",
                                           applicationURL: nil, group: musicGroup, isRunningOutput: true)
        let browserRow = ApplicationAudioRow(id: browserGroup.id, bundleID: browserGroup.bundleID, name: "Browser",
                                             applicationURL: nil, group: browserGroup, isRunningOutput: true)
        let podcastRow = ApplicationAudioRow(id: idleGroup.id, bundleID: idleGroup.bundleID, name: "Podcast",
                                             applicationURL: nil, group: idleGroup, isRunningOutput: true)

        var musicMix = ApplicationMixState()
        try musicMix.setGain(0.6)
        musicMix.enable(outputUID: aggregate.uid)

        var musicEffect = AppAudioEffectSettings(enabled: true, preset: .bassBoost)
        musicEffect.spatial.selectMode(.room)
        musicEffect.dynamics = .light
        musicEffect.channel.balance = -0.25

        let world = AudioEngineWorld(
            excludedPID: 9999,
            captureAccess: .authorized,
            routeConfigurationAvailable: true,
            effectConfigurationAvailable: true,
            effectsEnabled: true,
            metersVisible: true,
            routingPolicy: .authorizedGroupOnly,
            audioSnapshot: snapshot,
            confirmedRoute: confirmed,
            multiOutputRoute: multiRoute,
            configuredMemberUIDs: [speaker.uid, headphone.uid, usb.uid],
            unavailableMemberUIDs: [usb.uid],
            applications: [musicRow, browserRow, podcastRow],
            mixStates: [musicRow.id: musicMix, browserRow.id: ApplicationMixState(), podcastRow.id: ApplicationMixState()],
            storedRoutes: [
                "bundle:test.music": .custom(deviceUIDs: [headphone.uid]),
                "bundle:test.podcast": .custom(deviceUIDs: [usb.uid])
            ],
            effectiveEffects: ["bundle:test.music": musicEffect]
        )

        let plan = AudioGraphPlanner.compile(world)

        let musicExplanation = try #require(plan.explanations[musicRow.id])
        #expect(musicExplanation.disposition == .routed)
        #expect(musicExplanation.rule == .customSelection)
        #expect(musicExplanation.activeSinkUIDs == [headphone.uid])
        #expect(musicExplanation.activeNodes == [
            .sourceTap, .gainMute, .equalizer, .spatial, .dynamics, .channel,
            .meterProbe, .routeCrossfade, .sinkSummingBus, .sinkSafetyLimiter
        ])

        // 仅打开电平观察的浏览器只建立只读计量源，不占用任何引擎输出 Sink。
        let browserExplanation = try #require(plan.explanations[browserRow.id])
        #expect(browserExplanation.disposition == .meteringOnly)
        #expect(browserExplanation.activeSinkUIDs == [speaker.uid, headphone.uid])
        #expect(browserExplanation.activeNodes == [.sourceTap, .meterProbe])

        // 唯一自定义目标 usb 当前不可用：保持静音等待，绝不扩流到扬声器或耳机。
        let podcastExplanation = try #require(plan.explanations[podcastRow.id])
        #expect(podcastExplanation.disposition == .pausedWaitingForDevices)
        #expect(podcastExplanation.activeSinkUIDs.isEmpty)
        #expect(podcastExplanation.unavailableSinkUIDs == [usb.uid])
        #expect(plan.sources[podcastRow.id]?.suspended == true)

        // 整个引擎计划只需要启动 headphone 这 1 台物理 Sink。
        #expect(Array(plan.sinks.keys) == [headphone.uid])
        #expect(plan.edges == [PlannedRouteEdge(sourceID: musicRow.id, sinkUID: headphone.uid)])
    }

    @Test func plannerSupportsIndependentPhysicalDeviceRoutingWithoutMultiOutputAggregate() {
        let snapshot = SystemAudioSnapshot(outputs: [speaker, headphone, usb],
                                           selectedID: speaker.id,
                                           controls: [:])
        let confirmed = ConfirmedOutputRoute(intent: .single(speaker.uid), output: speaker, aggregate: nil)
        let group = AudioProcessGroup(id: "bundle:test.player", bundleID: "test.player",
                                      processIDs: [200], objectIDs: [300])
        let row = ApplicationAudioRow(id: group.id, bundleID: group.bundleID, name: "Player",
                                      applicationURL: nil, group: group, isRunningOutput: true)

        let world = AudioEngineWorld(
            excludedPID: 9999,
            routingPolicy: .independentPhysicalOutputs,
            audioSnapshot: snapshot,
            confirmedRoute: confirmed,
            applications: [row],
            mixStates: [row.id: ApplicationMixState()],
            storedRoutes: ["bundle:test.player": .custom(deviceUIDs: [headphone.uid, usb.uid])]
        )
        let plan = AudioGraphPlanner.compile(world)
        #expect(plan.explanations[row.id]?.disposition == .routed)
        #expect(plan.explanations[row.id]?.activeSinkUIDs == [headphone.uid, usb.uid])
        #expect(Set(plan.sinks.keys) == Set([headphone.uid, usb.uid]))
    }

    @Test @MainActor func selfProcessIsExcludedToPreventFeedbackLoop() {
        let selfPID: Int32 = 4242
        let pureSelf = AudioProcessGroup(id: "self", bundleID: "com.colin0v0.auxmo.app",
                                         processIDs: [selfPID], objectIDs: [88])
        #expect(AudioGraphPlanner.sanitizeGroup(pureSelf, excludedPID: selfPID) == nil)
        #expect(throws: AudioFailure.self) {
            _ = try AudioAppSource.makeTapDescription(
                group: pureSelf, tapDeviceUID: "speaker", mode: .mixing, suspended: false, excludedPID: selfPID
            )
        }

        let mixed = AudioProcessGroup(id: "mixed", bundleID: "test.app",
                                      processIDs: [selfPID, 777], objectIDs: [88, 99])
        // processIDs 与 objectIDs 各自独立排序，无法安全按索引剔除单个对象；含自身 PID 时直接 fail-closed 拒绝捕获。
        #expect(AudioGraphPlanner.sanitizeGroup(mixed, excludedPID: selfPID) == nil)
    }

    @Test func ringBufferResamplesAcrossSampleRatesAndClockDriftWithoutUnderruns() {
        let ring = AudioBroadcastRingBuffer(capacityFrames: 16_384, sampleRate: 48_000)
        var reader44k = AudioSinkEdgeReader(sinkSampleRate: 44_100, initialGain: 1)
        var reader96k = AudioSinkEdgeReader(sinkSampleRate: 96_000, initialGain: 1)

        let sourceChunk = 480 // 10ms @ 48kHz
        let sink44Chunk = 442 // 模拟轻微正漂移（约 +2200 ppm）
        let sink96Chunk = 960 // 10ms @ 96kHz

        var phase: Double = 0
        var sourceSamples = [Float](repeating: 0, count: sourceChunk * 2)
        let bus44L = UnsafeMutablePointer<Float>.allocate(capacity: sink44Chunk)
        let bus44R = UnsafeMutablePointer<Float>.allocate(capacity: sink44Chunk)
        let bus96L = UnsafeMutablePointer<Float>.allocate(capacity: sink96Chunk)
        let bus96R = UnsafeMutablePointer<Float>.allocate(capacity: sink96Chunk)
        defer {
            bus44L.deallocate(); bus44R.deallocate()
            bus96L.deallocate(); bus96R.deallocate()
        }

        // 先预充 30ms 数据以覆盖双时钟缓冲水位。
        for _ in 0..<3 {
            for i in 0..<sourceChunk {
                let s = Float(sin(phase)) * 0.5
                phase += 2 * .pi * 440 / 48_000
                sourceSamples[i * 2] = s
                sourceSamples[i * 2 + 1] = -s
            }
            ring.writeInterleaved(sourceSamples, frames: sourceChunk, channels: 2)
        }

        var peak44: Float = 0
        var peak96: Float = 0
        for block in 0..<120 {
            for i in 0..<sourceChunk {
                let s = Float(sin(phase)) * 0.5
                phase += 2 * .pi * 440 / 48_000
                sourceSamples[i * 2] = s
                sourceSamples[i * 2 + 1] = -s
            }
            ring.writeInterleaved(sourceSamples, frames: sourceChunk, channels: 2)

            memset(bus44L, 0, sink44Chunk * 4)
            memset(bus44R, 0, sink44Chunk * 4)
            memset(bus96L, 0, sink96Chunk * 4)
            memset(bus96R, 0, sink96Chunk * 4)

            _ = reader44k.mixIntoBus(from: ring, leftBus: bus44L, rightBus: bus44R,
                                     frames: sink44Chunk, sinkSampleRate: 44_100, disconnecting: false)
            _ = reader96k.mixIntoBus(from: ring, leftBus: bus96L, rightBus: bus96R,
                                     frames: sink96Chunk, sinkSampleRate: 96_000, disconnecting: false)

            if block > 10 {
                for i in 0..<sink44Chunk {
                    #expect(bus44L[i].isFinite && bus44R[i].isFinite)
                    peak44 = max(peak44, abs(bus44L[i]))
                }
                for i in 0..<sink96Chunk {
                    #expect(bus96L[i].isFinite && bus96R[i].isFinite)
                    peak96 = max(peak96, abs(bus96L[i]))
                }
            }
        }

        #expect(peak44 > 0.45 && peak44 < 0.55)
        #expect(peak96 > 0.45 && peak96 < 0.55)
    }

    @Test @MainActor func multipleAppsShareOnePhysicalDeviceSinkAndMasterLimiterPreventsClipping() throws {
        let harness = EngineTestHarness()
        let engine = harness.makeEngine()

        let music = AudioProcessGroup(id: "bundle:music", bundleID: "music", processIDs: [10], objectIDs: [110])
        let browser = AudioProcessGroup(id: "bundle:browser", bundleID: "browser", processIDs: [11], objectIDs: [111])
        let game = AudioProcessGroup(id: "bundle:game", bundleID: "game", processIDs: [12], objectIDs: [112])

        let s1 = engine.makeSession(group: music, output: speaker, mode: .mixing)
        let s2 = engine.makeSession(group: browser, output: speaker, mode: .mixing)
        let s3 = engine.makeSession(group: game, output: speaker, mode: .mixing)

        try s1.setGain(0.9)
        try s2.setGain(0.9)
        try s3.setGain(0.9)
        try s1.start()
        try s2.start()
        try s3.start()

        // 三个独立应用混音到同一物理扬声器时，底层只注册并启动 1 个共享物理 Sink IOProc！
        #expect(harness.sinkCreatedDevices == [speaker.id])
        #expect(engine.activeSinkUIDs == [speaker.uid])
        #expect(engine.diagnosticSnapshot.activeSourceCount == 3)
        #expect(engine.diagnosticSnapshot.activeSinkCount == 1)
        #expect(engine.diagnosticSnapshot.activeEdgeCount == 3)

        // 连续驱动源捕获与共享物理 Sink 渲染：3 × 0.8 = 2.4，Master Limiter 必须将输出严格限制在 <= 0.98。
        for _ in 0..<8 {
            harness.pumpSource(tapID: 1, amplitude: 0.8, frames: 512)
            harness.pumpSource(tapID: 2, amplitude: 0.8, frames: 512)
            harness.pumpSource(tapID: 3, amplitude: 0.8, frames: 512)
        }
        var maxOutput: Float = 0
        for _ in 0..<6 {
            harness.pumpSource(tapID: 1, amplitude: 0.8, frames: 512)
            harness.pumpSource(tapID: 2, amplitude: 0.8, frames: 512)
            harness.pumpSource(tapID: 3, amplitude: 0.8, frames: 512)
            let rendered = harness.pullSink(deviceID: speaker.id, frames: 512)
            maxOutput = max(maxOutput, rendered.map { abs($0) }.max() ?? 0)
        }
        #expect(maxOutput > 0.5)
        #expect(maxOutput <= 0.9801)

        try engine.shutdown()
        #expect(engine.activeSinkUIDs.isEmpty)
        #expect(s1.isReleased && s2.isReleased && s3.isReleased)
    }

    @Test @MainActor func hotRouteSwitchCrossfadesSinksWithoutInterruptingSourceCapture() throws {
        let harness = EngineTestHarness()
        let engine = harness.makeEngine()
        let aggregate = AudioOutput(id: 99, uid: "com.colin0v0.auxmo.multi.hot", name: "Auxmo 多设备输出",
                                    transport: kAudioDeviceTransportTypeAggregate)
        let routeHeadphone = try ApplicationPlaybackRoute(
            output: aggregate,
            playbackOutputs: [headphone],
            groupOutputs: [speaker, headphone],
            mainOutputUID: speaker.uid
        )
        let routeSpeaker = try ApplicationPlaybackRoute(
            output: aggregate,
            playbackOutputs: [speaker],
            groupOutputs: [speaker, headphone],
            mainOutputUID: speaker.uid
        )
        let group = AudioProcessGroup(id: "bundle:music", bundleID: "music", processIDs: [10], objectIDs: [110])
        let session = engine.makeSession(group: group, output: aggregate, playbackRoute: routeHeadphone, mode: .mixing)
        try session.start()

        #expect(harness.createdTaps == 1)
        #expect(harness.stoppedSourceCaptures == 0)
        #expect(engine.activeSinkUIDs == [headphone.uid])

        for _ in 0..<6 { harness.pumpSource(tapID: 1, amplitude: 0.6, frames: 512) }
        _ = harness.pullSink(deviceID: headphone.id, frames: 512)

        // 热切换到扬声器：捕获源都是 speaker，Source IO 不停止、Tap 不销毁，耳机平滑淡出后自动回收！
        try session.switchOutput(to: aggregate, playbackRoute: routeSpeaker)
        #expect(harness.createdTaps == 1)
        #expect(harness.stoppedSourceCaptures == 0)
        #expect(Set(engine.activeSinkUIDs) == Set([headphone.uid, speaker.uid]))

        // 驱动耳机完成 20ms 淡出（48kHz 下约 960 帧），随后回收空闲 Sink。
        for _ in 0..<4 {
            harness.pumpSource(tapID: 1, amplitude: 0.6, frames: 512)
            _ = harness.pullSink(deviceID: headphone.id, frames: 512)
            _ = harness.pullSink(deviceID: speaker.id, frames: 512)
        }
        try engine.releaseIdleSinks()
        #expect(engine.activeSinkUIDs == [speaker.uid])

        try engine.shutdown()
    }

    @Test @MainActor func physicalOutputSwitchKeepsProcessCaptureRunning() throws {
        let harness = EngineTestHarness()
        let engine = harness.makeEngine()
        let group = AudioProcessGroup(id: "bundle:music", bundleID: "music", processIDs: [10], objectIDs: [110])
        let session = engine.makeSession(group: group, output: speaker, mode: .mixing)

        try session.start()
        #expect(harness.createdTaps == 1)
        #expect(engine.activeSinkUIDs == [speaker.uid])

        for _ in 0..<6 { harness.pumpSource(tapID: 1, amplitude: 0.6, frames: 512) }
        _ = harness.pullSink(deviceID: speaker.id, frames: 512)

        // 真实设备切换只替换 Sink 边，进程混音 Tap 与捕获 IO 保持连续。
        try session.switchOutput(to: headphone, playbackRoute: .single(headphone))
        #expect(harness.createdTaps == 1)
        #expect(harness.stoppedSourceCaptures == 0)
        #expect(Set(engine.activeSinkUIDs) == Set([speaker.uid, headphone.uid]))

        for _ in 0..<4 {
            harness.pumpSource(tapID: 1, amplitude: 0.6, frames: 512)
            _ = harness.pullSink(deviceID: speaker.id, frames: 512)
            _ = harness.pullSink(deviceID: headphone.id, frames: 512)
        }
        try engine.releaseIdleSinks()
        #expect(engine.activeSinkUIDs == [headphone.uid])

        try engine.shutdown()
    }

    @Test @MainActor func readOnlyMeteringNeverCreatesOutputSinks() throws {
        let harness = EngineTestHarness()
        let engine = harness.makeEngine()
        let group = AudioProcessGroup(id: "bundle:meter", bundleID: "meter", processIDs: [55], objectIDs: [155])
        let session = engine.makeSession(group: group, output: speaker, mode: .metering)
        try session.start()
        #expect(harness.sinkCreatedDevices.isEmpty)
        #expect(engine.activeSinkUIDs.isEmpty)

        harness.pumpSource(tapID: 1, amplitude: 0.42, frames: 256)
        let peak = try #require(session.consumePeak())
        #expect(abs(peak - 0.42) < 0.001)
        try session.stop()
        #expect(session.isReleased)
    }

    @Test func dynamicsBypassCrossfadesSmoothlyWithoutTwentyMillisecondStepPop() {
        var dsp = AppAudioEffectDSP(sampleRate: 48_000)
        var active = AppAudioEffectSettings(enabled: true)
        active.dynamics = .strong
        active.channel.swap = true
        dsp.beginBuffer(
            effectWord: AppAudioEffectParameterWord.pack(active),
            spatialWord: AppAudioSpatialParameterWord.pack(active),
            dynamicsWord: AppAudioDynamicsParameterWord.pack(active)
        )

        var previousLeft: Float = 0.6
        for _ in 0..<24_000 {
            _ = dsp.beginFrame()
            var pair = (left: dsp.processPrelimiter(0.6, channel: 0), right: dsp.processPrelimiter(0.2, channel: 1))
            dsp.processSpatial(&pair, channels: 2)
            dsp.processDynamics(&pair, channels: 2)
            let out = dsp.limitFrame(&pair, channels: 2)
            previousLeft = out.0
        }

        // 关闭音效：检查整个 30ms 过渡期逐帧跳变，绝不能在 20ms 结束点出现阶跃跳变。
        dsp.beginBuffer(
            effectWord: AppAudioEffectParameterWord.pack(.disabled),
            spatialWord: AppAudioSpatialParameterWord.pack(.disabled),
            dynamicsWord: AppAudioDynamicsParameterWord.pack(.disabled)
        )
        var maxStepJump: Float = 0
        for _ in 0..<1_500 {
            let outLeft: Float
            if dsp.beginFrame() {
                var pair = (left: dsp.processPrelimiter(0.6, channel: 0), right: dsp.processPrelimiter(0.2, channel: 1))
                dsp.processSpatial(&pair, channels: 2)
                dsp.processDynamics(&pair, channels: 2)
                outLeft = dsp.limitFrame(&pair, channels: 2).0
            } else {
                outLeft = 0.6
            }
            maxStepJump = max(maxStepJump, abs(outLeft - previousLeft))
            previousLeft = outLeft
        }
        #expect(maxStepJump < 0.01)
        #expect(abs(previousLeft - 0.6) < 0.0001)
    }

    @Test @MainActor func sinkStreamUsagePayloadDisablesDuplexInputsAndSelectsPrimaryOutputOnly() {
        let dummyProc: AudioDeviceIOProc = { _, _, _, _, _, _, _ in noErr }
        let inputDisableBytes = AudioDeviceSink.makeStreamUsageBytes(
            ioProc: dummyProc,
            enabledStreams: [false, false]
        )
        inputDisableBytes.withUnsafeBytes { raw in
            let header = raw.baseAddress!.assumingMemoryBound(to: AudioHardwareIOProcStreamUsage.self)
            #expect(header.pointee.mNumberStreams == 2)
            #expect(header.pointee.mIOProc == unsafeBitCast(dummyProc, to: UnsafeMutableRawPointer.self))
            let flags = raw.baseAddress!
                .advanced(by: MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!)
                .assumingMemoryBound(to: UInt32.self)
            #expect(flags[0] == 0)
            #expect(flags[1] == 0)
        }

        let primaryOutputBytes = AudioDeviceSink.makeStreamUsageBytes(
            ioProc: dummyProc,
            enabledStreams: [true, false, false]
        )
        primaryOutputBytes.withUnsafeBytes { raw in
            let header = raw.baseAddress!.assumingMemoryBound(to: AudioHardwareIOProcStreamUsage.self)
            #expect(header.pointee.mNumberStreams == 3)
            let flags = raw.baseAddress!
                .advanced(by: MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!)
                .assumingMemoryBound(to: UInt32.self)
            #expect(flags[0] == 1)
            #expect(flags[1] == 0)
            #expect(flags[2] == 0)
        }
    }

    @Test @MainActor func sinkConfiguresStreamUsageBeforeStartingIOAndCleansUpOnFailure() throws {
        var events: [String] = []
        let stereoFormat = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var failStreamUsage = false
        let hw = AudioSinkHardware(
            outputFormat: { _ in stereoFormat },
            createIO: { _, proc, _ in events.append("createIO"); return proc },
            configureStreamUsage: { _, _ in
                events.append("configureStreamUsage")
                if failStreamUsage { throw AudioFailure("注入：配置输入流屏蔽失败") }
            },
            bufferFrameSize: { _ in 128 },
            startIO: { _, _ in events.append("startIO"); return noErr },
            stopIO: { _, _ in events.append("stopIO"); return noErr },
            destroyIO: { _, _ in events.append("destroyIO"); return noErr },
            deviceExists: { _ in false },
            validateOutput: { _ in }
        )
        let dac = AudioOutput(id: 31, uid: "scarlett", name: "Scarlett 4i4", transport: kAudioDeviceTransportTypeUSB)
        let sink = AudioDeviceSink(output: dac, hardware: hw)
        try sink.startIfNeeded()
        #expect(events == ["createIO", "configureStreamUsage", "startIO"])
        #expect((sink.snapshot.targetLatencyMs ?? 100) < 8)
        try sink.stop()

        events.removeAll()
        failStreamUsage = true
        #expect(throws: AudioFailure.self) { try sink.startIfNeeded() }
        #expect(events == ["createIO", "configureStreamUsage", "destroyIO"])
        #expect(sink.isReleased)
    }

    @Test @MainActor func sinkRendersStereoIntoPrimaryChannelsOfFourChannelHardwareKeepingExtraChannelsSilent() throws {
        let format4ch = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 16,
            mFramesPerPacket: 1,
            mBytesPerFrame: 16,
            mChannelsPerFrame: 4,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        try AudioDeviceSink.validateOutputFormat(format4ch)

        var capturedProc: (AudioDeviceIOProc, UnsafeMutableRawPointer)?
        let hw = AudioSinkHardware(
            outputFormat: { _ in format4ch },
            createIO: { _, proc, ctx in capturedProc = (proc, ctx); return proc },
            startIO: { _, _ in noErr },
            stopIO: { _, _ in noErr },
            destroyIO: { _, _ in capturedProc = nil; return noErr },
            deviceExists: { _ in false },
            validateOutput: { _ in }
        )
        let iface = AudioOutput(id: 44, uid: "motu", name: "MOTU M4", transport: kAudioDeviceTransportTypeUSB)
        let sink = AudioDeviceSink(output: iface, hardware: hw)
        try sink.startIfNeeded()

        let ring = AudioBroadcastRingBuffer(capacityFrames: 8_192, sampleRate: 48_000)
        var stereo = [Float](repeating: 0, count: 2_048 * 2)
        for f in 0..<2_048 {
            stereo[f * 2] = 0.4
            stereo[f * 2 + 1] = -0.3
        }
        stereo.withUnsafeBufferPointer { ptr in
            ring.writeInterleaved(ptr.baseAddress!, frames: 2_048, channels: 2)
        }
        try sink.attachSource(id: "app", ring: ring)

        let (proc, ctx) = try #require(capturedProc)
        let frames = 1_024
        let inBuf = UnsafeMutablePointer<Float>.allocate(capacity: frames * 4)
        let outBuf = UnsafeMutablePointer<Float>.allocate(capacity: frames * 4)
        inBuf.initialize(repeating: 0, count: frames * 4)
        outBuf.initialize(repeating: 99, count: frames * 4)
        defer { inBuf.deallocate(); outBuf.deallocate() }
        let inList = AudioBufferList.allocate(maximumBuffers: 1)
        let outList = AudioBufferList.allocate(maximumBuffers: 1)
        defer { inList.unsafeMutablePointer.deallocate(); outList.unsafeMutablePointer.deallocate() }
        inList[0] = AudioBuffer(mNumberChannels: 4, mDataByteSize: UInt32(frames * 16), mData: inBuf)
        outList[0] = AudioBuffer(mNumberChannels: 4, mDataByteSize: UInt32(frames * 16), mData: outBuf)
        var ts = AudioTimeStamp()
        _ = proc(iface.id, &ts, inList.unsafePointer, &ts, outList.unsafeMutablePointer, &ts, ctx)

        let lastFrame = frames - 1
        #expect(abs(outBuf[lastFrame * 4 + 0] - 0.4) < 0.05)
        #expect(abs(outBuf[lastFrame * 4 + 1] - (-0.3)) < 0.05)
        #expect(outBuf[lastFrame * 4 + 2] == 0)
        #expect(outBuf[lastFrame * 4 + 3] == 0)
        try sink.stop()
    }

    @Test func adaptiveRingBufferTracksUnderrunAndWidensBackoffForJitterResilience() {
        let lowLatency128 = AudioSinkEdgeReader.adaptiveTargetFill(
            frames: 128, nominalRatio: 1, sourceRate: 48_000, capacityFrames: 16_384, backoffFrames: 0
        )
        let highQuantum512 = AudioSinkEdgeReader.adaptiveTargetFill(
            frames: 512, nominalRatio: 1, sourceRate: 48_000, capacityFrames: 16_384, backoffFrames: 0
        )
        #expect(lowLatency128 < highQuantum512)
        #expect(Double(lowLatency128) / 48_000.0 < 0.008)

        let ring = AudioBroadcastRingBuffer(capacityFrames: 4_096, sampleRate: 48_000)
        let initial = [Float](repeating: 0.25, count: 512 * 2)
        initial.withUnsafeBufferPointer { ring.writeInterleaved($0.baseAddress!, frames: 512, channels: 2) }

        var reader = AudioSinkEdgeReader(sinkSampleRate: 48_000, initialGain: 1)
        var left = [Float](repeating: 0, count: 512)
        var right = [Float](repeating: 0, count: 512)
        // 首次正常消费后，不再写入新帧，触发一次欠载统计与抖动余量自适应扩张。
        _ = reader.mixIntoBus(from: ring, leftBus: &left, rightBus: &right, frames: 256, sinkSampleRate: 48_000, disconnecting: false)
        let beforeTarget = reader.lastTargetFillFrames
        _ = reader.mixIntoBus(from: ring, leftBus: &left, rightBus: &right, frames: 512, sinkSampleRate: 48_000, disconnecting: false)
        #expect(reader.underrunCount == 1)
        _ = reader.mixIntoBus(from: ring, leftBus: &left, rightBus: &right, frames: 256, sinkSampleRate: 48_000, disconnecting: false)
        #expect(reader.lastTargetFillFrames > beforeTarget)
    }

    @Test @MainActor func engineAutomaticallyReclaimsIdleSinkShortlyAfterFadeOutCompletes() async throws {
        let harness = EngineTestHarness()
        let engine = harness.makeEngine(idleReclaimDelayNanoseconds: 5_000_000)
        let group = AudioProcessGroup(id: "bundle:com.test.music", bundleID: "com.test.music",
                                      processIDs: [1001], objectIDs: [501])
        let session = engine.makeSession(group: group, output: harness.speaker, mode: .mixing)
        try session.start()
        #expect(engine.activeSinkUIDs == ["speaker"])

        harness.pumpSource(tapID: 1, amplitude: 0.3, frames: 2_048)
        _ = harness.pullSink(deviceID: harness.speaker.id, frames: 512)

        // 停止会话后边进入 20ms 淡出；驱动回调完成淡出，引擎后台延迟任务应自动释放空闲物理 Sink。
        try session.stop()
        for _ in 0..<4 {
            _ = harness.pullSink(deviceID: harness.speaker.id, frames: 512)
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        #expect(engine.activeSinkUIDs.isEmpty)
        #expect(engine.sink(for: "speaker") == nil)
        try engine.shutdown()
    }

    @Test func graphPlanDiffComputesExactNodeAndEdgeTransitions() {
        let speaker = AudioOutput(id: 1, uid: "speaker", name: "扬声器", transport: kAudioDeviceTransportTypeBuiltIn)
        let headphone = AudioOutput(id: 2, uid: "headphone", name: "耳机", transport: kAudioDeviceTransportTypeBluetooth)
        let snapshot = SystemAudioSnapshot(outputs: [speaker, headphone], selectedID: speaker.id, controls: [:])
        let group = AudioProcessGroup(id: "bundle:com.test.music", bundleID: "com.test.music",
                                      processIDs: [101], objectIDs: [201])
        let app = ApplicationAudioRow(id: group.id, bundleID: group.bundleID, name: "Music",
                                      applicationURL: nil, group: group, isRunningOutput: true)
        var mix = ApplicationMixState()
        mix.enable(outputUID: speaker.uid)

        let worldA = AudioEngineWorld(
            excludedPID: 99_999,
            routingPolicy: .independentPhysicalOutputs,
            audioSnapshot: snapshot,
            confirmedRoute: ConfirmedOutputRoute(intent: .single(speaker.uid), output: speaker, aggregate: nil),
            applications: [app],
            mixStates: [app.id: mix],
            storedRoutes: [app.id: .custom(deviceUIDs: [speaker.uid])]
        )
        let worldB = AudioEngineWorld(
            excludedPID: 99_999,
            routingPolicy: .independentPhysicalOutputs,
            audioSnapshot: snapshot,
            confirmedRoute: ConfirmedOutputRoute(intent: .single(speaker.uid), output: speaker, aggregate: nil),
            applications: [app],
            mixStates: [app.id: mix],
            storedRoutes: [app.id: .custom(deviceUIDs: [headphone.uid])]
        )
        let planA = AudioGraphPlanner.compile(worldA)
        let planB = AudioGraphPlanner.compile(worldB)
        let diff = AudioGraphPlanDiff.compute(from: planA, to: planB)

        #expect(diff.addedSources.isEmpty)
        #expect(diff.removedSources.isEmpty)
        #expect(diff.updatedSources == [app.id])
        #expect(diff.addedSinks == [headphone.uid])
        #expect(diff.removedSinks == [speaker.uid])
        #expect(diff.addedEdges == [PlannedRouteEdge(sourceID: app.id, sinkUID: headphone.uid)])
        #expect(diff.removedEdges == [PlannedRouteEdge(sourceID: app.id, sinkUID: speaker.uid)])
    }

    @Test @MainActor func sinkSkipsDisabledSecondaryStreamsWithNilDataAndRendersPrimaryStream() throws {
        let format = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var capturedProc: (AudioDeviceIOProc, UnsafeMutableRawPointer)?
        let hw = AudioSinkHardware(
            outputFormat: { _ in format },
            createIO: { _, proc, ctx in capturedProc = (proc, ctx); return proc },
            startIO: { _, _ in noErr },
            stopIO: { _, _ in noErr },
            destroyIO: { _, _ in capturedProc = nil; return noErr },
            deviceExists: { _ in false },
            validateOutput: { _ in }
        )
        let dac = AudioOutput(id: 61, uid: "multi-stream-dac", name: "MultiStream DAC", transport: kAudioDeviceTransportTypeUSB)
        let sink = AudioDeviceSink(output: dac, hardware: hw)
        try sink.startIfNeeded()

        let ring = AudioBroadcastRingBuffer(capacityFrames: 8_192, sampleRate: 48_000)
        let samples = [Float](repeating: 0.45, count: 2_048 * 2)
        samples.withUnsafeBufferPointer { ring.writeInterleaved($0.baseAddress!, frames: 2_048, channels: 2) }
        try sink.attachSource(id: "app", ring: ring)

        let (proc, ctx) = try #require(capturedProc)
        let frames = 1_024
        let primaryOut = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
        primaryOut.initialize(repeating: 0, count: frames * 2)
        defer { primaryOut.deallocate() }
        let inList = AudioBufferList.allocate(maximumBuffers: 1)
        let outList = AudioBufferList.allocate(maximumBuffers: 2)
        defer { inList.unsafeMutablePointer.deallocate(); outList.unsafeMutablePointer.deallocate() }
        inList[0] = AudioBuffer(mNumberChannels: 0, mDataByteSize: 0, mData: nil)
        // 模拟 Core Audio 禁用次输出流：主流 mData 有效，次流保留在列表中但 mData == nil 且 mDataByteSize == 0。
        outList[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: primaryOut)
        outList[1] = AudioBuffer(mNumberChannels: 2, mDataByteSize: 0, mData: nil)

        var ts = AudioTimeStamp()
        _ = proc(dac.id, &ts, inList.unsafePointer, &ts, outList.unsafeMutablePointer, &ts, ctx)

        #expect(sink.callbackCount == 1)
        #expect(abs(primaryOut[(frames - 1) * 2]) > 0.3)
        try sink.checkHealth()
        try sink.stop()
    }

    @Test @MainActor func sinkCheckHealthAcceptsFourChannelHardwareAfterStart() throws {
        let format4ch = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 16,
            mFramesPerPacket: 1,
            mBytesPerFrame: 16,
            mChannelsPerFrame: 4,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let hw = AudioSinkHardware(
            outputFormat: { _ in format4ch },
            createIO: { _, proc, _ in proc },
            startIO: { _, _ in noErr },
            stopIO: { _, _ in noErr },
            destroyIO: { _, _ in noErr },
            deviceExists: { _ in false },
            validateOutput: { _ in }
        )
        let iface = AudioOutput(id: 62, uid: "scarlett-4i4", name: "Scarlett 4i4", transport: kAudioDeviceTransportTypeUSB)
        let sink = AudioDeviceSink(output: iface, hardware: hw)
        try sink.startIfNeeded()
        try sink.checkHealth()
        try sink.stop()
    }

    @Test func ringBufferDoesNotReplayStaleAudioAfterCaptureStopsSupplyingFrames() {
        let ring = AudioBroadcastRingBuffer(capacityFrames: 8_192, sampleRate: 48_000)
        let input = [Float](repeating: 0.5, count: 1_024 * 2)
        input.withUnsafeBufferPointer { ring.writeInterleaved($0.baseAddress!, frames: 1_024, channels: 2) }

        var reader = AudioSinkEdgeReader(sinkSampleRate: 48_000, initialGain: 1)
        var left = [Float](repeating: 0, count: 512)
        var right = [Float](repeating: 0, count: 512)

        // 前几次回调消费完这 1,024 帧并进入欠载衰减；此后不再写入任何新帧，连续读取超过 1 秒必须始终完全静音。
        for _ in 0..<4 {
            left.withUnsafeMutableBufferPointer { l in
                right.withUnsafeMutableBufferPointer { r in
                    memset(l.baseAddress!, 0, 512 * MemoryLayout<Float>.size)
                    memset(r.baseAddress!, 0, 512 * MemoryLayout<Float>.size)
                    _ = reader.mixIntoBus(from: ring, leftBus: l.baseAddress!, rightBus: r.baseAddress!,
                                          frames: 512, sinkSampleRate: 48_000, disconnecting: false)
                }
            }
        }
        let underrunsAfterStop = reader.underrunCount
        var peakAfterDrain: Float = 0
        for _ in 0..<100 {
            left.withUnsafeMutableBufferPointer { l in
                right.withUnsafeMutableBufferPointer { r in
                    memset(l.baseAddress!, 0, 512 * MemoryLayout<Float>.size)
                    memset(r.baseAddress!, 0, 512 * MemoryLayout<Float>.size)
                    _ = reader.mixIntoBus(from: ring, leftBus: l.baseAddress!, rightBus: r.baseAddress!,
                                          frames: 512, sinkSampleRate: 48_000, disconnecting: false)
                }
            }
            for s in left { peakAfterDrain = max(peakAfterDrain, abs(s)) }
            for s in right { peakAfterDrain = max(peakAfterDrain, abs(s)) }
        }
        #expect(peakAfterDrain == 0)
        #expect(reader.underrunCount == underrunsAfterStop)
    }

    @Test @MainActor func sinkAttachSourceAtomicStatePreventsRetireRaceOnRapidSwitchBack() throws {
        let harness = EngineTestHarness()
        let engine = harness.makeEngine()
        let group = AudioProcessGroup(id: "bundle:com.test.race", bundleID: "com.test.race",
                                      processIDs: [2001], objectIDs: [601])
        let session = engine.makeSession(group: group, output: harness.speaker, mode: .mixing)
        try session.start()
        harness.pumpSource(tapID: 1, amplitude: 0.5, frames: 2_048)
        _ = harness.pullSink(deviceID: harness.speaker.id, frames: 512)

        let sink = try #require(engine.sink(for: "speaker"))
        let ring = session.source.ringBuffer
        let sourceKey = try #require(sink.activeSourceIDs.first)

        // 触发淡出后，在实时线程退役前快速切回：CAS 将 disconnecting 切回 active，后续拉流与回收不会误删该边。
        sink.detachSource(id: sourceKey)
        try sink.attachSource(id: sourceKey, ring: ring)
        for _ in 0..<6 {
            harness.pumpSource(tapID: 1, amplitude: 0.5, frames: 512)
            _ = harness.pullSink(deviceID: harness.speaker.id, frames: 512)
        }
        sink.reclaimRetiredSlots()
        #expect(sink.hasActiveSource(id: sourceKey))
        #expect(sink.activeSourceIDs == [sourceKey])

        // 即使实时线程已抢先将旧槽退役，紧接着的 attachSource 也会安全分配新槽，不会静默丢失连接。
        sink.detachSource(id: sourceKey)
        for _ in 0..<6 {
            _ = harness.pullSink(deviceID: harness.speaker.id, frames: 512)
        }
        try sink.attachSource(id: sourceKey, ring: ring)
        sink.reclaimRetiredSlots()
        #expect(sink.hasActiveSource(id: sourceKey))
        try engine.shutdown()
    }

    @Test @MainActor func engineMigratesSinkOnSameUIDHandleRenumberAndStopsDisconnectedSinkWithoutCallbacks() throws {
        let harness = EngineTestHarness()
        let engine = harness.makeEngine()
        let group = AudioProcessGroup(id: "bundle:com.test.handle", bundleID: "com.test.handle",
                                      processIDs: [2002], objectIDs: [602])
        let session = engine.makeSession(group: group, output: harness.speaker, mode: .mixing)
        try session.start()
        #expect(engine.sink(for: "speaker")?.output.id == harness.speaker.id)

        // 同 UID 换新 HAL AudioDeviceID（模拟蓝牙/USB 重新枚举）：运行中 Sink 原地迁移且保留活跃边。
        let renumberedSpeaker = AudioOutput(id: 101, uid: "speaker", name: "Mac 扬声器", transport: kAudioDeviceTransportTypeBuiltIn)
        let coordinator = harness.makeCoordinator(engine: engine)
        let inventory = [renumberedSpeaker, harness.headphone, harness.usb]
        engine.updatePhysicalOutputs(inventory)
        #expect(engine.sink(for: "speaker")?.output.id == harness.speaker.id)
        coordinator.observePhysicalOutputs(inventory)
        #expect(engine.sink(for: "speaker")?.output.id == 101)
        #expect(engine.sink(for: "speaker")?.activeSourceIDs.count == 1)

        // 没有后续回调时，设备清单不销毁资源，协调器推进离线清理。
        let remaining = [harness.headphone, harness.usb]
        engine.updatePhysicalOutputs(remaining)
        #expect(engine.sink(for: "speaker") != nil)
        coordinator.observePhysicalOutputs(remaining)
        #expect(engine.sink(for: "speaker") == nil)
        try engine.shutdown()
    }

    @Test func monoSpatialDSPAdvancesChannelZeroOncePerFrameAndPlannerHandlesDuplicateUIDs() {
        var spatial = AppAudioSpatialDSP(sampleRate: 48_000)
        spatial.beginBuffer(word: AppAudioSpatialParameterWord.pack(
            AppAudioEffectSettings(enabled: true, spatial: AppAudioSpatialSettings(mode: .room, intensity: 0.6))
        ))
        let out = spatial.processFrame(left: 0.5, right: 0.0, channels: 1)
        #expect(out.0.isFinite)
        #expect(out.1 == 0)

        let dupA = AudioOutput(id: 1, uid: "dup-uid", name: "USB A", transport: kAudioDeviceTransportTypeUSB)
        let dupB = AudioOutput(id: 2, uid: "dup-uid", name: "USB B", transport: kAudioDeviceTransportTypeUSB)
        let snapshot = SystemAudioSnapshot(outputs: [dupA, dupB], selectedID: 2, controls: [:])
        let world = AudioEngineWorld(
            excludedPID: 99_999,
            audioSnapshot: snapshot,
            confirmedRoute: ConfirmedOutputRoute(intent: .single("dup-uid"), output: dupB, aggregate: nil)
        )
        let plan = AudioGraphPlanner.compile(world)
        #expect(plan.explanations.isEmpty)
    }

    @Test func nonFiniteMessagePackDoubleReturnsNilIntInsteadOfTrapping() {
        #expect(MessagePackValue.double(.nan).intValue == nil)
        #expect(MessagePackValue.double(.infinity).intValue == nil)
        #expect(MessagePackValue.double(-.infinity).intValue == nil)
        #expect(MessagePackValue.double(42).intValue == 42)
    }

    @Test func headphoneConnectionGuardSkipsStaleBadObjectsAndInputOnlySiblingHandles() throws {
        // ID 1 是刚销毁的无关残留对象（!obj），ID 2 是同一耳机的 HFP 输入句柄，ID 3 是真实 A2DP 蓝牙输出句柄。
        try HeadphoneConnectionGuard.check(
            "airpods",
            deviceIDs: [1, 2, 3],
            readUID: { id in
                if id == 1 { throw AudioFailure("残留对象", status: HAL.badObjectStatus) }
                return "airpods"
            },
            isConnectedBluetoothOutput: { id in id == 3 }
        )
    }

    @Test @MainActor func coordinatorExecutesPlannerDirectivesWithoutUI() throws {
        let harness = EngineTestHarness()
        let engine = harness.makeEngine()
        let coordinator = harness.makeCoordinator(engine: engine)
        let group = AudioProcessGroup(id: "bundle:test.coordinator", bundleID: "test.coordinator",
                                      processIDs: [3000], objectIDs: [700])
        var world = harness.makeWorld(group: group)
        coordinator.reconcile(world)
        let session = try #require(coordinator.sessions[group.id])
        let target = try #require(coordinator.plan.sources[group.id])
        #expect(coordinator.plan.sessionDirectives[group.id] == .apply(target))
        #expect(session.playbackRoute == target.playbackRoute)
        #expect(coordinator.plan.edges.map(\.sinkUID) == engine.activeSinkUIDs)

        // 不可信快照应生成明确的静音保持指令，而不是把没有边误作释放 Tap。
        world.existingSessionModes = [group.id: .mixing]
        world.audioSnapshot = nil
        coordinator.reconcile(world)
        #expect(coordinator.plan.sessionDirectives[group.id] == .preserveMuted)
        #expect(coordinator.sessions[group.id] === session)
        #expect(session.isSuspendedForOutputChange)
        #expect(harness.createdTaps == 1)

        world = harness.makeWorld(group: group)
        world.existingSessionModes = [group.id: .mixing]
        coordinator.reconcile(world)
        #expect(coordinator.sessions[group.id] === session)
        // Phase 2：未收到目标设备真实回调与本代帧前，候选边保持静音准备，绝不提前提交。
        #expect(coordinator.hasPendingOutputSwitch)
        #expect(!session.isActive)
        harness.pumpSource(tapID: 1, amplitude: 0.4, frames: 1_024)
        _ = harness.pullSink(deviceID: harness.speaker.id, frames: 512)
        coordinator.reconcile(world)
        #expect(!coordinator.hasPendingOutputSwitch)
        #expect(session.isActive)
        #expect(harness.createdTaps == 1)
        try coordinator.shutdown()
        #expect(coordinator.sessions.isEmpty)
        #expect(harness.liveCallbackCount == 0)
    }

    @Test @MainActor func coordinatorRetainsOnlyUnreleasedResourcesAfterFailedStartup() throws {
        let harness = EngineTestHarness()
        let engine = harness.makeEngine()
        let coordinator = harness.makeCoordinator(engine: engine)
        let group = AudioProcessGroup(id: "bundle:test.failure", bundleID: "test.failure",
                                      processIDs: [3003], objectIDs: [703])
        let world = harness.makeWorld(group: group)
        harness.validateOutputError = AudioFailure("校验失败")
        for _ in 0..<100 { coordinator.reconcile(world) }
        #expect(coordinator.sessions.isEmpty)
        #expect(engine.registeredSessionCount == 0)
        #expect(harness.liveCallbackCount == 0)

        // Sink 启动失败必须释放回调，但保留防外放的静音 Tap；注销失败时不能把它藏起来。
        harness.validateOutputError = nil
        harness.failSinkStartForDeviceID = harness.speaker.id
        coordinator.reconcile(world)
        let session = try #require(coordinator.sessions[group.id])
        #expect(session.isSuspendedForOutputChange)
        #expect(harness.liveCallbackCount == 0)
        harness.failTapDestroy = true
        #expect(throws: AudioResourceFailures.self) { try coordinator.shutdown() }
        #expect(coordinator.sessions[group.id] === session)
        #expect(coordinator.cleanupErrors[group.id] != nil)
        harness.failTapDestroy = false
        try coordinator.shutdown()
        #expect(coordinator.sessions.isEmpty)
        #expect(coordinator.cleanupErrors.isEmpty)
        #expect(engine.registeredSessionCount == 0)
    }

    @Test @MainActor func startFailureOnOutputValidationDoesNotLeakSessionsOrRetainMemory() throws {
        let harness = EngineTestHarness()
        harness.validateOutputError = AudioFailure("模拟输出设备校验失败")
        let engine = harness.makeEngine()
        let group = AudioProcessGroup(id: "bundle:com.test.leak", bundleID: "com.test.leak",
                                      processIDs: [3001], objectIDs: [701])
        var weakRefs: [() -> EngineApplicationSession?] = []
        for _ in 0..<100 {
            do {
                let session = engine.makeSession(group: group, output: harness.speaker, mode: .mixing)
                weakRefs.append { [weak session] in session }
                #expect(throws: AudioFailure.self) { try session.start() }
            }
        }
        // 启动失败后引擎不能继续强引用已释放会话，且对象本身应已被 ARC 回收。
        #expect(engine.registeredSessionCount == 0)
        #expect(engine.diagnosticSnapshot.activeSourceCount == 0)
        #expect(weakRefs.allSatisfy { $0() == nil })
        try engine.shutdown()
    }

    @Test @MainActor func transientSinkMigrationFailureAllowsRebindWithoutLatchingPermanentError() throws {
        let harness = EngineTestHarness()
        let engine = harness.makeEngine()
        let group = AudioProcessGroup(id: "bundle:com.test.transient-sink", bundleID: "com.test.transient-sink",
                                      processIDs: [3002], objectIDs: [702])
        let session = engine.makeSession(group: group, output: harness.speaker, mode: .mixing)
        try session.start()
        #expect(!session.needsOutputRebind(for: .single(harness.speaker)))

        // 模拟同 UID 换新句柄瞬间 startIO 短暂失败：旧 Sink 被清理且无法当场重连。
        let renumbered = AudioOutput(id: 101, uid: "speaker", name: "Mac 扬声器", transport: kAudioDeviceTransportTypeBuiltIn)
        harness.failSinkStartForDeviceID = 101
        let coordinator = harness.makeCoordinator(engine: engine)
        coordinator.observePhysicalOutputs([renumbered, harness.headphone, harness.usb])
        #expect(engine.sink(for: "speaker") == nil)
        #expect(session.needsOutputRebind(for: .single(renumbered)))
        // 直接检查健康状态应返回可重试的 ApplicationRoutePending，不能抛不可恢复的 AudioFailure。
        #expect(throws: ApplicationRoutePending.self) { try session.checkHealth(expectingAudio: false) }

        // 硬件就绪后通过 switchOutput 立即重绑恢复。
        harness.failSinkStartForDeviceID = nil
        try session.switchOutput(to: renumbered, playbackRoute: .single(renumbered))
        #expect(!session.needsOutputRebind(for: .single(renumbered)))
        #expect(engine.sink(for: "speaker")?.output.id == 101)
        try session.checkHealth(expectingAudio: false)
        try engine.shutdown()
    }
}

@MainActor
private final class EngineTestHarness {
    let speaker = AudioOutput(id: 11, uid: "speaker", name: "Mac 扬声器", transport: kAudioDeviceTransportTypeBuiltIn)
    let headphone = AudioOutput(id: 12, uid: "headphone", name: "蓝牙耳机", transport: kAudioDeviceTransportTypeBluetooth)
    let usb = AudioOutput(id: 13, uid: "usb", name: "USB 声卡", transport: kAudioDeviceTransportTypeUSB)
    let format = AudioStreamBasicDescription(
        mSampleRate: 48_000,
        mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        mBytesPerPacket: 8,
        mFramesPerPacket: 1,
        mBytesPerFrame: 8,
        mChannelsPerFrame: 2,
        mBitsPerChannel: 32,
        mReserved: 0
    )

    var createdTaps = 0
    var stoppedSourceCaptures = 0
    var sinkCreatedDevices: [AudioDeviceID] = []
    var validateOutputError: Error?
    var failSinkStartForDeviceID: AudioDeviceID?
    var failTapDestroy = false
    var liveCallbackCount: Int { sourceCallbacks.count + sinkCallbacks.count }

    private var nextTapID: AudioObjectID = 1
    private var nextCaptureAggID: AudioDeviceID = 500
    private var tapToCaptureDevice: [AudioObjectID: AudioDeviceID] = [:]
    private var lastTappedID: AudioObjectID = 0
    private var sourceCallbacks: [AudioDeviceID: (AudioDeviceIOProc, UnsafeMutableRawPointer)] = [:]
    private var sinkCallbacks: [AudioDeviceID: (AudioDeviceIOProc, UnsafeMutableRawPointer)] = [:]

    func makeEngine(idleReclaimDelayNanoseconds: UInt64 = 50_000_000) -> AuxmoAudioEngine {
        let sourceHW = AudioSourceHardware(
            createTap: { _ in
                let id = self.nextTapID
                self.nextTapID += 1
                self.createdTaps += 1
                self.lastTappedID = id
                return id
            },
            updateTap: { _, _ in },
            tapFormat: { _ in self.format },
            createCaptureAggregate: { _ in
                let id = self.nextCaptureAggID
                self.nextCaptureAggID += 1
                self.tapToCaptureDevice[self.lastTappedID] = id
                return id
            },
            captureFormat: { _ in self.format },
            createIO: { deviceID, proc, ctx in
                self.sourceCallbacks[deviceID] = (proc, ctx)
                return proc
            },
            startIO: { _, _ in noErr },
            stopIO: { _, _ in self.stoppedSourceCaptures += 1; return noErr },
            destroyIO: { deviceID, _ in self.sourceCallbacks.removeValue(forKey: deviceID); return noErr },
            destroyAggregate: { _ in noErr },
            destroyTap: { _ in self.failTapDestroy ? kAudioHardwareIllegalOperationError : noErr },
            deviceExists: { _ in false },
            tapExists: { _ in false },
            processRoutes: { _ in [] }
        )

        let sinkHW = AudioSinkHardware(
            outputFormat: { _ in self.format },
            createIO: { deviceID, proc, ctx in
                self.sinkCreatedDevices.append(deviceID)
                self.sinkCallbacks[deviceID] = (proc, ctx)
                return proc
            },
            startIO: { deviceID, _ in
                if self.failSinkStartForDeviceID == deviceID { return kAudioHardwareNotRunningError }
                return noErr
            },
            stopIO: { _, _ in noErr },
            destroyIO: { deviceID, _ in self.sinkCallbacks.removeValue(forKey: deviceID); return noErr },
            deviceExists: { _ in false },
            validateOutput: { output in
                if let error = self.validateOutputError { throw error }
                if output.isAggregate { throw AudioFailure("不允许聚合作为物理 Sink") }
            }
        )

        let engine = AuxmoAudioEngine(
            sourceHardware: sourceHW,
            sinkHardware: sinkHW,
            excludedPID: 99_999,
            idleReclaimDelayNanoseconds: idleReclaimDelayNanoseconds
        )
        engine.updatePhysicalOutputs([speaker, headphone, usb])
        return engine
    }

    func makeWorld(group: AudioProcessGroup) -> AudioEngineWorld {
        var mix = ApplicationMixState()
        mix.enable(outputUID: speaker.uid)
        let row = ApplicationAudioRow(id: group.id, bundleID: group.bundleID, name: "Player",
                                      applicationURL: nil, group: group, isRunningOutput: true)
        return AudioEngineWorld(excludedPID: 99_999,
            audioSnapshot: SystemAudioSnapshot(outputs: [speaker], selectedID: speaker.id, controls: [:]),
            confirmedRoute: ConfirmedOutputRoute(intent: .single(speaker.uid), output: speaker, aggregate: nil),
            applications: [row], mixStates: [row.id: mix])
    }

    func makeCoordinator(engine: AuxmoAudioEngine) -> AudioSessionCoordinator {
        let hardware = MultiOutputHardware(
            snapshot: { SystemAudioSnapshot(outputs: [self.speaker], selectedID: self.speaker.id, controls: [:]) },
            selectedSystemOutputID: { self.speaker.id }, sampleRate: { _ in 48_000 }, isAlive: { _ in true },
            configuration: { _ in throw AudioFailure("夹具没有公共组合") },
            create: { _ in throw AudioFailure("夹具不创建公共组合") },
            select: { _ in }, destroy: { _ in })
        return AudioSessionCoordinator(engine: engine, routing: OutputRoutingController(hardware: hardware), now: Date.init) {
            engine.makeSession(group: $0, output: $1, playbackRoute: $2, mode: $3)
        }
    }

    func pumpSource(tapID: AudioObjectID, amplitude: Float, frames: Int) {
        guard let deviceID = tapToCaptureDevice[tapID],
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
