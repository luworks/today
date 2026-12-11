import Foundation
import XCTest

@testable import TodayCore

final class CalendarOpeningsTests: XCTestCase {
  private var cal: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
    return calendar
  }

  private func at(_ hour: Int, _ minute: Int = 0, day: Int = 8) -> Date {
    cal.date(from: DateComponents(year: 2026, month: 3, day: day, hour: hour, minute: minute))!
  }

  func testNextOpeningAndLongestBlockAreDifferentDecisions() throws {
    let next = DateInterval(start: at(9, 30), end: at(10, 30))
    let result = try XCTUnwrap(
      CalendarOpenings(
        day: at(0),
        busy: [
          DateInterval(start: at(15), end: at(17)),
          DateInterval(start: at(10), end: at(11)), next,
        ], now: at(9), calendar: cal))
    XCTAssertEqual(result.nextCommitment, next)
    XCTAssertEqual(result.first, DateInterval(start: at(9), end: at(9, 30)))
    XCTAssertEqual(result.longest, DateInterval(start: at(11), end: at(15)))
  }

  func testOvernightCommitmentsAndAMinuteAlreadyStarted() throws {
    let overnight = DateInterval(start: at(22, day: 7), end: at(9))
    let result = try XCTUnwrap(
      CalendarOpenings(
        day: at(12), busy: [overnight], now: at(7, day: 7), calendar: cal))
    XCTAssertEqual(result.nextCommitment, overnight)
    XCTAssertEqual(result.longest, DateInterval(start: at(9), end: at(21)))
    let today = try XCTUnwrap(
      CalendarOpenings(
        day: at(0), busy: [overnight], now: at(9).addingTimeInterval(1), calendar: cal))
    XCTAssertNil(today.nextCommitment)
    XCTAssertEqual(today.first?.start, at(9, 1))
  }

  func testNoOptimisticOpeningOnPastOrPackedDays() throws {
    XCTAssertNil(CalendarOpenings(day: at(9, day: 7), busy: [], now: at(0), calendar: cal))
    let packed = try XCTUnwrap(
      CalendarOpenings(
        day: at(0), busy: [DateInterval(start: at(7), end: at(22))],
        now: at(10), calendar: cal))
    XCTAssertNil(packed.first)
    XCTAssertNil(packed.longest)
    let evening = try XCTUnwrap(
      CalendarOpenings(
        day: at(0), busy: [DateInterval(start: at(22), end: at(23))],
        now: at(21), calendar: cal))
    XCTAssertNil(evening.longest)
    XCTAssertEqual(evening.nextCommitment?.start, at(22))
    XCTAssertEqual(evening.close, at(21))
  }
}
