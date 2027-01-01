import Foundation
import XCTest

@testable import TodayCore

final class OfflineCaptureTests: XCTestCase {
  private var calendar: Calendar {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "America/Los_Angeles")!
    return cal
  }

  private var now: Date {
    // Tue 2026-12-15 08:30 America/Los_Angeles
    calendar.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: 8, minute: 30))!
  }

  func testCatalogPinsAllSevenChecksumsAndRevision() {
    XCTAssertEqual(OfflineModelCatalog.requiredFiles.count, 7)
    XCTAssertGreaterThan(OfflineModelCatalog.totalExpectedBytes, 1_700_000_000)
    for file in OfflineModelCatalog.requiredFiles {
      XCTAssertEqual(file.sha256.count, 64, "Missing SHA-256 for \(file.filename)")
      XCTAssertGreaterThan(file.expectedByteCount, 0)
      XCTAssertTrue(file.downloadURL.absoluteString.contains(OfflineModelCatalog.revision))
    }
    XCTAssertEqual(OfflineModelCatalog.progressFraction(completedBytes: 0, totalBytes: 0), 0)
    XCTAssertEqual(OfflineModelCatalog.progressFraction(completedBytes: 50, totalBytes: 100), 0.5)
    XCTAssertEqual(OfflineModelCatalog.progressFraction(completedBytes: 200, totalBytes: 100), 1)
  }

  func testPolicyBlocksQuestionsEditsAndReportedSpeech() {
    let existing = [
      EditItem(
        id: "e1", type: "event", title: "牙医", start: now.addingTimeInterval(86_400),
        minutes: 60, attendees: 0)
    ]
    XCTAssertFalse(
      OfflineCapturePolicy.shouldAttempt(
        "老板刚才说让我明天九点开会，你说我要不要去？",
        editItems: { existing }, now: now, calendar: calendar))
    XCTAssertFalse(
      OfflineCapturePolicy.shouldAttempt(
        "把明天的牙医改到下午四点",
        editItems: { existing }, now: now, calendar: calendar))
    XCTAssertTrue(
      OfflineCapturePolicy.shouldAttempt(
        "明早七点叫我起床，上午九点到十点开会，下午三点提醒我交报告",
        editItems: { existing }, now: now, calendar: calendar))
    XCTAssertTrue(
      OfflineCapturePolicy.shouldAttempt(
        "Set an alarm for 6:30 tomorrow morning and remind me to call Alex at 3pm",
        editItems: { existing }, now: now, calendar: calendar))
  }

  func testParserExtractsFromThinkTagsToolCallAndFences() {
    let raw = """
      <think>Need to create an alarm.</think>
      <tool_call>
      {"name":"propose_create","arguments":{"items":[{"kind":"alarm","title":"起床","when_text":"明早七点半","repeat":null}]}}
      </tool_call>
      """
    let items = OfflineCaptureParser.extractItems(from: raw)
    XCTAssertEqual(items.count, 1)
    XCTAssertEqual(items[0].kind, "alarm")
    XCTAssertEqual(items[0].title, "起床")
    XCTAssertEqual(items[0].whenText, "明早七点半")

    let fenced = """
      ```json
      {"items":[{"kind":"reminder","title":"交报告","when_text":"明天下午三点","repeat":null}]}
      ```
      """
    let fencedItems = OfflineCaptureParser.extractItems(from: fenced)
    XCTAssertEqual(fencedItems.count, 1)
    XCTAssertEqual(fencedItems[0].kind, "reminder")
  }

  func testResolveCarriesSharedDayAcrossMultiItemChineseBatch() {
    let items = [
      OfflineCaptureItem(kind: "alarm", title: "起床", whenText: "七点"),
      OfflineCaptureItem(kind: "event", title: "开会", whenText: "上午九点到十点"),
      OfflineCaptureItem(kind: "reminder", title: "交报告", whenText: "下午三点"),
    ]
    let captures = OfflineCaptureParser.resolve(
      items,
      sourceText: "明早七点叫我起床，上午九点到十点开会，下午三点提醒我交报告",
      now: now,
      calendar: calendar
    )
    XCTAssertEqual(captures.count, 3)
    let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now))!

    XCTAssertTrue(captures[0].ringsAsAlarm)
    XCTAssertEqual(captures[0].hour, 7)
    XCTAssertTrue(calendar.isDate(captures[0].day, inSameDayAs: tomorrow))

    XCTAssertEqual(captures[1].kind, .event)
    XCTAssertEqual(captures[1].hour, 9)
    XCTAssertEqual(captures[1].durationMinutes, 60)
    XCTAssertTrue(calendar.isDate(captures[1].day, inSameDayAs: tomorrow))

    XCTAssertEqual(captures[2].kind, .task)
    XCTAssertFalse(captures[2].ringsAsAlarm)
    XCTAssertEqual(captures[2].hour, 15)
    XCTAssertTrue(calendar.isDate(captures[2].day, inSameDayAs: tomorrow))
  }

  func testResolveRejectsHallucinatedAlarmTimeAndFabricatedNow() {
    let hallucinated = [OfflineCaptureItem(kind: "alarm", title: "起床", whenText: "07:00")]
    XCTAssertTrue(
      OfflineCaptureParser.resolve(
        hallucinated, sourceText: "给我设个起床闹钟", now: now, calendar: calendar
      ).isEmpty)

    let nullAlarm = [OfflineCaptureItem(kind: "alarm", title: "起床", whenText: "null")]
    XCTAssertTrue(
      OfflineCaptureParser.resolve(
        nullAlarm, sourceText: "给我设个起床闹钟", now: now, calendar: calendar
      ).isEmpty)

    let fabricatedNow = [OfflineCaptureItem(kind: "alarm", title: "起床", whenText: "现在")]
    XCTAssertTrue(
      OfflineCaptureParser.resolve(
        fabricatedNow, sourceText: "给我设个起床闹钟", now: now, calendar: calendar
      ).isEmpty)
  }

  func testMorningAlarmUsesMorningHourNotEvening() {
    let items = [OfflineCaptureItem(kind: "alarm", title: "起床", whenText: "六点半")]
    let captures = OfflineCaptureParser.resolve(
      items, sourceText: "六点半叫我起床", now: now, calendar: calendar)
    XCTAssertEqual(captures.count, 1)
    XCTAssertEqual(captures[0].hour, 6)
    XCTAssertEqual(captures[0].minute, 30)
  }

  func testSharedDayRespectsLongestMatchForwardOnlyAndEveningPeriod() {
    // 1. 大后天 (+3 days) must not match 后天 (+2 days)
    let plus3 = calendar.date(byAdding: .day, value: 3, to: calendar.startOfDay(for: now))!
    let daHouTian = OfflineCaptureParser.resolve(
      [OfflineCaptureItem(kind: "reminder", title: "交报告", whenText: "下午三点")],
      sourceText: "大后天下午三点提醒我交报告", now: now, calendar: calendar)
    XCTAssertEqual(daHouTian.count, 1)
    XCTAssertTrue(calendar.isDate(daHouTian[0].day, inSameDayAs: plus3))

    // 2. 明晚八点吃饭，九点打电话 -> second item stays at 21:00 (not 09:00)
    let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now))!
    let evening = OfflineCaptureParser.resolve(
      [
        OfflineCaptureItem(kind: "event", title: "吃饭", whenText: "明晚八点"),
        OfflineCaptureItem(kind: "reminder", title: "打电话", whenText: "九点"),
      ],
      sourceText: "明晚八点吃饭，九点打电话", now: now, calendar: calendar)
    XCTAssertEqual(evening.count, 2)
    XCTAssertEqual(evening[0].hour, 20)
    XCTAssertEqual(evening[1].hour, 21)
    XCTAssertTrue(calendar.isDate(evening[1].day, inSameDayAs: tomorrow))

    // 3. Forward-only: later "tomorrow" must NOT move earlier "5pm" call to tomorrow
    let today = calendar.startOfDay(for: now)
    let mixedDays = OfflineCaptureParser.resolve(
      [
        OfflineCaptureItem(kind: "reminder", title: "call mom", whenText: "5pm"),
        OfflineCaptureItem(kind: "alarm", title: "Wake up", whenText: "7am tomorrow"),
      ],
      sourceText: "call mom at 5pm and set an alarm for 7am tomorrow",
      now: now, calendar: calendar)
    XCTAssertEqual(mixedDays.count, 2)
    XCTAssertTrue(calendar.isDate(mixedDays[0].day, inSameDayAs: today))
    XCTAssertEqual(mixedDays[0].hour, 17)
    XCTAssertTrue(calendar.isDate(mixedDays[1].day, inSameDayAs: tomorrow))
    XCTAssertEqual(mixedDays[1].hour, 7)

    // 4. Chinese weekday carry: 周五上午九点开会，下午三点交报告
    let friday = calendar.date(byAdding: .day, value: 3, to: today)!  // Tue Dec 15 -> Fri Dec 18
    let weekdayBatch = OfflineCaptureParser.resolve(
      [
        OfflineCaptureItem(kind: "event", title: "开会", whenText: "周五上午九点"),
        OfflineCaptureItem(kind: "reminder", title: "交报告", whenText: "下午三点"),
      ],
      sourceText: "周五上午九点开会，下午三点提醒我交报告", now: now, calendar: calendar)
    XCTAssertEqual(weekdayBatch.count, 2)
    XCTAssertTrue(calendar.isDate(weekdayBatch[0].day, inSameDayAs: friday))
    XCTAssertTrue(calendar.isDate(weekdayBatch[1].day, inSameDayAs: friday))
  }

  func testRejectsDatelessEventAndUnreadableRepeat() {
    // Bare past time (7am when now is 8:30am) without an explicit day must NOT create an event.
    let datelessEvent = [OfflineCaptureItem(kind: "event", title: "Standup", whenText: "7am")]
    XCTAssertTrue(
      OfflineCaptureParser.resolve(
        datelessEvent, sourceText: "Add Standup at 7am", now: now, calendar: calendar
      ).isEmpty)

    // Unreadable repeat must be rejected instead of silently downgraded to one-off.
    let badRepeat = [
      OfflineCaptureItem(
        kind: "reminder", title: "交周报", whenText: "明天下午三点", repeatRule: "every blue moon")
    ]
    XCTAssertTrue(
      OfflineCaptureParser.resolve(
        badRepeat, sourceText: "每周明天下午三点交周报", now: now, calendar: calendar
      ).isEmpty)
  }

  func testResolveAllowsUndatedReminderAndTimeWindowReminder() {
    let errand = [OfflineCaptureItem(kind: "reminder", title: "预约下周的牙医", whenText: nil)]
    let captures = OfflineCaptureParser.resolve(
      errand, sourceText: "提醒我预约下周的牙医", now: now, calendar: calendar)
    XCTAssertEqual(captures.count, 1)
    XCTAssertEqual(captures[0].kind, .task)
    XCTAssertEqual(captures[0].title, "预约下周的牙医")
    XCTAssertFalse(captures[0].hasDay)
    XCTAssertNil(captures[0].hour)

    let window = [OfflineCaptureItem(kind: "reminder", title: "买牛奶", whenText: "今晚")]
    let windowCaptures = OfflineCaptureParser.resolve(
      window, sourceText: "今晚提醒我买牛奶", now: now, calendar: calendar)
    XCTAssertEqual(windowCaptures.count, 1)
    XCTAssertNotNil(windowCaptures[0].timeWindow)
  }

  func testRejectsFabricatedDayFlippedPeriodAndMismatchedRepeat() {
    // 1. No day spoken -> model invents "明天三点" -> rejected
    XCTAssertTrue(
      OfflineCaptureParser.resolve(
        [OfflineCaptureItem(kind: "event", title: "和张三开会", whenText: "明天三点")],
        sourceText: "七点叫我起床，然后添加和张三开会的日程，三点",
        now: now, calendar: calendar
      ).isEmpty)

    // 2. "明天七点" mutated to "后天七点" -> rejected
    XCTAssertTrue(
      OfflineCaptureParser.resolve(
        [OfflineCaptureItem(kind: "alarm", title: "起床", whenText: "后天七点")],
        sourceText: "明天七点叫我起床", now: now, calendar: calendar
      ).isEmpty)

    // 3. Flipped AM/PM (7am -> 7pm) -> rejected
    XCTAssertTrue(
      OfflineCaptureParser.resolve(
        [OfflineCaptureItem(kind: "alarm", title: "Wake up", whenText: "7pm tomorrow")],
        sourceText: "set an alarm for 7am tomorrow", now: now, calendar: calendar
      ).isEmpty)

    // 4. Mismatched repeat frequency ("every day" -> "every week") -> rejected
    XCTAssertTrue(
      OfflineCaptureParser.resolve(
        [
          OfflineCaptureItem(
            kind: "reminder", title: "take pills", whenText: "9am", repeatRule: "every week")
        ],
        sourceText: "remind me to take pills every day at 9am",
        now: now, calendar: calendar
      ).isEmpty)

    // 5. "every weekday" must not approve "every week", and "every Monday" must not approve "every Tuesday"
    XCTAssertTrue(
      OfflineCaptureParser.resolve(
        [
          OfflineCaptureItem(
            kind: "reminder", title: "standup", whenText: "9am", repeatRule: "every week")
        ],
        sourceText: "remind me of standup every weekday at 9am",
        now: now, calendar: calendar
      ).isEmpty)
    XCTAssertTrue(
      OfflineCaptureParser.resolve(
        [
          OfflineCaptureItem(
            kind: "reminder", title: "sync", whenText: "9am", repeatRule: "every Tuesday")
        ],
        sourceText: "remind me to sync every Monday at 9am",
        now: now, calendar: calendar
      ).isEmpty)
    XCTAssertTrue(
      OfflineCaptureParser.resolve(
        [
          OfflineCaptureItem(
            kind: "reminder", title: "开会", whenText: "上午九点", repeatRule: "每周二")
        ],
        sourceText: "每周一上午九点开会",
        now: now, calendar: calendar
      ).isEmpty)
  }

  func testDayInsideTitleOrAfterAnyConnectorDoesNotShiftEarlierItems() {
    let today = calendar.startOfDay(for: now)
    let tomorrow = calendar.date(byAdding: .day, value: 1, to: today)!

    // 1. Day word inside title ("Friday report") must not move reminders to Friday
    let titleDay = OfflineCaptureParser.resolve(
      [
        OfflineCaptureItem(
          kind: "reminder", title: "call Bob about the Friday report", whenText: "3pm"),
        OfflineCaptureItem(kind: "reminder", title: "email Sam", whenText: "4pm"),
      ],
      sourceText:
        "remind me to call Bob about the Friday report at 3pm and remind me to email Sam at 4pm",
      now: now, calendar: calendar)
    XCTAssertEqual(titleDay.count, 2)
    XCTAssertTrue(calendar.isDate(titleDay[0].day, inSameDayAs: today))
    XCTAssertTrue(calendar.isDate(titleDay[1].day, inSameDayAs: today))

    // 2. Any connector ("然后", "接着", "then") isolates later clause's day
    let zhConnector = OfflineCaptureParser.resolve(
      [
        OfflineCaptureItem(kind: "reminder", title: "打电话", whenText: "下午五点"),
        OfflineCaptureItem(kind: "alarm", title: "起床", whenText: "明早七点"),
      ],
      sourceText: "下午五点提醒我打电话接着明早七点叫我起床",
      now: now, calendar: calendar)
    XCTAssertEqual(zhConnector.count, 2)
    XCTAssertTrue(calendar.isDate(zhConnector[0].day, inSameDayAs: today))
    XCTAssertTrue(calendar.isDate(zhConnector[1].day, inSameDayAs: tomorrow))

    let enThen = OfflineCaptureParser.resolve(
      [
        OfflineCaptureItem(kind: "reminder", title: "call Bob", whenText: "5pm"),
        OfflineCaptureItem(kind: "alarm", title: "Wake up", whenText: "7am tomorrow"),
      ],
      sourceText: "remind me to call Bob at 5pm then wake me up at 7am tomorrow",
      now: now, calendar: calendar)
    XCTAssertEqual(enThen.count, 2)
    XCTAssertTrue(calendar.isDate(enThen[0].day, inSameDayAs: today))
    XCTAssertTrue(calendar.isDate(enThen[1].day, inSameDayAs: tomorrow))

    // 3. Normalized when_text ("下午5点", "5pm") not verbatim in source must not carry later day backward
    let zhNormalized = OfflineCaptureParser.resolve(
      [
        OfflineCaptureItem(kind: "reminder", title: "打电话", whenText: "下午5点"),
        OfflineCaptureItem(kind: "alarm", title: "起床", whenText: "明早7点"),
      ],
      sourceText: "下午五点提醒我打电话接着明早七点叫我起床",
      now: now, calendar: calendar)
    XCTAssertEqual(zhNormalized.count, 2)
    XCTAssertTrue(calendar.isDate(zhNormalized[0].day, inSameDayAs: today))
    XCTAssertTrue(calendar.isDate(zhNormalized[1].day, inSameDayAs: tomorrow))

    let enSpaced = OfflineCaptureParser.resolve(
      [
        OfflineCaptureItem(kind: "reminder", title: "call Bob", whenText: "5pm"),
        OfflineCaptureItem(kind: "alarm", title: "Wake up", whenText: "7am tomorrow"),
      ],
      sourceText: "remind me to call Bob at 5 pm then wake me up tomorrow at 7am",
      now: now, calendar: calendar)
    XCTAssertEqual(enSpaced.count, 2)
    XCTAssertTrue(calendar.isDate(enSpaced[0].day, inSameDayAs: today))
    XCTAssertTrue(calendar.isDate(enSpaced[1].day, inSameDayAs: tomorrow))

    // 4. Dropped day in single-item output fails closed instead of silently landing on today
    let droppedDay = OfflineCaptureParser.resolve(
      [OfflineCaptureItem(kind: "reminder", title: "call Bob", whenText: "5pm")],
      sourceText: "remind me to call Bob at 5pm tomorrow",
      now: now, calendar: calendar)
    XCTAssertTrue(droppedDay.isEmpty)
  }
}
