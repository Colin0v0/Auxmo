import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

/// 物理输出设备的 HAL 边界；每台在线物理设备最多持有一个共享 Sink IOProc，不再为每个应用创建输出聚合。
@MainActor
public struct AudioSinkHardware {
    public var outputFormat: (AudioDeviceID) throws -> AudioStreamBasicDescription
    public var createIO: (AudioDeviceID, @escaping AudioDeviceIOProc, UnsafeMutableRawPointer) throws -> AudioDeviceIOProcID
    public var configureStreamUsage: (AudioDeviceID, AudioDeviceIOProcID) throws -> Void
    public var bufferFrameSize: (AudioDeviceID) throws -> UInt32
    public var startIO: (AudioDeviceID, AudioDeviceIOProcID) -> OSStatus
    public var stopIO: (AudioDeviceID, AudioDeviceIOProcID) -> OSStatus
    public var destroyIO: (AudioDeviceID, AudioDeviceIOProcID) -> OSStatus
    public var deviceExists: (AudioDeviceID) throws -> Bool
    public var validateOutput: (AudioOutput) throws -> Void

    public init(outputFormat: @escaping (AudioDeviceID) throws -> AudioStreamBasicDescription,
                createIO: @escaping (AudioDeviceID, @escaping AudioDeviceIOProc, UnsafeMutableRawPointer) throws -> AudioDeviceIOProcID,
                configureStreamUsage: @escaping (AudioDeviceID, AudioDeviceIOProcID) throws -> Void = { _, _ in },
                bufferFrameSize: @escaping (AudioDeviceID) throws -> UInt32 = { _ in 512 },
                startIO: @escaping (AudioDeviceID, AudioDeviceIOProcID) -> OSStatus,
                stopIO: @escaping (AudioDeviceID, AudioDeviceIOProcID) -> OSStatus,
                destroyIO: @escaping (AudioDeviceID, AudioDeviceIOProcID) -> OSStatus,
                deviceExists: @escaping (AudioDeviceID) throws -> Bool,
                validateOutput: @escaping (AudioOutput) throws -> Void) {
        self.outputFormat = outputFormat
        self.createIO = createIO
        self.configureStreamUsage = configureStreamUsage
        self.bufferFrameSize = bufferFrameSize
        self.startIO = startIO
        self.stopIO = stopIO
        self.destroyIO = destroyIO
        self.deviceExists = deviceExists
        self.validateOutput = validateOutput
    }

    public static var live: Self {
        Self(
            outputFormat: {
                try HAL.read($0, HAL.address(kAudioDevicePropertyStreamFormat,
                                             scope: kAudioDevicePropertyScopeOutput),
                             initial: AudioStreamBasicDescription())
            },
            createIO: { deviceID, callback, context in
                var ioProc: AudioDeviceIOProcID?
                try HAL.check(AudioDeviceCreateIOProcID(deviceID, callback, context, &ioProc), "注册物理输出回调")
                guard let ioProc else { throw AudioFailure("系统未返回输出回调句柄") }
                return ioProc
            },
            configureStreamUsage: { deviceID, ioProc in
                // 双工设备（USB 声卡、带麦耳机等）必须显式关闭所有输入流 usage，确保绝不激活麦克风或点亮系统橙点。
                let inputStreams = try HAL.ids(deviceID, HAL.address(kAudioDevicePropertyStreams,
                                                                     scope: kAudioDevicePropertyScopeInput))
                if !inputStreams.isEmpty {
                    let disableAllInputs = Array(repeating: false, count: inputStreams.count)
                    try AudioDeviceSink.applyStreamUsage(
                        deviceID: deviceID,
                        ioProc: ioProc,
                        scope: kAudioDevicePropertyScopeInput,
                        enabledStreams: disableAllInputs
                    )
                }
                // 多输出流设备只启用首个主输出流，与 `kAudioDevicePropertyStreamFormat` 描述的主输出保持一致。
                let outputStreams = try HAL.ids(deviceID, HAL.address(kAudioDevicePropertyStreams,
                                                                      scope: kAudioDevicePropertyScopeOutput))
                if outputStreams.count > 1 {
                    var primaryOnly = Array(repeating: false, count: outputStreams.count)
                    primaryOnly[0] = true
                    try AudioDeviceSink.applyStreamUsage(
                        deviceID: deviceID,
                        ioProc: ioProc,
                        scope: kAudioDevicePropertyScopeOutput,
                        enabledStreams: primaryOnly
                    )
                }
            },
            bufferFrameSize: { deviceID in
                (try? HAL.read(deviceID, HAL.address(kAudioDevicePropertyBufferFrameSize,
                                                     scope: kAudioDevicePropertyScopeOutput),
                               initial: UInt32(512))) ?? 512
            },
            startIO: AudioDeviceStart,
            stopIO: AudioDeviceStop,
            destroyIO: AudioDeviceDestroyIOProcID,
            deviceExists: HAL.deviceExists,
            validateOutput: { output in
                guard !output.isAggregate else {
                    throw AudioFailure("引擎输出端仅绑定真实物理设备，不嵌套聚合设备")
                }
                guard try !HAL.ids(output.id, HAL.address(kAudioDevicePropertyStreams,
                                                          scope: kAudioDevicePropertyScopeOutput)).isEmpty else {
                    throw AudioFailure("该物理设备没有可用的输出流")
                }
            }
        )
    }
}

