import AudioToolbox
import Foundation
import Synchronization

/// 单生产者（App 捕获回调）、多消费者（多个物理设备 Sink 回调）无锁立体声广播环形缓冲。
/// 容量在初始化时一次性分配并清零；实时读写路径零锁、零堆分配、零引用计数变更。
public final class AudioBroadcastRingBuffer: @unchecked Sendable {
    public let capacityFrames: Int
    private let mask: UInt64
    private let storage: UnsafeMutablePointer<Float>
    let writeSequence = Atomic<UInt64>(0)
    let sampleRateBits: Atomic<UInt64>
    let active = Atomic<Bool>(true)
    /// 每次捕获重启递增代际号，确保读取器等待重启后的新帧，绝不倒退重读暂停前的旧样本。
    let epoch = Atomic<UInt64>(0)
    /// 本代捕获的写入起点由 ring 持有，新建 Sink 读取器也必须遵守，不能从历史序号 0 重新读取。
    let epochStartWriteSequence = Atomic<UInt64>(0)

    public init(capacityFrames: Int = 16_384, sampleRate: Double = 48_000) {
        let normalized = Self.nextPowerOfTwo(max(256, capacityFrames))
        self.capacityFrames = normalized
        self.mask = UInt64(normalized - 1)
        self.storage = UnsafeMutablePointer<Float>.allocate(capacity: normalized * 2)
        self.storage.initialize(repeating: 0, count: normalized * 2)
        let validRate = (sampleRate.isFinite && sampleRate > 0) ? sampleRate : 48_000
        self.sampleRateBits = Atomic<UInt64>(validRate.bitPattern)
    }

    deinit {
        storage.deallocate()
    }

    public var sampleRate: Double {
        Double(bitPattern: sampleRateBits.load(ordering: .relaxed))
    }

    public func setSampleRate(_ rate: Double) {
        guard rate.isFinite, rate > 0 else { return }
        sampleRateBits.store(rate.bitPattern, ordering: .relaxed)
    }

    public func setActive(_ isActive: Bool) {
        active.store(isActive, ordering: .releasing)
    }

    /// 捕获启动或重连成功后推进代际号并激活，防止读取端消费暂停前残留在环形缓冲里的旧音频。
    public func markCaptureStarted(active isActive: Bool) {
        // 先发布边界、再发布代际号；读取端 acquire 新代际号后才能使用对应边界。
        epochStartWriteSequence.store(writeSequence.load(ordering: .acquiring), ordering: .relaxed)
        epoch.wrappingAdd(1, ordering: .releasing)
        active.store(isActive, ordering: .releasing)
    }

    public var publishedFrames: UInt64 {
        writeSequence.load(ordering: .acquiring)
    }

    /// 供实时捕获回调批量写入已处理好的双声道帧，整块完成后做单次 release 发布。
    @inline(__always)
    func writeBlock(frames: Int, _ produce: (Int) -> (Float, Float)) {
        guard frames > 0 else { return }
        let base = writeSequence.load(ordering: .relaxed)
        for index in 0..<frames {
            let pair = produce(index)
            let slot = Int((base &+ UInt64(index)) & mask) &* 2
            storage[slot] = pair.0.isFinite ? pair.0 : 0
            storage[slot &+ 1] = pair.1.isFinite ? pair.1 : 0
        }
        writeSequence.store(base &+ UInt64(frames), ordering: .releasing)
    }

    /// 供测试或交错立体声/单声道源直接写入样本。
    public func writeInterleaved(_ samples: UnsafePointer<Float>, frames: Int, channels: Int) {
        guard frames > 0, (1...2).contains(channels) else { return }
        writeBlock(frames: frames) { frame in
            if channels == 1 {
                let mono = samples[frame]
                return (mono, mono)
            }
            let offset = frame &* 2
            return (samples[offset], samples[offset &+ 1])
        }
    }

