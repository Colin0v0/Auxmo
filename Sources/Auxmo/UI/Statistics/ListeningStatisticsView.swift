import SwiftUI
import Charts
import Observation

// 显式引用属性包装器，避免 CLT 将 @State 解析为需要额外插件的同名宏。
typealias StatisticsViewState<Value> = SwiftUI.State<Value>

/// 统计页沿用控制页的浅灰底和紧凑字体，用间距区分信息层级。
struct ListeningStatisticsView: View {
    @ObservedObject var statistics: ListeningStatisticsStore
    @StatisticsViewState private var presentation: ListeningStatisticsPresentation
    @Environment(\.appLanguage) private var language
    private var english: Bool { language == .english }
    private func text(_ chinese: String, _ english: String) -> String { self.english ? english : chinese }
    private let calendar: Calendar
    private let now: Date
    private let showsScrollView: Bool
    private var period: ListeningStatisticsPeriod { presentation.period }

    init(statistics: ListeningStatisticsStore, now: Date = Date(), calendar: Calendar = .current,
         showsScrollView: Bool = false) {
        self.statistics = statistics
        self.now = now
        self.calendar = calendar
        self.showsScrollView = showsScrollView
        _presentation = State(initialValue: ListeningStatisticsPresentation())
    }

    /// 完整窗口共享导航状态，使面包屑和页面始终指向同一详情。
    init(statistics: ListeningStatisticsStore, presentation: ListeningStatisticsPresentation,
         now: Date = Date(), calendar: Calendar = .current, showsScrollView: Bool = false) {
        self.statistics = statistics
        self.now = now
        self.calendar = calendar
        self.showsScrollView = showsScrollView
        _presentation = State(initialValue: presentation)
    }

    var body: some View {
        Group {
            if showsScrollView {
                ScrollViewReader { proxy in
                    ScrollView {
                        pageBody
                            .id("statistics-top")
                            // 统计页由窗口导航栏提供顶部层级，内容直接贴在导航栏下方，
                            // 避免进入统计或详情时多出一段空白。
                            .padding(.horizontal, 24).padding(.top, 0).padding(.bottom, 28)
                            .background(DashboardScrollbars())
                    }
                    .onChange(of: presentation.detail?.scope) { _, _ in
                        // 从排行进入详情或返回时，总是从标题开始阅读。
                        proxy.scrollTo("statistics-top", anchor: .top)
                    }
                }
            } else {
                pageBody
            }
        }
        .frame(maxWidth: .infinity, maxHeight: showsScrollView ? .infinity : nil, alignment: .topLeading)
        .environment(\.calendar, calendar)
    }

    private var pageBody: some View {
        let days = period.days(endingAt: now, calendar: calendar, customRange: presentation.customRange)
        let range = ListeningDateRange(start: days[0], end: days[days.count - 1], now: now, calendar: calendar)
        let elapsedDays = range.dayCount(calendar: calendar)
        let previousStart = calendar.date(byAdding: .day, value: -elapsedDays, to: range.start)!
        let summary = statistics.summary(since: range.start, until: range.until, previousStart: previousStart,
                                         calendar: calendar, scope: presentation.detail?.scope)
        return VStack(alignment: .leading, spacing: 0) {
            if let detail = presentation.detail {
                detailHeader(detail).padding(.bottom, 20)
            }
            // 日期与统计内容一起滚动；弹窗状态不属于统计内容或窗口导航。
            ListeningStatisticsPeriodPicker(period: period, range: range, displayStart: days[0],
                                            displayEnd: days[days.count - 1], now: now, calendar: calendar,
                                            compact: presentation.compact, onSelect: presentation.selectPeriod,
                                            onApply: { presentation.applyCustomRange($0, now: now, calendar: calendar) })
            ListeningStatisticsContent(presentation: presentation, calendar: calendar, days: days,
                                       range: range, elapsedDayCount: elapsedDays, summary: summary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: Bool.self) { $0.size.width < 560 } action: { presentation.compact = $0 }
    }

    private func detailHeader(_ detail: ListeningStatisticsDetail) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Button {
                presentation.returnToOverview()
            } label: {
                Label(text("返回统计", "Back to Statistics"), systemImage: "chevron.left")
                    .font(PanelStyle.bodyFont)
                    .foregroundStyle(presentation.hoveredBack ? PanelStyle.ink : PanelStyle.secondary)
            }
            .buttonStyle(.plain)
            .onHover { presentation.hoveredBack = $0 }
            HStack(spacing: 10) {
                ListeningRankingIconView(icon: detail.icon).frame(width: 24, height: 24)
                Text(detail.title).font(.system(size: 17, weight: .semibold)).lineLimit(1)
            }
        }
    }
}