/// 同代候选边共享提交门。每个槽在控制面持有引用，实时回调只借用裸指针。
final class SinkSwitchAuthorization {
    let committed = Atomic<Bool>(false)
}

/// 单个输入边槽位：由单个原子状态字通过 CAS 严格划分主线程写入/重连期、音频线程执行/退役期与回收期，彻底消除淡出退役竞态。
final class SinkEdgeSlot {
    enum State: UInt8 {
        case empty = 0
        case active = 1
        case disconnecting = 2
        case retired = 3
        case prepared = 4
        case cut = 5
    }

    let state = Atomic<UInt8>(State.empty.rawValue)
    var rawRing: UnsafeMutableRawPointer?
    var rawAuthorization: UnsafeMutableRawPointer?
    var preparationEpoch: UInt64 = 0
    var preparationFloor: UInt64 = 0
    var requiresSourceFrames = false
    let preparationReady = Atomic<Bool>(false)
    var reader: AudioSinkEdgeReader

    init(sampleRate: Double) {
        reader = AudioSinkEdgeReader(sinkSampleRate: sampleRate, initialGain: 0)
    }
}

/// 物理设备 Sink 的实时渲染上下文；预分配全部混音缓冲与边槽位，回调全程无锁无分配。
final class SinkRenderState {
    static let maxSlots = 64
    static let scratchChunkFrames = 4_096

    let sampleRate: Double
    let outputEnabled = Atomic<Bool>(true)
    let safetyMuted = Atomic<Bool>(false)
    let fault = Atomic<Bool>(false)
    let callbacks = Atomic<UInt64>(0)
    let safetyRevision = Atomic<UInt64>(0)
    let underrunCount = Atomic<UInt64>(0)
    let overrunCount = Atomic<UInt64>(0)
    let driftPPM = Atomic<Int32>(0)
    let targetFillFrames = Atomic<UInt32>(0)
    let peak = AudioPeakMailbox()
    let slots: [SinkEdgeSlot]

    private let leftScratch: UnsafeMutablePointer<Float>
    private let rightScratch: UnsafeMutablePointer<Float>
    private var limiterGain: Float = 1
    private let limiterReleaseStep: Float

    init(sampleRate: Double, initialBufferFrames: UInt32 = 512) {
        let validRate = (sampleRate.isFinite && sampleRate > 0) ? sampleRate : 48_000
        self.sampleRate = validRate
        self.limiterReleaseStep = Float(1 / max(1, validRate * 0.08))
        let initialTarget = AudioSinkEdgeReader.adaptiveTargetFill(
            frames: Int(max(64, initialBufferFrames)),
            nominalRatio: 1,
            sourceRate: validRate,
            capacityFrames: 16_384,
            backoffFrames: 0
        )
        self.targetFillFrames.store(UInt32(max(0, initialTarget)), ordering: .relaxed)
        self.slots = (0..<Self.maxSlots).map { _ in SinkEdgeSlot(sampleRate: validRate) }
        self.leftScratch = UnsafeMutablePointer<Float>.allocate(capacity: Self.scratchChunkFrames)
        self.rightScratch = UnsafeMutablePointer<Float>.allocate(capacity: Self.scratchChunkFrames)
        self.leftScratch.initialize(repeating: 0, count: Self.scratchChunkFrames)
        self.rightScratch.initialize(repeating: 0, count: Self.scratchChunkFrames)
    }

    deinit {
        leftScratch.deallocate()
        rightScratch.deallocate()
    }

