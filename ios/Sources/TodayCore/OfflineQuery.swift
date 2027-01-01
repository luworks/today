import Foundation

public struct OfflineAgenda: Equatable, Sendable {
  public struct Item: Equatable, Sendable {
    public var title: String
    public var start: Date
    public var kind: ButlerGreeting.Item.Kind
    public var hasTime: Bool
    public var continues: Bool

    public init(
      title: String, start: Date, kind: ButlerGreeting.Item.Kind, hasTime: Bool = true,
      continues: Bool = false
    ) {
      self.title = title
      self.start = start
      self.kind = kind
      self.hasTime = hasTime
      self.continues = continues
    }
  }

  public static let dayCount = 15

  public var items: [Item]
  public var overdue: [Item]
  public var isComplete: Bool

  public init(items: [Item] = [], overdue: [Item] = [], isComplete: Bool = true) {
    self.items = items
    self.overdue = overdue
    self.isComplete = isComplete
  }
}

public struct OfflineQuery: Equatable, Sendable {
  public enum Span: Equatable, Sendable {
    case days(from: Int, count: Int)
    case overdue
  }

  public enum Part: Equatable, Sendable {
    case morning, afternoon, evening

    var hours: Range<Int> {
      switch self {
      case .morning: 0..<12
      case .afternoon: 12..<18
      case .evening: 18..<24
      }
    }
  }

  public static let listLimit = 12

  public var span: Span
  public var label: String
  public var part: Part?
  public var kind: ButlerGreeting.Item.Kind?
  public var search: String?

  public init(
    span: Span, label: String, part: Part? = nil, kind: ButlerGreeting.Item.Kind? = nil,
    search: String? = nil
  ) {
    self.span = span
    self.label = label
    self.part = part
    self.kind = kind
    self.search = search
  }

