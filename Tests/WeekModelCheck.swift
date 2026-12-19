import Foundation

@main
struct WeekModelCheck {
    static func main() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        calendar.firstWeekday = 1 // System preference must not change Monday-first output.
        let formatter = ISO8601DateFormatter()
        func instant(_ value: String) -> Date { formatter.date(from: value)! }

        let sunday = instant("2026-10-25T12:00:00-07:00")
        let days = WeekDates.days(containing: sunday, weekStart: 1, calendar: calendar)
        assert(WeekDates.key(days[0], calendar: calendar) == "2026-10-19")
        assert(WeekDates.key(days[6], calendar: calendar) == "2026-10-25")
        let newYear = WeekDates.days(containing: instant("2027-01-01T12:00:00-08:00"), weekStart: 1, calendar: calendar)
        assert(WeekDates.key(newYear[0], calendar: calendar) == "2026-12-28")
        assert(WeekDates.key(newYear[6], calendar: calendar) == "2027-01-03")

        let sundayStart = WeekDates.days(containing: sunday, weekStart: 0, calendar: calendar)
        assert(WeekDates.key(sundayStart[0], calendar: calendar) == "2026-10-25")
        assert(WeekDates.key(sundayStart[6], calendar: calendar) == "2026-10-31")
        let wednesdayStart = WeekDates.days(containing: instant("2026-10-22T12:00:00-07:00"), weekStart: 3, calendar: calendar)
        assert(WeekDates.key(wednesdayStart[0], calendar: calendar) == "2026-10-21")
        assert(WeekDates.key(wednesdayStart[6], calendar: calendar) == "2026-10-27")