    @inline(__always)
    func renderChunk(frames: Int, totalChannels: Int) -> (UnsafePointer<Float>, UnsafePointer<Float>, Float) {
        let byteCount = frames * MemoryLayout<Float>.size
        memset(leftScratch, 0, byteCount)
        memset(rightScratch, 0, byteCount)

        var totalUnderruns: UInt64 = 0
        var totalOverruns: UInt64 = 0
        var maxAbsDriftPPM: Int32 = 0
        var maxTargetFill: Int = 0

        for slot in slots {
            let slotState = slot.state.load(ordering: .acquiring)
            if slotState == SinkEdgeSlot.State.cut.rawValue {
                // 只有读线程确认不再使用该槽之后，控制面才允许归还引用。
                slot.state.store(SinkEdgeSlot.State.retired.rawValue, ordering: .releasing)
                continue
            }
            guard slotState == SinkEdgeSlot.State.active.rawValue
                    || slotState == SinkEdgeSlot.State.disconnecting.rawValue
                    || slotState == SinkEdgeSlot.State.prepared.rawValue,
                  let rawRing = slot.rawRing else { continue }
            let ring = Unmanaged<AudioBroadcastRingBuffer>.fromOpaque(rawRing).takeUnretainedValue()
            if slotState == SinkEdgeSlot.State.prepared.rawValue {
                guard let raw = slot.rawAuthorization else { continue }
                if !Unmanaged<SinkSwitchAuthorization>.fromOpaque(raw).takeUnretainedValue().committed.load(ordering: .acquiring) {
                    // 不消耗样本、不推进淡入、不碰混音总线，只证明当代数据足够下一块处理。
                    let rate = ring.sampleRate
                    let needed = UInt64(ceil(Double(frames) * rate / sampleRate * 1.005)) + 3
                    let seq = ring.publishedFrames
                    let enough = !slot.requiresSourceFrames || (needed <= UInt64(ring.capacityFrames / 2)
                        && seq >= slot.preparationFloor && seq - slot.preparationFloor >= needed)
                    let ready = ring.active.load(ordering: .acquiring)
                        && ring.epoch.load(ordering: .acquiring) == slot.preparationEpoch && enough
                    slot.preparationReady.store(ready, ordering: .releasing)
                    continue
                }
            }
            let disconnecting = slotState == SinkEdgeSlot.State.disconnecting.rawValue
            let finished = slot.reader.mixIntoBus(
                from: ring,
                leftBus: leftScratch,
                rightBus: rightScratch,
                frames: frames,
                sinkSampleRate: sampleRate,
                disconnecting: disconnecting
            )
            totalUnderruns &+= slot.reader.underrunCount
            totalOverruns &+= slot.reader.overrunCount
            if abs(slot.reader.lastDriftPPM) >= abs(maxAbsDriftPPM) {
                maxAbsDriftPPM = slot.reader.lastDriftPPM
            }
            maxTargetFill = max(maxTargetFill, slot.reader.lastTargetFillFrames)
            if disconnecting && finished {
                // 仅在仍处于 disconnecting 时才通过 CAS 迁移到 retired；若主线程已同步切回 active，绝不覆盖刚恢复的边。
                _ = slot.state.compareExchange(
                    expected: SinkEdgeSlot.State.disconnecting.rawValue,
                    desired: SinkEdgeSlot.State.retired.rawValue,
                    ordering: .acquiringAndReleasing
                )
            }
        }
        underrunCount.store(totalUnderruns, ordering: .relaxed)
        overrunCount.store(totalOverruns, ordering: .relaxed)
        driftPPM.store(maxAbsDriftPPM, ordering: .relaxed)
        if maxTargetFill > 0 {
            targetFillFrames.store(UInt32(min(Int(UInt32.max), maxTargetFill)), ordering: .relaxed)
        }

        var chunkPeak: Float = 0
        for frame in 0..<frames {
            var left = leftScratch[frame]
            var right = totalChannels > 1 ? rightScratch[frame] : left
            if totalChannels == 1 {
                left = (leftScratch[frame] + rightScratch[frame]) * 0.5
                right = left
            }
            let framePeak = max(abs(left), totalChannels > 1 ? abs(right) : 0)
            if framePeak > 0.98 {
                limiterGain = min(limiterGain, 0.98 / framePeak)
            } else {
                limiterGain = min(1, limiterGain + (1 - limiterGain) * limiterReleaseStep)
            }
            left *= limiterGain
            right *= limiterGain
            leftScratch[frame] = left
            rightScratch[frame] = right
            chunkPeak = max(chunkPeak, abs(left), totalChannels > 1 ? abs(right) : 0)
        }
        return (UnsafePointer(leftScratch), UnsafePointer(rightScratch), chunkPeak)
    }

    /// 全局安全静音期间输出缓冲已全零；无需读取或混合 PCM，但仍须通过 CAS 确认退役槽位以便主线程回收。
    @inline(__always)
    func retireSlotsWhileSafetyMuted() {
        for slot in slots {
            let slotState = slot.state.load(ordering: .acquiring)
            if slotState == SinkEdgeSlot.State.cut.rawValue {
                _ = slot.state.compareExchange(
                    expected: SinkEdgeSlot.State.cut.rawValue,
                    desired: SinkEdgeSlot.State.retired.rawValue,
                    ordering: .acquiringAndReleasing
                )
            } else if slotState == SinkEdgeSlot.State.disconnecting.rawValue {
                _ = slot.state.compareExchange(
                    expected: SinkEdgeSlot.State.disconnecting.rawValue,
                    desired: SinkEdgeSlot.State.retired.rawValue,
                    ordering: .acquiringAndReleasing
                )
            }
        }
    }
}

