import XCTest

@testable import TodayCore

final class AskRouterTests: XCTestCase {
  private var calendar: Calendar {
    var value = Calendar(identifier: .gregorian)
    value.timeZone = TimeZone(secondsFromGMT: 0)!
    return value
  }
  private var now: Date {
    calendar.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 9))!
  }
  private func plan(_ text: String, agentOpen: Bool = false, timeContext: Bool = false)
    -> PiAgent.Plan
  {
    PiAgent.plan(
      text, context: ConversationContext(turns: []), pending: nil, savedDraft: false,
      agentHasOpenCards: agentOpen, hasLocalTimeContext: timeContext, editItems: { [] },
      now: now, calendar: calendar)
  }

  func testOneReminderCanContainASequenceWithoutConsultingThePlannerOrAccount() throws {
    for (text, first, second) in [
      ("今天晚上 9 点提醒我要去打开这个 Travel 的 App，然后 check in", "打开", "check in"),
      ("今天晚上 9 点提醒我要去定一下这个 Ferry 的 App，然后 check in", "定一下", "check in"),
      ("今晚九点提醒我拿护照然后出发", "拿护照", "出发"),
      ("今晚九点提醒我拿护照，接着出发。", "拿护照", "出发"),
      ("At 9pm tonight, remind me to open the travel app and then check in", "open", "check in"),
      ("Remind me at 9pm to pack and then leave", "pack", "leave"),
      ("Remind me at 9pm to pack, then leave", "pack", "leave"),
    ] {
      var reads = 0
      func history() -> ConversationContext {
        reads += 1
        return ConversationContext([])
      }
      func account() -> Bool {
        reads += 1
        return true
      }
      let route = PiAgent.plan(
        text, context: history(), pending: nil, savedDraft: false,
        agentHasOpenCards: false, hasLocalTimeContext: false, agentAvailable: account(),
        editItems: {
          reads += 1
          return []
        }, now: now, calendar: calendar)
      guard case .directReminder(let item) = route.decision else { return XCTFail(text) }
      XCTAssertEqual(reads, 0)
      XCTAssertFalse(route.useAgent)
      XCTAssertEqual(item.kind, .task)
      XCTAssertEqual(item.hour, 21)
      XCTAssertEqual(item.minute, 0)
      XCTAssertEqual(item.day, calendar.startOfDay(for: now))
      XCTAssertTrue(item.title.contains(first), item.title)
      XCTAssertTrue(item.title.hasSuffix(second), item.title)
      XCTAssertEqual(FastLane.localPreview(text, items: [], now: now, calendar: calendar), item)
    }
  }

  func testEachTimedReminderGetsItsOwnSlotAndCanShareTheSpokenDay() {
    for text in [
      "明天上午九点提醒我交报告，然后下午三点提醒我打电话",
      "Tomorrow at 9am remind me to submit the report and then remind me at 3pm to call",
    ] {
      let route = plan(text)
      guard case .reminders(let items) = route.decision else { return XCTFail(text) }
      XCTAssertFalse(route.useAgent)
      XCTAssertEqual(items.map(\.hour), [9, 15])
      let day = calendar.startOfDay(for: now.addingTimeInterval(86400))
      XCTAssertEqual(items.map(\.day), [day, day])
      XCTAssertNil(FastLane.oneOffReminder(text, now: now, calendar: calendar))
      XCTAssertNil(FastLane.localPreview(text, items: [], now: now, calendar: calendar))
    }
  }

  func testNamedDatesSurviveAndBareTimesInheritOnlyTheCalendarDay() {
    let examples = [
      (
        "Tomorrow at 9am remind me to pack and then remind me on December 25 at 3pm to call",
        DateComponents(year: 2026, month: 12, day: 25), 15
      ),
      (
        "后天早上六点提醒我收拾，然后早上八点提醒我去机场",
        DateComponents(year: 2026, month: 11, day: 3), 8
      ),
    ]
    for (text, components, hour) in examples {
      guard case .reminders(let items) = plan(text).decision else { return XCTFail(text) }
      XCTAssertEqual(items.count, 2)
      XCTAssertEqual(items.last?.day, calendar.date(from: components), text)
      XCTAssertEqual(items.last?.hour, hour, text)
    }
  }

  func testAmbiguousSequencesNeverAuthorizeAPartialLocalWrite() {
    for text in [
      "今晚九点提醒我拿护照，然后周末出发", "今晚九点提醒我拿护照，然后新建一个待办订票",
      "今晚九点提醒我拿护照，然后算了", "今晚九点提醒我拿护照，然后明天早上出发",
      "Remind me at 9pm to pack and then never mind",
      "Remind me at 9pm to pack and then leave on December 25",
      "九点提醒我收拾行李，然后15:30出发", "九点提醒我买菜然后删除它", "九点提醒我买菜然后取消",
      "今晚九点提醒我买菜，然后明天开会", "今晚九点提醒我买菜，然后半小时后出发",
      "九点提醒我提交，然后帮我查日程", "九点提醒我去车站然后再提醒我取票",
      "九点提醒我提交，然后叫我起床", "九点提醒我提交，然后第二天取票",
      "九点提醒我提交，然后改为取票", "九点提醒我买菜，然后倒计时十分钟",
      "明早九点提醒我提交，然后明早九点提醒我提交", "九点提醒我买菜，然后整理逾期",
      "每天九点提醒我去车站然后取票", "如果明早九点提醒我看表，然后去散步",
      "九点提醒我送货，然后不对，是十点", "明天九点提醒我写信，然后八点提醒我寄信",
      "Remind me to pack and then check in", "Remind me at 9pm to pack and then check in at noon",
      "Remind me at 9pm to pack and then move it", "Remind me at 9pm to pack and then set an alarm",
      "Remind me at 9pm to pack and then wake me up",
      "Remind me at 9pm to pack, then check in at 10pm",
      "Remind me at 9pm to pack and then mark it done",
      "Remind me at 9pm to pack and then undo that",
      "Remind me at 9pm to pack and then show me my calendar",
      "Can you remind me at 9pm to pack and then leave?",
      "He said “remind me at 9pm to pack and then leave”", "Remind me at 9pm to pack and then",
    ] {
      let route = plan(text)
      XCTAssertTrue(route.useAgent || route.decision == .clarifyCorrection, text)
      XCTAssertNil(FastLane.oneOffReminder(text, now: now, calendar: calendar), text)
      XCTAssertNil(FastLane.localPreview(text, items: [], now: now, calendar: calendar), text)
    }
  }

  func testSpokenListsNeverCollapseIntoOneReminder() {
    for text in [
      "明早九点提醒我买菜，下午三点和 Alex 开会。",
      "明天提醒我取快递。再帮我加个日程，晚上七点聚餐。",
      "明早七点叫醒我，九点提醒我买菜，下午三点开会。",
      "明天提醒我买菜，后天交电费。",
      "增加一个 reminder，明天早上8点交报告，下午三点开会。",
      "提醒我买菜，再帮我加一个提醒给妈妈打电话。",
    ] {
      XCTAssertTrue(plan(text).useAgent, text)
      XCTAssertNil(FastLane.localPreview(text, items: [], now: now, calendar: calendar), text)
      XCTAssertTrue(ActionPolicy.asksForAction(text), text)
    }
    guard case .directReminder(let item) = plan("明天上午九点提醒我买牛奶和面包。").decision else {
      return XCTFail("A list of groceries remains a single errand")
    }
    XCTAssertEqual(item.title, "买牛奶和面包")
    XCTAssertEqual(item.hour, 9)
  }

  func testSpokenCorrectionsDoNotAuthorizeAWrongTime() {
    for text in [
      "明天三点提醒我出发，不对是四点。", "帮我定个七点的闹钟。说错了，八点。",
      "提醒我周四，不对，周五下午两点买面包", "提醒我明天九点不对十点开会",
    ] {
      XCTAssertEqual(plan(text).decision, .clarifyCorrection, text)
      XCTAssertFalse(ActionPolicy.asksForAction(text), text)
      XCTAssertNil(FastLane.localPreview(text, items: [], now: now, calendar: calendar), text)
    }
    XCTAssertTrue(ActionPolicy.asksForAction("提醒我核对不对账的款项"))
  }

  func testExplicitSpokenCalendarRequestsReachTheAgentAsEvents() {
    for (text, title) in [
      ("帮我加个日程，明天下午三点看牙。", "看牙"), ("明天下午三点添加一个日历事件，去接机。", "去接机"),
      ("请帮我新建一个日程，明天下午三点拍照。", "拍照"),
    ] {
      XCTAssertTrue(plan(text).useAgent, text)
      XCTAssertTrue(ActionPolicy.asksForAction(text), text)
      let local = FastLane.localPreview(text, items: [], now: now, calendar: calendar)
      XCTAssertEqual(local?.kind, .event, text)
      XCTAssertEqual(local?.title, title, text)
      XCTAssertEqual(local?.hour, 15, text)
    }
    XCTAssertFalse(ChatRouting.requestsEvent("明天提醒我添加一个日程"))
    XCTAssertFalse(ChatRouting.requestsEvent("他说要添加一个日历事件"))
    XCTAssertFalse(ActionPolicy.asksForAction("怎么添加一个日程？"))
    XCTAssertFalse(ActionPolicy.asksForAction("添加一个日历事件需要什么权限"))
  }

  func testOfflineWakeUpWithoutAClockAsksForTimeInsteadOfFindingAFreeSlot() throws {
    let text = "明天上午叫我起床"
    let alarm = try XCTUnwrap(FastLane.localPreview(text, items: [], now: now, calendar: calendar))
    XCTAssertTrue(alarm.ringsAsAlarm)
    XCTAssertNil(alarm.hour)
    XCTAssertNil(alarm.timeWindow)
    XCTAssertFalse(ActionPolicy.autoAddReady(alarm))
  }

  func testSpokenClocksAndMeetingRanges() {
    let alarm = CaptureParser.parse("明早六点四十五", now: now, calendar: calendar, alarm: true)
    XCTAssertEqual(alarm.hour, 6)
    XCTAssertEqual(alarm.minute, 45)
    XCTAssertEqual(calendar.component(.day, from: alarm.day), 2)
    for (words, hour, minute, duration) in [
      ("明天下午两点十五分到三点四十五分", 14, 15, 90),
      ("明天上午十一点半到下午一点", 11, 30, 90),
      ("明天下午两点一刻到下午四点半", 14, 15, 135),
      ("明天上午 9 点 15 分到 10 点 30 分", 9, 15, 75),
    ] {
      let event = CaptureParser.parse(words, now: now, calendar: calendar)
      XCTAssertEqual(event.hour, hour, words)
      XCTAssertEqual(event.minute, minute, words)
      XCTAssertEqual(event.durationMinutes, duration, words)
      XCTAssertEqual(calendar.component(.day, from: event.day), 2, words)
    }
  }

  func testClearReminderRemainsDirectEvenWithAgentCards() {
    for open in [false, true] {
      let route = plan("明天上午9点提醒我倒垃圾", agentOpen: open)
      guard case .directReminder(let capture) = route.decision else {
        return XCTFail("A clear submitted reminder must remain direct")
      }
      XCTAssertEqual(capture.title, "倒垃圾")
      XCTAssertEqual(capture.hour, 9)
      XCTAssertNil(capture.repeatRule)
      XCTAssertFalse(route.useAgent)
      if open { XCTAssertNil(route.previewAnswer) }
    }
  }

  func testCorrectionClarifiesLocallyButBelongsToAnOpenAgentCard() {
    for open in [false, true] {
      var reads = 0
      let route = PiAgent.plan(
        "提醒我周四，不对，周五下午两点买面包", context: ConversationContext(turns: []),
        pending: nil, savedDraft: false, agentHasOpenCards: open, hasLocalTimeContext: true,
        editItems: {
          reads += 1
          return []
        }, now: now, calendar: calendar)
      XCTAssertEqual(route.decision, .clarifyCorrection)
      XCTAssertNil(route.previewAnswer)
      XCTAssertEqual(route.useAgent, open)
      XCTAssertEqual(reads, 0)
    }
  }

  func testFlexibleTimeReachesTheAgentAndOfflineRetainsTheWindow() throws {
    for text in [
      "Cancel NordVPN subs tonight", "Remind me to cancel NordVPN subs tonight", "今晚提醒我倒垃圾",
    ] {
      let route = plan(text)
      XCTAssertEqual(route.decision, .notFastLane, text)
      XCTAssertTrue(route.useAgent, text)
    }
    let capture = try XCTUnwrap(
      FastLane.localPreview(
        "Remind me to cancel NordVPN subs tonight", items: [], now: now, calendar: calendar))
    XCTAssertEqual(capture.timeWindow, .evening)
    XCTAssertNil(capture.hour)
    XCTAssertFalse(capture.isReadyToAdd)
    let exact = plan("Remind me to cancel NordVPN subs at 8pm tonight")
    guard case .directReminder(let timed) = exact.decision else {
      return XCTFail("An explicit time should still use the fast lane")
    }
    XCTAssertEqual(timed.hour, 20)
    XCTAssertNil(timed.timeWindow)
  }

  func testOnlineMaterialCorrectionGoesToTheModel() {
    let route = PiAgent.plan(
      "提醒我周四，不对，周五下午两点买面包", context: ConversationContext(turns: []),
      pending: nil, savedDraft: false, agentHasOpenCards: false, hasLocalTimeContext: false,
      agentAvailable: true,
      editItems: {
        XCTFail("Correction does not require a local lookup")
        return []
      },
      now: now, calendar: calendar)
    XCTAssertTrue(route.useAgent)
  }

  func testQuestionTimeAnswerOnlyReachesLocalPreviewWithLocalContext() {
    XCTAssertNil(plan("How about 5pm?").previewAnswer)
    XCTAssertNotNil(plan("How about 5pm?", timeContext: true).previewAnswer)
    XCTAssertNil(plan("How about 5pm?", agentOpen: true, timeContext: true).previewAnswer)
  }

  func testConversationNeverBecomesAnAnswerOrDirectWrite() {
    for text in ["我明天有什么安排？", "I went hiking yesterday", "What alarms do I have?"] {
      let route = plan(text, timeContext: true)
      XCTAssertEqual(route.decision, .notFastLane, text)
      XCTAssertNil(route.previewAnswer, text)
      XCTAssertTrue(route.useAgent, text)
    }
  }

  func testEventAlarmAndRecurrenceNeverBecomeDirectWrites() {
    for text in ["下周三和 Alex 开会", "Set an alarm for 7am", "每周日下午5点提醒我丢垃圾"] {
      let route = plan(text)
      if case .directReminder = route.decision { XCTFail(text) }
      XCTAssertTrue(route.useAgent, text)
    }
  }

  func testLocalPreviewFollowUpChangesKindWithoutLosingTitleOrTime() throws {
    let draft = try XCTUnwrap(
      FastLane.localPreview(
        "Call Alex tomorrow at 3pm every week", items: [], now: now, calendar: calendar))
    let route = PiAgent.plan(
      "make it an alarm", context: ConversationContext(turns: []), pending: draft,
      savedDraft: false, agentHasOpenCards: false, hasLocalTimeContext: true,
      editItems: { [] }, now: now, calendar: calendar)
    guard case .continuation(let alarm) = route.decision else {
      return XCTFail("The router must resolve the existing preview as a continuation")
    }
    XCTAssertFalse(route.useAgent)
    XCTAssertNil(route.previewAnswer)
    XCTAssertTrue(alarm.ringsAsAlarm)
    XCTAssertEqual(alarm.kindLabel, "New alarm")
    XCTAssertTrue(alarm.summary.hasPrefix("Alarm "))
    XCTAssertEqual(alarm.title, draft.title)
    XCTAssertEqual(alarm.clockTime, draft.clockTime)
  }

  /// Matches AskView: try the router's local answer before dispatching its fallback.
  private func refined(_ draft: Capture, answer text: String) throws -> Capture {
    let route = PiAgent.plan(
      text, context: ConversationContext(turns: []), pending: draft, savedDraft: false,
      agentHasOpenCards: false, hasLocalTimeContext: true, editItems: { [] },
      now: now, calendar: calendar)
    if case .continuation(let result) = route.decision {
      XCTAssertFalse(route.useAgent, text)
      return result
    }
    let answer = try XCTUnwrap(route.previewAnswer, text)
    guard
      case .updated(let result) = FastLane.refine(
        draft, with: answer, now: now, calendar: calendar)
    else { throw NSError(domain: "Expected preview refinement: " + text, code: 1) }
    return result
  }

  func testMigratedFiveCaptureSentences() throws {
    let cases: [(String, String, String?, Bool, Int?)] = [
      ("Call Alex tomorrow at 3pm", "Call Alex", "New reminder", true, 15),
      ("周五晚上7点和朋友聚餐", "和朋友聚餐", nil, false, 19),
      ("明早7点叫我起床", "起床", "New alarm", false, 7),
      ("提醒我下周一交报销单", "交报销单", "New reminder", true, nil),
      ("30分钟后关烤箱", "关烤箱", "New reminder", true, 9),
    ]
    for (text, title, kind, direct, hour) in cases {
      let route = plan(text)
      let capture: Capture
      if case .directReminder(let value) = route.decision {
        XCTAssertTrue(direct, text)
        XCTAssertFalse(route.useAgent, text)
        capture = value
      } else {
        XCTAssertFalse(direct, text)
        XCTAssertTrue(route.useAgent, text)
        capture = try XCTUnwrap(
          FastLane.localPreview(text, items: [], now: now, calendar: calendar))
      }
      XCTAssertTrue(capture.title.contains(title), text)
      if let kind { XCTAssertEqual(capture.kindLabel, kind, text) }
      XCTAssertEqual(capture.hour, hour, text)
      if direct && hour != nil {
        XCTAssertTrue(capture.alertsAtTime(calendar: calendar), text)
      }
      if text == "30分钟后关烤箱" {
        XCTAssertEqual(capture.clockTime(calendar: calendar), now.addingTimeInterval(1800))
      }
      if text == "明早7点叫我起床" {
        XCTAssertTrue(
          capture.summary(now: now, calendar: calendar, locale: Locale(identifier: "en_GB"))
            .hasPrefix("Alarm Tomorrow"))
      }
      if text == "提醒我下周一交报销单" { XCTAssertFalse(capture.ringsAsAlarm) }
    }
  }

  func testMigratedEnglishDinnerCorrectionsKeepTitleKindAndDay() throws {
    var draft = try XCTUnwrap(
      FastLane.localPreview(
        "At 6pm tonight, remind me not to eat dinner again every day.",
        items: [], now: now, calendar: calendar))
    XCTAssertTrue(draft.title.localizedCaseInsensitiveContains("Do not eat dinner again"))
    XCTAssertEqual(draft.kindLabel, "New reminder")
    XCTAssertEqual(draft.hour, 18)
    XCTAssertTrue(calendar.isDate(draft.day, inSameDayAs: now))
    let title = draft.title
    for text in [
      "No, just add an alarm.", "I need you to help me set that alarm.",
      "Make it tomorrow instead.", "Actually, 7pm.",
    ] {
      draft = try refined(draft, answer: text)
      XCTAssertEqual(draft.title, title, text)
      XCTAssertEqual(draft.kindLabel, "New alarm", text)
      XCTAssertEqual(draft.hour, text == "Actually, 7pm." ? 19 : 18, text)
      let dayOffset = text == "Make it tomorrow instead." || text == "Actually, 7pm." ? 1 : 0
      XCTAssertTrue(
        calendar.isDate(draft.day, inSameDayAs: now.addingTimeInterval(Double(dayOffset * 86400))),
        text)
    }
  }

  func testMigratedAnnualBookingRoutesToUndatedReminderThenRenames() throws {
    let text = "Next August book a doctor for an annual check"
    let route = plan(text)
    XCTAssertEqual(route.decision, .notFastLane)
    XCTAssertTrue(route.useAgent)
    let draft = try XCTUnwrap(FastLane.localPreview(text, items: [], now: now, calendar: calendar))
    XCTAssertEqual(draft.kindLabel, "New reminder")
    XCTAssertTrue(draft.title.contains("2027"))
    XCTAssertTrue(draft.title.contains("book a doctor for an annual check"))
    XCTAssertFalse(draft.hasDay)
    XCTAssertNil(draft.taskTiming(calendar: calendar).due)
    let renamed = try refined(draft, answer: "call it Book annual check")
    XCTAssertEqual(renamed.title, "Book annual check")
    XCTAssertEqual(renamed.kindLabel, "New reminder")
    XCTAssertNil(renamed.taskTiming(calendar: calendar).due)
    XCTAssertTrue(renamed.isReadyToAdd)
  }
  func testMigratedExplicitAlarmAndEventUseLocalPreviews() throws {
    for (text, kind) in [
      ("Set an alarm for 7am", "New alarm"),
      ("Dentist appointment tomorrow at 3pm", "New event"),
    ] {
      let route = plan(text)
      XCTAssertEqual(route.decision, .notFastLane, text)
      XCTAssertTrue(route.useAgent, text)
      let preview = try XCTUnwrap(
        FastLane.localPreview(text, items: [], now: now, calendar: calendar))
      XCTAssertEqual(preview.kindLabel, kind, text)
      XCTAssertTrue(preview.isReadyToAdd, text)
    }
  }
}
