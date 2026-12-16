import CoreAudio
import Foundation

/// 应用音频控制面唯一的资源入口。持有会话直到 HAL 明确释放，规划器只提供意图，不接触句柄。
@MainActor
public final class AudioSessionCoordinator {
    public typealias Factory = @MainActor (AudioProcessGroup, AudioOutput, ApplicationPlaybackRoute?, ApplicationAudioMode) -> any ApplicationAudioSession

    public enum Event {
        case released(String)
        case waitingForDevices(String)
        case outputChanged(String)
        case mixerConflict(String)
        case failure(String, String)
        case sinkFailure(String, String)
        case outputSwitch(AudioOutputSwitchEvent)
    }

    private struct ProcessRecovery {
        let sessionID: ObjectIdentifier
        let group: AudioProcessGroup
        let route: ApplicationPlaybackRoute
        let storedRoute: AppAudioRoute
    }

    private struct AuthorizedUserSwitch {
        let intent: OutputRoutingIntent
        let previousOutput: AudioOutput?
        let keepPreviousPermitted: Bool
    }

    private struct PreparedSessionEntry {
        let id: String
        let session: EngineApplicationSession
        var target: PlannedSourceNode
        var edges: [AuxmoAudioEngine.PreparedEdge]
    }

    private struct OutputSwitchTransaction {
        let generation: UInt64
        let policy: AudioOutputSwitchEvent.Policy
        let startedAt: TimeInterval
        let deadline: TimeInterval
        let expectedOutput: AudioOutput
        let previousOutput: AudioOutput?
        let rewriteSystemRouteOnRollback: Bool
        var previousPermissionRevoked: Bool
        let authorization: SinkSwitchAuthorization
        var entries: [PreparedSessionEntry]
        var recordedFirstCallback: Bool

        var targetSinkUIDs: [String] {
            Array(Set(entries.flatMap { $0.target.playbackRoute.playbackDeviceUIDs })).sorted()
        }

        var allPreparedEdges: [AuxmoAudioEngine.PreparedEdge] {
            entries.flatMap(\.edges)
        }
    }

    private let engine: AuxmoAudioEngine
    public let routing: OutputRoutingController
    private let makeSession: Factory
    private let now: () -> Date
    private let monotonicNow: () -> TimeInterval
    /// 输出回调准备的初始预算（1 秒）；由单调时钟控制，不受系统墙钟回拨影响，也不因重复通知续期。
    public var outputSwitchTimeout: TimeInterval = 1.0
    public private(set) var sessions: [String: any ApplicationAudioSession] = [:]
    public private(set) var cleanupErrors: [String: String] = [:]
    /// 只读健康检查独立计时。输出边重新提交不代表失效对象已能读取，不能重置这个期限。
    private var healthReadDeadline: [String: TimeInterval] = [:]
    private var routeWaitSince: [String: TimeInterval] = [:]
    private var pendingReapplies: [String: OutputRoutingIntent] = [:]
    private var processRecoveries: [String: ProcessRecovery] = [:]
    private var observedPhysicalOutputs: [String: AudioOutput] = [:]
    private var switchGeneration: UInt64 = 0
    private var authorizedUserSwitch: AuthorizedUserSwitch?
    private var activeRollbackIntent: OutputRoutingIntent?
    private var rollbackPreviousOutput: AudioOutput?
    private struct FailedSwitchRetryKey: Hashable {
        let outputID: AudioDeviceID
        let targetDeviceIDs: [String: AudioDeviceID]
        let appIDs: Set<String>
    }

    private struct FailedSwitchRetryState {
        let firstFailedAt: TimeInterval
        var retryAfter: TimeInterval
        var failures: Int
    }

    private var activeSwitch: OutputSwitchTransaction?
    private var failedSwitchRetries: [FailedSwitchRetryKey: FailedSwitchRetryState] = [:]
    public private(set) var outputSwitchEvents: [AudioOutputSwitchEvent] = []
    public var onResourcesChanged: (() -> Void)?
    public var onEvent: ((Event) -> Void)?
    public private(set) var plan: AudioGraphPlan = .empty

    public init(engine: AuxmoAudioEngine, routing: OutputRoutingController,
                now: @escaping () -> Date,
                monotonicNow: (() -> TimeInterval)? = nil,
                makeSession: @escaping Factory) {
        self.engine = engine
        self.routing = routing
        self.now = now
        self.monotonicNow = monotonicNow ?? { now().timeIntervalSinceReferenceDate }
        self.makeSession = makeSession
        routing.localPlaybackOnConfirmedRoute = { [weak self] in
            guard let self, let confirmed = self.routing.state.confirmed else { return false }
            let physical = Set(confirmed.aggregate?.outputs.map(\.uid) ?? [confirmed.output.uid])
            // 只读计量和独立路由到其他设备的会话不参与默认输出抢占判断。
            return self.sessions.values.contains {
                $0.mode == .mixing && $0.isActive && !physical.isDisjoint(with: $0.playbackRoute.playbackDeviceUIDs)
            }
        }
        routing.beforeRouteMutation = { [weak self] requested in
            guard let self else { return }
            self.discardProcessRecovery()
            try self.prepareForSystemRouteMutation(requested)
            self.resetRouteWait()
        }
    }

    public var excludedPID: Int32 { engine.excludedPID }
    public var hasPendingOutputSwitch: Bool { activeSwitch != nil }

    /// 只有经 Auxmo 用户显式发起（或正在合法回滚到旧单设备）且旧物理设备仍在线时，才允许切换期间保留旧边播放。
    public var allowsKeepPreviousDuringSystemSwitch: Bool {
        if let tx = activeSwitch {
            if tx.policy == .keepPreviousUntilReady && !tx.previousPermissionRevoked {
                return tx.previousOutput.map(isPhysicalOutputAlive) ?? true
            }
            return false
        }
        if let auth = authorizedUserSwitch, auth.keepPreviousPermitted,
           let previous = auth.previousOutput, isPhysicalOutputAlive(previous) {
            return true
        }
        if activeRollbackIntent != nil, let previous = rollbackPreviousOutput, isPhysicalOutputAlive(previous) {
            return true
        }
        return false
    }

    public var diagnosticSnapshot: AudioEngineDiagnosticSnapshot {
        let base = engine.diagnosticSnapshot
        return AudioEngineDiagnosticSnapshot(
            activeSourceCount: base.activeSourceCount,
            activeSinkCount: base.activeSinkCount,
            activeEdgeCount: base.activeEdgeCount,
            sinks: base.sinks,
            explanations: base.explanations,
            outputSwitchEvents: outputSwitchEvents.isEmpty ? nil : outputSwitchEvents
        )
    }

