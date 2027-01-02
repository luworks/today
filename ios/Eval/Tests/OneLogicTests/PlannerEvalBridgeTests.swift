import Foundation
import XCTest

@testable import TodayCore

/// Opt-in evaluation bridge for scripts/ai/planner_eval.py.
/// A no-op unless TODAY_EVAL_BRIDGE_IN and TODAY_EVAL_BRIDGE_OUT are set.
final class PlannerEvalBridgeTests: XCTestCase {
  func testEvalBridgeBatch() throws {
    let env = ProcessInfo.processInfo.environment
    guard let inputPath = env["TODAY_EVAL_BRIDGE_IN"],
      let outputPath = env["TODAY_EVAL_BRIDGE_OUT"],
      !inputPath.isEmpty, !outputPath.isEmpty
    else { return }

    let raw = try Data(contentsOf: URL(fileURLWithPath: inputPath))
    let payload = try XCTUnwrap(JSONValue.parse(String(decoding: raw, as: UTF8.self)))
    var calendar = Calendar(identifier: .gregorian)
    let tzID = payload["timeZone"]?.string ?? "America/Los_Angeles"
    calendar.timeZone = try XCTUnwrap(TimeZone(identifier: tzID))
    let now = try XCTUnwrap(parseLocalISO(payload["localNow"]?.string ?? "", calendar: calendar))
    let requests = payload["requests"]?.array ?? []

    let daySnapshot = buildDay(from: payload["world"], now: now, calendar: calendar)
    var results: [JSONValue] = []
    results.reserveCapacity(requests.count)

    for req in requests {
      let op = req["op"]?.string ?? ""
      switch op {
      case "local_turn":
        let step = LocalPlanner.next(
          input: req["input"]?.array ?? [],
          generations: (req["generations"]?.array ?? []).compactMap(\.string), now: now,
          calendar: calendar)
        switch step {
        case .items(let items): results.append(["items": .array(items)])
        case .generate(let generation):
          results.append([
            "generate": [
              "system": .string(generation.system),
              "messages": .array(
                generation.messages.map {
                  ["role": .string($0.role), "content": .string($0.content)]
                }),
              "max_tokens": .number(Double(generation.maxTokens)),
            ]
          ])
        }

      case "decide_capture":
        let text = req["text"]?.string ?? ""
        let intentRaw = req["intent"]?.string ?? ""
        if let intent = AgentDecision.Intent(rawValue: intentRaw),
          let items = DecisionCapture.resolve(text, intent: intent, now: now, calendar: calendar)
        {
          results.append([
            "resolved": true,
            "items": .array(items.map { encodeCapture($0, calendar: calendar) }),
          ])
        } else {
          results.append(["resolved": false])
        }

      case "decide_query":
        let text = req["text"]?.string ?? ""
        let localeID = req["locale"]?.string ?? "en_US"
        if let answer = DecisionQuery.answer(
          text, day: daySnapshot, now: now, calendar: calendar,
          locale: Locale(identifier: localeID))
        {
          results.append(["resolved": true, "answer": .string(answer)])
        } else {
          results.append(["resolved": false])
        }

      case "parse_when":
        let words = req["words"]?.string ?? ""
        let isAlarm = req["alarm"]?.bool ?? false
        results.append(parseWhen(words, alarm: isAlarm, now: now, calendar: calendar))

      case "parse_repeat":
        let words = req["words"]?.string ?? ""
        let lower = words.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if ["never", "once", "不重复", "一次"].contains(lower) {
          results.append(["ok": true, "repeat": .null])
        } else {
          let parsed = CaptureParser.parse(words, now: now, calendar: calendar)
          if let rule = parsed.repeatRule {
            results.append(["ok": true, "repeat": .string(rule)])
          } else {
            results.append(["ok": false])
          }
        }

      case "edit_new_start":
        let words = req["words"]?.string ?? ""
        let kind = req["kind"]?.string ?? "task"
        let title = req["title"]?.string ?? ""
        let start = parseLocalISO(req["start"]?.string ?? "", calendar: calendar)
        let attendees = req["attendees"]?.int ?? 0
        let minutes = req["minutes"]?.int ?? 60
        let item = EditItem(
          id: "x", type: kind, title: title, start: start, minutes: minutes, attendees: attendees)
        var outDate: Date?
        if let start,
          !RegexCache.containsMatch(#"\b(?:in|from\s+now)\b"#, in: words, caseInsensitive: true),
          let shift = Editing.postponeAmount(in: words)
        {
          outDate = start.addingTimeInterval(TimeInterval(shift * 60))
        } else {
          let parsed = parseWhen(words, alarm: kind == "alarm", now: now, calendar: calendar)
          if parsed["ok"] == true {
            let today = calendar.startOfDay(for: now)
            let namesDay = parsed["names_day"]?.bool ?? false
            let parsedDay =
              parsed["day"]?.string.flatMap { parseLocalISO($0, calendar: calendar) } ?? today
            let day = namesDay ? parsedDay : (start.map { calendar.startOfDay(for: $0) } ?? today)
            let hour = parsed["hour"]?.int ?? start.map { calendar.component(.hour, from: $0) }
            let minute =
              parsed["hour"] != .null && parsed["hour"] != nil
              ? (parsed["minute"]?.int ?? 0)
              : (start.map { calendar.component(.minute, from: $0) } ?? 0)
            if let hour {
              outDate = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day)
            }
          } else {
            outDate = Editing.newStart(for: item, text: words, now: now, calendar: calendar)
          }
        }
        if let outDate {
          results.append([
            "ok": true,
            "day": .string(formatDay(outDate, calendar: calendar)),
            "time": .string(formatTime(outDate, calendar: calendar)),
            "hour": .number(Double(calendar.component(.hour, from: outDate))),
            "minute": .number(Double(calendar.component(.minute, from: outDate))),
          ])
        } else {
          results.append(["ok": false])
        }

      case "turn_flags":
        let text = req["text"]?.string ?? ""
        let window = CaptureTimeWindow.detect(in: text)?.rawValue
        results.append([
          "asks_for_action": .bool(ActionPolicy.asksForAction(text)),
          "reported_speech": .bool(FastLane.isReportedSpeech(text)),
          "material_correction": .bool(FastLane.hasMaterialCorrection(text)),
          "user_asked_to_move": .bool(AgentRouting.userAskedToMove(text)),
          "missing_subject": .bool(
            OneOffReminderRequest.missingSubject(text, now: now, calendar: calendar)),
          "tidy_request": .bool(
            OverdueTidy.isRequest(text) && !FastLane.hasMultipleActions(text)
              && !FastLane.isReportedSpeech(text) && !FastLane.hasMaterialCorrection(text)),
          "time_window": window.map(JSONValue.string) ?? .null,
          "is_chinese": .bool(AgentReply.isChinese(text)),
          "has_multiple_actions": .bool(FastLane.hasMultipleActions(text)),
          "mentions_everything": .bool(Editing.mentionsEverything(text)),
          "chat_intent": .string(String(describing: ChatRouting.intent(text))),
        ])

      default:
        results.append(["error": "unknown_op"])
      }
    }

    let out = JSONValue.object(["results": .array(results)]).text
    try Data(out.utf8).write(to: URL(fileURLWithPath: outputPath))
  }

