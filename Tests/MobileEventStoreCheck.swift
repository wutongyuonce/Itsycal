import CoreLocation
import EventKit
import Foundation

private final class FakeReminderToken: NSObject {}

private final class FakeEventStore: EKEventStore, @unchecked Sendable {
    var eventCalendars: [EKCalendar] = []
    var reminderCalendars: [EKCalendar] = []
    var savedEvents: [String: EKEvent] = [:]
    var savedReminders: [String: EKReminder] = [:]
    var committedEvents: [String: EKEvent] = [:]
    var committedReminders: [String: EKReminder] = [:]
    var eventLookupOverride: EKEvent?
    var commitCount = 0
    var cancelledTokens: [Any] = []
    var pendingReminderFetches: [(Any, ([EKReminder]?) -> Void)] = []
    var autoCompleteReminderFetches = true
    var onReminderFetch: (() -> Void)?
    var advanceOnSaveReminderID: String?
    var advancedDueComponents: DateComponents?
    var recreateAssignsNewEventID: String?
    private var nextEventKey = 0

    override func calendars(for entityType: EKEntityType) -> [EKCalendar] {
        entityType == .event ? eventCalendars : reminderCalendars
    }

    override var defaultCalendarForNewEvents: EKCalendar? { eventCalendars.first }
    override func defaultCalendarForNewReminders() -> EKCalendar? { reminderCalendars.first }

    override func calendar(withIdentifier identifier: String) -> EKCalendar? {
        (eventCalendars + reminderCalendars).first { $0.calendarIdentifier == identifier }
    }

    override func event(withIdentifier identifier: String) -> EKEvent? {
        eventLookupOverride ?? savedEvents[identifier]
    }

    override func calendarItem(withIdentifier identifier: String) -> EKCalendarItem? {
        savedReminders[identifier] ?? savedEvents[identifier]
    }

    override func predicateForEvents(withStart startDate: Date, end endDate: Date, calendars: [EKCalendar]?) -> NSPredicate {
        NSPredicate(format: "startDate < %@ AND endDate >= %@", endDate as NSDate, startDate as NSDate)
    }

    override func events(matching predicate: NSPredicate) -> [EKEvent] {
        savedEvents.values.filter { predicate.evaluate(with: $0) }
    }

    override func predicateForIncompleteReminders(withDueDateStarting startDate: Date?, ending endDate: Date?, calendars: [EKCalendar]?) -> NSPredicate {
        NSPredicate(value: true)
    }

    override func predicateForCompletedReminders(withCompletionDateStarting startDate: Date?, ending endDate: Date?, calendars: [EKCalendar]?) -> NSPredicate {
        NSPredicate(value: true)
    }

    override func fetchReminders(matching predicate: NSPredicate, completion: @escaping ([EKReminder]?) -> Void) -> Any {
        let token = FakeReminderToken()
        if autoCompleteReminderFetches {
            completion(Array(savedReminders.values))
        } else {
            pendingReminderFetches.append((token, completion))
            onReminderFetch?()
        }
        return token
    }

    override func cancelFetchRequest(_ fetchIdentifier: Any) {
        cancelledTokens.append(fetchIdentifier)
    }

    override func save(_ event: EKEvent, span: EKSpan, commit: Bool) throws {
        if let replacement = recreateAssignsNewEventID {
            recreateAssignsNewEventID = nil
            let copy = EKEvent(eventStore: self)
            MobileEventStore.NativeSnapshot(event).restore(copy, calendar: event.calendar)
            savedEvents[replacement] = copy
            event.startDate = copy.startDate
            event.endDate = copy.endDate
            // Keep key consistent via calendarItemIdentifier lookup below.
            savedEvents[copy.calendarItemIdentifier] = copy
        } else {
            nextEventKey += 1
            let key = event.eventIdentifier ?? event.calendarItemIdentifier
            savedEvents[key] = event
        }
        if commit { try self.commit() }
    }

    override func remove(_ event: EKEvent, span: EKSpan, commit: Bool) throws {
        let id = event.eventIdentifier ?? event.calendarItemIdentifier
        savedEvents = savedEvents.filter { _, candidate in
            let cid = candidate.eventIdentifier ?? candidate.calendarItemIdentifier
            if span == .futureEvents {
                return !(cid == id && candidate.startDate >= event.startDate)
            }
            return !(cid == id && candidate.startDate == event.startDate)
        }
        if commit { try self.commit() }
    }