    /// 只有 Auxmo 内用户显式发起的切换请求才具备保留旧边资格；系统设置或被动事件绝不授予。
    public func authorizeUserOutputSwitch(_ intent: OutputRoutingIntent, globalSafetyMute: Bool = false) {
        activeRollbackIntent = nil
        rollbackPreviousOutput = nil
        failedSwitchRetries.removeAll()

        var candidatePrevious: AudioOutput?
        if let existing = activeSwitch {
            let canCarryPrevious = !globalSafetyMute
                && existing.policy == .keepPreviousUntilReady
                && !existing.previousPermissionRevoked
                && !intent.isSimultaneous
                && intent.memberUIDs.count == 1
                && existing.previousOutput.map { prev in
                    prev.uid != intent.memberUIDs[0]
                        && isPhysicalOutputAlive(prev)
                        && allActiveMixingEngineSessionsCanKeep(on: prev)
                } == true
            if canCarryPrevious {
                candidatePrevious = existing.previousOutput
            }
            // A → B → C：立即撤销 B 的候选出声资格；若 A 仍合法在线则保留 A 等待 C。
            cancelActiveSwitch(reason: "新输出切换取代旧事务", cutPrevious: !canCarryPrevious)
        } else if !globalSafetyMute,
                  !intent.isSimultaneous,
                  intent.memberUIDs.count == 1,
                  let confirmed = routing.state.confirmed,
                  !confirmed.output.isAggregate,
                  intent.memberUIDs[0] != confirmed.output.uid,
                  isPhysicalOutputAlive(confirmed.output),
                  allActiveMixingEngineSessionsCanKeep(on: confirmed.output) {
            candidatePrevious = confirmed.output
        }

        authorizedUserSwitch = AuthorizedUserSwitch(
            intent: intent,
            previousOutput: candidatePrevious,
            keepPreviousPermitted: candidatePrevious != nil
        )
    }

    private func isPhysicalOutputAlive(_ output: AudioOutput) -> Bool {
        observedPhysicalOutputs[output.uid]?.id == output.id && routing.isOutputAuthorizedToPlay(output)
    }

    private func allActiveMixingEngineSessionsCanKeep(on previous: AudioOutput) -> Bool {
        let activeEngineSessions = sessions.values.compactMap { $0 as? EngineApplicationSession }
            .filter { $0.mode == .mixing && $0.isActive }
        guard !activeEngineSessions.isEmpty else { return true }
        return activeEngineSessions.allSatisfy { $0.canKeepPlayback(on: previous) }
    }

    /// 设备清单登记不触发 HAL 操作；协调器按身份差异明确下发撤销、迁移或离线回收。
    public func observePhysicalOutputs(_ outputs: [AudioOutput]) {
        let observed = Dictionary(outputs.filter { !$0.isAggregate }.map { ($0.uid, $0) },
                                  uniquingKeysWith: { _, latest in latest })
        observedPhysicalOutputs = observed
        engine.updatePhysicalOutputs(outputs)

        // 检查在途切换事务的旧边许可与候选目标身份：
        // - 旧设备掉线：立即撤销旧边继续播放许可并硬切断旧边；
        // - 目标设备彻底离线：回滚到仍合法的旧路由；
        // - 目标设备仍在线但换了新 HAL 句柄（如蓝牙重连重排 ID）：取消旧句柄事务并保留用户目标授权，由下一轮用新句柄重开事务，绝不回滚覆盖用户选择。
        if var tx = activeSwitch {
            if tx.policy == .keepPreviousUntilReady, !tx.previousPermissionRevoked,
               let prev = tx.previousOutput, !isPhysicalOutputAlive(prev) {
                tx.previousPermissionRevoked = true
                activeSwitch = tx
                for entry in tx.entries {
                    engine.sink(for: prev.uid)?.cutSource(id: entry.session.sourceKey)
                }
            }
            let targetOffline = tx.allPreparedEdges.contains { edge in
                observed[edge.uid] == nil
            }
            let targetRenumbered = !targetOffline && tx.allPreparedEdges.contains { edge in
                observed[edge.uid]?.id != edge.deviceID
            }
            if targetOffline {
                rollbackActiveSwitch(reason: "目标物理设备已断开")
            } else if targetRenumbered {
                let canKeepPrevious = tx.policy == .keepPreviousUntilReady
                    && !tx.previousPermissionRevoked
                    && tx.previousOutput.map { observed[$0.uid]?.id == $0.id } == true
                let preservedPrevious = canKeepPrevious ? tx.previousOutput : nil
                let targetIntent = routing.state.confirmed?.intent
                    ?? (tx.targetSinkUIDs.count == 1 ? .single(tx.targetSinkUIDs[0]) : nil)
                cancelActiveSwitch(reason: "目标物理设备句柄变更，等待新句柄重新准备", cutPrevious: !canKeepPrevious)
                if let targetIntent, let preservedPrevious {
                    authorizedUserSwitch = AuthorizedUserSwitch(
                        intent: targetIntent,
                        previousOutput: preservedPrevious,
                        keepPreviousPermitted: true
                    )
                }
                failedSwitchRetries = failedSwitchRetries.filter { key, _ in
                    key.appIDs.isDisjoint(with: Set(tx.entries.map(\.id)))
                }
            }
        }
        if !failedSwitchRetries.isEmpty {
            failedSwitchRetries = failedSwitchRetries.filter { key, _ in
                !key.targetDeviceIDs.contains { uid, deviceID in
                    observed[uid]?.id != deviceID
                }
            }
        }
        if let auth = authorizedUserSwitch, auth.keepPreviousPermitted,
           let prev = auth.previousOutput, !isPhysicalOutputAlive(prev) {
            authorizedUserSwitch = AuthorizedUserSwitch(intent: auth.intent, previousOutput: nil, keepPreviousPermitted: false)
            for (id, session) in Array(sessions) where cleanupErrors[id] == nil {
                if let engineSession = session as? EngineApplicationSession, engineSession.mode == .mixing {
                    engineSession.cutPlaybackImmediately()
                    _ = preserveMixingSession(id)
                }
            }
        }

        for previous in engine.boundPhysicalOutputs {
            do {
                if let current = observed[previous.uid] {
                    if current.id != previous.id { try engine.migrateSink(to: current) }
                } else {
                    // 离线后不会再有回调，不等待已经不可能完成的淡出。
                    try engine.retireSink(uid: previous.uid)
                }
            } catch { onEvent?(.sinkFailure(previous.uid, error.localizedDescription)) }
        }
        releaseIdleSinks()
    }

