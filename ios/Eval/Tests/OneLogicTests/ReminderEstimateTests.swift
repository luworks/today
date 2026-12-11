import XCTest

@testable import TodayCore

final class ReminderEstimateTests: XCTestCase {
  func testNewReminderAndClearedEstimateStayUnknownToThePlanner() {
    var estimate = ReminderEstimate()
    XCTAssertNil(estimate.selection)
    XCTAssertFalse(estimate.choices.contains(25))
    estimate.selection = 45
    XCTAssertEqual(
      GapFit.Reminder(minutes: estimate.minutes, due: nil, dueHasTime: false).statedMinutes, 45)
    estimate.selection = nil
    XCTAssertNil(
      GapFit.Reminder(minutes: estimate.minutes, due: nil, dueHasTime: false).statedMinutes)
  }

  func testImportedEstimateRemainsSelectableAndLegacyUnknownRoundTrips() {
    var imported = ReminderEstimate(minutes: 37)
    XCTAssertEqual(imported.minutes, 37)
    imported.selection = 60
    XCTAssertTrue(imported.choices.contains(37))
    imported.selection = nil
    XCTAssertEqual(imported.minutes, GapFit.unstatedMinutes)
    let legacy = ReminderEstimate(minutes: 0)
    XCTAssertNil(legacy.selection)
    XCTAssertEqual(legacy.minutes, 0)
  }

  func testUndoRestoresOnlyTheEstimateAndRefusesAChangedReminder() {
    var estimate = ReminderEstimate(minutes: 37)
    estimate.selection = 15
    let saved = TaskSnapshot(title: "Outline", durationMinutes: estimate.minutes)
    XCTAssertEqual(estimate.previousMinutes(saved: saved, current: saved), 37)
    var changed = saved
    changed.due = Date(timeIntervalSince1970: 1_800_000_000)
    XCTAssertNil(estimate.previousMinutes(saved: saved, current: changed))
    changed = saved
    changed.durationMinutes = 30
    XCTAssertNil(estimate.previousMinutes(saved: saved, current: changed))
  }
}
