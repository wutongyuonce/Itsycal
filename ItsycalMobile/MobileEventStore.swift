import Combine
import EventKit
import Foundation
import SwiftUI
import WidgetKit

/// Identifies one item in the store: an event occurrence (by identifier and
/// start) or a reminder. Only refs without an identifier may match by title.
struct MobileItemRef: Equatable {
    let kind: AIProposedKind
    let id: String
    let start: Date
    let title: String
}

extension MobileAgendaItem {
    var ref: MobileItemRef { MobileItemRef(kind: kind, id: targetIdentifier, start: startDate, title: title) }
}

@MainActor
final class MobileEventStore: ObservableObject {
    struct CalendarSourceEntry: Identifiable, Equatable {
        let id: String
        let title: String
        let sourceTitle: String
        let allowsEvents: Bool
        let allowsReminders: Bool
        let allowsModifications: Bool
        let colorRGB: [Double]
        var isSelected: Bool
    }

    /// An item's current values for the editor, plus what the editor must know about it.
    struct EditableItem {
        var draft: AIProposedItem
        let isRecurring: Bool
        /// A recurrence the simple repeat picker can't represent; it is kept as is.
        let hasCustomRepeat: Bool
        let baseline: NativeSnapshot
    }

    /// Detached native values, shared by conflict checks and undo. AI drafts omit
    /// fields such as completion, custom rules and location/absolute alarms.
    struct NativeSnapshot: Equatable {
        let kind: AIProposedKind
        let calendarID: String
        let title: String?
        let location: String?
        let url: URL?
        let notes: String?
        let start: Date?
        let end: Date?
        let allDay: Bool
        let timeZone: TimeZone?
        let structuredLocation: EKStructuredLocation?
        let availability: EKEventAvailability
        let due: DateComponents?
        let dueDate: Date?
        let reminderStart: DateComponents?
        let completed: Bool
        let completionDate: Date?
        let priority: Int
        var rules: [EKRecurrenceRule]
        let alarms: [EKAlarm]

        init(_ object: EKCalendarItem) {
            let event = object as? EKEvent
            let reminder = object as? EKReminder
            kind = event == nil ? .reminder : .event
            calendarID = object.calendar.calendarIdentifier
            title = object.title
            location = object.location
            url = object.url
            notes = object.notes
            start = event?.startDate
            end = event?.endDate
            allDay = event?.isAllDay ?? false
            timeZone = event?.timeZone
            structuredLocation = event?.structuredLocation?.copy() as? EKStructuredLocation
            availability = event?.availability ?? .notSupported
            due = reminder?.dueDateComponents
            dueDate = reminder?.dueDateAndHasTime?.date
            reminderStart = reminder?.startDateComponents
            completed = reminder?.isCompleted ?? false
            completionDate = reminder?.completionDate
            priority = reminder?.priority ?? 0
            rules = (object.recurrenceRules ?? []).map { $0.copy() as! EKRecurrenceRule }
            alarms = (object.alarms ?? []).map(Self.copyAlarm)
        }

        private static func copyAlarm(_ alarm: EKAlarm) -> EKAlarm {
            let copy = alarm.copy() as! EKAlarm
            copy.structuredLocation = alarm.structuredLocation?.copy() as? EKStructuredLocation
            copy.proximity = alarm.proximity
            #if os(macOS)
            if let email = alarm.emailAddress { copy.emailAddress = email }
            else if let sound = alarm.soundName { copy.soundName = sound }
            #endif
            return copy
        }

        private static func value(_ value: Any?) -> Any { value ?? NSNull() }
        private static func locationValues(_ location: EKStructuredLocation?) -> NSArray {
            [value(location?.title), value(location?.geoLocation?.coordinate.latitude), value(location?.geoLocation?.coordinate.longitude), value(location?.radius)] as NSArray
        }
        private static func ruleValues(_ rule: EKRecurrenceRule) -> NSArray {
            [rule.calendarIdentifier, rule.frequency.rawValue, rule.interval, rule.firstDayOfTheWeek,
             value(rule.daysOfTheWeek?.map { [$0.dayOfTheWeek.rawValue, $0.weekNumber] }),
             value(rule.daysOfTheMonth), value(rule.monthsOfTheYear), value(rule.weeksOfTheYear),
             value(rule.daysOfTheYear), value(rule.setPositions), value(rule.recurrenceEnd?.endDate),
             rule.recurrenceEnd?.occurrenceCount ?? 0] as NSArray
        }
        private static func alarmValues(_ alarm: EKAlarm) -> NSArray {
            var values: [Any] = [value(alarm.absoluteDate), alarm.absoluteDate != nil ? 0 : alarm.relativeOffset, alarm.proximity.rawValue, locationValues(alarm.structuredLocation)]
            #if os(macOS)
            values += [value(alarm.emailAddress), value(alarm.soundName)]
            #endif
            return values as NSArray
        }
        static func == (a: Self, b: Self) -> Bool {
            a.kind == b.kind && a.calendarID == b.calendarID && a.title == b.title && a.location == b.location && a.url == b.url && a.notes == b.notes &&
            a.start == b.start && a.end == b.end && a.allDay == b.allDay && a.timeZone == b.timeZone && a.availability == b.availability &&
            locationValues(a.structuredLocation).isEqual(locationValues(b.structuredLocation)) && a.due == b.due && a.reminderStart == b.reminderStart &&
            a.completed == b.completed && a.completionDate == b.completionDate && a.priority == b.priority &&
            NSCountedSet(array: a.rules.map(ruleValues)).isEqual(NSCountedSet(array: b.rules.map(ruleValues))) &&
            NSCountedSet(array: a.alarms.map(alarmValues)).isEqual(NSCountedSet(array: b.alarms.map(alarmValues)))
        }