    public func publishPlan(_ world: AudioEngineWorld) {
        plan = engine.compilePlan(world)
    }

    public func resetRouteWait(for id: String? = nil) {
        if let id {
            routeWaitSince.removeValue(forKey: id)
            // 仅清零涉及该应用的退避状态；其他健康应用完成常规刷新绝不能抹掉失败应用的重试冷却。
            failedSwitchRetries = failedSwitchRetries.filter { !$0.key.appIDs.contains(id) }
        } else {
            routeWaitSince.removeAll()
            failedSwitchRetries.removeAll()
        }
    }

    public func queueReapply(_ id: String, on intent: OutputRoutingIntent) { pendingReapplies[id] = intent }

    public func discardReapply(for id: String? = nil) {
        if let id { pendingReapplies.removeValue(forKey: id) }
        else { pendingReapplies.removeAll() }
    }

    public func takeReapplies(on intent: OutputRoutingIntent) -> [String] {
        let matches = pendingReapplies.filter { $0.value == intent }.keys.sorted()
        pendingReapplies.removeAll()
        for id in matches { resetRouteWait(for: id) }
        return matches
    }

    public func rememberProcessRecovery(for id: String, storedRoute: AppAudioRoute) -> Bool {
        guard let session = sessions[id], session.mode == .mixing,
              !session.group.bundleID.isEmpty, cleanupErrors[id] == nil else { return false }
        processRecoveries[id] = ProcessRecovery(sessionID: ObjectIdentifier(session), group: session.group,
                                                route: session.playbackRoute, storedRoute: storedRoute)
        return true
    }

    public func discardProcessRecovery(for id: String? = nil) {
        if let id { processRecoveries.removeValue(forKey: id) }
        else { processRecoveries.removeAll() }
    }

    public var hasProcessRecovery: Bool { !processRecoveries.isEmpty }

    public func takeVerifiedProcessRecoveries(in world: AudioEngineWorld) -> [String] {
        guard !processRecoveries.isEmpty, world.routeConfigurationAvailable, world.audioSnapshot != nil,
              world.captureAccess.allowsApplicationAudio, !world.hasMixerConflict,
              !world.routingBusy, !world.routingFailed, world.processReadError == nil,
              let confirmed = world.confirmedRoute else { return [] }
        var recoveryWorld = world
        for id in processRecoveries.keys { recoveryWorld.mixStates[id]?.recoverProcessReadFailure() }
        let preview = AudioGraphPlanner.compile(recoveryWorld)
        var recovered: [String] = []
        for (id, recovery) in processRecoveries {
            guard case .processRead = world.mixStates[id]?.failureReason else {
                discardProcessRecovery(for: id)
                continue
            }
            guard cleanupErrors[id] == nil,
                  let target = preview.sources[id], !target.suspended,
                  target.group.id == recovery.group.id, target.group.bundleID == recovery.group.bundleID,
                  Set(target.group.objectIDs) == Set(recovery.group.objectIDs),
                  let session = sessions[id], ObjectIdentifier(session) == recovery.sessionID,
                  session.isSuspendedForOutputChange, !session.isActive,
                  confirmed.output.uid == recovery.route.sourceOutputUID,
                  (world.storedRoutes["bundle:\(target.group.bundleID)"] ?? .allOutputs) == recovery.storedRoute,
                  target.playbackRoute == recovery.route else { continue }
            discardProcessRecovery(for: id)
            resetRouteWait(for: id)
            recovered.append(id)
        }
        return recovered.sorted()
    }

