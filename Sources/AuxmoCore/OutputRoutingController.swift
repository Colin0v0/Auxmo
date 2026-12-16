import CoreAudio
import Foundation

/// 用户的播放意图不等于 HAL 已经完成的事实；单成员多输出仍保留模式身份。
public enum OutputRoutingIntent: Equatable {
    case single(String)
    case simultaneous([String])

    public var memberUIDs: [String] {
        switch self { case .single(let uid): return [uid]; case .simultaneous(let uids): return uids }
    }
    public var isSimultaneous: Bool {
        if case .simultaneous = self { return true }; return false
    }
}

public enum OutputRoutingPhase: Equatable {
    case stable, switching, awaitingHAL, awaitingMembers, confirmed, failed
    public var isBusy: Bool { self == .switching || self == .awaitingHAL }
}

public struct ConfirmedOutputRoute: Equatable {
    public let intent: OutputRoutingIntent
    public let output: AudioOutput
    public let aggregate: MultiOutputRoute?
}

/// 完成的步骤、实际默认输出及资源所有权分别报告，失败不冒充回滚成功。
public struct OutputRoutingState: Equatable {
    public init() {}
    public var phase: OutputRoutingPhase = .stable
    public var desired: OutputRoutingIntent?
    /// 用户勾选与当前生效成员分开保存；摘下耳机不能等同于用户取消勾选。
    public var configured: OutputRoutingIntent?
    public var configuredOutputs: [AudioOutput] = []
    public var unavailableMemberUIDs: [String] = []
    public var queued: OutputRoutingIntent?
    public var confirmed: ConfirmedOutputRoute?
    public var actualOutput: AudioOutput?
    public var actualSystemOutputID: AudioDeviceID?
    public var pendingCleanup: [AudioOutput] = []
    public var completedSteps: [String] = []
    public var error: String?
    /// 非失败提示：例如外部耳机持续抢占默认输出时，Auxmo 已跟随真实输出并停止争抢。
    public var warning: String?
    public var selectedMemberUIDs: [String] {
        guard phase != .failed else { return [] }
        if confirmed != nil || phase.isBusy || phase == .awaitingMembers {
            return configured?.memberUIDs ?? confirmed?.intent.memberUIDs ?? []
        }
        return []
    }
    public var isSimultaneous: Bool {
        guard phase != .failed else { return false }
        if confirmed != nil || phase.isBusy || phase == .awaitingMembers {
            return configured?.isSimultaneous ?? (confirmed?.intent.isSimultaneous == true)
        }
        return false
    }
}

/// 默认输出被外部设备抢占后的恢复节奏。
/// 第一次按真实播放通道恢复；同一设备很快再次抢占时停止争抢，避免扬声器与耳机之间反复断音。
private struct OutputPreemptionGuard {
    enum Decision: Equatable {
        case restore
        case yield(String)
    }

    private var takeoverUID: String?
    private var lastRestoreAt: TimeInterval?

    mutating func decide(stealingUID: String, at now: TimeInterval) -> Decision {
        if let lastRestoreAt, takeoverUID == stealingUID,
           (now - lastRestoreAt) < 30 {
            reset()
            return .yield("系统默认输出被反复抢占；Auxmo 已跟随真实输出并停止争抢。若为 AirPods，请在蓝牙设置中把“连接到此 Mac”改为“上次连接此 Mac 时”。")
        }
        takeoverUID = stealingUID
        self.lastRestoreAt = now
        return .restore
    }

    mutating func reset() {
        takeoverUID = nil
        lastRestoreAt = nil
    }
}

/// 唯一路由阶段机。HAL 写入只发一次，靠后续真实观察确认，不 sleep、不猜测输出、不抢回蓝牙选择。
@MainActor
public final class OutputRoutingController {
    public private(set) var state = OutputRoutingState() {
        didSet { if oldValue != state { didChange?(state) } }
    }
    public private(set) var latestSnapshot: SystemAudioSnapshot?
    public var didChange: ((OutputRoutingState) -> Void)?
    public var beforeChanging: (() throws -> Void)?
    /// 非 nil 只标记系统路由写入的意图；会话层仍须持有对应代的授权，不能据此推断是主动切换。
    var beforeRouteMutation: ((OutputRoutingIntent?) throws -> Void)?

    private func notifyBeforeChanging(_ requested: OutputRoutingIntent? = nil) throws {
        try beforeRouteMutation?(requested)
        try beforeChanging?()
    }
    /// 只有意外接替、且不在已选范围内的真实输出才静音；选中范围内的剩余成员正常续播。
    public var beforeAdoptingUnexpectedOutput: ((AudioOutput) throws -> Void)?
    private var protectedUnexpectedOutputUID: String?
    /// 静音的实际读回和请求分开；只有匹配本次 ID/UID 的确认才允许继续接管该输出。
    private struct PendingOutputProtection {
        let output: AudioOutput
        let resumePhase: OutputRoutingPhase
        let deadline: TimeInterval
        let confirmed: ConfirmedOutputRoute?
        var timedOut = false
    }
    private var pendingOutputProtection: PendingOutputProtection?
    /// 自动静音的迟到读回仍可确认；应用保持暂停，常规轮询继续观察同一请求。
    public var isAwaitingOutputProtection: Bool { pendingOutputProtection != nil }
    /// APP 接管后声音由本进程重放；只要仍有活动会话在已确认路由，就属于真实播放事实。
    public var localPlaybackOnConfirmedRoute: (() -> Bool)?
    /// 面板掌握真实电平，可否决仅由静音流触发的内置扬声器抢回。
    public var hasRecentPlaybackSignal: (() -> Bool)?
    /// 用户正在控制中心或声音设置里明确选择输出时，外部变化属于用户意图，不能抢回。
    public var isUserSelectingOutput: (() -> Bool)?
    public var retainedRoute: MultiOutputRoute? { resources.route }
    public var hasPendingRelease: Bool { resources.hasPendingRelease }
    /// 只读观察遇到失效对象或切换中快照暂不可信时，要求界面撤销旧输出许可并以短周期重新枚举。
    public var hasPendingObservation: Bool { observationDeadline != nil || observationDeferred }
    /// 短时密集观察后回到正常轮询，长时间离线也不持续占用主线程。
    public func needsFastObservation(at now: Date) -> Bool {
        let current = clockTime(for: now)
        return observationDeferred || observationDeadline.map { current < $0 } == true
    }
    private var observationDeadline: TimeInterval?
    private var observationDeferred = false
    private var recoverableObservationFailure = false
    private let hardware: MultiOutputHardware
    private let resources: MultiOutputDevice
    private let confirmationTimeout: TimeInterval
    /// 生产环境注入单调时钟（systemUptime），防止系统墙钟被 NTP 回拨时拖长 HAL 等待与旧边续播许可；
    /// 单元测试未注入时兼容按显式传入的 `at now: Date` 推进。
    private let monotonicNow: (() -> TimeInterval)?
    private var deadline: TimeInterval?
    private enum Step {
        case departure(AudioOutput)
        case releasing(AudioOutput)
        case cleanup(AudioOutput)
        /// 启动时媒体和提示音都已是真实设备，只销毁上一进程遗留的 Auxmo 聚合。
        case startupCleanup(AudioOutput)
        case activation(AudioOutput)
    }
    private var externalReleaseDeadline: TimeInterval?
    /// 外部媒体输出短暂换句柄时先等待同一目标恢复，不把一次蓝牙过渡锁成永久失败。
    private var externalAdoptionDeadline: TimeInterval?
    /// 一次显式切换只允许补写一次缺失的默认输出，避免 HAL 半写入后无限重试。
    private var alignmentRequested = false
    /// 组合成员重连时 HAL 可能短暂换句柄；等到期限再报告组合失效。
    private var routeValidationDeadline: TimeInterval?
    /// 默认输出变化时 HAL 会给整批设备换号，播放进程可能短暂仍报告旧句柄。
    private var routeHandleSettleDeadline: TimeInterval?
    /// 恢复需要两次相隔至少半秒的可用观察；同一次回调中的重复读取不算重新上线。
    private var memberRecoverySince: [String: TimeInterval] = [:]
    /// HAL 已停用但仍报告 alive 的成员，必须等到佩戴或离线再上线的正面证据，不能每轮盲目重建。
    private var memberRecoveryRequiresEvidence: Set<String> = []
    /// 默认输出被抢占但真实播放仍在原路由时，恢复一次默认输出，不拆正在工作的会话。
    private var preemption = OutputPreemptionGuard()
    /// 蓝牙设备上线和系统切换默认输出可能分两次通知。只记录新出现或换号的设备。
    private var bluetoothArrivalDeadlines: [String: TimeInterval] = [:]
    /// 抢占提示只对触发它的那台设备有效；用户换到其他设备后不再显示旧提示。
    private var warningDeviceUID: String?
    /// 熄屏前正在使用的显示器输出（HDMI/DisplayPort），亮屏回归时允许无感接回。
    private var expectedScreenWakeOutputUID: String?
    /// 亮屏后的豁免仅在一次硬件确认窗口内有效；熄屏本身可以持续任意长时间。
    private var expectedScreenWakeDeadline: TimeInterval?
    private var step: Step?

