import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

/// Auxmo 0.5 核心实时音频图执行引擎。
/// 每个应用是一个独立的 `AudioAppSource` 捕获与 DSP 节点链，每台物理输出设备共享唯一的 `AudioDeviceSink` 混音总线。
@MainActor
public final class AuxmoAudioEngine {
    private let sourceHardware: AudioSourceHardware
    private let sinkHardware: AudioSinkHardware
    public let excludedPID: Int32
    private let ringCapacityFrames: Int
    private let idleReclaimDelayNanoseconds: UInt64

    private struct WeakSession {
        weak var value: EngineApplicationSession?
    }

    private var physicalOutputs: [String: AudioOutput] = [:]
    private var sinks: [String: AudioDeviceSink] = [:]
    private var activeSources: [ObjectIdentifier: WeakSession] = [:]
    private var idleReclaimTask: Task<Void, Never>?
    private var idleReclaimToken: UInt64 = 0
    private var isShuttingDown = false
    private(set) var isGlobalSafetyMuted = false
    public private(set) var latestPlan: AudioGraphPlan = .empty
    public private(set) var latestPlanDiff: AudioGraphPlanDiff = .empty

    public init(sourceHardware: AudioSourceHardware,
                sinkHardware: AudioSinkHardware,
                excludedPID: Int32 = getpid(),
                ringCapacityFrames: Int = 16_384,
                idleReclaimDelayNanoseconds: UInt64 = 50_000_000) {
        self.sourceHardware = sourceHardware
        self.sinkHardware = sinkHardware
        self.excludedPID = excludedPID
        self.ringCapacityFrames = ringCapacityFrames
        self.idleReclaimDelayNanoseconds = idleReclaimDelayNanoseconds
    }

    /// 真实运行时入口在主 actor 内取得两类 HAL 适配器，测试入口继续显式注入适配器。
    public convenience init(excludedPID: Int32 = getpid(),
                            ringCapacityFrames: Int = 16_384,
                            idleReclaimDelayNanoseconds: UInt64 = 50_000_000) {
        self.init(sourceHardware: .live,
                  sinkHardware: .live,
                  excludedPID: excludedPID,
                  ringCapacityFrames: ringCapacityFrames,
                  idleReclaimDelayNanoseconds: idleReclaimDelayNanoseconds)
    }

    /// 只登记已观测的设备身份，不在枚举路径中触碰仍归会话使用的 IOProc。
    public func updatePhysicalOutputs(_ outputs: [AudioOutput]) {
        physicalOutputs = Dictionary(outputs.filter { !$0.isAggregate }.map { ($0.uid, $0) },
                                     uniquingKeysWith: { _, latest in latest })
    }

    /// 控制面按身份决定迁移或回收，引擎只负责精确执行并保留未释放的 IOProc。
    var boundPhysicalOutputs: [AudioOutput] { sinks.values.map(\.output) }

    func migrateSink(to output: AudioOutput) throws {
        guard let sink = sinks[output.uid], !sink.isReleased, !sink.activeSourceIDs.isEmpty else { return }
        try sink.startIfNeeded(updatedOutput: output)
        sink.setSafetyMuted(isGlobalSafetyMuted)
    }

    func retireSink(uid: String) throws {
        guard let sink = sinks[uid] else { return }
        // stop 先关闭回调的输出门控。注销失败时继续持有旧句柄，下次从失败点推进。
        try sink.stop()
        sinks.removeValue(forKey: uid)
    }

    @discardableResult
    public func compilePlan(_ world: AudioEngineWorld) -> AudioGraphPlan {
        var adjusted = world
        adjusted.excludedPID = excludedPID
        let plan = AudioGraphPlanner.compile(adjusted)
        latestPlanDiff = AudioGraphPlanDiff.compute(from: latestPlan, to: plan)
        latestPlan = plan
        return plan
    }

    public func makeSession(group: AudioProcessGroup,
                            output: AudioOutput,
                            playbackRoute: ApplicationPlaybackRoute? = nil,
                            mode: ApplicationAudioMode = .mixing) -> EngineApplicationSession {
        let session = EngineApplicationSession(
            engine: self,
            group: group,
            output: output,
            playbackRoute: playbackRoute,
            mode: mode,
            sourceHardware: sourceHardware,
            excludedPID: excludedPID,
            ringCapacityFrames: ringCapacityFrames
        )
        pruneDeadSessions()
        activeSources[ObjectIdentifier(session)] = WeakSession(value: session)
        return session
    }

    fileprivate func unregisterSession(_ session: EngineApplicationSession) {
        activeSources.removeValue(forKey: ObjectIdentifier(session))
        pruneDeadSessions()
    }

