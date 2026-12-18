import Foundation
import XCTest

@testable import TodayCore

/// Regression tests locking in every gain from the v1 & v2 AI planner intelligence hill-climb.
final class PlannerHillClimbTests: XCTestCase {
  private var calendar: Calendar {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "America/Los_Angeles")!
    return cal
  }

  private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0)
    -> Date
  {
    calendar.date(
      from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
  }

  private var now: Date { date(2026, 12, 17, 9, 30) }

  func testRelativeDaysWeeksAnd24HourRangesParseAccurately() {
    let zhDays = CaptureParser.parse("3天后提醒我取消试用会员", now: now, calendar: calendar)
    XCTAssertTrue(zhDays.hasDay)
    XCTAssertEqual(zhDays.day, date(2026, 12, 20))
    XCTAssertTrue(zhDays.title.contains("试用"))

    let enDays = CaptureParser.parse(
      "In 3 days remind me to pay credit card", now: now, calendar: calendar)
    XCTAssertTrue(enDays.hasDay)
    XCTAssertEqual(enDays.day, date(2026, 12, 20))

    let zhWeeks = CaptureParser.parse("两周后提醒我交房租", now: now, calendar: calendar)
    XCTAssertTrue(zhWeeks.hasDay)
    XCTAssertEqual(zhWeeks.day, date(2026, 12, 31))

    let range24 = CaptureParser.parse("明天14:00-15:30团队周会", now: now, calendar: calendar)
    XCTAssertEqual(range24.kind, .event)
    XCTAssertEqual(range24.day, date(2026, 12, 18))
    XCTAssertEqual(range24.hour, 14)
    XCTAssertEqual(range24.minute, 0)
    XCTAssertEqual(range24.durationMinutes, 90)

    // Ensure 12-hour bare ranges crossing noon stay intact.
    let noonRange = CaptureParser.parse(
      "Lunch with Sara Friday 12:30-1:30", now: now, calendar: calendar)
    XCTAssertEqual(noonRange.hour, 12)
    XCTAssertEqual(noonRange.minute, 30)
    XCTAssertEqual(noonRange.durationMinutes, 60)
  }

  func testDecisionCaptureHandlesTitleNumbersRelativeTimesCustomAlarmsAndMeetings() throws {
    let numbered = try XCTUnwrap(
      DecisionCapture.resolve("今晚9点提醒我买2瓶牛奶", intent: .reminder, now: now, calendar: calendar))
    XCTAssertEqual(numbered.count, 1)
    XCTAssertEqual(numbered[0].clockTime(calendar: calendar), date(2026, 12, 17, 21, 0))
    XCTAssertTrue(numbered[0].title.contains("2"))

    let pr = try XCTUnwrap(
      DecisionCapture.resolve(
        "Remind me at 5pm to review PR 475", intent: .reminder, now: now, calendar: calendar))
    XCTAssertEqual(pr[0].clockTime(calendar: calendar), date(2026, 12, 17, 17, 0))
    XCTAssertTrue(pr[0].title.contains("475"))

    let relRem = try XCTUnwrap(
      DecisionCapture.resolve("30分钟后提醒我关火", intent: .reminder, now: now, calendar: calendar))
    XCTAssertEqual(relRem[0].clockTime(calendar: calendar), date(2026, 12, 17, 10, 0))

    let customAlarm = try XCTUnwrap(
      DecisionCapture.resolve("明天早上6点半叫我起床赶高铁", intent: .alarm, now: now, calendar: calendar))
    XCTAssertEqual(customAlarm[0].policyKind, .alarm)
    XCTAssertEqual(customAlarm[0].clockTime(calendar: calendar), date(2026, 12, 18, 6, 30))

    let enAlarm = try XCTUnwrap(
      DecisionCapture.resolve(
        "Set a 6:15am alarm for airport", intent: .alarm, now: now, calendar: calendar))
    XCTAssertEqual(enAlarm[0].policyKind, .alarm)
    XCTAssertEqual(enAlarm[0].clockTime(calendar: calendar), date(2026, 12, 18, 6, 15))

    let meeting = try XCTUnwrap(
      DecisionCapture.resolve("明天下午3点到4点半安排产品评审会", intent: .event, now: now, calendar: calendar))
    XCTAssertEqual(meeting[0].policyKind, .event)
    XCTAssertEqual(meeting[0].title, "产品评审会")
    XCTAssertEqual(meeting[0].durationMinutes, 90)
  }

  func testColloquialChineseAndCompoundRequestsQualifyAsDirectActions() {
    for text in [
      "每天早上8点提醒我吃维生素",
      "下周三早上八点一刻提醒我体检",
      "下个月5号提醒我还信用卡",
      "顺便10点提醒我买菜",
      "那帮我在今天下午2点提醒我写周报",
      "明天上午10点有个项目周会，提醒我9点半准备PPT",
      "Add lunch with Dana on Friday at noon and remind me tonight at 9pm to confirm it",
    ] {
      XCTAssertTrue(ActionPolicy.asksForAction(text), text)
    }
  }

  func testBulkDeleteIsRefusedByActionPolicy() {
    let request = ActionPolicy.Request(
      tool: .proposeDelete, source: .agent, words: .user, kind: .event,
      askedForAction: true, isBulkDelete: true)
    XCTAssertEqual(ActionPolicy.tier(request), .refuse(.bulkDelete))
  }

  func testBilingualConceptMatchingAndRelativeShiftParsing() {
    XCTAssertTrue(Editing.sharesConcept("买牛奶", "Buy milk"))
    XCTAssertTrue(Editing.sharesConcept("瑜伽课", "Yoga class"))
    XCTAssertFalse(Editing.sharesConcept("买牛奶", "Yoga class"))
    XCTAssertEqual(Editing.postponeAmount(in: "1 hour later"), 60)
    XCTAssertEqual(Editing.postponeAmount(in: "提前半小时"), -30)
    XCTAssertEqual(Editing.postponeAmount(in: "推迟一天"), 1440)
  }
}