    public init(hardware: MultiOutputHardware,
                confirmationTimeout: TimeInterval = 3,
                monotonicNow: (() -> TimeInterval)? = nil) {
        self.hardware = hardware
        self.resources = MultiOutputDevice(hardware: hardware)
        self.confirmationTimeout = confirmationTimeout
        self.monotonicNow = monotonicNow
    }

    private func clockTime(for now: Date) -> TimeInterval {
        monotonicNow?() ?? now.timeIntervalSinceReferenceDate
    }

    private enum WearState {
        case worn
        case unworn
        case unknown
    }

    private struct OutputAuthorization {
        let output: AudioOutput?
        let alive: Bool
        let wear: WearState
        let authorizedToPlay: Bool
    }

    /// 唯一设备出声授权判定：显式区分「在线」「已佩戴」「已获准播放」。
    /// - 离线（!alive）：不可出声；设备真正断开后清除旧的佩戴证据锁存。
    /// - 在线且明确未佩戴（worn == false）：不可出声，并锁存必须观察到明确佩戴（worn == true）才可恢复。
    /// - 在线且佩戴状态未知（worn == nil）：若该设备曾摘耳或被 HAL 停用，则继续拒绝出声，绝不把「未知」当作「已戴回」；
    ///   普通扬声器/USB 设备或从未摘耳的设备则允许播放。
    /// - 在线且明确佩戴（worn == true）：清除锁存并获准播放。
    private func evaluateOutputAuthorization(uid: String, in snapshot: SystemAudioSnapshot) throws -> OutputAuthorization {
        let output = snapshot.outputs.first(where: { $0.uid == uid })
        let alive = try output.map { try hardware.isAlive($0.id) } ?? false
        guard let output, alive else {
            memberRecoveryRequiresEvidence.remove(uid)
            return OutputAuthorization(output: output, alive: false, wear: .unknown, authorizedToPlay: false)
        }
        let wear: WearState
        switch try hardware.isWorn(output.id) {
        case .some(true): wear = .worn
        case .some(false): wear = .unworn
        case .none: wear = .unknown
        }
        switch wear {
        case .worn:
            memberRecoveryRequiresEvidence.remove(uid)
            return OutputAuthorization(output: output, alive: true, wear: .worn, authorizedToPlay: true)
        case .unworn:
            memberRecoveryRequiresEvidence.insert(uid)
            return OutputAuthorization(output: output, alive: true, wear: .unworn, authorizedToPlay: false)
        case .unknown:
            let authorized = !memberRecoveryRequiresEvidence.contains(uid)
            return OutputAuthorization(output: output, alive: true, wear: .unknown, authorizedToPlay: authorized)
        }
    }

    /// 单设备统一暂停出口：供主动切换、外部切换、启动观察和稳态摘耳共用。
    private func suspendSingleOutput(_ output: AudioOutput,
                                     intent: OutputRoutingIntent,
                                     notifiesBeforeChanging: Bool,
                                     in snapshot: SystemAudioSnapshot) throws {
        if notifiesBeforeChanging { try notifyBeforeChanging() }
        memberRecoverySince.removeValue(forKey: output.uid)
        state.configured = intent
        state.configuredOutputs = [output]
        state.desired = intent
        state.confirmed = nil
        state.unavailableMemberUIDs = [output.uid]
        state.phase = .awaitingMembers
        state.error = nil
        state.warning = nil
        preemption.reset()
        warningDeviceUID = nil
        updateCleanup(snapshot)
    }

    /// 供会话协调器在切换事务期间查询物理输出是否仍获准播放（在线且未处于未佩戴/待佩戴证据状态）。
    public func isOutputAuthorizedToPlay(_ output: AudioOutput) -> Bool {
        guard !memberRecoveryRequiresEvidence.contains(output.uid) else {
            return (try? hardware.isWorn(output.id)) == true
        }
        return (try? hardware.isWorn(output.id)) != false
    }

    public func unmanagedOutputs(in snapshot: SystemAudioSnapshot) -> [AudioOutput] {
        resources.unmanagedOutputs(in: snapshot)
    }

    /// 等待时合并到最后一次意图，所有硬件变更仍由当前阶段串行执行。
    public func request(_ intent: OutputRoutingIntent, at now: Date = Date()) {
        performRequest(intent, at: now, updatesConfiguration: true)
    }

    /// 退出撤销尚未开始的选择；正在进行的 HAL 操作仍须沿原阶段读回和释放，不能中途遗失句柄。
    public func discardQueuedRequestForShutdown() {
        state.queued = nil
    }