    private func pruneDeadSessions() {
        activeSources = activeSources.filter { $0.value.value != nil }
    }

    var registeredSessionCount: Int {
        activeSources.values.compactMap(\.value).count
    }

    public var activeSinkUIDs: [String] {
        sinks.values.filter(\.isRunning).map(\.output.uid).sorted()
    }

    public func sink(for uid: String) -> AudioDeviceSink? {
        sinks[uid]
    }

    public var diagnosticSnapshot: AudioEngineDiagnosticSnapshot {
        for sink in sinks.values { sink.reclaimRetiredSlots() }
        let sinkSnapshots = sinks.keys.sorted().compactMap { sinks[$0]?.snapshot }
        let edgeCount = sinkSnapshots.reduce(0) { $0 + $1.activeSourceIDs.count }
        let sortedExplanations = latestPlan.explanations.keys.sorted().compactMap { latestPlan.explanations[$0] }
        return AudioEngineDiagnosticSnapshot(
            activeSourceCount: activeSources.values.compactMap(\.value).filter { !$0.isReleased }.count,
            activeSinkCount: sinkSnapshots.filter { $0.stage == .running }.count,
            activeEdgeCount: edgeCount,
            sinks: sinkSnapshots,
            explanations: sortedExplanations
        )
    }

    /// 将 Source 的环形缓冲连接至目标物理 Sink 集合，并对移除的旧 Sink 执行 20ms 平滑淡出解绑。
    fileprivate func updateSourceEdges(sourceKey: String,
                                       ring: AudioBroadcastRingBuffer,
                                       previousSinkUIDs: Set<String>,
                                       nextSinkUIDs: [String],
                                       fallbackOutput: AudioOutput) throws {
        let nextSet = Set(nextSinkUIDs)
        // 先标记不再需要的旧边进行平滑淡出。
        for removedUID in previousSinkUIDs.subtracting(nextSet) {
            sinks[removedUID]?.detachSource(id: sourceKey)
        }

        _ = try? releaseIdleSinks()
        var attachedNow: [String] = []
        do {
            for uid in nextSinkUIDs {
                let targetOutput = try resolvePhysicalOutput(uid: uid, fallback: fallbackOutput)
                let sink: AudioDeviceSink
                if let existing = sinks[uid] {
                    sink = existing
                } else {
                    let created = AudioDeviceSink(output: targetOutput, hardware: sinkHardware)
                    sinks[uid] = created
                    sink = created
                }
                try sink.startIfNeeded(updatedOutput: targetOutput)
                sink.setSafetyMuted(isGlobalSafetyMuted)
                try sink.attachSource(id: sourceKey, ring: ring)
                attachedNow.append(uid)
            }
        } catch {
            for uid in attachedNow where !previousSinkUIDs.contains(uid) {
                sinks[uid]?.detachSource(id: sourceKey)
            }
            _ = try? releaseIdleSinks()
            scheduleIdleSinkReclamationIfNeeded()
            throw error
        }

        _ = try? releaseIdleSinks()
        scheduleIdleSinkReclamationIfNeeded()
    }

    struct PreparedEdge {
        let uid: String
        let deviceID: AudioDeviceID
        let sink: AudioDeviceSink
        let slot: AudioDeviceSink.PreparedSlot
    }

    fileprivate func prepareEdges(sourceKey: String, ring: AudioBroadcastRingBuffer,
                                  connected: Set<String>, target: PlannedSourceNode,
                                  authorization: SinkSwitchAuthorization, requiresFrames: Bool) throws -> [PreparedEdge] {
        var prepared: [PreparedEdge] = []
        do {
            for uid in target.playbackRoute.playbackDeviceUIDs {
                let output = try resolvePhysicalOutput(uid: uid, fallback: target.nominalOutput)
                if let sink = sinks[uid], connected.contains(uid), sink.output.id == output.id,
                   sink.isRunning, sink.hasActiveSource(id: sourceKey) {
                    try sink.checkHealth()
                    continue // 未改变的共享边不重复挂接，也不重新淡入。
                }
                let sink: AudioDeviceSink
                if let existing = sinks[uid] {
                    // 同 UID 换句柄时先切断当前源在旧句柄上的活跃边，避免 startIfNeeded 在提交前把它提前挂成 active。
                    if existing.output.id != output.id {
                        existing.cutSource(id: sourceKey)
                    }
                    sink = existing
                } else {
                    sink = AudioDeviceSink(output: output, hardware: sinkHardware)
                    sinks[uid] = sink
                }
                try sink.startIfNeeded(updatedOutput: output)
                sink.setSafetyMuted(isGlobalSafetyMuted)
                let slot = try sink.prepareSource(id: sourceKey, ring: ring, authorization: authorization,
                                                  requiresSourceFrames: requiresFrames)
                prepared.append(PreparedEdge(uid: uid, deviceID: output.id, sink: sink, slot: slot))
            }
        } catch {
            cancelPreparedEdges(prepared)
            throw error
        }
        return prepared
    }

