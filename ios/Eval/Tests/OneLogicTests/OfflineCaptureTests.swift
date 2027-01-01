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

  func testCatalogPinsModelRevisionAndChecksums() {
    XCTAssertEqual(OfflineModelCatalog.requiredFiles.count, 7)
    XCTAssertGreaterThan(OfflineModelCatalog.totalExpectedBytes, 1_700_000_000)
    let weights = OfflineModelCatalog.requiredFiles.first { $0.filename == "model.safetensors" }
    XCTAssertEqual(weights?.sha256?.count, 64)
    XCTAssertTrue(
      weights?.downloadURL.absoluteString.contains(OfflineModelCatalog.revision) == true)
    XCTAssertEqual(OfflineModelCatalog.progressFraction(completedBytes: 0, totalBytes: 0), 0)
    XCTAssertEqual(OfflineModelCatalog.progressFraction(completedBytes: 50, totalBytes: 100), 0.5)
    XCTAssertEqual(OfflineModelCatalog.progressFraction(completedBytes: 200, totalBytes: 100), 1)
  }

  func testPolicyBlocksQuestionsEditsAndReportedSpeech() {
    let existing = [
      EditItem(id: "e1", kind: .event, title: "牙医", when: now.addingTimeInterval(86_400))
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

  func testResolveRejectsAlarmWithoutExplicitTimeAndFabricatedNow() {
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

  func testResolveAllowsUndatedReminderErrand() {
    let errand = [OfflineCaptureItem(kind: "reminder", title: "预约下周的牙医", whenText: nil)]
    let captures = OfflineCaptureParser.resolve(
      errand, sourceText: "提醒我预约下周的牙医", now: now, calendar: calendar)
    XCTAssertEqual(captures.count, 1)
    XCTAssertEqual(captures[0].kind, .task)
    XCTAssertEqual(captures[0].title, "预约下周的牙医")
    XCTAssertFalse(captures[0].hasDay)
    XCTAssertNil(captures[0].hour)
  }
}
