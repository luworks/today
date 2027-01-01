import Foundation

public struct OfflineModelFile: Equatable, Sendable {
  public let filename: String
  public let expectedByteCount: Int64
  public let sha256: String

  public init(filename: String, expectedByteCount: Int64, sha256: String) {
    self.filename = filename
    self.expectedByteCount = expectedByteCount
    self.sha256 = sha256
  }

  public var downloadURL: URL {
    let base = "https://huggingface.co/\(OfflineModelCatalog.repoID)/resolve/"
    return URL(string: "\(base)\(OfflineModelCatalog.revision)/\(filename)")!
  }
}

public enum OfflineModelCatalog {
  public static let displayName = "Qwen 3.5 2B (4-bit)"
  public static let repoID = "mlx-community/Qwen3.5-2B-4bit"
  public static let revision = "674aaa7240b91e8012fcad5d791b7dfe5ba90207"
  public static let minimumFreeDiskBytes: Int64 = 2_200_000_000
  public static let minimumAvailableMemoryBytes: UInt64 = 2_200 * 1024 * 1024

  public static let requiredFiles: [OfflineModelFile] = [
    OfflineModelFile(
      filename: "config.json",
      expectedByteCount: 3_113,
      sha256: "beb7fc5a6e0405fe332821cf1a8ef7b69bb390a8c8933171647de5579debf949"
    ),
    OfflineModelFile(
      filename: "chat_template.jinja",
      expectedByteCount: 7_755,
      sha256: "273d8e0e683b885071fb17e08d71e5f2a5ddfb5309756181681de4f5a1822d80"
    ),
    OfflineModelFile(
      filename: "tokenizer_config.json",
      expectedByteCount: 1_139,
      sha256: "e98f1901ac6f0adff67b1d540bfa0c36ac1a0cf59eb72ed78146ef89aafa1182"
    ),
    OfflineModelFile(
      filename: "model.safetensors.index.json",
      expectedByteCount: 81_722,
      sha256: "8294c05cca7d53a6c33e3db2b379539bd296d054e0b689711b16b6ac93c7e49d"
    ),
    OfflineModelFile(
      filename: "vocab.json",
      expectedByteCount: 6_722_759,
      sha256: "ce99b4cb2983d118806ce0a8b777a35b093e2000a503ebde25853284c9dfa003"
    ),
    OfflineModelFile(
      filename: "tokenizer.json",
      expectedByteCount: 19_989_343,
      sha256: "87a7830d63fcf43bf241c3c5242e96e62dd3fdc29224ca26fed8ea333db72de4"
    ),
    OfflineModelFile(
      filename: "model.safetensors",
      expectedByteCount: 1_722_271_785,
      sha256: "713fe7e5d3c3965f7106b0d0ee17615f7869c23c8d327996df8c1196fbcf07d5"
    ),
  ]

  public static var totalExpectedBytes: Int64 {
    requiredFiles.reduce(0) { $0 + $1.expectedByteCount }
  }

  public static func progressFraction(completedBytes: Int64, totalBytes: Int64) -> Double {
    guard totalBytes > 0 else { return 0 }
    return min(max(Double(completedBytes) / Double(totalBytes), 0), 1)
  }
}

public enum OfflineCapturePrompt {
  public static let system = """
    You are Today's offline iPhone planner parser.
    Extract new reminders, events, or alarms the user clearly asks to create.
    Reply with a single JSON object only (no markdown, no explanation):
    {"items":[{"kind":"reminder"|"event"|"alarm","title":"short title without date/time","when_text":"verbatim date/time words or null","repeat":"plain repeat rule or null"}]}
    If nothing should be created (question, quoted speech, edit/delete request, alarm missing time, event missing day), reply:
    {"items":[]}
    Rules:
    - "叫我起床"/"wake me up" -> kind="alarm" (must include explicit clock time or delay; otherwise return {"items":[]}).
    - Meeting/appointment with a day/time -> kind="event".
    - Task/errand/"remind me"/"提醒我" -> kind="reminder" (when_text may be null for undated errands such as "预约下周的牙医").
    - Split multiple actions in order. Copy date/time words verbatim into when_text; carry a shared day ("明早"->"明天") forward across clauses, never carry the previous time of day.
    """
}

public enum OfflineCapturePolicy {
  public static let maxInputLength = 500