    override func save(_ reminder: EKReminder, commit: Bool) throws {
        if reminder.calendarItemIdentifier == advanceOnSaveReminderID, reminder.isCompleted,
           let nextDue = advancedDueComponents {
            advanceOnSaveReminderID = nil
            let copy = EKReminder(eventStore: self)
            MobileEventStore.NativeSnapshot(reminder).restore(copy, calendar: reminder.calendar)
            copy.recurrenceRules = nil
            copy.isCompleted = true
            copy.completionDate = Date()
            savedReminders[copy.calendarItemIdentifier] = copy

            reminder.isCompleted = false
            reminder.completionDate = nil
            reminder.dueDateComponents = nextDue
            reminder.startDateComponents = nextDue
            if let rule = reminder.recurrenceRules?.first, (rule.recurrenceEnd?.occurrenceCount ?? 0) > 1 {
                let lowered = (rule.recurrenceEnd?.occurrenceCount ?? 2) - 1
                reminder.recurrenceRules = [EKRecurrenceRule(
                    recurrenceWith: rule.frequency,
                    interval: rule.interval,
                    daysOfTheWeek: rule.daysOfTheWeek,
                    daysOfTheMonth: rule.daysOfTheMonth,
                    monthsOfTheYear: rule.monthsOfTheYear,
                    weeksOfTheYear: rule.weeksOfTheYear,
                    daysOfTheYear: rule.daysOfTheYear,
                    setPositions: rule.setPositions,
                    end: EKRecurrenceEnd(occurrenceCount: lowered)
                )]
            }
        }
        savedReminders[reminder.calendarItemIdentifier] = reminder
        if commit { try self.commit() }
    }

    override func remove(_ reminder: EKReminder, commit: Bool) throws {
        savedReminders.removeValue(forKey: reminder.calendarItemIdentifier)
        if commit { try self.commit() }
    }

    override func commit() throws {
        commitCount += 1
        committedEvents = savedEvents
        committedReminders = savedReminders
    }

    override func reset() {
        savedEvents = committedEvents
        savedReminders = committedReminders
    }
}

@MainActor
enum MobileEventStoreCheck {
    static func run() async {
        await checkOccurrenceSpecificDeleteAndStaleEditor()
        await checkFullUndoSnapshotAndMultiLevelRebind()
        await checkRecurringReminderCompletionUndo()
        await checkSingleSlotReminderFetchAndFailure()
        print("MobileEventStore checks passed: exact occurrence resolution, stale-editor conflict, full native undo, multi-level rebind, repeating reminder undo and fetch cancellation")
    }

