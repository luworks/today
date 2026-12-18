import Foundation

/// Answers a single read-only question from the visible planner rows. The greeting omits
/// settled events, availability, estimates and the names of untimed and overdue reminders.
public enum DecisionQuery {
  private enum Question {
    case nextItem, nextEvent, meetings, firstTomorrow, dueToday, dueSoon

    /// Match the entire message before loading the day. A second request needs the agent.
    init?(_ text: String) {
      let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        .trimmingCharacters(in: CharacterSet(charactersIn: "?？.。"))
        .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        .lowercased().replacingOccurrences(of: "’", with: "'")
        .replacingOccurrences(of: "what is ", with: "what's ", options: .anchored)
      switch words {
      case "what's next", "what's next today", "what's next on my schedule today",
        "今天下一件事是什么", "我今天下一件事是什么", "下一件事是什么", "今天下一个安排是什么":
        self = .nextItem
      case "what's my next event", "what's my next event today", "when is my next event today",
        "今天下一个日程是什么", "我今天下一个日程是什么", "今天的下一个日程是什么",
        "今天下一个日程是几点", "下一个日程是什么", "我的下一个日程是什么":
        self = .nextEvent
      case "what time are my meetings today", "when are my meetings today",
        "今天几点有会议", "今天几点开会", "我今天几点有会议", "我今天几点有会", "今天几点有会":
        self = .meetings
      case "what's first tomorrow", "明天第一件事是什么", "明天最早的安排是什么":
        self = .firstTomorrow
      case "what's still due today", "what's due today", "今天还有哪些提醒到期", "今天还有什么到期":
        self = .dueToday
      case "what's due in the next hour", "接下来一小时有什么到期", "接下来一小时有哪些提醒到期":
        self = .dueSoon
      default: return nil
      }
    }
  }

  public static func answer(
    _ text: String, day: @autoclosure () -> ButlerGreeting.Day, now: Date, calendar: Calendar,
    locale: Locale
  ) -> String? {
    guard let question = Question(text) else { return nil }
    let snapshot = day()
    guard snapshot.isComplete, let today = calendar.dateInterval(of: .day, for: now) else {
      return nil
    }
    let zh = AgentReply.isChinese(text)
    let heading: String
    let rows: [ButlerGreeting.Item]
    switch question {
    case .nextItem, .nextEvent, .firstTomorrow:
      let tomorrow = question == .firstTomorrow
      let candidates = (tomorrow ? snapshot.tomorrow : snapshot.today).filter {
        !$0.isAllDay && $0.start > now && (question != .nextEvent || $0.kind == .event)
          && calendar.isDate($0.start, inSameDayAs: tomorrow ? today.end : now)
      }
      guard let first = ButlerGreeting.firstOf(candidates) else { return nil }
      rows = candidates.filter { $0.start == first.start }
      heading =
        tomorrow
        ? (zh ? "明天最早的安排" : "First tomorrow")
        : (zh ? "今天接下来的安排" : "Up next today")
    case .meetings:
      // The feed has no meeting flag and drops finished events. Only report upcoming
      // entries when every timed event is explicitly labeled as a meeting.
      rows = snapshot.today.filter { $0.kind == .event && !$0.isAllDay }
      guard
        rows.allSatisfy({ item in
          item.start > now && item.start < today.end
            && RegexCache.containsMatch(
              #"^(?:(?:(?:daily|weekly|team|staff|project) )*meeting|(?:每日|每周|团队|项目)?(?:会议|例会|周会|站会))$"#,
              in: item.title, caseInsensitive: true)
        })
      else { return nil }
      heading = zh ? "今天接下来的会议" : "Upcoming meetings today"
    case .dueToday:
      guard snapshot.anytime == 0 else { return nil }
      rows = snapshot.today.filter {
        $0.kind == .reminder && calendar.isDate($0.start, inSameDayAs: now)
      }
      heading = zh ? "今天到期的提醒" : "Still due today"
    case .dueSoon:
      let limit = now.addingTimeInterval(3600)
      let items = limit >= today.end ? snapshot.today + snapshot.tomorrow : snapshot.today
      rows = items.filter { $0.kind == .reminder && $0.start > now && $0.start <= limit }
      heading = zh ? "接下来一小时到期" : "Due in the next hour"
    }
    guard !rows.isEmpty else { return nil }
    var lines = [heading]
    for item in rows.sorted(by: { $0.start < $1.start }) {
      let title = item.title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
      guard !item.isAllDay, !title.isEmpty else { return nil }
      let kind =
        switch item.kind {
        case .alarm: zh ? "闹钟" : "Alarm"
        case .event: zh ? "日程" : "Event"
        case .reminder: zh ? "提醒" : "Reminder"
        }
      let prefix = question == .dueSoon && item.start >= today.end ? (zh ? "明天 " : "Tomorrow ") : ""
      let parts = AlarmPlan.timeParts(
        hour: calendar.component(.hour, from: item.start),
        minute: calendar.component(.minute, from: item.start), locale: locale)
      let time = [parts.time, parts.suffix].compactMap { $0 }.joined(separator: " ")
      lines.append("\(prefix)\(time) · \(kind) · \(title)")
    }
    return lines.joined(separator: "\n")
  }
}
