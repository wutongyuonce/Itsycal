import AppKit
import SwiftUI

/// Exercise the actual week/month views at an end-time boundary, using only
/// synthetic events. Colour bars let us check dimming without font snapshots.
@main
struct WidgetDimmingCheck {
    @MainActor static func main() {
        _ = NSApplication.shared
        let calendar = WeekDates.calendar
        let end = calendar.date(from: DateComponents(year: 2026, month: 11, day: 14, hour: 22))!
        let before = end.addingTimeInterval(-1)
        let preview = WeekSnapshot.preview(at: before, calendar: calendar)
        let day = calendar.startOfDay(for: end)
        let allDayEnd = calendar.date(byAdding: .day, value: 1, to: day)!
        var days = preview.days.mapValues { _ in [WeekEvent]() }
        days[WeekDates.key(day, calendar: calendar)] = [
            WeekEvent(id: "all-day", title: "All day", start: day.timeIntervalSince1970,
                      end: allDayEnd.timeIntervalSince1970, allDay: true, spansDay: true,
                      startsHere: true, endsHere: false, continues: false, color: [0, 1, 0]),
            WeekEvent(id: "timed", title: "Ends at 22:00", start: end.addingTimeInterval(-3600).timeIntervalSince1970,
                      end: end.timeIntervalSince1970, allDay: false, spansDay: false,
                      startsHere: true, endsHere: false, continues: false, color: [1, 0, 0])
        ]
        let snapshot = WeekSnapshot(version: 2, generatedAt: before.timeIntervalSince1970, timeZone: preview.timeZone,
                                    start: preview.start, end: preview.end, status: "ready", weekStart: 1, days: days)
        let views: [(String, CGSize, (Date) -> AnyView)] = [
            ("week medium", CGSize(width: 344, height: 164), {
                AnyView(WeekView(date: $0, shown: $0, snapshot: snapshot, compact: true))
            }),
            ("week extra large", CGSize(width: 704, height: 344), {
                AnyView(WeekView(date: $0, shown: $0, snapshot: snapshot, compact: false))
            }),
            ("month", CGSize(width: 704, height: 344), {
                AnyView(MonthView(date: $0, shown: $0, snapshot: snapshot))
            })
        ]
        for (name, size, view) in views {
            for dark in [false, true] {
                func colourEnergy(at date: Date) -> (red: Double, green: Double) {
                    let content = view(date).frame(width: size.width, height: size.height)
                        .background(dark ? Color.black : Color.white)
                        .environment(\.colorScheme, dark ? .dark : .light)
                    let renderer = ImageRenderer(content: content)
                    renderer.scale = 2
                    guard let image = renderer.nsImage,
                          let tiff = image.tiffRepresentation,
                          let bitmap = NSBitmapImageRep(data: tiff) else {
                        fatalError("Cannot render \(name)")
                    }
                    var red = 0.0, green = 0.0
                    for y in 0..<bitmap.pixelsHigh {
                        for x in 0..<bitmap.pixelsWide {
                            guard let colour = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else {
                                fatalError("Cannot read rendered pixel")
                            }
                            red += max(0, colour.redComponent - max(colour.greenComponent, colour.blueComponent))
                            green += max(0, colour.greenComponent - max(colour.redComponent, colour.blueComponent))
                        }
                    }
                    return (red, green)
                }
                let bright = colourEnergy(at: before)
                let dimmed = colourEnergy(at: end)
                assert(bright.red > 1 && bright.green > 1, "\(name) must actually draw both test events")
                assert(dimmed.red < bright.red * 0.85 && dimmed.red > bright.red * 0.25,
                       "\(name) must dim today's timed row at its exact end time")
                assert(abs(dimmed.green - bright.green) < bright.green * 0.01,
                       "\(name) must keep today's all-day row bright")
                print("Widget dimming passed: \(name), \(dark ? "dark" : "light")")
            }
        }
    }
}