    func cancelPreparedEdges(_ edges: [PreparedEdge]) {
        for edge in edges { edge.sink.cancelPrepared(edge.slot) }
        // 独占的新 Sink 无需等回调来证明淡出完成；它从未获准出声。
        for edge in edges where edge.sink.activeSourceIDs.isEmpty && !edge.sink.hasPendingPreparations {
            let uid = edge.sink.output.uid
            if sinks[uid] === edge.sink { _ = try? retireSink(uid: uid) }
        }
        _ = try? releaseIdleSinks()
        scheduleIdleSinkReclamationIfNeeded()
    }

    fileprivate func commitEdges(_ edges: [PreparedEdge], sourceKey: String,
                                 old: Set<String>, new: Set<String>, fadePrevious: Bool) {
        for edge in edges { edge.sink.promotePrepared(edge.slot) }
        for uid in old.subtracting(new) {
            if fadePrevious { sinks[uid]?.detachSource(id: sourceKey) }
            else { sinks[uid]?.cutSource(id: sourceKey) }
        }
        scheduleIdleSinkReclamationIfNeeded()
    }

    fileprivate func cutAllEdges(sourceKey: String) {
        // 同时撤销已退役路径中尚未完成的淡出；只检查 connected 集合会漏掉这类槽。
        for sink in sinks.values { sink.cutSource(id: sourceKey) }
        scheduleIdleSinkReclamationIfNeeded()
    }

    func setGlobalSafetyMuted(_ muted: Bool) {
        let wasMuted = isGlobalSafetyMuted
        isGlobalSafetyMuted = muted
        if !muted && wasMuted {
            // 解除全局静音前推进所有活跃捕获源的代际起点，防止静音前残留在环形缓冲里的旧帧被吐出。
            for entry in activeSources.values {
                guard let session = entry.value, session.mode == .mixing, session.source.isCapturing else { continue }
                session.source.ringBuffer.markCaptureStarted(active: true)
            }
        }
        for sink in sinks.values { sink.setSafetyMuted(muted) }
    }

    fileprivate func detachAllEdges(sourceKey: String, sinkUIDs: Set<String>) {
        for uid in sinkUIDs {
            sinks[uid]?.detachSource(id: sourceKey)
        }
        _ = try? releaseIdleSinks()
        scheduleIdleSinkReclamationIfNeeded()
    }

    private var hasFadingOnlySink: Bool {
        sinks.values.contains { sink in
            sink.reclaimRetiredSlots()
            return sink.activeSourceIDs.isEmpty && !sink.hasPendingPreparations && sink.hasActiveOrFadingSources
        }
    }

    /// 边断开后会先经历 20ms 平滑淡出；延迟回收任务确保淡出结束后约 50ms 内释放物理设备 IOProc，
    /// 若硬件已停止回调（拔线/睡眠）导致连续两轮无回调推进，直接强制停掉僵尸 Sink。
    private func scheduleIdleSinkReclamationIfNeeded() {
        guard !isShuttingDown else { return }
        guard hasFadingOnlySink else {
            idleReclaimTask?.cancel()
            idleReclaimTask = nil
            return
        }
        guard idleReclaimTask == nil else { return }
        idleReclaimToken &+= 1
        let token = idleReclaimToken
        let delay = idleReclaimDelayNanoseconds
        idleReclaimTask = Task { @MainActor [weak self] in
            defer {
                if self?.idleReclaimToken == token {
                    self?.idleReclaimTask = nil
                }
            }
            var stalledCallbacks: [String: (count: UInt64, ticks: Int)] = [:]
            for _ in 0..<40 {
                guard !Task.isCancelled else { return }
                try? await Task.sleep(nanoseconds: delay)
                guard !Task.isCancelled, let self, !self.isShuttingDown else { return }
                _ = try? self.releaseIdleSinks()
                for (uid, sink) in Array(self.sinks) {
                    sink.reclaimRetiredSlots()
                    guard sink.activeSourceIDs.isEmpty, !sink.hasPendingPreparations, sink.hasActiveOrFadingSources else {
                        stalledCallbacks.removeValue(forKey: uid)
                        continue
                    }
                    let currentCallbacks = sink.callbackCount
                    if let previous = stalledCallbacks[uid], previous.count == currentCallbacks {
                        let nextTicks = previous.ticks + 1
                        if nextTicks >= 2 {
                            // 连续两轮延迟窗口内没有任何硬件回调推进，说明设备已停流或断开；强制释放避免永久残留。
                            if (try? sink.stop()) != nil {
                                self.sinks.removeValue(forKey: uid)
                            }
                            stalledCallbacks.removeValue(forKey: uid)
                        } else {
                            stalledCallbacks[uid] = (currentCallbacks, nextTicks)
                        }
                    } else {
                        stalledCallbacks[uid] = (currentCallbacks, 0)
                    }
                }
                if !self.hasFadingOnlySink { return }
            }
            // 超过看门狗上限仍仅有淡出边的 Sink 直接兜底强制回收。
            guard !Task.isCancelled, let self, !self.isShuttingDown else { return }
            for (uid, sink) in Array(self.sinks) {
                sink.reclaimRetiredSlots()
                guard sink.activeSourceIDs.isEmpty, !sink.hasPendingPreparations, sink.hasActiveOrFadingSources else { continue }
                if (try? sink.stop()) != nil {
                    self.sinks.removeValue(forKey: uid)
                }
            }
        }
    }

