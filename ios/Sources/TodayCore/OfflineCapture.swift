import Foundation

public struct OfflineModelFile: Equatable, Sendable {
  public let filename: String
  public let expectedByteCount: Int64
  public let sha256: String?

  public init(filename: String, expectedByteCount: Int64, sha256: String?) {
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

  public static let requiredFiles: [OfflineModelFile] = [
    OfflineModelFile(filename: "config.json", expectedByteCount: 2_500, sha256: nil),
    OfflineModelFile(filename: "chat_template.jinja", expectedByteCount: 12_000, sha256: nil),
    OfflineModelFile(filename: "tokenizer_config.json", expectedByteCount: 8_000, sha256: nil),
    OfflineModelFile(
      filename: "model.safetensors.index.json", expectedByteCount: 85_000, sha256: nil),
    OfflineModelFile(filename: "vocab.json", expectedByteCount: 6_721_000, sha256: nil),
    OfflineModelFile(
      filename: "tokenizer.json",
      expectedByteCount: 19_984_782,
      sha256: "87a7830d63fcf43bf241c3c5242e96e62dd3fdc29224ca26fed8ea333db72de4"
    ),
    OfflineModelFile(
      filename: "model.safetensors",
      expectedByteCount: 1_722_276_842,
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
    - Split multiple actions in order. Copy date/time words verbatim into when_text; carry a shared day ("明早"->"明天") across clauses, never carry the previous time of day.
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

  /// Extracts candidate create items from raw local-model output.
  /// Tolerates `<think>...</think>`, `<tool_call>...</tool_call>`, or fenced JSON blocks.
  public static func extractItems(from rawOutput: String) -> [OfflineCaptureItem] {
    var cleaned = stripTag("think", from: rawOutput)
    if let inner = extractTag("tool_call", from: cleaned) {
      cleaned = inner
    }
    cleaned = stripCodeFences(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
    guard let jsonText = firstJSONObject(in: cleaned),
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

  /// Validates and resolves model-proposed items into Today `Capture` values.
  /// Returns empty if any item fails validation (fail-closed).
  public static func resolve(
    _ items: [OfflineCaptureItem],
    sourceText: String,
    now: Date,
    calendar: Calendar
  ) -> [Capture] {
    guard !items.isEmpty, items.count <= 6 else { return [] }
    let sharedDay = inferSharedDayPrefix(sourceText: sourceText, items: items)
    var resolved: [Capture] = []

    for item in items {
      let kind = item.kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      guard kind == "reminder" || kind == "event" || kind == "alarm" else { return [] }

      let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !title.isEmpty else { return [] }

      let rawWhen = sanitizeOptional(item.whenText)
      let effectiveWhen = applySharedDayIfNeeded(
        rawWhen, sharedDay: sharedDay, now: now, calendar: calendar)

      var capture = Capture(title: title, day: calendar.startOfDay(for: now), hasDay: false)
      capture.kind = kind == "event" ? .event : .task
      capture.ringsAsAlarm = (kind == "alarm")

      if let effectiveWhen {
        let parsed = CaptureParser.parse(effectiveWhen, now: now, calendar: calendar)
        if kind == "alarm" {
          // Never accept fabricated "now" unless the user actually requested an immediate/delay alarm.
          if isFabricatedNow(effectiveWhen, sourceText: sourceText) { return [] }
          guard let hour = parsed.hour else { return [] }
          capture.day = parsed.day
          capture.hasDay = true
          capture.hour = hour
          capture.minute = parsed.minute
        } else if kind == "event" {
          guard parsed.hasDay else { return [] }
          capture.day = parsed.day
          capture.hasDay = true
          capture.hour = parsed.hour
          capture.minute = parsed.minute
          capture.durationMinutes = parsed.durationMinutes
          capture.isAllDay = parsed.hour == nil
        } else {
          guard parsed.hasDay || parsed.hour != nil || parsed.timeWindow != nil else { return [] }
          capture.day = parsed.day
          capture.hasDay = parsed.hasDay || parsed.hour != nil
          capture.hour = parsed.hour
          capture.minute = parsed.minute
          capture.timeWindow = parsed.hour == nil ? parsed.timeWindow : nil
        }
      } else {
        // Only reminders may omit a date/time.
        guard kind == "reminder" else { return [] }
      }

      if let repeatText = sanitizeOptional(item.repeatRule) {
        let parsedRepeat = CaptureParser.parse(repeatText, now: now, calendar: calendar)
        capture.repeatRule = parsedRepeat.repeatRule
      }

      guard capture.isReadyToAdd else { return [] }
      resolved.append(capture)
    }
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

  private static func inferSharedDayPrefix(
    sourceText: String, items: [OfflineCaptureItem]
  ) -> String? {
    let candidates = [sourceText] + items.compactMap(\.whenText)
    let mappings: [(pattern: String, canonical: String)] = [
      ("明早", "明天"), ("明晚", "明天"), ("明天", "明天"), ("明日", "明天"),
      ("后天", "后天"), ("大后天", "大后天"), ("今天", "今天"), ("今晚", "今天"),
      ("tomorrow", "tomorrow"), ("today", "today"),
    ]
    for candidate in candidates {
      let lower = candidate.lowercased()
      for (pattern, canonical) in mappings where lower.contains(pattern) {
        return canonical
      }
    }
    return nil
  }

  private static func applySharedDayIfNeeded(
    _ whenText: String?, sharedDay: String?, now: Date, calendar: Calendar
  ) -> String? {
    guard let whenText else { return nil }
    guard let sharedDay else { return whenText }
    let dayOnlyCheck = CaptureParser.parse(
      whenText, now: calendar.startOfDay(for: now), calendar: calendar)
    if dayOnlyCheck.hasDay { return whenText }
    let sep = sharedDay.allSatisfy(\.isASCII) ? " " : ""
    return "\(sharedDay)\(sep)\(whenText)"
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
