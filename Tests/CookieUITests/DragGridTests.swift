import Testing
import Foundation
import CoreGraphics
import CookieCore
@testable import CookieUI

@MainActor
struct DragGridTests {
    private func grid(_ month: CalendarMonth, firstWeekday: Int = 1) -> [CalendarDay] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.firstWeekday = firstWeekday
        return month.gridDays(calendar: calendar)
    }

    /// Lays the cells out as a 7-wide grid of 10-point squares, reporting
    /// each as the calendar does.
    private func report(_ days: [CalendarDay], of month: CalendarMonth, to drag: DragController) {
        for (i, day) in days.enumerated() {
            drag.reportCell(day, of: month, frame: CGRect(x: (i % 7) * 10, y: (i / 7) * 10, width: 10, height: 10))
        }
    }

    @Test func browsingMonthsKeepsOnlyTheShownGrid() {
        let november = CalendarMonth(year: 2026, month: 11)
        let navigation = DayNavigation(today: CalendarDay(year: 2026, month: 11, day: 15))
        let drag = DragController(navigation: navigation, store: TaskStore())
        var month = november
        var days = grid(month)
        drag.showGrid(days, of: month)
        report(days, of: month, to: drag)

        for _ in 0..<12 {
            let outgoing = month, outgoingDays = days
            month = month.adding(months: 1)
            navigation.showMonth(month)
            days = grid(month)
            drag.showGrid(days, of: month)
            report(days, of: month, to: drag)
            // The outgoing grid, still sliding away, reports frames shifted
            // off to the side; none of them may land.
            for day in outgoingDays {
                drag.reportCell(day, of: outgoing, frame: CGRect(x: -500, y: 0, width: 10, height: 10))
            }
            #expect(Set(drag.cellFrames.keys) == Set(days))
            #expect(drag.cellFrames.values.allSatisfy { $0.minX >= 0 })
        }
        // A point on the first cell is that grid's first day.
        #expect(drag.calendarDay(at: CGPoint(x: 5, y: 5)) == days[0])
    }

    @Test func aNewFirstWeekdayReplacesTheGridInTheSameMonth() {
        let october = CalendarMonth(year: 2026, month: 10)
        let navigation = DayNavigation(today: CalendarDay(year: 2026, month: 10, day: 15))
        let drag = DragController(navigation: navigation, store: TaskStore())
        let sundayFirst = grid(october, firstWeekday: 1)
        drag.showGrid(sundayFirst, of: october)
        report(sundayFirst, of: october, to: drag)

        let mondayFirst = grid(october, firstWeekday: 2)
        #expect(mondayFirst != sundayFirst)
        drag.showGrid(mondayFirst, of: october)
        report(mondayFirst, of: october, to: drag)

        #expect(Set(drag.cellFrames.keys) == Set(mondayFirst))
        // Every cell hits the day laid out there now, including a day only
        // the new layout shows.
        for (i, day) in mondayFirst.enumerated() {
            let center = CGPoint(x: (i % 7) * 10 + 5, y: (i / 7) * 10 + 5)
            #expect(drag.calendarDay(at: center) == day)
        }
        #expect(!Set(mondayFirst).subtracting(sundayFirst).isEmpty)
    }
}