let auxmoSinkAudioCallback: AudioDeviceIOProc = { _, _, _, _, output, _, context in
    let outs = UnsafeMutableAudioBufferListPointer(output)
    for buffer in outs {
        if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
    }
    guard let context else { return noErr }
    let state = Unmanaged<SinkRenderState>.fromOpaque(context).takeUnretainedValue()
    guard state.outputEnabled.load(ordering: .acquiring) else { return noErr }
    if state.safetyMuted.load(ordering: .acquiring) {
        // 全局安全静音门控：缓冲开头已清零，直接返回确保下一次可控回调零残留输出；同时确认已退出或切断槽位退役。
        state.retireSlotsWhileSafetyMuted()
        state.peak.publish(0)
        state.callbacks.wrappingAdd(1, ordering: .releasing)
        return noErr
    }
    guard !outs.isEmpty else {
        state.fault.store(true, ordering: .relaxed)
        return noErr
    }

    var totalFrames: Int?
    var totalChannels = 0
    for buffer in outs {
        // 通过 IOProcStreamUsage 关闭的次输出流仍会保留在缓冲列表里，仅 mData 为 nil（或字节数为 0）；必须跳过而非终止主流渲染。
        guard buffer.mData != nil, buffer.mDataByteSize > 0 else { continue }
        guard buffer.mNumberChannels > 0,
              buffer.mDataByteSize % (4 * buffer.mNumberChannels) == 0 else {
            state.fault.store(true, ordering: .relaxed)
            return noErr
        }
        let count = Int(buffer.mDataByteSize / (4 * buffer.mNumberChannels))
        if let totalFrames, totalFrames != count {
            state.fault.store(true, ordering: .relaxed)
            return noErr
        }
        totalFrames = count
        totalChannels += Int(buffer.mNumberChannels)
    }
    guard let frames = totalFrames else {
        // 全部输出缓冲均暂为空指针时保持本次静音，不误报布局错误。
        return noErr
    }
    guard (1...32).contains(totalChannels) else {
        state.fault.store(true, ordering: .relaxed)
        return noErr
    }

    var offset = 0
    var maxPeak: Float = 0
    while offset < frames {
        let chunk = min(SinkRenderState.scratchChunkFrames, frames - offset)
        let revision = state.safetyRevision.load(ordering: .acquiring)
        let (leftPtr, rightPtr, chunkPeak) = state.renderChunk(frames: chunk, totalChannels: totalChannels)
        maxPeak = max(maxPeak, chunkPeak)

        var channelCursor = 0
        for buffer in outs {
            guard let rawData = buffer.mData, buffer.mDataByteSize > 0 else { continue }
            let destination = rawData.assumingMemoryBound(to: Float.self)
            let channels = Int(buffer.mNumberChannels)
            for ch in 0..<channels {
                let globalChannel = channelCursor + ch
                guard globalChannel < 2 else { continue }
                let sourceBus = globalChannel == 0 ? leftPtr : rightPtr
                for f in 0..<chunk {
                    destination[(offset + f) * channels + ch] = sourceBus[f]
                }
            }
            channelCursor += channels
        }
        // 安全撤销撞上正在混音的共享总线时，丢弃这一小块，不能提交已经混入旧边的样本。
        if !state.outputEnabled.load(ordering: .acquiring)
            || state.safetyMuted.load(ordering: .acquiring)
            || revision != state.safetyRevision.load(ordering: .acquiring) {
            for buffer in outs {
                guard let data = buffer.mData, buffer.mDataByteSize > 0 else { continue }
                let frameBytes = Int(buffer.mNumberChannels) * MemoryLayout<Float>.size
                memset(data.advanced(by: offset * frameBytes), 0, chunk * frameBytes)
            }
        }
        offset += chunk
    }

    state.peak.publish(maxPeak)
    state.callbacks.wrappingAdd(1, ordering: .releasing)
    return noErr
}

/// 单个物理输出设备的共享混音与限幅汇聚端。
@MainActor
public final class AudioDeviceSink {
    private final class Callback {
        let deviceID: AudioDeviceID
        let ioProc: AudioDeviceIOProcID
        let renderState: SinkRenderState
        let format: AudioStreamBasicDescription
        private var context: Unmanaged<SinkRenderState>?

        init(deviceID: AudioDeviceID,
             state: SinkRenderState,
             format: AudioStreamBasicDescription,
             createIO: (AudioDeviceID, @escaping AudioDeviceIOProc, UnsafeMutableRawPointer) throws -> AudioDeviceIOProcID) throws {
            self.deviceID = deviceID
            self.renderState = state
            self.format = format
            let context = Unmanaged.passRetained(state)
            do {
                ioProc = try createIO(deviceID, auxmoSinkAudioCallback, context.toOpaque())
            } catch {
                context.release()
                throw error
            }
            self.context = context
        }

        func releaseContextAndRetainedRings() {
            guard context != nil else { return }
            for slot in renderState.slots {
                if let raw = slot.rawRing {
                    Unmanaged<AudioBroadcastRingBuffer>.fromOpaque(raw).release()
                    slot.rawRing = nil
                }
                if let raw = slot.rawAuthorization {
                    Unmanaged<SinkSwitchAuthorization>.fromOpaque(raw).release()
                    slot.rawAuthorization = nil
                }
                slot.state.store(SinkEdgeSlot.State.empty.rawValue, ordering: .relaxed)
            }
            context?.release()
            context = nil
        }

        deinit {
            renderState.outputEnabled.store(false, ordering: .releasing)
        }
    }

    private enum Stage {
        case absent
        case registered(Callback)
        case running(Callback)
    }

    public private(set) var output: AudioOutput
    private let hardware: AudioSinkHardware
    private var stage: Stage = .absent
    /// 主线程侧的槽位到应用 ID 绑定表（实时线程不访问 String/Dictionary）。
    private var slotSourceIDs: [Int: String] = [:]

    public init(output: AudioOutput, hardware: AudioSinkHardware) {
        self.output = output
        self.hardware = hardware
    }

    /// 真实运行时入口在主 actor 内取得 HAL 适配器，避免默认参数跨 actor 读取 `.live`。
    public convenience init(output: AudioOutput) {
        self.init(output: output, hardware: .live)
    }

