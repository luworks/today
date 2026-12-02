import Foundation
import XCTest

@testable import TodayCore

final class AskQuickDraftTests: XCTestCase {
  private var calendar: Calendar {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(secondsFromGMT: 0)!
    return c
  }
  private var now: Date { date(28, 14, 18) }

  private func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
    calendar.date(
      from: DateComponents(year: 2026, month: 11, day: day, hour: hour, minute: minute))!
  }

  func testEachKindStartsAtItsOwnTime() {
    XCTAssertEqual(
      AskQuickDraft(kind: .reminder, now: now, calendar: calendar).when, date(28, 14, 30))
    XCTAssertEqual(AskQuickDraft(kind: .event, now: now, calendar: calendar).when, date(28, 15))
    XCTAssertEqual(AskQuickDraft(kind: .alarm, now: now, calendar: calendar).when, date(28, 14, 20))
  }

  func testTypedTimeMovesTheBar() {
    var d = AskQuickDraft(kind: .reminder, now: now, calendar: calendar)
    XCTAssertTrue(d.read("pay rent tomorrow at 3pm", now: now, calendar: calendar))
    XCTAssertEqual(d.when, date(29, 15))
  }

  func testTypedDayKeepsTheBarTime() {
    var d = AskQuickDraft(kind: .reminder, now: now, calendar: calendar)
    d.read("pay rent tomorrow", now: now, calendar: calendar)
    XCTAssertEqual(d.when, date(29, 14, 30))
  }

  func testLastActionWins() {
    var d = AskQuickDraft(kind: .reminder, now: now, calendar: calendar)
    d.read("pay rent tomorrow at 3pm", now: now, calendar: calendar)
    d.set(date(29, 16), now: now, calendar: calendar)
    XCTAssertFalse(d.read("pay rent tomorrow at 3pm please", now: now, calendar: calendar))
    XCTAssertEqual(d.when, date(29, 16))
    XCTAssertTrue(d.read("pay rent tomorrow at 5pm please", now: now, calendar: calendar))
    XCTAssertEqual(d.when, date(29, 17))
  }

  func testTextWithoutTimeLeavesTheBar() {
    var d = AskQuickDraft(kind: .reminder, now: now, calendar: calendar)
    d.set(date(30, 9, 30), now: now, calendar: calendar)
    XCTAssertFalse(d.read("call mom", now: now, calendar: calendar))
    XCTAssertEqual(d.when, date(30, 9, 30))
  }

  func testReminderCaptureUsesTheBarAndACleanTitle() {
    var d = AskQuickDraft(kind: .reminder, now: now, calendar: calendar)
    d.read("pay rent tomorrow at 3pm", now: now, calendar: calendar)
    d.set(date(29, 16), now: now, calendar: calendar)
    let c = d.capture("pay rent tomorrow at 3pm", now: now, calendar: calendar)
    XCTAssertEqual(c.kind, .task)
    XCTAssertFalse(c.ringsAsAlarm)
    XCTAssertEqual(c.title.lowercased(), "pay rent")
    XCTAssertEqual(c.clockTime(calendar: calendar), date(29, 16))
    XCTAssertTrue(ActionPolicy.autoAddReady(c))
  }

  func testEventCaptureCarriesLengthAndAllDay() {
    var d = AskQuickDraft(kind: .event, now: now, calendar: calendar)
    d.durationMinutes = 120
    var c = d.capture("Review", now: now, calendar: calendar)
    XCTAssertEqual(c.kind, .event)
    XCTAssertEqual(c.durationMinutes, 120)
    XCTAssertEqual(c.clockTime(calendar: calendar), date(28, 15))
    XCTAssertTrue(ActionPolicy.autoAddReady(c))
    d.isAllDay = true
    c = d.capture("Review", now: now, calendar: calendar)
    XCTAssertTrue(c.isAllDay)
    XCTAssertNil(c.hour)
    XCTAssertTrue(c.hasDay)
  }

  func testTypingATitleKeepsAPickedLength() {
    var d = AskQuickDraft(kind: .event, now: now, calendar: calendar)
    d.durationMinutes = 120
    XCTAssertFalse(d.read("Review", now: now, calendar: calendar))
    XCTAssertEqual(d.durationMinutes, 120)
  }

  func testTypedRangeSetsEventLength() {
    var d = AskQuickDraft(kind: .event, now: now, calendar: calendar)
    d.read("Review tomorrow from 2pm to 3:30pm", now: now, calendar: calendar)
    XCTAssertEqual(d.when, date(29, 14))
    XCTAssertEqual(d.durationMinutes, 90)
  }

  func testAlarmAlwaysRingsWithinADay() {
    var d = AskQuickDraft(kind: .alarm, now: now, calendar: calendar)
    d.set(date(28, 7), now: now, calendar: calendar)
    XCTAssertEqual(d.when, date(29, 7))
    d.set(date(30, 18), now: now, calendar: calendar)
    XCTAssertEqual(d.when, date(28, 18))
  }

  func testAlarmCaptureWithoutLabelIsReady() {
    var d = AskQuickDraft(kind: .alarm, now: now, calendar: calendar)
    XCTAssertTrue(d.canSend(""))
    d.alarmRepeat = .weekdays
    let c = d.capture("", now: now, calendar: calendar)
    XCTAssertTrue(c.ringsAsAlarm)
    XCTAssertEqual(c.title, "")
    XCTAssertEqual(c.repeatRule, "weekdays")
    XCTAssertTrue(ActionPolicy.autoAddReady(c))
  }

  func testAlarmSentAfterItsTimeRingsTomorrow() {
    let d = AskQuickDraft(kind: .alarm, now: now, calendar: calendar)
    let later = date(28, 14, 21)
    let c = d.capture("", now: later, calendar: calendar)
    XCTAssertEqual(c.clockTime(calendar: calendar), date(29, 14, 20))
  }

  func testUnlabelledAlarmReceiptHasNoEmptyQuotes() {
    XCTAssertEqual(AgentReply.label(kind: .alarm, title: "", chinese: false), "the alarm")
    XCTAssertEqual(AgentReply.label(kind: .alarm, title: "", chinese: true), "闹钟")
  }

  func testTypedAlarmTimeAndRepeat() {
    var d = AskQuickDraft(kind: .alarm, now: now, calendar: calendar)
    d.read("7am every weekday", now: now, calendar: calendar)
    XCTAssertEqual(d.when, date(29, 7))
    XCTAssertEqual(d.alarmRepeat, .weekdays)
  }

  func testReminderAndEventNeedText() {
    XCTAssertFalse(AskQuickDraft(kind: .reminder, now: now, calendar: calendar).canSend("  "))
    XCTAssertFalse(AskQuickDraft(kind: .event, now: now, calendar: calendar).canSend(""))
  }

  func testChineseTimeMovesTheBar() {
    var d = AskQuickDraft(kind: .reminder, now: now, calendar: calendar)
    d.read("交房租 明天下午3点", now: now, calendar: calendar)
    XCTAssertEqual(d.when, date(29, 15))
  }

  func testPickingTimeClearsEventAllDayAndDateOnlyPreservesIt() {
    var d = AskQuickDraft(kind: .event, now: now, calendar: calendar)
    d.isAllDay = true
    d.set(date(29, 15), now: now, calendar: calendar)
    XCTAssertTrue(d.isAllDay)
    d.set(date(29, 15), now: now, calendar: calendar, clearAllDay: true)
    XCTAssertFalse(d.isAllDay)
    XCTAssertEqual(d.when, date(29, 15))
  }

  func testEventLengthChoicesIncludeNonDefaultDurationInOrder() {
    XCTAssertEqual(AskQuickDraft.lengthChoices(including: 0), [30, 60, 120])
    XCTAssertEqual(AskQuickDraft.lengthChoices(including: 60), [30, 60, 120])
    XCTAssertEqual(AskQuickDraft.lengthChoices(including: 15), [15, 30, 60, 120])
    XCTAssertEqual(AskQuickDraft.lengthChoices(including: 45), [30, 45, 60, 120])
    XCTAssertEqual(AskQuickDraft.lengthChoices(including: 90), [30, 60, 90, 120])
  }

  func testEventLengthLabels() {
    XCTAssertEqual(AskQuickDraft.lengthLabel(15), "15 min")
    XCTAssertEqual(AskQuickDraft.lengthLabel(45), "45 min")
    XCTAssertEqual(AskQuickDraft.lengthLabel(60), "1 h")
    XCTAssertEqual(AskQuickDraft.lengthLabel(90), "1 h 30 min")
    XCTAssertEqual(AskQuickDraft.lengthLabel(120), "2 h")
  }
}