  /// Deterministic safety gate before invoking the on-device offline capture model.
  /// Blocks questions, reported speech, mid-sentence corrections, edits, and non-action chat.
  public static func shouldAttempt(
    _ text: String,
    editItems: () -> [EditItem],
    now: Date,
    calendar: Calendar
  ) -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.count <= maxInputLength else { return false }
    guard !FastLane.isReportedSpeech(trimmed),
      !FastLane.hasMaterialCorrection(trimmed),
      !ChatRouting.isQuestion(trimmed),
      !OneOffReminderRequest.isQuestion(trimmed),
      !Editing.hasEditCue(trimmed),
      !AgentRouting.userAskedToMove(trimmed),
      ActionPolicy.asksForAction(trimmed),
      !FastLane.looksLikeEdit(trimmed, items: editItems, now: now, calendar: calendar)
    else { return false }
    return true
  }
}

public struct OfflineCaptureItem: Equatable, Codable, Sendable {
  public let kind: String
  public let title: String
  public let whenText: String?
  public let repeatRule: String?

  enum CodingKeys: String, CodingKey {
    case kind
    case title
    case whenText = "when_text"
    case repeatRule = "repeat"
  }

  public init(kind: String, title: String, whenText: String?, repeatRule: String? = nil) {
    self.kind = kind
    self.title = title
    self.whenText = whenText
    self.repeatRule = repeatRule
  }
}

public enum OfflineCaptureParser {
  private struct ItemsEnvelope: Decodable {
    let items: [OfflineCaptureItem]
  }

  private struct ToolCallEnvelope: Decodable {
    let name: String?
    let arguments: ItemsEnvelope?
  }

  private struct DayCarry {
    let dayToken: String
    let eveningPeriod: Bool
  }

  /// Extracts candidate create items from raw local-model output.
  /// Tolerates `<think>...</think>`, `<tool_call>...</tool_call>`, or fenced JSON blocks.
  public static func extractItems(from rawOutput: String) -> [OfflineCaptureItem] {
    guard let jsonText = jsonObject(in: rawOutput),
      let data = jsonText.data(using: .utf8)
    else { return [] }

    let decoder = JSONDecoder()
    if let envelope = try? decoder.decode(ItemsEnvelope.self, from: data) {
      return envelope.items
    }
    if let tool = try? decoder.decode(ToolCallEnvelope.self, from: data),
      tool.name == nil || tool.name == "propose_create",
      let items = tool.arguments?.items
    {
      return items
    }
    return []
  }

