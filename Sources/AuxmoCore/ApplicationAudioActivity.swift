import Foundation

/// 应用音频活动状态只描述已观察到的真实峰值。
/// Core Audio 的 IsRunningOutput 只代表存在活跃输出流，不能据此认定用户正在听到声音。
public struct ApplicationAudioActivityState: Equatable, Sendable {
    /// -60 dBFS；低于该值按静音处理，避免常驻空流和数字抖动被算作播放。
    public static let signalThreshold: Float = 0.001
    /// 新应用先短暂等待首个音频回调，避免启动初期因峰值尚未到达而闪退。
    public static let startupGrace: TimeInterval = 5
    /// 真实声音中断后保留一段活动窗口，跨过歌曲间隙和短暂静音段。
    public static let signalHold: TimeInterval = 30

    public private(set) var runningSince: TimeInterval?
    public private(set) var lastSignalAt: TimeInterval?

    public init() {}

    /// 每次轮询都同时提交输出流事实和本次观察到的最新峰值。
    public mutating func observe(isRunningOutput: Bool, peak: Float?, at time: TimeInterval) {
        guard isRunningOutput else {
            runningSince = nil
            lastSignalAt = nil
            return
        }
        if runningSince == nil {
            runningSince = time
        }
        if let peak, peak >= Self.signalThreshold {
            lastSignalAt = time
        }
    }

    /// 只有首轮宽限期或最近真实峰值仍有效时，才认定为可听播放。
    public func isAudible(at time: TimeInterval) -> Bool {
        guard let runningSince else { return false }
        if let lastSignalAt {
            return time - lastSignalAt <= Self.signalHold
        }
        return time - runningSince <= Self.startupGrace
    }

    /// 统计与诊断只接受真实峰值；启动宽限期仅用于避免列表闪动，不能被算作聆听时长。
    public func hasRecentSignal(at time: TimeInterval) -> Bool {
        guard let lastSignalAt else { return false }
        return time - lastSignalAt <= Self.signalHold
    }
}