        func restore(_ object: EKCalendarItem, calendar: EKCalendar) {
            object.calendar = calendar
            object.title = title
            if (object.location ?? "") != (location ?? "") { object.location = location }
            object.url = url
            object.notes = notes
            if !NSCountedSet(array: (object.recurrenceRules ?? []).map(Self.ruleValues)).isEqual(NSCountedSet(array: rules.map(Self.ruleValues))) {
                object.recurrenceRules = rules.map { $0.copy() as! EKRecurrenceRule }
            }
            if !NSCountedSet(array: (object.alarms ?? []).map(Self.alarmValues)).isEqual(NSCountedSet(array: alarms.map(Self.alarmValues))) {
                object.alarms = alarms.map(Self.copyAlarm)
            }
            if let event = object as? EKEvent {
                event.isAllDay = allDay
                event.startDate = start
                event.endDate = end
                event.timeZone = timeZone
                if !Self.locationValues(event.structuredLocation).isEqual(Self.locationValues(structuredLocation)) {
                    event.structuredLocation = structuredLocation?.copy() as? EKStructuredLocation
                }
                if availability != .notSupported { event.availability = availability }
            } else if let reminder = object as? EKReminder {
                reminder.dueDateComponents = due
                reminder.startDateComponents = reminderStart
                reminder.priority = priority
                if reminder.isCompleted != completed { reminder.isCompleted = completed }
                if let completionDate { reminder.completionDate = completionDate }
            }
        }
    }

    @Published private(set) var calendarAuthorized = false
    @Published private(set) var remindersAuthorized = false
    @Published var calendars: [CalendarSourceEntry] = []
    @Published private(set) var visibleMonth = Date()
    @Published private(set) var selectedDate = Date()
    @Published var weekStartDOW: Int {
        didSet {
            defaults.set(weekStartDOW, forKey: "WeekStartDOW")
            reloadVisibleRange()
        }
    }
    @Published var agendaDays: Int {
        didSet {
            extraAgendaDays = 0
            defaults.set(agendaDays, forKey: "MobileAgendaDays")
            reloadVisibleRange()
        }
    }
    /// Extra days revealed by tapping the bottom "Expand" button in the agenda;
    /// resets whenever the user selects a date or changes months.
    @Published private(set) var extraAgendaDays = 0
    var totalAgendaDays: Int { max(1, agendaDays) + extraAgendaDays }
    var lookaheadHorizonDays: Int { max(MobileCalendarCore.agendaLookaheadDays, totalAgendaDays + 30) }
    @Published var showWeeks: Bool {
        didSet { defaults.set(showWeeks, forKey: "ShowWeeks") }
    }
    @Published var showCompletedReminders: Bool {
        didSet {
            defaults.set(showCompletedReminders, forKey: "ShowCompletedReminders")
            reloadVisibleRange()
        }
    }
    @Published private(set) var itemsByDay: [Date: [MobileAgendaItem]] = [:]
    @Published private(set) var overdueReminders: [MobileAgendaItem] = []
    @Published private(set) var topUndoSummary: String?
    var canUndo: Bool { topUndoSummary != nil }
    /// A failed write the user didn't start from a form (undo, swipe delete), shown as an alert.
    @Published var lastError: String?

    private final class UndoTarget {
        var ref: MobileItemRef
        var expected: NativeSnapshot
        init(_ ref: MobileItemRef, _ expected: NativeSnapshot) {
            self.ref = ref
            self.expected = expected
        }
    }
    private enum UndoChange {
        case remove(UndoTarget, future: Bool)
        case recreate(MobileItemRef, NativeSnapshot)
        case replace(UndoTarget, NativeSnapshot, EKSpan)
        case advancedReminder(UndoTarget, NativeSnapshot, Date)

        var target: UndoTarget? {
            switch self {
            case .remove(let target, _), .replace(let target, _, _), .advancedReminder(let target, _, _): return target
            case .recreate: return nil
            }
        }
    }
    private struct UndoEntry {
        let summary: String
        let changes: [UndoChange]
    }
    private final class ReminderFetch {
        let id = UUID()
        let continuation: CheckedContinuation<[EKReminder], Error>
        var token: Any?
        init(_ continuation: CheckedContinuation<[EKReminder], Error>) { self.continuation = continuation }
    }

    private let store: EKEventStore
    private let defaults: UserDefaults
    private let authorizationStatus: (EKEntityType) -> EKAuthorizationStatus
    private let makeItem: (AIProposedKind, EKEventStore) -> EKCalendarItem
    private let observeChanges: Bool
    private let selectedCalendarsKey = "SelectedCalendars"
    private var undoStack: [UndoEntry] = [] {
        didSet { topUndoSummary = undoStack.last?.summary }
    }
    private var isPerformingUndo = false
    private var observers: [NSObjectProtocol] = []
    private var reminderFetch: ReminderFetch?
    /// Bumped before cancelling, so resumed obsolete tasks cannot start another stage.
    private var reloadGeneration = 0