  static func jsonObject(in rawOutput: String) -> String? {
    var cleaned = stripTag("think", from: rawOutput)
    if let inner = extractTag("tool_call", from: cleaned) {
      cleaned = inner
    }
    cleaned = stripCodeFences(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
    return firstJSONObject(in: cleaned)
  }

  /// Validates and resolves model-proposed items into Today `Capture` values.
  /// Enforces source-text grounding, forward-only day carry, alarm AM/PM semantics,
  /// and fail-closed validation (returns empty if any item fails).
  public static func resolve(
    _ items: [OfflineCaptureItem],
    sourceText: String,
    now: Date,
    calendar: Calendar
  ) -> [Capture] {
    guard !items.isEmpty, items.count <= 6 else { return [] }
    let startOfToday = calendar.startOfDay(for: now)
    var carriedDay = leadingDayCarry(in: sourceText, items: items)
    var coveredDays: Set<String> = []
    var resolved: [Capture] = []

    for item in items {
      let kind = item.kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      guard kind == "reminder" || kind == "event" || kind == "alarm" else { return [] }

      let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !title.isEmpty, isTitleGrounded(title, kind: kind, in: sourceText) else { return [] }

      let rawWhen = sanitizeOptional(item.whenText)
      if let rawWhen {
        guard isWhenGrounded(rawWhen, in: sourceText) else { return [] }
      }

      let explicitItemDay = rawWhen.flatMap { extractDayCarry(from: $0) }
      if let explicitItemDay {
        carriedDay = explicitItemDay
      }

      let effectiveWhen = applyCarriedDayIfNeeded(
        rawWhen, carry: explicitItemDay == nil ? carriedDay : nil,
        startOfToday: startOfToday, calendar: calendar)
      if let effectiveWhen {
        coveredDays.formUnion(extractAllCanonicalDays(from: effectiveWhen))
      }

      var capture = Capture(title: title, day: startOfToday, hasDay: false)
      capture.kind = kind == "event" ? .event : .task
      capture.ringsAsAlarm = (kind == "alarm")

      var parsedRepeatFromWhen: String?
      if let effectiveWhen {
        let parsed = CaptureParser.parse(
          effectiveWhen, now: now, calendar: calendar, alarm: kind == "alarm")
        let explicitDayCheck = CaptureParser.parse(
          effectiveWhen, now: startOfToday, calendar: calendar, alarm: kind == "alarm")
        parsedRepeatFromWhen = parsed.repeatRule

        if kind == "alarm" {
          if isFabricatedNow(effectiveWhen, sourceText: sourceText) { return [] }
          guard let hour = parsed.hour else { return [] }
          capture.day = parsed.day
          capture.hasDay = true
          capture.hour = hour
          capture.minute = parsed.minute
        } else if kind == "event" {
          // Events require an explicit day (never let a past bare clock silently roll to tomorrow).
          guard explicitDayCheck.hasDay else { return [] }
          if parsed.hour == nil {
            // Only allow all-day events when the user explicitly asked for an all-day event.
            guard isExplicitAllDay(effectiveWhen) || isExplicitAllDay(sourceText) else {
              return []
            }
          }
          capture.day = parsed.day
          capture.hasDay = true
          capture.hour = parsed.hour
          capture.minute = parsed.minute
          capture.durationMinutes = parsed.durationMinutes
          capture.isAllDay = parsed.hour == nil
        } else {
          let detectedWindow =
            parsed.hour == nil
            ? (parsed.timeWindow ?? CaptureTimeWindow.detect(in: effectiveWhen)) : nil
          guard parsed.hasDay || parsed.hour != nil || detectedWindow != nil else { return [] }
          capture.day = parsed.day
          capture.hasDay = parsed.hasDay || parsed.hour != nil || detectedWindow != nil
          capture.hour = parsed.hour
          capture.minute = parsed.minute
          capture.timeWindow = detectedWindow
        }
      } else {
        // Only reminders may omit a date/time.
        guard kind == "reminder" else { return [] }
      }

      if let repeatText = sanitizeOptional(item.repeatRule) {
        let parsedRepeat = CaptureParser.parse(repeatText, now: now, calendar: calendar)
        guard let rule = parsedRepeat.repeatRule,
          isRepeatGrounded(parsedRule: rule, in: sourceText, now: now, calendar: calendar)
        else { return [] }
        capture.repeatRule = rule
      } else if let parsedRepeatFromWhen {
        guard
          isRepeatGrounded(
            parsedRule: parsedRepeatFromWhen, in: sourceText, now: now, calendar: calendar)
        else { return [] }
        capture.repeatRule = parsedRepeatFromWhen
      }

      let readyOrWindow =
        capture.isReadyToAdd
        || (capture.kind == .task && !capture.ringsAsAlarm && capture.timeWindow != nil)
      guard readyOrWindow else { return [] }
      resolved.append(capture)
    }

    // Fail closed if the user named a day outside item titles that no resolved item accounted for.
    var sourceWithoutTitles = sourceText
    for item in items {
      let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
      if !title.isEmpty {
        sourceWithoutTitles = sourceWithoutTitles.replacingOccurrences(
          of: title, with: " ", options: .caseInsensitive)
      }
    }
    let sourceDays = extractAllCanonicalDays(from: sourceWithoutTitles)
    guard sourceDays.isSubset(of: coveredDays) else { return [] }

    return resolved
  }

  private static func sanitizeOptional(_ value: String?) -> String? {
    guard let value else { return nil }
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    let lower = trimmed.lowercased()
    if trimmed.isEmpty || lower == "null" || lower == "none" || lower == "nil" {
      return nil
    }
    return trimmed
  }

  private static func isFabricatedNow(_ whenText: String, sourceText: String) -> Bool {
    let lower = whenText.lowercased()
    let looksNow = lower == "现在" || lower == "now" || lower == "right now"
    guard looksNow else { return false }
    let sourceLower = sourceText.lowercased()
    return !(sourceLower.contains("现在") || sourceLower.contains("now"))
  }

  private static func isExplicitAllDay(_ text: String) -> Bool {
    let lower = text.lowercased()
    return lower.contains("全天") || lower.contains("整天") || lower.contains("all day")
      || lower.contains("all-day")
  }

  /// Ensures clock digits/Chinese numerals, day tokens, and AM/PM periods in `when_text`
  /// actually appear in `sourceText`, preventing the local model from guessing dates or flipping AM/PM.
  private static func isWhenGrounded(_ whenText: String, in sourceText: String) -> Bool {
    let sourceNumbers = extractNormalizedNumbers(from: sourceText)
    let whenNumbers = extractNormalizedNumbers(from: whenText)
    for num in whenNumbers where !sourceNumbers.contains(num) {
      return false
    }
    // Every canonical day token named by `when_text` must appear in `sourceText`.
    if let dayCarry = extractDayCarry(from: whenText) {
      let sourceDays = extractAllCanonicalDays(from: sourceText)
      guard sourceDays.contains(dayCarry.dayToken) else { return false }
    }
    // AM/PM and morning/afternoon/evening periods must not be fabricated or flipped.
    let whenPeriods = extractPeriods(from: whenText)
    if !whenPeriods.isEmpty {
      let sourcePeriods = extractPeriods(from: sourceText)
      for period in whenPeriods where !sourcePeriods.contains(period) {
        return false
      }
    }
    return true
  }

  private enum TimePeriod: Hashable {
    case morning
    case afternoonEvening
  }

  private static func extractPeriods(from text: String) -> Set<TimePeriod> {
    let lower = text.lowercased()
    var result: Set<TimePeriod> = []
    let morningCues = ["明早", "早上", "早晨", "上午", "清晨", "凌晨", "morning"]
    if morningCues.contains(where: { lower.contains($0) })
      || lower.range(of: #"\b\d{1,2}(?::\d{2})?\s*a\.?m\.?\b"#, options: .regularExpression) != nil
    {
      result.insert(.morning)
    }
    let eveningCues = [
      "明晚", "今晚", "下午", "晚上", "傍晚", "夜里",
      "afternoon", "evening", "night", "tonight",
    ]
    if eveningCues.contains(where: { lower.contains($0) })
      || lower.range(of: #"\b\d{1,2}(?::\d{2})?\s*p\.?m\.?\b"#, options: .regularExpression) != nil
    {
      result.insert(.afternoonEvening)
    }
    return result
  }

  private static func extractAllCanonicalDays(from text: String) -> Set<String> {
    var result: Set<String> = []
    var remaining = text.lowercased()
    let ordered: [(pattern: String, canonical: String)] = [
      ("大后天", "大后天"),
      ("后天", "后天"),
      ("明晚", "明天"),
      ("明早", "明天"),
      ("明天", "明天"),
      ("明日", "明天"),
      ("今晚", "今天"),
      ("今天", "今天"),
      ("day after tomorrow", "day after tomorrow"),
      ("tomorrow", "tomorrow"),
      ("tonight", "today"),
      ("today", "today"),
    ]
    for (pattern, canonical) in ordered {
      if remaining.contains(pattern) {
        result.insert(canonical)
        remaining = remaining.replacingOccurrences(of: pattern, with: " ")
      }
    }
    let zhWeekdays = [
      "下周一", "下周二", "下周三", "下周四", "下周五", "下周六", "下周日", "下周天",
      "下星期一", "下星期二", "下星期三", "下星期四", "下星期五", "下星期六", "下星期日", "下星期天",
      "周一", "周二", "周三", "周四", "周五", "周六", "周日", "周天",
      "星期一", "星期二", "星期三", "星期四", "星期五", "星期六", "星期日", "星期天",
    ]
    for wd in zhWeekdays where remaining.contains(wd) {
      result.insert(wd)
      remaining = remaining.replacingOccurrences(of: wd, with: " ")
    }
    let enWeekdays = [
      "next monday", "next tuesday", "next wednesday", "next thursday",
      "next friday", "next saturday", "next sunday",
      "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
    ]
    for wd in enWeekdays where remaining.contains(wd) {
      result.insert(wd)
      remaining = remaining.replacingOccurrences(of: wd, with: " ")
    }
    return result
  }

  /// Ensures the proposed title is grounded in `sourceText` (with standard wake-up alarm labels allowed).
  private static func isTitleGrounded(
    _ title: String, kind: String, in sourceText: String
  ) -> Bool {
    let sourceLower = sourceText.lowercased()
    let titleLower = title.lowercased()
    if kind == "alarm" {
      let alarmDefaults = ["起床", "闹钟", "alarm", "wake up", "wake"]
      if alarmDefaults.contains(titleLower) {
        return sourceLower.contains("起床") || sourceLower.contains("闹钟")
          || sourceLower.contains("叫我") || sourceLower.contains("alarm")
          || sourceLower.contains("wake")
      }
    }
    // Check ASCII words (>=2 chars) or CJK characters overlap with sourceText.
    let asciiWords = titleLower.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
      .map(String.init)
      .filter { $0.count >= 2 }
    if asciiWords.contains(where: { sourceLower.contains($0) }) { return true }

    let cjkChars = title.filter { scalar in
      guard let first = scalar.unicodeScalars.first else { return false }
      return (0x4E00...0x9FFF).contains(first.value)
    }
    if !cjkChars.isEmpty {
      let matched = cjkChars.filter { sourceText.contains($0) }.count
      return matched * 2 >= cjkChars.count
    }
    return sourceLower.contains(titleLower)
  }

  /// Requires the exact normalized repeat rule (frequency + weekdays) to match what
  /// Today's deterministic `CaptureParser` extracts from `sourceText`.
  private static func isRepeatGrounded(
    parsedRule: String, in sourceText: String, now: Date, calendar: Calendar
  ) -> Bool {
    guard let sourceRule = CaptureParser.parse(sourceText, now: now, calendar: calendar).repeatRule
    else { return false }
    return sourceRule == parsedRule
  }

  private static func extractNormalizedNumbers(from text: String) -> Set<Int> {
    var result: Set<Int> = []
    // Arabic integers
    var current = ""
    for ch in text {
      if ch.isASCII && ch.isNumber {
        current.append(ch)
      } else if !current.isEmpty {
        if let n = Int(current) { result.insert(n) }
        current = ""
      }
    }
    if !current.isEmpty, let n = Int(current) { result.insert(n) }

    // Common Chinese clock/date numerals (0-59)
    let zhDigits: [Character: Int] = [
      "零": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4,
      "五": 5, "六": 6, "七": 7, "八": 8, "九": 9,
    ]
    let chars = Array(text)
    var i = 0
    while i < chars.count {
      if chars[i] == "半" {
        result.insert(30)
        i += 1
        continue
      }
      if chars[i] == "十" {
        if i + 1 < chars.count, let ones = zhDigits[chars[i + 1]] {
          result.insert(10 + ones)
          i += 2
        } else {
          result.insert(10)
          i += 1
        }
        continue
      }
      if let d = zhDigits[chars[i]] {
        if i + 1 < chars.count, chars[i + 1] == "十" {
          if i + 2 < chars.count, let ones = zhDigits[chars[i + 2]] {
            result.insert(d * 10 + ones)
            i += 3
          } else {
            result.insert(d * 10)
            i += 2
          }
        } else {
          result.insert(d)
          i += 1
        }
        continue
      }
      i += 1
    }
    return result
  }

  /// Extracts a leading day cue only from the prefix of `sourceText` strictly BEFORE
  /// the first item's own `when_text` (and before any later item's title/time) and outside
  /// item titles. If the first item's `when_text` cannot be located verbatim, returns nil
  /// rather than scanning into later clauses.
  private static func leadingDayCarry(
    in sourceText: String, items: [OfflineCaptureItem]
  ) -> DayCarry? {
    var cutoff = sourceText.endIndex
    if let firstWhen = items.first.flatMap({ sanitizeOptional($0.whenText) }) {
      guard let range = sourceText.range(of: firstWhen, options: .caseInsensitive) else {
        return nil
      }
      cutoff = min(cutoff, range.lowerBound)
    }
    for later in items.dropFirst() {
      let title = later.title.trimmingCharacters(in: .whitespacesAndNewlines)
      if !title.isEmpty, let r = sourceText.range(of: title, options: .caseInsensitive) {
        cutoff = min(cutoff, r.lowerBound)
      }
      if let w = sanitizeOptional(later.whenText),
        let r = sourceText.range(of: w, options: .caseInsensitive)
      {
        cutoff = min(cutoff, r.lowerBound)
      }
    }
    var prefix = String(sourceText[..<cutoff])
    for item in items {
      let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
      if !title.isEmpty {
        prefix = prefix.replacingOccurrences(of: title, with: " ", options: .caseInsensitive)
      }
    }
    return extractDayCarry(from: prefix)
  }

  /// Extracts a canonical day token (longest patterns first) and whether an evening period
  /// (`明晚`/`今晚`) was named so bare follow-up hours stay in the evening.
  private static func extractDayCarry(from text: String) -> DayCarry? {
    let lower = text.lowercased()
    let ordered: [(pattern: String, canonical: String, evening: Bool)] = [
      ("大后天", "大后天", false),
      ("后天", "后天", false),
      ("明晚", "明天", true),
      ("明早", "明天", false),
      ("明天", "明天", false),
      ("明日", "明天", false),
      ("今晚", "今天", true),
      ("今天", "今天", false),
      ("day after tomorrow", "day after tomorrow", false),
      ("tomorrow evening", "tomorrow", true),
      ("tomorrow night", "tomorrow", true),
      ("tomorrow", "tomorrow", false),
      ("tonight", "today", true),
      ("today", "today", false),
    ]
    for entry in ordered where lower.contains(entry.pattern) {
      return DayCarry(dayToken: entry.canonical, eveningPeriod: entry.evening)
    }
    // Chinese weekdays: 下周一..下周日, 周一..周日, 星期一..星期日
    let zhWeekdays = [
      "下周一", "下周二", "下周三", "下周四", "下周五", "下周六", "下周日", "下周天",
      "下星期一", "下星期二", "下星期三", "下星期四", "下星期五", "下星期六", "下星期日", "下星期天",
      "周一", "周二", "周三", "周四", "周五", "周六", "周日", "周天",
      "星期一", "星期二", "星期三", "星期四", "星期五", "星期六", "星期日", "星期天",
    ]
    for wd in zhWeekdays where text.contains(wd) {
      return DayCarry(dayToken: wd, eveningPeriod: text.contains("晚"))
    }
    // English weekdays
    let enWeekdays = [
      "next monday", "next tuesday", "next wednesday", "next thursday",
      "next friday", "next saturday", "next sunday",
      "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
    ]
    for wd in enWeekdays where lower.contains(wd) {
      let evening = lower.contains("evening") || lower.contains("night")
      return DayCarry(dayToken: wd, eveningPeriod: evening)
    }
    return nil
  }

  private static func applyCarriedDayIfNeeded(
    _ whenText: String?, carry: DayCarry?, startOfToday: Date, calendar: Calendar
  ) -> String? {
    guard let whenText else { return nil }
    guard let carry else { return whenText }
    let dayOnlyCheck = CaptureParser.parse(whenText, now: startOfToday, calendar: calendar)
    if dayOnlyCheck.hasDay { return whenText }
    let hasExplicitPeriod =
      whenText.contains("早") || whenText.contains("上午") || whenText.contains("中午")
      || whenText.contains("下午") || whenText.contains("晚") || whenText.lowercased().contains("am")
      || whenText.lowercased().contains("pm") || whenText.lowercased().contains("morning")
      || whenText.lowercased().contains("afternoon") || whenText.lowercased().contains("evening")
    let prefix: String
    if carry.eveningPeriod && !hasExplicitPeriod {
      prefix =
        carry.dayToken.allSatisfy(\.isASCII)
        ? "\(carry.dayToken) evening " : "\(carry.dayToken)晚上"
    } else {
      let sep = carry.dayToken.allSatisfy(\.isASCII) ? " " : ""
      prefix = "\(carry.dayToken)\(sep)"
    }
    return "\(prefix)\(whenText)"
  }

  private static func stripTag(_ tag: String, from text: String) -> String {
    var result = text
    let open = "<\(tag)>"
    let close = "</\(tag)>"
    while let start = result.range(of: open),
      let end = result.range(of: close, range: start.upperBound..<result.endIndex)
    {
      result.removeSubrange(start.lowerBound..<end.upperBound)
    }
    return result
  }

  private static func extractTag(_ tag: String, from text: String) -> String? {
    let open = "<\(tag)>"
    let close = "</\(tag)>"
    guard let start = text.range(of: open),
      let end = text.range(of: close, range: start.upperBound..<text.endIndex)
    else { return nil }
    return String(text[start.upperBound..<end.lowerBound])
  }

  private static func stripCodeFences(_ text: String) -> String {
    var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.hasPrefix("```") {
      if let newline = s.firstIndex(of: "\n") {
        s = String(s[s.index(after: newline)...])
      }
      if s.hasSuffix("```") {
        s = String(s.dropLast(3))
      }
    }
    return s
  }

  private static func firstJSONObject(in text: String) -> String? {
    guard let start = text.firstIndex(of: "{") else { return nil }
    var depth = 0
    var inString = false
    var escaped = false
    var idx = start
    while idx < text.endIndex {
      let ch = text[idx]
      if inString {
        if escaped {
          escaped = false
        } else if ch == "\\" {
          escaped = true
        } else if ch == "\"" {
          inString = false
        }
      } else {
        if ch == "\"" {
          inString = true
        } else if ch == "{" {
          depth += 1
        } else if ch == "}" {
          depth -= 1
          if depth == 0 {
            return String(text[start...idx])
          }
        }
      }
      idx = text.index(after: idx)
    }
    return nil
  }
}
