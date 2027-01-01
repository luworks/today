import Foundation

/// "Tidy overdue": a suggested new date for each overdue reminder, shown as a preview the user changes per row and
/// applies with one tap (Undo after). Nothing here writes anything. Foundation only, so it runs under `swift test`.
///
/// What it changes is the reminder's date (`due`), keeping its time of day, the way you would in Apple Reminders.
/// This is an explicit, per-item choice the user confirms, not work moving its deadline (principle 3).
public enum OverdueTidy {
  public enum Choice: String, CaseIterable, Identifiable {
    case today = "Today", tomorrow = "Tomorrow", nextWeek = "Next Week", noDate = "No Date", keep =
      "Keep"
    public var id: Self { self }
  }

  public struct Item: Equatable {
    public let id: Int
    public let due: Date
    public var flagged = false
    public var repeats = false

    public init(id: Int, due: Date, flagged: Bool = false, repeats: Bool = false) {
      self.id = id
      self.due = due
      self.flagged = flagged
      self.repeats = repeats
    }
  }

  /// How many reminders the suggestion puts on today, and on tomorrow; the rest go to next week.
  public static let perDay = 3
  /// Older than this (and not flagged or repeating) suggests No Date: still kept, just no longer overdue.
  public static let staleDays = 30

  /// Flagged first, then the most recently overdue (likely still relevant). Returns (id, choice) in that order.
  public static func suggest(_ items: [Item], now: Date = .now, calendar cal: Calendar = .current)
    -> [(id: Int, choice: Choice)]
  {
    let today = cal.startOfDay(for: now)
    let stale = cal.date(byAdding: .day, value: -staleDays, to: today) ?? today
    let ordered = items.sorted { a, b in
      if a.flagged != b.flagged { return a.flagged }
      if a.due != b.due { return a.due > b.due }
      return a.id < b.id
    }
    var placed = 0
    return ordered.map { item in
      if !item.flagged, !item.repeats, item.due < stale { return (item.id, .noDate) }
      defer { placed += 1 }
      switch placed {
      case ..<perDay: return (item.id, .today)
      case ..<(2 * perDay): return (item.id, .tomorrow)
      default: return (item.id, .nextWeek)
      }
    }
  }

  /// The choices a row offers. A repeating reminder needs a date to repeat from, so it has no No Date.
  public static func choices(repeats: Bool) -> [Choice] {
    repeats ? Choice.allCases.filter { $0 != .noDate } : Choice.allCases
  }

  /// The new date for a choice, keeping the time of day (a date-only reminder stays date-only).
  /// nil = no date. `keep` returns the old date.
  public static func newDue(
    _ due: Date, _ choice: Choice, now: Date = .now, calendar cal: Calendar = .current
  ) -> Date? {
    switch choice {
    case .today: QuickTime.move(due, to: .today, now: now, calendar: cal)
    case .tomorrow: QuickTime.move(due, to: .tomorrow, now: now, calendar: cal)
    case .nextWeek: QuickTime.move(due, to: .nextWeek, now: now, calendar: cal)
    case .noDate: nil
    case .keep: due
    }
  }

  private static let request =
    #"^\s*(?:please |can you |could you |would you |你能|能不能|请|帮我|麻烦|你)*(?:把)?\s*(?:(?:tidy|clean)(?: up)?|clear|reschedule|sort out|整理|清理|处理)(?:一?下)?\s*(?:my |the |all |所有的?|全部的?|我的?)*(?:\d+\s*[条个项]?\s*)?(?:overdue|过期|逾期)(?:了?的)?\s*(?:提醒|事项|待办|任务|reminders?|tasks?|items?|things|stuff|ones)*(?:吧|一下)?\s*(?:please)?(?:好吗|可以吗)?[。.!！?？]?\s*$|^\s*(?:请|帮我|麻烦)*把?(?:所有|全部)?(?:过期|逾期)的?(?:提醒|事项|待办|任务)*(?:都|全部)?(?:整理|清理|处理)(?:一?下|好|掉)?吧?[。!！]?\s*$"#

  public static func isRequest(_ text: String) -> Bool {
    RegexCache.containsMatch(request, in: text, caseInsensitive: true)
  }
}