  public static func canRead(_ text: String) -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return !trimmed.isEmpty && trimmed.count <= OfflineCapturePolicy.maxInputLength
      && !FastLane.isReportedSpeech(trimmed) && !FastLane.hasMaterialCorrection(trimmed)
      && !Editing.hasEditCue(trimmed) && !matches(unsupported, trimmed)
  }

  public static func parse(_ text: String, now: Date, calendar: Calendar) -> OfflineQuery? {
    guard canRead(text), matches(cue, text) else { return nil }
    var rest = text.lowercased().replacingOccurrences(of: "’", with: "'")
    let scope = scope(in: rest, now: now, calendar: calendar)
    guard !scope.isAmbiguous else { return nil }
    rest = scope.rest
    let hasDay = scope.span != nil
    let hasNoun = matches(noun, rest)
    guard hasNoun || hasDay && matches(openEnded, rest) else { return nil }
    let kinds = kinds(in: rest)
    guard kinds.count <= 1 else { return nil }
    for pattern in [noun, cue, filler] {
      rest = RegexCache.replacingMatches(pattern, in: rest, with: " ", caseInsensitive: true)
    }
    guard !rest.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
    let chinese = AgentReply.isChinese(text)
    return OfflineQuery(
      span: scope.span ?? .days(from: 0, count: 1),
      label: scope.label ?? (chinese ? "今天" : "Today"), part: scope.part, kind: kinds.first)
  }

  public func answer(
    agenda: @autoclosure () -> OfflineAgenda, now: Date, calendar: Calendar, locale: Locale,
    chinese: Bool
  ) -> String? {
    let agenda = agenda()
    guard agenda.isComplete else { return nil }
    let today = calendar.startOfDay(for: now)
    var rows: [OfflineAgenda.Item]
    let isRange: Bool
    switch span {
    case .overdue:
      rows = agenda.overdue
      isRange = true
    case .days(let from, let count):
      guard let start = calendar.date(byAdding: .day, value: from, to: today),
        let end = calendar.date(byAdding: .day, value: from + count, to: today)
      else { return nil }
      isRange = count > 1
      rows = agenda.items.filter {
        $0.start >= start && $0.start < end
          && (!isRange || !$0.continues || calendar.isDate($0.start, inSameDayAs: start))
      }
      if search != nil, from == 0 { rows += agenda.overdue }
    }
    if let kind { rows = rows.filter { $0.kind == kind } }
    if let part {
      rows = rows.filter {
        $0.hasTime && part.hours.contains(calendar.component(.hour, from: $0.start))
      }
    }
    if let search {
      rows = rows.filter {
        $0.title.range(of: search, options: [.caseInsensitive, .diacriticInsensitive]) != nil
      }
    }
    rows.sort { ($0.start, $0.title) < ($1.start, $1.title) }
    if isRange, span != .overdue {
      var rings = Set<String>()
      rows = rows.filter {
        guard $0.kind == .alarm else { return true }
        let clock = calendar.dateComponents([.hour, .minute], from: $0.start)
        return rings.insert("\(clock.hour ?? 0):\(clock.minute ?? 0) \($0.title)").inserted
      }
    }

    var lines = [heading(rows, chinese: chinese)]
    for item in rows.prefix(Self.listLimit) {
      lines.append(
        line(
          item, dated: isRange || item.start < today, calendar: calendar, locale: locale,
          chinese: chinese))
    }
    if rows.count > Self.listLimit {
      let more = rows.count - Self.listLimit
      lines.append(chinese ? "另外还有 \(more) 项没有列出。" : "\(more) more not listed.")
    }
    if search == nil, part == nil, kind == nil || kind == .reminder,
      case .days(0, _) = span, !agenda.overdue.isEmpty
    {
      let n = agenda.overdue.count
      lines.append(
        chinese
          ? "另有 \(n) 条提醒已逾期。"
          : "\(n) overdue \(n == 1 ? "reminder" : "reminders") as well.")
    }
    return lines.joined(separator: "\n")
  }

  private func heading(_ rows: [OfflineAgenda.Item], chinese: Bool) -> String {
    let period: String
    switch part {
    case .morning?: period = chinese ? "上午" : " morning"
    case .afternoon?: period = chinese ? "下午" : " afternoon"
    case .evening?: period = chinese ? "晚上" : " evening"
    case nil: period = ""
    }
    let scope = label + period
    if span == .overdue {
      let n = Self.counted(.reminder, rows.count, chinese: chinese)
      guard !rows.isEmpty else { return chinese ? "没有逾期的提醒。" : "No overdue reminders." }
      return chinese ? "有 \(n)已逾期：" : "\(n) overdue:"
    }
    var has = "有"
    if case .days(0, _) = span { has = "还有" }
    if let search {
      if rows.isEmpty {
        return chinese ? "\(scope)没有找到“\(search)”。" : "\(scope): nothing matches “\(search)”."
      }
      return chinese ? "\(scope)找到 \(rows.count) 项：" : "\(scope): \(rows.count) found"
    }
    if let kind {
      let noun = Self.counted(kind, rows.count, chinese: chinese)
      guard !rows.isEmpty else {
        return chinese ? "\(scope)没有\(Self.name(kind, chinese: true))。" : "\(scope): \(noun)"
      }
      return chinese ? "\(scope)\(has) \(noun)：" : "\(scope): \(noun)"
    }
    guard !rows.isEmpty else {
      return chinese ? "\(scope)没有事项。" : "\(scope): nothing planned"
    }
    let breakdown = [ButlerGreeting.Item.Kind.reminder, .event, .alarm].compactMap { kind in
      let n = rows.filter { $0.kind == kind }.count
      return n == 0 ? nil : Self.counted(kind, n, chinese: chinese)
    }
    return chinese
      ? "\(scope)\(has) \(rows.count) 项：\(breakdown.joined(separator: "、"))。"
      : "\(scope): \(rows.count) \(rows.count == 1 ? "item" : "items") (\(breakdown.joined(separator: ", ")))"
  }

  private func line(
    _ item: OfflineAgenda.Item, dated: Bool, calendar: Calendar, locale: Locale, chinese: Bool
  ) -> String {
    var when: [String] = []
    if dated {
      when.append(Self.dayText(item.start, calendar: calendar, chinese: chinese))
    }
    if item.continues, item.hasTime {
      when.append(chinese ? "延续" : "Continues")
    } else if item.hasTime {
      let parts = AlarmPlan.timeParts(
        hour: calendar.component(.hour, from: item.start),
        minute: calendar.component(.minute, from: item.start), locale: locale)
      when.append([parts.time, parts.suffix].compactMap { $0 }.joined(separator: " "))
    } else if item.kind == .event {
      when.append(chinese ? "全天" : "All day")
    } else {
      when.append(chinese ? "不限时间" : "Any time")
    }
    let title = item.title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return [
      when.joined(separator: " "), Self.name(item.kind, chinese: chinese),
      title.isEmpty ? (chinese ? "无标题" : "Untitled") : title,
    ].joined(separator: " · ")
  }

  fileprivate static func dayText(_ date: Date, calendar: Calendar, chinese: Bool) -> String {
    date.formatted(
      Date.FormatStyle(
        locale: Locale(identifier: chinese ? "zh_Hans" : "en_US"), calendar: calendar,
        timeZone: calendar.timeZone
      ).month(.abbreviated).day().weekday(.abbreviated))
  }

  private static func name(_ kind: ButlerGreeting.Item.Kind, chinese: Bool) -> String {
    switch kind {
    case .reminder: chinese ? "提醒" : "Reminder"
    case .event: chinese ? "日程" : "Event"
    case .alarm: chinese ? "闹钟" : "Alarm"
    }
  }

  private static func counted(_ kind: ButlerGreeting.Item.Kind, _ n: Int, chinese: Bool) -> String {
    if chinese { return "\(n) \(kind == .reminder ? "条" : "个")\(name(kind, chinese: true))" }
    return "\(n) \(name(kind, chinese: false).lowercased())\(n == 1 ? "" : "s")"
  }
}

