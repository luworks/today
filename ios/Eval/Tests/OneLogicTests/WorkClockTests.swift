import Foundation
import XCTest

@testable import TodayCore

final class WorkClockTests: XCTestCase {
  private let now = Date(timeIntervalSince1970: 9 * 3600)

  private func timer(_ minutes: Int) -> RunningTimer {
    .start(
      id: UUID(), seconds: minutes * 60, now: now, phase: .focus, label: "Work session",
      source: .voice)
  }

  func testWorkUsesTheUnionAndOnlyForLinkedTimers() {
    let first = timer(30)
    let second = timer(45)
    let personal = timer(90)
    let work = WorkClock(
      timers: [first, second, personal], ringing: [], links: [first.id: "one", second.id: "two"],
      now: now)
    XCTAssertEqual(work.running, ["one", "two"])
    XCTAssertEqual(work.occupied?.duration, 45 * 60)
    let event = DateInterval(start: now.addingTimeInterval(30 * 60), duration: 30 * 60)
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 0)!
    let gaps = DaySchedule.freeGaps(
      busy: work.includingWork(in: [event]), day: now, now: now, minimum: 1, calendar: cal)
    XCTAssertEqual(gaps.first?.start, event.end)
    XCTAssertEqual(work.conflict(in: [event]), event.start)
    XCTAssertNil(
      work.conflict(in: [DateInterval(start: now.addingTimeInterval(45 * 60), duration: 60)]))
  }

  func testPauseReleasesTimeAndResumeUsesOnlyRemainingSeconds() {
    let original = timer(30)
    let pause = original.paused(now: now.addingTimeInterval(600))
    let later = now.addingTimeInterval(1800)
    let links = [original.id: 42]
    let waiting = WorkClock(timers: [pause], ringing: [], links: links, now: later)
    XCTAssertNil(waiting.occupied)
    XCTAssertEqual(waiting.paused[42]?.remaining(now: later), 1200)
    XCTAssertTrue(waiting.running.isEmpty)
    let resumed = WorkClock(
      timers: [pause.resumed(now: later)], ringing: [], links: links, now: later)
    XCTAssertEqual(resumed.occupied?.duration, 1200)
    XCTAssertEqual(resumed.running, [42])
    XCTAssertTrue(resumed.paused.isEmpty)
  }

  func testReturningUsesRemainingSecondsAgainstTheFirstRealBoundary() throws {
    let pause = timer(45).paused(now: now.addingTimeInterval(15 * 60 + 20))
    let back = now.addingTimeInterval(25 * 60)
    let call = DateInterval(start: now.addingTimeInterval(3600), duration: 1800)
    let past = DateInterval(start: now, end: back)
    let point = DateInterval(start: back, duration: 0)
    let dayEnd = now.addingTimeInterval(15 * 3600)
    let window = try XCTUnwrap(
      WorkReturn(
        timer: pause, now: back, dayEnd: dayEnd, busy: [point, past, call],
        deadline: call.end, occupied: nil))
    XCTAssertEqual(window.limit, .event)
    XCTAssertEqual(window.boundary, call.start)
    XCTAssertEqual(window.latest, now.addingTimeInterval(30 * 60 + 20))
    XCTAssertEqual(pause.resumed(now: window.latest).endsAt, call.start)
    XCTAssertGreaterThan(
      try XCTUnwrap(pause.resumed(now: window.latest.addingTimeInterval(1)).endsAt), call.start)
    let due = back.addingTimeInterval(10 * 60)
    let deadline = try XCTUnwrap(
      WorkReturn(
        timer: pause, now: back, dayEnd: dayEnd, busy: [call], deadline: due, occupied: nil))
    XCTAssertEqual(deadline.limit, .deadline)
    XCTAssertLessThan(deadline.latest, back)
    XCTAssertTrue(pause.isPaused)
  }

  func testReturnDistinguishesOccupiedTimeAndUnknownNextDay() throws {
    let active = timer(30)
    let pause = active.paused(now: now)
    let end = now.addingTimeInterval(600)
    let event = DateInterval(start: now.addingTimeInterval(-60), end: end)
    func outcome(_ timer: RunningTimer, events: [DateInterval] = [], work: DateInterval? = nil)
      -> WorkReturn?
    {
      WorkReturn(
        timer: timer, now: now, dayEnd: end, busy: events,
        deadline: nil, occupied: work)
    }
    XCTAssertNil(outcome(active))
    XCTAssertEqual(outcome(pause, events: [event])?.limit, .event)
    XCTAssertEqual(outcome(pause, work: event)?.limit, .otherWork)
    XCTAssertEqual(outcome(pause)?.limit, .midnight)
    XCTAssertLessThan(try XCTUnwrap(outcome(pause)).latest, now)
  }

  func testRingExpiryCancellationAndLostLinksNeverHideAReminder() {
    let work = timer(30)
    let links = [work.id: "review"]
    for clock in [
      WorkClock(timers: [work], ringing: [work.id], links: links, now: now),
      WorkClock(timers: [work], ringing: [], links: links, now: now.addingTimeInterval(1800)),
      WorkClock(timers: [], ringing: [], links: links, now: now),
      WorkClock(timers: [work], ringing: [], links: [UUID: String](), now: now),
    ] {
      XCTAssertTrue(clock.running.isEmpty)
      XCTAssertNil(clock.occupied)
      XCTAssertTrue(clock.paused.isEmpty)
    }
  }
}
