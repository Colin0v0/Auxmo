import Foundation
import CoreAudio
import AuxmoCore

/// 输出设备的统计分类。Core Audio 的传输类型无法准确区分所有 USB 设备，允许用户以后覆盖分类。
enum ListeningDeviceKind: String, Codable, CaseIterable, Sendable {
    case headphones
    case builtInSpeaker
    case externalSpeaker
    case display
    case other

    var title: String {
        switch self {
        case .headphones: return "耳机"
        case .builtInSpeaker: return "内置扬声器"
        case .externalSpeaker: return "外接音响"
        case .display: return "显示器扬声器"
        case .other: return "其他设备"
        }
    }

    static func infer(from output: AudioOutput) -> Self {
        if output.isBluetooth { return .headphones }
        switch output.transport {
        case kAudioDeviceTransportTypeBuiltIn: return .builtInSpeaker
        case kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeHDMI: return .display
        case kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeThunderbolt: return .externalSpeaker
        default: return .other
        }
    }
}

/// 统计的最小持久化单位。一个时间桶同时记录软件和实际输出设备，便于绘制交叉矩阵。
struct ListeningStatisticsBucket: Codable, Hashable, Sendable {
    let start: Date
    let deviceUID: String
    let deviceName: String
    let deviceKind: ListeningDeviceKind
    let applicationID: String
    let applicationName: String
    var seconds: Double
}

struct ListeningDeviceSummary: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let kind: ListeningDeviceKind
    let seconds: Double
    let lastUsed: Date

    var durationText: String {
        let minutes = Int(seconds / 60)
        if minutes >= 60 { return "\(minutes / 60) 小时 \(minutes % 60) 分钟" }
        return "\(minutes) 分钟"
    }
}

struct ListeningApplicationSummary: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let seconds: Double
    let lastUsed: Date

    var durationText: String {
        let minutes = Int(seconds / 60)
        if minutes >= 60 { return "\(minutes / 60) 小时 \(minutes % 60) 分钟" }
        return "\(minutes) 分钟"
    }
}

/// 详情页筛选的对象；所有指标共享同一筛选口径。
enum ListeningStatisticsScope: Hashable {
    case device(String)
    case application(String)

    func matches(_ bucket: ListeningStatisticsBucket) -> Bool {
        switch self {
        case .device(let id): return bucket.deviceUID == id
        case .application(let id): return bucket.applicationID == id
        }
    }
}

/// 同一个日期范围和详情筛选共享一份汇总，不把查询交给各个 SwiftUI 子视图。
struct ListeningStatisticsSummary {
    let totalSeconds: Double
    let previousSeconds: Double
    let dailyTotals: [Date: Double]
    let heatmap: [[Double]]
    let sessionDurations: [Double]
    let devices: [ListeningDeviceSummary]
    let applications: [ListeningApplicationSummary]
}

/// 一次采样中某个应用实际确认的输出设备。
struct ListeningPlaybackObservation {
    let application: ApplicationAudioRow
    let outputs: [AudioOutput]
}

/// 本机统计存储：只保留 Auxmo 观察到的音频流，不读取或上传健康数据。
@MainActor
final class ListeningStatisticsStore: ObservableObject {
    private var buckets: [ListeningStatisticsBucket] = []
    @Published private(set) var readError: String?

    private struct SummaryQuery: Equatable {
        let since: Date
        let until: Date
        let previousStart: Date
        let calendar: Calendar
        let scope: ListeningStatisticsScope?
    }
    // 只缓存最近一次查询，不随日期组合或详情数量增长；真实采样和清空数据时失效。
    private var cachedSummary: (query: SummaryQuery, value: ListeningStatisticsSummary)?

