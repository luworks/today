import Foundation

public struct AskQuickDraft: Equatable, Sendable {
  public static let eventLengths = [30, 60, 120]
  public static let alarmRepeats: [RepeatRule?] = [nil, .weekdays, .daily]
  public static let alarmPresets: [(hour: Int, minute: Int)] = [(6, 30), (7, 0), (7, 30), (8, 0)]
  public static let alarmNudges = [5, 10, 30, 60]

  public static func lengthChoices(including minutes: Int) -> [Int] {
    guard minutes > 0, !eventLengths.contains(minutes) else { return eventLengths }
    return (eventLengths + [minutes]).sorted()
  }

  public static func lengthLabel(_ minutes: Int) -> String {
    if minutes < 60 { return "\(minutes) min" }
    if minutes % 60 == 0 { return "\(minutes / 60) h" }
    return "\(minutes / 60) h \(minutes % 60) min"
  }

  struct Timing: Equatable, Sendable {
    var day: Date?
    var hour: Int?
    var minute: Int
    var duration: Int?
    var repeatRule: String?
  }

  public let kind: AskQuickKind
  public private(set) var when: Date
  public var durationMinutes: Int
  public var isAllDay = false
  public var alarmRepeat: RepeatRule?
  var typed: Timing?

  public init(kind: AskQuickKind, now: Date, calendar: Calendar, eventMinutes: Int = 60) {
    self.kind = kind
    durationMinutes = eventMinutes
    switch kind {
    case .reminder:
      when = QuickTime.start(now: now, calendar: calendar)
    case .event:
      let hour = calendar.dateInterval(of: .hour, for: now)?.start ?? now
      when = calendar.date(byAdding: .hour, value: 1, to: hour) ?? now
    case .alarm:
      when = AlarmPlan.nextFiveMinutes(after: now, calendar: calendar)
    }
  }

  public mutating func set(
    _ date: Date, now: Date, calendar: Calendar, clearAllDay: Bool = false
  ) {
    if clearAllDay, kind == .event { isAllDay = false }
    when = kind == .alarm ? Self.nextRing(date, now: now, calendar: calendar) : date
  }

  @discardableResult
  public mutating func read(_ text: String, now: Date, calendar: Calendar) -> Bool {
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      if typed != nil { typed = nil }
      return false
    }
    let c = parse(text, now: now, calendar: calendar)
    let timing = Timing(
      day: c.hasDay ? c.day : nil, hour: c.hour, minute: c.minute, duration: c.durationMinutes,
      repeatRule: c.repeatRule)
    let said =
      timing.day != nil || timing.hour != nil || timing.duration != nil
      || (kind == .alarm && timing.repeatRule != nil)
    guard said else {
      if typed != nil { typed = nil }
      return false
    }
    guard timing != typed else { return false }
    typed = timing
    var date = when
    if let day = timing.day {
      let t = calendar.dateComponents([.hour, .minute], from: date)
      date =
        calendar.date(bySettingHour: t.hour ?? 9, minute: t.minute ?? 0, second: 0, of: day) ?? day
    }
    if let hour = timing.hour {
      date =
        calendar.date(bySettingHour: hour, minute: timing.minute, second: 0, of: date) ?? date
      if kind == .event { isAllDay = false }
    }
    if kind == .event, let duration = timing.duration { durationMinutes = duration }
    if kind == .alarm, let rule = timing.repeatRule.flatMap(RepeatRule.init(rawValue:)),
      Self.alarmRepeats.contains(rule)
    {
      alarmRepeat = rule
    }
    set(date, now: now, calendar: calendar)
    return true
  }

  public func capture(_ text: String, now: Date, calendar: Calendar) -> Capture {
    var c = parse(text, now: now, calendar: calendar)
    c.timeWindow = nil
    switch kind {
    case .reminder:
      c.kind = .task
      c.ringsAsAlarm = false
      c.setTiming(day: when, time: when, calendar: calendar)
    case .event:
      c.kind = .event
      c.ringsAsAlarm = false
      c.setTiming(day: when, time: isAllDay ? nil : when, calendar: calendar)
      c.durationMinutes = isAllDay ? nil : durationMinutes
    case .alarm:
      c.kind = .task
      c.ringsAsAlarm = true
      let ring = Self.nextRing(when, now: now, calendar: calendar)
      c.setTiming(day: ring, time: ring, calendar: calendar)
      c.repeatRule = alarmRepeat?.rawValue
    }
    return c
  }

  public func canSend(_ text: String) -> Bool {
    kind == .alarm || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  func parse(_ text: String, now: Date, calendar: Calendar) -> Capture {
    let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    var c = CaptureConversation.parse(kind.request(typed), now: now, calendar: calendar)
    if kind == .alarm, typed.isEmpty { c.title = "" }
    return c
  }

  static func nextRing(_ date: Date, now: Date, calendar: Calendar) -> Date {
    let t = calendar.dateComponents([.hour, .minute], from: date)
    let today =
      calendar.date(bySettingHour: t.hour ?? 0, minute: t.minute ?? 0, second: 0, of: now) ?? date
    guard today <= now else { return today }
    return calendar.date(byAdding: .day, value: 1, to: today) ?? today
  }
}