    private var callback: Callback? {
        switch stage {
        case .absent: return nil
        case .registered(let cb), .running(let cb): return cb
        }
    }

    var renderState: SinkRenderState? { callback?.renderState }
    public var activeFormat: AudioStreamBasicDescription? { callback?.format }
    public var isRunning: Bool { if case .running = stage { return true }; return false }
    public var isReleased: Bool { if case .absent = stage { return true }; return false }

    public var activeSourceIDs: [String] {
        guard let state = renderState else { return [] }
        return slotSourceIDs.compactMap { index, sourceID in
            let slot = state.slots[index]
            guard slot.state.load(ordering: .acquiring) == SinkEdgeSlot.State.active.rawValue else { return nil }
            return sourceID
        }.sorted()
    }

    public func hasActiveSource(id: String) -> Bool {
        guard let state = renderState else { return false }
        return slotSourceIDs.contains { index, sourceID in
            sourceID == id && state.slots[index].state.load(ordering: .acquiring) == SinkEdgeSlot.State.active.rawValue
        }
    }

    public var callbackCount: UInt64 {
        renderState?.callbacks.load(ordering: .acquiring) ?? 0
    }

    var hasPendingPreparations: Bool {
        guard let state = renderState else { return false }
        return slotSourceIDs.keys.contains {
            state.slots[$0].state.load(ordering: .acquiring) == SinkEdgeSlot.State.prepared.rawValue
        }
    }

    public var hasActiveOrFadingSources: Bool {
        reclaimRetiredSlots()
        return !slotSourceIDs.isEmpty
    }

    public var snapshot: AudioSinkResourceSnapshot {
        reclaimRetiredSlots()
        let stageValue: AudioSinkResourceSnapshot.Stage
        switch stage {
        case .absent: stageValue = .absent
        case .registered: stageValue = .registered
        case .running: stageValue = .running
        }
        var active: [String] = []
        var fading: [String] = []
        if let state = renderState {
            for (index, sourceID) in slotSourceIDs {
                let slotState = state.slots[index].state.load(ordering: .acquiring)
                if slotState == SinkEdgeSlot.State.disconnecting.rawValue {
                    fading.append(sourceID)
                } else if slotState == SinkEdgeSlot.State.active.rawValue {
                    active.append(sourceID)
                }
            }
        }
        let targetLatencyMs: Double?
        if let state = renderState, state.sampleRate > 0 {
            let targetFrames = state.targetFillFrames.load(ordering: .relaxed)
            targetLatencyMs = targetFrames > 0 ? (Double(targetFrames) / state.sampleRate) * 1_000 : nil
        } else {
            targetLatencyMs = nil
        }
        return AudioSinkResourceSnapshot(
            deviceID: output.id,
            uid: output.uid,
            name: output.name,
            stage: stageValue,
            sampleRate: callback?.format.mSampleRate,
            activeSourceIDs: active.sorted(),
            fadingOutSourceIDs: fading.sorted(),
            replayEnabled: renderState?.outputEnabled.load(ordering: .acquiring) == true,
            underrunCount: renderState?.underrunCount.load(ordering: .relaxed) ?? 0,
            overrunCount: renderState?.overrunCount.load(ordering: .relaxed) ?? 0,
            driftPPM: renderState?.driftPPM.load(ordering: .relaxed) ?? 0,
            targetLatencyMs: targetLatencyMs
        )
    }

    /// 物理输出侧支持 1~32 声道 32-bit 浮点线性输出（多声道专业声卡仅向主 L/R 声道输出，其余声道保持静音）。
    public static func validateOutputFormat(_ format: AudioStreamBasicDescription) throws {
        let flags = format.mFormatFlags
        let nonInterleaved = (flags & kAudioFormatFlagIsNonInterleaved) != 0
        let expectedBytesPerFrame = nonInterleaved ? 4 : 4 * format.mChannelsPerFrame
        let valid = format.mFormatID == kAudioFormatLinearPCM
            && format.mSampleRate.isFinite
            && format.mSampleRate > 0
            && (1...32).contains(format.mChannelsPerFrame)
            && format.mBitsPerChannel == 32
            && format.mFramesPerPacket == 1
            && format.mBytesPerFrame == expectedBytesPerFrame
            && format.mBytesPerPacket == expectedBytesPerFrame
            && (flags & kAudioFormatFlagIsFloat) != 0
            && (flags & kAudioFormatFlagIsPacked) != 0
            && (flags & kAudioFormatFlagIsBigEndian) == 0
        guard valid else {
            throw AudioFailure("暂不支持该物理输出设备的音频格式，未启动混音输出")
        }
    }

    /// 校验物理输出格式是否仍与启动时一致（支持 1~32 声道，避免专业多声道设备在健康检查时被 2 声道旧逻辑误杀）。
    public static func requireMatchingOutputFormat(captured: AudioStreamBasicDescription,
                                                   current: AudioStreamBasicDescription) throws {
        try validateOutputFormat(captured)
        try validateOutputFormat(current)
        let matches = captured.mSampleRate == current.mSampleRate
            && captured.mChannelsPerFrame == current.mChannelsPerFrame
            && captured.mFormatFlags == current.mFormatFlags
            && captured.mBytesPerFrame == current.mBytesPerFrame
            && captured.mBytesPerPacket == current.mBytesPerPacket
        guard matches else {
            throw ApplicationRoutePending(reason: .formatChange)
        }
    }

