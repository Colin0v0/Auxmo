import SwiftUI

/// 弹窗显隐也只由日期控件管理，打开或关闭都不会刷新详情正文。
struct ListeningStatisticsPeriodPicker: View {
    @Environment(\.appLanguage) private var language
    @StatisticsViewState private var showsDatePicker = false
    let period: ListeningStatisticsPeriod
    let range: ListeningDateRange
    let displayStart: Date
    let displayEnd: Date
    let now: Date
    let calendar: Calendar
    let compact: Bool
    let onSelect: (ListeningStatisticsPeriod) -> Void
    let onApply: (ClosedRange<Date>) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 日期标签单独放一行，窄窗口中也不会挤压范围按钮。
            Text("\(rangeDateLabel(displayStart)) – \(rangeDateLabel(displayEnd))")
                .font(PanelStyle.bodyFont).foregroundStyle(PanelStyle.secondary)
            HStack(spacing: 4) {
                ForEach(ListeningStatisticsPeriod.allCases) { item in
                    if item == .custom {
                        periodButton(item) { showsDatePicker = true }
                            .popover(isPresented: $showsDatePicker) {
                                CustomStatisticsDatePicker(range: range, now: now, calendar: calendar,
                                    onApply: { dates in
                                        showsDatePicker = false
                                        onApply(dates)
                                    }, onCancel: { showsDatePicker = false })
                            }
                    } else {
                        periodButton(item) { onSelect(item) }
                    }
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func periodButton(_ item: ListeningStatisticsPeriod, action: @escaping () -> Void) -> some View {
        let selected = period == item
        return Button(action: action) {
            Text(language == .english ? item.englishTitle : item.title)
                .font(PanelStyle.bodyFont)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity)
                .frame(height: 27)
                .contentShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(PanelTabButtonStyle(selected: selected))
        .background {
            if selected {
                RoundedRectangle(cornerRadius: 9)
                    .fill(PanelStyle.tabSelection)
                    .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(PanelStyle.line, lineWidth: 1) }
                    .shadow(color: PanelStyle.ink.opacity(0.06), radius: 1, y: 1)
            }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func rangeDateLabel(_ date: Date) -> String {
        let locale = Locale(identifier: language == .english ? "en_US" : "zh_CN")
        let style = Date.FormatStyle().locale(locale)
        if calendar.component(.year, from: displayStart) != calendar.component(.year, from: displayEnd) {
            return date.formatted(style.year().month(.defaultDigits).day())
        }
        return date.formatted(compact ? style.month(.defaultDigits).day() : style.month().day())
    }
}

/// 日期草稿只属于弹窗，不通知统计页；取消或点到外面会直接丢弃草稿。
struct ListeningDateDraft {
    private(set) var start: Date
    private(set) var end: Date
    private(set) var visibleMonth: Date
    private var selectingEnd = false

    init(range: ListeningDateRange, calendar: Calendar) {
        start = range.start
        end = range.end
        visibleMonth = calendar.dateInterval(of: .month, for: range.start)!.start
    }

    mutating func shiftMonth(by offset: Int, calendar: Calendar) {
        visibleMonth = calendar.date(byAdding: .month, value: offset, to: visibleMonth)!
    }

    mutating func select(_ date: Date, calendar: Calendar) {
        let day = calendar.startOfDay(for: date)
        if selectingEnd {
            // 第二次点击早于起点时交换边界，所选范围始终可以直接应用。
            end = max(start, day)
            start = min(start, day)
        } else {
            start = day
            end = day
        }
        selectingEnd.toggle()
    }
}

private struct CustomStatisticsDatePicker: View {
    @Environment(\.appLanguage) private var language
    @StatisticsViewState private var draft: ListeningDateDraft
    private let calendar: Calendar
    private let now: Date
    private let onApply: (ClosedRange<Date>) -> Void
    private let onCancel: () -> Void
    private var displayLocale: Locale { Locale(identifier: language == .english ? "en_US" : "zh_CN") }

    init(range: ListeningDateRange, now: Date, calendar: Calendar,
         onApply: @escaping (ClosedRange<Date>) -> Void, onCancel: @escaping () -> Void) {
        _draft = State(initialValue: ListeningDateDraft(range: range, calendar: calendar))
        self.now = now
        self.calendar = calendar
        self.onApply = onApply
        self.onCancel = onCancel
    }

    private func text(_ chinese: String, _ english: String) -> String { language == .english ? english : chinese }

    var body: some View {
        let nextMonth = calendar.date(byAdding: .month, value: 1, to: draft.visibleMonth)!
        let minimum = calendar.date(from: DateComponents(year: 2026, month: 1, day: 1))!
        let maximum = calendar.startOfDay(for: now)
        return VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                VStack(spacing: 10) {
                    HStack(spacing: 8) {
                        Button {
                            draft.shiftMonth(by: -1, calendar: calendar)
                        } label: {
                            Image(systemName: "chevron.left")
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(CalendarHoverButtonStyle())
                        .help(text("上个月", "Previous month"))
                        Text(customMonthTitle(draft.visibleMonth))
                            .font(PanelStyle.titleFont)
                            .frame(maxWidth: .infinity)
                        Text(customMonthTitle(nextMonth))
                            .font(PanelStyle.titleFont)
                            .frame(maxWidth: .infinity)
                        Button {
                            draft.shiftMonth(by: 1, calendar: calendar)
                        } label: {
                            Image(systemName: "chevron.right")
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(CalendarHoverButtonStyle())
                        .help(text("下个月", "Next month"))
                    }
                    HStack(alignment: .top, spacing: 20) {
                        CustomStatisticsCalendarMonth(
                            month: draft.visibleMonth,
                            calendar: calendar,
                            minimum: minimum,
                            maximum: maximum,
                            start: draft.start,
                            end: draft.end,
                            onSelect: { draft.select($0, calendar: calendar) })
                        CustomStatisticsCalendarMonth(
                            month: nextMonth,
                            calendar: calendar,
                            minimum: minimum,
                            maximum: maximum,
                            start: draft.start,
                            end: draft.end,
                            onSelect: { draft.select($0, calendar: calendar) })
                    }
                    .padding(.horizontal, 12)
                }
                .padding(14)
            }
            Divider().overlay(PanelStyle.line)
            HStack {
                Button(text("取消", "Cancel"), action: onCancel)
                    .buttonStyle(PanelButtonStyle())
                Spacer()
                Button(text("应用", "Apply")) {
                    onApply(draft.start...draft.end)
                }
                .buttonStyle(PanelButtonStyle(prominent: true))
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .font(PanelStyle.bodyFont)
        // 固定整个弹窗的尺寸，避免悬停导致系统重新测量弹窗并调整锚点位置。
        .frame(width: 540, height: 320, alignment: .top)
        .background(PanelStyle.canvas)
        .environment(\.locale, displayLocale)
    }

    private func customMonthTitle(_ date: Date) -> String {
        date.formatted(Date.FormatStyle().year().month(.wide).locale(displayLocale))
    }
}

/// 双月日期面板：日期选择使用固定 6 行网格，避免切换月份时弹窗尺寸跳动。
private struct CustomStatisticsCalendarMonth: View {
    @Environment(\.appLanguage) private var language
    let month: Date
    let calendar: Calendar
    let minimum: Date
    let maximum: Date
    let start: Date
    let end: Date
    let onSelect: (Date) -> Void

    // 星期始终从周一开始，与下方日期网格的偏移计算保持一致。
    private var weekdays: [String] {
        language == .english ? ["M", "T", "W", "T", "F", "S", "S"] : ["一", "二", "三", "四", "五", "六", "日"]
    }

    var body: some View {
        // 月初和偏移量只求一次，不为 42 个格子分别查询日期区间。
        let interval = calendar.dateInterval(of: .month, for: month)!
        let firstOffset = (calendar.component(.weekday, from: interval.start) + 5) % 7
        let cells = (0..<42).map { calendar.date(byAdding: .day, value: $0 - firstOffset, to: interval.start)! }
        return VStack(spacing: 6) {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(26), spacing: 3), count: 7), spacing: 4) {
                // 英文缩写中 T 和 S 会重复，使用位置作为稳定标识。
                ForEach(Array(weekdays.enumerated()), id: \.offset) { _, weekday in
                    Text(weekday)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(PanelStyle.secondary)
                        .frame(width: 26, height: 18)
                }
                ForEach(cells, id: \.self) { day in
                    let currentMonth = day >= interval.start && day < interval.end
                    let disabled = !currentMonth || day < minimum || day > maximum
                    // 相邻月份的占位日期不重复绘制区间或选中端点。
                    let inRange = currentMonth && day >= start && day <= end
                    let selected = currentMonth && (calendar.isDate(day, inSameDayAs: start) || calendar.isDate(day, inSameDayAs: end))
                    Button { onSelect(day) } label: {
                        Text("\(calendar.component(.day, from: day))")
                            .font(.system(size: 11, weight: selected ? .semibold : .regular))
                            .foregroundStyle(selected ? PanelStyle.prominentInk : (disabled ? PanelStyle.secondary.opacity(0.28) : PanelStyle.ink))
                            .frame(width: 26, height: 26)
                            .background {
                                if selected {
                                    // 起止端点使用应用的深浅自适应反白颜色。
                                    Circle().fill(PanelStyle.prominentFill)
                                } else if inRange {
                                    RoundedRectangle(cornerRadius: 5).fill(PanelStyle.surface)
                                }
                            }
                    }
                    .buttonStyle(CalendarHoverButtonStyle(circular: true, selected: selected))
                    .disabled(disabled)
                }
            }
        }
    }
}

/// 日历按钮只叠加轻微的中性色悬停效果，不改变日期网格布局或选中状态。
private struct CalendarHoverButtonStyle: ButtonStyle {
    var circular = false
    var selected = false

    func makeBody(configuration: Configuration) -> some View {
        CalendarHoverButtonBody(configuration: configuration, circular: circular, selected: selected)
    }

    private struct CalendarHoverButtonBody: View {
        let configuration: ButtonStyle.Configuration
        let circular: Bool
        let selected: Bool
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @StatisticsViewState private var hovered = false

        var body: some View {
            configuration.label
                .background {
                    // 悬停前后保留同一个固定尺寸的背景，避免弹窗重新测量导致跳动；
                    // 背景放在图标和日期文字后面，不会把内容遮住。
                    if circular {
                        Circle().fill(PanelStyle.ink.opacity(isEnabled && !selected && (hovered || configuration.isPressed) ? 0.08 : 0))
                    } else {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(PanelStyle.controlHover.opacity(isEnabled && (hovered || configuration.isPressed) ? 1 : 0))
                    }
                }
                .onHover { hovered = $0 }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
        }
    }
}