    /// 同一条切换链同时处理显式勾选和已选成员的上下线；自动调整不覆盖用户原始勾选。
    private func performRequest(_ intent: OutputRoutingIntent, at now: Date,
                                updatesConfiguration: Bool) {
        // 用户的新选择立即终止旧亮屏周期的授权，即使本次选择仍需排队，也不能沿用旧豁免。
        if updatesConfiguration {
            expectedScreenWakeOutputUID = nil
            expectedScreenWakeDeadline = nil
        }
        // 新的明确选择撤销尚未确认的自动保护等待，但不撤销已经写出的静音，也不替用户取消静音。
        if updatesConfiguration, let pending = pendingOutputProtection {
            pendingOutputProtection = nil
            deadline = nil
            state.phase = pending.resumePhase
        }
        if state.phase.isBusy { state.queued = intent; return }
        recoverableObservationFailure = false
        observationDeadline = nil
        do {
            let snapshot = try hardware.snapshot()
            resources.recordUnmanagedOutputs(in: snapshot)
            try validateIntent(intent, snapshot: snapshot)
            if updatesConfiguration {
                protectedUnexpectedOutputUID = nil
                state.configured = intent
                state.configuredOutputs = intent.memberUIDs.compactMap { uid in snapshot.outputs.first { $0.uid == uid } }
                state.unavailableMemberUIDs = []
                memberRecoverySince.removeAll()
                state.queued = nil
            }
            if let confirmed = state.confirmed, confirmed.intent == intent,
               state.phase != .failed, state.pendingCleanup.isEmpty,
               snapshot.selectedID == confirmed.output.id,
               snapshot.outputs.contains(where: { $0.id == confirmed.output.id && $0.uid == confirmed.output.uid }),
               try hardware.selectedSystemOutputID() == confirmed.output.id,
               try (confirmed.aggregate != nil || evaluateOutputAuthorization(uid: confirmed.output.uid, in: snapshot).authorizedToPlay) {
                // 目标、两条默认输出与资源都已经吻合，不能仅因重复点击而停流和拆建同一路由。
                if confirmed.aggregate != nil { try resources.validate(snapshot: snapshot) }
                observationDeadline = nil
                observationDeferred = false
                latestSnapshot = snapshot
                state.desired = intent
                state.phase = .confirmed
                state.error = nil
                return
            }
            resources.beginExplicitChange()
            externalReleaseDeadline = nil
            externalAdoptionDeadline = nil
            routeValidationDeadline = nil
            routeHandleSettleDeadline = nil
            preemption.reset()
            warningDeviceUID = nil
            // 验证请求之前不停止旧会话，也不破坏正在使用的组合。
            state.desired = intent
            state.confirmed = nil
            state.completedSteps = []
            state.error = nil
            state.warning = nil
            state.phase = .switching
            alignmentRequested = false
            try notifyBeforeChanging(updatesConfiguration ? intent : nil)
            let selected = snapshot.outputs.first { $0.id == snapshot.selectedID }
            let systemID = try hardware.selectedSystemOutputID()
            let systemOutput = snapshot.outputs.first { $0.id == systemID }
            if resources.route != nil || selected?.isAggregate == true || systemOutput?.isAggregate == true {
                let departure = intent.isSimultaneous
                    ? try member(intent.memberUIDs[0], in: snapshot)
                    : try singleOutput(intent.memberUIDs[0], in: snapshot)
                step = .departure(departure)
                deadline = clockTime(for: now) + confirmationTimeout
                try hardware.select(departure.id)
                state.completedSteps.append("已请求离开旧组合")
                state.phase = .awaitingHAL
            } else {
                try activate(intent, at: now)
            }
            observe(try hardware.snapshot(), at: now)
        } catch { failReadingActual(error, at: now) }
    }

    /// 系统即将休眠时冻结正在等待的路由切换期限，防止唤醒后把整段休眠时长误算作硬件响应超时。
    public func suspendForSystemSleep() {
        deadline = nil
        observationDeadline = nil
        observationDeferred = false
        externalAdoptionDeadline = nil
        externalReleaseDeadline = nil
        routeValidationDeadline = nil
        routeHandleSettleDeadline = nil
        preemption.reset()
    }

    /// 系统唤醒后为被休眠打断的在途事务重新授予完整的硬件确认窗口。
    public func resumeFromSystemSleep(at now: Date = Date()) {
        let current = clockTime(for: now)
        if state.phase.isBusy, step != nil {
            deadline = current + confirmationTimeout
        }
        if let pending = pendingOutputProtection, !pending.timedOut {
            let until = current + confirmationTimeout
            pendingOutputProtection = PendingOutputProtection(output: pending.output,
                                                              resumePhase: pending.resumePhase,
                                                              deadline: until, confirmed: pending.confirmed)
            deadline = until
        }
    }

    /// 屏幕熄屏后显示器 HDMI/DP 音频回退到内置扬声器，亮屏回归时允许原显示器直接接回而不触发抢占或意外静音。
    public func noteExpectedScreenWakeOutput(_ uid: String?) {
        expectedScreenWakeOutputUID = uid
        expectedScreenWakeDeadline = nil
    }

    /// 亮屏时启动有限的回归观察窗口，不允许旧显示器在很久以后凭历史记录绕过意外输出保护。
    public func beginScreenWakeObservation(at now: Date = Date()) {
        guard expectedScreenWakeOutputUID != nil else { return }
        expectedScreenWakeDeadline = clockTime(for: now) + confirmationTimeout
    }

