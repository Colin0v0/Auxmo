import AppKit
import CoreAudio
import CoreGraphics
import SwiftUI
import OSLog
import AuxmoCore

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()
    private static let audioLog = Logger(subsystem: "com.colin0v0.auxmo.app", category: "ApplicationAudio")
    /// 诊断事件只保留近期状态变化；容量与去重由日志对象统一约束。
    let diagnosticEventLog = DiagnosticEventLog()
    let headphones: HeadphoneControllerGroup
    private let observesHeadphones: Bool
    @Published private(set) var headphoneControl = HeadphoneControlSelection()
    @Published private(set) var audio: SystemAudioSnapshot?
    @Published private(set) var audioError: String? {
        didSet { recordDiagnosticChange("audio", old: oldValue, new: audioError) }
    }
    @Published private(set) var inputAudio: SystemInputSnapshot?
    @Published private(set) var inputError: String? {
        didSet { recordDiagnosticChange("input", old: oldValue, new: inputError) }
    }
    @Published private(set) var inputOperationError: String? {
        didSet { recordDiagnosticChange("inputOperation", old: oldValue, new: inputOperationError) }
    }
    @Published private(set) var applications: [ApplicationAudioRow] = []
    /// 展示列表独立于实时进程目录；切路由时保留行身份，不用短暂的停流驱动界面增删。
    @Published private(set) var playingApplications: [ApplicationAudioRow] = []
    /// 全局安全静音只在本次运行内有效；它叠加在每个 App 自己的静音意图之上。
    @Published private(set) var globalSafetyMuteEnabled = false
    /// 全局安全静音开启但因既有故障（无活跃静音 Tap）而尚未被静音覆盖的正在发声应用 ID。
    @Published private(set) var globalSafetyMuteUncoveredApplicationIDs: [String] = []
    @Published private(set) var registeredProcessCount = 0
    @Published private(set) var audioCaptureAccess: SystemAudioCaptureAccess = .notDetermined {
        didSet {
            guard oldValue != audioCaptureAccess else { return }
            diagnosticEventLog.record(category: "permission", message: audioCaptureAccess.rawValue)
        }
    }
    @Published private(set) var processError: String? {
        didSet { recordDiagnosticChange("process", old: oldValue, new: processError) }
    }
    @Published private(set) var mixStates: [String: ApplicationMixState] = [:]
    /// 保留每个应用最近一次真实峰值，列表与统计共用同一份可听活动事实。
    private var applicationActivityStates: [String: ApplicationAudioActivityState] = [:]
    var sessions: [String: any ApplicationAudioSession] { sessionCoordinator.sessions }
    // 配置所有权交给独立对象；AppModel 只协调已知配置与真实音频会话。
    let routes: StoredConfiguration<[String: AppAudioRoute]>
    let effects: ApplicationAudioEffectsLibrary
    var appAudioRoutes: [String: AppAudioRoute] { routes.value ?? [:] }
    var applicationRouteConfigurationAvailable: Bool { routes.available }
    var appAudioRoutePersistenceError: String? { routes.error }
    var appAudioEffects: [String: AppAudioEffectSettings] { effects.settings.value ?? [:] }
    var appAudioEffectCustomPresets: [AppAudioEffectCustomPreset] { effects.presets.value ?? [] }
    var appAudioEffectPersistenceError: String? { effects.error }
    var applicationEffectConfigurationAvailable: Bool { effects.settings.available }
    var applicationEffectPresetsAvailable: Bool { effects.presets.available }
    var bypassedApplicationAudioEffectKeys: Set<String> { effects.bypassedKeys }
    var applicationEffectsEnabled: Bool { effects.enabled }
    @Published var operationError: String? {
        didSet { recordDiagnosticChange("operation", old: oldValue, new: operationError) }
    }
    @Published private(set) var cleanupErrors: [String: String] = [:] {
        didSet { recordCleanupErrorChanges(from: oldValue) }
    }
    @Published private(set) var outputRouting = OutputRoutingState() {
        didSet { recordRoutingChange(from: oldValue) }
    }
    /// 引擎每次协调后产出的不可变音频拓扑计划与逐应用路由因果解释。
    @Published private(set) var audioGraphPlan: AudioGraphPlan = .empty
    /// 最近一次硬件快照确认存活的非聚合真实物理输出表，供独立应用路由与引擎 Sink 共享。
    private(set) var alivePhysicalOutputs: [AudioOutput] = []
    var routeExplanations: [String: AudioRouteExplanation] { audioGraphPlan.explanations }
    func routeExplanation(for applicationID: String) -> AudioRouteExplanation? {
        audioGraphPlan.explanations[applicationID]
    }
    let sessionCoordinator: AudioSessionCoordinator
    var multiOutputRoute: MultiOutputRoute? { outputRouting.confirmed?.aggregate }
    var multiOutputError: String? { outputRouting.error }
    var singleOutputTargetUID: String? {
        guard let confirmed = outputRouting.confirmed, confirmed.intent.isSimultaneous,
              confirmed.intent.memberUIDs.count == 1 else { return nil }
        return confirmed.output.uid
    }
    var routing: OutputRoutingController { sessionCoordinator.routing }
    private let applicationEnvironment: ApplicationAudioEnvironment?
    var routingNow: Date {
        if let applicationEnvironment { return applicationEnvironment.now() }
        return Date()
    }
    private var routingMonotonicNow: TimeInterval {
        if let monotonic = applicationEnvironment?.monotonicNow { return monotonic() }
        if applicationEnvironment == nil { return ProcessInfo.processInfo.systemUptime }
        return routingNow.timeIntervalSinceReferenceDate
    }
    private var routeConfirmationTimer: Timer?
    /// 蓝牙重连时 HAL 会在短时间内先切换默认句柄、后补齐输出流；只在这个有界窗口内等待收敛。
    private var pendingAudioSnapshotDeadline: TimeInterval?
    /// 仅用于界面稳定：路由确认后给音频进程三秒重新注册，绝不用于创建或保活音频会话。
    private var applicationListSettleDeadline: TimeInterval?
    let outputHardware: MultiOutputHardware
    private let monitorsSystem: Bool
    private let readInputSnapshot: () throws -> SystemInputSnapshot
    private var timer: Timer?
    /// 静音下发与短周期发现的所有权独立于音频路由协调。
    private let safetyMute = GlobalSafetyMuteController()
    let deviceMuteConfirmations = DeviceMuteConfirmationController()
    private let metering = ApplicationMeterController()
    /// 面板隐藏时仍需要确认应用是否真的发声；探针与前台协调器会话互斥。
    private let activityMonitor: ApplicationAudioActivityMonitor?
    /// 本机音频统计只记录已确认的活跃应用与输出设备，数据保存在用户本地。
    let listeningStatistics = ListeningStatisticsStore()
    private var metersVisible: Bool { metering.visible }
    /// 只有当前显示麦克风页的可见面板才需要枚举输入设备；隐藏页不因全局静音轮询反复读取 HAL。
    private(set) var inputControlsVisibleSurfaces: Set<MeterSurface> = []
    private var shouldRefreshInputs: Bool {
        InputRefreshPolicy.isNeeded(monitorsSystem: monitorsSystem,
                                    selectedSurfaces: inputControlsVisibleSurfaces,
                                    visibleSurfaces: metering.visibleSurfacesSnapshot)
    }
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var screenSleepObserver: NSObjectProtocol?
    private var screenWakeObserver: NSObjectProtocol?
    private var activationObserver: NSObjectProtocol?
    /// 统一的系统睡眠生命周期标志：休眠期间禁止定时器、HAL 监听或刷新提前拉起任何音频会话。
    private(set) var isSystemSleeping = false
    private var outputRouteListener: AudioObjectPropertyListenerBlock?
    private var processListListener: AudioObjectPropertyListenerBlock?
    private var eventRefreshTask: Task<Void, Never>?
    private var idlePollTick = 0
    private var mediaOutputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    private var systemOutputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    private var devicesAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    private var processListAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyProcessObjectList,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    private enum Lifecycle { case running, stopping, stopped }
    private var lifecycle: Lifecycle = .running
    var isShutdown: Bool { lifecycle == .stopped }
    var isShuttingDown: Bool { lifecycle == .stopping }
    private var shutdownRouteRequested = false
    /// 退出只做一次兜底扫描；取消退出后再次点击退出必须重新读取 HAL。
    private var shutdownSweepCompleted = false

    /// 权限撤销后仍必须允许关闭全局静音，不能把用户困在已开启状态。
    var canChangeGlobalSafetyMute: Bool {
        globalSafetyMuteEnabled
            || (applicationRouteConfigurationAvailable
                && audioCaptureAccess.allowsApplicationAudio
                && !applicationAudioUnavailable)
    }

    /// 正式应用在主线程显式取得 HAL，避免默认参数在非隔离上下文读取主线程状态。
    convenience init(startsMonitoring: Bool = true) {
        self.init(outputHardware: .live, startsMonitoring: startsMonitoring,
                  appAudioEffectsEnabled: AppSettings.shared.appAudioEffectsEnabled == true)
    }

    /// 测试可注入只驻留内存的 HAL，并关闭系统监听，避免测试修改用户的音频设置。
    init(outputHardware: MultiOutputHardware, startsMonitoring: Bool = true,
         applicationAudio: ApplicationAudioEnvironment? = nil,
         audioEngine: AuxmoAudioEngine? = nil,
         headphoneControllerFactory: (() -> HeadphoneController)? = nil,
         userIsSelectingOutput: (() -> Bool)? = nil,
         appAudioRouteStore: AppAudioRouteStore? = nil,
         appAudioEffectStore: AppAudioEffectStore? = nil,
         appAudioEffectsEnabled: Bool = false,
         readInputSnapshot: @escaping () throws -> SystemInputSnapshot = SystemInput.snapshot) {
        let engine = audioEngine ?? AuxmoAudioEngine()
        if let headphoneControllerFactory {
            self.headphones = HeadphoneControllerGroup(makeController: headphoneControllerFactory)
        } else { self.headphones = HeadphoneControllerGroup() }
        self.observesHeadphones = startsMonitoring || headphoneControllerFactory != nil
        self.outputHardware = outputHardware
        self.monitorsSystem = startsMonitoring
        self.readInputSnapshot = readInputSnapshot
        let routeStore = appAudioRouteStore ?? AppAudioRouteStore()
        self.routes = StoredConfiguration(read: routeStore.load, write: routeStore.save)
        let effectStore = appAudioEffectStore ?? AppAudioEffectStore()
        self.effects = ApplicationAudioEffectsLibrary(store: effectStore, enabled: appAudioEffectsEnabled)
        let environment: ApplicationAudioEnvironment?
        if let applicationAudio { environment = applicationAudio }
        else if startsMonitoring { environment = .live(engine: engine) }
        else { environment = nil }
        self.applicationEnvironment = environment
        if let makeActivitySession = environment?.makeActivitySession {
            self.activityMonitor = ApplicationAudioActivityMonitor(makeSession: makeActivitySession)
        } else {
            self.activityMonitor = nil
        }
        let monotonicClock: (() -> TimeInterval)? = environment?.monotonicNow
            ?? (environment == nil ? { ProcessInfo.processInfo.systemUptime } : nil)
        let router = OutputRoutingController(hardware: outputHardware, monotonicNow: monotonicClock)
        sessionCoordinator = AudioSessionCoordinator(
            engine: engine,
            routing: router,
            now: { environment?.now() ?? Date() },
            monotonicNow: monotonicClock,
            makeSession: { group, output, playbackRoute, mode in
                // 没有环境的宿主不会协调应用；绝不替测试或只读宿主打开真实音频设备。
                guard let environment else { preconditionFailure("没有配置应用音频会话工厂") }
                return environment.makeSession(group, output, playbackRoute, mode)
            }
        )
        sessionCoordinator.onResourcesChanged = { [weak self] in
            guard let self else { return }
            let current = self.sessionCoordinator.cleanupErrors
            if self.cleanupErrors != current { self.cleanupErrors = current }
            else { self.objectWillChange.send() }
        }
        sessionCoordinator.onEvent = { [weak self] event in self?.handleSessionEvent(event) }
        routing.isUserSelectingOutput = userIsSelectingOutput ?? SystemOutputPicker.isInUse
        routing.hasRecentPlaybackSignal = { [weak self] in
            guard let self, !self.globalSafetyMuteEnabled, self.processError == nil else { return false }
            let now = self.routingMonotonicNow
            return self.applications.contains { app in
                self.isConfirmedAudibleApplication(app, at: now)
            }
        }
        routing.beforeAdoptingUnexpectedOutput = { [weak self] output in
            guard let self else { return }
            self.deviceMuteConfirmations.cancel(.init(direction: .output, uid: output.uid))
            // 写入后尚未读回的情况交回路由事务等待，不把它伪装成成功，也不立即锁存永久失败。
            do { try self.outputHardware.setMute(true, output.id) }
            catch let pending as AudioDeviceMutePending {
                self.diagnosticEventLog.record(category: "outputProtection", message: "unexpected output mute awaiting confirmation: \(output.uid)")
                throw pending
            }
            self.diagnosticEventLog.record(category: "outputProtection", message: "unexpected output muted: \(output.uid)")
        }
        routing.didChange = { [weak self] state in
            guard let self else { return }
            let wasBusy = self.outputRouting.phase.isBusy
            let beganSwitch = !wasBusy && state.phase.isBusy
            let finishedSwitch = wasBusy && !state.phase.isBusy && state.phase != .failed
            let changedRoute = self.outputRouting.confirmed != nil && state.confirmed != nil
                && self.outputRouting.confirmed?.output.uid != state.confirmed?.output.uid
            if beganSwitch || finishedSwitch || changedRoute {
                self.applicationListSettleDeadline = self.routingMonotonicNow + 3
            }
            if state.phase == .failed { self.applicationListSettleDeadline = nil }
            if self.outputRouting != state { self.outputRouting = state }
        }
        // 转发只读配置状态的变更，不再由 AppModel 同时维护第二份可写集合。
        routes.willChange = { [weak self] in self?.objectWillChange.send() }
        effects.willChange = { [weak self] in self?.objectWillChange.send() }
        effects.settings.willChange = { [weak self] in self?.objectWillChange.send() }
        effects.presets.willChange = { [weak self] in self?.objectWillChange.send() }
        for (category, recordError) in [("appAudioRoutePersistence", routes.error),
                                        ("appAudioEffectPersistence", effects.settings.error),
                                        ("appAudioPresetPersistence", effects.presets.error)] {
            if let recordError { diagnosticEventLog.record(category: category, message: recordError) }
        }
        routes.errorDidChange = { [weak self] error in
            self?.diagnosticEventLog.record(category: "appAudioRoutePersistence", message: error ?? "cleared")
        }
        effects.settings.errorDidChange = { [weak self] error in
            self?.diagnosticEventLog.record(category: "appAudioEffectPersistence", message: error ?? "cleared")
        }
        effects.presets.errorDidChange = { [weak self] error in
            self?.diagnosticEventLog.record(category: "appAudioPresetPersistence", message: error ?? "cleared")
        }
        refresh()
        diagnosticEventLog.record(category: "lifecycle",
                                  message: "launched Auxmo \(AuxmoVersion.current)")
        guard monitorsSystem else { return }
        // 从系统设置返回后复查授权，不信任首次启动的“已经申请过”标记。
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        installOutputRouteListener()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshForPeriodicTimer() }
        }
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification,
                                                                          object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleSystemWillSleep() }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                                                                         object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleSystemDidWake() }
        }
        screenSleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleScreensDidSleep() }
        }
        screenWakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleScreensDidWake() }
        }
    }

    /// 系统即将睡眠：冻结定时器/路由事务期限、闭合统计窗口、暂停全部混音会话并停掉全部物理 Sink IOProc。
    func handleSystemWillSleep() {
        guard !isShuttingDown, !isShutdown else { return }
        isSystemSleeping = true
        diagnosticEventLog.record(category: "lifecycle", message: "system will sleep")
        eventRefreshTask?.cancel()
        eventRefreshTask = nil
        routeConfirmationTimer?.invalidate()
        routeConfirmationTimer = nil
        safetyMute.stopRefresh()
        deviceMuteConfirmations.cancelAll()
        // 休眠前先闭合当前统计采样窗口再落盘，防止短休眠（<120s）时长被误计入聆听时长。
        listeningStatistics.record(at: routingNow, observations: [])
        listeningStatistics.persist()
        // 休眠会中断音频回调；清醒后必须重新观察真实峰值，不能沿用休眠前的活动窗口。
        applicationActivityStates.removeAll()
        activityMonitor?.shutdown()
        routing.suspendForSystemSleep()
        headphones.suspend()
        pauseManagedApplicationsForSleep()
        sessionCoordinator.suspendForSleep()
    }

    /// 系统唤醒：解冻生命周期、为被休眠打断的路由事务重新授予确认期限，并恢复本次休眠暂停的应用。
    func handleSystemDidWake() {
        guard !isShutdown, !isShuttingDown else { return }
        isSystemSleeping = false
        diagnosticEventLog.record(category: "lifecycle", message: "system did wake")
        routing.resumeFromSystemSleep(at: routingNow)
        routing.beginScreenWakeObservation(at: routingNow)
        headphones.resume()
        refresh()
        recoverApplicationsPausedForSleep()
        updateSafetyMuteRefreshTimer()
        refresh()
    }

    /// 熄屏时若当前为 HDMI/DisplayPort 显示器输出，登记亮屏回归豁免，避免亮屏时把显示器误判成抢占或意外静音。
    func handleScreensDidSleep() {
        guard !isShutdown, !isShuttingDown, !isSystemSleeping else { return }
        if let confirmed = outputRouting.confirmed, !confirmed.output.isAggregate,
           confirmed.output.transport == kAudioDeviceTransportTypeHDMI
            || confirmed.output.transport == kAudioDeviceTransportTypeDisplayPort {
            routing.noteExpectedScreenWakeOutput(confirmed.output.uid)
        }
    }

    func handleScreensDidWake() {
        guard !isShutdown, !isShuttingDown, !isSystemSleeping else { return }
        routing.beginScreenWakeObservation(at: routingNow)
        refresh()
    }

    private func recordDiagnosticChange(_ category: String, old: String?, new: String?) {
        guard old != new else { return }
        diagnosticEventLog.record(category: category, message: new ?? "cleared")
    }

    private func recordCleanupErrorChanges(from previous: [String: String]) {
        for key in Set(previous.keys).union(cleanupErrors.keys).sorted() {
            guard previous[key] != cleanupErrors[key] else { continue }
            if let message = cleanupErrors[key] {
                diagnosticEventLog.record(category: "cleanup", message: "\(key): \(message)")
            } else {
                diagnosticEventLog.record(category: "cleanup", message: "\(key): cleared")
            }
        }
    }

    private func recordRoutingChange(from previous: OutputRoutingState) {
        guard previous.phase != outputRouting.phase
                || previous.error != outputRouting.error
                || previous.warning != outputRouting.warning
                || previous.confirmed?.output.uid != outputRouting.confirmed?.output.uid
                || previous.actualOutput?.uid != outputRouting.actualOutput?.uid else {
            return
        }
        var parts = ["phase=\(outputRouting.phase.diagnosticDescription)"]
        if let output = outputRouting.confirmed?.output {
            parts.append("confirmed=\(output.uid)")
        }
        if let output = outputRouting.actualOutput {
            parts.append("actual=\(output.uid)")
        }
        if let error = outputRouting.error {
            parts.append("error=\(error)")
        }
        if let warning = outputRouting.warning {
            parts.append("warning=\(warning)")
        }
        diagnosticEventLog.record(category: "routing", message: parts.joined(separator: " | "))
    }

    /// 监听默认输出、物理设备列表与音频进程对象列表变化；通过 120ms 去抖合并突发事件，兼顾低延迟响应与低唤醒功耗。
    private func installOutputRouteListener() {
        let routeListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        outputRouteListener = routeListener
        _ = AudioObjectAddPropertyListenerBlock(HAL.system, &mediaOutputAddress, DispatchQueue.main, routeListener)
        _ = AudioObjectAddPropertyListenerBlock(HAL.system, &systemOutputAddress, DispatchQueue.main, routeListener)

        let discoveryListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.scheduleEventDrivenRefresh() }
        }
        processListListener = discoveryListener
        _ = AudioObjectAddPropertyListenerBlock(HAL.system, &devicesAddress, DispatchQueue.main, discoveryListener)
        _ = AudioObjectAddPropertyListenerBlock(HAL.system, &processListAddress, DispatchQueue.main, discoveryListener)
    }

    private func scheduleEventDrivenRefresh() {
        guard !isShutdown, !isShuttingDown, !isSystemSleeping else { return }
        eventRefreshTask?.cancel()
        eventRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled, let self, !self.isShutdown, !self.isShuttingDown, !self.isSystemSleeping else { return }
            self.eventRefreshTask = nil
            self.refresh()
        }
    }

    private func removeOutputRouteListener() {
        eventRefreshTask?.cancel()
        eventRefreshTask = nil
        if let outputRouteListener {
            _ = AudioObjectRemovePropertyListenerBlock(HAL.system, &mediaOutputAddress,
                                                       DispatchQueue.main, outputRouteListener)
            _ = AudioObjectRemovePropertyListenerBlock(HAL.system, &systemOutputAddress,
                                                       DispatchQueue.main, outputRouteListener)
            self.outputRouteListener = nil
        }
        if let processListListener {
            _ = AudioObjectRemovePropertyListenerBlock(HAL.system, &devicesAddress,
                                                       DispatchQueue.main, processListListener)
            _ = AudioObjectRemovePropertyListenerBlock(HAL.system, &processListAddress,
                                                       DispatchQueue.main, processListListener)
            self.processListListener = nil
        }
    }

    func refresh() {
        guard !isShutdown, !isShuttingDown, !isSystemSleeping else { return }
        refreshAudio()
        let awaitingPendingSnapshot = pendingAudioSnapshotDeadline.map { routingMonotonicNow < $0 } == true
        guard applicationEnvironment != nil, !awaitingPendingSnapshot,
              !routing.hasPendingObservation else { return }
        refreshApplicationState()
    }

    /// 面板隐藏且当前无活跃播放、无受管会话时降低轮询频率（每 6 秒复核一次），
    /// 新发声应用和设备插拔由 HAL 属性监听在 120ms 内即时唤醒。
    private func refreshForPeriodicTimer() {
        guard !isShutdown, !isShuttingDown, !isSystemSleeping else { return }
        refreshAudio()
        let awaitingPendingSnapshot = pendingAudioSnapshotDeadline.map { routingMonotonicNow < $0 } == true
        guard applicationEnvironment != nil, !awaitingPendingSnapshot,
              !routing.hasPendingObservation else { return }
        if shouldRefreshApplicationStateDuringPolling {
            idlePollTick = 0
            refreshApplicationState()
        } else {
            idlePollTick += 1
            if idlePollTick >= 3 {
                idlePollTick = 0
                refreshApplicationState()
            }
        }
    }

    private var shouldRefreshApplicationStateDuringPolling: Bool {
        metersVisible
            || shouldRefreshInputs
            || !sessions.isEmpty
            || activityMonitor?.hasSessions == true
            || !playingApplications.isEmpty
            || globalSafetyMuteEnabled
            || processError != nil
            || !cleanupErrors.isEmpty
            || outputRouting.phase.isBusy
            || mixStates.values.contains(where: \.managed)
    }

    private func refreshApplicationState() {
        guard !isShutdown, !isShuttingDown else { return }
        guard let applicationEnvironment else { return }
        refreshAudioCaptureAccess()
        if shouldRefreshInputs { refreshInputs() }
        var didReadApplications = false
        do {
            let retained = Set(mixStates.keys.filter { mixStates[$0]?.managed == true || sessions[$0] != nil })
            let observation = try applicationEnvironment.readApplications(retained)
            if registeredProcessCount != observation.processCount { registeredProcessCount = observation.processCount }
            let nextApplications = observation.rows
            if applications != nextApplications { applications = nextApplications }
            consumeApplicationActivityPeaks()
            if processError != nil { processError = nil }
            didReadApplications = true
        } catch {
            // 枚举失败就报告失败并暂停；不换另一份进程来源，也不把读取失败伪装成零个进程。
            metering.clearAll()
            if processError != error.localizedDescription { processError = error.localizedDescription }
            pauseForProcessReadFailure(error)
        }
        // 轮询结果未变化时不能写回 @Published 字典，否则整个面板会每两秒无意义重算一次。
        var nextMixStates = mixStates
        var mixStatesChanged = false
        for app in applications where nextMixStates[app.id] == nil {
            nextMixStates[app.id] = ApplicationMixState()
            mixStatesChanged = true
        }
        // 每次只读刷新都重新检查冲突事实，不把上一次错误当作当前进程仍存活的证据。
        let fineTuneRunning = isFineTuneRunning
        for key in Array(nextMixStates.keys) {
            guard var state = nextMixStates[key] else { continue }
            let previous = state
            state.updateFineTuneAvailability(isRunning: fineTuneRunning)
            if state != previous {
                nextMixStates[key] = state
                mixStatesChanged = true
            }
        }
        if mixStatesChanged { mixStates = nextMixStates }
        if processError == nil { recoverProcessReadFailures() }
        reconcileSessions()
        if didReadApplications {
            recordListeningStatisticsFromEngine()
            // 协调和统计消费本轮最后一批峰值后再发布，故障和恢复无需等待下次轮询。
            updateApplicationList(from: applications)
            prepareLevelSources(for: playingApplications + inactiveControlledApplications)
        }
    }

    private func recordListeningStatisticsFromEngine() {
        // 统计前先消费最新峰值，后台面板不可见时也能基于真实声音而非空输出流累计。
        consumeApplicationActivityPeaks()
        guard let snapshot = audio, !outputRouting.phase.isBusy, outputRouting.phase != .failed,
              snapshot.outputs.contains(where: { $0.id == snapshot.selectedID }) else {
            // 未确认系统输出时结束本次采样，不能把等待时间算到下次恢复后的设备。
            listeningStatistics.record(at: routingNow, observations: [])
            return
        }
        let unavailable = Set(outputRouting.unavailableMemberUIDs)
        let activeOutputs = snapshot.outputs.filter { !$0.isAggregate && !unavailable.contains($0.uid) }
        let observations = applications.compactMap { app -> ListeningPlaybackObservation? in
            guard isConfirmedAudibleApplication(app, at: routingMonotonicNow) else { return nil }
            let outputs: [AudioOutput]
            if let session = sessions[app.id], session.mode == .mixing {
                if session.isActive && !session.isSuspendedForOutputChange {
                    let actualUIDs = Set(session.playbackRoute.playbackDeviceUIDs)
                    outputs = activeOutputs.filter { actualUIDs.contains($0.uid) }
                } else {
                    outputs = []
                }
            } else {
                outputs = audioGraphPlan.activeOutputs(for: app.id, onlineOutputs: activeOutputs)
            }
            return ListeningPlaybackObservation(application: app, outputs: outputs)
        }
        listeningStatistics.record(at: routingNow, observations: observations)
    }

    /// 权限由独立提示控制器展示，不向每个应用锁存同一条错误。
    /// 撤销权限时先停止静音/重放会话，保留音量与路由意图；授权后再重新协调。
    @discardableResult
    func refreshAudioCaptureAccess() -> Bool {
        guard let applicationEnvironment else { return false }
        let access = applicationEnvironment.captureAccess()
        if audioCaptureAccess != access { audioCaptureAccess = access }
        if !access.allowsApplicationAudio {
            for key in Array(sessions.keys) where cleanupErrors[key] == nil { stop(key) }
            activityMonitor?.shutdown()
            metering.clearAll()
            if globalSafetyMuteEnabled {
                globalSafetyMuteEnabled = false
                globalSafetyMuteUncoveredApplicationIDs = []
                safetyMute.stopRefresh()
            }
        }
        return access.allowsApplicationAudio
    }

    @discardableResult
    func openAudioCaptureSettings() -> Bool {
        if !NSWorkspace.shared.open(AudioCapturePermissionAlert.systemSettingsURL) {
            operationError = "未能打开系统设置，请手动进入隐私与安全性 → 屏幕与系统音频录制。"
            return false
        }
        return true
    }

    private func prepareLevelSources(for rows: [ApplicationAudioRow]) { metering.prepare(for: rows) }

    /// 界面和 APP 只消费阶段机确认过的事实，刷新本身不抢回任何外部默认输出。
    func refreshAudio() {
        guard !isShutdown, !isShuttingDown, !isSystemSleeping else { return }
        do {
            let fresh = try outputHardware.snapshot()
            pendingAudioSnapshotDeadline = nil
            let previous = outputRouting.confirmed
            routing.observe(fresh, at: routingNow)
            if routing.hasPendingObservation {
                // 尚未确认路由事实，撤销旧界面和播放会话的使用资格。
                suspendUncertainAudioObservation()
                updateRouteConfirmationActivity()
                return
            }
            guard let observed = routing.latestSnapshot else { throw AudioFailure("无法读回当前路由快照") }
            if audio != observed { audio = observed }
            // 只读一次设备存活状态。单输出 AirPlay/虚拟设备也要按真实存活判定，不套用多设备成员限制。
            let observedOutputs = observed.outputs.filter { output in
                !output.isAggregate && ((try? outputHardware.isAlive(output.id)) ?? false)
            }
            alivePhysicalOutputs = observedOutputs
            sessionCoordinator.observePhysicalOutputs(observedOutputs)
            if audioError != nil { audioError = nil }
            if let confirmed = outputRouting.confirmed, !outputRouting.phase.isBusy {
                // 唤醒瞬间若输出尚未收敛，等 confirmed 首次稳定后再自动恢复本次睡眠暂停的应用，避免永久卡死静音。
                recoverApplicationsPausedForSleep()
                // 路由请求可能在一次硬件读回内直接确认，不能让 APP 仍绑定旧输出后误判为外部变化。
                // rebind 本身只修改发生变化的托管行，不会在每轮轮询里重复发布状态。
                rebindManagedApplications(to: confirmed.output.uid)
                if previous != confirmed {
                    sessionCoordinator.resetRouteWait()
                    if outputRouting.phase == .stable { sessionCoordinator.discardReapply() }
                }
                // 明确请求确认后，以及外部媒体路由变化后，都跟随真实目标；真实 APP 错误仍不清除。
                if outputRouting.phase == .confirmed { completePendingApplicationReapplies(on: confirmed) }
            } else {
                // 切换期和失败态都优先保留静音 tap。
                // 非用户主动停止时销毁 tap 会立即恢复 App 原声，比短暂无声更危险。
                sessionCoordinator.preserveSessionsDuringRoutingObservation(isBusy: outputRouting.phase.isBusy)
                if outputRouting.phase == .failed, !routing.isAwaitingOutputProtection {
                    sessionCoordinator.discardReapply()
                    for key in Array(mixStates.keys) where mixStates[key]?.managed == true && mixStates[key]?.failure == nil {
                        markApplicationOutputChanged(for: key)
                    }
                }
            }
            if observesHeadphones { updateHeadphoneControl(from: observed) }
            updateRouteConfirmationActivity()
        } catch {
            // 切换中的旧对象尚未从 HAL 列表移除时，路由状态机继续等待确认；
            // 但设备快照已不可信，必须立即撤销旧输出继续播放许可并硬切断，绝不能凭旧快照继续外放。
            if routing.deferPendingObservation(error, at: routingNow) {
                suspendUncertainAudioObservation()
                updateRouteConfirmationActivity()
                return
            }
            // 被动上下线没有用户操作失败：静默等待真实设备枚举恢复。
            // 三秒内快速观察，之后仅使用常规轮询，避免设备离线时一直高频刷新。
            if error is AudioSnapshotPending, !outputRouting.phase.isBusy {
                suspendUncertainAudioObservation()
                if pendingAudioSnapshotDeadline == nil {
                    pendingAudioSnapshotDeadline = routingMonotonicNow + 3
                }
                updateRouteConfirmationActivity()
                return
            }
            // who? 是属性不可读，不是 !obj。设备重新注册时可能短暂返回这个值；
            // 只在同一次只读快照的三秒窗口内等待，持续缺属性仍按真实失败报告。
            if let failure = error as? AudioFailure,
               failure.status == kAudioHardwareUnknownPropertyError,
               !outputRouting.phase.isBusy, outputRouting.phase != .failed {
                if pendingAudioSnapshotDeadline == nil {
                    pendingAudioSnapshotDeadline = routingMonotonicNow + 3
                }
                if let until = pendingAudioSnapshotDeadline, routingMonotonicNow < until {
                    suspendUncertainAudioObservation()
                    updateRouteConfirmationActivity()
                    return
                }
            }
            pendingAudioSnapshotDeadline = nil
            routing.observationFailed(error)
            sessionCoordinator.discardReapply()
            updateRouteConfirmationActivity()
            if audio != nil { audio = nil }
            alivePhysicalOutputs = []
            if audioError != error.localizedDescription { audioError = error.localizedDescription }
            headphoneControl = HeadphoneControlSelection()
            headphones.outputUnavailable()
            // 先硬切断并暂停会话，再执行可能阻塞的物理 Sink 回收。
            pauseManagedApplications("系统音频状态读取失败：\(error.localizedDescription)")
            sessionCoordinator.observePhysicalOutputs([])
            refreshAudioGraphPlan()
        }
    }

    /// 系统快照不可信时不展示旧设备，也不让已接管会话继续持有旧播放路由。
    /// 资源释放失败沿用现有清理错误，不能静默掩盖。
    private func suspendUncertainAudioObservation() {
        if audio != nil { audio = nil }
        alivePhysicalOutputs = []
        headphoneControl = HeadphoneControlSelection()
        if observesHeadphones { headphones.outputUnavailable() }
        // 快照暂时不可信只撤销旧路由的使用资格，不销毁正在静音的 tap；先解绑边再清空物理输出表，避免跳过淡出。
        sessionCoordinator.preserveSessionsDuringRoutingObservation(isBusy: false)
        activityMonitor?.retire(activityMonitor?.sessionIDs ?? [])
        sessionCoordinator.observePhysicalOutputs([])
        refreshAudioGraphPlan()
    }

    /// 只在等待 HAL 或切换事务确认回调时短周期推进观察；不重复发出写请求，也不阻塞 UI 主线程。
    private func updateRouteConfirmationActivity() {
        guard monitorsSystem,
              outputRouting.phase.isBusy
                || routing.hasPendingRelease && outputRouting.phase != .failed
                || pendingAudioSnapshotDeadline.map({ routingMonotonicNow < $0 }) == true
                || routing.needsFastObservation(at: routingNow)
                || sessionCoordinator.hasPendingOutputSwitch else {
            routeConfirmationTimer?.invalidate(); routeConfirmationTimer = nil
            return
        }
        guard routeConfirmationTimer == nil else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.isShutdown, !self.isShuttingDown else { return }
                self.refreshAudio()
                // 过渡期间只观察路由；但系统路由已收敛或有输出边正在等待回调确认时，继续推进会话提交。
                if !self.outputRouting.phase.isBusy, !self.routing.hasPendingRelease,
                   self.pendingAudioSnapshotDeadline == nil, !self.routing.hasPendingObservation,
                   self.applicationEnvironment != nil {
                    self.refreshApplicationState()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        routeConfirmationTimer = timer
    }

    /// 耳机页与驱动共用全部存活可控物理设备；过滤 `isAlive == false` 避免唤醒初期把尚未就绪的蓝牙耳机锁成永久失败。
    private func updateHeadphoneControl(from snapshot: SystemAudioSnapshot) {
        let aliveOutputs = snapshot.outputs.filter { output in
            !output.isAggregate && ((try? outputHardware.isAlive(output.id)) ?? true)
        }
        let aliveSnapshot = SystemAudioSnapshot(outputs: aliveOutputs,
                                                selectedID: snapshot.selectedID,
                                                controls: snapshot.controls)
        var next = headphoneControl
        next.update(snapshot: aliveSnapshot, supports: { headphones.supports($0) })
        if next != headphoneControl { headphoneControl = next }
        headphones.updateOutputs(next.candidates)
    }

    private func refreshInputs() {
        do {
            let nextInput = try readInputSnapshot()
            if inputAudio != nextInput { inputAudio = nextInput }
            if inputError != nil { inputError = nil }
        } catch {
            if inputAudio != nil { inputAudio = nil }
            if inputError != error.localizedDescription { inputError = error.localizedDescription }
        }
    }

    private var isFineTuneRunning: Bool { applicationEnvironment?.hasMixerConflict() == true }

    /// 只稳定列表展示，不改变实时目录中的播放标记和进程对象，不能让旧流获得写入资格。
    private func updateApplicationList(from rows: [ApplicationAudioRow]) {
        let now = routingMonotonicNow
        let active = rows.filter { isVisibleApplication($0, at: now) }
        let activeIDs = Set(active.map(\.id))
        let current = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        let settling = outputRouting.phase.isBusy
            || applicationListSettleDeadline.map { routingMonotonicNow < $0 } == true
        if !settling { applicationListSettleDeadline = nil }

        // 已有行保持相对顺序，新播放的应用追加；切换窗口内的短暂停流不触发行的移除动画。
        var next = playingApplications.compactMap { previous -> ApplicationAudioRow? in
            // 切换时只保留短暂停流，已确认的错误应立即移到可操作分区。
            guard mixStates[previous.id]?.failure == nil, cleanupErrors[previous.id] == nil,
                  settling || activeIDs.contains(previous.id) else { return nil }
            if let observed = current[previous.id] { return observed }
            // 只保留图标与名称，明确撤销已消失的流，不用旧 group 冒充当前进程。
            return ApplicationAudioRow(id: previous.id, bundleID: previous.bundleID,
                                       name: previous.name, applicationURL: previous.applicationURL,
                                       group: nil, isRunningOutput: false)
        }
        let retainedIDs = Set(next.map(\.id))
        next.append(contentsOf: active.filter { !retainedIDs.contains($0.id) })
        if playingApplications != next { playingApplications = next }
    }

    /// 播放列表只展示有活动证据的流。保留故障、用户静音和路由等待的操作入口，避免无法恢复。
    var inactiveControlledApplications: [ApplicationAudioRow] {
        let playingIDs = Set(playingApplications.map(\.id))
        return applications.filter { app in
            guard !playingIDs.contains(app.id), let state = mixStates[app.id] else { return false }
            if state.failure != nil || cleanupErrors[app.id] != nil { return true }
            guard app.isRunningOutput else { return false }
            return (state.managed && (state.muted || state.gain == 0))
                || globalSafetyMuteEnabled || effectiveApplicationAudioRoute(for: app.id).isWaitingForDevices
        }
    }

    private func isVisibleApplication(_ app: ApplicationAudioRow, at time: TimeInterval) -> Bool {
        guard app.isRunningOutput else { return false }
        guard mixStates[app.id]?.failure == nil, cleanupErrors[app.id] == nil else { return false }
        // 首轮宽限期只稳定列表，不能被统计或诊断误当成真实声音。
        return applicationActivityStates[app.id]?.isAudible(at: time) == true
    }

    /// 统计与诊断只接受真实峰值；首轮宽限期不累计聆听时长。
    func isConfirmedAudibleApplication(_ app: ApplicationAudioRow, at time: TimeInterval) -> Bool {
        guard app.isRunningOutput, mixStates[app.id]?.failure == nil,
              cleanupErrors[app.id] == nil else { return false }
        return applicationActivityStates[app.id]?.hasRecentSignal(at: time) == true
    }

    func isConfirmedAudibleApplication(_ app: ApplicationAudioRow) -> Bool {
        isConfirmedAudibleApplication(app, at: routingMonotonicNow)
    }

    /// 读取当前会话累计峰值并推进应用活动状态；没有会话的应用仍会建立首个输出流基线。
    private func consumeApplicationActivityPeaks() {
        var peaks: [String: Float] = [:]
        if let activityMonitor {
            peaks.merge(activityMonitor.consumePeaks(), uniquingKeysWith: max)
        }
        for (id, session) in sessions {
            if let peak = session.consumePeak() { peaks[id] = peak }
        }
        updateApplicationActivityStates(rows: applications, peaks: peaks)
    }

    private func updateApplicationActivityStates(rows: [ApplicationAudioRow], peaks: [String: Float]) {
        let now = routingMonotonicNow
        let currentIDs = Set(rows.map(\.id))
        var next = applicationActivityStates.filter { currentIDs.contains($0.key) }
        for row in rows {
            var state = next[row.id] ?? ApplicationAudioActivityState()
            state.observe(isRunningOutput: row.isRunningOutput, peak: peaks[row.id], at: now)
            if state.runningSince == nil {
                next.removeValue(forKey: row.id)
            } else {
                next[row.id] = state
            }
        }
        applicationActivityStates = next
    }

    /// 面板可见时由 30Hz 电平刷新提交峰值；状态从不活动切换为活动时立即补回应用行。
    private func observeApplicationAudioActivity(id: String, peak: Float) {
        guard let row = applications.first(where: { $0.id == id }) else { return }
        let now = routingMonotonicNow
        let wasVisible = isVisibleApplication(row, at: now)
        var state = applicationActivityStates[id] ?? ApplicationAudioActivityState()
        state.observe(isRunningOutput: row.isRunningOutput, peak: peak, at: now)
        if state.runningSince == nil {
            applicationActivityStates.removeValue(forKey: id)
        } else {
            applicationActivityStates[id] = state
        }
        if !wasVisible, isVisibleApplication(row, at: now) {
            updateApplicationList(from: applications)
        }
    }

    /// 协调器即将接管的 ID 必须先释放后台探针，避免同一进程出现两个 Process Tap。
    private func prepareActivityMonitorForCoordinator(in world: AudioEngineWorld) {
        guard let activityMonitor else { return }
        activityMonitor.retire(coordinatorOwnedApplicationIDs(in: world))
    }

    /// 协调器完成释放后，只为面板隐藏且仍未接管的真实输出流建立后台探针。
    private func synchronizeActivityMonitor(in world: AudioEngineWorld) {
        guard let activityMonitor else { return }
        guard world.captureAccess.allowsApplicationAudio,
              world.audioSnapshot != nil,
              !world.routingBusy,
              !world.routingFailed,
              world.processReadError == nil,
              world.confirmedRoute != nil,
              let output = world.confirmedRoute?.output,
              let route = activityProbeRoute() else {
            activityMonitor.retire(activityMonitor.sessionIDs)
            return
        }
        let ownedIDs = coordinatorOwnedApplicationIDs(in: world)
        var candidates: Set<String> = []
        for app in world.applications {
            guard app.isRunningOutput,
                  let group = app.group,
                  !group.objectIDs.isEmpty,
                  !ownedIDs.contains(app.id),
                  !world.metersVisible,
                  !world.globalSafetyMute else { continue }
            candidates.insert(app.id)
        }
        activityMonitor.synchronize(rows: world.applications,
                                    candidateIDs: candidates,
                                    output: output,
                                    route: route,
                                    at: routingMonotonicNow)
    }

    private func coordinatorOwnedApplicationIDs(in world: AudioEngineWorld) -> Set<String> {
        var owned = Set(sessionCoordinator.sessions.keys)
        for app in world.applications {
            let state = world.mixStates[app.id] ?? ApplicationMixState()
            let requiresRouting = effectiveApplicationAudioRoute(for: app.id).isCustom
            let requiresEffects = effectiveApplicationAudioEffect(for: app.id) != nil
            let mode = ApplicationAudioIntent.mode(
                state: state,
                isPlaying: app.isRunningOutput,
                meterVisible: world.metersVisible,
                requiresRouting: requiresRouting,
                requiresEffects: requiresEffects,
                requiresSafetyMute: world.globalSafetyMute && app.isRunningOutput
            )
            if mode != nil || state.managed {
                owned.insert(app.id)
            }
        }
        return owned
    }

    /// 后台探针只读取真实输出上的进程混音；第三方聚合没有可验证的捕获源，因此不创建探针。
    private func activityProbeRoute() -> ApplicationPlaybackRoute? {
        guard let confirmed = outputRouting.confirmed else { return nil }
        do {
            if confirmed.output.isAuxmoMultiOutput, let multi = confirmed.aggregate {
                return try ApplicationPlaybackRoute(
                    output: confirmed.output,
                    playbackOutputs: multi.outputs,
                    groupOutputs: multi.outputs,
                    mainOutputUID: multi.mainOutputUID
                )
            }
            guard !confirmed.output.isAggregate else { return nil }
            return .single(confirmed.output)
        } catch {
            diagnosticEventLog.record(category: "applicationActivity",
                                      message: "probe route unavailable: \(error.localizedDescription)")
            return nil
        }
    }

    func levelSource(for applicationID: String) -> ApplicationLevelSource { metering.source(for: applicationID) }

    var unmanagedMultiOutputs: [AudioOutput] {
        guard let audio else { return [] }
        return routing.unmanagedOutputs(in: audio)
    }

    var applicationAudioUnavailableReason: String? {
        // 正在离开或重建 Auxmo 组合时，不能用中间默认设备把整个 APP 区替换成限制文案。
        if outputRouting.phase.isBusy, !playingApplications.isEmpty { return nil }
        guard let output = selectedOutput, output.isAggregate else { return nil }
        if output.isAuxmoMultiOutput, output.uid != multiOutputRoute?.uid {
            return "选择上面的扬声器后，可调节 APP 音量与电平"
        }
        if output.uid == multiOutputRoute?.uid {
            // 当前 Auxmo 聚合有完整成员信息，APP 捕获与重放会走多设备镜像路由。
            return nil
        }
        // 外部聚合输出也不能送入只支持单设备的处理链；只说明限制，不再要求用户先选扬声器。
        return "当前系统输出不支持 APP 独立音量与电平"
    }

    var applicationAudioUnavailable: Bool { applicationAudioUnavailableReason != nil }

    func reloadApplicationAudioEffects() {
        sessionCoordinator.discardProcessRecovery()
        sessionCoordinator.discardReapply()
        effects.reload()
        refresh()
    }

    private func pauseForProcessReadFailure(_ error: Error) {
        sessionCoordinator.discardReapply()
        let status = (error as? AudioFailure)?.status
        let recoverable = status == kAudioHardwareUnknownPropertyError || status == HAL.badObjectStatus
        let message = "音频进程读取失败：\(error.localizedDescription)"
        for key in Array(mixStates.keys) where mixStates[key]?.managed == true {
            guard let state = mixStates[key] else { continue }
            if state.failure == nil {
                if recoverable, let storedRoute = applicationAudioRoute(for: key),
                   sessionCoordinator.rememberProcessRecovery(for: key, storedRoute: storedRoute) {
                    mixStates[key]?.markProcessReadFailure(message)
                    diagnosticEventLog.record(category: "applicationFailure", message: "\(key): \(message)")
                } else { latchApplicationFailure(message, for: key) }
            } else if case .processRead = state.failureReason {
                if !recoverable { latchApplicationFailure(message, for: key) }
                // 同一次观察故障持续多久都不替换原凭据，也不覆盖后来出现的其他失败。
            }
        }
        sessionCoordinator.preserveSessionsDuringRoutingObservation(isBusy: false)
        activityMonitor?.retire(activityMonitor?.sessionIDs ?? [])
    }

    /// 必须同时读回进程与确认路由；只清掉当前会话自己的只读故障，不重建 tap。
    private func recoverProcessReadFailures() {
        guard sessionCoordinator.hasProcessRecovery else { return }
        for id in sessionCoordinator.takeVerifiedProcessRecoveries(in: audioEngineWorld()) {
            mixStates[id]?.recoverProcessReadFailure()
            diagnosticEventLog.record(category: "applicationRecovery", message: "\(id): process observation recovered")
        }
    }

    private func pauseManagedApplications(_ reason: String) {
        sessionCoordinator.discardProcessRecovery()
        // 进程读取失败撤销旧的重试授权，不能在确认后把后来发生的真实错误清掉。
        sessionCoordinator.discardReapply()
        for key in Array(mixStates.keys) where mixStates[key]?.managed == true {
            // 休眠标记保留可恢复语义，不能被休眠/唤醒瞬态快照故障覆盖为永久失败。
            if mixStates[key]?.failureReason == .systemSleep { continue }
            latchApplicationFailure(reason, for: key)
        }
        // 暂停不等于释放：mixing tap 必须保留，等待明确的错误恢复路径处理。
        sessionCoordinator.preserveSessionsDuringRoutingObservation(isBusy: false)
        activityMonitor?.retire(activityMonitor?.sessionIDs ?? [])
    }

    /// 睡眠是系统生命周期事件，不是应用处理失败；保留静音 tap 并单独记录可恢复状态。
    private func pauseManagedApplicationsForSleep() {
        sessionCoordinator.discardProcessRecovery()
        sessionCoordinator.discardReapply()
        for key in Array(mixStates.keys) where mixStates[key]?.managed == true {
            mixStates[key]?.markSystemSleepPaused()
        }
    }

    /// 唤醒后只恢复由本次睡眠标记的应用，不清除权限、路由或会话健康检查产生的真实错误。
    /// 仅在快照可信且已确认输出稳定时恢复，避免唤醒初期 `AudioSnapshotPending` 期间把应用过早放回不确定输出。
    private func recoverApplicationsPausedForSleep() {
        guard !isSystemSleeping, audio != nil,
              !outputRouting.phase.isBusy, outputRouting.phase != .failed,
              let outputUID = outputRouting.confirmed?.output.uid else { return }
        for key in Array(mixStates.keys) {
            guard mixStates[key]?.failureReason == .systemSleep else { continue }
            mixStates[key]?.recoverSystemSleep(outputUID: outputUID)
            sessionCoordinator.resetRouteWait(for: key)
        }
    }

    private func reconcileSessions() {
        guard !isSystemSleeping else { return }
        let visible = Set(applications.map(\.id))
        for key in Array(mixStates.keys) where !visible.contains(key) && (key.hasPrefix("pid:") || key.hasPrefix("unassigned:pid:")) {
            latchApplicationFailure("匿名音频进程已退出，请确认来源后重新应用。", for: key)
        }
        reconcileAudio()
    }

    /// 区分“用户要求全局静音”与“全部正在播放的应用已建立静音链路”；若有应用因既有故障无静音 Tap，明确暴露未覆盖名单。
    private func refreshGlobalSafetyMuteCoverage() {
        guard globalSafetyMuteEnabled else {
            if !globalSafetyMuteUncoveredApplicationIDs.isEmpty {
                globalSafetyMuteUncoveredApplicationIDs = []
            }
            return
        }
        let uncoveredRows = applications.filter { app in
            guard app.isRunningOutput else { return false }
            guard let session = sessions[app.id] else { return true }
            if session.mode == .mixing {
                return !(session.isActive || session.isSuspendedForOutputChange)
            }
            return true
        }
        let uncoveredIDs = uncoveredRows.map(\.id).sorted()
        if globalSafetyMuteUncoveredApplicationIDs != uncoveredIDs {
            globalSafetyMuteUncoveredApplicationIDs = uncoveredIDs
            if !uncoveredRows.isEmpty {
                let labels = uncoveredRows.map(\.label).joined(separator: "、")
                let message = "全局安全静音未覆盖因故障未接管的应用：\(labels)"
                operationError = message
                diagnosticEventLog.record(category: "applicationSafetyMute",
                                          message: "uncovered: \(uncoveredIDs.joined(separator: ", "))")
            }
        }
    }

    private func audioEngineWorld() -> AudioEngineWorld {
        var effectiveEffectsMap: [String: AppAudioEffectSettings] = [:]
        for app in applications where !app.bundleID.isEmpty {
            let storageKey = "bundle:\(app.bundleID)"
            if let effect = effects.effective(for: storageKey) {
                effectiveEffectsMap[storageKey] = effect
            }
        }
        let configured = outputRouting.configured?.memberUIDs
            ?? outputRouting.confirmed?.intent.memberUIDs
            ?? []
        // 产品入口只授权多设备组内路由，不因普通模式下连接了多台设备而扩大范围。
        let routingPolicy: AudioRouteRoutingPolicy = .authorizedGroupOnly
        let aliveUIDs = Set(alivePhysicalOutputs.map(\.uid))
        let offlinePhysicalUIDs = Set((audio?.outputs ?? [])
            .filter { !$0.isAggregate && !aliveUIDs.contains($0.uid) }
            .map(\.uid))
        let unavailableUIDs = Set(outputRouting.unavailableMemberUIDs).union(offlinePhysicalUIDs)
        return AudioEngineWorld(
            excludedPID: sessionCoordinator.excludedPID,
            captureAccess: audioCaptureAccess,
            routeConfigurationAvailable: applicationRouteConfigurationAvailable,
            effectConfigurationAvailable: applicationEffectConfigurationAvailable,
            effectsEnabled: applicationEffectsEnabled,
            hasMixerConflict: isFineTuneRunning,
            globalSafetyMute: globalSafetyMuteEnabled,
            metersVisible: metersVisible,
            routingPolicy: routingPolicy,
            audioSnapshot: audio,
            confirmedRoute: outputRouting.confirmed,
            multiOutputRoute: multiOutputRoute,
            preserveContinuousSessionsDuringSwitch: sessionCoordinator.allowsKeepPreviousDuringSystemSwitch,
            routingBusy: outputRouting.phase.isBusy,
            routingFailed: outputRouting.phase == .failed,
            configuredMemberUIDs: configured,
            unavailableMemberUIDs: unavailableUIDs,
            processReadError: processError,
            applications: applications,
            mixStates: mixStates,
            storedRoutes: appAudioRoutes,
            effectiveEffects: effectiveEffectsMap,
            existingSessionModes: sessions.mapValues(\.mode),
            cleanupErrorIDs: Set(cleanupErrors.keys),
            continuousSessionIDs: Set(sessions.filter { $0.value.supportsContinuousOutputSwitch }.keys)
        )
    }

    func refreshAudioGraphPlan() {
        sessionCoordinator.publishPlan(audioEngineWorld())
        publishAudioGraphPlan()
    }

    private func publishAudioGraphPlan() {
        let next = sessionCoordinator.plan
        if audioGraphPlan != next { audioGraphPlan = next }
    }

    func reconcile(_ app: ApplicationAudioRow) { reconcileAudio(only: app.id) }

    private func reconcileAudio(only id: String? = nil) {
        guard !isShutdown, !isShuttingDown, !isSystemSleeping, applicationEnvironment != nil else { return }
        let world = audioEngineWorld()
        // 先吸收探针最后一次峰值；即使马上切换到前台会话，也不能丢掉刚才已经确认的声音。
        consumeApplicationActivityPeaks()
        prepareActivityMonitorForCoordinator(in: world)
        sessionCoordinator.reconcile(world, only: id)
        refreshGlobalSafetyMuteCoverage()
        // 执行产生的错误或模式变化作为新事实；不从诊断解释倒推要执行的动作。
        if world.mixStates != mixStates || world.cleanupErrorIDs != Set(cleanupErrors.keys)
            || world.existingSessionModes != sessions.mapValues(\.mode) {
            sessionCoordinator.publishPlan(audioEngineWorld())
        }
        publishAudioGraphPlan()
        synchronizeActivityMonitor(in: world)
        updateRouteConfirmationActivity()
    }

    private func handleSessionEvent(_ event: AudioSessionCoordinator.Event) {
        switch event {
        case .released(let id):
            metering.clear(id, ended: true)
        case .waitingForDevices(let id): metering.clear(id)
        case .outputChanged(let id): markApplicationOutputChanged(for: id)
        case .mixerConflict(let id): mixStates[id]?.blockForFineTune()
        case .failure(let id, let message): latchApplicationFailure(message, for: id)
        case .sinkFailure(let uid, let message):
            diagnosticEventLog.record(category: "audioSink", message: "\(uid): \(message)")
        case .outputSwitch(let switchEvent):
            var parts = [
                "gen=\(switchEvent.generation)",
                "policy=\(switchEvent.policy.rawValue)",
                "stage=\(switchEvent.stage.rawValue)",
                "elapsedMs=\(String(format: "%.2f", switchEvent.elapsedMilliseconds))",
                "targets=\(switchEvent.targets.joined(separator: ","))"
            ]
            if let reason = switchEvent.reason { parts.append("reason=\(reason)") }
            diagnosticEventLog.record(category: "outputSwitch", message: parts.joined(separator: " | "))
        }
    }

    func setMeteringVisible(_ visible: Bool, for surface: MeterSurface) {
        let inputsWereNeeded = shouldRefreshInputs
        metering.setVisible(visible, surface: surface)
        if shouldRefreshInputs, !inputsWereNeeded { refreshInputs() }
        updateMeteringActivity()
    }

    /// 页面出现或切到麦克风页时显式读取一次；后台轮询仍同时受面板可见性约束。
    func setInputControlsVisible(_ visible: Bool, for surface: MeterSurface) {
        let wasNeeded = shouldRefreshInputs
        if visible {
            inputControlsVisibleSurfaces.insert(surface)
        } else {
            inputControlsVisibleSurfaces.remove(surface)
        }
        // 只在刚进入可见麦克风状态时读取一次，关闭页面或重复上报不额外扫描。
        if shouldRefreshInputs, !wasNeeded { refreshInputs() }
    }

    func setApplicationMetersSelected(_ selected: Bool, for surface: MeterSurface) {
        metering.setSelected(selected, surface: surface)
        updateMeteringActivity()
    }

    private func updateMeteringActivity() {
        guard !isShutdown, !isShuttingDown, !isSystemSleeping else { return }
        refreshAudioCaptureAccess()
        metering.updateActivity(sessions: sessions) { [weak self] in
            guard let self, !self.isShutdown, !self.isShuttingDown, !self.isSystemSleeping else { return }
            self.metering.refresh(rows: self.applications, sessions: self.sessions) { id, peak in
                self.observeApplicationAudioActivity(id: id, peak: peak)
            }
        }
        let awaitingPendingSnapshot = pendingAudioSnapshotDeadline.map { routingMonotonicNow < $0 } == true
        guard !awaitingPendingSnapshot, !routing.hasPendingObservation else { return }
        reconcileSessions()
    }

    func requestOutput(_ intent: OutputRoutingIntent) {
        guard !isShutdown, !isShuttingDown else { return }
        // 新的设备选择取代先前尚未完成的 APP 恢复操作，不能在另一路由上偷偷清除权限错误。
        sessionCoordinator.discardReapply()
        sessionCoordinator.authorizeUserOutputSwitch(intent, globalSafetyMute: globalSafetyMuteEnabled)
        diagnosticEventLog.record(category: "routingRequest",
                                  message: intent.memberUIDs.joined(separator: ", "))
        routing.request(intent, at: routingNow)
        refresh()
    }

    private func rebindManagedApplications(to outputUID: String?) {
        guard let outputUID else { return }
        var nextMixStates = mixStates
        var changed = false
        for key in Array(nextMixStates.keys) {
            guard var state = nextMixStates[key], state.managed else { continue }
            let previous = state
            state.rebind(outputUID: outputUID)
            if state != previous {
                nextMixStates[key] = state
                changed = true
            }
        }
        if changed { mixStates = nextMixStates }
    }

    /// 写入前确认用户看到的麦克风仍是同一个 UID 和句柄；不改用重连后出现的另一设备。
    private func validateInputControlIdentity(_ expected: AudioInput) throws {
        let current = try SystemInput.snapshot()
        guard current.inputs.contains(where: { $0.id == expected.id && $0.uid == expected.uid }) else {
            throw AudioFailure("麦克风身份已变化或已断开，请刷新后重新操作")
        }
        try SystemInput.validateIdentity(expected)
    }

    func selectInput(_ input: AudioInput) {
        let id = input.id
        guard inputAudio?.inputs.contains(where: { $0.id == id && $0.uid == input.uid }) == true else {
            inputOperationError = "所选麦克风已断开，请刷新。"; return
        }
        guard inputAudio?.selectedID != id else { return }
        do { try validateInputControlIdentity(input); try SystemInput.select(input); inputOperationError = nil }
        catch { inputOperationError = error.localizedDescription }
        // 输入选择不调用 stopAll，不主动改变应用输出增益或默认输出。
        refresh()
    }

    func setInputVolume(_ value: Float, on input: AudioInput) {
        let id = input.id
        guard inputAudio?.inputs.contains(where: { $0.id == id && $0.uid == input.uid }) == true else {
            inputOperationError = "所选麦克风已断开，请刷新。"; return
        }
        do { try validateInputControlIdentity(input); try SystemInput.setVolume(value, on: id); inputOperationError = nil }
        catch { inputOperationError = error.localizedDescription }
        refreshInputs()
    }

    func setInputMuted(_ muted: Bool, on input: AudioInput) {
        let id = input.id
        guard inputAudio?.inputs.contains(where: { $0.id == id && $0.uid == input.uid }) == true else {
            inputOperationError = "所选麦克风已断开，请刷新。"; return
        }
        let key = DeviceMuteConfirmationController.Key(direction: .input, uid: input.uid)
        deviceMuteConfirmations.cancel(key)
        do {
            try validateInputControlIdentity(input)
            try SystemInput.setMute(muted, on: id)
            inputOperationError = nil
        } catch let pending as AudioDeviceMutePending where pending.deviceID == id && pending.muted == muted {
            inputOperationError = nil
            deviceMuteConfirmations.start(key: key, observe: {
                let snapshot = try SystemInput.snapshot()
                guard snapshot.inputs.contains(where: { $0.id == id && $0.uid == input.uid }) else {
                    throw AudioFailure("麦克风身份已变化或已断开，请刷新后重新操作")
                }
                try SystemInput.validateIdentity(input)
                guard case .available(_, let actual)? = snapshot.controls[id] else {
                    throw AudioFailure("无法读取麦克风静音状态")
                }
                if let error = actual.error { throw AudioFailure(error) }
                return actual.muted == muted
            }, finish: { [weak self] error in
                guard let self, !self.isShutdown, !self.isShuttingDown else { return }
                if let error { self.inputOperationError = error }
                self.refreshInputs()
            })
        } catch { inputOperationError = error.localizedDescription }
        refreshInputs()
    }

    func setApplicationGain(_ value: Float, for id: String) {
        guard applicationRouteConfigurationAvailable else { return }
        guard refreshAudioCaptureAccess() else { return }
        guard var state = mixStates[id] else { return }
        do {
            try state.setGain(value)
            enableIfNeeded(&state)
            mixStates[id] = state
            if let app = applications.first(where: { $0.id == id }) { reconcile(app) }
        } catch { operationError = error.localizedDescription }
    }

    func toggleApplicationMute(_ id: String) {
        guard applicationRouteConfigurationAvailable else { return }
        guard refreshAudioCaptureAccess() else { return }
        guard var state = mixStates[id] else { return }
        state.toggleMute(); enableIfNeeded(&state); mixStates[id] = state
        if let app = applications.first(where: { $0.id == id }) { reconcile(app) }
    }

    /// 全局静音只有明确的开关入口；开启后所有正在处理的 App 都先立即静音，再补齐新会话。
    func setGlobalSafetyMute(_ enabled: Bool) {
        guard enabled != globalSafetyMuteEnabled else { return }
        if enabled {
            guard applicationRouteConfigurationAvailable,
                  audioCaptureAccess.allowsApplicationAudio,
                  !applicationAudioUnavailable else { return }
        }
        globalSafetyMuteEnabled = enabled
        diagnosticEventLog.record(category: "applicationSafetyMute",
                                  message: enabled ? "enabled" : "disabled")
        if !enabled {
            globalSafetyMuteUncoveredApplicationIDs = []
            // 关闭全局静音时，若未受用户管理的临时静音会话曾在全局静音期间锁存瞬态失败，先清除并释放，避免解除静音后永久无声。
            for (key, session) in Array(sessions) where session.mode == .mixing && cleanupErrors[key] == nil {
                guard let state = mixStates[key],
                      !state.managed,
                      effectiveApplicationAudioEffect(for: key) == nil,
                      !effectiveApplicationAudioRoute(for: key).isCustom else { continue }
                if state.failure != nil {
                    mixStates[key]?.disable()
                    _ = stop(key)
                }
            }
        }
        applyGlobalSafetyMuteToSessions()
        // 开启时让所有当前播放项进入 mixing；关闭时回到各自原有的管理或只读计量状态。
        reconcileSessions()
        updateSafetyMuteRefreshTimer()
    }

    private func applyGlobalSafetyMuteToSessions() {
        let keepingMixing = Set(mixStates.compactMap { key, state in
            state.managed || effectiveApplicationAudioEffect(for: key) != nil
                || effectiveApplicationAudioRoute(for: key).isCustom ? key : nil
        })
        sessionCoordinator.applySafetyMute(globalSafetyMuteEnabled, states: mixStates, keepingMixing: keepingMixing)
    }

    /// 系统没有同步的新播放通知；短周期只读观察仍受模型生命周期与开关约束。
    private func updateSafetyMuteRefreshTimer() {
        safetyMute.setRefreshActive(monitorsSystem && globalSafetyMuteEnabled && !isShuttingDown && !isShutdown && !isSystemSleeping) { [weak self] in
            guard let self, !self.isShutdown, !self.isShuttingDown, !self.isSystemSleeping,
                  self.globalSafetyMuteEnabled else { return }
            let awaitingPendingSnapshot = self.pendingAudioSnapshotDeadline.map { self.routingMonotonicNow < $0 } == true
            guard !awaitingPendingSnapshot, !self.routing.hasPendingObservation else { return }
            self.refreshApplicationState()
        }
    }

    private func enableIfNeeded(_ state: inout ApplicationMixState) {
        // 调整滑杆是明确的管理意图；已锁存的失败不会因为拖动而被偷偷重试。
        guard !state.managed, state.failure == nil else { return }
        guard let output = selectedOutput else { state.fail("当前没有可用系统输出，请恢复后点重新应用。"); return }
        state.enable(outputUID: output.uid)
    }

    func applyApplication(_ id: String) {
        guard applicationRouteConfigurationAvailable else { return }
        guard refreshAudioCaptureAccess() else { return }
        guard !outputRouting.phase.isBusy else {
            if let desired = outputRouting.desired { sessionCoordinator.queueReapply(id, on: desired) }
            return
        }
        // “重新应用”是明确的恢复意图：外部已切到真实设备时先确认该设备并清理旧组合，
        // 不把 APP 错误清掉后又被失败路由 guard 静默拦住。
        if outputRouting.phase == .failed || outputRouting.confirmed == nil {
            guard let actual = outputRouting.actualOutput, !actual.isAggregate else {
                operationError = "请先选择一台真实输出设备，再重新应用"; return
            }
            let intent = OutputRoutingIntent.single(actual.uid)
            sessionCoordinator.queueReapply(id, on: intent)
            routing.request(intent, at: routingNow)
            refreshAudio()
        }
        guard let confirmed = outputRouting.confirmed, !outputRouting.phase.isBusy,
              var state = mixStates[id] else { return }
        sessionCoordinator.resetRouteWait(for: id)
        if let session = sessions[id], session.mode == .mixing,
           session.isSuspendedForOutputChange {
            // 失败期间保留的 tap 仍在静音来源；重新应用只恢复重放端，不能先 stop 再新建。
            state.enable(outputUID: confirmed.output.uid)
            mixStates[id] = state
            operationError = nil
            if let app = applications.first(where: { $0.id == id }) { reconcile(app) }
            return
        }
        guard stop(id) else { return }
        state.enable(outputUID: confirmed.output.uid)
        mixStates[id] = state
        operationError = nil
        if let app = applications.first(where: { $0.id == id }) { reconcile(app) }
    }

    /// 路由确认后继续完成同一次显式 APP 重试，用户不需要第二次点击。
    private func completePendingApplicationReapplies(on confirmed: ConfirmedOutputRoute) {
        for id in sessionCoordinator.takeReapplies(on: confirmed.intent) {
            mixStates[id]?.enable(outputUID: confirmed.output.uid)
        }
    }

    func retryMeter(_ id: String) {
        guard refreshAudioCaptureAccess() else { return }
        sessionCoordinator.discardReapply(for: id)
        guard mixStates[id]?.managed == false, stop(id) else { return }
        sessionCoordinator.resetRouteWait(for: id)
        mixStates[id]?.disable()
        if let app = applications.first(where: { $0.id == id }) { reconcile(app) }
    }

    func stopManaging(_ id: String) {
        sessionCoordinator.discardReapply(for: id)
        sessionCoordinator.resetRouteWait(for: id)
        guard clearApplicationAudioRoute(for: id) else { return }
        mixStates[id]?.disable()
        guard stop(id) else { return }
        if let app = applications.first(where: { $0.id == id }) { reconcile(app) }
    }

    private func latchApplicationFailure(_ message: String, for key: String) {
        sessionCoordinator.discardProcessRecovery(for: key)
        sessionCoordinator.discardReapply(for: key)
        guard mixStates[key]?.failure != message else { return }
        // 只记录本机错误元数据，不记录音频。下次可直接读取确切失败，不再只靠截图中的红点猜测。
        Self.audioLog.error("Application \(key, privacy: .public) processing failed: \(message, privacy: .public)")
        diagnosticEventLog.record(category: "applicationFailure", message: "\(key): \(message)")
        mixStates[key]?.fail(message)
    }

    private func markApplicationOutputChanged(for key: String) {
        guard mixStates[key]?.failureReason != .outputChanged else { return }
        diagnosticEventLog.record(category: "applicationFailure",
                                  message: "\(key): \(ApplicationMixFailure.outputChanged.message)")
        mixStates[key]?.markOutputChanged()
    }

    private func clearApplicationAudioRoute(for applicationID: String) -> Bool {
        guard applicationRouteConfigurationAvailable else { return false }
        guard let key = applicationRouteStorageKey(for: applicationID),
              appAudioRoutes[key] != nil else { return true }
        var nextRoutes = appAudioRoutes
        nextRoutes.removeValue(forKey: key)
        guard routes.save(nextRoutes) else { return false }
        return true
    }

    /// 只重新读取同一份配置；不删除坏记录、不写入默认值，也不清除其他音频处理错误。
    func reloadApplicationAudioRoutes() {
        sessionCoordinator.discardProcessRecovery()
        sessionCoordinator.discardReapply()
        if !routes.reload() {
            sessionCoordinator.preserveSessionsDuringRoutingObservation(isBusy: false)
        }
        refresh()
    }

    @discardableResult
    func stop(_ key: String) -> Bool { sessionCoordinator.stop(key) }

    @discardableResult
    func stopAll() -> Bool {
        for key in Array(sessions.keys) { stop(key) }
        return sessions.isEmpty
    }

    func shutdown() -> Bool {
        shutdownStep() == .complete
    }

    func cancelShutdown() {
        guard !isShutdown else { return }
        lifecycle = .running
        shutdownRouteRequested = false
        shutdownSweepCompleted = false
        diagnosticEventLog.record(category: "lifecycle", message: "shutdown cancelled")
        // 保留未释放的会话和真实错误，恢复只读观察，不自动清错或重建失败的处理链。
        refresh()
    }

    /// 退出期间只推进释放，不走 refreshAudio 的重绑定和会话恢复路径。
    func shutdownStep() -> ApplicationShutdownResult {
        if isShutdown { return .complete }
        lifecycle = .stopping
        routing.discardQueuedRequestForShutdown()
        sessionCoordinator.discardReapply()
        sessionCoordinator.discardProcessRecovery()
        listeningStatistics.persist()
        var engineFailure: String?
        do {
            try sessionCoordinator.shutdown()
        } catch {
            engineFailure = error.localizedDescription
        }
        guard sessions.isEmpty else {
            return .failed(cleanupErrors.keys.sorted().compactMap { cleanupErrors[$0] }.joined(separator: "；"))
        }
        if let engineFailure {
            return .failed(engineFailure)
        }
        if !shutdownSweepCompleted {
            do {
                // 退出前重新枚举一次，清理尚未进入 pendingCleanup 的孤儿聚合；瞬态未收敛保持等待而非立即失败。
                routing.observe(try outputHardware.snapshot(), at: routingNow)
                shutdownSweepCompleted = true
            } catch is AudioSnapshotPending {
                return .waiting
            } catch {
                return .failed(error.localizedDescription)
            }
        }
        if routing.retainedRoute != nil || !outputRouting.pendingCleanup.isEmpty || outputRouting.phase.isBusy {
            if !outputRouting.phase.isBusy && (!shutdownRouteRequested || !outputRouting.pendingCleanup.isEmpty) {
                shutdownRouteRequested = true
                routing.stop(at: routingNow)
            }
            do { routing.observe(try outputHardware.snapshot(), at: routingNow) }
            catch is AudioSnapshotPending { return .waiting }
            catch { return .failed(error.localizedDescription) }
            if outputRouting.phase == .failed {
                return .failed(outputRouting.error ?? "音频组合未能释放。")
            }
            if outputRouting.phase.isBusy { return .waiting }
            // 退出开始前已有切换在进行，必须等它结束后再发出唯一一次退出释放请求。
            if routing.retainedRoute != nil || !outputRouting.pendingCleanup.isEmpty { return .waiting }
        }
        routeConfirmationTimer?.invalidate(); routeConfirmationTimer = nil
        listeningStatistics.persist()
        lifecycle = .stopped; headphones.shutdown()
        timer?.invalidate(); timer = nil
        safetyMute.stopRefresh()
        deviceMuteConfirmations.cancelAll()
        metering.shutdown()
        activityMonitor?.shutdown()
        removeOutputRouteListener()
        if let sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver) }
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        if let screenSleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(screenSleepObserver) }
        if let screenWakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(screenWakeObserver) }
        if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
        diagnosticEventLog.record(category: "lifecycle", message: "shutdown completed")
        return .complete
    }
}
