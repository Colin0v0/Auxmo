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

/// 单个输入边槽位：由状态原子字严格划分主线程写入期、音频线程执行期和主线程回收期。
final class SinkEdgeSlot {
    enum State: UInt8 {
        case empty = 0
        case active = 1
        case retired = 2
    }

    let state = Atomic<UInt8>(State.empty.rawValue)
    let disconnecting = Atomic<Bool>(false)
    var rawRing: UnsafeMutableRawPointer?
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
    let fault = Atomic<Bool>(false)
    let callbacks = Atomic<UInt64>(0)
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
            guard slot.state.load(ordering: .acquiring) == SinkEdgeSlot.State.active.rawValue,
                  let rawRing = slot.rawRing else {
                continue
            }
            let ring = Unmanaged<AudioBroadcastRingBuffer>.fromOpaque(rawRing).takeUnretainedValue()
            let disconnecting = slot.disconnecting.load(ordering: .acquiring)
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
            if finished {
                slot.state.store(SinkEdgeSlot.State.retired.rawValue, ordering: .releasing)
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
}

let auxmoSinkAudioCallback: AudioDeviceIOProc = { _, _, _, _, output, _, context in
    let outs = UnsafeMutableAudioBufferListPointer(output)
    for buffer in outs {
        if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
    }
    guard let context else { return noErr }
    let state = Unmanaged<SinkRenderState>.fromOpaque(context).takeUnretainedValue()
    guard state.outputEnabled.load(ordering: .acquiring) else { return noErr }
    guard !outs.isEmpty else {
        state.fault.store(true, ordering: .relaxed)
        return noErr
    }

    var totalFrames: Int?
    var totalChannels = 0
    for buffer in outs {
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
        guard buffer.mData != nil else { return noErr }
    }
    guard let frames = totalFrames, (1...32).contains(totalChannels) else {
        state.fault.store(true, ordering: .relaxed)
        return noErr
    }

    var offset = 0
    var maxPeak: Float = 0
    while offset < frames {
        let chunk = min(SinkRenderState.scratchChunkFrames, frames - offset)
        let (leftPtr, rightPtr, chunkPeak) = state.renderChunk(frames: chunk, totalChannels: totalChannels)
        maxPeak = max(maxPeak, chunkPeak)

        var channelCursor = 0
        for buffer in outs {
            let destination = buffer.mData!.assumingMemoryBound(to: Float.self)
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
        offset += chunk
    }

    state.peak.publish(maxPeak)
    state.callbacks.wrappingAdd(1, ordering: .relaxed)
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
                slot.state.store(SinkEdgeSlot.State.empty.rawValue, ordering: .relaxed)
                slot.disconnecting.store(false, ordering: .relaxed)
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
            guard slot.state.load(ordering: .acquiring) == SinkEdgeSlot.State.active.rawValue,
                  !slot.disconnecting.load(ordering: .acquiring) else { return nil }
            return sourceID
        }.sorted()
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
                let slot = state.slots[index]
                guard slot.state.load(ordering: .acquiring) == SinkEdgeSlot.State.active.rawValue else { continue }
                if slot.disconnecting.load(ordering: .acquiring) {
                    fading.append(sourceID)
                } else {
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
        let valid = format.mFormatID == kAudioFormatLinearPCM
            && format.mSampleRate.isFinite
            && format.mSampleRate > 0
            && (1...32).contains(format.mChannelsPerFrame)
            && format.mBitsPerChannel == 32
            && (flags & kAudioFormatFlagIsFloat) != 0
            && (flags & kAudioFormatFlagIsBigEndian) == 0
        guard valid else {
            throw AudioFailure("暂不支持该物理输出设备的音频格式，未启动混音输出")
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

    public func startIfNeeded(updatedOutput: AudioOutput? = nil) throws {
        if let updatedOutput, updatedOutput.uid == output.uid {
            if !isReleased, updatedOutput.id != output.id {
                try stop()
            }
            output = updatedOutput
        }
        if isRunning { return }
        if case .registered(let existing) = stage {
            existing.renderState.outputEnabled.store(true, ordering: .releasing)
            try HAL.check(hardware.startIO(existing.deviceID, existing.ioProc), "启动物理输出回调")
            stage = .running(existing)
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
        // 若该 Source 同一实例仍在活跃或正在淡出，若是同一个环形缓冲可直接恢复淡入；若换了新缓冲则旧槽继续淡出、另开新槽交叉淡化。
        for (index, existingID) in slotSourceIDs where existingID == id {
            let slot = state.slots[index]
            if slot.state.load(ordering: .acquiring) == SinkEdgeSlot.State.active.rawValue,
               let raw = slot.rawRing {
                let currentRing = Unmanaged<AudioBroadcastRingBuffer>.fromOpaque(raw).takeUnretainedValue()
                if currentRing === ring {
                    slot.disconnecting.store(false, ordering: .releasing)
                    return
                }
                slot.disconnecting.store(true, ordering: .releasing)
            }
        }

        guard let freeIndex = state.slots.indices.first(where: {
            slotSourceIDs[$0] == nil
                && state.slots[$0].state.load(ordering: .acquiring) == SinkEdgeSlot.State.empty.rawValue
        }) else {
            throw AudioFailure("物理输出混音槽位已满，无法接入更多应用流")
        }

        let slot = state.slots[freeIndex]
        slot.rawRing = Unmanaged.passRetained(ring).toOpaque()
        slot.reader.reset(sinkSampleRate: state.sampleRate, initialGain: 0)
        slot.disconnecting.store(false, ordering: .relaxed)
        slotSourceIDs[freeIndex] = id
        slot.state.store(SinkEdgeSlot.State.active.rawValue, ordering: .releasing)
    }

    /// 请求平滑断开某个 App Source 的输入边（由实时回调完成 20ms 淡出后再标记退役）。
    public func detachSource(id: String) {
        reclaimRetiredSlots()
        guard let state = renderState else { return }
        for (index, existingID) in slotSourceIDs where existingID == id {
            let slot = state.slots[index]
            if slot.state.load(ordering: .acquiring) == SinkEdgeSlot.State.active.rawValue {
                slot.disconnecting.store(true, ordering: .releasing)
            }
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
                slot.disconnecting.store(false, ordering: .relaxed)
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
        try ProcessAudioSession.requireMatchingPCM(captured: cb.format, current: actual)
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