    /// 监听与周期刷新都只观察同一阶段；迟到的旧路由通知不能确认新的目标。
    public func observe(_ snapshot: SystemAudioSnapshot, at now: Date = Date()) {
        let current = clockTime(for: now)
        if let until = expectedScreenWakeDeadline, current >= until {
            expectedScreenWakeOutputUID = nil
            expectedScreenWakeDeadline = nil
        }
        do {
            // 先完成提示音输出读取，失败时不能提前提交新快照或替换设备句柄。
            // 仅在本次读回成功后再清除待观察标记，避免递归 observe 返回时的 defer 误清内部推迟标记。
            let systemSelected = try hardware.selectedSystemOutputID()
            observationDeadline = nil
            observationDeferred = false
            bluetoothArrivalDeadlines = bluetoothArrivalDeadlines.filter { $0.value > current }
            if let previous = latestSnapshot {
                // 整批设备同时换号时，耳机 UID 连续存在并不能证明它刚刚重连。
                let speakerUnchanged = snapshot.outputs.contains { speaker in
                    speaker.transport == kAudioDeviceTransportTypeBuiltIn
                        && previous.outputs.contains { $0.uid == speaker.uid && $0.id == speaker.id }
                }
                for output in snapshot.outputs where output.isBluetooth {
                    let prior = previous.outputs.first { $0.uid == output.uid }
                    if prior == nil || (speakerUnchanged && prior?.id != output.id) {
                        bluetoothArrivalDeadlines[output.uid] = current + confirmationTimeout
                    }
                }
            }
            latestSnapshot = snapshot
            resources.recordUnmanagedOutputs(in: snapshot)
            state.actualOutput = snapshot.outputs.first { $0.id == snapshot.selectedID }
            refreshConfirmedHandles(in: snapshot)
            // 蓝牙重连可能换掉 HAL 句柄；资源层也必须按 UID 跟随同一台设备。
            _ = resources.refreshHandles(snapshot: snapshot)
            state.actualSystemOutputID = systemSelected
            if try observeOutputProtection(in: snapshot, at: now) { return }
            if recoverableObservationFailure {
                // 只恢复观察失败，不重放上一次写操作，也不把旧路由当作已确认。
                recoverableObservationFailure = false
                state.phase = .stable
                state.error = nil
            }
            if state.phase.isBusy, let step {
                // 资源释放有自己的确认阶段：不再用 destroy 后的第一份枚举判定永久失败。
                switch step {
                case .releasing:
                    guard try resources.release() else {
                        if let deadline, current >= deadline { throw AudioFailure("系统未在期限内释放组合设备，请重试释放") }
                        updateCleanup(snapshot)
                        return
                    }
                    state.completedSteps.append("已释放旧组合")
                    guard let intent = state.desired else { throw AudioFailure("路由切换意图丢失") }
                    try activate(intent, at: now)
                    observe(try hardware.snapshot(), at: now)
                    return
                case .cleanup:
                    guard try resources.cleanupUnmanagedOutputs() else {
                        if let deadline, current >= deadline { throw AudioFailure("系统未在期限内释放残留组合，请重试释放") }
                        updateCleanup(snapshot)
                        return
                    }
                    guard let intent = state.desired else { throw AudioFailure("路由切换意图丢失") }
                    try activate(intent, at: now)
                    observe(try hardware.snapshot(), at: now)
                    return
                case .startupCleanup:
                    guard try resources.cleanupUnmanagedOutputs() else {
                        if let deadline, current >= deadline { throw AudioFailure("系统未在期限内释放残留组合，请重试释放") }
                        updateCleanup(snapshot)
                        return
                    }
                    self.step = nil
                    deadline = nil
                    state.phase = .stable
                    state.error = nil
                    // 销毁会改变 HAL 枚举，必须用清理后的快照刷新界面和待清理列表，并继续执行排队的点击意图。
                    observe(try hardware.snapshot(), at: now)
                    drainQueue(at: now)
                    return
                case .departure, .activation: break
                }
                let target: AudioOutput
                switch step {
                case .departure(let output), .activation(let output): target = output
                case .releasing, .cleanup, .startupCleanup: return
                }
                var resolvedTarget = target
                let exactAlive: Bool
                if snapshot.outputs.contains(where: { $0.id == target.id && $0.uid == target.uid }) {
                    exactAlive = try hardware.isAlive(target.id)
                } else {
                    exactAlive = false
                }
                if !exactAlive {
                    // 蓝牙等设备在系统确认前重排 AudioDeviceID 但 UID 不变且仍在线时，沿同 UID 切换到新句柄，不误判断开。
                    var replacement: AudioOutput?
                    if !target.isAggregate {
                        for candidate in snapshot.outputs where candidate.uid == target.uid && candidate.id != target.id && !candidate.isAggregate {
                            if try hardware.isAlive(candidate.id) {
                                replacement = candidate
                                break
                            }
                        }
                    }
                    guard let replacement else {
                        throw AudioFailure("等待确认的输出已断开")
                    }
                    if let deadline, current >= deadline {
                        throw AudioFailure("系统未在期限内确认媒体与提示音输出")
                    }
                    resolvedTarget = replacement
                    alignmentRequested = false
                    switch step {
                    case .departure: self.step = .departure(replacement)
                    case .activation: self.step = .activation(replacement)
                    case .releasing, .cleanup, .startupCleanup: return
                    }
                    if snapshot.selectedID != replacement.id || systemSelected != replacement.id {
                        try hardware.select(replacement.id)
                        state.completedSteps.append("已按设备新句柄重新请求目标输出")
                        observe(try hardware.snapshot(), at: now)
                        return
                    }
                }
                // 先判截止时间，再验收 HAL 读回：超期后迟到的默认输出匹配绝不能被当作有效确认。
                if let deadline, clockTime(for: now) >= deadline {
                    throw AudioFailure("系统未在期限内确认媒体与提示音输出")
                }
                let mediaMatches = snapshot.selectedID == resolvedTarget.id
                let systemMatches = systemSelected == resolvedTarget.id
                if !(mediaMatches && systemMatches) {
                    // macOS 偶尔只接受其中一条默认输出；确认到单边成功后补齐另一条，仍由后续观察验收。
                    if !alignmentRequested, mediaMatches != systemMatches {
                        alignmentRequested = true
                        try hardware.select(resolvedTarget.id)
                        state.completedSteps.append("已补齐媒体与提示音输出")
                        observe(try hardware.snapshot(), at: now)
                        return
                    }
                    updateCleanup(snapshot)
                    return
                }
                alignmentRequested = false
                switch step {
                case .departure:
                    state.completedSteps.append("已确认离开旧组合")
                    self.step = .releasing(resolvedTarget)
                    deadline = clockTime(for: now) + confirmationTimeout
                    observe(snapshot, at: now)
                    return
                case .releasing, .cleanup, .startupCleanup: return
                case .activation:
                    if resources.route != nil { try resources.validate(snapshot: snapshot) }
                    guard let intent = state.desired else { throw AudioFailure("路由切换意图丢失") }
                    let singleAuth: OutputAuthorization?
                    if resources.route == nil {
                        singleAuth = try evaluateOutputAuthorization(uid: resolvedTarget.uid, in: snapshot)
                    } else {
                        singleAuth = nil
                    }
                    // 所有 HAL 校验（多设备组校验与佩戴读回）都可能阻塞并跨过截止时间；
                    // 最终提交状态前必须做最后一次单调时钟复核，绝不确认过期路由。
                    if let deadline, clockTime(for: now) >= deadline {
                        throw AudioFailure("系统未在期限内确认媒体与提示音输出")
                    }
                    if let singleAuth, !singleAuth.authorizedToPlay {
                        try suspendSingleOutput(resolvedTarget, intent: intent, notifiesBeforeChanging: true, in: snapshot)
                        self.step = nil
                        deadline = nil
                        drainQueue(at: now)
                        return
                    }
                    state.confirmed = ConfirmedOutputRoute(intent: intent, output: resolvedTarget, aggregate: resources.route)
                    state.phase = .confirmed
                    state.error = nil
                    state.completedSteps.append("已确认目标输出")
                    self.step = nil
                    deadline = nil
                    updateCleanup(snapshot)
                    drainQueue(at: now)
                    return
                }
            }
            // 失败保持可见，重新读回事实不等于重新执行请求或自动清除失败。
            if state.phase == .failed { updateCleanup(snapshot); return }
            // 先处理成员上下线，再判断默认输出抢占。摘耳导致通道消失不是另一台设备在争抢。
            if try reconcileConfiguredMembers(snapshot, at: now) { return }
            if let confirmed = state.confirmed {
                let selectedOutput = snapshot.outputs.first { $0.id == snapshot.selectedID }
                if let warningDeviceUID, selectedOutput?.uid != warningDeviceUID {
                    state.warning = nil
                    self.warningDeviceUID = nil
                }
                let sameMediaOutput = selectedOutput?.uid == confirmed.output.uid
                if sameMediaOutput {
                    protectedUnexpectedOutputUID = nil
                    externalAdoptionDeadline = nil
                    routeHandleSettleDeadline = nil
                    if confirmed.aggregate == nil, let old = resources.route, systemSelected != old.deviceID {
                        if try resources.release() {
                            externalReleaseDeadline = nil
                            observe(try hardware.snapshot(), at: now)
                            return
                        }
                        if externalReleaseDeadline == nil { externalReleaseDeadline = current + confirmationTimeout }
                        if let until = externalReleaseDeadline, current >= until {
                            throw AudioFailure("系统未在期限内释放组合设备，请重试释放")
                        }
                    }
                    // 两条默认输出可由 macOS 独立设置；仅提示音改变不使媒体会话失效。
                    if confirmed.aggregate != nil {
                        do {
                            try resources.validate(snapshot: snapshot)
                            routeValidationDeadline = nil
                        } catch {
                            if error is MultiOutputMembersUnavailable { throw error }
                            // 成员重连期间先观察同一组合，不能把一次蓝牙过渡立即判成永久失败。
                            if routeValidationDeadline == nil {
                                routeValidationDeadline = current + confirmationTimeout
                            }
                            if let until = routeValidationDeadline, current < until {
                                updateCleanup(snapshot)
                                return
                            }
                            throw error
                        }
                    }
                } else {
                    // 只相信当前枚举中仍存在的句柄；断开的旧 ID 不能证明声音还在原路由。
                    let presentIDs = Set(snapshot.outputs.map(\.id))
                    let routeIDs = confirmedDeviceIDs(confirmed, in: snapshot).intersection(presentIDs)
                    let knownIDs = Set(snapshot.outputs.map(\.id)).union(routeIDs)
                    // 系统已切到刚上线的蓝牙设备时，旧进程和本地重放仍可能短暂指向内置扬声器。
                    // 这些旧信息不能授权写回外放。仍走下方佩戴检查和意外输出静音保护。
                    let adoptingBluetooth: Bool
                    if let selectedOutput, selectedOutput.isBluetooth,
                       confirmed.output.transport == kAudioDeviceTransportTypeBuiltIn {
                        // 静音确认可能晚于上线窗口，不能在确认后再次按旧进程报告抢回扬声器。
                        adoptingBluetooth = bluetoothArrivalDeadlines[selectedOutput.uid] != nil
                            || protectedUnexpectedOutputUID == selectedOutput.uid
                            || hasRecentPlaybackSignal?() == false
                    } else {
                        adoptingBluetooth = false
                    }
                    let reportedIDs = adoptingBluetooth ? [] : try hardware.activePlaybackDeviceIDs()
                    let activeIDs = reportedIDs.filter { knownIDs.contains($0) }
                    // 失效句柄和残留的进程报告不能证明旧路由仍在播放，也不能授权抢回旧输出。
                    let confirmedAvailable = try snapshot.outputs.contains(where: {
                        $0.id == confirmed.output.id && $0.uid == confirmed.output.uid
                    })
                        && hardware.isAlive(confirmed.output.id)
                    let localPlayback = !adoptingBluetooth && confirmedAvailable && (localPlaybackOnConfirmedRoute?() == true)
                    let userSelecting = isUserSelectingOutput?() == true
                    if confirmedAvailable, !userSelecting, !localPlayback, !reportedIDs.isEmpty, activeIDs.isEmpty,
                       reportedIDs.allSatisfy({ !presentIDs.contains($0) }) {
                        // 进程仍指着已经不在枚举中的旧句柄：先等 HAL 完成换号，不能把换号当成外部切换。
                        if routeHandleSettleDeadline == nil {
                            routeHandleSettleDeadline = current + confirmationTimeout
                        }
                        if let until = routeHandleSettleDeadline, current < until {
                            updateCleanup(snapshot)
                            return
                        }
                    }
                    routeHandleSettleDeadline = nil
                    let returningScreenOutput = expectedScreenWakeOutputUID != nil
                        && selectedOutput?.uid == expectedScreenWakeOutputUID
                    if returningScreenOutput {
                        expectedScreenWakeDeadline = nil
                        expectedScreenWakeOutputUID = nil
                        preemption.reset()
                    } else if confirmedAvailable, !userSelecting,
                              localPlayback || (!activeIDs.isEmpty && !Set(activeIDs).isDisjoint(with: routeIDs)) {
                        // Apple 耳机接入时可能只改写默认输出；真实进程仍播放原路由时恢复默认，不动会话。
                        switch preemption.decide(stealingUID: selectedOutput?.uid ?? "", at: current) {
                        case .restore:
                            state.actualOutput = confirmed.output
                            try hardware.select(confirmed.output.id)
                            state.completedSteps = ["已按真实播放通道恢复被抢占的默认输出"]
                            state.warning = nil
                            warningDeviceUID = nil
                            updateCleanup(snapshot)
                            return
                        case .yield(let message):
                            // 连续快速抢占说明系统或耳机在坚持自己的路由；此时跟随真实输出，
                            // 由正常收尾流程释放旧组合，避免留下“清理残留设备”的半失败状态。
                            state.warning = message
                            warningDeviceUID = selectedOutput?.uid
                            updateCleanup(snapshot)
                        }
                    } else {
                        preemption.reset()
                    }
                    // 媒体已经离开旧路由，先停止旧会话；随后只围绕真实媒体设备收尾。
                    try notifyBeforeChanging()
                    guard let actual = state.actualOutput, !actual.isAggregate,
                          try hardware.isAlive(actual.id) else {
                        if let actual = state.actualOutput, !actual.isAggregate,
                           externalAdoptionDeadline == nil {
                            externalAdoptionDeadline = current + confirmationTimeout
                            updateCleanup(snapshot)
                            return
                        }
                        if let until = externalAdoptionDeadline, current < until {
                            updateCleanup(snapshot)
                            return
                        }
                        throw AudioFailure("当前媒体输出不可用或不支持 APP 接管")
                    }
                    externalAdoptionDeadline = nil
                    // 设置窗口恰好在前台并不能证明用户主动切换；旧设备已离线时仍需保护。
                    // 亮屏回归的原显示器输出视为预期恢复，不再触发意外静音。
                    if !returningScreenOutput, !userSelecting || !confirmedAvailable,
                       try protectUnexpectedOutput(actual, allowedUIDs: state.configured?.memberUIDs
                                                   ?? confirmed.intent.memberUIDs, at: now) {
                        // 静音成功后重新读取同一 HAL 快照，界面不能再展示写入前的未静音状态。
                        observe(try hardware.snapshot(), at: now)
                        return
                    }
                    let systemOutput = snapshot.outputs.first { $0.id == systemSelected }
                    if systemOutput?.isAuxmoMultiOutput == true {
                        // 上一轮 Auxmo 组合仍占着提示音，复用显式单设备切换把两条默认输出和资源一起收尾。
                        request(.single(actual.uid), at: now)
                        return
                    }
                    // 外部选择是真实事实，不是 Auxmo 的失败请求。停止旧会话后跟随媒体输出，
                    // 不改写提示音，也不把两条默认设备不同当作错误。
                    let canReleaseOldGroup = resources.route != nil && systemSelected != resources.route?.deviceID
                    let oldGroupReleased = canReleaseOldGroup ? try resources.release() : false
                    if canReleaseOldGroup && !oldGroupReleased {
                        externalReleaseDeadline = current + confirmationTimeout
                    }
                    // 外部切入单设备与主动切换共用同一出声授权判定：切到未佩戴或待佩戴证据的耳机时，不得直接开启播放。
                    let actualAuth = try evaluateOutputAuthorization(uid: actual.uid, in: snapshot)
                    if !actualAuth.authorizedToPlay {
                        try suspendSingleOutput(actual, intent: .single(actual.uid), notifiesBeforeChanging: false, in: snapshot)
                        if oldGroupReleased {
                            observe(try hardware.snapshot(), at: now)
                        }
                        return
                    }
                    state.desired = nil
                    state.configured = nil
                    state.configuredOutputs = []
                    state.unavailableMemberUIDs = []
                    state.confirmed = ConfirmedOutputRoute(intent: .single(actual.uid), output: actual, aggregate: nil)
                    state.phase = .stable
                    state.error = nil
                    state.completedSteps = []
                    if oldGroupReleased {
                        // 释放改变了设备枚举；展示和资源清单必须使用释放后的同一份事实。
                        observe(try hardware.snapshot(), at: now)
                        return
                    }
                }
            } else if let actual = state.actualOutput, !actual.isAggregate, try hardware.isAlive(actual.id) {
                externalAdoptionDeadline = nil
                let systemOutput = snapshot.outputs.first { $0.id == systemSelected }
                if systemOutput?.isAuxmoMultiOutput == true {
                    // 应用重启后旧组合可能只剩提示音引用；媒体已在真实设备上，直接沿用同一恢复流程。
                    request(.single(actual.uid), at: now)
                    return
                }
                // 启动时只观察既有媒体输出，不要求用户把系统提示音也改到同一台设备；同样经过统一出声授权判定。
                let actualAuth = try evaluateOutputAuthorization(uid: actual.uid, in: snapshot)
                if !actualAuth.authorizedToPlay {
                    try suspendSingleOutput(actual, intent: .single(actual.uid), notifiesBeforeChanging: false, in: snapshot)
                    return
                }
                state.confirmed = ConfirmedOutputRoute(intent: .single(actual.uid), output: actual, aggregate: nil)
                if !resources.unmanagedOutputs(in: snapshot).isEmpty {
                    // 媒体和提示音都已经是真实设备时，只清理上一进程遗留的聚合，不改写任何真实默认输出。
                    step = .startupCleanup(actual)
                    deadline = current + confirmationTimeout
                    state.phase = .awaitingHAL
                    guard try resources.cleanupUnmanagedOutputs() else {
                        updateCleanup(snapshot)
                        return
                    }
                    step = nil
                    deadline = nil
                    state.phase = .stable
                    state.error = nil
                    observe(try hardware.snapshot(), at: now)
                    return
                }
            }
            updateCleanup(snapshot)
        } catch {
            // 仅延迟只读属性中的失效对象（!obj 与 !dev）；写入失败和切换中的失败不能被掩盖。
            if !state.phase.isBusy, let failure = error as? AudioFailure,
               let status = failure.status, HAL.isMissingObjectStatus(status),
               failure.message.hasPrefix("读取音频") || failure.message.hasPrefix("查询音频") {
                if observationDeadline == nil { observationDeadline = current + confirmationTimeout }
                // 被动观察没有执行切换写入，设备离线多久都不是需要打扰用户的操作失败。
                // 后续周期刷新仍会读取真实状态，不会依靠旧句柄继续执行操作。
                return
            }
            failReadingActual(error, at: now)
        }
    }