    @inline(__always)
    func samplePair(at frameIndex: UInt64) -> (Float, Float) {
        let slot = Int(frameIndex & mask) &* 2
        return (storage[slot], storage[slot &+ 1])
    }

    private static func nextPowerOfTwo(_ value: Int) -> Int {
        var result = 1
        while result < value { result <<= 1 }
        return result
    }
}

/// 单个 Sink 上的输入边读取器：维护独立连续读游标、Catmull-Rom 三次重采样、自适应低延迟水位、时钟漂移伺服及 20ms 交叉淡入淡出。
/// 实例由所属 Sink 的实时线程在激活期间独占访问，不存在跨 Sink 竞争。
struct AudioSinkEdgeReader {
    private var readCursor: Double = 0
    private var primed = false
    /// 欠载、失活或捕获重启时的写入序号下界：只有新增样本充足才允许重新预热，且游标绝不倒退越过此界。
    private var minResumeWriteSeq: UInt64 = 0
    private var observedEpoch: UInt64 = 0
    private var hasObservedEpoch = false
    private var smoothedFillError: Double = 0
    private var lastRendered: (Float, Float) = (0, 0)
    /// 根据欠载历史自适应扩展的抖动余量帧数，连续稳定回调后缓慢回落至低延迟基线。
    private var adaptiveBackoffFrames: Int = 0
    private var cleanCallbacksSinceUnderrun: UInt32 = 0
    private(set) var underrunCount: UInt64 = 0
    private(set) var overrunCount: UInt64 = 0
    private(set) var lastDriftPPM: Int32 = 0
    private(set) var lastTargetFillFrames: Int = 0
    var edgeGain: GainRamp

    init(sinkSampleRate: Double, initialGain: Float = 0) {
        edgeGain = GainRamp(sampleRate: max(1, sinkSampleRate), initial: initialGain)
    }

    mutating func reset(sinkSampleRate: Double, initialGain: Float = 0) {
        readCursor = 0
        primed = false
        minResumeWriteSeq = 0
        observedEpoch = 0
        hasObservedEpoch = false
        smoothedFillError = 0
        lastRendered = (0, 0)
        adaptiveBackoffFrames = 0
        cleanCallbacksSinceUnderrun = 0
        underrunCount = 0
        overrunCount = 0
        lastDriftPPM = 0
        lastTargetFillFrames = 0
        edgeGain = GainRamp(sampleRate: max(1, sinkSampleRate), initial: initialGain)
    }

    /// 按硬件回调帧数与欠载余量计算低延迟目标缓冲水位（128 帧约 5~6ms，256 帧约 9~10ms，512 帧约 17~18ms）。
    @inline(__always)
    static func adaptiveTargetFill(frames: Int,
                                   nominalRatio: Double,
                                   sourceRate: Double,
                                   capacityFrames: Int,
                                   backoffFrames: Int) -> Int {
        let quantum = max(64, frames)
        let neededSourceFrames = Int(ceil(Double(quantum) * nominalRatio * 1.005)) + 3
        let baseTarget = Int(ceil(Double(quantum) * nominalRatio * 1.5)) + 64
        let maxBackoff = Int(sourceRate * 0.030)
        let clampedBackoff = max(0, min(maxBackoff, backoffFrames))
        let desired = max(neededSourceFrames + 32, baseTarget + clampedBackoff)
        return min(max(neededSourceFrames, capacityFrames / 2), desired)
    }