  private func parseWhen(_ words: String, alarm: Bool, now: Date, calendar: Calendar) -> JSONValue {
    var raw = words.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !raw.isEmpty else { return ["ok": false] }
    let window = CaptureTimeWindow.detect(in: raw)?.rawValue
    if raw.range(of: #"^\d{4}-\d{2}-\d{2}"#, options: .regularExpression) != nil,
      let iso = parseLocalISO(raw, calendar: calendar)
    {
      let hasTime = raw.count > 10
      let c = calendar.dateComponents([.hour, .minute], from: iso)
      return [
        "ok": true,
        "day": .string(formatDay(iso, calendar: calendar)),
        "names_day": true,
        "hour": hasTime ? .number(Double(c.hour ?? 0)) : .null,
        "minute": .number(Double(hasTime ? (c.minute ?? 0) : 0)),
        "minutes": .null,
        "window": window.map(JSONValue.string) ?? .null,
      ]
    }
    if raw.range(of: #"^\d{1,2}(?:[:：]\d{2})?$"#, options: .regularExpression) != nil {
      raw = "at " + raw
    } else {
      var tokens = raw.split(whereSeparator: \.isWhitespace).map(String.init)
      let isNumber = { (t: String) in
        t.range(of: #"^\d{1,2}$"#, options: .regularExpression) != nil
      }
      let number =
        tokens.count > 1 && isNumber(tokens.last!)
        ? tokens.removeLast()
        : (tokens.count > 1 && isNumber(tokens[0]) ? tokens.removeFirst() : nil)
      if let number {
        let rest = tokens.joined(separator: " ")
        let dayOnly = CaptureParser.parse(rest, now: now, calendar: calendar)
        if dayOnly.hasDay, dayOnly.hour == nil { raw = rest + " at " + number }
      }
    }
    let parsed = CaptureParser.parse(raw, now: now, calendar: calendar, alarm: alarm)
    guard parsed.hasDay || parsed.hour != nil else {
      if let window {
        return [
          "ok": false, "window": .string(window),
          "day": .string(formatDay(now, calendar: calendar)),
        ]
      }
      return ["ok": false]
    }
    let atMidnight = CaptureParser.parse(
      raw, now: calendar.startOfDay(for: now), calendar: calendar, alarm: alarm)
    let namesDay =
      atMidnight.hasDay || atMidnight.hour != parsed.hour || atMidnight.minute != parsed.minute
    return [
      "ok": true,
      "day": parsed.hasDay ? .string(formatDay(parsed.day, calendar: calendar)) : .null,
      "names_day": .bool(namesDay),
      "hour": parsed.hour.map { .number(Double($0)) } ?? .null,
      "minute": .number(Double(parsed.hour == nil ? 0 : parsed.minute)),
      "minutes": parsed.durationMinutes.map { .number(Double($0)) } ?? .null,
      "window": (parsed.hour == nil ? window : nil).map(JSONValue.string) ?? .null,
    ]
  }

  private func encodeCapture(_ c: Capture, calendar: Calendar) -> JSONValue {
    let effectiveDay = c.hasDay || c.hour != nil
    return [
      "kind": .string(c.policyKind.rawValue),
      "title": .string(c.title),
      "has_day": .bool(effectiveDay),
      "day": effectiveDay ? .string(formatDay(c.day, calendar: calendar)) : .null,
      "time": c.hour.map { .string(String(format: "%02d:%02d", $0, c.minute)) } ?? .null,
      "minutes": c.durationMinutes.map { .number(Double($0)) } ?? .null,
      "repeat": c.repeatRule.map(JSONValue.string) ?? .null,
      "list": c.listName.map(JSONValue.string) ?? .null,
      "all_day": .bool(c.isAllDay),
    ]
  }

  private func buildDay(from world: JSONValue?, now: Date, calendar: Calendar) -> ButlerGreeting.Day
  {
    guard let items = world?["items"]?.array else { return ButlerGreeting.Day() }
    let todayStart = calendar.startOfDay(for: now)
    let tomorrowStart = calendar.date(byAdding: .day, value: 1, to: todayStart) ?? todayStart
    var todayItems: [ButlerGreeting.Item] = []
    var tomorrowItems: [ButlerGreeting.Item] = []
    var anytime = 0
    var overdue = 0
    for item in items {
      let kind = item["kind"]?.string ?? ""
      let title = item["title"]?.string ?? ""
      if kind == "reminder" {
        if item["done"]?.bool == true { continue }
        guard let dueStr = item["due"]?.string, let due = parseLocalISO(dueStr, calendar: calendar)
        else { continue }
        let allDay = item["allDay"]?.bool == true || dueStr.count <= 10
        if due < todayStart {
          overdue += 1
        } else if calendar.isDate(due, inSameDayAs: todayStart) {
          if allDay {
            anytime += 1
          } else {
            todayItems.append(.init(title: title, start: due, kind: .reminder))
          }
        } else if calendar.isDate(due, inSameDayAs: tomorrowStart), !allDay {
          tomorrowItems.append(.init(title: title, start: due, kind: .reminder))
        }
      } else if kind == "event" {
        guard let start = parseLocalISO(item["start"]?.string ?? "", calendar: calendar) else {
          continue
        }
        let mins = item["minutes"]?.int ?? 60
        let end = start.addingTimeInterval(TimeInterval(mins * 60))
        let row = ButlerGreeting.Item(title: title, start: start, end: end, kind: .event)
        if calendar.isDate(start, inSameDayAs: todayStart) {
          todayItems.append(row)
        } else if calendar.isDate(start, inSameDayAs: tomorrowStart) {
          tomorrowItems.append(row)
        }
      } else if kind == "alarm", item["on"]?.bool != false {
        let hour = item["hour"]?.int ?? 0
        let minute = item["minute"]?.int ?? 0
        if let next = calendar.nextDate(
          after: now, matching: DateComponents(hour: hour, minute: minute, second: 0),
          matchingPolicy: .nextTime)
        {
          let row = ButlerGreeting.Item(title: title, start: next, kind: .alarm)
          if calendar.isDate(next, inSameDayAs: todayStart) {
            todayItems.append(row)
          } else if calendar.isDate(next, inSameDayAs: tomorrowStart) {
            tomorrowItems.append(row)
          }
        }
      }
    }
    return ButlerGreeting.Day(
      today: todayItems, anytime: anytime, overdue: overdue, tomorrow: tomorrowItems,
      isComplete: true)
  }

  private func parseLocalISO(_ raw: String, calendar: Calendar) -> Date? {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = calendar.timeZone
    for fmt in [
      "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm", "yyyy-MM-dd",
    ] {
      f.dateFormat = fmt
      if let d = f.date(from: raw) { return d }
    }
    return nil
  }

  private func formatDay(_ date: Date, calendar: Calendar) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = calendar.timeZone
    f.dateFormat = "yyyy-MM-dd"
    return f.string(from: date)
  }

  private func formatTime(_ date: Date, calendar: Calendar) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = calendar.timeZone
    f.dateFormat = "HH:mm"
    return f.string(from: date)
  }
}