    public func reconcile(_ world: AudioEngineWorld, only id: String? = nil) {
        publishPlan(world)

        if engine.isGlobalSafetyMuted != world.globalSafetyMute {
            engine.setGlobalSafetyMuted(world.globalSafetyMute)
        }

        // 先校验全局安全与系统状态：一旦失信、静音、冲突或撤权，立即取消待提交切换并硬切断旧播放。
        if activeSwitch != nil {
            if world.globalSafetyMute || world.routingFailed || world.audioSnapshot == nil
                || world.processReadError != nil || !world.captureAccess.allowsApplicationAudio
                || !world.routeConfigurationAvailable || world.hasMixerConflict {
                cancelActiveSwitch(reason: "安全或系统状态变化中断切换", cutPrevious: true)
            }
        }

        let directives = plan.sessionDirectives

        // 单应用局部协调（如切设备期间调单个 App 的音量/静音/音效）：
        // 若该 App 就在当前在途批量事务内且目标路由与进程身份未变，仅原位更新参数，绝不拆散整批切换。
        if let onlyID = id, var tx = activeSwitch,
           let entryIndex = tx.entries.firstIndex(where: { $0.id == onlyID }),
           case .apply(let target)? = directives[onlyID],
           !target.suspended,
           target.mode == .mixing,
           tx.entries[entryIndex].session === sessions[onlyID],
           tx.entries[entryIndex].target.group.objectIDs == target.group.objectIDs,
           tx.entries[entryIndex].target.playbackRoute == target.playbackRoute,
           tx.entries[entryIndex].target.nominalOutput.id == target.nominalOutput.id,
           tx.entries[entryIndex].target.nominalOutput.uid == target.nominalOutput.uid {
            tx.entries[entryIndex].target = target
            do {
                try applyParameters(to: tx.entries[entryIndex].session, target: target)
                activeSwitch = tx
            } catch {
                rollbackActiveSwitch(reason: error.localizedDescription)
            }
            releaseIdleSinks()
            return
        }

        // 若单应用协调触及在途切换事务的结构变化（增减切换成员、换目标或停会话），自动升格为全量批协调，
        // 避免拿单条目标集合去比对整批事务而意外拆散其他应用。
        let effectiveOnlyID: String?
        if let onlyID = id, activeSwitch != nil {
            let affectsBatch: Bool
            if activeSwitch?.entries.contains(where: { $0.id == onlyID }) == true {
                affectsBatch = true
            } else if case .apply(let target)? = directives[onlyID],
                      let engineSession = sessions[onlyID] as? EngineApplicationSession,
                      !target.suspended, engineSession.mode == .mixing, target.mode == .mixing,
                      (engineSession.group.objectIDs != target.group.objectIDs
                       || needsEngineOutputTransition(engineSession, target: target)) {
                affectsBatch = true
            } else {
                affectsBatch = false
            }
            effectiveOnlyID = affectsBatch ? nil : onlyID
        } else {
            effectiveOnlyID = id
        }

        if effectiveOnlyID == nil {
            for key in Array(sessions.keys) where directives[key] == nil && cleanupErrors[key] == nil {
                if activeSwitch?.entries.contains(where: { $0.id == key }) == true {
                    cancelActiveSwitch(reason: "应用流已退出", cutPrevious: activeSwitch?.policy != .keepPreviousUntilReady)
                }
                stop(key)
            }
        }

        var switchingEngineTargets: [(EngineApplicationSession, PlannedSourceNode)] = []

        for (key, action) in directives.sorted(by: { $0.key < $1.key }) where effectiveOnlyID == nil || key == effectiveOnlyID {
            switch action {
            case .keep:
                break
            case .preserveMuted:
                if activeSwitch?.entries.contains(where: { $0.id == key }) == true {
                    cancelActiveSwitch(reason: "会话进入静音保持", cutPrevious: true)
                }
                preserveMixingSession(key, hardCut: true)
            case .release(let reason):
                if activeSwitch?.entries.contains(where: { $0.id == key }) == true {
                    cancelActiveSwitch(reason: "会话释放", cutPrevious: true)
                }
                switch reason {
                case .ordinary: break
                case .outputChanged: onEvent?(.outputChanged(key))
                case .mixerConflict: onEvent?(.mixerConflict(key))
                case .failure(let message): onEvent?(.failure(key, message))
                }
                stop(key)
            case .apply(let target):
                if let engineSession = sessions[key] as? EngineApplicationSession,
                   !target.suspended,
                   engineSession.mode == .mixing,
                   target.mode == .mixing {
                    if engineSession.group.objectIDs != target.group.objectIDs {
                        // 进程集合变化必须先硬切断并更新 Tap 进程列表，再走统一的三段式事务等待首回调，绝不绕过门槛。
                        if activeSwitch?.entries.contains(where: { $0.id == key }) == true {
                            cancelActiveSwitch(reason: "应用进程集合变化", cutPrevious: true)
                        }
                        do {
                            engineSession.cutPlaybackImmediately()
                            try engineSession.suspendForOutputChange()
                            try updateProcesses(engineSession, group: target.group, id: key)
                        } catch {
                            let failed = recordSessionFailure(error, for: key)
                            if let pending = error as? ApplicationRoutePending, pending.reason != .formatChange, !failed {
                                continue
                            }
                            preserveMixingSession(key, hardCut: true)
                            continue
                        }
                        switchingEngineTargets.append((engineSession, target))
                    } else if needsEngineOutputTransition(engineSession, target: target) {
                        switchingEngineTargets.append((engineSession, target))
                    } else {
                        if activeSwitch?.entries.contains(where: { $0.id == key }) == true {
                            cancelActiveSwitch(reason: "会话状态变化", cutPrevious: true)
                        }
                        applyImmediate(target)
                    }
                } else {
                    if activeSwitch?.entries.contains(where: { $0.id == key }) == true {
                        cancelActiveSwitch(reason: "会话状态变化", cutPrevious: true)
                    }
                    applyImmediate(target)
                }
            }
        }

        // 若此前在等待回滚恢复旧路由且当前全部会话已经稳定在原设备上，清理回滚标记。
        if switchingEngineTargets.isEmpty, activeSwitch == nil,
           let rollback = activeRollbackIntent,
           world.confirmedRoute?.intent == rollback, !world.routingBusy {
            activeRollbackIntent = nil
            rollbackPreviousOutput = nil
        }

        if !switchingEngineTargets.isEmpty {
            if world.globalSafetyMute {
                // 全局安全静音期间切设备不创建也不反复拆建候选 Sink；硬切断旧边并保留静音 Tap，解除静音后再统一接通新设备。
                for (session, target) in switchingEngineTargets {
                    _ = try? applyParameters(to: session, target: target)
                    _ = preserveMixingSession(target.applicationID, hardCut: true)
                }
            } else {
                reconcileOutputSwitchBatch(switchingEngineTargets, in: world)
            }
        } else if activeSwitch != nil, effectiveOnlyID == nil, !world.routingBusy {
            cancelActiveSwitch(reason: "目标切换不再需要", cutPrevious: false)
        }

        releaseIdleSinks()
    }

    private func needsEngineOutputTransition(_ session: EngineApplicationSession, target: PlannedSourceNode) -> Bool {
        session.output.uid != target.nominalOutput.uid
            || session.output.id != target.nominalOutput.id
            || session.playbackRoute != target.playbackRoute
            || session.isSuspendedForOutputChange
            || session.needsOutputRebind(for: target.playbackRoute)
    }

    private func reconcileOutputSwitchBatch(_ batch: [(EngineApplicationSession, PlannedSourceNode)],
                                            in world: AudioEngineWorld) {
        if var tx = activeSwitch {
            let matchesCurrentBatch = tx.entries.count == batch.count
                && tx.expectedOutput.id == world.confirmedRoute?.output.id
                && tx.expectedOutput.uid == world.confirmedRoute?.output.uid
                && zip(tx.entries, batch).allSatisfy { entry, next in
                    entry.id == next.1.applicationID
                        && entry.session === next.0
                        && entry.target.group.objectIDs == next.1.group.objectIDs
                        && entry.target.playbackRoute == next.1.playbackRoute
                        && entry.target.nominalOutput.id == next.1.nominalOutput.id
                        && entry.target.nominalOutput.uid == next.1.nominalOutput.uid
                }
            if matchesCurrentBatch {
                // 同步最新音量/静音/音效参数，然后推进就绪证据检查。
                for index in tx.entries.indices {
                    tx.entries[index].target = batch[index].1
                    do { try applyParameters(to: tx.entries[index].session, target: batch[index].1) }
                    catch {
                        rollbackActiveSwitch(reason: error.localizedDescription)
                        return
                    }
                }
                activeSwitch = tx
                advanceActiveSwitch(in: world)
                return
            }
            let keepPrev = tx.policy == .keepPreviousUntilReady && !tx.previousPermissionRevoked
            cancelActiveSwitch(reason: "目标切换集合变化", cutPrevious: !keepPrev)
        }

        // 持续启动失败退避保护：按目标设备句柄与应用批次分别保存冷却期，互不覆盖。
        if let confirmed = world.confirmedRoute {
            let targets = Set(batch.flatMap { $0.1.playbackRoute.playbackDeviceUIDs })
            let batchAppIDs = Set(batch.map { $0.1.applicationID })
            var currentIDs: [String: AudioDeviceID] = [:]
            for uid in targets {
                currentIDs[uid] = observedPhysicalOutputs[uid]?.id ?? (!confirmed.output.isAggregate && confirmed.output.uid == uid ? confirmed.output.id : 0)
            }
            let key = FailedSwitchRetryKey(outputID: confirmed.output.id, targetDeviceIDs: currentIDs, appIDs: batchAppIDs)
            if let retry = failedSwitchRetries[key], monotonicNow() < retry.retryAfter {
                return
            }
        }

        beginOutputSwitch(batch, in: world)
    }