    /// 将当前边的样本叠加进 Sink 混音总线；当请求断开且淡出至完全静音后返回 `true` 以通知槽位退役。
    @inline(__always)
    mutating func mixIntoBus(from ring: AudioBroadcastRingBuffer,
                             leftBus: UnsafeMutablePointer<Float>,
                             rightBus: UnsafeMutablePointer<Float>,
                             frames: Int,
                             sinkSampleRate: Double,
                             disconnecting: Bool) -> Bool {
        guard frames > 0, sinkSampleRate.isFinite, sinkSampleRate > 0 else {
            return disconnecting
        }
        let sourceActive = ring.active.load(ordering: .acquiring)
        let currentEpoch = ring.epoch.load(ordering: .acquiring)
        let sourceRateRaw = Double(bitPattern: ring.sampleRateBits.load(ordering: .relaxed))
        let sourceRate = (sourceRateRaw.isFinite && sourceRateRaw > 0) ? sourceRateRaw : sinkSampleRate
        let nominalRatio = sourceRate / sinkSampleRate
        let writeSeq = ring.writeSequence.load(ordering: .acquiring)

        // 计入最大 +0.5% 漂移伺服步长，避免单次回调末帧游标越过 writeSeq-1 导致三次插值外推尖峰。
        let neededSourceFrames = Int(ceil(Double(frames) * nominalRatio * 1.005)) + 3
        let targetFill = Self.adaptiveTargetFill(
            frames: frames,
            nominalRatio: nominalRatio,
            sourceRate: sourceRate,
            capacityFrames: ring.capacityFrames,
            backoffFrames: adaptiveBackoffFrames
        )
        lastTargetFillFrames = targetFill

        if !hasObservedEpoch || observedEpoch != currentEpoch {
            observedEpoch = currentEpoch
            hasObservedEpoch = true
            // 无论读取器是否经历过上一代，都使用捕获侧发布的边界；已写入的本代新帧仍可立即使用。
            minResumeWriteSeq = max(minResumeWriteSeq, ring.epochStartWriteSequence.load(ordering: .acquiring))
            primed = false
            smoothedFillError = 0
            // 跨代不能保留上一段声音的衰减尾样本。
            lastRendered = (0, 0)
        }

        if !sourceActive {
            fadeTailIntoBus(leftBus: leftBus, rightBus: rightBus, frames: frames)
            minResumeWriteSeq = max(minResumeWriteSeq, writeSeq)
            primed = false
            return disconnecting && edgeGain.current == 0
        }

        if !primed {
            let freshFrames = writeSeq >= minResumeWriteSeq ? (writeSeq &- minResumeWriteSeq) : 0
            guard freshFrames >= UInt64(neededSourceFrames) else {
                if disconnecting {
                    for _ in 0..<frames { _ = edgeGain.advance(toward: 0) }
                    return edgeGain.current == 0
                }
                return false
            }
            let safeReserve = min(ring.capacityFrames / 2, SourceRenderState.maxChunkFrames + 64)
            let maxWindow = max(neededSourceFrames, ring.capacityFrames - safeReserve)
            let maxSafeAvailable = min(Int(min(freshFrames, UInt64(maxWindow))), maxWindow)
            let backoff = max(neededSourceFrames, min(maxSafeAvailable, targetFill))
            readCursor = max(Double(minResumeWriteSeq), Double(writeSeq) - Double(backoff))
            smoothedFillError = 0
            primed = true
        }

        var available = Double(writeSeq) - readCursor
        // 预留至少一个最大捕获块的安全裕量，避免消费滞后时与生产者 writeBlock 覆写同一环形槽位。
        let safeReserve = min(ring.capacityFrames / 2, SourceRenderState.maxChunkFrames + 64)
        let maxCapacityWindow = Double(max(neededSourceFrames + 64, ring.capacityFrames - safeReserve))
        if available > maxCapacityWindow {
            overrunCount &+= 1
            let clampedTarget = max(neededSourceFrames, min(Int(maxCapacityWindow), targetFill))
            readCursor = max(Double(minResumeWriteSeq), Double(writeSeq) - Double(clampedTarget))
            available = Double(writeSeq) - readCursor
            smoothedFillError = 0
        }

        if available < Double(neededSourceFrames) {
            // 源应用暂停或回调抖动造成欠载：记录当前 writeSeq 作为恢复下界，防止下次预热倒退重读旧样本。
            underrunCount &+= 1
            cleanCallbacksSinceUnderrun = 0
            let maxBackoff = Int(sourceRate * 0.030)
            adaptiveBackoffFrames = min(maxBackoff, adaptiveBackoffFrames + max(64, frames))
            fadeTailIntoBus(leftBus: leftBus, rightBus: rightBus, frames: frames)
            minResumeWriteSeq = max(minResumeWriteSeq, writeSeq)
            primed = false
            return disconnecting && edgeGain.current == 0
        }

        if adaptiveBackoffFrames > 0 {
            cleanCallbacksSinceUnderrun &+= 1
            if cleanCallbacksSinceUnderrun >= 200 {
                cleanCallbacksSinceUnderrun = 0
                adaptiveBackoffFrames = max(0, adaptiveBackoffFrames - max(16, frames / 4))
            }
        }

        let fillError = available - Double(targetFill)
        smoothedFillError += 0.05 * (fillError - smoothedFillError)
        // 时钟漂移补偿限制在 ±0.5% 以内，消除异源晶振漂移而不引入可听音高抖动。
        let driftAdjust = max(-0.005, min(0.005, smoothedFillError * 0.000_002))
        lastDriftPPM = Int32((driftAdjust * 1_000_000).rounded())
        let step = nominalRatio * (1.0 + driftAdjust)
        let maxIndex = writeSeq &- 1
        let targetGain: Float = disconnecting ? 0 : 1

        for frame in 0..<frames {
            let gain = edgeGain.advance(toward: targetGain)
            let cursor = min(Double(maxIndex), max(0, readCursor))
            let base = min(UInt64(cursor), maxIndex)
            let fraction = min(1, max(0, Float(cursor - Double(base))))

            // Hermite 的历史采样点也不能跨过恢复下界，否则本代静音仍会混入上一代末帧。
            let i0 = base > minResumeWriteSeq ? (base &- 1) : minResumeWriteSeq
            let i1 = base
            let i2 = min(base &+ 1, maxIndex)
            let i3 = min(base &+ 2, maxIndex)

            let p0 = ring.samplePair(at: i0)
            let p1 = ring.samplePair(at: i1)
            let p2 = ring.samplePair(at: i2)
            let p3 = ring.samplePair(at: i3)

            let sampleL = Self.hermite(p0.0, p1.0, p2.0, p3.0, fraction) * gain
            let sampleR = Self.hermite(p0.1, p1.1, p2.1, p3.1, fraction) * gain

            leftBus[frame] += sampleL
            rightBus[frame] += sampleR
            lastRendered = (sampleL, sampleR)
            readCursor += step
        }

        return disconnecting && edgeGain.current == 0
    }

    @inline(__always)
    private mutating func fadeTailIntoBus(leftBus: UnsafeMutablePointer<Float>,
                                          rightBus: UnsafeMutablePointer<Float>,
                                          frames: Int) {
        let fadeFrames = min(frames, 64)
        if fadeFrames > 0, (abs(lastRendered.0) > 0.000_001 || abs(lastRendered.1) > 0.000_001) {
            for i in 0..<fadeFrames {
                let scale = Float(fadeFrames - i - 1) / Float(fadeFrames)
                leftBus[i] += lastRendered.0 * scale
                rightBus[i] += lastRendered.1 * scale
            }
        }
        lastRendered = (0, 0)
        for _ in 0..<frames { _ = edgeGain.advance(toward: 0) }
    }

    @inline(__always)
    static func hermite(_ p0: Float, _ p1: Float, _ p2: Float, _ p3: Float, _ t: Float) -> Float {
        let c0 = p1
        let c1 = 0.5 * (p2 - p0)
        let c2 = p0 - 2.5 * p1 + 2.0 * p2 - 0.5 * p3
        let c3 = 0.5 * (p3 - p0) + 1.5 * (p1 - p2)
        return ((c3 * t + c2) * t + c1) * t + c0
    }
}