    /// 明确结束模式时保留当前唯一设备；组合则请求原来那台设备，不猜断连后的替代目标。
    public func stop(at now: Date = Date()) {
        guard !state.phase.isBusy else { return }
        if let route = resources.route {
            if let actual = state.actualOutput, actual.id != route.deviceID, !actual.isAggregate {
                request(.single(actual.uid), at: now)
            } else { request(.single(route.previousOutputUID), at: now) }
        }
        else if let actual = state.actualOutput, !actual.isAggregate { request(.single(actual.uid), at: now) }
        else { failReadingActual(AudioFailure("请先明确选择一台真实输出设备"), at: now) }
    }

    public func dismissError() {
        guard !state.phase.isBusy, state.pendingCleanup.isEmpty else { return }
        state.error = nil
        state.warning = nil
        warningDeviceUID = nil
        // 自动静音尚未确认时，关闭提示只隐藏文案，路由继续暂停等待真实确认。
        if pendingOutputProtection == nil { state.phase = .stable }
    }

    private func activate(_ intent: OutputRoutingIntent, at now: Date) throws {
        let current = clockTime(for: now)
        let snapshot = try hardware.snapshot()
        resources.recordUnmanagedOutputs(in: snapshot)
        guard try resources.cleanupUnmanagedOutputs() else {
            let cleanupTarget = intent.isSimultaneous
                ? try member(intent.memberUIDs[0], in: snapshot)
                : try singleOutput(intent.memberUIDs[0], in: snapshot)
            step = .cleanup(cleanupTarget)
            deadline = current + confirmationTimeout
            state.phase = .awaitingHAL
            return
        }
        let target: AudioOutput
        if intent.memberUIDs.count > 1 {
            try resources.prepare(outputUIDs: intent.memberUIDs)
            guard let route = resources.route else { throw AudioFailure("组合资源未建立") }
            state.completedSteps.append("已创建并校验新组合")
            target = AudioOutput(id: route.deviceID, uid: route.uid, name: "Auxmo 多设备输出", transport: kAudioDeviceTransportTypeAggregate)
        } else {
            target = intent.isSimultaneous
                ? try member(intent.memberUIDs[0], in: snapshot)
                : try singleOutput(intent.memberUIDs[0], in: snapshot)
        }
        step = .activation(target)
        deadline = current + confirmationTimeout
        let systemSelected = try hardware.selectedSystemOutputID()
        if snapshot.selectedID != target.id || systemSelected != target.id {
            try hardware.select(target.id)
            state.completedSteps.append("已请求目标输出")
        }
        state.phase = .awaitingHAL
    }