    private func beginOutputSwitch(_ batch: [(EngineApplicationSession, PlannedSourceNode)],
                                   in world: AudioEngineWorld) {
        guard let confirmed = world.confirmedRoute else { return }

        // 决定本代事务是否获准在准备期间保留旧边继续播放。
        let policy: AudioOutputSwitchEvent.Policy
        let previousOutput: AudioOutput?
        let rewriteSystemRouteOnRollback: Bool

        if !world.globalSafetyMute,
           let auth = authorizedUserSwitch,
           auth.keepPreviousPermitted,
           auth.intent == confirmed.intent,
           let prev = auth.previousOutput,
           isPhysicalOutputAlive(prev),
           batch.allSatisfy({ $0.0.canKeepPlayback(on: prev) }) {
            policy = .keepPreviousUntilReady
            previousOutput = prev
            rewriteSystemRouteOnRollback = true
            // 授权已移交给本代事务；此后旧设备掉线只由事务撤销旧边许可，不再误伤新候选边。
            authorizedUserSwitch = nil
        } else {
            // 其余路径（含多设备组内任何路由缩小/被动变化）绝不保留可能已被排除的旧扬声器，直接硬切断等待新边就绪。
            if authorizedUserSwitch?.intent == confirmed.intent {
                authorizedUserSwitch = nil
            }
            policy = .suspendImmediately
            previousOutput = nil
            rewriteSystemRouteOnRollback = false
        }

        if policy == .suspendImmediately {
            for (session, _) in batch {
                session.cutPlaybackImmediately()
            }
        }

        switchGeneration &+= 1
        let generation = switchGeneration
        let startedAt = monotonicNow()
        let deadline = startedAt + max(0, outputSwitchTimeout)
        let authorization = SinkSwitchAuthorization()
        let targets = Array(Set(batch.flatMap { $0.1.playbackRoute.playbackDeviceUIDs })).sorted()
        recordOutputSwitchEvent(generation: generation, policy: policy, stage: .prepare,
                                elapsedMilliseconds: 0, targets: targets, reason: nil)

        var entries: [PreparedSessionEntry] = []
        do {
            for (session, target) in batch {
                try applyParameters(to: session, target: target)
                let edges = try session.prepareOutput(target, authorization: authorization)
                entries.append(PreparedSessionEntry(id: target.applicationID, session: session,
                                                    target: target, edges: edges))
            }
        } catch {
            engine.cancelPreparedEdges(entries.flatMap(\.edges))
            let temp = OutputSwitchTransaction(
                generation: generation, policy: policy, startedAt: startedAt, deadline: deadline,
                expectedOutput: confirmed.output, previousOutput: previousOutput,
                rewriteSystemRouteOnRollback: rewriteSystemRouteOnRollback,
                previousPermissionRevoked: false, authorization: authorization,
                entries: batch.map { PreparedSessionEntry(id: $0.1.applicationID, session: $0.0, target: $0.1, edges: []) },
                recordedFirstCallback: false
            )
            activeSwitch = temp
            rollbackActiveSwitch(reason: error.localizedDescription)
            return
        }

        activeSwitch = OutputSwitchTransaction(
            generation: generation, policy: policy, startedAt: startedAt, deadline: deadline,
            expectedOutput: confirmed.output, previousOutput: previousOutput,
            rewriteSystemRouteOnRollback: rewriteSystemRouteOnRollback,
            previousPermissionRevoked: false, authorization: authorization,
            entries: entries, recordedFirstCallback: false
        )
        advanceActiveSwitch(in: world)
    }

    private func advanceActiveSwitch(in world: AudioEngineWorld) {
        guard var tx = activeSwitch else { return }

        // 严格先判截止时间：超时之后迟到的首回调或预热证据绝不允许提交过期事务。
        if monotonicNow() >= tx.deadline {
            rollbackActiveSwitch(reason: "目标输出未在期限内确认回调就绪")
            return
        }

        if tx.policy == .keepPreviousUntilReady, !tx.previousPermissionRevoked,
           let prev = tx.previousOutput, !isPhysicalOutputAlive(prev) {
            tx.previousPermissionRevoked = true
            for entry in tx.entries {
                engine.sink(for: prev.uid)?.cutSource(id: entry.session.sourceKey)
            }
        }

        var allReady = true
        for index in tx.entries.indices {
            let entry = tx.entries[index]
            if !tx.recordedFirstCallback,
               entry.edges.contains(where: { $0.sink.preparedHasCallback($0.slot) }) {
                tx.recordedFirstCallback = true
                recordOutputSwitchEvent(
                    generation: tx.generation, policy: tx.policy, stage: .firstCallback,
                    elapsedMilliseconds: elapsedMs(since: tx.startedAt),
                    targets: tx.targetSinkUIDs, reason: nil
                )
            }
            do {
                let ready = try entry.session.checkPreparedOutput(entry.target, edges: entry.edges)
                if !ready { allReady = false }
            } catch let pending as ApplicationRoutePending where pending.reason == .formatChange {
                // 切默认输出引起 Tap 采样率或格式变化（如 48kHz ↔ 44.1kHz）：在同代事务内重建捕获与候选边。
                do {
                    engine.cancelPreparedEdges(entry.edges)
                    try entry.session.rebuildCaptureForPreparation()
                    let rebuilt = try entry.session.prepareOutput(entry.target, authorization: tx.authorization)
                    tx.entries[index].edges = rebuilt
                    allReady = false
                } catch {
                    activeSwitch = tx
                    rollbackActiveSwitch(reason: error.localizedDescription)
                    return
                }
            } catch is ApplicationRoutePending {
                allReady = false
            } catch {
                activeSwitch = tx
                rollbackActiveSwitch(reason: error.localizedDescription)
                return
            }
        }

        activeSwitch = tx

        // HAL 校验本身可能耗时并跨过截止时间；提交前必须做最后一次过期复核，绝不提交过期代际。
        if monotonicNow() >= tx.deadline {
            rollbackActiveSwitch(reason: "目标输出未在期限内确认回调就绪")
            return
        }

        if allReady {
            commitActiveSwitch()
        }
    }

