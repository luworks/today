import Foundation

public enum ButlerGreeting {
  public struct Item: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case event, reminder, alarm }

    public var title: String
    public var start: Date
    public var end: Date?
    public var kind: Kind
    public var isAllDay: Bool

    public init(
      title: String, start: Date, isAllDay: Bool = false, end: Date? = nil, kind: Kind = .event
    ) {
      self.title = title
      self.start = start
      self.end = end
      self.kind = kind
      self.isAllDay = isAllDay
    }

    fileprivate func ongoing(at now: Date) -> Bool {
      kind == .event && !isAllDay && start <= now && (end ?? start) > now
    }

    fileprivate func remains(at now: Date, calendar: Calendar) -> Bool {
      guard calendar.isDate(start, inSameDayAs: now) else { return false }
      if let end, kind == .event, !isAllDay { return end > now }
      return kind != .alarm || start > now
    }
  }

  public struct Day: Equatable, Sendable {
    public var today: [Item]
    public var anytime: Int
    public var overdue: Int
    public var tomorrow: [Item]
    public var isComplete: Bool

    public init(
      today: [Item] = [], anytime: Int = 0, overdue: Int = 0, tomorrow: [Item] = [],
      isComplete: Bool = true
    ) {
      self.today = today
      self.anytime = anytime
      self.overdue = overdue
      self.tomorrow = tomorrow
      self.isComplete = isComplete
    }
  }

  public static let maxLength = 90

  /// Only fixed, editable questions can enter the composer. No item title becomes an instruction.
  public static func question(_ day: Day, now: Date, calendar: Calendar) -> String? {
    guard day.isComplete else { return nil }
    let items = day.today.filter { $0.remains(at: now, calendar: calendar) }
    let hour = now.addingTimeInterval(3600)
    if items.contains(where: { $0.kind == .reminder && $0.start <= now }) {
      return "What’s still due today?"
    }
    if items.contains(where: { $0.kind == .reminder && $0.start <= hour }) {
      return "What’s due in the next hour?"
    }
    if items.contains(where: { $0.ongoing(at: now) }) {
      return "When am I next free?"
    }
    if items.contains(where: {
      $0.kind == .event && !$0.isAllDay && $0.start > now && $0.start <= hour
    }) {
      return "What fits before my next event?"
    }
    if day.overdue > 0 { return "What’s still overdue?" }
    if day.anytime > 0 || !items.isEmpty { return "What fits in the next hour?" }
    if !day.tomorrow.isEmpty { return "What’s first tomorrow?" }
    return nil
  }

  public static func salutation(at now: Date, calendar: Calendar) -> String {
    switch calendar.component(.hour, from: now) {
    case 5..<12: "Good morning."
    case 12..<17: "Good afternoon."
    default: "Good evening."
    }
  }

  public static func text(_ day: Day, now: Date, calendar: Calendar, locale: Locale) -> String {
    let hello = salutation(at: now, calendar: calendar)
    guard day.isComplete else { return hello }
    let time = { (date: Date) in
      date.formatted(
        Date.FormatStyle(
          date: .omitted, time: .shortened, locale: locale, calendar: calendar,
          timeZone: calendar.timeZone))
    }
    let left = day.today.filter { $0.remains(at: now, calendar: calendar) }
    let remaining = left.count + day.anytime
    let overdue = day.overdue
    let next = left.filter { !$0.isAllDay && $0.start > now }.min { $0.start < $1.start }
    let ongoing = left.filter { $0.ongoing(at: now) }
    if let current = ongoing.min(by: { ($0.end ?? .distantFuture) < ($1.end ?? .distantFuture) }),
      let end = current.end
    {
      // Widget rows are clipped to the day. Midnight need not be the true end of the event.
      let sameDay = calendar.isDate(end, inSameDayAs: now)
      if ongoing.count > 1 {
        return hello + " \(capitalized(words(ongoing.count))) events overlap now."
          + (sameDay ? " One ends at \(time(end))." : "")
      }
      let tail = sameDay ? " ends at \(time(end))." : " runs until at least midnight."
      let upcoming =
        next.map { item in
          switch item.kind {
          case .alarm: " Alarm at \(time(item.start))."
          case .reminder: " Reminder due at \(time(item.start))."
          case .event: " Next event at \(time(item.start))."
          }
        } ?? ""
      return fit(hello + " ", current.title, tail + upcoming)
    }
    if let next {
      let tail =
        remaining > 1
        ? "; \(words(remaining)) things remain today"
          + (overdue > 0 ? ", \(words(overdue)) overdue." : ".")
        : ", the last today" + (overdue > 0 ? "; \(words(overdue)) overdue." : ".")
      switch next.kind {
      case .event:
        return fit(hello + " Next is ", next.title, " at \(time(next.start))" + tail)
      case .reminder:
        return fit(hello + " ", next.title, " is due at \(time(next.start))" + tail)
      case .alarm:
        return fit(hello + " Alarm for ", next.title, " at \(time(next.start))" + tail)
      }
    }
    if let last = left.filter({ $0.kind == .reminder && $0.start <= now })
      .max(by: { $0.start < $1.start })
    {
      let tail = last.start == now ? " is due now." : " was due at \(time(last.start))."
      return fit(hello + " ", last.title, tail)
    }
    if remaining > 0 {
      let lead =
        remaining == 1
        ? "One thing remains today, at no set time"
        : "\(capitalized(words(remaining))) things remain today, none at a set time"
      return "\(hello) \(lead)" + (overdue > 0 ? "; \(words(overdue)) overdue." : ".")
    }
    let evening = hello == "Good evening."
    let rest =
      evening
      ? "Nothing further today" + (overdue > 0 ? "; \(words(overdue)) overdue." : ".")
      : "Your day is clear"
        + (overdue > 0 ? ", save \(count(overdue, "overdue item", "overdue items"))." : ".")
    let opening = "\(hello) \(rest)"
    guard let first = firstOf(day.tomorrow) else { return opening }
    if first.isAllDay {
      return fit(opening + " Tomorrow begins with ", first.title, ".")
    }
    return fit(opening + " Tomorrow begins at \(time(first.start)) with ", first.title, ".")
  }

  static func firstOf(_ items: [Item]) -> Item? {
    items.filter { !$0.isAllDay }.min { $0.start < $1.start } ?? items.first
  }

  static func fit(_ head: String, _ title: String, _ tail: String) -> String {
    let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let shown = clean.isEmpty ? "Untitled" : clean
    let budget = max(maxLength - head.count - tail.count, 1)
    guard shown.count > budget else { return head + shown + tail }
    let cut = shown.prefix(budget - 1).trimmingCharacters(in: .whitespaces)
    return head + cut + "…" + tail
  }

  static let names = [
    "no", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven",
    "twelve",
  ]

  public static func words(_ n: Int) -> String {
    names.indices.contains(n) ? names[n] : String(n)
  }

  static func count(_ n: Int, _ one: String, _ many: String) -> String {
    "\(words(n)) \(n == 1 ? one : many)"
  }

  static func capitalized(_ s: String) -> String {
    s.prefix(1).uppercased() + s.dropFirst()
  }
}