    /// 同一接替设备只处理一次，用户手动取消静音后不能每次轮询又静音它。
    /// 不自动解除静音，重连、重建组和启动新会话也没有取消静音的权限。
    private func protectUnexpectedOutput(_ output: AudioOutput, allowedUIDs: [String], at now: Date) throws -> Bool {
        guard !allowedUIDs.contains(output.uid),
              protectedUnexpectedOutputUID != output.uid,
              let beforeAdoptingUnexpectedOutput else { return false }
        do {
            try beforeAdoptingUnexpectedOutput(output)
        } catch let pending as AudioDeviceMutePending where pending.deviceID == output.id && pending.muted {
            let until = clockTime(for: now) + confirmationTimeout
            pendingOutputProtection = PendingOutputProtection(output: output, resumePhase: state.phase,
                                                              deadline: until, confirmed: state.confirmed)
            deadline = until
            state.phase = .awaitingHAL
            state.completedSteps.append("已请求意外输出静音，等待设备确认")
            return true
        }
        protectedUnexpectedOutputUID = output.uid
        state.completedSteps.append("已静音意外接替的输出")
        return true
    }

    /// 不重发 mute、不 sleep、不选择其他设备；过渡期间保持应用重放暂停，直到准确目标确认。
    private func observeOutputProtection(in snapshot: SystemAudioSnapshot, at now: Date) throws -> Bool {
        guard let pending = pendingOutputProtection else { return false }
        let current = clockTime(for: now)
        let isStillAlive: Bool
        if let actual = state.actualOutput,
           actual.id == pending.output.id, actual.uid == pending.output.uid {
            do {
                isStillAlive = try hardware.isAlive(actual.id)
            } catch let failure as AudioFailure where failure.status.map(HAL.isMissingObjectStatus) == true {
                isStillAlive = false
            }
        } else {
            isStillAlive = false
        }
        guard let actual = state.actualOutput, isStillAlive else {
            // 旧目标已不再承载媒体输出（或断开/换句柄），旧请求不能把当前输出永久锁在失败状态。
            pendingOutputProtection = nil
            deadline = nil
            restoreOutputProtectionContext(pending, in: snapshot)
            return false
        }
        if case .available(_, let mute)? = snapshot.controls[actual.id], mute.muted == true {
            protectedUnexpectedOutputUID = actual.uid
            pendingOutputProtection = nil
            deadline = nil
            restoreOutputProtectionContext(pending, in: snapshot)
            state.completedSteps.append("已确认意外输出静音")
            return false
        }
        if current >= pending.deadline, !pending.timedOut {
            // 期限只结束快速等待。保留准确设备与原路由上下文，允许迟到的真实读回完成本次请求。
            // 未确认时继续暂停应用，既不重发静音，也不把设备未静音伪装成成功。
            var expired = pending
            expired.timedOut = true
            pendingOutputProtection = expired
            deadline = nil
            state.phase = .failed
            state.confirmed = nil
            state.error = "设备未在期限内确认静音变更，请重新选择输出"
            state.completedSteps.removeAll { $0 == "已请求意外输出静音，等待设备确认" }
        }
        updateCleanup(snapshot)
        return true
    }

    /// 只恢复本次自动保护造成的暂停；其他硬件错误仍走 fail 并清除这份恢复资格。
    private func restoreOutputProtectionContext(_ pending: PendingOutputProtection,
                                                in snapshot: SystemAudioSnapshot) {
        state.phase = pending.resumePhase
        if pending.timedOut {
            state.confirmed = pending.confirmed
            state.error = nil
            refreshConfirmedHandles(in: snapshot)
        }
    }

    private func singleOutput(_ uid: String, in snapshot: SystemAudioSnapshot) throws -> AudioOutput {
        guard !uid.isEmpty,
              let output = snapshot.outputs.first(where: { $0.uid == uid }),
              !output.isAggregate,
              try hardware.isAlive(output.id) else {
            throw AudioFailure("所选真实输出已断开或不可用")
        }
        return output
    }

