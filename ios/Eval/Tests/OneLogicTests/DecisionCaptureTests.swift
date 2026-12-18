import XCTest

@testable import TodayCore

final class DecisionCaptureTests: XCTestCase {
  private var calendar: Calendar {
    var value = Calendar(identifier: .gregorian)
    value.timeZone = TimeZone(identifier: "America/Los_Angeles")!
    return value
  }

  private func date(_ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
    calendar.date(
      from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
  }

  private func resolve(_ text: String, _ intent: AgentDecision.Intent) -> [Capture]? {
    DecisionCapture.resolve(text, intent: intent, now: date(17, 9, 51), calendar: calendar)
  }

  func testOneClockAndOneActionSequenceStayTogether() throws {
    for (text, terms) in [
      ("今天晚上 9 点提醒我要去打开这个 Travel 的 App，然后 check in", ["打开", "Travel", "check in"]),
      (
        "At 9pm tonight, remind me to open the travel app and then check in",
        ["open", "travel", "check in"]
      ),
      ("今天晚上 9 点提醒我整理书桌", ["整理书桌"]),
    ] {
      let items = try XCTUnwrap(resolve(text, .reminder), text)
      XCTAssertEqual(items.count, 1, text)
      let item = try XCTUnwrap(items.first)
      XCTAssertEqual(item.policyKind, .reminder)
      XCTAssertTrue(terms.allSatisfy { item.title.contains($0) }, item.title)
      XCTAssertEqual(item.taskTiming(calendar: calendar).due, date(17, 21))
      XCTAssertNil(item.durationMinutes)
    }
  }

  func testSeparateTimedRemindersKeepTheirOwnActionsAndShareOnlyTheDay() throws {
    let items = try XCTUnwrap(resolve("明天上午九点提醒我交报告，然后下午三点提醒我打电话", .reminder))
    XCTAssertEqual(items.map(\.policyKind), [.reminder, .reminder])
    XCTAssertEqual(items.map(\.title), ["交报告", "打电话"])
    XCTAssertEqual(
      items.map { $0.taskTiming(calendar: calendar).due }, [date(18, 9), date(18, 15)])
    let english = try XCTUnwrap(
      resolve("Tomorrow at 9am remind me to pack and then remind me at 3pm to call", .reminder))
    XCTAssertEqual(english.map(\.title), ["pack", "call"])
    XCTAssertEqual(english.map { $0.clockTime(calendar: calendar) }, [date(18, 9), date(18, 15)])
  }

  func testAnUndatedReminderStaysUndated() throws {
    for (text, title) in [("提醒我买牛奶", "买牛奶"), ("Remind me to buy milk", "buy milk")] {
      let item = try XCTUnwrap(resolve(text, .reminder)?.first)
      XCTAssertEqual(item.title, title)
      XCTAssertEqual(item.policyKind, .reminder)
      XCTAssertFalse(item.hasDay)
      XCTAssertNil(item.taskTiming(calendar: calendar).due)
    }
    let dated = try XCTUnwrap(resolve("明天提醒我买牛奶", .reminder)?.first)
    XCTAssertEqual(dated.taskTiming(calendar: calendar).due, date(18))
    XCTAssertNil(dated.hour)
  }

  func testTwoSpokenDeadlinesSeparatedByAPauseNeedExplicitDayParts() throws {
    let items = try XCTUnwrap(resolve("明天上午九点提醒我发周报，下午两点提醒我寄快递", .reminder))
    XCTAssertEqual(items.map(\.title), ["发周报", "寄快递"])
    XCTAssertEqual(items.map { $0.clockTime(calendar: calendar) }, [date(18, 9), date(18, 14)])
    XCTAssertNil(resolve("明天上午九点提醒我发周报，两点提醒我寄快递", .reminder))
    XCTAssertNil(resolve("明天上午九点提醒我发周报，下午两点开会", .reminder))
    XCTAssertNil(resolve("明天上午九点提醒我发周报，下午两点提醒我", .reminder))
  }

  func testClassifiedTravelAndHomeTasksKeepAllRequestedSteps() throws {
    for (text, terms, hour, minute) in [
      ("今天晚上八点半提醒我把车开回家，然后给车充电", ["开回家", "充电"], 20, 30),
      ("今晚九点提醒我确认酒店订单然后 check in", ["确认酒店订单", "check in"], 21, 0),
      (
        "Remind me at 8pm to run the wash and then hang it up", ["run the wash", "hang it up"], 20,
        0
      ),
    ] {
      let items = try XCTUnwrap(resolve(text, .reminder), text)
      let saved = try XCTUnwrap(items.first)
      XCTAssertEqual(items.count, 1)
      XCTAssertTrue(terms.allSatisfy { saved.title.contains($0) }, saved.title)
      XCTAssertEqual(saved.clockTime(calendar: calendar), date(17, hour, minute))
    }
  }

  func testAlarmUsesTheNextActualFireAndEventKeepsTheSpokenRange() throws {
    let alarm = try XCTUnwrap(resolve("明早七点半叫我起床", .alarm)?.first)
    XCTAssertEqual(alarm.policyKind, .alarm)
    XCTAssertEqual(alarm.title, "起床")
    XCTAssertEqual(alarm.clockTime(calendar: calendar), date(18, 7, 30))
    let english = try XCTUnwrap(resolve("Set an alarm for 7am", .alarm)?.first)
    XCTAssertEqual(english.clockTime(calendar: calendar), date(18, 7))
    let event = try XCTUnwrap(resolve("帮我添加日程，明天上午九点十五分到十点四十五分开会", .event)?.first)
    XCTAssertEqual(event.policyKind, .event)
    XCTAssertEqual(event.title, "开会")
    XCTAssertEqual(event.clockTime(calendar: calendar), date(18, 9, 15))
    XCTAssertEqual(event.durationMinutes, 90)
    let single = try XCTUnwrap(resolve("帮我加个日程，明天下午三点看牙。", .event)?.first)
    XCTAssertEqual(single.clockTime(calendar: calendar), date(18, 15))
    XCTAssertNil(single.durationMinutes)
    let sync = try XCTUnwrap(
      resolve("Add an event team sync tomorrow from 9am to 10am", .event)?.first)
    XCTAssertEqual(sync.title, "team sync")
    XCTAssertEqual(sync.clockTime(calendar: calendar), date(18, 9))
    XCTAssertEqual(sync.durationMinutes, 60)
  }

  func testMeetingCommandsKeepTheTitleAndBothEndsOfTheRange() throws {
    for (text, title, start, minutes) in [
      ("明天下午三点到四点安排团队会议", "团队会议", date(18, 15), 60),
      ("后天上午九点半到十一点，帮我安排一场项目评审会议。", "项目评审会议", date(19, 9, 30), 90),
      ("明天下午2点15分至三点四十五分安排会议", "会议", date(18, 14, 15), 90),
      ("Schedule a team meeting tomorrow from 2pm to 3pm", "team meeting", date(18, 14), 60),
      ("Please schedule a meeting today from 4pm to 4:30pm.", "meeting", date(17, 16), 30),
    ] {
      let items = try XCTUnwrap(resolve(text, .event), text)
      XCTAssertEqual(items.count, 1, text)
      let event = try XCTUnwrap(items.first)
      XCTAssertEqual(event.policyKind, .event)
      XCTAssertEqual(event.title, title)
      XCTAssertEqual(event.clockTime(calendar: calendar), start)
      XCTAssertEqual(event.durationMinutes, minutes)
      XCTAssertNil(resolve(text, .reminder), text)
      XCTAssertNil(resolve(text, .alarm), text)
    }
  }

  func testMeetingMentionsAndIncompleteCommandsStillNeedTheAgent() {
    for text in [
      "明天下午三点到四点团队会议", "明天下午三点到四点安排了团队会议", "明天下午三点到四点安排团队会议好吗？",
      "同事让我明天下午三点到四点安排团队会议", "明天下午三点到四点不要安排团队会议",
      "明天下午三点到四点安排团队会议并邀请小王", "明天下午三点到四点在三楼安排团队会议",
      "明天下午三点到四点安排取消团队会议", "明天下午三点到四点安排团队会议，然后提醒我寄快递",
      "明天下午三点安排团队会议", "明天下午四点到三点安排团队会议", "下午三点到四点安排团队会议",
      "明天上午十三点到十四点安排团队会议", "明天下午三点到四点七十分安排团队会议", "明天上午十一点到十二点安排会议",
      "Schedule a team meeting tomorrow from 2pm to 3pm with Sam",
      "Schedule a team meeting tomorrow from 2pm to 3pm in room A",
      "Should I schedule a meeting tomorrow from 2pm to 3pm?",
      "Schedule a meeting tomorrow from 4pm to 3pm",
    ] {
      XCTAssertNil(resolve(text, .event), text)
    }
  }

  func testTheDecisionCannotOverrideTheWordsOrMintAnotherKind() {
    for intent: AgentDecision.Intent in [
      .alarm, .event, .edit, .tidy, .followup, .query, .chat, .uncertain,
    ] {
      XCTAssertNil(resolve("明天上午九点提醒我交报告", intent), intent.rawValue)
    }
    XCTAssertNil(resolve("明早七点半叫我起床", .reminder))
    XCTAssertNil(resolve("帮我添加日程，明天上午九点开会", .reminder))
    XCTAssertNil(resolve("明天上午九点开会", .event))
  }

  func testNoPartialWriteForAmbiguousOrIncompleteRequests() {
    let cases: [(AgentDecision.Intent, [String])] = [
      (
        .reminder,
        [
          "提醒我", "提醒我明天", "提醒我下周交报告", "明天上午提醒我交报告", "明天上午九点提醒我出发，不对，是十点。",
          "他说明天上午九点提醒我交报告", "不要明天上午九点提醒我交报告", "每天上午九点提醒我交报告",
          "明天上午九点提醒我交报告，然后下午三点开会", "明天上午九点提醒我出发，然后明早七点叫我起床",
          "Remind me at 9pm to pack and then never mind", "Remind me at 9pm and 10pm to pack",
          "Can you remind me at 9pm to pack?", "Remind me tomorrow at 25:00 to pack",
          "Remind me tomorrow at 9am UTC to pack",
        ]
      ),
      (
        .alarm,
        [
          "明早叫我起床", "后天早上七点叫我起床", "明早七点叫醒我，九点提醒我买菜",
          "帮我设一个每天早上七点的闹钟", "Set a timer for 30 minutes", "Set an alarm for 7am or 8am",
        ]
      ),
      (
        .event,
        [
          "帮我添加日程，明天开会", "帮我添加日程，上午九点开会", "帮我添加日程，明天上午九点",
          "帮我添加日程，明天上午九点和 Alex 开会", "帮我添加日程，明天上午九点到八点开会",
          "帮我添加日程，明天上午九点开会，下午三点提醒我打电话", "Add an event with Alex tomorrow at 3pm",
        ]
      ),
    ]
    for (intent, examples) in cases {
      for text in examples { XCTAssertNil(resolve(text, intent), text) }
    }
  }

  func testNonexistentWallTimeCannotBeNormalizedIntoAnotherHour() {
    let beforeGap = calendar.date(from: DateComponents(year: 2026, month: 3, day: 7, hour: 12))!
    XCTAssertNil(
      DecisionCapture.resolve(
        "明天凌晨两点半提醒我出发", intent: .reminder, now: beforeGap, calendar: calendar))
  }

  func testNoInventedSubjectOrQuotedInstructionsOnEitherLocalRoute() {
    let now = date(17, 9)
    for text in [
      "明天晚上九点提醒我", "提醒我明天上午九点", "Remind me tomorrow at 9am",
      "他原话是“今晚八点提醒我取件”", "He said “remind me at 9pm to pack”",
    ] {
      XCTAssertNil(resolve(text, .reminder), text)
      XCTAssertNil(OneOffReminderRequest.capture(text, now: now, calendar: calendar), text)
      XCTAssertNil(FastLane.localPreview(text, items: [], now: now, calendar: calendar), text)
    }
  }
}
