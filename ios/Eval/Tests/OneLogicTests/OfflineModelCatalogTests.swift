import Foundation
import XCTest

@testable import TodayCore

final class OfflineModelCatalogTests: XCTestCase {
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
}
