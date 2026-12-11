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
      now: at(0), calendar: calendar, selected: nil, first: nil, delay: 45)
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
        now: at(0), calendar: calendar, selected: nil, first: first, delay: 0)
    }
    XCTAssertEqual(trial(first: 1).displaced, [0])
    XCTAssertEqual(trial(first: 1).gained, [1])
    let reset = trial(first: nil)
    XCTAssertTrue(reset.displaced.isEmpty)
    XCTAssertEqual(reset.plan.slots.map(\.index), [0])
    XCTAssertEqual(reset.plan.unplaced.map(\.index), [1, 2])
  }

  func testDelayStartsFromFirstOpeningAndDoesNotPushTomorrowBackTwice() {
    let trial = TimeTrial(
      reminders: [work(30, due: 1500)], gaps: [span(10, 40), span(1440, 1500)],
      range: span(0, 1510), now: at(0), calendar: calendar, selected: nil, first: nil, delay: 30)
    XCTAssertEqual(trial.resume, at(40))
    XCTAssertEqual(trial.delayed, [0: at(10)])
    XCTAssertEqual(trial.plan.slots.first?.interval, span(1440, 1470))
  }
}