    fileprivate func validateSinkTargets(route: ApplicationPlaybackRoute, fallbackOutput: AudioOutput) throws {
        for uid in route.playbackDeviceUIDs {
            let output = try resolvePhysicalOutput(uid: uid, fallback: fallbackOutput)
            try sinkHardware.validateOutput(output)
        }
    }

    fileprivate func needsSinkRebind(uid: String, sourceKey: String) -> Bool {
        guard let sink = sinks[uid], sink.isRunning else { return true }
        if let latest = physicalOutputs[uid], sink.output.id != latest.id {
            return true
        }
        return !sink.hasActiveSource(id: sourceKey)
    }

    fileprivate func checkSinkHealth(sourceKey: String, sinkUIDs: Set<String>) throws {
        for uid in sinkUIDs {
            guard let sink = sinks[uid] else {
                throw ApplicationRoutePending(reason: .formatChange, detail: "sink=\(uid) missing")
            }
            try sink.checkHealth()
            guard sink.hasActiveSource(id: sourceKey) else {
                throw ApplicationRoutePending(reason: .formatChange, detail: "sink=\(uid) edge detached")
            }
        }
        _ = try? releaseIdleSinks()
    }

    private func resolvePhysicalOutput(uid: String, fallback: AudioOutput) throws -> AudioOutput {
        if let known = physicalOutputs[uid] { return known }
        if !fallback.isAggregate, fallback.uid == uid { return fallback }
        throw AudioFailure("找不到目标物理输出设备：\(uid)")
    }

    /// 停止所有已无活跃或淡出输入边的物理输出 Sink。
    @discardableResult
    public func releaseIdleSinks() throws -> Bool {
        var failures: [Error] = []
        for (uid, sink) in Array(sinks) {
            sink.reclaimRetiredSlots()
            guard !sink.hasActiveOrFadingSources else { continue }
            do {
                try sink.stop()
                sinks.removeValue(forKey: uid)
            } catch {
                failures.append(error)
            }
        }
        if !failures.isEmpty {
            throw AudioResourceFailures(failures, operation: "释放空闲物理输出")
        }
        return true
    }

    /// 引擎退出时完整释放全部 Source 与全部共享物理 Sink。
    public func shutdown() throws {
        isShuttingDown = true
        defer { isShuttingDown = false }
        idleReclaimTask?.cancel()
        idleReclaimTask = nil
        var failures: [Error] = []
        for (id, entry) in Array(activeSources) {
            guard let session = entry.value, !session.isReleased else {
                activeSources.removeValue(forKey: id)
                continue
            }
            do { try session.stop() }
            catch { failures.append(error) }
        }
        pruneDeadSessions()
        failures.append(contentsOf: stopAllSinks())
        if !failures.isEmpty {
            throw AudioResourceFailures(failures, operation: "关闭音频引擎")
        }
    }

    /// 生产路径由协调器先停止所有会话，不从引擎的诊断索引再次停止。
    func shutdownSinks() throws {
        let failures = stopAllSinks()
        if !failures.isEmpty { throw AudioResourceFailures(failures, operation: "关闭音频输出") }
    }

    private func stopAllSinks() -> [Error] {
        idleReclaimTask?.cancel()
        idleReclaimTask = nil
        var failures: [Error] = []
        for (uid, sink) in Array(sinks) {
            do {
                try sink.stop()
                sinks.removeValue(forKey: uid)
            } catch {
                failures.append(error)
            }
        }
        return failures
    }
}