    private static func makeHarness() async -> (FakeEventStore, MobileEventStore, EKCalendar, EKCalendar) {
        let fake = FakeEventStore()
        let eventCal = EKCalendar(for: .event, eventStore: fake)
        eventCal.title = "Work"
        let remCal = EKCalendar(for: .reminder, eventStore: fake)
        remCal.title = "Tasks"
        fake.eventCalendars = [eventCal]
        fake.reminderCalendars = [remCal]
        let suite = "com.wutongyuonce.Itsycal.MobileStoreCheck.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let store = MobileEventStore(
            store: fake,
            defaults: defaults,
            observeChanges: false,
            authorizationStatus: { _ in .fullAccess }
        )
        store.reloadAll()
        await Task.yield()
        return (fake, store, eventCal, remCal)
    }

    private static func checkOccurrenceSpecificDeleteAndStaleEditor() async {
        let (fake, store, eventCal, _) = await makeHarness()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let first = EKEvent(eventStore: fake)
        first.calendar = eventCal
        first.title = "Series"
        first.notes = "original"
        first.startDate = start
        first.endDate = start.addingTimeInterval(3600)
        first.recurrenceRules = [EKRecurrenceRule(recurrenceWith: .daily, interval: 1, end: nil)]
        fake.savedEvents[first.calendarItemIdentifier] = first
        try! fake.commit()
        fake.eventLookupOverride = first

        // Second occurrence was externally deleted while the first occurrence still exists.
        let missingSecond = MobileItemRef(
            kind: .event,
            id: first.calendarItemIdentifier,
            start: start.addingTimeInterval(86_400),
            title: "Series"
        )
        let commitsBefore = fake.commitCount
        do {
            try store.delete(missingSecond, futureOccurrences: true)
            fatalError("Deleting a missing occurrence must not fall back to the series' first event")
        } catch {}
        precondition(fake.savedEvents.count == 1 && fake.commitCount == commitsBefore,
                     "First occurrence must remain untouched when the target occurrence is gone")

        // Stale editor baseline must reject saving over an external note change.
        let firstRef = MobileItemRef(kind: .event, id: first.calendarItemIdentifier, start: start, title: "Series")
        let editable = store.editableItem(for: firstRef)!
        first.notes = "edited elsewhere"
        var editedDraft = editable.draft
        editedDraft.title = "Overwritten"
        do {
            try store.update(firstRef, to: editedDraft, baseline: editable.baseline, futureOccurrences: false)
            fatalError("Stale editor must not overwrite external note changes")
        } catch {}
        precondition(first.title == "Series" && first.notes == "edited elsewhere",
                     "Rejected stale editor save must leave the item untouched")
    }

    private static func checkFullUndoSnapshotAndMultiLevelRebind() async {
        let (fake, store, eventCal, remCal) = await makeHarness()
        let start = Date(timeIntervalSince1970: 1_700_000_000)

        // 1. Delete a completed reminder with geofence alarm + custom recurrence rules, then undo.
        let rem = EKReminder(eventStore: fake)
        rem.calendar = remCal
        rem.title = "Geo Reminder"
        rem.location = "HQ"
        var greg = Calendar(identifier: .gregorian)
        greg.timeZone = .current
        var due = greg.dateComponents([.year, .month, .day, .hour, .minute], from: start)
        due.calendar = greg
        due.timeZone = .current
        rem.dueDateComponents = due
        rem.startDateComponents = due
        rem.priority = 3
        rem.isCompleted = true
        rem.completionDate = start.addingTimeInterval(-120)
        let geo = EKAlarm(relativeOffset: -600)
        let loc = EKStructuredLocation(title: "HQ")
        loc.geoLocation = CLLocation(latitude: 31.2, longitude: 121.5)
        loc.radius = 150
        geo.structuredLocation = loc
        geo.proximity = .enter
        rem.alarms = [geo]
        let rule1 = EKRecurrenceRule(
            recurrenceWith: .weekly,
            interval: 1,
            daysOfTheWeek: [EKRecurrenceDayOfWeek(.monday), EKRecurrenceDayOfWeek(.friday)],
            daysOfTheMonth: nil,
            monthsOfTheYear: nil,
            weeksOfTheYear: nil,
            daysOfTheYear: nil,
            setPositions: nil,
            end: EKRecurrenceEnd(occurrenceCount: 5)
        )
        let rule2 = EKRecurrenceRule(recurrenceWith: .yearly, interval: 2, end: nil)
        rem.recurrenceRules = [rule1, rule2]
        fake.savedReminders[rem.calendarItemIdentifier] = rem
        try! fake.commit()

        let remRef = MobileItemRef(kind: .reminder, id: rem.calendarItemIdentifier, start: start, title: rem.title)
        try! store.delete(remRef, futureOccurrences: false)
        precondition(fake.savedReminders.isEmpty, "Reminder must be deleted")
        await store.undo()
        let restoredRem = fake.savedReminders.values.first!
        precondition(
            restoredRem.isCompleted &&
            restoredRem.completionDate == start.addingTimeInterval(-120) &&
            restoredRem.priority == 3 &&
            restoredRem.location == "HQ" &&
            restoredRem.recurrenceRules?.count == 2 &&
            restoredRem.alarms?.first?.structuredLocation?.radius == 150 &&
            restoredRem.alarms?.first?.proximity == .enter,
            "Undoing reminder deletion must preserve completion, priority, location, custom rules, and geofence alarm"
        )

        // 2. Create -> delete -> undo delete (new ID assigned) -> undo create (must remove rebound item).
        let createDraft = AIProposedItem(
            operation: .create,
            kind: .event,
            title: "Rebind Target",
            startDate: start,
            endDate: start.addingTimeInterval(3600),
            calendarID: eventCal.calendarIdentifier,
            calendarTitle: eventCal.title
        )
        try! store.applyBatchChanges([createDraft])
        let createdEvent = fake.savedEvents.values.first { $0.title == "Rebind Target" }!
        let createdRef = MobileItemRef(kind: .event, id: createdEvent.calendarItemIdentifier, start: start, title: "Rebind Target")
        try! store.delete(createdRef, futureOccurrences: false)
        precondition(fake.savedEvents.values.filter { $0.title == "Rebind Target" }.isEmpty)

        // Recreate during undo produces a brand-new EKEvent instance with a new calendarItemIdentifier.
        await store.undo()
        let recreated = fake.savedEvents.values.first { $0.title == "Rebind Target" }!
        precondition(recreated.calendarItemIdentifier != createdRef.id, "Recreated EKEvent has a fresh identifier")

        // Second undo (undoing the original create) must find and remove the recreated event via rebound identity.
        await store.undo()
        precondition(fake.savedEvents.values.filter { $0.title == "Rebind Target" }.isEmpty,
                     "Multi-level undo must rebind the earlier create undo entry to the recreated item's new ID")
    }

    private static func checkRecurringReminderCompletionUndo() async {
        let (fake, store, _, remCal) = await makeHarness()
        let day1 = Date(timeIntervalSince1970: 1_700_000_400)
        let day2 = day1.addingTimeInterval(86_400)
        var greg = Calendar(identifier: .gregorian)
        greg.timeZone = .current
        var due1 = greg.dateComponents([.year, .month, .day, .hour, .minute], from: day1)
        due1.calendar = greg
        due1.timeZone = .current
        var due2 = greg.dateComponents([.year, .month, .day, .hour, .minute], from: day2)
        due2.calendar = greg
        due2.timeZone = .current

        let rem = EKReminder(eventStore: fake)
        rem.calendar = remCal
        rem.title = "Daily Vitamin"
        rem.dueDateComponents = due1
        rem.startDateComponents = due1
        rem.alarms = [EKAlarm(absoluteDate: day1.addingTimeInterval(-300))]
        rem.recurrenceRules = [EKRecurrenceRule(recurrenceWith: .daily, interval: 1, end: EKRecurrenceEnd(occurrenceCount: 5))]
        fake.savedReminders[rem.calendarItemIdentifier] = rem
        try! fake.commit()

        fake.advanceOnSaveReminderID = rem.calendarItemIdentifier
        fake.advancedDueComponents = due2

        let agendaItem = MobileAgendaItem(
            id: "rem-\(rem.calendarItemIdentifier)",
            targetIdentifier: rem.calendarItemIdentifier,
            kind: .reminder,
            title: rem.title,
            day: greg.startOfDay(for: day1),
            startDate: day1,
            endDate: day1,
            isAllDay: false,
            isRealAllDay: false,
            hasTime: true,
            calendarID: remCal.calendarIdentifier,
            calendarTitle: remCal.title,
            colorRGB: [0.2, 0.5, 0.9]
        )
        store.toggleReminderCompletion(agendaItem)
        precondition(fake.savedReminders.count == 2 && !rem.isCompleted && rem.dueDateAndHasTime?.date == day2 &&
                     rem.recurrenceRules?.first?.recurrenceEnd?.occurrenceCount == 4,
                     "Simulated EventKit completion must advance the recurring reminder and save a completed copy")

        await store.undo()
        precondition(
            fake.savedReminders.count == 1 &&
            !rem.isCompleted &&
            rem.dueDateAndHasTime?.date == day1 &&
            rem.recurrenceRules?.first?.recurrenceEnd?.occurrenceCount == 5 &&
            rem.alarms?.first?.absoluteDate == day1.addingTimeInterval(-300),
            "Undoing a completed repeating reminder must remove the copy and restore due date, count, and alarm"
        )
    }

    private static func checkSingleSlotReminderFetchAndFailure() async {
        let (fake, store, _, _) = await makeHarness()
        while fake.cancelledTokens.count > 0 || store.lastError != nil { await Task.yield() }
        // Let any initial reloadAll() reminder fetch finish settling on @MainActor.
        await Task.yield()
        await Task.yield()
        fake.autoCompleteReminderFetches = false
        fake.pendingReminderFetches.removeAll()
        fake.cancelledTokens.removeAll()

        await withCheckedContinuation { started in
            fake.onReminderFetch = {
                fake.onReminderFetch = nil
                started.resume()
            }
            store.reloadVisibleRange()
        }
        await withCheckedContinuation { started in
            fake.onReminderFetch = {
                fake.onReminderFetch = nil
                started.resume()
            }
            store.reloadVisibleRange()
        }
        precondition(fake.cancelledTokens.count == 1 && fake.pendingReminderFetches.count == 2,
                     "Starting a newer refresh must immediately cancel the prior reminder fetch token")

        // Stale callback must be ignored; latest nil callback must report an error.
        fake.pendingReminderFetches[0].1(nil)
        await Task.yield()
        await Task.yield()
        precondition(store.lastError == nil, "Superseded reminder fetch callback must be ignored")
        fake.pendingReminderFetches[1].1(nil)
        while store.lastError == nil { await Task.yield() }
        precondition(store.lastError != nil, "A nil reminder fetch on the active generation must surface an error")
    }
}

@main struct MobileEventStoreCheckMain {
    static func main() async {
        await MobileEventStoreCheck.run()
    }
}
