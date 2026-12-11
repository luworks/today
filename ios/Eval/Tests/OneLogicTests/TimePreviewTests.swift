import Foundation
import XCTest

@testable import TodayCore

final class TimePreviewTests: XCTestCase {
  private var cal: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
    return calendar
  }

  private func at(_ h: Int, _ m: Int = 0, day: Int = 7) -> Date {
    cal.date(from: DateComponents(year: 2026, month: 3, day: day, hour: h, minute: m))!
  }

  private func task(_ minutes: Int, by due: Date? = nil, flagged: Bool = false) -> GapFit.Reminder {
    GapFit.Reminder(minutes: minutes, due: due ?? at(0), dueHasTime: due != nil, flagged: flagged)
  }

  private var today: DateInterval { DateInterval(start: at(0), end: at(0, day: 8)) }

  func testCannotSpendAnOpeningTwiceAndTryingFirstShowsTheCost() {
    let inputs = [task(45, by: at(10)), task(30, flagged: true), task(15)]
    let gaps = [DateInterval(start: at(9), end: at(10))]
    let normal = TimePreview(reminders: inputs, gaps: gaps, range: today, now: at(9), calendar: cal)
    XCTAssertEqual(normal.slots.map(\.index), [0, 2])
    XCTAssertEqual(
      normal.slots.map(\.interval),
      [
        DateInterval(start: at(9), end: at(9, 45)), DateInterval(start: at(9, 45), end: at(10)),
      ])
    XCTAssertEqual(normal.unplaced, [.init(index: 1, longestMinutes: 15, reason: .competingWork)])
    let trial = TimePreview(
      reminders: inputs, gaps: gaps, range: today, now: at(9), calendar: cal, first: 1)
    XCTAssertEqual(trial.slots.map(\.index), [1, 2])
    XCTAssertEqual(trial.unplaced, [.init(index: 0, longestMinutes: 30, reason: .competingWork)])
    XCTAssertEqual(inputs[0].due, at(10))
    XCTAssertEqual(inputs[1].due, at(0))
  }

  func testFragmentedTimeUnknownLengthsAndRepeatedItemsStayDistinct() {
    var repeating = task(10)
    repeating.repeats = true
    let preview = TimePreview(
      reminders: [task(90), task(25), task(0), repeating, task(45, by: at(10, 45))],
      gaps: [
        DateInterval(start: at(10), end: at(10, 45)),
        DateInterval(start: at(9), end: at(9, 45)),
      ], range: today, now: at(8), calendar: cal)
    XCTAssertEqual(preview.freeMinutes, 90)
    XCTAssertEqual(preview.unplaced, [.init(index: 0, longestMinutes: 45, reason: .noOpening)])
    XCTAssertEqual(preview.slots.map(\.index), [4])
    XCTAssertEqual(preview.unknown, [1, 2])
  }

  func testAnUndatedReminderOnlyParticipatesWhenChosenAndCannotMoveAnOverdueDeadline() {
    let undated = GapFit.Reminder(minutes: 30, due: nil, dueHasTime: false)
    let inputs = [undated, task(15, by: at(9)), task(10, by: at(0, day: 8))]
    let gaps = [DateInterval(start: at(10), end: at(11))]
    let normal = TimePreview(
      reminders: inputs, gaps: gaps, range: today, now: at(10), calendar: cal)
    XCTAssertTrue(normal.slots.isEmpty)
    XCTAssertEqual(normal.unplaced, [.init(index: 1, longestMinutes: 0, reason: .elapsed)])
    let picked = TimePreview(
      reminders: inputs, gaps: gaps, range: today, now: at(10), calendar: cal, selected: 0)
    XCTAssertEqual(picked.slots.map(\.index), [0])
    XCTAssertNil(inputs[0].due)
  }

  func testUpcomingDaysRespectLocalTimeThroughDSTAndOvernightEvents() throws {
    let range = try XCTUnwrap(
      TimePreview.range(from: at(0, day: 6), days: 3, now: at(20), calendar: cal))
    XCTAssertEqual(range.start, at(0))
    XCTAssertEqual(range.end, at(0, day: 10))
    XCTAssertEqual(range.duration, 71 * 3600)
    let gaps = TimePreview.gaps(
      in: range,
      busy: [
        DateInterval(start: at(20, 30), end: at(10, day: 8)),
        DateInterval(start: at(9, day: 8), end: at(11, day: 8)),
        DateInterval(start: at(12, day: 8), duration: 0),
      ], now: at(20), calendar: cal)
    XCTAssertEqual(
      gaps,
      [
        DateInterval(start: at(20), end: at(20, 30)),
        DateInterval(start: at(11, day: 8), end: at(21, day: 8)),
        DateInterval(start: at(8, day: 9), end: at(21, day: 9)),
      ])
    let preview = TimePreview(
      reminders: [task(45), task(60, by: at(12, day: 8))], gaps: gaps, range: range, now: at(20),
      calendar: cal)
    XCTAssertEqual(preview.unplaced, [.init(index: 0, longestMinutes: 30, reason: .noOpening)])
    XCTAssertEqual(
      preview.slots,
      [.init(index: 1, interval: DateInterval(start: at(11, day: 8), end: at(12, day: 8)))])
  }

  func testPartialMinutesCannotMakeAnExactFitAndEarlierTimeIsNeverOffered() throws {
    let now = at(9, 30).addingTimeInterval(1)
    let busy = [DateInterval(start: at(10), end: at(21))]
    XCTAssertTrue(
      DaySchedule.freeGaps(busy: busy, day: at(0), now: now, minimum: 30, calendar: cal).isEmpty)
    let old = DateInterval(start: at(9), end: at(10))
    let summary = try XCTUnwrap(
      GapFit.conclusion(reminders: [task(30)], gaps: [old], now: now, calendar: cal))
    XCTAssertEqual(summary.kind, .tooLong(index: 0, minutes: 30))
    let preview = TimePreview(
      reminders: [task(30), task(29)], gaps: [old, old], range: today, now: now, calendar: cal)
    XCTAssertEqual(preview.freeMinutes, 29)
    XCTAssertEqual(
      preview.slots, [.init(index: 1, interval: DateInterval(start: at(9, 31), end: at(10)))])
  }

  func testAttachedReminderKeepsDateOnlyAndUnknownEffortWhileEventsKeepExactDuration() {
    let subject = AskSubject(kind: .reminder, title: "Call", start: at(0), minutes: 25)
    let text = subject.contextLine(calendar: cal)
    XCTAssertTrue(text.contains("due Saturday 2026-03-07"))
    XCTAssertTrue(text.contains("effort unknown"))
    XCTAssertFalse(text.contains("00:00"))
    XCTAssertFalse(text.contains("25 min"))
    let event = AskSubject(kind: .event, title: "Call", start: at(0), minutes: 25)
    XCTAssertTrue(event.whenLabel(calendar: cal).contains("00:00, 25 min"))
  }

  func testShorterSuggestionCanLeaveTheOnlyHourToWorkThatNeedsIt() {
    let inputs = [task(30, by: at(11)), task(60, by: at(12))]
    let gaps = [
      DateInterval(start: at(9), end: at(10)),
      DateInterval(start: at(10, 30), end: at(11)),
    ]
    let plan = TimePreview(reminders: inputs, gaps: gaps, range: today, now: at(9), calendar: cal)
    XCTAssertTrue(plan.unplaced.isEmpty)
    XCTAssertEqual(plan.slots.map(\.index), [1, 0])
    XCTAssertEqual(plan.slots.map(\.interval), gaps)
    XCTAssertEqual(plan.startBy, [0: at(10, 30), 1: at(9)])
    let pinned = TimePreview(
      reminders: inputs, gaps: gaps, range: today, now: at(9), calendar: cal, first: 0)
    XCTAssertEqual(pinned.slots.map(\.index), [0])
    XCTAssertEqual(pinned.unplaced.map(\.index), [1])
  }

  func testAnEarlierDeadlineCannotBeSacrificedToRepairAnotherSlot() {
    let plan = TimePreview(
      reminders: [task(30, by: at(10, 59)), task(60, by: at(12))],
      gaps: [
        DateInterval(start: at(9), end: at(10)), DateInterval(start: at(10, 30), end: at(11)),
      ],
      range: today, now: at(9), calendar: cal)
    XCTAssertEqual(plan.slots.map(\.index), [0])
    XCTAssertEqual(plan.unplaced.map(\.index), [1])
    XCTAssertEqual(plan.startBy[0], at(9, 30))
  }

  func testStartByProtectsOtherWorkAndRoundsDownAtAFractionalBoundary() {
    let plan = TimePreview(
      reminders: [task(15, by: at(10)), task(30, by: at(10, 15)), task(20, by: at(14))],
      gaps: [
        DateInterval(start: at(9), end: at(10).addingTimeInterval(55)),
        DateInterval(start: at(11), end: at(13)),
      ], range: today, now: at(9), calendar: cal)
    XCTAssertEqual(plan.startBy[0], at(9, 15))
    XCTAssertEqual(plan.startBy[1], at(9, 30))
    XCTAssertEqual(plan.startBy[2], at(12, 40))
  }

  func testRepairPreservesUniquenessAndAllDeadlinesAcrossSmallCalendars() {
    for firstLength in [15, 30, 45, 60, 75] {
      for secondLength in [10, 15, 30, 45, 60] {
        let inputs = [
          task(firstLength, by: at(11)), task(secondLength, by: at(12)),
          task(15, by: at(12)), task(60, by: at(13)), task(20, by: at(14)),
        ]
        let gaps = [
          DateInterval(start: at(9), end: at(10)), DateInterval(start: at(10, 30), end: at(11)),
          DateInterval(start: at(11, 30), end: at(12, 20)),
        ]
        let plan = TimePreview(
          reminders: inputs, gaps: gaps, range: today, now: at(9), calendar: cal)
        XCTAssertEqual(
          (plan.slots.map(\.index) + plan.unplaced.map(\.index)).sorted(), Array(inputs.indices))
        var end = at(9)
        var latestEnd = at(9)
        for slot in plan.slots {
          let item = inputs[slot.index]
          XCTAssertGreaterThanOrEqual(slot.interval.start, end)
          XCTAssertLessThanOrEqual(slot.interval.end, item.due!)
          XCTAssertEqual(slot.interval.duration, Double(item.minutes) * 60)
          XCTAssertTrue(
            gaps.contains { $0.start <= slot.interval.start && slot.interval.end <= $0.end })
          let by = plan.startBy[slot.index]!
          XCTAssertGreaterThanOrEqual(by, slot.interval.start)
          XCTAssertGreaterThanOrEqual(by, latestEnd)
          latestEnd = by.addingTimeInterval(slot.interval.duration)
          XCTAssertTrue(gaps.contains { $0.start <= by && latestEnd <= $0.end })
          XCTAssertLessThanOrEqual(by.addingTimeInterval(slot.interval.duration), item.due!)
          end = slot.interval.end
        }
      }
    }
  }
}
