import Foundation
import TodayCore
import TodayData
import XCTest

final class SpeedOptimizationTests: XCTestCase {
  private var utcCalendar: Calendar {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "UTC")!
    return cal
  }

  private var pacificCalendar: Calendar {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "America/Los_Angeles")!
    return cal
  }

  private func date(
    _ year: Int, _ month: Int, _ day: Int, _ hour: Int = 9, _ minute: Int = 0,
    calendar: Calendar
  ) -> Date {
    calendar.date(
      from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
  }

  // MARK: Recurrence O(1) fast-forward & nextOccurrence

  func testRecurrenceFastForwardMatchesStepByStepAcrossYearsAndDST() {
    let cal = pacificCalendar
    let start = date(2020, 1, 31, 9, 30, calendar: cal)
    let window = DateInterval(
      start: date(2026, 3, 1, 0, 0, calendar: cal),
      end: date(2026, 4, 15, 0, 0, calendar: cal))

    let rules: [RepeatRule] = [
      .daily,
      .weekdays,
      .weekly,
      .weeklyOn([2, 4, 6]),
      .monthly,
      .yearly,
    ]
    for rule in rules {
      let fast = Recurrence.occurrences(
        start: start, duration: 3_600, rule: rule, in: window, calendar: cal)
      var expected: [Date] = []
      var d = start
      while d < window.end {
        if d.addingTimeInterval(3_600) > window.start { expected.append(d) }
        let next = rule.next(after: d, calendar: cal)
        guard next > d else { break }
        d = next
      }
      XCTAssertEqual(fast, expected, "Fast-forward mismatch for rule \(rule)")
    }
  }

  func testRecurrenceNextOccurrenceMatchesFirstAfterThreshold() {
    let cal = pacificCalendar
    let start = date(2021, 5, 10, 14, 0, calendar: cal)
    let threshold = date(2026, 11, 2, 12, 0, calendar: cal)
    let rules: [RepeatRule] = [
      .daily, .weekdays, .weekly, .weeklyOn([1, 3, 5]), .monthly, .yearly,
    ]
    for rule in rules {
      let next = Recurrence.nextOccurrence(
        start: start, duration: 1_800, rule: rule, after: threshold, calendar: cal)
      let window = DateInterval(
        start: threshold,
        end: cal.date(byAdding: .year, value: 2, to: threshold)!)
      let firstFromWindow = Recurrence.occurrences(
        start: start, duration: 1_800, rule: rule, in: window, calendar: cal
      ).first
      XCTAssertEqual(next, firstFromWindow, "nextOccurrence mismatch for \(rule)")
    }
  }

  // MARK: JSONValue fast parse & utf8ByteCount & LunaStreamDecoder

  func testJSONValueParseHandlesTypesAndByteCount() {
    let raw =
      "{\"ok\":true,\"zero\":0,\"one\":1,\"n\":3.5,\"nil\":null,\"arr\":[1,\"a\\n\"],\"s\":\"你好\"}"
    let parsed = JSONValue.parse(Data(raw.utf8))
    guard case .object(let map) = parsed else {
      XCTFail("Expected object")
      return
    }
    XCTAssertEqual(map["ok"], .bool(true))
    XCTAssertEqual(map["zero"], .number(0))
    XCTAssertEqual(map["one"], .number(1))
    XCTAssertEqual(map["n"], .number(3.5))
    XCTAssertEqual(map["nil"], .null)
    XCTAssertEqual(map["arr"], .array([.number(1), .string("a\n")]))
    XCTAssertEqual(map["s"], .string("你好"))
    XCTAssertGreaterThan(parsed!.utf8ByteCount, 40)
  }

  func testLunaStreamDecoderSkipsIgnoredDeltasAndParsesCompleted() throws {
    var decoder = LunaStreamDecoder()
    let ignored =
      "data: {\"type\":\"response.function_call_arguments.delta\",\"delta\":\"{\\\"a\\\":1}\"}"
    XCTAssertEqual(try decoder.feed(line: ignored), [])
    XCTAssertEqual(try decoder.feed(line: ""), [])

    let textDelta = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Hello\"}"
    XCTAssertEqual(try decoder.feed(line: textDelta), [])
    let deltaEvents = try decoder.feed(line: "")
    XCTAssertEqual(deltaEvents, [.textDelta("Hello")])

    let completed =
      "data: {\"type\":\"response.completed\",\"response\":{\"output\":[{\"type\":\"message\","
      + "\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"Hello\"}]}]}}"
    XCTAssertEqual(try decoder.feed(line: completed), [])
    let doneEvents = try decoder.feed(line: "")
    XCTAssertTrue(decoder.finished)
    XCTAssertEqual(doneEvents.count, 1)
  }

  // MARK: AgentHistory O(1) shortID consistency across Codable round-trip

  func testAgentHistoryShortIDPersistsAcrossRoundTrip() throws {
    var history = AgentHistory(now: date(2026, 12, 5, 10, 0, calendar: utcCalendar))
    let id1 = history.shortID(for: "task:alpha", prefix: "t")
    let id2 = history.shortID(for: "task:beta", prefix: "t")
    XCTAssertEqual(id1, "t1")
    XCTAssertEqual(id2, "t2")
    XCTAssertEqual(history.shortID(for: "task:alpha", prefix: "t"), "t1")

    let data = try JSONEncoder().encode(history)
    var decoded = try JSONDecoder().decode(AgentHistory.self, from: data)
    XCTAssertEqual(decoded.shortID(for: "task:alpha", prefix: "t"), "t1")
    XCTAssertEqual(decoded.shortID(for: "task:gamma", prefix: "t"), "t3")
  }

  // MARK: FastLane lazy editItems closure

  func testFastLaneLooksLikeEditSkipsLazyItemsForPlainQuestion() {
    let cal = utcCalendar
    let now = date(2026, 12, 5, 10, 0, calendar: cal)
    var evaluated = false
    let result = FastLane.looksLikeEdit(
      "What is on my schedule today?",
      items: {
        evaluated = true
        return []
      },
      now: now,
      calendar: cal)
    XCTAssertFalse(result)
    XCTAssertFalse(evaluated, "Plain question should short-circuit before building edit items")
  }

  // MARK: SearchMatch pre-split words & RegexCache

  func testSearchMatchWordsOverloadMatchesStringOverload() {
    let fields = ["Quarterly Budget Review", "Prepare slides", "Work"]
    let query = "budget review"
    let words = SearchMatch.words(for: query)
    XCTAssertEqual(
      SearchMatch.matches(words: words, in: fields),
      SearchMatch.matches(query, in: fields))
    XCTAssertTrue(SearchMatch.matches(words: words, in: fields))
    XCTAssertFalse(SearchMatch.matches(words: SearchMatch.words(for: "dentist"), in: fields))
  }

  func testRegexCacheReturnsCompiledExpressionAndReusesIt() {
    let first = RegexCache.regex("\\b\\d{1,2}:\\d{2}\\b", caseInsensitive: true)
    let second = RegexCache.regex("\\b\\d{1,2}:\\d{2}\\b", caseInsensitive: true)
    XCTAssertNotNil(first)
    XCTAssertTrue(first === second)
    XCTAssertTrue(RegexCache.containsMatch("\\b\\d{1,2}:\\d{2}\\b", in: "Meet at 14:30"))
  }

  // MARK: ActivityStore batched subject_ref query & includeSnapshot

  func testActivityStoreBatchedSubjectQueryMatchesPerRefPage() throws {
    let store = try ActivityStore(location: .memory)
    let cal = utcCalendar
    let base = date(2026, 12, 1, 9, 0, calendar: cal)
    var batch: [ActivityEvent] = []
    for refIndex in 0..<3 {
      for i in 0..<5 {
        var event = ActivityEvent(
          kind: i.isMultiple(of: 2) ? DayHistory.observationKind : "change.completed",
          tier: .changes, actor: "system", channel: "app",
          at: base.addingTimeInterval(Double(refIndex * 100 + i)), calendar: cal)
        event.title = "Item \(refIndex)-\(i)"
        event.subjectKind = "task"
        event.subjectRef = "ref-\(refIndex)"
        event.snapshot = Data([1, 2, 3])
        batch.append(event)
      }
    }
    try store.insert(batch)

    let refs = ["ref-0", "ref-1", "ref-2"]
    let batched = try store.events(
      forSubjectRefs: refs, kinds: [DayHistory.observationKind], limitPerRef: 2,
      includeSnapshot: false)
    XCTAssertEqual(batched.count, 6)
    XCTAssertTrue(batched.allSatisfy { !$0.hasSnapshot })

    let perRef = try refs.flatMap {
      try store.page(
        ActivityQuery(subjectRef: $0, kinds: [DayHistory.observationKind]), limit: 2)
    }
    XCTAssertEqual(Set(batched.map(\.uid)), Set(perRef.map(\.uid)))
  }

  // MARK: TodayFocusStore O(1) lookup & activeSettledIdentities

  func testTodayFocusStoreActiveRecordsAndLocalReferenceIndex() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "focus-speed-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let url = dir.appendingPathComponent("focus-v1.json")
    let cal = utcCalendar
    let day = date(2026, 12, 5, 10, 0, calendar: cal)
    let store = try TodayFocusStore(location: .file(url))
    let identity = FocusIdentity(
      provider: "today.local", account: "local-store", calendar: "reminder", item: "task-ref-1")
    try store.set(
      state: .settled, for: identity, now: day, localReference: "task-ref-1", on: day,
      calendar: cal)

    XCTAssertEqual(store.records(forLocalReference: "task-ref-1").count, 1)
    XCTAssertEqual(store.activeSettledIdentities(on: day, calendar: cal), [identity])
    XCTAssertEqual(store.activeRecords(on: day, calendar: cal).count, 1)

    let reopened = try TodayFocusStore(location: .file(url))
    XCTAssertEqual(reopened.activeSettledIdentities(on: day, calendar: cal), [identity])
  }
}
