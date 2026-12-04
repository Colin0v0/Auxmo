import Darwin
import Foundation

/// 单一公开的进程元信息快照；不要求目标进程注册到 AppKit。
/// 可执行路径、父 PID 和内核名称是并列事实，不是猜 bundle 前缀的后备链。
public struct ProcessInventory: Codable {
    public var parentPIDs: [Int32: Int32] = [:]
    public var executableURLs: [Int32: URL] = [:]
    public var names: [Int32: String] = [:]
    /// XNU 的 launchd 资源 coalition 是辅助进程与宿主共同经历生命周期的内核证据。
    /// WebKit XPC 等服务的父进程会被 launchd 接管，单看 PID 祖先链无法找到真实宿主。
    public var coalitionIDs: [Int32: UInt64] = [:]
    public var issues: [String] = []
    public init() {}

    public static func capture(processIDs: [Int32]) -> ProcessInventory {
        var result = ProcessInventory()
        var pending = processIDs.map { (pid: $0, depth: 0) }
        var visited: Set<Int32> = []
        while let item = pending.popLast() {
            guard item.pid > 1, item.depth < 64, visited.insert(item.pid).inserted else { continue }
            var bsd = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            let read = proc_pidinfo(item.pid, PROC_PIDTBSDINFO, 0, &bsd, size)
            guard read == size else {
                result.issues.append("PID \(item.pid) 的进程信息不可用（libproc \(errno)）")
                continue
            }
            let parent = Int32(bsd.pbi_ppid)
            result.parentPIDs[item.pid] = parent
            if parent > 1 { pending.append((parent, item.depth + 1)) }
            let name = withUnsafeBytes(of: bsd.pbi_name) { bytes in
                String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            }
            if !name.isEmpty { result.names[item.pid] = name }
            var path = [CChar](repeating: 0, count: 4096)
            let length = proc_pidpath(item.pid, &path, UInt32(path.count))
            if length > 0 && length < path.count {
                let string = path.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
                result.executableURLs[item.pid] = URL(fileURLWithPath: string)
            } else {
                result.issues.append("PID \(item.pid) 的执行路径不可用（libproc \(errno)）")
            }
            var coalition = ProcCoalitionInfo()
            let coalitionSize = Int32(MemoryLayout<ProcCoalitionInfo>.size)
            // PROC_PIDCOALITIONINFO 尚未进入公开 SDK 头文件，但 XNU 5.15 起稳定提供该只读 flavor。
            let coalitionRead = proc_pidinfo(item.pid, Self.coalitionInfoFlavor, 0, &coalition, coalitionSize)
            if coalitionRead == coalitionSize {
                result.coalitionIDs[item.pid] = coalition.resourceCoalitionID
            } else {
                result.issues.append("PID \(item.pid) 的 coalition 信息不可用（libproc \(errno)）")
            }
        }
        return result
    }

    /// XNU 私有 flavor 编号；结构布局与 proc_info.h 的 proc_pidcoalitioninfo 一致。
    private static let coalitionInfoFlavor: Int32 = 20
    private struct ProcCoalitionInfo {
        var resourceCoalitionID: UInt64 = 0
        var jetsamCoalitionID: UInt64 = 0
        var reserved1: UInt64 = 0
        var reserved2: UInt64 = 0
        var reserved3: UInt64 = 0
    }
}

public enum AudioProcessRoles {
    public static func isMixer(bundleID: String) -> Bool {
        ["com.colin0v0.auxmo.app", "com.colin0v0.auxmo.develop",
         "com.finetuneapp.finetune"].contains(bundleID.lowercased())
    }

    public static func isInternalService(bundleID: String, processName: String?) -> Bool {
        let services: Set<String> = ["systemsoundserverd", "systemsoundserv", "coreaudiod", "audiomxd"]
        if services.contains(bundleID.lowercased()) { return true }
        if let processName, services.contains(processName.lowercased()) { return true }
        return false
    }

    /// 旧版统计没有保存 WebKit XPC 的宿主 bundle，无法诚实还原到某个 App。
    /// 这些系统媒体组件仍计入设备总时长，但不再作为独立应用出现在排行中。
    public static func isSystemComponentApplicationID(_ applicationID: String) -> Bool {
        applicationID.lowercased().hasPrefix("unassigned:bundle:com.apple.webkit.")
    }
}