    private func member(_ uid: String, in snapshot: SystemAudioSnapshot) throws -> AudioOutput {
        guard let output = snapshot.outputs.first(where: { $0.uid == uid }), output.supportsSimultaneousOutput,
              try hardware.isAlive(output.id) else { throw AudioFailure("所选真实输出已断开或不可用") }
        return output
    }

    private func validateIntent(_ intent: OutputRoutingIntent, snapshot: SystemAudioSnapshot) throws {
        let uids = intent.memberUIDs
        guard !uids.isEmpty, Set(uids).count == uids.count else { throw AudioFailure("请至少保留一台不重复的输出设备") }
        if intent.isSimultaneous {
            for uid in uids { _ = try member(uid, in: snapshot) }
        } else {
            _ = try singleOutput(uids[0], in: snapshot)
        }
    }

    public func observationFailed(_ error: Error) {
        observationDeadline = nil
        observationDeferred = false
        // 已经失败的明确操作必须保留原始原因；随后发生的轮询错误没有资格覆盖或清除它。
        if state.phase == .failed, !recoverableObservationFailure {
            latestSnapshot = nil
            state.actualOutput = nil
            state.actualSystemOutputID = nil
            return
        }
        // 此入口接收模型的只读快照失败。who? 属性错误持续一段时间仍需报告，
        // 但整份事实读回后应解除这次观察失败，不重发写请求、不猜测替代设备。
        let unavailableProperty = (error as? AudioFailure)?.status == kAudioHardwareUnknownPropertyError
        recoverableObservationFailure = recoverableObservationFailure
            || (!state.phase.isBusy && (error is AudioSnapshotPending || unavailableProperty))
        fail(error, snapshot: nil, at: Date())
    }

    /// 仅在已有切换期限内等待 HAL 枚举收敛；不延长期限，不重发硬件写入，不确认旧快照。
    /// 推迟期间同步置位 hasPendingObservation，确保上层无论是否直接捕获异常都能立刻撤销旧输出播放许可。
    public func deferPendingObservation(_ error: Error, at now: Date) -> Bool {
        let current = clockTime(for: now)
        guard error is AudioSnapshotPending, state.phase.isBusy,
              let deadline, current < deadline else { return false }
        state.phase = .awaitingHAL
        observationDeferred = true
        return true
    }

    private func fail(_ error: Error, snapshot: SystemAudioSnapshot?, systemOutputID: AudioDeviceID? = nil, at now: Date) {
        observationDeadline = nil
        observationDeferred = false
        pendingOutputProtection = nil
        externalAdoptionDeadline = nil
        latestSnapshot = snapshot
        state.actualSystemOutputID = systemOutputID
        state.phase = .failed
        state.confirmed = nil
        step = nil
        deadline = nil
        state.error = error.localizedDescription
        if let snapshot {
            state.actualOutput = snapshot.outputs.first { $0.id == snapshot.selectedID }
            updateCleanup(snapshot)
        } else {
            state.actualOutput = nil
            // 快照失败也不能丢失本进程持有的资源所有权。
            var unresolved = state.pendingCleanup
            for output in ownedOutputs() + resources.unresolvedUnmanagedOutputs where !unresolved.contains(where: { $0.uid == output.uid }) {
                unresolved.append(output)
            }
            state.pendingCleanup = unresolved
        }
        // 失败即停止本次操作链。不能在已经观察到外部输出或资源错误后继续执行旧队列。
        if state.queued != nil {
            state.error = "\(error.localizedDescription)；已取消等待中的后续切换"
            state.queued = nil
        }
    }

    private func ownedOutputs() -> [AudioOutput] {
        guard let route = resources.route else { return [] }
        return [AudioOutput(id: route.deviceID, uid: route.uid, name: "Auxmo 多设备输出", transport: kAudioDeviceTransportTypeAggregate)]
    }

    private func updateCleanup(_ snapshot: SystemAudioSnapshot) {
        let owned = !state.phase.isBusy && state.phase != .awaitingMembers
            && state.confirmed?.aggregate?.uid != resources.route?.uid ? ownedOutputs() : []
        state.pendingCleanup = owned + resources.unmanagedOutputs(in: snapshot)
    }

    /// 只在用户已经勾选的设备集合内继续播放，不选替代设备，也不把系统自动切走当成用户改意图。
    private func reconcileConfiguredMembers(_ snapshot: SystemAudioSnapshot, at now: Date) throws -> Bool {
        if let configured = state.configured, configured.isSimultaneous,
           state.confirmed?.intent.isSimultaneous == true || state.phase == .awaitingMembers {
            return try reconcileSimultaneousMembers(configured, in: snapshot, at: now)
        }
        return try reconcileSingleOutputWear(in: snapshot, at: now)
    }

    /// 单设备模式下与主动/外部切换共用同一出声授权判定：
    /// 耳机在线但未佩戴（或摘耳后传感器变为未知）时绝不放行播放，须看到明确佩戴证据并稳定 0.5 秒后再恢复。
    private func reconcileSingleOutputWear(in snapshot: SystemAudioSnapshot, at now: Date) throws -> Bool {
        let current = clockTime(for: now)
        if state.phase == .awaitingMembers,
           let configured = state.configured, !configured.isSimultaneous,
           let uid = configured.memberUIDs.first {
            let auth = try evaluateOutputAuthorization(uid: uid, in: snapshot)
            if auth.authorizedToPlay {
                if let since = memberRecoverySince[uid], (current - since) >= 0.5 {
                    memberRecoverySince.removeValue(forKey: uid)
                    state.unavailableMemberUIDs = []
                    performRequest(.single(uid), at: now, updatesConfiguration: false)
                    return true
                }
                if memberRecoverySince[uid] == nil { memberRecoverySince[uid] = current }
                state.unavailableMemberUIDs = [uid]
                updateCleanup(snapshot)
                return true
            }
            memberRecoverySince.removeValue(forKey: uid)
            state.unavailableMemberUIDs = [uid]
            if let actual = state.actualOutput, !actual.isAggregate, actual.uid != uid,
               try hardware.isAlive(actual.id) {
                if try protectUnexpectedOutput(actual, allowedUIDs: [uid], at: now) {
                    observe(try hardware.snapshot(), at: now)
                    return true
                }
            }
            updateCleanup(snapshot)
            return true
        }

        guard let confirmed = state.confirmed, !confirmed.intent.isSimultaneous else {
            return false
        }
        let auth = try evaluateOutputAuthorization(uid: confirmed.output.uid, in: snapshot)
        guard auth.alive, !auth.authorizedToPlay, let output = auth.output else {
            return false
        }

        try suspendSingleOutput(output, intent: .single(output.uid), notifiesBeforeChanging: true, in: snapshot)
        if let actual = state.actualOutput, !actual.isAggregate, actual.uid != output.uid,
           try hardware.isAlive(actual.id) {
            if try protectUnexpectedOutput(actual, allowedUIDs: [output.uid], at: now) {
                observe(try hardware.snapshot(), at: now)
                return true
            }
        }
        return true
    }