    private func commitActiveSwitch() {
        guard let tx = activeSwitch else { return }
        activeSwitch = nil
        authorizedUserSwitch = nil
        activeRollbackIntent = nil
        rollbackPreviousOutput = nil
        let committedAppIDs = Set(tx.entries.map(\.id))
        failedSwitchRetries = failedSwitchRetries.filter { $0.key.appIDs.isDisjoint(with: committedAppIDs) }

        // 同一控制步骤发布本代提交门：所有目标边在各自下一轮回调中开始淡入。
        tx.authorization.committed.store(true, ordering: .releasing)
        let fadePrevious = tx.policy == .keepPreviousUntilReady && !tx.previousPermissionRevoked
        for entry in tx.entries {
            entry.session.commitOutput(entry.target, edges: entry.edges, fadePrevious: fadePrevious)
            resetRouteWait(for: entry.id)
        }
        recordOutputSwitchEvent(
            generation: tx.generation, policy: tx.policy, stage: .commit,
            elapsedMilliseconds: elapsedMs(since: tx.startedAt),
            targets: tx.targetSinkUIDs, reason: nil
        )
    }

    private func rollbackActiveSwitch(reason: String) {
        guard let tx = activeSwitch else { return }
        activeSwitch = nil
        authorizedUserSwitch = nil

        let canRestorePrevious: Bool
        if tx.policy == .keepPreviousUntilReady, !tx.previousPermissionRevoked {
            if tx.rewriteSystemRouteOnRollback,
               let prev = tx.previousOutput,
               isPhysicalOutputAlive(prev),
               tx.entries.allSatisfy({ $0.session.canKeepPlayback(on: prev) }) {
                canRestorePrevious = true
            } else {
                canRestorePrevious = !tx.rewriteSystemRouteOnRollback
            }
        } else {
            canRestorePrevious = false
        }

        // 若无法安全保留旧边，必须先无阻塞硬切断所有受影响边，再执行可能阻塞的 HAL 候选 Sink 清理。
        if !canRestorePrevious {
            for entry in tx.entries {
                entry.session.cutPlaybackImmediately()
            }
        }
        engine.cancelPreparedEdges(tx.allPreparedEdges)
        recordOutputSwitchEvent(
            generation: tx.generation, policy: tx.policy, stage: .rollback,
            elapsedMilliseconds: elapsedMs(since: tx.startedAt),
            targets: tx.targetSinkUIDs, reason: reason
        )

        if canRestorePrevious {
            if tx.rewriteSystemRouteOnRollback, let prev = tx.previousOutput {
                let restoreIntent = OutputRoutingIntent.single(prev.uid)
                activeRollbackIntent = restoreIntent
                rollbackPreviousOutput = prev
                routing.request(restoreIntent, at: now())
                if routing.state.phase != .failed {
                    return
                }
                activeRollbackIntent = nil
                rollbackPreviousOutput = nil
            } else if !tx.rewriteSystemRouteOnRollback {
                return
            }
        }

        for entry in tx.entries {
            entry.session.cutPlaybackImmediately()
            _ = preserveMixingSession(entry.id, hardCut: true)
        }

        // 记录同一目标连续失败次数与短暂退避窗口，防止持续启动失败时每轮刷新都反复拆建候选 Sink；
        // 连续多次或超过 3 秒仍不可恢复时明确锁存失败提示用户。
        let currentNow = monotonicNow()
        var targetDeviceIDs: [String: AudioDeviceID] = [:]
        for uid in tx.targetSinkUIDs {
            targetDeviceIDs[uid] = observedPhysicalOutputs[uid]?.id ?? (!tx.expectedOutput.isAggregate && tx.expectedOutput.uid == uid ? tx.expectedOutput.id : 0)
        }
        let retryKey = FailedSwitchRetryKey(
            outputID: tx.expectedOutput.id,
            targetDeviceIDs: targetDeviceIDs,
            appIDs: Set(tx.entries.map(\.id))
        )
        let nextFailures: Int
        let firstFailedAt: TimeInterval
        if let previous = failedSwitchRetries[retryKey] {
            nextFailures = previous.failures + 1
            firstFailedAt = previous.firstFailedAt
        } else {
            nextFailures = 1
            firstFailedAt = currentNow
        }
        let backoff = min(2.0, 0.5 * Double(nextFailures))
        failedSwitchRetries[retryKey] = FailedSwitchRetryState(
            firstFailedAt: firstFailedAt,
            retryAfter: currentNow + backoff,
            failures: nextFailures
        )
        if nextFailures >= 3 || (currentNow - firstFailedAt) >= 3 {
            for entry in tx.entries {
                onEvent?(.failure(entry.id, "目标物理输出持续无法就绪：\(reason)"))
            }
        }
    }

    private func cancelActiveSwitch(reason: String, cutPrevious: Bool) {
        guard let tx = activeSwitch else { return }
        activeSwitch = nil
        // 先无阻塞硬切断旧播放边，再执行可能阻塞的 HAL 候选 Sink 清理，杜绝清理期间漏声。
        if cutPrevious {
            for entry in tx.entries {
                entry.session.cutPlaybackImmediately()
            }
        }
        engine.cancelPreparedEdges(tx.allPreparedEdges)
        recordOutputSwitchEvent(
            generation: tx.generation, policy: tx.policy, stage: .cancelled,
            elapsedMilliseconds: elapsedMs(since: tx.startedAt),
            targets: tx.targetSinkUIDs, reason: reason
        )
    }

    private func elapsedMs(since start: TimeInterval) -> Double {
        max(0, ((monotonicNow() - start) * 1_000 * 100).rounded() / 100)
    }