/// 绑定到 `AuxmoAudioEngine` 的单应用音频会话适配器：底层复用共享物理 `AudioDeviceSink` 与独立 `AudioAppSource`。
@MainActor
public final class EngineApplicationSession: ApplicationAudioSession {
    private unowned let engine: AuxmoAudioEngine
    private let sessionToken = UUID().uuidString
    var sourceKey: String { sessionToken }
    public private(set) var group: AudioProcessGroup
    public private(set) var output: AudioOutput
    public let mode: ApplicationAudioMode
    public private(set) var gain: Float = 1
    public private(set) var muted = false
    private var effectSettings: AppAudioEffectSettings?
    private let sourceHardware: AudioSourceHardware
    public let source: AudioAppSource
    private var connectedSinkUIDs: Set<String> = []
    private var activityWatchdog = AudioActivityWatchdog()
    public private(set) var playbackRoute: ApplicationPlaybackRoute

    public var isActive: Bool {
        guard source.isCapturing else { return false }
        if mode == .mixing { return !connectedSinkUIDs.isEmpty }
        return true
    }

    public var isReleased: Bool {
        source.isReleased && connectedSinkUIDs.isEmpty
    }

    public var isSuspendedForOutputChange: Bool {
        source.isSuspended && connectedSinkUIDs.isEmpty
    }

    /// Source 使用与物理输出无关的进程混音 Tap，设备切换只需交叉切换 Sink 边。
    public let supportsContinuousOutputSwitch = true

    public func needsOutputRebind(for route: ApplicationPlaybackRoute) -> Bool {
        guard mode == .mixing else { return false }
        return route.playbackDeviceUIDs.contains { uid in
            engine.needsSinkRebind(uid: uid, sourceKey: sessionToken)
        }
    }

    public var resourceSnapshot: AudioSessionResourceSnapshot {
        source.snapshot
    }

    init(engine: AuxmoAudioEngine,
         group: AudioProcessGroup,
         output: AudioOutput,
         playbackRoute: ApplicationPlaybackRoute?,
         mode: ApplicationAudioMode,
         sourceHardware: AudioSourceHardware,
         excludedPID: Int32,
         ringCapacityFrames: Int) {
        self.engine = engine
        self.group = group
        self.output = output
        self.playbackRoute = playbackRoute ?? .single(output)
        self.mode = mode
        self.sourceHardware = sourceHardware
        self.source = AudioAppSource(
            hardware: sourceHardware,
            excludedPID: excludedPID,
            ringCapacityFrames: ringCapacityFrames
        )
    }

    public func consumePeak() -> Float? {
        guard isActive,
              let state = source.renderState,
              state.captureEnabled.load(ordering: .acquiring),
              !state.fault.load(ordering: .relaxed),
              state.callbacks.load(ordering: .relaxed) > 0 else {
            return nil
        }
        return state.peak.consume()
    }

    public func startSuspended() throws {
        guard mode == .mixing, !group.objectIDs.isEmpty else {
            engine.unregisterSession(self)
            throw AudioFailure("只有具有已注册进程的混音会话才能等待所选输出")
        }
        guard isReleased else { throw AudioFailure("该应用已接管，不能重复启动") }
        do {
            let description = try AudioAppSource.makeTapDescription(
                group: group,
                tapDeviceUID: "",
                mode: mode,
                suspended: true,
                excludedPID: engine.excludedPID
            )
            try source.createTap(description)
        } catch {
            if isReleased { engine.unregisterSession(self) }
            throw error
        }
    }

    public func updateProcesses(to group: AudioProcessGroup) throws {
        guard let current = source.description,
              group.id == self.group.id,
              group.bundleID == self.group.bundleID,
              !group.objectIDs.isEmpty else {
            throw AudioFailure("应用静音捕获的进程身份无效，未改变会话")
        }
        let description = try AudioAppSource.makeTapDescription(
            group: group,
            tapDeviceUID: "",
            mode: mode,
            suspended: current.deviceUID == nil,
            excludedPID: engine.excludedPID
        )
        description.uuid = current.uuid
        description.muteBehavior = current.muteBehavior
        try source.updateTap(description)
        self.group = group
    }