    /// 构造 Core Audio `AudioHardwareIOProcStreamUsage` 原始字节布局，供主线程配置与单元测试验证。
    public static func makeStreamUsageBytes(ioProc: AudioDeviceIOProcID,
                                            enabledStreams: [Bool]) -> [UInt8] {
        let streamCount = max(1, enabledStreams.count)
        let extraCount = max(0, streamCount - 1)
        let totalSize = MemoryLayout<AudioHardwareIOProcStreamUsage>.size
            + extraCount * MemoryLayout<UInt32>.size
        var bytes = [UInt8](repeating: 0, count: totalSize)
        bytes.withUnsafeMutableBytes { raw in
            let header = raw.baseAddress!.assumingMemoryBound(to: AudioHardwareIOProcStreamUsage.self)
            header.pointee.mIOProc = unsafeBitCast(ioProc, to: UnsafeMutableRawPointer.self)
            header.pointee.mNumberStreams = UInt32(enabledStreams.count)
            let flagsBase = raw.baseAddress!.advanced(
                by: MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!
            ).assumingMemoryBound(to: UInt32.self)
            for index in enabledStreams.indices {
                flagsBase[index] = enabledStreams[index] ? 1 : 0
            }
        }
        return bytes
    }

    static func applyStreamUsage(deviceID: AudioDeviceID,
                                 ioProc: AudioDeviceIOProcID,
                                 scope: AudioObjectPropertyScope,
                                 enabledStreams: [Bool]) throws {
        guard !enabledStreams.isEmpty else { return }
        var address = HAL.address(kAudioDevicePropertyIOProcStreamUsage, scope: scope)
        let payload = makeStreamUsageBytes(ioProc: ioProc, enabledStreams: enabledStreams)
        let status = payload.withUnsafeBytes { raw in
            AudioObjectSetPropertyData(deviceID, &address, 0, nil, UInt32(raw.count), raw.baseAddress!)
        }
        try HAL.check(status, scope == kAudioDevicePropertyScopeInput
                      ? "屏蔽双工设备输入流" : "绑定主输出流")
    }

    private func snapshotActiveSourceBindings() -> [(String, AudioBroadcastRingBuffer)] {
        guard let state = renderState else { return [] }
        var preserved: [(String, AudioBroadcastRingBuffer)] = []
        for (index, sourceID) in slotSourceIDs.sorted(by: { $0.key < $1.key }) {
            let slot = state.slots[index]
            guard slot.state.load(ordering: .acquiring) == SinkEdgeSlot.State.active.rawValue,
                  let raw = slot.rawRing else { continue }
            let ring = Unmanaged<AudioBroadcastRingBuffer>.fromOpaque(raw).takeUnretainedValue()
            preserved.append((sourceID, ring))
        }
        return preserved
    }

    public func startIfNeeded(updatedOutput: AudioOutput? = nil) throws {
        var preservedBindings: [(String, AudioBroadcastRingBuffer)] = []
        let targetOutput: AudioOutput
        if let updatedOutput, updatedOutput.uid == output.uid {
            targetOutput = updatedOutput
        } else {
            targetOutput = output
        }
        var needsRestart = false
        if let cb = callback {
            // 以实际持有的回调设备为准，而不是提前提交的新身份；registered 阶段也可能还持有旧句柄。
            needsRestart = cb.deviceID != targetOutput.id
            if !needsRestart {
                let currentFormat = try hardware.outputFormat(targetOutput.id)
                do {
                    try Self.requireMatchingOutputFormat(captured: cb.format, current: currentFormat)
                } catch let pending as ApplicationRoutePending where pending.reason == .formatChange {
                    needsRestart = true
                }
                if cb.renderState.fault.load(ordering: .relaxed) {
                    needsRestart = true
                }
                if isRunning, !cb.renderState.outputEnabled.load(ordering: .acquiring) {
                    needsRestart = true
                }
            }
        }
        if needsRestart {
            preservedBindings = snapshotActiveSourceBindings()
            // 停止或注销失败时仍保留旧身份与边，下一次必须继续清理旧回调，不能误判迁移成功。
            try stop()
        }
        output = targetOutput
        if isRunning { return }
        if case .registered(let existing) = stage {
            try hardware.configureStreamUsage(existing.deviceID, existing.ioProc)
            existing.renderState.outputEnabled.store(true, ordering: .releasing)
            try HAL.check(hardware.startIO(existing.deviceID, existing.ioProc), "启动物理输出回调")
            stage = .running(existing)
            for (sourceID, ring) in preservedBindings {
                try attachSource(id: sourceID, ring: ring)
            }
            return
        }
        try hardware.validateOutput(output)
        let format = try hardware.outputFormat(output.id)
        try Self.validateOutputFormat(format)
        let bufferFrames = (try? hardware.bufferFrameSize(output.id)) ?? 512
        let state = SinkRenderState(sampleRate: format.mSampleRate, initialBufferFrames: bufferFrames)
        let cb = try Callback(deviceID: output.id, state: state, format: format, createIO: hardware.createIO)
        stage = .registered(cb)
        do {
            try hardware.configureStreamUsage(output.id, cb.ioProc)
            try HAL.check(hardware.startIO(output.id, cb.ioProc), "启动物理输出回调")
            stage = .running(cb)
            for (sourceID, ring) in preservedBindings {
                try attachSource(id: sourceID, ring: ring)
            }
        } catch {
            do { try stop() }
            catch let cleanupError {
                throw AudioResourceFailures([error, cleanupError], operation: "启动物理输出设备")
            }
            throw error
        }
    }