    private func recordOutputSwitchEvent(generation: UInt64,
                                         policy: AudioOutputSwitchEvent.Policy,
                                         stage: AudioOutputSwitchEvent.Stage,
                                         elapsedMilliseconds: Double,
                                         targets: [String],
                                         reason: String?) {
        let event = AudioOutputSwitchEvent(
            generation: generation,
            policy: policy,
            stage: stage,
            elapsedMilliseconds: elapsedMilliseconds,
            targets: targets,
            reason: reason
        )
        outputSwitchEvents.append(event)
        if outputSwitchEvents.count > 100 {
            outputSwitchEvents.removeFirst(outputSwitchEvents.count - 100)
        }
        onEvent?(.outputSwitch(event))
    }

    private func releaseIdleSinks() {
        do { try engine.releaseIdleSinks() }
        catch { onEvent?(.sinkFailure("idle", error.localizedDescription)) }
    }

    private func prepareForSystemRouteMutation(_ requested: OutputRoutingIntent?) throws {
        let keepAuthorized: Bool
        if let requested,
           let auth = authorizedUserSwitch,
           auth.intent == requested,
           auth.keepPreviousPermitted,
           let prev = auth.previousOutput,
           isPhysicalOutputAlive(prev),
           allActiveMixingEngineSessionsCanKeep(on: prev) {
            keepAuthorized = true
        } else if let requested,
                  requested == activeRollbackIntent,
                  let prev = rollbackPreviousOutput,
                  isPhysicalOutputAlive(prev),
                  allActiveMixingEngineSessionsCanKeep(on: prev) {
            keepAuthorized = true
        } else {
            keepAuthorized = false
        }

        if !keepAuthorized {
            authorizedUserSwitch = nil
            activeRollbackIntent = nil
            rollbackPreviousOutput = nil
            cancelActiveSwitch(reason: "被动或不可保留旧边的系统路由变化", cutPrevious: true)
        }

        for (key, session) in Array(sessions) where cleanupErrors[key] == nil {
            if session.isSuspendedForOutputChange { continue }
            guard session.mode == .mixing, session.isActive else {
                guard stop(key) else { throw AudioFailure("旧 APP 音频资源尚未释放，未切换输出") }
                continue
            }
            if keepAuthorized && session.supportsContinuousOutputSwitch { continue }
            guard preserveMixingSession(key, hardCut: true) else {
                throw AudioFailure("旧 APP 音频资源尚未暂停，未切换输出")
            }
        }
    }

    @discardableResult
    public func preserveMixingSession(_ id: String, hardCut: Bool = false) -> Bool {
        guard let session = sessions[id] else { return true }
        guard session.mode == .mixing else { return stop(id) }
        if hardCut, let engineSession = session as? EngineApplicationSession {
            engineSession.cutPlaybackImmediately()
        }
        if session.isSuspendedForOutputChange { return true }
        do { try session.suspendForOutputChange(); return true }
        catch {
            recordCleanupError(error, for: id, session: session)
            onEvent?(.failure(id, "音频资源未能暂停，请点击重试释放。"))
            return false
        }
    }

    public func preserveSessionsDuringRoutingObservation(isBusy: Bool) {
        if !isBusy {
            authorizedUserSwitch = nil
            activeRollbackIntent = nil
            rollbackPreviousOutput = nil
            cancelActiveSwitch(reason: "路由观察失信或失败", cutPrevious: true)
        }
        let canKeep = isBusy && allowsKeepPreviousDuringSystemSwitch
        for (id, session) in Array(sessions) where cleanupErrors[id] == nil {
            if isBusy && session.isSuspendedForOutputChange { continue }
            if canKeep && session.supportsContinuousOutputSwitch { continue }
            preserveMixingSession(id, hardCut: true)
        }
    }

    public func suspendForSleep() {
        // 先无阻塞硬切断全部活跃混音边，再执行可能阻塞的 HAL 候选清理与 Sink 停机。
        for session in sessions.values {
            if let engineSession = session as? EngineApplicationSession, engineSession.mode == .mixing {
                engineSession.cutPlaybackImmediately()
            }
        }
        authorizedUserSwitch = nil
        activeRollbackIntent = nil
        rollbackPreviousOutput = nil
        failedSwitchRetries.removeAll()
        cancelActiveSwitch(reason: "系统进入睡眠", cutPrevious: true)
        preserveSessionsDuringRoutingObservation(isBusy: false)
        do { try engine.shutdownSinks() }
        catch { onEvent?(.sinkFailure("sleep", error.localizedDescription)) }
    }

    private func applyImmediate(_ target: PlannedSourceNode) {
        let id = target.applicationID
        let output = target.nominalOutput
        let route = target.playbackRoute
        let group = target.group
        if target.suspended {
            onEvent?(.waitingForDevices(id))
            resetRouteWait(for: id)
            if let session = sessions[id], session.mode == .mixing {
                guard preserveMixingSession(id, hardCut: true) else { return }
                do {
                    if session.group.objectIDs != group.objectIDs { try updateProcesses(session, group: group, id: id) }
                    try applyParameters(to: session, target: target)
                } catch { onEvent?(.failure(id, error.localizedDescription)) }
            } else if stop(id) {
                start(target)
            }
            return
        }
        guard let current = sessions[id], current.mode == target.mode,
              current.group.objectIDs == group.objectIDs || target.mode == .mixing else {
            if stop(id) { start(target) }
            return
        }
        do {
            if current.group.objectIDs != group.objectIDs {
                if let engineSession = current as? EngineApplicationSession {
                    engineSession.cutPlaybackImmediately()
                }
                try current.suspendForOutputChange()
                try updateProcesses(current, group: group, id: id)
            }
            try applyParameters(to: current, target: target)
            if current.output.uid != output.uid || current.output.id != output.id || current.playbackRoute != route
                || current.isSuspendedForOutputChange || current.needsOutputRebind(for: route) {
                try current.switchOutput(to: output, playbackRoute: route)
            }
            do {
                try current.checkHealth(expectingAudio: target.isPlaying)
                healthReadDeadline.removeValue(forKey: id)
            } catch let error as AudioFailure where current.mode == .mixing
                && (error.status == HAL.badObjectStatus || error.status == HAL.badDeviceStatus
                    || error.status == kAudioHardwareUnknownPropertyError) {
                // 蓝牙重注册时，进程、捕获或输出对象可能在两次读取之间失效。
                // 立即切断旧播放，保留静音 Tap；下一轮由完整路由计划重新核验目标和会话。
                let now = monotonicNow()
                let deadline = healthReadDeadline[id] ?? now + 3
                guard now < deadline else {
                    healthReadDeadline.removeValue(forKey: id)
                    throw error
                }
                healthReadDeadline[id] = deadline
                preserveMixingSession(id, hardCut: true)
                return
            }
            resetRouteWait(for: id)
        } catch {
            let failed = recordSessionFailure(error, for: id)
            if let pending = error as? ApplicationRoutePending, pending.reason != .formatChange, !failed { return }
            preserveMixingSession(id, hardCut: true)
        }
    }