    public func start() throws {
        let interval = AudioSwitchTrace.begin("StartEngineSession")
        defer { AudioSwitchTrace.end("StartEngineSession", interval) }
        guard !group.objectIDs.isEmpty else {
            if isReleased { engine.unregisterSession(self) }
            throw AudioFailure("应用尚未创建音频流")
        }
        guard isReleased else { throw AudioFailure("该应用已接管，不能重复启动") }
        do {
            try validateOutputRoute(output, playbackRoute: playbackRoute)
            try validateRoutes(playbackRoute)
            let description = try AudioAppSource.makeTapDescription(
                group: group,
                tapDeviceUID: "",
                mode: mode,
                suspended: false,
                excludedPID: engine.excludedPID
            )
            try source.createTap(description)
            try source.startCapture(mode: mode, gain: muted ? 0 : gain, effect: effectSettings)
            if mode == .mixing {
                try engine.updateSourceEdges(
                    sourceKey: sessionToken,
                    ring: source.ringBuffer,
                    previousSinkUIDs: [],
                    nextSinkUIDs: playbackRoute.playbackDeviceUIDs,
                    fallbackOutput: output
                )
                connectedSinkUIDs = Set(playbackRoute.playbackDeviceUIDs)
            }
            activityWatchdog = AudioActivityWatchdog()
        } catch {
            if mode == .mixing, source.hasTap {
                do { try suspendForOutputChange() }
                catch let cleanupError {
                    throw AudioResourceFailures([error, cleanupError], operation: "启动应用音频")
                }
            } else {
                do { try stop() }
                catch let cleanupError {
                    throw AudioResourceFailures([error, cleanupError], operation: "启动应用音频")
                }
            }
            throw error
        }
    }

    public func suspendForOutputChange() throws {
        let interval = AudioSwitchTrace.begin("SuspendEngineSession")
        defer { AudioSwitchTrace.end("SuspendEngineSession", interval) }
        guard mode == .mixing, let current = source.description else {
            throw AudioFailure("应用音频会话尚未启动，不能暂停输出路由")
        }
        let description = try AudioAppSource.makeTapDescription(
            group: group,
            tapDeviceUID: playbackRoute.tapDeviceUID,
            mode: mode,
            suspended: true,
            excludedPID: engine.excludedPID
        )
        description.uuid = current.uuid
        source.silenceCapture()
        engine.detachAllEdges(sourceKey: sessionToken, sinkUIDs: connectedSinkUIDs)
        connectedSinkUIDs.removeAll()

        var failures: [AudioFailure] = []
        do { try source.updateTap(description) }
        catch { failures.append(HAL.operationFailure(error, operation: "更新应用静音捕获")) }
        do { try source.stopCapture() }
        catch { failures.append(HAL.operationFailure(error, operation: "暂停应用捕获")) }
        if !failures.isEmpty { throw AudioResourceFailures(failures: failures) }
    }

    /// 默认输出切换导致采样率或通道布局变化时，保留 Tap 仅重建捕获聚合，不提前接通任何新输出边。
    func rebuildCaptureForPreparation() throws {
        guard mode == .mixing, let currentDescription = source.description else {
            throw AudioFailure("应用音频会话尚未启动，无法重建捕获")
        }
        try source.stopCapture()
        let nextDescription = try AudioAppSource.makeTapDescription(
            group: group,
            tapDeviceUID: "",
            mode: mode,
            suspended: false,
            excludedPID: engine.excludedPID
        )
        nextDescription.uuid = currentDescription.uuid
        nextDescription.muteBehavior = currentDescription.muteBehavior
        try source.updateTap(nextDescription)
        try source.startCapture(mode: mode, gain: muted ? 0 : gain, effect: effectSettings)
    }

    func prepareOutput(_ target: PlannedSourceNode, authorization: SinkSwitchAuthorization) throws -> [AuxmoAudioEngine.PreparedEdge] {
        guard mode == .mixing, let description = source.description, group.objectIDs == target.group.objectIDs else {
            throw AudioFailure("应用捕获身份已变化，无法准备输出")
        }
        try validateOutputRoute(target.nominalOutput, playbackRoute: target.playbackRoute)
        if !source.isCapturing {
            // 立即暂停路径仍保留 Tap；重新启动捕获，但不把环形缓冲接到任何可发声的新边。
            guard isSuspendedForOutputChange else { throw AudioFailure("旧捕获仍在清理中") }
            try source.updateTap(description)
            try source.startCapture(mode: mode, gain: muted ? 0 : gain, effect: effectSettings)
        }
        do {
            try checkCaptureFormatForPreparation()
        } catch let pending as ApplicationRoutePending where pending.reason == .formatChange {
            try rebuildCaptureForPreparation()
            try checkCaptureFormatForPreparation()
        }
        return try engine.prepareEdges(sourceKey: sessionToken, ring: source.ringBuffer, connected: connectedSinkUIDs,
                                       target: target, authorization: authorization,
                                       requiresFrames: target.isPlaying)
    }

    func canKeepPlayback(on previous: AudioOutput) -> Bool {
        mode == .mixing && isActive && output.id == previous.id && output.uid == previous.uid
            && connectedSinkUIDs == [previous.uid] && !needsOutputRebind(for: .single(previous))
    }

