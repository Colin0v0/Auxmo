import AuxmoCore
import Foundation
import OSLog

/// 面板隐藏时为未接管应用维护独立只读探针。
/// 探针只回答“是否真的读到非静音样本”，不参与音量、静音、音效或输出路由协调。
@MainActor
final class ApplicationAudioActivityMonitor {
    typealias Factory = @MainActor (
        AudioProcessGroup,
        AudioOutput,
        ApplicationPlaybackRoute
    ) -> any ApplicationAudioSession

    private static let log = Logger(subsystem: "com.colin0v0.auxmo.app", category: "ApplicationActivity")

    private let makeSession: Factory
    private var sessions: [String: any ApplicationAudioSession] = [:]
    private var activeIDs: Set<String> = []
    private var retryAfter: [String: TimeInterval] = [:]
    private var loggedFailureIDs: Set<String> = []

    init(makeSession: @escaping Factory) {
        self.makeSession = makeSession
    }

    var sessionIDs: Set<String> { Set(sessions.keys) }
    var hasSessions: Bool { !sessions.isEmpty }

    /// 按当前播放行收敛探针集合；已有协调器会话的应用绝不能再创建第二个 Process Tap。
    func synchronize(rows: [ApplicationAudioRow],
                     candidateIDs: Set<String>,
                     output: AudioOutput,
                     route: ApplicationPlaybackRoute,
                     at time: TimeInterval) {
        let rowsByID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        let desiredIDs = candidateIDs.filter { rowsByID[$0]?.group != nil }

        for id in Array(sessions.keys) where !desiredIDs.contains(id) {
            retire(id)
        }

        for id in desiredIDs.sorted() {
            guard let group = rowsByID[id]?.group else { continue }
            if let existing = sessions[id] {
                if !activeIDs.contains(id) {
                    retire(id)
                } else if existing.group.objectIDs != group.objectIDs
                            || existing.output.id != output.id
                            || existing.output.uid != output.uid
                            || existing.playbackRoute != route {
                    // 进程集合或系统输出变化后必须重建同一只读观察链，不能沿用旧 Tap 的设备绑定。
                    retire(id)
                } else {
                    continue
                }
            }
            // 清理失败时继续持有旧会话，下一轮再精确重试，不能覆盖仍可能存在的 Tap。
            guard sessions[id] == nil else { continue }
            if let retry = retryAfter[id], time < retry { continue }
            start(id: id, group: group, output: output, route: route, at: time)
        }
    }

    /// 消费全部探针峰值；没有回调或值为纯静音时保留零值，交由活动状态窗口判断。
    func consumePeaks() -> [String: Float] {
        var peaks: [String: Float] = [:]
        for id in activeIDs {
            guard let peak = sessions[id]?.consumePeak() else { continue }
            peaks[id] = peak
        }
        return peaks
    }

    /// 协调器接管、面板可见、权限撤销或休眠前先释放同一应用的独立探针。
    func retire(_ ids: Set<String>) {
        for id in ids { retire(id) }
    }

    func shutdown() {
        for id in Array(sessions.keys) { retire(id) }
        retryAfter.removeAll()
        loggedFailureIDs.removeAll()
    }

    private func start(id: String,
                       group: AudioProcessGroup,
                       output: AudioOutput,
                       route: ApplicationPlaybackRoute,
                       at time: TimeInterval) {
        let session = makeSession(group, output, route)
        sessions[id] = session
        do {
            try session.start()
            activeIDs.insert(id)
            retryAfter.removeValue(forKey: id)
            loggedFailureIDs.remove(id)
        } catch {
            activeIDs.remove(id)
            retryAfter[id] = time + 5
            if loggedFailureIDs.insert(id).inserted {
                Self.log.error("Background activity probe failed for \(id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
            // 启动失败后仍可能留下已创建的静音 Tap；继续持有并尝试精确释放，绝不影响前台协调器。
            retire(id, keepRetry: true)
        }
    }

    private func retire(_ id: String, keepRetry: Bool = false) {
        activeIDs.remove(id)
        guard let session = sessions[id] else { return }
        if session.isReleased {
            sessions.removeValue(forKey: id)
            return
        }
        do {
            try session.stop()
            sessions.removeValue(forKey: id)
        } catch {
            Self.log.error("Background activity probe cleanup failed for \(id, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
        if !keepRetry { retryAfter.removeValue(forKey: id) }
    }
}