extension OfflineQuery {
  private static let unsupported =
    #"昨|前天|上周|上个?星期|上个?月|下个?月|去年|明年|今年|月底|月初|(?<!没|未)(?:完成|做完|办完)|做了|有空|空闲|空档|应该|建议|为什么|怎么|如何|[0-9一二三四五六七八九十]+\s*[月号日]|\byesterday\b|\blast\b|\bago\b|\bmonth|\byear|\bfinished\b|\bcompleted\b|\bdone\b|\bfree\b|\bavailable\b|\bshould\b|\bwhy\b|\bhow (?:do|can|to|long|far|about)\b|\b\d+(?:st|nd|rd|th)\b|\b(?:january|february|march|april|june|july|august|september|october|november|december)\b"#
  private static let cue =
    #"多少|哪些|哪几|有没有|什么|啥|几点|几|吗|列出|列一下|\bhow many\b|\bwhat time\b|\bwhat's\b|\bwhat\b|\bwhich\b|\bwhen\b|\bany\b|\blist\b|\bshow me\b|\bdo i have\b|\bare there\b|\bis there\b"#
  private static let openEnded =
    #"(?:有|要做|要办|剩|忙)[^，。]*(?:什么|啥|多少|哪些)|(?:什么|啥)[^，。]*(?:要做|要办)|\bwhat(?:'s| is| do i)?\b"#
  private static let reminderNoun = #"提醒|\breminders?\b|到期|\bdue\b"#
  private static let eventNoun =
    #"日程|会议|(?<=有|开|个|场|的|么|些|少)会(?![做去不要议])|\bevents?\b|\bmeetings?\b"#
  private static let alarmNoun = #"闹钟|\balarms?\b"#
  private static let anyNoun =
    #"(?:待办|在办|代办|要办|未办)(?:的)?(?:事项|事情|事)?|事项|事情|任务|安排|(?<=件|么|有|些|少)事|\bitems?\b|\bthings?\b|\btasks?\b|\bto-?dos?\b"#
  private static let noun = [eventNoun, alarmNoun, anyNoun, reminderNoun].joined(separator: "|")
  private static let filler =
    #"看一下|看一看|看看|查一下|查查|查|帮我|帮忙|麻烦|请问|请|告诉我|我们|咱们|你|我|现在|目前|当前|总共|一共|没完成|未完成|没做完|没办完|没做|没办|剩下|剩余|那个|这个|还|有|要做|要办|需要|要|得|剩|开|的|在|个|件|条|项|场|都|是|一下|啊|呢|呀|吧|嗯|呃|额|哦|那|就|\b(?:please|can you|could you|tell me|show|check|have|has|got|do|i|my|me|the|are|is|there|on|for|in|at|of|to|left|remaining|still|open|now|right now|currently|need|all|calendar|schedule|plate|agenda|hey|um|uh|so)\b"#

  private struct Scope {
    var span: Span?
    var label: String?
    var part: Part?
    var rest: String
    var isAmbiguous = false
  }

  private static func matches(_ pattern: String, _ text: String) -> Bool {
    RegexCache.containsMatch(pattern, in: text, caseInsensitive: true)
  }

  private static func kinds(in text: String) -> [ButlerGreeting.Item.Kind] {
    var result: [ButlerGreeting.Item.Kind] = []
    if matches(reminderNoun, text) { result.append(.reminder) }
    if matches(eventNoun, text) { result.append(.event) }
    if matches(alarmNoun, text) { result.append(.alarm) }
    return result
  }