    /// 挂载或更新某个 App Source 的环形缓冲输入边（20ms 淡入）。
    public func attachSource(id: String, ring: AudioBroadcastRingBuffer) throws {
        reclaimRetiredSlots()
        guard let state = renderState else {
            throw AudioFailure("物理输出尚未启动，无法接入应用音频流")
        }
        // 使用单原子状态字的 CAS 恢复淡出边；若实时线程已抢先将其标为 retired，则正常回收并分配新槽位，杜绝恢复后边消失竞态。
        for (index, existingID) in Array(slotSourceIDs) where existingID == id {
            let slot = state.slots[index]
            let currentState = slot.state.load(ordering: .acquiring)
            guard let raw = slot.rawRing else { continue }
            let currentRing = Unmanaged<AudioBroadcastRingBuffer>.fromOpaque(raw).takeUnretainedValue()
            if currentRing === ring {
                if currentState == SinkEdgeSlot.State.active.rawValue {
                    return
                }
                if currentState == SinkEdgeSlot.State.disconnecting.rawValue {
                    let (exchanged, _) = slot.state.compareExchange(
                        expected: SinkEdgeSlot.State.disconnecting.rawValue,
                        desired: SinkEdgeSlot.State.active.rawValue,
                        ordering: .acquiringAndReleasing
                    )
                    if exchanged { return }
                }
            } else if currentState == SinkEdgeSlot.State.active.rawValue {
                _ = slot.state.compareExchange(
                    expected: SinkEdgeSlot.State.active.rawValue,
                    desired: SinkEdgeSlot.State.disconnecting.rawValue,
                    ordering: .acquiringAndReleasing
                )
            }
        }
        reclaimRetiredSlots()

        guard let freeIndex = state.slots.indices.first(where: {
            slotSourceIDs[$0] == nil
                && state.slots[$0].state.load(ordering: .acquiring) == SinkEdgeSlot.State.empty.rawValue
        }) else {
            throw AudioFailure("物理输出混音槽位已满，无法接入更多应用流")
        }

        let slot = state.slots[freeIndex]
        slot.rawRing = Unmanaged.passRetained(ring).toOpaque()
        slot.reader.reset(sinkSampleRate: state.sampleRate, initialGain: 0)
        slotSourceIDs[freeIndex] = id
        slot.state.store(SinkEdgeSlot.State.active.rawValue, ordering: .releasing)
    }

    /// 准备中的槽与已播放槽隔离，永远不在提交前混入总线。
    struct PreparedSlot {
        let index: Int
        let stateID: ObjectIdentifier
        let baseline: UInt64
    }

    func prepareSource(id: String, ring: AudioBroadcastRingBuffer, authorization: SinkSwitchAuthorization,
                       requiresSourceFrames: Bool) throws -> PreparedSlot {
        reclaimRetiredSlots()
        guard let state = renderState, isRunning,
              let index = state.slots.indices.first(where: { slotSourceIDs[$0] == nil
                  && state.slots[$0].state.load(ordering: .acquiring) == SinkEdgeSlot.State.empty.rawValue }) else {
            throw AudioFailure("物理 Sink 尚未运行或没有可准备的混音槽位")
        }
        let slot = state.slots[index]
        slot.reader.reset(sinkSampleRate: state.sampleRate, initialGain: 0)
        slot.rawRing = Unmanaged.passRetained(ring).toOpaque()
        slot.rawAuthorization = Unmanaged.passRetained(authorization).toOpaque()
        slot.preparationEpoch = ring.epoch.load(ordering: .acquiring)
        slot.preparationFloor = ring.publishedFrames
        slot.requiresSourceFrames = requiresSourceFrames
        slot.preparationReady.store(false, ordering: .relaxed)
        slotSourceIDs[index] = id
        let baseline = callbackCount
        slot.state.store(SinkEdgeSlot.State.prepared.rawValue, ordering: .releasing)
        return PreparedSlot(index: index, stateID: ObjectIdentifier(state), baseline: baseline)
    }

    func preparedHasCallback(_ binding: PreparedSlot) -> Bool {
        guard let state = renderState, ObjectIdentifier(state) == binding.stateID, isRunning else { return false }
        return callbackCount != binding.baseline
    }

