import SwiftUI
import WidgetKit

struct PeriodEntry: TimelineEntry {
    let date: Date
    let shown: Date // A date inside the displayed week or month.
    let snapshot: WeekSnapshot?
}

/// One provider for both widgets; they differ only in which navigation state they read.
struct PeriodProvider: TimelineProvider {
    let period: WidgetPeriod

    func placeholder(in context: Context) -> PeriodEntry {
        PeriodEntry(date: .now, shown: .now, snapshot: .preview(at: .now))
    }

    func getSnapshot(in context: Context, completion: @escaping (PeriodEntry) -> Void) {
        let now = Date()
        if context.isPreview { return completion(PeriodEntry(date: now, shown: now, snapshot: .preview(at: now))) }
        currentSnapshot(at: now) { snapshot in
            completion(PeriodEntry(date: now, shown: PeriodNavigation.load(period)?.shown(at: now) ?? now, snapshot: snapshot))
        }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<PeriodEntry>) -> Void) {
        let now = Date()
        currentSnapshot(at: now) { snapshot in
            let navigation = PeriodNavigation.load(period)
            let entries = WeekDates.timelineDates(
                from: now, calendar: WeekDates.calendar, navigation: navigation, snapshot: snapshot,
                period: period, compact: context.family == .systemMedium, widgetHeight: context.displaySize.height
            )
                .map { PeriodEntry(date: $0, shown: navigation?.shown(at: $0) ?? $0, snapshot: snapshot) }
            completion(Timeline(entries: entries, policy: .after(now.addingTimeInterval(WeekDates.reloadInterval))))
        }
    }

    /// The Mac app publishes the snapshot into the App Group; the iOS widgets
    /// build it from EventKit themselves (ItsycalMobileWidgets/WidgetEventSource.swift).
    private func currentSnapshot(at now: Date, _ completion: @escaping (WeekSnapshot?) -> Void) {
        #if os(iOS)
        Task { completion(await WeekSnapshot.fromEventKit(now: now)) }
        #else
        completion(WeekSnapshot.load())
        #endif
    }
}

private struct WeekWidgetContent: View {
    let entry: PeriodEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        WeekView(date: entry.date, shown: entry.shown, snapshot: entry.snapshot, compact: family == .systemMedium)
    }
}

struct ItsycalWeekWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetPeriod.week.kind, provider: PeriodProvider(period: .week)) { entry in
            WeekWidgetContent(entry: entry)
                .privacySensitive()
                .containerBackground(.background, for: .widget)
        }
        .configurationDisplayName("本周日程")
        .description("按设置的一周起始日，一眼查看每天的安排，可切换到下周。")
        .supportedFamilies([.systemMedium, .systemExtraLarge])
        .contentMarginsDisabled()
    }
}

struct ItsycalMonthWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetPeriod.month.kind, provider: PeriodProvider(period: .month)) { entry in
            MonthView(date: entry.date, shown: entry.shown, snapshot: entry.snapshot)
                .privacySensitive()
                .containerBackground(.background, for: .widget)
        }
        .configurationDisplayName("本月日程")
        .description("整月日历与每天的安排，可切换到下月。")
        .supportedFamilies(Self.families)
        .contentMarginsDisabled()
    }

    /// iPhone has no extra-large widgets, so on iOS the month also comes in large.
    private static var families: [WidgetFamily] {
        #if os(iOS)
        return [.systemLarge, .systemExtraLarge]
        #else
        return [.systemExtraLarge]
        #endif
    }
}

@main
struct ItsycalWidgets: WidgetBundle {
    var body: some Widget {
        ItsycalWeekWidget()
        ItsycalMonthWidget()
    }
}
