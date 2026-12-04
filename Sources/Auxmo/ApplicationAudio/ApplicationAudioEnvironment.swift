import Foundation
import AuxmoCore
import AppKit

/// 把进程观察、时钟和引擎会话工厂显式注入，完整链路测试不依赖用户正在播放的应用。
@MainActor
struct ApplicationAudioEnvironment {
    var readApplications: (Set<String>) throws -> (rows: [ApplicationAudioRow], processCount: Int)
    var hasMixerConflict: () -> Bool
    var makeSession: (AudioProcessGroup, AudioOutput, ApplicationPlaybackRoute?, ApplicationAudioMode) -> any ApplicationAudioSession
    /// 面板隐藏时用于确认真实声音的独立只读探针；生产环境与前台会话共用引擎注册表。
    var makeActivitySession: ((AudioProcessGroup, AudioOutput, ApplicationPlaybackRoute) -> any ApplicationAudioSession)? = nil
    var now: () -> Date
    /// 生产环境注入 `ProcessInfo.processInfo.systemUptime` 单调时钟，避免系统时间回拨拖延或跳过切换超时。
    var monotonicNow: (() -> TimeInterval)? = nil
    /// 测试夹具不读取宿主权限；真实环境明确注入系统只读检查。
    var captureAccess: () -> SystemAudioCaptureAccess

    static func live(engine: AuxmoAudioEngine) -> Self {
        Self(readApplications: { retained in
            let records = try AudioProcesses.records()
            return (RunningApplications.rows(records: records, retainedIDs: retained), records.count)
        }, hasMixerConflict: {
            AudioMixerConflict.fineTuneIsRunning(bundleIDs: NSWorkspace.shared.runningApplications
                .filter { !$0.isTerminated }.compactMap(\.bundleIdentifier))
        }, makeSession: { group, output, route, mode in
            engine.makeSession(group: group, output: output, playbackRoute: route, mode: mode)
        }, makeActivitySession: { group, output, route in
            engine.makeSession(group: group, output: output, playbackRoute: route, mode: .metering)
        }, now: Date.init, monotonicNow: { ProcessInfo.processInfo.systemUptime },
           captureAccess: SystemAudioCaptureAccess.current)
    }

    static var live: Self {
        live(engine: AuxmoAudioEngine())
    }
}