    func canKeepPlayback(within allowedUIDs: Set<String>, aliveOutputs: [String: AudioOutput]) -> Bool {
        guard mode == .mixing, isActive, !connectedSinkUIDs.isEmpty,
              connectedSinkUIDs.isSubset(of: allowedUIDs) else { return false }
        for uid in connectedSinkUIDs {
            guard let alive = aliveOutputs[uid],
                  let sink = engine.sink(for: uid),
                  sink.isRunning,
                  sink.output.id == alive.id,
                  sink.hasActiveSource(id: sessionToken) else { return false }
        }
        return true
    }

    func checkPreparedOutput(_ target: PlannedSourceNode, edges: [AuxmoAudioEngine.PreparedEdge]) throws -> Bool {
        try checkCaptureFormatForPreparation()
        try validateRoutes(target.playbackRoute)
        for edge in edges { try edge.sink.checkHealth() }
        return edges.allSatisfy { $0.sink.preparedIsReady($0.slot, ring: source.ringBuffer) }
    }

    private func checkCaptureFormatForPreparation() throws {
        guard source.isCapturing, let captureID = source.captureDeviceID, let format = source.activeFormat,
              source.renderState?.fault.load(ordering: .acquiring) != true else {
            throw AudioFailure("应用捕获尚未就绪")
        }
        try ProcessAudioSession.requireMatchingPCM(captured: format, current: sourceHardware.captureFormat(captureID))
    }

    func commitOutput(_ target: PlannedSourceNode, edges: [AuxmoAudioEngine.PreparedEdge], fadePrevious: Bool) {
        let next = Set(target.playbackRoute.playbackDeviceUIDs)
        engine.commitEdges(edges, sourceKey: sessionToken, old: connectedSinkUIDs, new: next, fadePrevious: fadePrevious)
        connectedSinkUIDs = next
        output = target.nominalOutput
        playbackRoute = target.playbackRoute
        activityWatchdog = AudioActivityWatchdog()
    }

    /// 安全暂停不是普通淡出：先切断共享总线中这个应用的所有边，再停捕获。
    func cutPlaybackImmediately() { engine.cutAllEdges(sourceKey: sessionToken) }

    public func switchOutput(to output: AudioOutput, playbackRoute: ApplicationPlaybackRoute) throws {
        let interval = AudioSwitchTrace.begin("SwitchEngineOutput")
        defer { AudioSwitchTrace.end("SwitchEngineOutput", interval) }
        guard let currentDescription = source.description,
              (isActive || isSuspendedForOutputChange) else {
            throw AudioFailure("应用音频会话尚未启动，不能切换输出")
        }
        try validateOutputRoute(output, playbackRoute: playbackRoute)
        try validateRoutes(playbackRoute)
        do {
            // 热路径：进程混音 Tap 与物理输出解耦，仅在共享物理 Sink 总线上做 20ms 交叉淡入淡出重连。
            // 切换输出时不停止捕获回调，避免新捕获聚合预热期间产生空档。
            if source.isCapturing,
               let activeFormat = source.activeFormat,
               let captureID = source.captureDeviceID,
               (try? ProcessAudioSession.requireMatchingPCM(
                   captured: activeFormat,
                   current: sourceHardware.captureFormat(captureID)
               )) != nil {
                if mode == .mixing {
                    source.ringBuffer.setActive(true)
                    try engine.updateSourceEdges(
                        sourceKey: sessionToken,
                        ring: source.ringBuffer,
                        previousSinkUIDs: connectedSinkUIDs,
                        nextSinkUIDs: playbackRoute.playbackDeviceUIDs,
                        fallbackOutput: output
                    )
                    connectedSinkUIDs = Set(playbackRoute.playbackDeviceUIDs)
                }
                self.output = output
                self.playbackRoute = playbackRoute
                return
            }

            // 只有捕获格式真实变化时才重建捕获流；设备目标变化本身由上面的 Sink 交叉切换处理。
            engine.detachAllEdges(sourceKey: sessionToken, sinkUIDs: connectedSinkUIDs)
            connectedSinkUIDs.removeAll()
            try source.stopCapture()

            let nextDescription = try AudioAppSource.makeTapDescription(
                group: group,
                tapDeviceUID: "",
                mode: mode,
                suspended: false,
                excludedPID: engine.excludedPID
            )
            nextDescription.uuid = currentDescription.uuid
            nextDescription.muteBehavior = currentDescription.muteBehavior
            try source.updateTap(nextDescription)
            try source.startCapture(mode: mode, gain: muted ? 0 : gain, effect: effectSettings)
            if mode == .mixing {
                try engine.updateSourceEdges(
                    sourceKey: sessionToken,
                    ring: source.ringBuffer,
                    previousSinkUIDs: [],
                    nextSinkUIDs: playbackRoute.playbackDeviceUIDs,
                    fallbackOutput: output
                )
                connectedSinkUIDs = Set(playbackRoute.playbackDeviceUIDs)
            }
            activityWatchdog = AudioActivityWatchdog()
            self.output = output
            self.playbackRoute = playbackRoute
        } catch {
            if mode == .mixing {
                do { try suspendForOutputChange() }
                catch let cleanupError {
                    throw AudioResourceFailures([error, cleanupError], operation: "切换应用输出")
                }
            } else {
                do { try stop() }
                catch let cleanupError {
                    throw AudioResourceFailures([error, cleanupError], operation: "切换应用输出")
                }
            }
            throw error
        }
    }

