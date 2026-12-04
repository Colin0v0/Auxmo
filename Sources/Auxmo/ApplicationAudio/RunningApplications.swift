import AppKit
import AuxmoCore

@MainActor
enum RunningApplications {
    static func applications() -> [RunningApplicationInfo] {
        // 进程列表每两秒刷新；路径标准化只做一次，避免嵌套判断反复解析同一个 URL。
        let candidates: [(app: NSRunningApplication, path: String)] = NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.activationPolicy != .prohibited, app.processIdentifier != getpid(),
                  let bundle = app.bundleURL, bundle.pathExtension == "app" else { return nil }
            return (app: app, path: bundle.standardizedFileURL.path)
        }
        return candidates.filter { candidate in
            // 菜单栏 App 是有效宿主；嵌套在宿主 App 内的 helper 一律归属到宿主。
            !candidates.contains { other in
                other.app.processIdentifier != candidate.app.processIdentifier
                    && candidate.path.hasPrefix(other.path + "/")
            }
        }.map { candidate in
            let app = candidate.app
            let bundleID: String
            if let value = app.bundleIdentifier { bundleID = value } else { bundleID = "" }
            return RunningApplicationInfo(processID: app.processIdentifier, bundleID: bundleID,
                                          name: app.localizedName, bundleURL: app.bundleURL)
        }
    }

    static func rows(records: [AudioProcessRecord], retainedIDs: Set<String> = []) -> [ApplicationAudioRow] {
        let apps = applications()
        // WebKit XPC 的父进程是 launchd，必须同时采集真实宿主的 PID 才能取得相同 coalition。
        let facts = ProcessInventory.capture(processIDs: records.map(\.processID) + apps.map(\.processID))
        return rows(records: records, applications: apps, retainedIDs: retainedIDs, inventory: facts)
    }

    static func rows(records: [AudioProcessRecord], applications: [RunningApplicationInfo],
                     retainedIDs: Set<String>, inventory: ProcessInventory) -> [ApplicationAudioRow] {
        ApplicationCatalog.rows(applications: applications, records: records,
                                executableURLs: inventory.executableURLs, retainedIDs: retainedIDs,
                                parentPIDs: inventory.parentPIDs, processNames: inventory.names,
                                coalitionIDs: inventory.coalitionIDs)
    }
}
