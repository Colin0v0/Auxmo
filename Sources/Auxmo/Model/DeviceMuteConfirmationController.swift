import Foundation
import AuxmoCore

/// 等待同一设备的静音读回，只观察、不重复写入；按设备 UID 建键避免句柄重排时旧任务误报失败。
@MainActor
final class DeviceMuteConfirmationController {
    enum Direction: Hashable { case input, output }
    struct Key: Hashable {
        let direction: Direction
        let uid: String
        init(direction: Direction, uid: String) {
            self.direction = direction
            self.uid = uid
        }
        init(direction: Direction, id: UInt32) {
            self.direction = direction
            self.uid = "id:\(id)"
        }
    }
    private struct Pending { let token: UUID; let task: Task<Void, Never> }
    private var tasks: [Key: Pending] = [:]

    func cancel(_ key: Key) {
        tasks.removeValue(forKey: key)?.task.cancel()
    }

    func cancelAll() {
        for pending in tasks.values { pending.task.cancel() }
        tasks.removeAll()
    }

    func start(key: Key, attempts: Int = 20, intervalNanoseconds: UInt64 = 150_000_000,
               observe: @escaping @MainActor () throws -> Bool,
               finish: @escaping @MainActor (String?) -> Void) {
        cancel(key)
        let token = UUID()
        let task = Task { @MainActor [weak self] in
            for _ in 0..<attempts {
                do { try await Task.sleep(nanoseconds: intervalNanoseconds) }
                catch { return }
                guard let self, !Task.isCancelled, self.tasks[key]?.token == token else { return }
                do {
                    if try observe() {
                        self.tasks.removeValue(forKey: key)
                        finish(nil)
                        return
                    }
                } catch is AudioSnapshotPending {
                    // 瞬态 HAL 枚举未收敛不提前终止确认，继续等待剩余重试窗口。
                    continue
                } catch {
                    self.tasks.removeValue(forKey: key)
                    finish(error.localizedDescription)
                    return
                }
            }
            guard let self, !Task.isCancelled, self.tasks[key]?.token == token else { return }
            self.tasks.removeValue(forKey: key)
            finish("设备未在期限内确认静音变更，请刷新后检查")
        }
        tasks[key] = Pending(token: token, task: task)
    }
}