    public func setGain(_ value: Float) throws {
        guard value.isFinite, (0...1).contains(value) else {
            throw AudioFailure("应用增益必须在 0～100% 之间")
        }
        gain = value
        publishGain()
    }

    public func setMuted(_ value: Bool) {
        muted = value
        publishGain()
    }

    public func setSafetyMute(_ value: Bool) throws {
        guard mode == .metering, let current = source.description else { return }
        let description = try AudioAppSource.makeTapDescription(
            group: group,
            tapDeviceUID: playbackRoute.tapDeviceUID,
            mode: mode,
            suspended: current.deviceUID == nil,
            excludedPID: engine.excludedPID
        )
        description.uuid = current.uuid
        description.muteBehavior = value ? .muted : .unmuted
        do {
            try source.updateTap(description)
        } catch {
            throw HAL.operationFailure(error, operation: "更新全局安全静音")
        }
    }

    private func publishGain() {
        source.renderState?.target.store((muted ? Float(0) : gain).bitPattern, ordering: .relaxed)
    }

    public func setEffect(_ settings: AppAudioEffectSettings?) {
        effectSettings = mode == .mixing ? settings : nil
        source.renderState?.setEffect(effectSettings)
    }

    public func checkHealth(expectingAudio: Bool = true) throws {
        guard isActive,
              source.renderState?.captureEnabled.load(ordering: .acquiring) == true,
              let captureID = source.captureDeviceID else {
            throw AudioFailure("音频接管未成功启动，正在重试释放残留资源")
        }
        try validateRoutes(playbackRoute)
        let actualCapture = try sourceHardware.captureFormat(captureID)
        guard let activeFormat = source.activeFormat else {
            throw AudioFailure("音频会话缺少已确认的捕获格式")
        }
        try ProcessAudioSession.requireMatchingPCM(captured: activeFormat, current: actualCapture)
        if source.renderState?.fault.load(ordering: .relaxed) == true {
            throw AudioFailure("实时捕获缓冲布局不匹配，已请求停止接管")
        }
        if mode == .mixing {
            try engine.checkSinkHealth(sourceKey: sessionToken, sinkUIDs: connectedSinkUIDs)
        }
        if let state = source.renderState,
           activityWatchdog.isStalled(expectingAudio: expectingAudio,
                                      callbacks: state.callbacks.load(ordering: .relaxed),
                                      at: Date()) {
            throw AudioFailure("未收到音频回调，请检查录制授权和应用播放状态")
        }
    }

    public func stop() throws {
        let interval = AudioSwitchTrace.begin("StopEngineSession")
        defer { AudioSwitchTrace.end("StopEngineSession", interval) }
        engine.detachAllEdges(sourceKey: sessionToken, sinkUIDs: connectedSinkUIDs)
        connectedSinkUIDs.removeAll()
        try source.stop()
        effectSettings = nil
        engine.unregisterSession(self)
    }

    private func validateOutputRoute(_ output: AudioOutput, playbackRoute: ApplicationPlaybackRoute) throws {
        guard !output.isAggregate || output.isAuxmoMultiOutput else {
            throw AudioFailure("第三方聚合输出暂不支持 APP 独立音量或实时电平")
        }
        let targets = playbackRoute.playbackDeviceUIDs
        guard !targets.isEmpty, Set(targets).count == targets.count else {
            throw AudioFailure("应用音频路由缺少有效输出目标")
        }
        if mode == .mixing {
            try engine.validateSinkTargets(route: playbackRoute, fallbackOutput: output)
        } else if !output.isAuxmoMultiOutput {
            try engine.validateSinkTargets(route: .single(output), fallbackOutput: output)
        }
    }

    private func validateRoutes(_ route: ApplicationPlaybackRoute) throws {
        let routes = try sourceHardware.processRoutes(group)
        guard route.acceptsActiveProcessRoutes(routes) else {
            let actual = routes.filter(\.isRunningOutput).flatMap(\.deviceUIDs).joined(separator: ",")
            throw ApplicationRoutePending(detail: "expected=\(route.sourceOutputUID); actual=\(actual)")
        }
    }
}
