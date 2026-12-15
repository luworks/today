import XCTest

@testable import TodayCore

final class LunaSessionTests: XCTestCase {
  func testLegacyKeychainSessionSurvivesOriginalExpiryAndRejectsStaleResponses() throws {
    let legacy = Data(#"{"token":"current","username":"test","expires":1}"#.utf8)
    XCTAssertNil(LunaSession.restore(from: legacy, legacyConsent: false))
    XCTAssertNotNil(LunaSession.restore(from: legacy, legacyConsent: nil))
    let session = try XCTUnwrap(LunaSession.restore(from: legacy, legacyConsent: true))
    XCTAssertEqual(session.username, "test")
    XCTAssertTrue(session.matches("current"))
    XCTAssertFalse(session.matches("previous"))
    let restored = try JSONDecoder().decode(LunaSession.self, from: JSONEncoder().encode(session))
    XCTAssertTrue(restored.matches("current"))
  }

  func testVoiceInputOnlyAcceptsBoundedAudioAndNonblankTranscripts() {
    XCTAssertFalse(LunaTranscription.accepts(byteCount: 0))
    XCTAssertTrue(LunaTranscription.accepts(byteCount: 2_097_152))
    XCTAssertFalse(LunaTranscription.accepts(byteCount: 2_097_153))
    XCTAssertEqual(
      LunaTranscription.transcript(from: Data(#"{"text":" 明早七点叫我。\n"}"#.utf8)), "明早七点叫我。")
    for response in [#"{"text":" \n "}"#, #"{"error":"unavailable"}"#, "invalid"] {
      XCTAssertNil(LunaTranscription.transcript(from: Data(response.utf8)))
    }
  }
}