  private static func scope(in text: String, now: Date, calendar: Calendar) -> Scope {
    var result = Scope(rest: text)
    let chinese = AgentReply.isChinese(text)
    let index = (calendar.component(.weekday, from: now) + 5) % 7
    var found: [(span: Span, label: String)] = []

    func take(_ pattern: String) -> String? {
      guard
        let range = RegexCache.firstRange(pattern, in: result.rest, caseInsensitive: true)
      else { return nil }
      let value = String(result.rest[range])
      result.rest.replaceSubrange(range, with: " ")
      return value
    }
    func add(_ span: Span, _ zh: String, _ en: String) {
      guard !found.contains(where: { $0.span == span }) else { return }
      found.append((span, chinese ? zh : en))
    }
    func addDay(_ offset: Int, _ name: String) {
      guard (0..<OfflineAgenda.dayCount).contains(offset),
        let date = calendar.date(byAdding: .day, value: offset, to: now)
      else {
        result.isAmbiguous = true
        return
      }
      let day = dayText(date, calendar: calendar, chinese: chinese)
      add(.days(from: offset, count: 1), day, day)
    }

    while take(#"逾期|过期|\boverdue\b|\bpast due\b"#) != nil { add(.overdue, "逾期", "Overdue") }
    while take(#"大后天"#) != nil { addDay(3, "") }
    while take(#"后天|\b(?:the )?day after tomorrow\b"#) != nil {
      add(.days(from: 2, count: 1), "后天", "Day after tomorrow")
    }
    while let word = take(#"明天|明日|明早|明晚|\btomorrow\b"#) {
      add(.days(from: 1, count: 1), "明天", "Tomorrow")
      if word == "明早" { result.part = .morning }
      if word == "明晚" { result.part = .evening }
    }
    while let word = take(#"今天|今日|今晚|今早|\btoday\b|\btonight\b"#) {
      add(.days(from: 0, count: 1), "今天", "Today")
      if word == "今晚" || word == "tonight" { result.part = .evening }
      if word == "今早" { result.part = .morning }
    }
    while let word = take(#"(?:下|这|本)?(?:个)?周末|\b(?:this |next )?weekend\b"#) {
      let next = word.hasPrefix("下") || word.hasPrefix("next")
      let start = max(5 - index, 0) + (next ? 7 - max(index - 5, 0) : 0)
      let count = next ? 2 : min(7 - index, 2)
      add(
        .days(from: start, count: count), next ? "下周末" : "周末", next ? "Next weekend" : "Weekend")
    }
    let weekdays = ["一", "二", "三", "四", "五", "六", "日"]
    while let word = take(#"(?:下|这|本)?个?(?:周|星期|礼拜)[一二三四五六日天](?![共起下些])"#) {
      let last = word.hasSuffix("天") ? "日" : String(word.suffix(1))
      guard let target = weekdays.firstIndex(of: last) else { continue }
      if word.hasPrefix("下") {
        addDay(7 - index + target, word)
      } else if word.hasPrefix("这") || word.hasPrefix("本") {
        addDay(target - index, word)
      } else {
        addDay((target - index + 7) % 7, word)
      }
    }
    let english = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]
    while let word = take(#"\b(?:next |this )?(?:mon|tues|wednes|thurs|fri|satur|sun)day\b"#) {
      guard let target = english.firstIndex(where: word.hasSuffix) else { continue }
      addDay(
        word.hasPrefix("next") ? 7 - index + target : (target - index + 7) % 7, word)
    }
    while take(#"下个?(?:周|星期|礼拜)|\bnext week\b"#) != nil {
      add(.days(from: 7 - index, count: 7), "下周", "Next week")
    }
    while take(#"(?:这|本)个?(?:周|星期|礼拜)|\bthis week\b"#) != nil {
      add(.days(from: 0, count: 7 - index), "本周", "This week")
    }
    while take(
      #"(?:接下来|未来|最近|这)(?:的)?(?:几天|一周|一个?星期|[7七]天)|\bnext (?:few|7|seven) days\b"#) != nil
    {
      add(.days(from: 0, count: 7), "未来 7 天", "Next 7 days")
    }
    if let word = take(#"上午|早上|下午|晚上|\bmorning\b|\bafternoon\b|\bevening\b"#) {
      switch word {
      case "上午", "早上", "morning": result.part = .morning
      case "下午", "afternoon": result.part = .afternoon
      default: result.part = .evening
      }
      if !chinese { _ = take(#"\bthis\b"#) }
    }
    if found.count > 1 { result.isAmbiguous = true }
    result.span = found.first?.span
    result.label = found.first?.label
    return result
  }
}

public enum OfflineQueryPrompt {
  public static let system = """
    You route questions for Today, an offline iPhone planner. Do not answer the question.
    The planner holds the user's own events, reminders and alarms. Reply with one JSON object only:
    {"lookup":true|false,"when":"today"|"tomorrow"|"week"|"overdue"|"any","kind":"all"|"event"|"reminder"|"alarm","search":"words or null"}
    Rules:
    - lookup=true if the answer could be in the user's own calendar, reminders or alarms: what is planned, how busy a day is, or when the user has an appointment, meeting, trip, payment or alarm, or sees a person. You cannot see the items, so do not judge whether one exists.
    - lookup=false for greetings, feelings, general knowledge, maths, weather, news, prices, the current date or time, advice, free time, finished or past items, and requests to create, change or delete.
    - when: "any" if no day is named and the question is about one specific item, otherwise "today".
    - search: the name of one specific item or person, copied exactly from the message. null for general questions.
    Examples:
    "我牙医约的几点？" -> {"lookup":true,"when":"any","kind":"all","search":"牙医"}
    "什么时候交水费" -> {"lookup":true,"when":"any","kind":"all","search":"水费"}
    "跟王芳哪天吃饭？" -> {"lookup":true,"when":"any","kind":"all","search":"王芳"}
    "When does my train leave?" -> {"lookup":true,"when":"any","kind":"all","search":"train"}
    "今天忙不忙" -> {"lookup":true,"when":"today","kind":"all","search":null}
    "what does my tomorrow look like" -> {"lookup":true,"when":"tomorrow","kind":"all","search":null}
    "When am I seeing Anna?" -> {"lookup":true,"when":"any","kind":"all","search":"Anna"}
    "法国首都是哪里" -> {"lookup":false,"when":"any","kind":"all","search":null}
    "明天冷不冷" -> {"lookup":false,"when":"tomorrow","kind":"all","search":null}
    """
}

public enum OfflineQueryParser {
  private struct Route: Decodable {
    let lookup: Bool
    let when: String?
    let kind: String?
    let search: String?
  }

  public static func shouldAttempt(_ text: String) -> Bool {
    OfflineQuery.canRead(text)
      && (ChatRouting.isQuestion(text) || OneOffReminderRequest.isQuestion(text)
        || !ActionPolicy.asksForAction(text))
  }

  public static func resolve(
    _ raw: String, sourceText: String, now: Date, calendar: Calendar
  ) -> OfflineQuery? {
    guard shouldAttempt(sourceText), let json = OfflineCaptureParser.jsonObject(in: raw),
      let route = try? JSONDecoder().decode(Route.self, from: Data(json.utf8)), route.lookup
    else { return nil }
    let chinese = AgentReply.isChinese(sourceText)
    guard
      var query = OfflineQuery.scoped(
        sourceText, fallback: route.when, chinese: chinese, now: now, calendar: calendar)
    else { return nil }
    switch route.kind {
    case "event"?: query.kind = .event
    case "reminder"?: query.kind = .reminder
    case "alarm"?: query.kind = .alarm
    default: break
    }
    let search = route.search?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !search.isEmpty, search.lowercased() != "null" {
      guard sourceText.range(of: search, options: .caseInsensitive) != nil else { return nil }
      query.search = search
      query.kind = nil
    } else if route.when == "any", !query.isExplicit(in: sourceText, now: now, calendar: calendar) {
      return nil
    }
    return query
  }
}

extension OfflineQuery {
  fileprivate func isExplicit(in text: String, now: Date, calendar: Calendar) -> Bool {
    Self.scope(in: text.lowercased(), now: now, calendar: calendar).span != nil
  }

  fileprivate static func scoped(
    _ text: String, fallback: String?, chinese: Bool, now: Date, calendar: Calendar
  ) -> OfflineQuery? {
    let scope = scope(in: text.lowercased(), now: now, calendar: calendar)
    guard !scope.isAmbiguous else { return nil }
    if let span = scope.span, let label = scope.label {
      return OfflineQuery(span: span, label: label, part: scope.part)
    }
    switch fallback {
    case "today"?:
      return OfflineQuery(
        span: .days(from: 0, count: 1), label: chinese ? "今天" : "Today", part: scope.part)
    case "any"?, "week"?:
      let count = fallback == "any" ? OfflineAgenda.dayCount : 7
      return OfflineQuery(
        span: .days(from: 0, count: count),
        label: chinese ? "未来 \(count) 天" : "Next \(count) days", part: scope.part)
    default: return nil
    }
  }
}