    private func start(_ target: PlannedSourceNode) {
        let id = target.applicationID
        guard !overlaps(target.group, excluding: id) else {
            onEvent?(.failure(id, "该音频流仍被尚未释放的旧会话持有，请先释放资源再重新应用。"))
            return
        }
        let session = makeSession(target.group, target.nominalOutput, target.playbackRoute, target.mode)
        sessions[id] = session
        // 提前持有会话；启动或清理抛错时，不能遗失已创建的静音 Tap 或 IOProc。
        defer { onResourcesChanged?() }
        do {
            try applyParameters(to: session, target: target)
            if target.suspended { try session.startSuspended() }
            else { try session.start() }
            resetRouteWait(for: id)
        } catch {
            if target.suspended { onEvent?(.failure(id, error.localizedDescription)) }
            else { _ = recordSessionFailure(error, for: id) }
            if session.isReleased { sessions.removeValue(forKey: id) }
            else if !session.isSuspendedForOutputChange { recordCleanupError(error, for: id, session: session) }
        }
    }

    private func applyParameters(to session: any ApplicationAudioSession, target: PlannedSourceNode) throws {
        if target.mode == .mixing {
            try session.setGain(target.gain)
            session.setMuted(target.muted)
        }
        session.setEffect(target.effect)
    }

    private func overlaps(_ group: AudioProcessGroup, excluding id: String) -> Bool {
        AudioSessionOwnership.overlaps(requested: group.objectIDs,
                                       existing: sessions.filter { $0.key != id }.values.map { $0.group.objectIDs })
    }

    private func updateProcesses(_ session: any ApplicationAudioSession, group: AudioProcessGroup, id: String) throws {
        guard !overlaps(group, excluding: id) else {
            throw AudioFailure("该音频流仍被尚未释放的旧会话持有，请先释放资源再重新应用。")
        }
        try session.updateProcesses(to: group)
    }

    public func applyEffect(_ effect: AppAudioEffectSettings?, for id: String) {
        guard let session = sessions[id], session.mode == .mixing else { return }
        session.setEffect(effect)
    }

    public func applySafetyMute(_ enabled: Bool, states: [String: ApplicationMixState], keepingMixing: Set<String>) {
        if enabled {
            // 静音硬门控必须先于任何可能阻塞的 HAL 清理与注销调用，确保清理期间也不可能继续出声。
            engine.setGlobalSafetyMuted(true)
            for (id, session) in sessions {
                guard states[id] != nil, session.mode == .mixing else { continue }
                session.setMuted(true)
            }
            authorizedUserSwitch = nil
            activeRollbackIntent = nil
            rollbackPreviousOutput = nil
            cancelActiveSwitch(reason: "开启全局安全静音", cutPrevious: true)
            for (id, session) in sessions where session.mode != .mixing {
                guard states[id] != nil else { continue }
                do { try session.setSafetyMute(true) }
                catch { recordCleanupError(error, for: id, session: session) }
            }
            return
        }
        for (id, session) in sessions {
            guard let state = states[id] else { continue }
            if session.mode == .mixing {
                if keepingMixing.contains(id) {
                    session.setMuted(state.muted)
                }
            } else {
                do { try session.setSafetyMute(false) }
                catch { recordCleanupError(error, for: id, session: session) }
            }
        }
        if !enabled {
            failedSwitchRetries.removeAll()
            engine.setGlobalSafetyMuted(false)
        }
    }

    @discardableResult
    public func stop(_ id: String) -> Bool {
        healthReadDeadline.removeValue(forKey: id)
        discardProcessRecovery(for: id)
        failedSwitchRetries = failedSwitchRetries.filter { !$0.key.appIDs.contains(id) }
        if activeSwitch?.entries.contains(where: { $0.id == id }) == true {
            cancelActiveSwitch(reason: "停止应用会话", cutPrevious: true)
        }
        guard let session = sessions[id] else { return true }
        do {
            try session.stop()
            sessions.removeValue(forKey: id)
            cleanupErrors.removeValue(forKey: id)
            onResourcesChanged?()
            onEvent?(.released(id))
            return true
        } catch {
            recordCleanupError(error, for: id, session: session)
            onEvent?(.failure(id, "音频资源未能释放，请点击重试释放。"))
            return false
        }
    }

    private func recordCleanupError(_ error: Error, for id: String, session: any ApplicationAudioSession) {
        cleanupErrors[id] = "\(session.group.label)：\(error.localizedDescription)"
        onResourcesChanged?()
    }

    private func recordSessionFailure(_ error: Error, for id: String) -> Bool {
        guard let pending = error as? ApplicationRoutePending else {
            onEvent?(.failure(id, error.localizedDescription))
            return true
        }
        let time = monotonicNow()
        if let since = routeWaitSince[id] {
            if (time - since) >= 3 {
                let reason = pending.reason == .formatChange
                    ? "应用捕获与输出的音频格式尚未一致，请重新应用" : "应用未在期限内跟随已确认输出，请重新应用"
                onEvent?(.failure(id, reason))
                return true
            }
        } else {
            routeWaitSince[id] = time
        }
        return false
    }

    /// 正常退出和失败重试从同一个所有权账本继续，不因一次 stop 失败丢弃会话。
    public func shutdown() throws {
        authorizedUserSwitch = nil
        activeRollbackIntent = nil
        rollbackPreviousOutput = nil
        failedSwitchRetries.removeAll()
        cancelActiveSwitch(reason: "应用退出", cutPrevious: true)
        for id in Array(sessions.keys) { stop(id) }
        // 单会话清理失败不能阻塞其他资源的清理，也不能向无界面的调用方报告成功。
        var failures: [Error] = cleanupErrors.keys.sorted().compactMap { id in
            cleanupErrors[id].map { AudioFailure($0) }
        }
        do { try engine.shutdownSinks() }
        catch { failures.append(error) }
        if !failures.isEmpty { throw AudioResourceFailures(failures, operation: "关闭应用音频协调器") }
    }
}