        let noon = instant("2026-03-07T12:00:00-08:00")
        assert(WeekDates.timelineDates(from: noon, calendar: calendar).count == 1, "An hourly reload covers no midnight")
        let springDay = calendar.startOfDay(for: instant("2026-03-08T00:30:00-08:00"))
        let nextSpringMidnight = calendar.date(byAdding: .day, value: 1, to: springDay)!
        assert(nextSpringMidnight.timeIntervalSince(springDay) == 23 * 3600, "DST must advance by a local day, not 24 hours")
        let nearMidnight = instant("2026-10-25T23:30:00-07:00")
        let rolled = WeekDates.timelineDates(from: nearMidnight, calendar: calendar)
        assert(rolled.contains(calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: nearMidnight))!),
               "A midnight inside the reload window still rolls the displayed day")
        assert(WeekDates.capacity(height: 148) == 4)
        assert(WeekDates.capacity(height: 1000) == 4, "Never show more than four events per day")
        assert(WeekDates.capacity(height: 30) == 0)
        assert(WeekDates.capacity(height: 148, compact: false) == 2)
        assert(WeekDates.capacity(height: 300, compact: false) == 4)
        let end = instant("2026-10-21T02:00:00-07:00")
        let overnight = WeekEvent(id: "night", title: "Overnight", start: instant("2026-10-20T22:00:00-07:00").timeIntervalSince1970,
                                  end: end.timeIntervalSince1970, allDay: false, spansDay: false,
                                  startsHere: false, endsHere: true, continues: false, color: [])
        let timeFormatter = DateFormatter()
        timeFormatter.timeStyle = .short
        assert(overnight.timeLabel == "→ " + timeFormatter.string(from: end))
        assert(WeekDates.link(days[0], calendar: calendar).absoluteString == "itsycal-week://date/2026-10-19?widget=1")

        let monday = days[0]
        let coverageEnd = calendar.date(byAdding: .day, value: 14, to: monday)!
        let buckets = Dictionary(uniqueKeysWithValues: days.map { (WeekDates.key($0, calendar: calendar), [WeekEvent]()) })
        let good = WeekSnapshot(version: 2, generatedAt: sunday.timeIntervalSince1970, timeZone: calendar.timeZone.identifier,
                                start: monday.timeIntervalSince1970, end: coverageEnd.timeIntervalSince1970, status: "ready", weekStart: 1, days: buckets)
        func weekIssue(_ snapshot: WeekSnapshot, _ date: Date, _ cal: Calendar = calendar) -> String? {
            snapshot.message(for: .week, containing: date, calendar: cal)
        }
        assert(weekIssue(good, sunday) == nil)
        let nextSunday = calendar.date(byAdding: .day, value: 7, to: sunday)!
        assert(weekIssue(good, nextSunday) != nil, "Missing buckets must not become an empty week")
        let later = calendar.date(byAdding: .day, value: 14, to: sunday)!
        assert(weekIssue(good, later) != nil, "Missing data must not become an empty week")
        var otherZone = calendar
        otherZone.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        assert(weekIssue(good, sunday, otherZone) != nil)

        // Month grids: whole weeks, starting on the configured weekday.
        let november = MonthDates.grid(containing: instant("2026-11-15T12:00:00-08:00"), weekStart: 1, calendar: calendar)
        assert(november.count == 6 && november.allSatisfy { $0.count == 7 })
        assert(WeekDates.key(november[0][0], calendar: calendar) == "2026-10-26")
        assert(WeekDates.key(november[5][6], calendar: calendar) == "2026-12-06")
        let february = MonthDates.grid(containing: instant("2027-02-10T12:00:00-08:00"), weekStart: 1, calendar: calendar)
        assert(february.count == 4, "Feb 2027 starts on Monday: exactly four rows")
        let sundayFirst = MonthDates.grid(containing: instant("2026-11-15T12:00:00-08:00"), weekStart: 0, calendar: calendar)
        assert(WeekDates.key(sundayFirst[0][0], calendar: calendar) == "2026-11-01" && sundayFirst.count == 5)
        // Extra large: ~267 pt of grid gives 4 / 3 / 2 event rows for 4 / 5 / 6-week months.
        assert([4, 5, 6].map { MonthLayout.eventRows(cellHeight: 267.0 / Double($0)) } == [4, 3, 2])
        assert(MonthLayout.eventRows(cellHeight: 10) == 0)

        // Next-period view: one period ahead, expires, and is a timeline boundary.
        let navigation = PeriodNavigation.next(.week, from: sunday, calendar: calendar)
        assert(!WidgetPeriod.week.isSame(navigation.shown(at: sunday), as: sunday, weekStart: 1, calendar: calendar))
        assert(WidgetPeriod.week.isSame(nextSunday, as: navigation.shown(at: sunday), weekStart: 1, calendar: calendar))
        assert(navigation.shown(at: navigation.until) == navigation.until, "Expired navigation returns to the current period")
        let navigated = WeekDates.timelineDates(from: sunday, calendar: calendar, navigation: navigation)
        assert(navigated.count == 2 && navigated.contains(navigation.until) && navigated == navigated.sorted())
        assert(WeekDates.timelineDates(from: navigation.until, calendar: calendar, navigation: navigation).count == 1)
        // A click just before the week starts keeps that absolute week, which then is the current week.
        let lateSunday = instant("2026-10-25T23:55:00-07:00")
        let earlyMonday = instant("2026-10-26T00:05:00-07:00")
        let late = PeriodNavigation.next(.week, from: lateSunday, calendar: calendar).shown(at: earlyMonday)
        assert(WidgetPeriod.week.isSame(late, as: earlyMonday, weekStart: 1, calendar: calendar))
        // Next month from Jan 31 is February, not March.
        let january31 = instant("2027-01-31T12:00:00-08:00")
        assert(calendar.component(.month, from: PeriodNavigation.next(.month, from: january31, calendar: calendar).target) == 2)

        // › is offered only when every bucket of the next period is present and the snapshot is ready.
        assert(!PeriodNavigation.canShowNext(.week, snapshot: nil, today: sunday, calendar: calendar))
        assert(!PeriodNavigation.canShowNext(.week, snapshot: good, today: sunday, calendar: calendar))
        assert(!PeriodNavigation.canShowNext(.month, snapshot: good, today: sunday, calendar: calendar))
        let full = WeekSnapshot.preview(at: sunday, calendar: calendar)
        assert(PeriodNavigation.canShowNext(.week, snapshot: full, today: sunday, calendar: calendar))
        assert(PeriodNavigation.canShowNext(.month, snapshot: full, today: sunday, calendar: calendar))
        assert(full.message(for: .month, containing: sunday, calendar: calendar) == nil)
        let denied = WeekSnapshot(version: 2, generatedAt: full.generatedAt, timeZone: full.timeZone, start: full.start,
                                  end: full.end, status: "permission", weekStart: 1, days: full.days)
        assert(!PeriodNavigation.canShowNext(.week, snapshot: denied, today: sunday, calendar: calendar))
        // The month view needs the trailing days of next month's grid, not just the month itself.
        var trimmed = full.days
        let nextMonthDays = WidgetPeriod.month.days(containing: WidgetPeriod.month.next(after: sunday, calendar: calendar),
                                                    weekStart: 1, calendar: calendar)
        trimmed[WeekDates.key(nextMonthDays.last!, calendar: calendar)] = nil
        let gap = WeekSnapshot(version: 2, generatedAt: full.generatedAt, timeZone: full.timeZone, start: full.start,
                               end: full.end, status: "ready", weekStart: 1, days: trimmed)
        assert(!PeriodNavigation.canShowNext(.month, snapshot: gap, today: sunday, calendar: calendar))

        // Field names and types written by Itsycal/WeekSnapshot.m.
        let written = """
        {"version":2,"generatedAt":1.5,"timeZone":"America/Los_Angeles","start":0,"end":1,"status":"ready",
         "weekStart":1,"days":{"2026-10-19":[{"id":"e/1","title":"T","start":0,"end":1,"allDay":false,
         "spansDay":false,"startsHere":true,"endsHere":false,"continues":false,"color":[0.1,0.2,0.3]}]}}
        """
        let decoded = try JSONDecoder().decode(WeekSnapshot.self, from: Data(written.utf8))
        assert(decoded.days["2026-10-19"]?.first?.title == "T")

        // Past-time dimming on today & timeline entries for today's upcoming event end times.
        let todayNoon = instant("2026-10-25T12:00:00-07:00")
        let endedMorning = WeekEvent(id: "m", title: "Morning", start: instant("2026-10-25T09:00:00-07:00").timeIntervalSince1970,
                                     end: instant("2026-10-25T10:00:00-07:00").timeIntervalSince1970, allDay: false, spansDay: false,
                                     startsHere: true, endsHere: false, continues: false, color: [1, 0, 0])
        let afternoonEnd = instant("2026-10-25T12:30:00-07:00")
        let upcomingAfternoon = WeekEvent(id: "a", title: "Afternoon", start: instant("2026-10-25T12:10:00-07:00").timeIntervalSince1970,
                                          end: afternoonEnd.timeIntervalSince1970, allDay: false, spansDay: false,
                                          startsHere: true, endsHere: false, continues: false, color: [0, 1, 0])
        assert(endedMorning.isEndedOnDay(at: todayNoon) && !upcomingAfternoon.isEndedOnDay(at: todayNoon))
        assert(upcomingAfternoon.isEndedOnDay(at: afternoonEnd))
        let tomorrowEnd = instant("2026-10-26T10:00:00-07:00")
        let tomorrow = WeekEvent(id: "tomorrow", title: "Tomorrow", start: instant("2026-10-26T09:00:00-07:00").timeIntervalSince1970,
                                 end: tomorrowEnd.timeIntervalSince1970, allDay: false, spansDay: false,
                                 startsHere: true, endsHere: false, continues: false, color: [0, 0, 1])
        var daysWithToday = good.days
        daysWithToday["2026-10-25"] = [endedMorning, upcomingAfternoon]
        daysWithToday["2026-10-26"] = [tomorrow]
        let snapWithToday = WeekSnapshot(version: 2, generatedAt: good.generatedAt, timeZone: good.timeZone, start: good.start, end: good.end, status: "ready", weekStart: 1, days: daysWithToday)
        // The archive limit is per rendered timeline, and WidgetKit asks for one
        // timeline per family. Every supported size must stay inside the window.
        let sizes: [(WidgetPeriod, Bool, Double)] = [
            (.week, true, 164),   // Mac/iOS medium
            (.week, false, 344),  // Mac/iPad extra large
            (.month, false, 344)  // Mac/iPad extra large; iOS large uses the same window
        ]
        for (period, compact, height) in sizes {
            let dates = WeekDates.timelineDates(from: todayNoon, calendar: calendar, snapshot: snapWithToday,
                                                period: period, compact: compact, widgetHeight: height)
            assert(dates.allSatisfy { $0.timeIntervalSince(todayNoon) <= WeekDates.reloadInterval },
                   "No size may pre-render past the reload")
            assert(dates.contains(afternoonEnd), "An end inside the window still dims on every size")
            assert(!dates.contains(tomorrowEnd), "Ends after the next reload are not pre-rendered")
        }

        // Overflow rows cannot change the widget's pixels, so they must not
        // spend timeline entries. Keep snapshot contents/counts intact.
        let allDay = WeekEvent(id: "all-day", title: "All day", start: todayNoon.timeIntervalSince1970,
                               end: afternoonEnd.timeIntervalSince1970, allDay: true, spansDay: true,
                               startsHere: true, endsHere: false, continues: false, color: [])
        let timedRows = (1...5).map { offset in
            WeekEvent(id: "row-\(offset)", title: "Row \(offset)", start: todayNoon.timeIntervalSince1970,
                      end: todayNoon.addingTimeInterval(Double(offset) * 60).timeIntervalSince1970,
                      allDay: false, spansDay: false, startsHere: true, endsHere: false, continues: false, color: [])
        }
        func timeline(_ events: [WeekEvent], period: WidgetPeriod, compact: Bool = false, height: Double = 344,
                      navigation: PeriodNavigation? = nil) -> [Date] {
            let snapshot = WeekSnapshot(version: 2, generatedAt: good.generatedAt, timeZone: good.timeZone,
                                        start: good.start, end: good.end, status: "ready", weekStart: 1,
                                        days: ["2026-10-25": events])
            return WeekDates.timelineDates(from: todayNoon, calendar: calendar, navigation: navigation, snapshot: snapshot,
                                           period: period, compact: compact, widgetHeight: height)
        }
        let layouts: [(WidgetPeriod, Bool, Double, Int)] = [(.week, true, 164, 3), (.week, false, 344, 4), (.month, false, 344, 3)]
        for (period, compact, height, count) in layouts {
            let visible = timeline(timedRows, period: period, compact: compact, height: height)
            assert(visible.count == 1 + count, "Schedule only rows that fit, using the same geometry as rendering")
            assert(visible.contains(Date(timeIntervalSince1970: timedRows[count - 1].end)))
            assert(!visible.contains(Date(timeIntervalSince1970: timedRows[count].end)))
            let hidden = timeline(Array(repeating: allDay, count: 4) + timedRows, period: period, compact: compact, height: height)
            assert(hidden.count == 1, "All-day rows hiding timed overflow need no end-time renders")
        }
        let nextWeekTimeline = timeline(timedRows, period: .week, navigation: navigation)
        assert(nextWeekTimeline.count == 2 && nextWeekTimeline.contains(navigation.until),
               "Ends while another week is shown need no render; returning to this week updates dimming")

        print("WeekModel checks passed: week start, year boundary, DST, capacity, links, coverage, timezone, month grid, next-period view, past-event dimming and snapshot format")
    }
}
