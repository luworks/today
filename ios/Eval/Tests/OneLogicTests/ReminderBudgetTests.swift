import Foundation
import XCTest

@testable import TodayCore

final class ReminderBudgetTests: XCTestCase {
  private var cal: Calendar {
    var value = Calendar(identifier: .gregorian)
    value.timeZone = TimeZone(secondsFromGMT: 0)!
    return value
  }

  private func at(_ hour: Int, _ minute: Int = 0, _ second: Int = 0) -> Date {
    cal.date(
      from: DateComponents(year: 2026, month: 4, day: 1, hour: hour, minute: minute, second: second)
    )!
  }

  func testTryingAnUndatedTaskFirstDisplacesAnOccurrenceWithoutChangingCalendarScope() {
    let list = [
      GapFit.Reminder(minutes: 20, due: at(13), dueHasTime: true, repeats: true),
      GapFit.Reminder(minutes: 15, due: nil, dueHasTime: false),
      GapFit.Reminder(minutes: 10, due: at(18), dueHasTime: true),
      GapFit.Reminder(minutes: 25, due: nil, dueHasTime: false),
    ]
    let now = at(12)
    let budget = ReminderBudget(minutes: 30, now: now, calendar: cal)
    let plan = budget.preview(list, now: now, calendar: cal).plan
    XCTAssertEqual(plan.slots.map(\.index), [0, 2])
    XCTAssertEqual(plan.unknown, [3])
    let trial = budget.preview(list, now: now, calendar: cal, first: 1)
    XCTAssertEqual(trial.plan.slots.map(\.index), [1, 2])
    XCTAssertEqual(trial.plan.unplaced.map(\.index), [0])
    XCTAssertEqual(trial.plan.unplaced.first?.reason, .competingWork)
    XCTAssertEqual(trial.displaced, [0])
    let calendar = TimePreview(
      reminders: list, gaps: [budget.interval], range: budget.interval, now: now, calendar: cal)
    XCTAssertTrue(calendar.slots.isEmpty)
    XCTAssertTrue(calendar.unplaced.isEmpty)
    XCTAssertTrue(calendar.unknown.isEmpty)
  }

  func testAnInterruptionDoesNotRestartTheClock() {
    let budget = ReminderBudget(minutes: 15, now: at(12, 0, 12), calendar: cal)
    let list = [GapFit.Reminder(minutes: 15, due: nil, dueHasTime: false)]
    let initial = budget.preview(list, now: at(12, 0, 45), calendar: cal).plan
    XCTAssertEqual(initial.slots.first?.interval.end, at(12, 16))
    let later = budget.preview(list, now: at(12, 8), calendar: cal).plan
    XCTAssertEqual(later.freeMinutes, 8)
    XCTAssertTrue(later.slots.isEmpty)
    XCTAssertEqual(later.unplaced.first?.reason, .noOpening)
    XCTAssertEqual(budget.preview(list, now: at(12, 17), calendar: cal).plan.freeMinutes, 0)
  }

  func testElapsedAndTooLateAreDistinctAndDateOnlyStopsAtMidnight() {
    let now = at(23, 50)
    let list = [
      GapFit.Reminder(minutes: 5, due: at(23, 47), dueHasTime: true),
      GapFit.Reminder(minutes: 10, due: at(23, 55), dueHasTime: true),
      GapFit.Reminder(minutes: 10, due: at(0), dueHasTime: false),
      GapFit.Reminder(minutes: 15, due: at(0), dueHasTime: false),
    ]
    let budget = ReminderBudget(minutes: 30, now: now, calendar: cal)
    let plan = budget.preview(list, now: now, calendar: cal).plan
    XCTAssertEqual(plan.slots.map(\.index), [2])
    XCTAssertEqual(plan.unplaced.map(\.index), [0, 1, 3])
    XCTAssertEqual(plan.unplaced.map(\.reason), [.elapsed, .noOpening, .noOpening])
  }
}