    init(store: EKEventStore = EKEventStore(), defaults: UserDefaults = .standard, observeChanges: Bool = true,
         authorizationStatus: @escaping (EKEntityType) -> EKAuthorizationStatus = EKEventStore.authorizationStatus(for:),
         makeItem: @escaping (AIProposedKind, EKEventStore) -> EKCalendarItem = { kind, store in
             kind == .event ? EKEvent(eventStore: store) : EKReminder(eventStore: store)
         }) {
        self.store = store
        self.defaults = defaults
        self.observeChanges = observeChanges
        self.authorizationStatus = authorizationStatus
        self.makeItem = makeItem
        let savedDOW = defaults.object(forKey: "WeekStartDOW") as? Int
        self.weekStartDOW = savedDOW ?? max(0, min(6, Calendar.current.firstWeekday - 1))
        self.agendaDays = (defaults.object(forKey: "MobileAgendaDays") as? Int) ?? 7
        self.showWeeks = defaults.bool(forKey: "ShowWeeks")
        self.showCompletedReminders = defaults.bool(forKey: "ShowCompletedReminders")
        refreshAuthorizationStatus()
        guard observeChanges else { return }
        for name in [Notification.Name.EKEventStoreChanged, .NSCalendarDayChanged, .NSSystemTimeZoneDidChange] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: name == .EKEventStoreChanged ? store : nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.reloadAll() }
            })
        }
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        if let request = reminderFetch {
            if let token = request.token { store.cancelFetchRequest(token) }
            request.continuation.resume(throwing: CancellationError())
        }
    }

    // MARK: - Access

    func refreshAuthorizationStatus() {
        calendarAuthorized = authorizationStatus(.event) == .fullAccess
        remindersAuthorized = authorizationStatus(.reminder) == .fullAccess
    }

    func requestInitialAccess() async {
        if authorizationStatus(.event) == .notDetermined {
            _ = try? await store.requestFullAccessToEvents()
        }
        reloadAll()
    }

    func requestRemindersAccess() async -> Bool {
        if authorizationStatus(.reminder) == .notDetermined {
            _ = try? await store.requestFullAccessToReminders()
        }
        reloadAll()
        return remindersAuthorized
    }

    // MARK: - Navigation

    func select(_ day: Date) {
        extraAgendaDays = 0
        selectedDate = day
        if !Calendar.autoupdatingCurrent.isDate(day, equalTo: visibleMonth, toGranularity: .month) {
            visibleMonth = day
        }
        reloadVisibleRange()
    }

    func shiftMonth(by months: Int) {
        guard let month = Calendar.autoupdatingCurrent.date(byAdding: .month, value: months, to: visibleMonth) else { return }
        extraAgendaDays = 0
        visibleMonth = month
        reloadVisibleRange()
    }

    func setYearMonth(year: Int, month: Int) {
        let cal = Calendar.autoupdatingCurrent
        let target = MobileCalendarCore.date(bySettingYear: year, month: month, of: selectedDate, calendar: cal)
        extraAgendaDays = 0
        visibleMonth = target
        selectedDate = target
        reloadVisibleRange()
    }

    func expandAgenda(by days: Int) {
        guard days > 0 else { return }
        let oldHorizon = lookaheadHorizonDays
        extraAgendaDays += days
        if lookaheadHorizonDays > oldHorizon {
            reloadVisibleRange()
        }
    }

    func goToToday() {
        select(Date())
    }

    // MARK: - Calendars

    func toggleCalendarSelection(id: String) {
        guard let idx = calendars.firstIndex(where: { $0.id == id }) else { return }
        calendars[idx].isSelected.toggle()
        defaults.set(calendars.filter(\.isSelected).map(\.id), forKey: selectedCalendarsKey)
        reloadVisibleRange()
    }

    func writableCalendars(for kind: AIProposedKind) -> [CalendarSourceEntry] {
        calendars.filter { $0.allowsModifications && (kind == .event ? $0.allowsEvents : $0.allowsReminders) }
    }

    /// The system default calendar or list for new items, if writable, else the first writable one.
    func defaultCalendarID(for kind: AIProposedKind) -> String {
        let systemDefault = kind == .event
            ? store.defaultCalendarForNewEvents?.calendarIdentifier
            : store.defaultCalendarForNewReminders()?.calendarIdentifier
        let options = writableCalendars(for: kind)
        if let systemDefault, options.contains(where: { $0.id == systemDefault }) { return systemDefault }
        return options.first?.id ?? ""
    }

    /// Also runs on every EventKit change, including the app's own writes,
    /// so it is where the iOS widgets are told to rebuild their snapshot.
    func reloadAll() {
        refreshAuthorizationStatus()
        loadCalendars()
        reloadVisibleRange()
        if observeChanges { WidgetCenter.shared.reloadAllTimelines() }
    }

    private func loadCalendars() {
        let savedIDs = Set(defaults.stringArray(forKey: selectedCalendarsKey) ?? [])
        let hasSavedPreference = defaults.object(forKey: selectedCalendarsKey) != nil
        var entries: [CalendarSourceEntry] = []
        var seen = Set<String>()

        func append(_ type: EKEntityType, sourceSuffix: String) {
            let sorted = store.calendars(for: type).sorted {
                let s0 = $0.source?.sourceIdentifier ?? ""
                let s1 = $1.source?.sourceIdentifier ?? ""
                if s0 == s1 {
                    return $0.title.localizedStandardCompare($1.title) == .orderedAscending
                }
                return ($0.source?.title ?? "").localizedStandardCompare($1.source?.title ?? "") == .orderedAscending
            }
            for cal in sorted where seen.insert(cal.calendarIdentifier).inserted {
                entries.append(CalendarSourceEntry(
                    id: cal.calendarIdentifier,
                    title: cal.title,
                    sourceTitle: (cal.source?.title ?? "") + sourceSuffix,
                    allowsEvents: type == .event,
                    allowsReminders: cal.allowedEntityTypes.contains(.reminder),
                    allowsModifications: cal.allowsContentModifications,
                    colorRGB: cal.rgb,
                    isSelected: hasSavedPreference ? savedIDs.contains(cal.calendarIdentifier) : true
                ))
            }
        }
        if calendarAuthorized { append(.event, sourceSuffix: "") }
        if remindersAuthorized { append(.reminder, sourceSuffix: " 提醒事项") }

        calendars = entries
        if !hasSavedPreference && !entries.isEmpty {
            defaults.set(entries.map(\.id), forKey: selectedCalendarsKey)
        }
    }

    // MARK: - Fetching

    /// Fetches the visible month grid plus the agenda days after the selected date.
    func reloadVisibleRange() {
        // Undo may be locating a completed copy in the same single fetch slot.
        // Its defer refreshes everything after the atomic write (or failure).
        guard !isPerformingUndo else { return }
        reloadGeneration += 1
        cancelReminderFetch()
        let generation = reloadGeneration
        let cal = Calendar.autoupdatingCurrent
        let ranges = MobileCalendarCore.fetchRanges(visibleMonth: visibleMonth, selectedDate: selectedDate, weekStartDOW: weekStartDOW, lookaheadDays: lookaheadHorizonDays, calendar: cal)
        let selectedCalIDs = Set(calendars.filter(\.isSelected).map(\.id))
        var bucket: [Date: [MobileAgendaItem]] = [:]

        if calendarAuthorized {
            let ekCals = store.calendars(for: .event).filter { selectedCalIDs.contains($0.calendarIdentifier) }
            var seen = Set<String>()
            for range in MobileCalendarCore.eventQueryChunks(ranges, calendar: cal) where !ekCals.isEmpty {
                let predicate = store.predicateForEvents(withStart: range.start, end: range.end, calendars: ekCals)
                for ev in store.events(matching: predicate) {
                    let targetID = Self.identifier(of: ev)
                    guard seen.insert("\(targetID)-\(ev.startDate.timeIntervalSince1970)").inserted else { continue }
                    let rgb = ev.calendar.rgb
                    let meeting = MobileCalendarCore.detectMeetingURL(in: [ev.location, ev.url?.absoluteString, ev.notes])
                    for visible in ranges {
                        for cov in DayItems.coveredDays(start: ev.startDate, end: ev.endDate, isAllDay: ev.isAllDay, rangeStart: visible.start, rangeEnd: visible.end, calendar: cal) {
                            bucket[cov.day, default: []].append(MobileAgendaItem(
                                id: "\(targetID)-\(ev.startDate.timeIntervalSince1970)-\(cov.day.timeIntervalSince1970)",
                                targetIdentifier: targetID, kind: .event, title: ev.title ?? "", day: cov.day,
                                startDate: ev.startDate, endDate: ev.endDate, isAllDay: cov.spansWholeDay,
                                isRealAllDay: ev.isAllDay, hasTime: !ev.isAllDay,
                                calendarID: ev.calendar.calendarIdentifier, calendarTitle: ev.calendar.title,
                                colorRGB: rgb, location: ev.location, notes: ev.notes, meetingURL: meeting,
                                isEditable: ev.calendar.allowsContentModifications, isRecurring: ev.hasRecurrenceRules
                            ))
                        }
                    }
                }
            }
        }

        let remLists = remindersAuthorized
            ? store.calendars(for: .reminder).filter { selectedCalIDs.contains($0.calendarIdentifier) }
            : []
        guard !remLists.isEmpty else {
            finalizeBuckets(bucket, overdue: [])
            return
        }
        let includeCompleted = showCompletedReminders
        Task {
            do {
                guard generation == reloadGeneration else { return }
                let reminders = try await fetchReminders(in: remLists, includeCompleted: includeCompleted, generation: generation)
                guard generation == reloadGeneration else { return }
                mergeReminders(reminders, ranges: ranges, baseBucket: bucket)
            } catch is CancellationError {
                // Cancellation belongs to a superseded refresh, never to the user.
            } catch {
                guard generation == reloadGeneration else { return }
                finalizeBuckets(bucket, overdue: [])
                report(error)
            }
        }
    }

    private func cancelReminderFetch() {
        guard let request = reminderFetch else { return }
        reminderFetch = nil
        if let token = request.token { store.cancelFetchRequest(token) }
        // EventKit promises no callback after cancellation; settle it ourselves.
        request.continuation.resume(throwing: CancellationError())
    }

    private func fetchReminders(matching predicate: NSPredicate) async throws -> [EKReminder] {
        cancelReminderFetch()
        return try await withCheckedThrowingContinuation { continuation in
            let request = ReminderFetch(continuation)
            reminderFetch = request
            request.token = store.fetchReminders(matching: predicate) { [weak self] reminders in
                Task { @MainActor in
                    guard let self, self.reminderFetch?.id == request.id else { return }
                    self.reminderFetch = nil
                    if let reminders {
                        request.continuation.resume(returning: reminders)
                    } else {
                        request.continuation.resume(throwing: AICodeModeError.llmError("读取提醒事项失败，请重试。"))
                    }
                }
            }
        }
    }

    private func fetchReminders(in lists: [EKCalendar], includeCompleted: Bool, generation: Int) async throws -> [EKReminder] {
        guard generation == reloadGeneration else { throw CancellationError() }
        let incomplete = try await fetchReminders(matching: store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: lists))
        guard generation == reloadGeneration else { throw CancellationError() }
        guard includeCompleted else { return incomplete }
        let completed = try await fetchReminders(matching: store.predicateForCompletedReminders(withCompletionDateStarting: nil, ending: nil, calendars: lists))
        guard generation == reloadGeneration else { throw CancellationError() }
        return incomplete + completed
    }

    private func mergeReminders(_ reminders: [EKReminder], ranges: [DateInterval], baseBucket: [Date: [MobileAgendaItem]]) {
        let cal = Calendar.autoupdatingCurrent
        let todayStart = cal.startOfDay(for: Date())
        var bucket = baseBucket
        var overdue: [MobileAgendaItem] = []

        for rem in reminders {
            guard let (dueDate, hasTime) = rem.dueDateAndHasTime else { continue }
            let day = cal.startOfDay(for: dueDate)
            let isOverdue = !rem.isCompleted && dueDate < todayStart
            func item(id: String, overdue: Bool) -> MobileAgendaItem {
                MobileAgendaItem(
                    id: id,
                    targetIdentifier: rem.calendarItemIdentifier,
                    kind: .reminder,
                    title: rem.title ?? "",
                    day: day,
                    startDate: dueDate,
                    endDate: dueDate,
                    isAllDay: !hasTime,
                    isRealAllDay: !hasTime,
                    hasTime: hasTime,
                    isCompleted: rem.isCompleted,
                    isOverdue: overdue,
                    calendarID: rem.calendar.calendarIdentifier,
                    calendarTitle: rem.calendar.title,
                    colorRGB: rem.calendar.rgb,
                    location: rem.location,
                    notes: rem.notes,
                    isEditable: rem.calendar.allowsContentModifications,
                    isRecurring: rem.hasRecurrenceRules
                )
            }
            if isOverdue {
                overdue.append(item(id: "overdue-\(rem.calendarItemIdentifier)", overdue: true))
            }
            if ranges.contains(where: { day >= $0.start && day < $0.end }) {
                bucket[day, default: []].append(item(id: "rem-\(rem.calendarItemIdentifier)", overdue: false))
            }
        }
        overdue.sort { $0.startDate > $1.startDate }
        finalizeBuckets(bucket, overdue: overdue)
    }

    private func finalizeBuckets(_ raw: [Date: [MobileAgendaItem]], overdue: [MobileAgendaItem]) {
        itemsByDay = raw.mapValues { DayItems.sorted($0) }
        overdueReminders = overdue
    }

    // MARK: - Editing

    func toggleReminderCompletion(_ item: MobileAgendaItem) {
        do {
            try requireIdle()
            guard item.kind == .reminder, let reminder = resolve(item.ref) as? EKReminder else { throw missing(item.title) }
            try requireWritable(reminder)
            let before = NativeSnapshot(reminder)
            let completing = !reminder.isCompleted
            let savedAt = Date()
            reminder.isCompleted = completing
            try store.save(reminder, commit: true)
            let target = UndoTarget(Self.ref(of: reminder), NativeSnapshot(reminder))
            let change: UndoChange = completing && !reminder.isCompleted
                ? .advancedReminder(target, before, savedAt)
                : .replace(target, before, .thisEvent)
            rebind(item.ref, to: target.ref)
            registerUndo(summary: "\(completing ? "勾选完成" : "取消完成")提醒事项「\(item.title)」", changes: [change])
        } catch {
            store.reset()
            report(error)
        }
        reloadVisibleRange()
    }

    func report(_ error: Error) {
        lastError = error.localizedDescription
    }

    func editableItem(for ref: MobileItemRef) -> EditableItem? {
        guard let object = resolve(ref) else { return nil }
        let rule = object.recurrenceRules?.first
        let draft: AIProposedItem
        if let event = object as? EKEvent { draft = Self.snapshot(from: event) }
        else if let reminder = object as? EKReminder { draft = Self.snapshot(from: reminder) }
        else { return nil }
        return EditableItem(draft: draft, isRecurring: object.hasRecurrenceRules,
                            hasCustomRepeat: (object.recurrenceRules?.count ?? 0) > 1 || (rule != nil && Self.repeatFrequency(of: rule) == nil),
                            baseline: NativeSnapshot(object))
    }

    /// Check the opening native state before touching any field, including on a no-op.
    func update(_ ref: MobileItemRef, to draft: AIProposedItem, baseline: NativeSnapshot, futureOccurrences: Bool) throws {
        try requireIdle()
        guard let object = resolve(ref) else { throw missing(ref.title) }
        let before = NativeSnapshot(object)
        guard before == baseline, draft.kind == ref.kind else { throw conflict(ref.title) }
        try requireWritable(object)
        let previous = (object as? EKEvent).map(Self.snapshot(from:)) ?? Self.snapshot(from: object as! EKReminder)
        guard draft.hasMeaningfulChanges(comparedTo: previous, calendar: .autoupdatingCurrent) else { return }
        let repeatChanged = draft.repeatFrequency != previous.repeatFrequency
        let span: EKSpan = (futureOccurrences || repeatChanged) && object.hasRecurrenceRules ? .futureEvents : .thisEvent
        do {
            if let event = object as? EKEvent {
                try fill(event, from: draft, updateRecurrence: repeatChanged)
                try store.save(event, span: span, commit: true)
            } else if let reminder = object as? EKReminder {
                let dueChanged = draft.hasTime != previous.hasTime || draft.isAllDay != previous.isAllDay ||
                    (draft.hasTime ? abs(draft.startDate.timeIntervalSince(previous.startDate)) >= 30 : !Calendar.autoupdatingCurrent.isDate(draft.startDate, inSameDayAs: previous.startDate))
                try fill(reminder, from: draft, updateRecurrence: repeatChanged, updateDates: dueChanged || repeatChanged)
                try store.save(reminder, commit: true)
            }
        } catch {
            store.reset()
            reloadVisibleRange()
            throw error
        }
        let updated = Self.ref(of: object)
        rebind(ref, to: updated)
        let noun = ref.kind == .reminder ? "提醒事项" : "日程"
        registerUndo(summary: "修改\(noun)「\(draft.title)」", changes: [.replace(UndoTarget(updated, NativeSnapshot(object)), before, span)])
        select(updated.start)
    }

    func delete(_ ref: MobileItemRef, futureOccurrences: Bool, baseline: NativeSnapshot? = nil) throws {
        if let baseline {
            guard let object = resolve(ref) else { throw missing(ref.title) }
            guard NativeSnapshot(object) == baseline else { throw conflict(ref.title) }
        }
        try applyBatchChanges([AIProposedItem(
            operation: .delete, kind: ref.kind, targetIdentifier: ref.id, deleteFutureOccurrences: futureOccurrences,
            title: ref.title, startDate: ref.start, endDate: ref.start, calendarID: "", calendarTitle: ""
        )])
    }

    /// Undo is asynchronous only because recurring reminder completion may need
    /// to locate EventKit's completed copy. No redo entries are registered.
    func undo() async {
        guard !isPerformingUndo, let entry = undoStack.last else { return }
        isPerformingUndo = true
        reloadGeneration += 1
        cancelReminderFetch()
        defer {
            isPerformingUndo = false
            reloadVisibleRange()
        }
        do {
            try await performUndo(entry)
            undoStack.removeLast()
        } catch {
            store.reset()
            report(error)
        }
    }

    /// One commit, one inverse entry. Native snapshots are captured before
    /// removals invalidate their objects; identifiers are read after commit.
    func applyBatchChanges(_ items: [AIProposedItem]) throws {
        try requireIdle()
        guard !items.isEmpty else { return }
        var inverse: [UndoChange] = []
        var created: [EKCalendarItem] = []
        do {
            for item in items {
                if item.operation == .delete {
                    let ref = MobileItemRef(kind: item.kind, id: item.targetIdentifier ?? "", start: item.startDate, title: item.title)
                    guard let object = resolve(ref) else { throw missing(item.title) }
                    try requireWritable(object)
                    var state = NativeSnapshot(object)
                    if let event = object as? EKEvent {
                        let future = item.deleteFutureOccurrences && event.hasRecurrenceRules
                        if !future { state.rules = [] }
                        inverse.append(.recreate(Self.ref(of: object), state))
                        try store.remove(event, span: future ? .futureEvents : .thisEvent, commit: false)
                    } else if let reminder = object as? EKReminder {
                        inverse.append(.recreate(Self.ref(of: object), state))
                        try store.remove(reminder, commit: false)
                    }
                } else {
                    let object = makeItem(item.kind, store)
                    if let event = object as? EKEvent {
                        try fill(event, from: item, updateRecurrence: true)
                        try store.save(event, span: .thisEvent, commit: false)
                    } else if let reminder = object as? EKReminder {
                        try fill(reminder, from: item, updateRecurrence: true)
                        try store.save(reminder, commit: false)
                    }
                    created.append(object)
                }
            }
            try store.commit()
        } catch {
            store.reset()
            reloadVisibleRange()
            throw error
        }
        for object in created {
            inverse.append(.remove(UndoTarget(Self.ref(of: object), NativeSnapshot(object)), future: object.hasRecurrenceRules))
        }
        registerUndo(summary: Self.undoSummary(for: items), changes: inverse)
        if let first = items.first { select(first.startDate) }
    }

    private func registerUndo(summary: String, changes: [UndoChange]) {
        undoStack.append(UndoEntry(summary: summary, changes: changes))
    }

    private func missing(_ title: String) -> Error { AICodeModeError.llmError("未找到「\(title)」，它可能已被删除。") }
    private func conflict(_ title: String) -> Error { AICodeModeError.llmError("「\(title)」已在其他地方修改，请重新打开后再操作。") }
    private func requireIdle() throws {
        guard !isPerformingUndo else { throw AICodeModeError.llmError("正在撤销，请稍后再试。") }
    }
    private func requireWritable(_ object: EKCalendarItem) throws {
        guard object.calendar.allowsContentModifications else { throw AICodeModeError.llmError("该日历为只读，无法修改。") }
    }
    private func checked(_ target: UndoTarget) throws -> EKCalendarItem {
        guard let object = resolve(target.ref) else { throw missing(target.ref.title) }
        guard NativeSnapshot(object) == target.expected else { throw conflict(target.ref.title) }
        try requireWritable(object)
        return object
    }
    private static func ref(of object: EKCalendarItem) -> MobileItemRef {
        MobileItemRef(kind: object is EKEvent ? .event : .reminder, id: identifier(of: object),
                      start: (object as? EKEvent)?.startDate ?? (object as? EKReminder)?.dueDateAndHasTime?.date ?? .distantPast,
                      title: object.title ?? "")
    }

    /// References belong only to live undo entries. Forward edits move their
    /// identity; undo also accepts normalization of the state it just restored.
    private func rebind(_ old: MobileItemRef, to new: MobileItemRef, restored: NativeSnapshot? = nil, actual: NativeSnapshot? = nil) {
        for entry in undoStack {
            for change in entry.changes {
                guard let target = change.target, target.ref.kind == old.kind, target.ref.id == old.id,
                      old.kind == .reminder || target.ref.start == old.start else { continue }
                target.ref = new
                if let restored, let actual, target.expected == restored { target.expected = actual }
            }
        }
    }

    private func restore(_ state: NativeSnapshot, to object: EKCalendarItem) throws {
        guard let calendar = writableEKCalendar(id: state.calendarID, kind: state.kind) else {
            throw AICodeModeError.llmError("原日历或列表已不存在或不可写入。")
        }
        state.restore(object, calendar: calendar)
    }
    private func save(_ object: EKCalendarItem, span: EKSpan) throws {
        if let event = object as? EKEvent { try store.save(event, span: span, commit: false) }
        else if let reminder = object as? EKReminder { try store.save(reminder, commit: false) }
    }

    private func performUndo(_ entry: UndoEntry) async throws {
        if case .advancedReminder(let target, let before, let savedAt) = entry.changes.first, entry.changes.count == 1 {
            try await undoAdvancedReminder(target, before: before, savedAt: savedAt)
            return
        }
        // Validate the entire batch before staging the first mutation.
        for change in entry.changes { if let target = change.target { _ = try checked(target) } }
        var restored: [(MobileItemRef, EKCalendarItem, NativeSnapshot)] = []
        for change in entry.changes {
            switch change {
            case .remove(let target, let future):
                let object = try checked(target)
                if let event = object as? EKEvent { try store.remove(event, span: future ? .futureEvents : .thisEvent, commit: false) }
                else if let reminder = object as? EKReminder { try store.remove(reminder, commit: false) }
            case .recreate(let ref, let state):
                let object = makeItem(state.kind, store)
                try restore(state, to: object)
                try save(object, span: .thisEvent)
                restored.append((ref, object, state))
            case .replace(let target, let state, let span):
                let object = try checked(target)
                try restore(state, to: object)
                try save(object, span: span)
                restored.append((target.ref, object, state))
            case .advancedReminder: break
            }
        }
        try store.commit()
        for (old, object, intended) in restored {
            rebind(old, to: Self.ref(of: object), restored: intended, actual: NativeSnapshot(object))
        }
    }

    /// Like EventCenter's advanced-reminder undo: remove the completed copy
    /// and restore the original in the same commit, never toggle the next one.
    private func undoAdvancedReminder(_ target: UndoTarget, before: NativeSnapshot, savedAt: Date) async throws {
        _ = try checked(target)
        guard let calendar = store.calendar(withIdentifier: before.calendarID) else { throw missing(target.ref.title) }
        let predicate = store.predicateForCompletedReminders(withCompletionDateStarting: savedAt.addingTimeInterval(-1), ending: nil, calendars: [calendar])
        let reminders = try await fetchReminders(matching: predicate)
        let matches = reminders.filter {
            $0.calendarItemIdentifier != target.ref.id && $0.isCompleted && !$0.hasRecurrenceRules &&
            $0.calendar.calendarIdentifier == before.calendarID && $0.title == before.title &&
            $0.dueDateAndHasTime?.date == before.dueDate && ($0.completionDate ?? .distantPast) >= savedAt.addingTimeInterval(-1)
        }
        guard matches.count == 1, let copy = store.calendarItem(withIdentifier: matches[0].calendarItemIdentifier) as? EKReminder,
              NativeSnapshot(copy) == NativeSnapshot(matches[0]) else { throw conflict(target.ref.title) }
        try requireWritable(copy)
        let original = try checked(target)
        try restore(before, to: original)
        // Rebuild changed count rules, as EventKit does not persist an edited
        // recurrenceEnd on a previously saved rule.
        if before.rules.count == 1, let rule = before.rules.first, (rule.recurrenceEnd?.occurrenceCount ?? 0) > 0 {
            original.recurrenceRules = [EKRecurrenceRule(recurrenceWith: rule.frequency, interval: rule.interval,
                daysOfTheWeek: rule.daysOfTheWeek, daysOfTheMonth: rule.daysOfTheMonth, monthsOfTheYear: rule.monthsOfTheYear,
                weeksOfTheYear: rule.weeksOfTheYear, daysOfTheYear: rule.daysOfTheYear, setPositions: rule.setPositions, end: rule.recurrenceEnd)]
        }
        try store.remove(copy, commit: false)
        try save(original, span: .thisEvent)
        try store.commit()
        rebind(target.ref, to: Self.ref(of: original), restored: before, actual: NativeSnapshot(original))
    }

    private static func undoSummary(for items: [AIProposedItem]) -> String {
        if items.count == 1, let item = items.first {
            let verb = item.operation == .delete ? "删除" : "新建"
            let noun = item.kind == .reminder ? "提醒事项" : "日程"
            return "\(verb)\(noun)「\(item.title)」"
        }
        let addCount = items.filter { $0.operation == .create }.count
        let delCount = items.filter { $0.operation == .delete }.count
        var parts: [String] = []
        if addCount > 0 { parts.append("新增 \(addCount) 项") }
        if delCount > 0 { parts.append("删除 \(delCount) 项") }
        let firstTitle = items.first.map { "「\($0.title)」等" } ?? ""
        return "批量操作（\(parts.joined(separator: "、")) \(firstTitle)）"
    }

    private func fill(_ ev: EKEvent, from item: AIProposedItem, updateRecurrence: Bool) throws {
        guard let calendar = writableEKCalendar(id: item.calendarID, kind: .event) else {
            throw AICodeModeError.llmError("未找到可写入的日历")
        }
        ev.calendar = calendar
        ev.title = item.title
        ev.location = item.location
        ev.url = item.urlString.flatMap(URL.init(string:))
        ev.notes = item.notes
        ev.isAllDay = item.isAllDay
        ev.startDate = item.startDate
        ev.endDate = item.endDate
        if item.isAllDay {
            ev.timeZone = nil
        } else if ev.timeZone == nil {
            ev.timeZone = .current
        }
        if updateRecurrence {
            ev.recurrenceRules = Self.makeRecurrenceRule(frequency: item.repeatFrequency, endDate: item.repeatEndDate).map { [$0] }
        }
        if let minutes = item.alertMinutesBefore {
            ev.alarms = [EKAlarm(relativeOffset: TimeInterval(-minutes * 60))]
        }
    }

    private func fill(_ rem: EKReminder, from item: AIProposedItem, updateRecurrence: Bool, updateDates: Bool = true) throws {
        guard let list = writableEKCalendar(id: item.calendarID, kind: .reminder) else {
            throw AICodeModeError.llmError("未找到可写入的提醒事项列表")
        }
        rem.calendar = list
        rem.title = item.title
        rem.url = item.urlString.flatMap(URL.init(string:))
        rem.notes = item.notes
        rem.priority = item.priority
        if updateDates {
            var gregorian = Calendar(identifier: .gregorian)
            gregorian.timeZone = .current
            var units: Set<Calendar.Component> = [.year, .month, .day]
            if item.hasTime { units.formUnion([.hour, .minute]) }
            var due = gregorian.dateComponents(units, from: item.startDate)
            due.calendar = gregorian
            if item.hasTime { due.timeZone = .current }
            rem.dueDateComponents = due
            if updateRecurrence {
                let rule = Self.makeRecurrenceRule(frequency: item.repeatFrequency, endDate: item.repeatEndDate)
                rem.recurrenceRules = rule.map { [$0] }
            }
            rem.startDateComponents = rem.hasRecurrenceRules ? due : nil
        }
        if let minutes = item.alertMinutesBefore {
            rem.alarms = [EKAlarm(absoluteDate: item.startDate.addingTimeInterval(TimeInterval(-minutes * 60)))]
        }
    }

    private func writableEKCalendar(id: String, kind: AIProposedKind) -> EKCalendar? {
        let writable = store.calendars(for: kind == .event ? .event : .reminder).filter(\.allowsContentModifications)
        let systemDefault = kind == .event ? store.defaultCalendarForNewEvents : store.defaultCalendarForNewReminders()
        return writable.first { $0.calendarIdentifier == id }
            ?? writable.first { $0.calendarIdentifier == systemDefault?.calendarIdentifier }
            ?? writable.first
    }

    private func resolve(_ ref: MobileItemRef) -> EKCalendarItem? {
        switch ref.kind {
        case .event: return resolveEvent(ref)
        case .reminder: return resolveReminder(ref)
        }
    }

    /// Prefers the exact occurrence, since every occurrence of a recurring event
    /// shares one identifier and `event(withIdentifier:)` returns the first.
    /// Matching by title is only for refs without an identifier (AI proposals);
    /// a known identifier that no longer resolves means the item is gone.
    private func resolveEvent(_ ref: MobileItemRef) -> EKEvent? {
        let predicate = store.predicateForEvents(withStart: ref.start.addingTimeInterval(-1), end: ref.start.addingTimeInterval(86_400), calendars: nil)
        let candidates = store.events(matching: predicate)
        guard !ref.id.isEmpty else {
            return candidates.first { $0.title == ref.title }
        }
        return candidates.first { Self.identifier(of: $0) == ref.id && $0.startDate == ref.start }
    }

    private func resolveReminder(_ ref: MobileItemRef) -> EKReminder? {
        guard ref.id.isEmpty else {
            return store.calendarItem(withIdentifier: ref.id) as? EKReminder
        }
        let cal = Calendar.autoupdatingCurrent
        let known = itemsByDay.values.joined().filter { $0.kind == .reminder } + overdueReminders
        guard let match = known.first(where: { $0.title == ref.title && cal.isDate($0.startDate, inSameDayAs: ref.start) }) else {
            return nil
        }
        return store.calendarItem(withIdentifier: match.targetIdentifier) as? EKReminder
    }

    // MARK: - AI Host Bridge (3-year chunked range queries)

    func buildAIHostContext(currentDrafts: [AIProposedItem]) -> AICodeModeHostContext {
        let defaultEventID = store.defaultCalendarForNewEvents?.calendarIdentifier
        let defaultReminderID = store.defaultCalendarForNewReminders()?.calendarIdentifier
        let descriptors = calendars.filter(\.allowsModifications).map { c in
            AICalendarDescriptor(
                id: c.id,
                title: c.title,
                source: c.sourceTitle,
                allowsEvents: c.allowsEvents,
                allowsReminders: c.allowsReminders,
                isDefaultEvent: c.id == defaultEventID,
                isDefaultReminder: c.id == defaultReminderID,
                colorRGB: c.colorRGB
            )
        }

        var existing: [AIExistingEventSnapshot] = []
        var seen = Set<String>()
        for item in itemsByDay.values.joined() + overdueReminders
        where seen.insert("\(item.targetIdentifier)-\(item.startDate.timeIntervalSince1970)").inserted {
            existing.append(AIExistingEventSnapshot(
                id: item.targetIdentifier,
                title: item.title,
                start: item.startDate,
                end: item.endDate,
                isAllDay: item.isRealAllDay,
                calendarID: item.calendarID,
                calendarTitle: item.calendarTitle,
                colorRGB: item.colorRGB,
                kind: item.kind
            ))
        }

        let storeRef = store
        let isCalAuth = calendarAuthorized
        return AICodeModeHostContext(
            now: Date(),
            selectedDate: selectedDate,
            timeZone: .current,
            calendars: descriptors,
            existingEvents: existing,
            currentDrafts: currentDrafts,
            sessions: AISessionStore.loadArchive().sessions,
            queryRangeProvider: { [existing] start, end in
                guard start < end else { return [] }
                var snaps: [AIExistingEventSnapshot] = []
                if isCalAuth {
                    let cals = storeRef.calendars(for: .event)
                    if !cals.isEmpty {
                        let cal = Calendar.autoupdatingCurrent
                        var seenKeys = Set<String>()
                        var chunkStart = start
                        // EventKit truncates a single query to 4 years.
                        while chunkStart < end {
                            let chunkEnd = min(cal.date(byAdding: .year, value: 3, to: chunkStart) ?? end, end)
                            let pred = storeRef.predicateForEvents(withStart: chunkStart, end: chunkEnd, calendars: cals)
                            for ev in storeRef.events(matching: pred) {
                                let id = Self.identifier(of: ev)
                                guard seenKeys.insert("\(id)-\(ev.startDate.timeIntervalSince1970)").inserted else { continue }
                                snaps.append(AIExistingEventSnapshot(
                                    id: id,
                                    title: ev.title ?? "",
                                    start: ev.startDate,
                                    end: ev.endDate,
                                    isAllDay: ev.isAllDay,
                                    calendarID: ev.calendar.calendarIdentifier,
                                    calendarTitle: ev.calendar.title,
                                    colorRGB: ev.calendar.rgb,
                                    kind: .event
                                ))
                            }
                            chunkStart = chunkEnd
                        }
                    }
                }
                for rem in existing where rem.kind == .reminder && rem.start >= start && rem.start < end {
                    snaps.append(rem)
                }
                return snaps
            }
        )
    }

    // MARK: - Conversions

    nonisolated private static func identifier(of object: EKCalendarItem) -> String {
        (object as? EKEvent)?.eventIdentifier ?? object.calendarItemIdentifier
    }

    private static func snapshot(from ev: EKEvent) -> AIProposedItem {
        let rule = ev.recurrenceRules?.first
        return AIProposedItem(
            kind: .event,
            title: ev.title ?? "",
            startDate: ev.startDate,
            endDate: ev.endDate,
            isAllDay: ev.isAllDay,
            hasTime: !ev.isAllDay,
            calendarID: ev.calendar.calendarIdentifier,
            calendarTitle: ev.calendar.title,
            calendarColorRGB: ev.calendar.rgb,
            location: ev.location,
            urlString: ev.url?.absoluteString,
            notes: ev.notes,
            repeatFrequency: repeatFrequency(of: rule) ?? AIRepeatFrequency.none,
            repeatEndDate: rule?.recurrenceEnd?.endDate
        )
    }

    private static func snapshot(from rem: EKReminder) -> AIProposedItem {
        let (due, hasTime) = rem.dueDateAndHasTime ?? (Date(), false)
        let rule = rem.recurrenceRules?.first
        return AIProposedItem(
            kind: .reminder,
            title: rem.title ?? "",
            startDate: due,
            endDate: due,
            isAllDay: !hasTime,
            hasTime: hasTime,
            calendarID: rem.calendar.calendarIdentifier,
            calendarTitle: rem.calendar.title,
            calendarColorRGB: rem.calendar.rgb,
            urlString: rem.url?.absoluteString,
            notes: rem.notes,
            repeatFrequency: repeatFrequency(of: rule) ?? AIRepeatFrequency.none,
            repeatEndDate: rule?.recurrenceEnd?.endDate,
            priority: rem.priority
        )
    }

    /// The picker frequency for a rule; `.none` without a rule, nil when the rule
    /// has extra constraints (several weekdays, set positions…) the picker can't show.
    private static func repeatFrequency(of rule: EKRecurrenceRule?) -> AIRepeatFrequency? {
        guard let rule else { return AIRepeatFrequency.none }
        guard (rule.daysOfTheWeek?.count ?? 0) <= 1,
              rule.daysOfTheMonth == nil,
              rule.daysOfTheYear == nil,
              rule.weeksOfTheYear == nil,
              rule.monthsOfTheYear == nil,
              rule.setPositions == nil,
              (rule.recurrenceEnd?.occurrenceCount ?? 0) == 0 else { return nil }
        switch (rule.frequency, rule.interval) {
        case (.daily, 1): return .daily
        case (.weekly, 1): return .weekly
        case (.weekly, 2): return .biweekly
        case (.monthly, 1): return .monthly
        case (.yearly, 1): return .yearly
        default: return nil
        }
    }

    private static func makeRecurrenceRule(frequency: AIRepeatFrequency, endDate: Date?) -> EKRecurrenceRule? {
        let end = endDate.map { EKRecurrenceEnd(end: $0) }
        switch frequency {
        case .none: return nil
        case .daily: return EKRecurrenceRule(recurrenceWith: .daily, interval: 1, end: end)
        case .weekly: return EKRecurrenceRule(recurrenceWith: .weekly, interval: 1, end: end)
        case .biweekly: return EKRecurrenceRule(recurrenceWith: .weekly, interval: 2, end: end)
        case .monthly: return EKRecurrenceRule(recurrenceWith: .monthly, interval: 1, end: end)
        case .yearly: return EKRecurrenceRule(recurrenceWith: .yearly, interval: 1, end: end)
        }
    }

}