    private static let storageKey = "com.colin0v0.auxmo.listeningStatistics.v1"
    // 新记录按采样片段保存真实时间并集；旧桶无法还原重叠关系，单独保留。
    private struct Interval: Codable {
        let start: Date
        var end: Date
        let devices: [String]
        let applications: [String]
        // nil 是旧版按所有应用 × 设备记录的历史片段，无法还原真实配对。
        let applicationDevices: [String: [String]]?
    }
    private static let intervalsKey = "com.colin0v0.auxmo.listeningStatistics.intervals.v2"
    private static let legacyKey = "com.colin0v0.auxmo.listeningStatistics.legacy.v2"
    private var legacyBuckets: [ListeningStatisticsBucket] = []
    private static let migrationKey = "com.colin0v0.auxmo.listeningStatistics.migrationDate.v2"
    private static let applicationAttributionMigrationKey =
        "com.colin0v0.auxmo.listeningStatistics.applicationAttributionMigration.v3"
    private var intervals: [Interval] = []
    private var migrationDate: Date
    private let defaults: UserDefaults
    private var lastSampleAt: Date?
    private var lastPersistAt: Date?
    private var hasUnpersistedChanges = false
    private let bucketLength: TimeInterval = 15 * 60
    private let sampleInterval: TimeInterval = 15

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let date = defaults.object(forKey: Self.migrationKey) as? Date {
            migrationDate = date
        } else {
            migrationDate = Date()
            defaults.set(migrationDate, forKey: Self.migrationKey)
        }
        do {
            if let data = defaults.data(forKey: Self.intervalsKey) {
                intervals = try JSONDecoder().decode([Interval].self, from: data)
            }
            if let data = defaults.data(forKey: Self.storageKey) {
                buckets = try JSONDecoder().decode([ListeningStatisticsBucket].self, from: data)
            }
            if let data = defaults.data(forKey: Self.legacyKey) {
                legacyBuckets = try JSONDecoder().decode([ListeningStatisticsBucket].self, from: data)
            } else {
                legacyBuckets = buckets
                defaults.set(try JSONEncoder().encode(legacyBuckets), forKey: Self.legacyKey)
            }
        } catch {
            // 损坏记录不触发应用启动崩溃，同时标记只读错误并阻止后台写盘覆盖损坏现场。
            readError = "统计记录格式损坏：\(error.localizedDescription)"
        }
        migrateHistoricalApplicationAttributionIfNeeded()
    }

    /// 每次应用状态刷新都调用；每条观察携带该应用实际确认的输出。
    func record(at now: Date, observations: [ListeningPlaybackObservation]) {
        guard readError == nil else { return }
        let active = observations.filter { $0.application.isRunningOutput && !$0.outputs.isEmpty }
        // 没有可确认的播放时刻持续更新采样基点，并将停播前尚未落盘的片段立即写入磁盘。
        guard !active.isEmpty else {
            if hasUnpersistedChanges {
                persist()
                lastPersistAt = now
            }
            lastSampleAt = now
            return
        }
        guard let previous = lastSampleAt else { lastSampleAt = now; return }
        let elapsed = now.timeIntervalSince(previous)
        guard elapsed >= sampleInterval, elapsed < 120 else {
            if elapsed >= 120 { lastSampleAt = now }
            return
        }
        lastSampleAt = now
        var routes: [String: [String]] = [:]
        for observation in active {
            routes[observation.application.id] = Array(Set(observation.outputs.map(\.uid))).sorted()
        }
        let applicationIDs = routes.keys.sorted()
        let deviceIDs = Array(Set(routes.values.flatMap { $0 })).sorted()
        // 只有应用与设备配对完全一致的连续片段才能合并。
        if let last = intervals.indices.last, intervals[last].end == previous,
           intervals[last].applicationDevices == routes,
           Calendar.current.isDate(intervals[last].start, equalTo: now, toGranularity: .hour) {
            intervals[last].end = now
        } else {
            intervals.append(Interval(start: previous, end: now, devices: deviceIDs,
                                      applications: applicationIDs, applicationDevices: routes))
        }
        let bucketStart = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970 / bucketLength) * bucketLength)
        for observation in active {
            var seenOutputs: Set<String> = []
            for output in observation.outputs where seenOutputs.insert(output.uid).inserted {
                let application = observation.application
                let index = buckets.firstIndex {
                    $0.start == bucketStart && $0.deviceUID == output.uid && $0.applicationID == application.id
                }
                if let index {
                    buckets[index].seconds += elapsed
                } else {
                    buckets.append(ListeningStatisticsBucket(start: bucketStart, deviceUID: output.uid,
                        deviceName: output.name, deviceKind: ListeningDeviceKind.infer(from: output),
                        applicationID: application.id, applicationName: application.label, seconds: elapsed))
                }
            }
        }
        hasUnpersistedChanges = true
        if lastPersistAt.map({ now.timeIntervalSince($0) >= 60 }) != false {
            persist()
            lastPersistAt = now
        }
        cachedSummary = nil
        objectWillChange.send()
    }

    /// 确认全部应用共享同一输出的采样入口。
    func record(at now: Date, outputs: [AudioOutput], applications: [ApplicationAudioRow]) {
        record(at: now, observations: applications.map { ListeningPlaybackObservation(application: $0, outputs: outputs) })
    }

    /// 应用与设备按各自的活跃时间统计，允许同时使用，因此各项占比不一定互斥。
    func deviceSummaries(since: Date? = nil, until: Date? = nil, scope: ListeningStatisticsScope? = nil) -> [ListeningDeviceSummary] {
        ranking(.device, since: since, until: until, scope: scope).map {
            ListeningDeviceSummary(id: $0.bucket.deviceUID, name: $0.bucket.deviceName, kind: $0.bucket.deviceKind,
                                   seconds: $0.seconds, lastUsed: $0.lastUsed)
        }
    }

    func applicationSummaries(since: Date? = nil, until: Date? = nil, scope: ListeningStatisticsScope? = nil) -> [ListeningApplicationSummary] {
        // WebKit XPC 的旧记录没有宿主身份，继续保留会伪装成一个独立 App。
        ranking(.application, since: since, until: until, scope: scope).filter {
            !AudioProcessRoles.isSystemComponentApplicationID($0.bucket.applicationID)
        }.map {
            ListeningApplicationSummary(id: $0.bucket.applicationID, name: $0.bucket.applicationName,
                                        seconds: $0.seconds, lastUsed: $0.lastUsed)
        }
    }

    /// 历史统计只在升级后迁移一次。迁移规则必须可重复执行，避免中途退出后重复累计。
    private func migrateHistoricalApplicationAttributionIfNeeded() {
        guard readError == nil,
              defaults.object(forKey: Self.applicationAttributionMigrationKey) == nil else { return }

        let migratedIntervals = Self.migrateIntervals(intervals)
        let migratedBuckets = Self.migrateBuckets(buckets)
        let migratedLegacyBuckets = Self.migrateBuckets(legacyBuckets)
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let intervalData = try encoder.encode(migratedIntervals)
            let bucketData = try encoder.encode(migratedBuckets)
            let legacyData = try encoder.encode(migratedLegacyBuckets)
            // 三类记录全部编码成功后再写入，避免留下部分迁移的数据。
            defaults.set(intervalData, forKey: Self.intervalsKey)
            defaults.set(bucketData, forKey: Self.storageKey)
            defaults.set(legacyData, forKey: Self.legacyKey)
            intervals = migratedIntervals
            buckets = migratedBuckets
            legacyBuckets = migratedLegacyBuckets
            defaults.set(true, forKey: Self.applicationAttributionMigrationKey)
        } catch {
            readError = "历史统计归属迁移失败：\(error.localizedDescription)"
        }
    }

    /// Chrome 的辅助进程 bundle 在旧版中足以唯一确定宿主，可以无损归并。
    /// WebKit GPU 的旧记录没有宿主 ID，禁止根据当前正在运行的进程倒推历史。
    private static func attributedApplicationID(_ applicationID: String) -> String {
        switch applicationID {
        case "unassigned:bundle:com.google.Chrome.helper": return "bundle:com.google.Chrome"
        default: return applicationID
        }
    }

    private static func attributedApplicationName(for applicationID: String,
                                                  currentName: String) -> String {
        switch applicationID {
        case "bundle:com.google.Chrome": return "Google Chrome"
        default: return currentName
        }
    }

    private struct BucketIdentity: Hashable {
        let start: Date
        let deviceUID: String
        let applicationID: String
    }

    private static func migrateBuckets(_ source: [ListeningStatisticsBucket]) -> [ListeningStatisticsBucket] {
        var result: [ListeningStatisticsBucket] = []
        var indexByIdentity: [BucketIdentity: Int] = [:]
        for bucket in source {
            let applicationID = attributedApplicationID(bucket.applicationID)
            let identity = BucketIdentity(start: bucket.start, deviceUID: bucket.deviceUID,
                                          applicationID: applicationID)
            if let index = indexByIdentity[identity] {
                // 同一采样时刻的多个身份迁移到同一宿主时只能保留一份时长，不能相加。
                result[index].seconds = max(result[index].seconds, bucket.seconds)
                continue
            }
            indexByIdentity[identity] = result.count
            result.append(ListeningStatisticsBucket(
                start: bucket.start, deviceUID: bucket.deviceUID, deviceName: bucket.deviceName,
                deviceKind: bucket.deviceKind, applicationID: applicationID,
                applicationName: attributedApplicationName(for: applicationID,
                                                           currentName: bucket.applicationName),
                seconds: bucket.seconds
            ))
        }
        return result
    }

    private static func migrateIntervals(_ source: [Interval]) -> [Interval] {
        var result: [Interval] = []
        for interval in source {
            var routes: [String: [String]] = [:]
            if let sourceRoutes = interval.applicationDevices {
                for (applicationID, deviceIDs) in sourceRoutes {
                    let migratedID = attributedApplicationID(applicationID)
                    routes[migratedID, default: []].append(contentsOf: deviceIDs)
                }
            }
            let migratedRoutes = interval.applicationDevices == nil
                ? nil
                : routes.mapValues { Array(Set($0)).sorted() }
            let applications = Array(Set(interval.applications.map(attributedApplicationID))).sorted()
            let devices = Array(Set(interval.devices + (migratedRoutes?.values.flatMap { $0 } ?? []))).sorted()
            let migrated = Interval(start: interval.start, end: interval.end, devices: devices,
                                    applications: applications, applicationDevices: migratedRoutes)
            // 若两个完全相同的片段被迁移为同一归属，只保留一次，防止排行重复计时。
            if let last = result.last, last.start == migrated.start, last.end == migrated.end,
               last.devices == migrated.devices, last.applications == migrated.applications,
               last.applicationDevices == migrated.applicationDevices {
                continue
            }
            result.append(migrated)
        }
        return result
    }

    private enum RankingDimension {
        case device, application

        func id(in bucket: ListeningStatisticsBucket) -> String {
            self == .device ? bucket.deviceUID : bucket.applicationID
        }

        func ids(in interval: Interval, scope: ListeningStatisticsScope?) -> [String] {
            // 只给实际配对的应用/设备累计时长。无配对字段的旧片段沿用原有估算口径。
            switch (self, scope, interval.applicationDevices) {
            case let (.device, .application(app), routes?): return routes[app] ?? []
            case let (.application, .device(uid), routes?):
                return interval.applications.filter { routes[$0]?.contains(uid) == true }
            case (.device, _, _): return interval.devices
            case (.application, _, _): return interval.applications
            }
        }
    }

    private struct RankingEntry {
        let bucket: ListeningStatisticsBucket
        let seconds: Double
        let lastUsed: Date
    }

    private func ranking(_ dimension: RankingDimension, since: Date?, until: Date?,
                         scope: ListeningStatisticsScope?) -> [RankingEntry] {
        // 整个排行各扫一遍时间片和桶，不再为每个应用/设备重新扫描全量历史。
        var secondsByID: [String: Double] = [:]
        var lastUsedByID: [String: Date] = [:]
        for interval in intervals {
            let start = max(interval.start, since ?? interval.start)
            let end = min(interval.end, until ?? interval.end)
            guard start < end, matches(interval, scope: scope) else { continue }
            let seconds = end.timeIntervalSince(start)
            for id in dimension.ids(in: interval, scope: scope) {
                secondsByID[id, default: 0] += seconds
                lastUsedByID[id] = max(lastUsedByID[id, default: end], end)
            }
        }

        // 旧版没有采样级重叠信息，每个对象在同一时间桶只取最长记录。
        var legacyByID: [String: [Date: Double]] = [:]
        for bucket in legacyBuckets where scope?.matches(bucket) != false {
            if let since, bucket.start < since { continue }
            if let until, bucket.start >= until { continue }
            let id = dimension.id(in: bucket)
            let seconds = legacyByID[id]?[bucket.start] ?? bucket.seconds
            legacyByID[id, default: [:]][bucket.start] = max(seconds, bucket.seconds)
        }
        for (id, values) in legacyByID {
            secondsByID[id, default: 0] += values.values.reduce(0, +)
        }

        var metadata: [String: ListeningStatisticsBucket] = [:]
        for bucket in buckets {
            let id = dimension.id(in: bucket)
            guard secondsByID[id, default: 0] > 0 else { continue }
            // 显示名仍取最后写入的元数据，最近使用时间则要满足当前筛选和结束边界。
            metadata[id] = bucket
            if let until, bucket.start >= until { continue }
            guard scope?.matches(bucket) != false else { continue }
            lastUsedByID[id] = max(lastUsedByID[id, default: bucket.start], bucket.start)
        }
        return metadata.compactMap { id, bucket in
            guard let lastUsed = lastUsedByID[id] else { return nil }
            return RankingEntry(bucket: bucket, seconds: secondsByID[id]!, lastUsed: lastUsed)
        }.sorted { $0.seconds > $1.seconds }
    }

    private func matches(_ interval: Interval, scope: ListeningStatisticsScope?) -> Bool {
        switch scope {
        case .device(let id): return interval.devices.contains(id)
        case .application(let id): return interval.applications.contains(id)
        case nil: return true
        }
    }

    /// 首次记录以保存的时间为准；不推断软件安装前的数据。
    func firstRecordedDate(scope: ListeningStatisticsScope? = nil) -> Date? {
        let legacy = legacyBuckets.filter { scope == nil || scope!.matches($0) }.map(\.start)
        let recent = intervals.filter { matches($0, scope: scope) }.map(\.start)
        return (legacy + recent).min()
    }

    /// 旧数据只有 15 分钟汇总，无法知道各应用是否重叠；每桶取最长记录作为保守估计。
    private func legacyTotals(since: Date?, until: Date?, scope: ListeningStatisticsScope?) -> [(Date, Double)] {
        let rows = legacyBuckets.filter { (scope == nil || scope!.matches($0)) && (since == nil || $0.start >= since!) && (until == nil || $0.start < until!) }
        return Dictionary(grouping: rows, by: \.start).map { ($0.key, $0.value.map(\.seconds).max()!) }
    }

    /// 新数据使用实际采样时间片，旧数据保留为估算；支持半开区间以比较前后周期。
    private func totals(since: Date?, until: Date?, scope: ListeningStatisticsScope? = nil, calendar: Calendar = .current) -> [(Date, Double)] {
        var result = legacyTotals(since: since, until: until, scope: scope)
        for interval in intervals where matches(interval, scope: scope) {
            let start = max(interval.start, since ?? interval.start)
            let end = min(interval.end, until ?? interval.end)
            var cursor = start
            while cursor < end {
                let hourEnd = calendar.dateInterval(of: .hour, for: cursor)!.end
                let segmentEnd = min(end, hourEnd)
                result.append((cursor, segmentEnd.timeIntervalSince(cursor)))
                cursor = segmentEnd
            }
        }
        return result
    }

    func summary(since: Date, until: Date, previousStart: Date, calendar: Calendar,
                 scope: ListeningStatisticsScope?) -> ListeningStatisticsSummary {
        let query = SummaryQuery(since: since, until: until, previousStart: previousStart, calendar: calendar, scope: scope)
        if let cachedSummary, cachedSummary.query == query { return cachedSummary.value }

        // 先按自然小时切分一次，供总时长、图表、热力图和会话共同使用。
        let pieces = totals(since: since, until: until, scope: scope, calendar: calendar)
        let devices: [ListeningDeviceSummary]
        let applications: [ListeningApplicationSummary]
        switch scope {
        case .device:
            devices = []
            applications = applicationSummaries(since: since, until: until, scope: scope)
        case .application:
            devices = deviceSummaries(since: since, until: until, scope: scope)
            applications = []
        case nil:
            devices = deviceSummaries(since: since, until: until)
            applications = applicationSummaries(since: since, until: until)
        }
        let value = ListeningStatisticsSummary(
            totalSeconds: pieces.reduce(0) { $0 + $1.1 },
            previousSeconds: totalSeconds(since: previousStart, until: since, scope: scope),
            dailyTotals: dailyTotals(for: pieces, calendar: calendar),
            heatmap: heatmap(for: pieces, calendar: calendar),
            sessionDurations: sessionDurations(for: pieces), devices: devices, applications: applications)
        cachedSummary = (query, value)
        return value
    }

    /// 合并连续采样片段；旧桶仅能按时间桶间距推算，不能视作精确播放会话。
    func sessionDurations(since: Date? = nil, until: Date? = nil, scope: ListeningStatisticsScope? = nil) -> [Double] {
        sessionDurations(for: totals(since: since, until: until, scope: scope))
    }

    private func sessionDurations(for pieces: [(Date, Double)]) -> [Double] {
        var result: [Double] = []
        var current = 0.0
        var previous: Date?
        for (start, seconds) in pieces.sorted(by: { $0.0 < $1.0 }) {
            if let previous, start.timeIntervalSince(previous) > bucketLength * 2 {
                result.append(current)
                current = 0
            }
            current += seconds
            // 比较片段结束时间，跨整点的连续播放不会被误拆成多次。
            previous = start.addingTimeInterval(seconds)
        }
        if current > 0 { result.append(current) }
        return result
    }

    func sessionCount(since: Date? = nil) -> Int { sessionDurations(since: since).count }
    func averageSessionSeconds(since: Date? = nil) -> Double {
        let values = sessionDurations(since: since)
        return values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
    }
    func longestSessionSeconds(since: Date? = nil) -> Double { sessionDurations(since: since).max() ?? 0 }
    func activeDayCount(since: Date? = nil, calendar: Calendar = .current) -> Int {
        dailyTotals(since: since, calendar: calendar).count
    }
    func dailyTotals(since: Date? = nil, until: Date? = nil, calendar: Calendar = .current, scope: ListeningStatisticsScope? = nil) -> [Date: Double] {
        dailyTotals(for: totals(since: since, until: until, scope: scope, calendar: calendar), calendar: calendar)
    }
    private func dailyTotals(for pieces: [(Date, Double)], calendar: Calendar) -> [Date: Double] {
        pieces.reduce(into: [:]) { result, piece in
            result[calendar.startOfDay(for: piece.0), default: 0] += piece.1
        }
    }
    func totalSeconds(since: Date? = nil, until: Date? = nil, scope: ListeningStatisticsScope? = nil) -> Double {
        totals(since: since, until: until, scope: scope).reduce(0) { $0 + $1.1 }
    }
    /// 返回星期 × 小时的分钟数，数据按实际时间片去重。
    func heatmap(since: Date? = nil, until: Date? = nil, calendar: Calendar = .current, scope: ListeningStatisticsScope? = nil) -> [[Double]] {
        heatmap(for: totals(since: since, until: until, scope: scope, calendar: calendar), calendar: calendar)
    }
    private func heatmap(for pieces: [(Date, Double)], calendar: Calendar) -> [[Double]] {
        var result = Array(repeating: Array(repeating: 0.0, count: 24), count: 7)
        for (date, seconds) in pieces {
            let weekday = (calendar.component(.weekday, from: date) + 5) % 7
            result[weekday][calendar.component(.hour, from: date)] += seconds / 60
        }
        return result
    }

    /// 导出包含历史桶和去重采样片段，不只导出界面上看到的汇总。
    func exportData() throws -> Data {
        struct Archive: Encodable {
            let formatVersion: Int
            let exportedAt: Date
            let buckets: [ListeningStatisticsBucket]
            let legacyBuckets: [ListeningStatisticsBucket]
            let intervals: [Interval]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(Archive(formatVersion: 3, exportedAt: Date(), buckets: buckets,
                                          legacyBuckets: legacyBuckets, intervals: intervals))
    }

    /// 清除所有统计数据并重置采样基点，防止清除前的时间被重新计入。
    func clearAll() throws {
        // 先编码空历史快照，成功后才变更内存和持久化状态。
        let emptyLegacy = try JSONEncoder().encode([ListeningStatisticsBucket]())
        buckets.removeAll()
        intervals.removeAll()
        legacyBuckets.removeAll()
        lastSampleAt = nil
        lastPersistAt = nil
        hasUnpersistedChanges = false
        cachedSummary = nil
        readError = nil
        defaults.removeObject(forKey: Self.storageKey)
        defaults.removeObject(forKey: Self.intervalsKey)
        defaults.set(emptyLegacy, forKey: Self.legacyKey)
    }

    func persist() {
        guard readError == nil else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let bucketData = try? encoder.encode(buckets),
              let intervalData = try? encoder.encode(intervals) else { return }
        defaults.set(bucketData, forKey: Self.storageKey)
        defaults.set(intervalData, forKey: Self.intervalsKey)
        hasUnpersistedChanges = false
    }
}
