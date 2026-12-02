import Foundation

/// 只负责静音期间的新播放发现计时器；会话写入由音频协调器持有。
@MainActor
final class GlobalSafetyMuteController {
    private var refreshTimer: Timer?

    /// 只控制定时器生命周期；是否仍允许刷新由模型在每次回调时确认。
    func setRefreshActive(_ active: Bool, tick: @escaping @MainActor () -> Void) {
        stopRefresh()
        guard active else { return }
        let timer = Timer(timeInterval: 0.25, repeats: true) { _ in
            Task { @MainActor in tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    func stopRefresh() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    deinit { refreshTimer?.invalidate() }
}