    private func reconcileSimultaneousMembers(_ configured: OutputRoutingIntent,
                                              in snapshot: SystemAudioSnapshot,
                                              at now: Date) throws -> Bool {
        let current = clockTime(for: now)
        var available: [String] = []
        var unavailable: [String] = []
        for uid in configured.memberUIDs {
            let auth = try evaluateOutputAuthorization(uid: uid, in: snapshot)
            if auth.authorizedToPlay {
                if state.unavailableMemberUIDs.contains(uid) {
                    if let since = memberRecoverySince[uid], (current - since) >= 0.5 {
                        available.append(uid)
                    } else {
                        if memberRecoverySince[uid] == nil { memberRecoverySince[uid] = current }
                        unavailable.append(uid)
                    }
                } else { available.append(uid) }
            } else {
                memberRecoverySince.removeValue(forKey: uid)
                unavailable.append(uid)
            }
        }
        state.unavailableMemberUIDs = unavailable
        if (!unavailable.isEmpty || state.phase == .awaitingMembers
            || available != state.confirmed?.intent.memberUIDs), !available.isEmpty,
           isUserSelectingOutput?() == true,
           let actual = state.actualOutput, !actual.isAggregate,
           actual.id != state.confirmed?.output.id, try hardware.isAlive(actual.id) {
            // 系统界面的明确选择仍优先；不因保留了旧勾选而反复改回组合。
            performRequest(.single(actual.uid), at: now, updatesConfiguration: true)
            return true
        }
        guard !available.isEmpty else {
            if state.phase != .awaitingMembers {
                try notifyBeforeChanging()
                state.confirmed = nil
                state.desired = configured
                state.phase = .awaitingMembers
                state.error = nil
                state.warning = nil
                preemption.reset()
                warningDeviceUID = nil
            }
            if let actual = state.actualOutput, !actual.isAggregate, try hardware.isAlive(actual.id) {
                if try protectUnexpectedOutput(actual, allowedUIDs: configured.memberUIDs, at: now) {
                    observe(try hardware.snapshot(), at: now)
                    return true
                }
            }
            updateCleanup(snapshot)
            return true
        }
        if state.phase == .awaitingMembers || available != state.confirmed?.intent.memberUIDs {
            if let actual = state.actualOutput, !actual.isAggregate,
               !configured.memberUIDs.contains(actual.uid), try hardware.isAlive(actual.id) {
                // 即使仍有合法成员，也先静音系统临时选中的组外出口；合法成员本身绝不静音。
                try notifyBeforeChanging()
                if try protectUnexpectedOutput(actual, allowedUIDs: configured.memberUIDs, at: now) {
                    observe(try hardware.snapshot(), at: now)
                    return true
                }
            }
            // 沿用正常资源释放/创建/读回确认，不再在旧组合上反复抢默认输出。
            performRequest(.simultaneous(available), at: now, updatesConfiguration: false)
            return true
        }
        if let confirmed = state.confirmed, let actual = state.actualOutput,
           unavailable.contains(actual.uid), actual.id != confirmed.output.id {
            // 摘耳期间系统可能再次选中不可用成员；只恢复已验证的剩余路由，不计作设备抢占。
            if confirmed.aggregate != nil { try resources.validate(snapshot: snapshot) }
            step = .activation(confirmed.output)
            state.desired = confirmed.intent
            deadline = current + confirmationTimeout
            state.phase = .awaitingHAL
            try hardware.select(confirmed.output.id)
            observe(try hardware.snapshot(), at: now)
            return true
        }
        return false
    }

    /// 设备身份以 UID 为准；快照中同一 UID 的新句柄才是当前真实播放设备。
    private func confirmedDeviceIDs(_ confirmed: ConfirmedOutputRoute,
                                    in snapshot: SystemAudioSnapshot) -> Set<AudioDeviceID> {
        guard let aggregate = confirmed.aggregate else {
            guard let current = snapshot.outputs.first(where: { $0.uid == confirmed.output.uid }) else { return [] }
            return [current.id]
        }
        var result: Set<AudioDeviceID> = []
        if let current = snapshot.outputs.first(where: { $0.uid == aggregate.uid }) {
            result.insert(current.id)
        }
        for member in aggregate.outputs {
            if let current = snapshot.outputs.first(where: { $0.uid == member.uid }) {
                result.insert(current.id)
            }
        }
        return result
    }

    /// 蓝牙重连后 AudioDeviceID 会变化，但物理设备 UID 不变。
    /// 已确认路由和控制目标都必须换到新句柄，不能把同一台耳机误判成外部切换。
    private func refreshConfirmedHandles(in snapshot: SystemAudioSnapshot) {
        guard let confirmed = state.confirmed else { return }
        // 查不到 UID 时只保留历史意图供离线保护使用，不把旧 ID 当作当前设备的身份凭据。
        guard let output = snapshot.outputs.first(where: { $0.uid == confirmed.output.uid }) else { return }
        var aggregate = confirmed.aggregate
        if let route = aggregate {
            guard let aggregateOutput = snapshot.outputs.first(where: { $0.uid == route.uid }) else { return }
            let members = route.outputs.compactMap { member in
                snapshot.outputs.first { $0.uid == member.uid }
            }
            // 不用残留句柄补齐缺失成员，也不缩减保存的组；成员离线由正常组协调流程处理。
            guard members.count == route.outputs.count else { return }
            aggregate = MultiOutputRoute(deviceID: aggregateOutput.id, uid: route.uid,
                                         outputs: members, mainOutputUID: route.mainOutputUID,
                                         previousOutputUID: route.previousOutputUID,
                                         sampleRate: route.sampleRate)
        }
        if output != confirmed.output || aggregate != confirmed.aggregate {
            state.confirmed = ConfirmedOutputRoute(intent: confirmed.intent, output: output, aggregate: aggregate)
        }
    }

    private func failReadingActual(_ operationError: Error, at now: Date) {
        if deferPendingObservation(operationError, at: now) { return }
        do {
            let snapshot = try hardware.snapshot()
            resources.recordUnmanagedOutputs(in: snapshot)
            if let unavailable = operationError as? MultiOutputMembersUnavailable,
               let configured = state.configured, configured.isSimultaneous,
               !unavailable.memberUIDs.isEmpty,
               Set(unavailable.memberUIDs).isSubset(of: Set(configured.memberUIDs)),
               state.phase != .failed {
                // 稳态、创建后校验、激活确认三个入口都回到同一成员续播流程，不能各自锁存失败。
                do {
                    if state.confirmed != nil { try notifyBeforeChanging() }
                    for uid in unavailable.memberUIDs {
                        memberRecoverySince.removeValue(forKey: uid)
                        if let output = snapshot.outputs.first(where: { $0.uid == uid }),
                           try hardware.isAlive(output.id), try hardware.isWorn(output.id) != true {
                            memberRecoveryRequiresEvidence.insert(uid)
                        }
                    }
                    state.unavailableMemberUIDs = configured.memberUIDs.filter {
                        state.unavailableMemberUIDs.contains($0) || unavailable.memberUIDs.contains($0)
                    }
                    state.confirmed = nil
                    state.desired = configured
                    state.phase = .awaitingMembers
                    state.actualOutput = snapshot.outputs.first { $0.id == snapshot.selectedID }
                    state.error = nil
                    state.warning = nil
                    step = nil
                    deadline = nil
                    preemption.reset()
                    warningDeviceUID = nil
                    _ = try reconcileConfiguredMembers(snapshot, at: now)
                    return
                } catch {
                    fail(error, snapshot: snapshot, at: now)
                    return
                }
            }
            do {
                let system = try hardware.selectedSystemOutputID()
                fail(operationError, snapshot: snapshot, systemOutputID: system, at: now)
            } catch {
                fail(AudioFailure("\(operationError.localizedDescription)；无法确认提示音输出：\(error.localizedDescription)"),
                     snapshot: snapshot, at: now)
            }
        } catch {
            fail(AudioFailure("\(operationError.localizedDescription)；无法读回实际输出：\(error.localizedDescription)"),
                 snapshot: nil, at: now)
        }
    }

    private func drainQueue(at now: Date) {
        guard let queued = state.queued else { return }
        state.queued = nil
        request(queued, at: now)
    }
}
