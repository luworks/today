import Foundation
import XCTest

@testable import TodayCore

final class HourOutlookTests: XCTestCase {
  private var calendar: Calendar {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 0)!
    return cal
  }

  private func at(_ minutes: Int) -> Date {
    Date(timeIntervalSince1970: Double(9 * 3600 + minutes * 60))
  }

  private func span(_ start: Int, _ end: Int) -> DateInterval {
    DateInterval(start: at(start), end: at(end))
  }

  func testMeetingChainStaysBookedUntilTheLastCallAndIgnoresPoints() {
    let hour = HourOutlook(
      now: at(0), dayEnd: at(900),
      busy: [span(50, 65), span(-5, 10), span(4, 50), span(70, 70), span(100, 110)])
    XCTAssertTrue(hour.isBusy)
    XCTAssertEqual(hour.minutes, 65)
    XCTAssertEqual(hour.boundary, at(65))
    XCTAssertEqual(hour.nextMeeting, at(100))
  }

  func testFreeTimeNeverRoundsUpOrInfersAvailabilityTomorrow() {
    let clock = at(0).addingTimeInterval(1)
    let hour = HourOutlook(now: clock, dayEnd: at(900), busy: [span(-5, 0), span(30, 60)])
    XCTAssertFalse(hour.isBusy)
    XCTAssertEqual(hour.minutes, 29)
    XCTAssertEqual(hour.boundary, at(30))
    XCTAssertEqual(HourOutlook(now: at(0), dayEnd: at(900), busy: []).minutes, 60)
    XCTAssertEqual(HourOutlook(now: at(895), dayEnd: at(900), busy: []).minutes, 5)
  }

  private func work(_ minutes: Int, due: Int) -> GapFit.Reminder {
    .init(minutes: minutes, due: at(due), dueHasTime: true)
  }

  func testCallDuringInterruptionCostsTimeOnlyOnce() {
    let tasks = [work(15, due: 20), work(30, due: 90), work(15, due: 90), work(25, due: 90)]
    let trial = TimeTrial(
      reminders: tasks, gaps: [span(0, 20), span(35, 90)], range: span(0, 100),
      now: at(0), calendar: calendar, selected: nil, first: nil,
      pause: WorkPause(opening: span(0, 20), minutes: 45))
    XCTAssertEqual(trial.resume, at(45))
    XCTAssertEqual(trial.displaced, [0])
    XCTAssertEqual(trial.delayed, [1: at(35), 2: at(65)])
    XCTAssertEqual(trial.plan.slots.map(\.interval), [span(45, 75), span(75, 90)])
    XCTAssertEqual(trial.plan.unknown, [3])
    XCTAssertEqual(trial.plan.freeMinutes, 45)
    XCTAssertEqual(tasks[0].due, at(20))
  }

  func testPrioritySwapIdentifiesTheActualTradeAndResetRestoresThePlan() {
    let tasks = [work(45, due: 50), work(30, due: 55), work(120, due: 60)]
    func trial(first: Int?) -> TimeTrial {
      TimeTrial(
        reminders: tasks, gaps: [span(0, 60)], range: span(0, 90),
        now: at(0), calendar: calendar, selected: nil, first: first, pause: nil)
    }
    XCTAssertEqual(trial(first: 1).displaced, [0])
    XCTAssertEqual(trial(first: 1).gained, [1])
    let reset = trial(first: nil)
    XCTAssertTrue(reset.displaced.isEmpty)
    XCTAssertEqual(reset.plan.slots.map(\.index), [0])
    XCTAssertEqual(reset.plan.unplaced.map(\.index), [1, 2])
  }

  func testTakingOnAReviewShowsThePromiseItCostsAndRemovalRestoresIt() {
    for due in [nil, at(1500)] {
      let review = GapFit.Reminder(minutes: 30, due: due, dueHasTime: due != nil)
      let tasks = [work(45, due: 60), review, work(90, due: 60)]
      func preview(_ choice: Int?, pause: WorkPause? = nil) -> TimeTrial {
        TimeTrial(
          reminders: tasks, gaps: [span(0, 60)], range: span(0, 90),
          now: at(0), calendar: calendar, selected: choice, first: choice, pause: pause)
      }
      let trying = preview(1)
      XCTAssertEqual(trying.plan.slots.map(\.index), [1])
      XCTAssertEqual(trying.displaced, [0])
      XCTAssertEqual(trying.previousStarts, [0: at(0)])
      XCTAssertEqual(trying.gained, [1])
      let delayed = preview(1, pause: WorkPause(opening: span(0, 60), minutes: 15))
      XCTAssertEqual(delayed.delayed, [1: at(0)])
      XCTAssertTrue(delayed.displaced.isEmpty)
      let restored = preview(nil)
      XCTAssertEqual(restored.plan.slots.map(\.index), [0])
      XCTAssertEqual(restored.plan.unplaced.map(\.index), [2])
      XCTAssertEqual(tasks[1].due, due)
    }
  }

  func testExtraWorkInDeadlineOrderIsComparedToTheOriginalPlan() {
    let tasks = [
      work(15, due: 30), GapFit.Reminder(minutes: 30, due: nil, dueHasTime: false),
      work(15, due: -30),
    ]
    let extra = TimeTrial(
      reminders: tasks, gaps: [span(0, 60)], range: span(0, 90), now: at(0),
      calendar: calendar, selected: 1, first: nil, pause: nil)
    XCTAssertEqual(extra.gained, [1])
    XCTAssertEqual(extra.plan.slots.map(\.index), [0, 1])
    XCTAssertEqual(extra.plan.slots.last?.interval, span(15, 45))
    XCTAssertTrue(extra.plan.unplaced.isEmpty)
    var uncertain = tasks
    uncertain[1].minutes = GapFit.unstatedMinutes
    let unknown = TimeTrial(
      reminders: uncertain, gaps: [span(0, 60)], range: span(0, 90), now: at(0),
      calendar: calendar, selected: 1, first: 1, pause: nil)
    XCTAssertEqual(unknown.plan.unknown, [1])
    XCTAssertTrue(unknown.displaced.isEmpty)
    XCTAssertEqual(unknown.plan.slots.map(\.index), [0])
  }

  func testDelayStartsFromFirstOpeningAndDoesNotPushTomorrowBackTwice() {
    let trial = TimeTrial(
      reminders: [work(30, due: 1500)], gaps: [span(10, 40), span(1440, 1500)],
      range: span(0, 1510), now: at(0), calendar: calendar, selected: nil, first: nil,
      pause: WorkPause(opening: span(10, 40), minutes: 30))
    XCTAssertEqual(trial.resume, at(40))
    XCTAssertEqual(trial.delayed, [0: at(10)])
    XCTAssertEqual(trial.plan.slots.first?.interval, span(1440, 1470))
  }

  func testPauseDoesNotRestartOnEveryClockOrCalendarRefresh() throws {
    let pause = try XCTUnwrap(WorkPause(opening: span(0, 90), minutes: 30))
    func refreshed(_ now: Int, opening: Int) -> TimeTrial {
      TimeTrial(
        reminders: [work(30, due: 90)], gaps: [span(opening, 90)], range: span(0, 120),
        now: at(now), calendar: calendar, selected: nil, first: nil, pause: pause)
    }
    XCTAssertEqual(refreshed(10, opening: 10).plan.slots.first?.interval, span(30, 60))
    let overrun = refreshed(12, opening: 43)
    XCTAssertEqual(overrun.resume, at(30))
    XCTAssertEqual(overrun.nextOpening, span(43, 90))
    XCTAssertEqual(overrun.plan.slots.first?.interval, span(43, 73))
    XCTAssertNil(refreshed(31, opening: 31).resume)
    XCTAssertEqual(refreshed(31, opening: 31).plan.slots.first?.interval, span(31, 61))
  }

  func testTheEveningStillHasAnActionEvenWhenTheChapterCannotFit() throws {
    // 18:00, dinner at 19:30, tomorrow's first half hour is too short for the review.
    let tasks = [
      work(60, due: 1410), work(15, due: 600), work(120, due: 660),
      work(25, due: 900), work(15, due: 1500),
    ]
    let atDinner = span(630, 720)
    let range = span(-540, 2340)
    let evening = at(540)
    let gaps = TimePreview.gaps(in: range, busy: [atDinner], now: evening, calendar: calendar)
    func trial(_ minutes: Int) -> TimeTrial {
      TimeTrial(
        reminders: tasks, gaps: gaps, range: range, now: evening, calendar: calendar,
        selected: nil, first: nil, pause: WorkPause(opening: gaps[0], minutes: minutes))
    }
    let plan = trial(0).plan
    XCTAssertEqual(plan.pressingStart(at: evening)?.index, 1)
    XCTAssertEqual(plan.startBy[1], at(555))
    XCTAssertEqual(plan.startBy[0], at(570))
    XCTAssertEqual(plan.startBy[4], at(1485))
    XCTAssertEqual(plan.unplaced.map(\.index), [2])
    XCTAssertEqual(plan.unknown, [3])
    XCTAssertEqual(plan.slots.map(\.index), [1, 0, 4])
    XCTAssertTrue(trial(15).displaced.isEmpty)
    let late = trial(30)
    XCTAssertEqual(late.displaced, [0])
    XCTAssertNil(late.plan.pressingStart(at: evening))
    XCTAssertEqual(late.plan.slots.map(\.index), [1, 4])
    XCTAssertEqual(trial(0).plan.slots, plan.slots)
  }

  func testTheHourDoesNotHideAChoiceOrPromoteAGenerousWindow() {
    func plan(_ minutes: Int) -> TimePreview {
      TimePreview(
        reminders: [work(45, due: 150), work(30, due: 180)],
        gaps: [span(0, minutes)], range: span(0, 200), now: at(0), calendar: calendar)
    }
    XCTAssertNil(plan(60).pressingStart(at: at(0)))
    XCTAssertNil(plan(136).pressingStart(at: at(0)))
    XCTAssertEqual(plan(135).pressingStart(at: at(0))?.index, 0)
  }

  func testLeavingTodayFreeExposesAnEarlyPromiseButNotAnExistingShortfall() throws {
    let pause = try XCTUnwrap(WorkPause(through: at(0), calendar: calendar))
    let tasks = [
      work(60, due: 1440), work(30, due: 1500), work(120, due: 1440), work(25, due: 1440),
    ]
    let trial = TimeTrial(
      reminders: tasks, gaps: [span(0, 60), span(1410, 1440)], range: span(0, 1501),
      now: at(0), calendar: calendar, selected: nil, first: nil, pause: pause)
    XCTAssertEqual(trial.displaced, [0])
    XCTAssertEqual(trial.previousStarts[0], at(0))
    XCTAssertEqual(trial.plan.unknown, [3])
    XCTAssertEqual(trial.plan.slots.map(\.index), [1])
    XCTAssertEqual(trial.plan.unplaced.map(\.index), [2, 0])
  }

  func testTryingAPriorityBeforePausingDoesNotBlameThePauseForThatChoice() {
    let trial = TimeTrial(
      reminders: [work(45, due: 50), work(30, due: 55)], gaps: [span(0, 60)],
      range: span(0, 90), now: at(0), calendar: calendar, selected: nil, first: 1,
      pause: WorkPause(opening: span(0, 60), minutes: 15))
    XCTAssertEqual(trial.plan.slots.map(\.index), [1])
    XCTAssertTrue(trial.displaced.isEmpty)
    XCTAssertTrue(trial.gained.isEmpty)
    XCTAssertEqual(trial.delayed[1], at(0))
  }

  func testLeavingTheDayFreeUsesMidnightRatherThanTwentyFourHours() throws {
    var local = Calendar(identifier: .gregorian)
    local.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
    for (month, day, hours) in [(3, 8, 23), (11, 1, 25)] {
      let start = try XCTUnwrap(
        local.date(from: DateComponents(year: 2026, month: month, day: day)))
      let pause = try XCTUnwrap(WorkPause(through: start, calendar: local))
      XCTAssertEqual(pause.until.timeIntervalSince(start), Double(hours * 3600))
      XCTAssertNil(pause.active(at: pause.until))
    }
  }

  func testOnlyExplicitTomorrowDeadlinesTooEarlyForAnEmptyMorningComeForward() throws {
    let tomorrow = try XCTUnwrap(TomorrowWindow(now: at(0), calendar: calendar))
    XCTAssertTrue(tomorrow.needsEarlierOpening(work(60, due: 1410)))
    XCTAssertFalse(tomorrow.needsEarlierOpening(work(30, due: 1410)))
    XCTAssertFalse(tomorrow.needsEarlierOpening(work(25, due: 1381)))
    XCTAssertFalse(tomorrow.needsEarlierOpening(work(60, due: 0)))
    XCTAssertFalse(tomorrow.needsEarlierOpening(work(60, due: 2850)))
    var item = work(60, due: 1410)
    item.repeats = true
    XCTAssertFalse(tomorrow.needsEarlierOpening(item))
    item.repeats = false
    item.dueHasTime = false
    XCTAssertFalse(tomorrow.needsEarlierOpening(item))
  }
}