    func preparedIsReady(_ binding: PreparedSlot, ring: AudioBroadcastRingBuffer) -> Bool {
        guard let state = renderState, ObjectIdentifier(state) == binding.stateID, isRunning,
              state.outputEnabled.load(ordering: .acquiring), !state.fault.load(ordering: .acquiring),
              callbackCount != binding.baseline else { return false }
        let slot = state.slots[binding.index]
        return slot.state.load(ordering: .acquiring) == SinkEdgeSlot.State.prepared.rawValue
            && slot.preparationReady.load(ordering: .acquiring)
            && ring.epoch.load(ordering: .acquiring) == slot.preparationEpoch
            && ring.active.load(ordering: .acquiring)
    }

    func promotePrepared(_ binding: PreparedSlot) {
        guard let state = renderState, ObjectIdentifier(state) == binding.stateID else { return }
        state.slots[binding.index].state.store(SinkEdgeSlot.State.active.rawValue, ordering: .releasing)
    }

    func cancelPrepared(_ binding: PreparedSlot) {
        guard let state = renderState, ObjectIdentifier(state) == binding.stateID else { return }
        cut(state.slots[binding.index], in: state)
    }

    func cutSource(id: String) {
        guard let state = renderState else { return }
        for (index, current) in slotSourceIDs where current == id { cut(state.slots[index], in: state) }
    }

    /// 触发正在执行的共享总线丢弃当前未提交块（用于全局安全静音等即时止声场景）。
    func bumpSafetyRevision() {
        renderState?.safetyRevision.wrappingAdd(1, ordering: .releasing)
    }

    /// 全局安全静音硬门控：开启后立刻屏蔽物理输出回调，避免环形缓冲残余帧或捕获淡出尾音继续输出。
    func setSafetyMuted(_ muted: Bool) {
        guard let state = renderState else { return }
        state.safetyMuted.store(muted, ordering: .releasing)
        if muted {
            state.safetyRevision.wrappingAdd(1, ordering: .releasing)
        }
    }

    private func cut(_ slot: SinkEdgeSlot, in state: SinkRenderState) {
        var current = slot.state.load(ordering: .acquiring)
        while current == SinkEdgeSlot.State.active.rawValue || current == SinkEdgeSlot.State.disconnecting.rawValue
            || current == SinkEdgeSlot.State.prepared.rawValue {
            let result = slot.state.compareExchange(expected: current, desired: SinkEdgeSlot.State.cut.rawValue,
                                                     ordering: .acquiringAndReleasing)
            if result.exchanged {
                state.safetyRevision.wrappingAdd(1, ordering: .releasing)
                return
            }
            current = result.original
        }
    }

    /// 请求平滑断开某个 App Source 的输入边（由实时回调完成 20ms 淡出后再通过 CAS 标记退役）。
    public func detachSource(id: String) {
        reclaimRetiredSlots()
        guard let state = renderState else { return }
        for (index, existingID) in slotSourceIDs where existingID == id {
            let slot = state.slots[index]
            _ = slot.state.compareExchange(
                expected: SinkEdgeSlot.State.active.rawValue,
                desired: SinkEdgeSlot.State.disconnecting.rawValue,
                ordering: .acquiringAndReleasing
            )
        }
    }

    /// 回收已完成淡出的槽位，在主线程安全释放环形缓冲引用。
    public func reclaimRetiredSlots() {
        guard let state = renderState else {
            slotSourceIDs.removeAll()
            return
        }
        for (index, _) in Array(slotSourceIDs) {
            let slot = state.slots[index]
            if slot.state.load(ordering: .acquiring) == SinkEdgeSlot.State.retired.rawValue {
                if let raw = slot.rawRing {
                    Unmanaged<AudioBroadcastRingBuffer>.fromOpaque(raw).release()
                    slot.rawRing = nil
                }
                if let raw = slot.rawAuthorization {
                    Unmanaged<SinkSwitchAuthorization>.fromOpaque(raw).release()
                    slot.rawAuthorization = nil
                }
                slot.state.store(SinkEdgeSlot.State.empty.rawValue, ordering: .releasing)
                slotSourceIDs.removeValue(forKey: index)
            }
        }
    }

    public func checkHealth() throws {
        reclaimRetiredSlots()
        guard isRunning,
              let cb = callback,
              cb.renderState.outputEnabled.load(ordering: .acquiring) else {
            throw AudioFailure("物理输出未处于活动状态")
        }
        let actual = try hardware.outputFormat(cb.deviceID)
        try Self.requireMatchingOutputFormat(captured: cb.format, current: actual)
        if cb.renderState.fault.load(ordering: .relaxed) {
            throw AudioFailure("物理输出实时缓冲布局不匹配，已停止混音输出")
        }
    }

    public func silence() {
        renderState?.outputEnabled.store(false, ordering: .releasing)
    }

    public func stop() throws {
        silence()
        if case .running(let cb) = stage {
            try HAL.checkTeardown(hardware.stopIO(cb.deviceID, cb.ioProc), "停止物理输出回调",
                                  isObjectPresent: { try hardware.deviceExists(cb.deviceID) })
            stage = .registered(cb)
        }
        if case .registered(let cb) = stage {
            try HAL.checkTeardown(hardware.destroyIO(cb.deviceID, cb.ioProc), "释放物理输出回调",
                                  isObjectPresent: { try hardware.deviceExists(cb.deviceID) })
            cb.releaseContextAndRetainedRings()
            slotSourceIDs.removeAll()
            stage = .absent
        }
    }
}