/// 只消费已汇总的数据；悬停、展开等轻量交互不会再次扫描历史记录。
private struct ListeningStatisticsContent: View {
    @Bindable var presentation: ListeningStatisticsPresentation
    @Environment(\.appLanguage) private var language
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let calendar: Calendar
    let days: [Date]
    let range: ListeningDateRange
    let elapsedDayCount: Int
    let summary: ListeningStatisticsSummary

    private var english: Bool { language == .english }
    private var displayLocale: Locale { Locale(identifier: english ? "en_US" : "zh_CN") }
    private var compact: Bool { presentation.compact }
    private var total: Double { summary.totalSeconds }
    private var activeDays: Int { summary.dailyTotals.count }
    private func text(_ chinese: String, _ english: String) -> String { self.english ? english : chinese }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            overview
                .padding(.top, 22)
                .padding(.bottom, 24)
            dailyChart
                .padding(.bottom, 22)
            sectionDivider

            // 详情展示另一维度的关联排行；总览仍并排展示设备和应用。
            if let detail = presentation.detail {
                switch detail.scope {
                case .device: applicationRanking.padding(.vertical, 20)
                case .application: deviceRanking.padding(.vertical, 20)
                }
            } else if compact {
                deviceRanking.padding(.vertical, 20)
                sectionDivider
                applicationRanking.padding(.vertical, 20)
            } else {
                HStack(alignment: .top, spacing: 32) {
                    deviceRanking
                    applicationRanking
                }
                .padding(.vertical, 22)
            }
            sectionDivider
            timeHeatmap.padding(.vertical, 20)
            sectionDivider
            sessionStatistics.padding(.top, 14)
        }
    }

    private var sectionDivider: some View {
        Rectangle().fill(PanelStyle.line.opacity(0.75)).frame(height: 0.5)
    }

    private var overview: some View {
        let valueSize: CGFloat = compact ? 24 : 28
        let averages = ListeningDailyAverages(total: total, activeDays: activeDays, selectedDays: elapsedDayCount)
        return HStack(alignment: .top, spacing: compact ? 10 : 12) {
            metric(text("累计聆听", "Total Listening"), detail: comparisonText) {
                durationValue(total, size: valueSize)
            }
            metric(text("平均每天", "Daily Average"), detail: text(
                "所选天数日均 \(durationText(averages.selectedDay))",
                "Selected-day avg \(durationText(averages.selectedDay))")) {
                // 主数字仅计算有记录的日期；下方另列所选全部日期的平均值。
                durationValue(averages.activeDay, size: valueSize)
            }
            .help(text("总时长 ÷ 有记录的 \(activeDays) 天", "Total time ÷ \(activeDays) recorded days"))
            if !compact {
                let sharePercent = elapsedDayCount > 0 ? Int((Double(activeDays) / Double(elapsedDayCount) * 100).rounded()) : 0
                metric(text("活跃天数", "Active Days"), detail: text("占所选天数 \(sharePercent)%", "\(sharePercent)% of selected days")) {
                    countValue(activeDays, unit: text("天", activeDays == 1 ? "day" : "days"), size: valueSize)
                }
            }
        }
    }

    /// 用等长的已发生自然日比较，避免把本周/今年尚未到来的未来日期计入上一周期。
    private var comparisonText: String {
        let previous = summary.previousSeconds
        guard previous > 0 else { return text("上一周期暂无记录", "No previous-period data") }
        let difference = total - previous
        if abs(difference) < 60 { return text("与上一周期基本持平", "Similar to previous period") }
        return english ? "\(durationText(abs(difference))) \(difference > 0 ? "more" : "less") than previous period" : "较上一周期\(difference > 0 ? "增加" : "减少") \(durationText(abs(difference)))"
    }

    private func metric<Value: View>(_ title: String, detail: String, @ViewBuilder value: () -> Value) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(PanelStyle.captionFont).foregroundStyle(PanelStyle.secondary)
            value()
            Text(detail).font(PanelStyle.captionFont).foregroundStyle(PanelStyle.secondary)
                .lineLimit(1).minimumScaleFactor(0.8)
        }
        // 统计数字共用等宽白色卡片，深色外观沿用系统自适应的深灰表面。
        .frame(maxWidth: .infinity, minHeight: 60, alignment: .topLeading)
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(PanelStyle.tabSelection, in: RoundedRectangle(cornerRadius: 9))
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var dailyChart: some View {
        if days.count == 1 {
            hourlyChart
        } else {
            dailyChartContent
        }
    }

    private var dailyChartContent: some View {
        let points = days.map { ListeningDayPoint(date: $0, seconds: summary.dailyTotals[$0, default: 0]) }
        let maximum = chartMaximum(points)
        let hovered: ListeningDayPoint? = presentation.hoveredChartDate.flatMap { date in
            guard date >= days[0], date <= days[days.count - 1] else { return nil }
            return ListeningDayPoint(date: date, seconds: summary.dailyTotals[date, default: 0])
        }
        let end = calendar.date(byAdding: .day, value: 1, to: days[days.count - 1])!
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(text("每日聆听", "Daily Listening")).font(.system(size: 13, weight: .semibold))
                Spacer()
                if let hovered {
                    Text("\(dateLabel(hovered.date)) · \(durationText(hovered.seconds))")
                        .font(PanelStyle.captionFont)
                        .foregroundStyle(PanelStyle.secondary)
                        .monospacedDigit()
                }
            }
            Chart {
                ForEach(points) { point in
                    // 每日时长是离散数据；空白日期不以折线连接，也不生成虚构的播放趋势。
                    let dateAxis = text("日期", "Date")
                    let durationAxis = text("时长", "Duration")
                    let minutes = point.seconds / 60
                    BarMark(x: .value(dateAxis, point.date, unit: .day),
                            y: .value(durationAxis, minutes),
                            width: .ratio(0.56))
                    .cornerRadius(2)
                    .foregroundStyle(PanelStyle.accent.opacity(
                        hovered == nil || hovered?.date == point.date ? 0.72 : 0.22))
                    .accessibilityLabel(dateLabel(point.date))
                    .accessibilityValue(durationText(point.seconds))
                }
                if let hovered {
                    RuleMark(x: .value(text("悬停日期", "Hovered Date"), ListeningStatisticsPeriod.dayCenter(hovered.date, calendar: calendar)))
                        .foregroundStyle(PanelStyle.secondary.opacity(0.35))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                        .accessibilityHidden(true)
                }
            }
            // 悬停只显示图表提示，不改变日期范围或下方统计数据。
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    Color.clear.contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let location):
                                guard let plot = proxy.plotFrame else { presentation.updateHoveredChartDate(nil); return }
                                let frame = geometry[plot]
                                guard frame.contains(location),
                                      let date: Date = proxy.value(atX: location.x - frame.minX) else {
                                    presentation.updateHoveredChartDate(nil); return
                                }
                                let day = calendar.startOfDay(for: date)
                                presentation.updateHoveredChartDate(day >= days[0] && day < end ? day : nil)
                            case .ended:
                                presentation.updateHoveredChartDate(nil)
                            }
                        }
                }
            }
            .chartXScale(domain: range.start...end)
            // 时长不能为负；零刻度贴紧绘图区底边，避免默认留白看起来像负数范围。
            .chartYScale(domain: 0...maximum, range: .plotDimension(startPadding: 0, endPadding: 0))
            .chartXAxis {
                // 刻度落在对应日期的中心，与柱形和选中虚线使用同一坐标。
                AxisMarks(values: ListeningStatisticsPeriod.axisDates(for: days, calendar: calendar)) { value in
                    AxisValueLabel(centered: false, anchor: .top, collisionResolution: .disabled, offsetsMarks: false) {
                        if let date = value.as(Date.self) {
                            Text(date.formatted(Date.FormatStyle().month(.defaultDigits).day().locale(displayLocale)))
                                .font(.system(size: 10))
                                .foregroundStyle(PanelStyle.secondary)
                        }
                    }
                }
            }
            .chartYAxis {
                // 明确给出三条刻度，避免空数据时出现两次“0 分”。
                AxisMarks(position: .trailing, values: [0, maximum / 2, maximum]) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                        .foregroundStyle(PanelStyle.line.opacity(0.7))
                    AxisValueLabel {
                        if let minutes = value.as(Double.self) {
                            Text(durationText(minutes * 60))
                                .font(.system(size: 10))
                                .foregroundStyle(PanelStyle.secondary)
                        }
                    }
                }
            }
            .chartPlotStyle { $0.padding(.top, 4) }
            .frame(height: compact ? 136 : 156)
            .overlay {
                if points.allSatisfy({ $0.seconds == 0 }) {
                    Text(text("暂无聆听记录", "No listening records"))
                        .font(PanelStyle.bodyFont)
                        .foregroundStyle(PanelStyle.secondary)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(PanelStyle.canvas)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    /// 只选中一天时按本地时间拆成 24 个小时，避免一根柱子掩盖当天的使用分布。
    private var hourlyChart: some View {
        let points = hourlyPoints
        let maximum = hourlyChartMaximum(points)
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(text("每小时聆听", "Hourly Listening"))
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(dateLabel(days[0]))
                    .font(PanelStyle.captionFont)
                    .foregroundStyle(PanelStyle.secondary)
            }
            Chart {
                ForEach(points, id: \.hour) { point in
                    BarMark(x: .value(text("小时", "Hour"), point.hour),
                            y: .value(text("分钟", "Minutes"), point.minutes),
                            width: .ratio(0.72))
                        .cornerRadius(2)
                        .foregroundStyle(PanelStyle.accent.opacity(point.minutes > 0 ? 0.72 : 0.18))
                        .accessibilityLabel("\(point.hour):00–\(point.hour + 1):00")
                        .accessibilityValue(durationText(point.minutes * 60))
                }
            }
            .chartXScale(domain: 0...23)
            .chartYScale(domain: 0...maximum, range: .plotDimension(startPadding: 0, endPadding: 0))
            .chartXAxis {
                AxisMarks(values: Array(stride(from: 0, through: 23, by: 3))) { value in
                    AxisValueLabel {
                        if let hour = value.as(Int.self) {
                            Text("\(hour)").font(.system(size: 10))
                                .foregroundStyle(PanelStyle.secondary)
                        }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .trailing, values: [0, maximum / 2, maximum]) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                        .foregroundStyle(PanelStyle.line.opacity(0.7))
                    AxisValueLabel {
                        if let minutes = value.as(Double.self) {
                            Text(durationText(minutes * 60))
                                .font(.system(size: 10))
                                .foregroundStyle(PanelStyle.secondary)
                        }
                    }
                }
            }
            .chartPlotStyle { $0.padding(.top, 4) }
            .frame(height: compact ? 136 : 156)
            .overlay {
                if points.allSatisfy({ $0.minutes == 0 }) {
                    Text(text("暂无聆听记录", "No listening records"))
                        .font(PanelStyle.bodyFont)
                        .foregroundStyle(PanelStyle.secondary)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(PanelStyle.canvas)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private var hourlyPoints: [(hour: Int, minutes: Double)] {
        let weekday = (calendar.component(.weekday, from: days[0]) + 5) % 7
        return (0..<24).map { (hour: $0, minutes: summary.heatmap[weekday][$0]) }
    }

    private func hourlyChartMaximum(_ points: [(hour: Int, minutes: Double)]) -> Double {
        let peak = points.reduce(0) { max($0, $1.minutes) }
        guard peak > 0 else { return 60 }
        let step: Double = peak <= 60 ? 15 : 60
        return max(30, ceil(peak / step) * step)
    }

    /// 纵轴以完整的 15 分钟或小时进位；空图保留 0、30 分、1 小时三个可区分的刻度。
    private func chartMaximum(_ points: [ListeningDayPoint]) -> Double {
        let peak = points.reduce(0) { max($0, $1.seconds / 60) }
        guard peak > 0 else { return 60 }
        let step: Double = peak <= 60 ? 15 : 60
        return max(30, ceil(peak / step) * step)
    }

    private var deviceRanking: some View {
        ranking(title: text("输出设备", "Output Devices"), emptyText: text("暂无设备记录", "No device records"),
                rows: summary.devices.map { ListeningRankingItem(id: $0.id, title: $0.name,
                                                         seconds: $0.seconds, icon: .device(deviceSymbol($0.kind))) },
                expanded: $presentation.allDevices)
    }

    private var applicationRanking: some View {
        ranking(title: text("应用", "Apps"), emptyText: text("暂无应用记录", "No app records"),
                rows: summary.applications.map { ListeningRankingItem(id: $0.id, title: $0.name,
                                                              seconds: $0.seconds, icon: .application($0.id)) },
                expanded: $presentation.allApplications)
    }

    private func ranking(title: String, emptyText: String, rows: [ListeningRankingItem],
                         expanded: Binding<Bool>) -> some View {
        // 排行总时长只求一次，展开后也不需要每行重复遍历。
        let denominator = rows.reduce(0) { $0 + $1.seconds }
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(title).font(.system(size: 13, weight: .semibold))
                Spacer()
                Text("\(rows.count)").font(PanelStyle.captionFont).foregroundStyle(PanelStyle.secondary)
            }
            .padding(.bottom, 12)
            if rows.isEmpty {
                Text(emptyText)
                    .font(PanelStyle.bodyFont).foregroundStyle(PanelStyle.secondary)
                    .padding(.vertical, 12)
            }
            ForEach(rows.prefix(expanded.wrappedValue ? rows.count : 5)) { row in
                rankingRow(row, denominator: denominator)
            }
            if rows.count > 5 {
                Button(expanded.wrappedValue ? text("收起", "Show Less") : text("查看全部 \(rows.count) 项", "Show All \(rows.count)")) {
                    expanded.wrappedValue.toggle()
                }
                .buttonStyle(.plain)
                .font(PanelStyle.captionFont)
                .foregroundStyle(PanelStyle.secondary)
                .padding(.top, 10)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func rankingRow(_ row: ListeningRankingItem, denominator: Double) -> some View {
        let share = denominator > 0 ? row.seconds / denominator : 0
        let selectedScope: ListeningStatisticsScope = row.icon.isDevice ? .device(row.id) : .application(row.id)
        let hovered = presentation.hoveredRanking == selectedScope
        return Button {
            presentation.detail = ListeningStatisticsDetail(scope: selectedScope, title: row.title, icon: row.icon)
            presentation.hoveredRanking = nil
        } label: {
        HStack(alignment: .top, spacing: 10) {
            ListeningRankingIconView(icon: row.icon, highlighted: hovered)
                .frame(width: 18, height: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(row.title)
                        .font(PanelStyle.bodyFont)
                        .foregroundStyle(PanelStyle.ink)
                        .lineLimit(1)
                        .help(row.title)
                    Spacer(minLength: 0)
                    Text(durationText(row.seconds))
                        .font(PanelStyle.captionFont)
                        .foregroundStyle(hovered ? PanelStyle.ink : PanelStyle.secondary)
                        .monospacedDigit()
                        .fixedSize()
                    // 轻量提示这一行可进入设备或应用详情。
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(hovered ? PanelStyle.ink : PanelStyle.secondary.opacity(0.7))
                        .accessibilityHidden(true)
                }
                // 细线只表达所选范围内的时长占比，不给整行铺装饰底板。
                GeometryReader { proxy in
                    Rectangle().fill(PanelStyle.line.opacity(0.45))
                    Rectangle().fill(PanelStyle.accent.opacity(0.5))
                        .frame(width: proxy.size.width * min(share, 1))
                }
                .frame(height: 2)
                .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 9)
        .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // 每行各自响应悬停，鼠标移出后恢复默认颜色，不改变布局。
        .onHover { hovering in
            if hovering { presentation.hoveredRanking = selectedScope }
            else if presentation.hoveredRanking == selectedScope { presentation.hoveredRanking = nil }
        }
        .help(text("\(row.title) · \(durationText(row.seconds)) · 排行总时长的 \(Int((share * 100).rounded()))%", "\(row.title) · \(durationText(row.seconds)) · \(Int((share * 100).rounded()))% of listed time"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text("\(row.title)，\(durationText(row.seconds))，占排行总时长 \(Int((share * 100).rounded()))%", "\(row.title), \(durationText(row.seconds)), \(Int((share * 100).rounded()))% of listed time"))
    }

    private var timeHeatmap: some View {
        let values = summary.heatmap
        let peak = values.flatMap { $0 }.max()!
        let weekdays = english ? ["M", "T", "W", "T", "F", "S", "S"] : ["一", "二", "三", "四", "五", "六", "日"]
        let weekdayNames = english ? ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"] : ["周一", "周二", "周三", "周四", "周五", "周六", "周日"]
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 5) {
                Text(text("使用时段", "Listening Hours")).font(.system(size: 13, weight: .semibold))
                Spacer()
                if let cell = presentation.hoveredHeatmapCell {
                    // 悬停时立即显示完整时段和累计时长，避免依赖系统延迟提示。
                    Text("\(weekdayNames[cell.day]) \(cell.hour):00–\(cell.hour + 1):00 · \(durationText(values[cell.day][cell.hour] * 60))")
                        .font(PanelStyle.captionFont)
                        .foregroundStyle(PanelStyle.secondary)
                        .lineLimit(1)
                        .monospacedDigit()
                } else {
                    Text(text("少", "Less")).font(.system(size: 10)).foregroundStyle(PanelStyle.secondary)
                    ForEach(0..<4) { level in
                        RoundedRectangle(cornerRadius: 2)
                            .fill(heatColor(Double(level), peak: 3))
                            .frame(width: 9, height: 9)
                    }
                    Text(text("多", "More")).font(.system(size: 10)).foregroundStyle(PanelStyle.secondary)
                }
            }
            VStack(spacing: 4) {
                ForEach(0..<7, id: \.self) { day in
                    // 星期标签与格子放在同一行，底部小时轴不再使星期整体错位。
                    HStack(spacing: 4) {
                        Text(weekdays[day])
                            .font(.system(size: 10))
                            .foregroundStyle(PanelStyle.secondary)
                            .frame(width: 18)
                        ForEach(0..<24, id: \.self) { hour in
                            let label = "\(weekdayNames[day]) \(hour):00–\(hour + 1):00 · \(durationText(values[day][hour] * 60))"
                            let hovered = presentation.hoveredHeatmapCell == HeatmapCell(day: day, hour: hour)
                            RoundedRectangle(cornerRadius: hovered ? 3 : 2)
                                .fill(heatColor(values[day][hour], peak: peak))
                                .frame(maxWidth: .infinity)
                                // 固定布局高度；悬停只做视觉缩放，避免撑开整行和下方刻度。
                                .frame(height: 11)
                                .shadow(color: hovered ? .black.opacity(0.18) : .clear,
                                        radius: hovered ? 3 : 0, y: hovered ? 2 : 0)
                                .scaleEffect(hovered ? 1.08 : 1, anchor: .center)
                                .zIndex(hovered ? 2 : 0)
                                .contentShape(Rectangle())
                                .onHover { hovering in
                                    let cell = HeatmapCell(day: day, hour: hour)
                                    if hovering { presentation.hoveredHeatmapCell = cell }
                                    else if presentation.hoveredHeatmapCell == cell { presentation.hoveredHeatmapCell = nil }
                                }
                                .help(label)
                                .accessibilityLabel(label)
                                .animation(PanelStyle.animation(reduceMotion: reduceMotion), value: hovered)
                        }
                    }
                }
                HStack(spacing: 4) {
                    Color.clear.frame(width: 18, height: 1).accessibilityHidden(true)
                    ForEach(0..<24, id: \.self) { hour in
                        // 标签叠在等宽格子上，双位小时不会把窄面板的列撑开或折成两行。
                        Color.clear
                            .frame(maxWidth: .infinity)
                            .frame(height: 12)
                            .overlay {
                                if hour % (compact ? 6 : 3) == 0 {
                                    Text("\(hour)")
                                        .font(.system(size: 9))
                                        .foregroundStyle(PanelStyle.secondary)
                                        .fixedSize()
                                }
                            }
                    }
                }
                .padding(.top, 2)
            }
        }
    }

    /// 无记录的时段使用中性灰；有记录的格子按所选范围内的最大值归一化。
    private func heatColor(_ value: Double, peak: Double) -> Color {
        guard value > 0, peak > 0 else { return PanelStyle.line.opacity(0.5) }
        return PanelStyle.accent.opacity(0.18 + min(value / peak, 1) * 0.65)
    }

    private var sessionStatistics: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 会话明细始终展开，标题与“使用时段”使用同一字号和颜色。
            Text(text("会话明细", "Session Details"))
                .font(.system(size: 13, weight: .semibold))
                .help(text("会话根据音频活跃采样及时间间隔估算，历史记录精度为 15 分钟。", "Sessions are estimated from audio activity; historical records use 15-minute intervals."))

            let durations = summary.sessionDurations
            VStack(spacing: 12) {
                sessionRow(text("使用次数", "Sessions"), value: english ? "\(durations.count)" : "\(durations.count) 次")
                sessionRow(text("平均每次", "Average Session"), value: durationText(
                    durations.isEmpty ? 0 : durations.reduce(0, +) / Double(durations.count)))
                sessionRow(text("最长一次", "Longest Session"), value: durationText(durations.max() ?? 0))
                if let busiest = summary.dailyTotals.max(by: {
                    // 同时长时与原来的按日顺序一致，展示较早的一天。
                    $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value
                }), busiest.value > 0 {
                    sessionRow(text("听得最多的一天", "Most Active Day"), value: "\(dateLabel(busiest.key)) · \(durationText(busiest.value))")
                }
                if let hour = busiestHour {
                    sessionRow(text("最常用时段", "Most Active Hour"), value: "\(hour):00–\(hour + 1):00")
                }
                if compact { sessionRow(text("活跃天数", "Active Days"), value: english ? "\(activeDays) \(activeDays == 1 ? "day" : "days")" : "\(activeDays) 天") }
            }
            .padding(.top, 14).padding(.bottom, 4)
        }
    }

    private var busiestHour: Int? {
        let heat = summary.heatmap
        let totals = (0..<24).map { hour in heat.reduce(0) { $0 + $1[hour] } }
        guard let hour = totals.indices.max(by: { totals[$0] < totals[$1] }), totals[hour] > 0 else { return nil }
        return hour
    }

    private func sessionRow(_ title: String, value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(PanelStyle.secondary)
            Spacer()
            Text(value).monospacedDigit()
        }
        .font(PanelStyle.bodyFont)
    }

    /// 数字与单位共享基线；整小时不追加“0 分钟”，不足一分钟明确显示。
    private func durationValue(_ seconds: Double, size: CGFloat) -> some View {
        let minutes = Int(seconds / 60)
        return HStack(alignment: .firstTextBaseline, spacing: 7) {
            if minutes >= 60 { countValue(minutes / 60, unit: "小时", size: size) }
            if minutes % 60 != 0 || minutes < 60 {
                countValue(minutes % 60, unit: "分钟", size: size, lessThanOne: seconds > 0 && minutes == 0)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(durationText(seconds))
    }

    private func countValue(_ value: Int, unit: String, size: CGFloat, lessThanOne: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(lessThanOne ? "<1" : "\(value)")
                .font(.system(size: size, weight: .medium)).monospacedDigit()
            Text(english ? (unit == "小时" ? (value == 1 ? "hr" : "hrs") : (unit == "分钟" ? "min" : unit)) : unit).font(PanelStyle.captionFont).foregroundStyle(PanelStyle.secondary)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func durationText(_ seconds: Double) -> String {
        let minutes = Int(seconds / 60)
        if english {
            if seconds > 0, minutes == 0 { return "<1 min" }
            if minutes < 60 { return "\(minutes) min" }
            if minutes % 60 == 0 { return "\(minutes / 60) hr" }
            return "\(minutes / 60) hr \(minutes % 60) min"
        }
        if seconds > 0, minutes == 0 { return "不足 1 分钟" }
        if minutes < 60 { return "\(minutes) 分" }
        if minutes % 60 == 0 { return "\(minutes / 60) 小时" }
        return "\(minutes / 60) 小时 \(minutes % 60) 分"
    }

    private func dateLabel(_ date: Date) -> String {
        date.formatted(Date.FormatStyle().month().day().locale(displayLocale))
    }

    private func deviceSymbol(_ kind: ListeningDeviceKind) -> String {
        switch kind {
        case .headphones: return "headphones"
        case .builtInSpeaker: return "laptopcomputer"
        case .externalSpeaker: return "hifispeaker"
        case .display: return "display"
        case .other: return "speaker.wave.2"
        }
    }
}

/// 交互状态随视图实例保存；与音频采样、持久化记录保持独立。
@MainActor
@Observable
final class ListeningStatisticsPresentation {
    private(set) var period: ListeningStatisticsPeriod = .week
    var hoveredChartDate: Date?
    private var appliedCustomRange: ClosedRange<Date>?

    var compact = false
    var allDevices = false
    var allApplications = false
    var hoveredHeatmapCell: HeatmapCell?
    var hoveredBack = false
    var hoveredRanking: ListeningStatisticsScope?
    fileprivate var detail: ListeningStatisticsDetail?

    var customRange: ClosedRange<Date>? { appliedCustomRange }

    func applyCustomRange(_ dates: ClosedRange<Date>, now: Date, calendar: Calendar) {
        let range = ListeningDateRange(start: dates.lowerBound, end: dates.upperBound, now: now, calendar: calendar)
        appliedCustomRange = range.start...range.end
        // 再次应用自定义范围也必须清除旧的选中日。
        resetRangeSelection()
        period = .custom
    }

    func updateHoveredChartDate(_ date: Date?) {
        // 连续悬停事件可能还在同一根柱子内，不必重复发布同一个日期。
        guard hoveredChartDate != date else { return }
        hoveredChartDate = date
    }

    private func resetRangeSelection() {
        hoveredChartDate = nil
        hoveredHeatmapCell = nil
        allDevices = false
        allApplications = false
    }

    var detailTitle: String? { detail?.title }

    /// 返回总览同时清理详情的选择和悬停状态。
    func returnToOverview() {
        detail = nil
        hoveredChartDate = nil
        hoveredBack = false
        hoveredRanking = nil
    }

    /// 切换范围时同步清除旧图表选中日和列表展开状态，避免显示上个范围的明细。
    func selectPeriod(_ value: ListeningStatisticsPeriod) {
        guard value != period else { return }
        resetRangeSelection()
        period = value
    }
}

private struct ListeningDayPoint: Identifiable {
    let date: Date
    let seconds: Double
    var id: Date { date }
}

private struct ListeningRankingItem: Identifiable {
    let id: String
    let title: String
    let seconds: Double
    let icon: ListeningRankingIcon
}

private struct ListeningStatisticsDetail {
    let scope: ListeningStatisticsScope
    let title: String
    let icon: ListeningRankingIcon
}

private struct ListeningRankingIconView: View {
    let icon: ListeningRankingIcon
    var highlighted = false

    var body: some View {
        switch icon {
        case .device(let symbol):
            Image(systemName: symbol)
                .font(.system(size: 14))
                .foregroundStyle(highlighted ? PanelStyle.ink : PanelStyle.secondary)
        case .application(let identity):
            // 保留应用原始彩色图标；无对应应用包时只保留对齐位置。
            if let image = ApplicationIconCache.icon(forApplicationIdentity: identity) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
            }
        }
    }
}

private enum ListeningRankingIcon {
    case device(String)
    case application(String)
    var isDevice: Bool {
        if case .device = self { return true }
        return false
    }
}

/// 热力图悬停状态只记录行列，显示内容始终来自当前统计数据。
struct HeatmapCell: Equatable {
    let day: Int
    let hour: Int
}
