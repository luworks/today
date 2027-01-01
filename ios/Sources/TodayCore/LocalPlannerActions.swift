import Foundation

struct LocalActions {
  struct Draft: Equatable {
    var verb: String
    var id: String?
    var kind: String?
    var title: String?
    var when: String?
    var rule: String?
    var list: String?
  }

  enum Target: Equatable {
    case item(LocalItem)
    case card(String)
    case ask(String)
  }

  static let dayWords =
    #"大后天|后天|明[天早晚日]|今[天早晚日]|(?:这个?|本|下个?)?(?:周|星期|礼拜)[一二三四五六日天末]|day after tomorrow|tomorrow|today|tonight|(?:(?:next|this|on) )?\b(?:mon|tues|wednes|thurs|fri|satur|sun)day\b|\d{1,2}月\d{1,2}[日号]?|\d{1,2}[日号]|\b(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\.? \d{1,2}(?:st|nd|rd|th)?\b"#
  static let clockWords =
    #"\d{1,2}[:：]\d{2}(?:\s*[ap]\.?m\.?)?|(?:\d{1,2}|[一二两三四五六七八九十]+)点(?:钟|半|[一三]刻|\d{1,2}分?|[零一二三四五六七八九十]+分?)?|\b\d{1,2}\s*[ap]\.?m\b\.?|\bnoon\b|\bmidnight\b"#
  static let lengthWords =
    #"\d+(?:\.\d+)?\s*个?半?(?:分钟|小时|天|周)|半个?小时|[一两二三四五六七八九十]+个?半?(?:小时|分钟|天|周)|(?:\d+(?:\.\d+)?|an?|one|two|half an)[- ]?(?:minutes?|mins?|hours?|hrs?|days?|weeks?)\b"#
  static let partWords =
    #"早上|上午|中午|下午|傍晚|晚上|凌晨|今晚|明晚|(?:in the )?\b(?:morning|afternoon|evening|night)\b"#
  static let repeatWords =
    #"每(?:天|日|周|月|年|个|隔|两|逢)|工作日|\bevery\b|\bdaily\b|\bweekly\b|\bmonthly\b|\byearly\b|\bweekdays\b"#
  static let alarmCue = #"闹钟|闹铃|叫我|叫醒|起床|响铃|\balarm\b|\bwake\b"#
  static let remindCue = #"提醒|remind"#
  static let addCue =
    #"提醒|闹钟|叫我|叫醒|添加|新建|新增|加(?:一?个|上|到)|设(?:一?个|置)?|安排|预约|记(?:一?下|得|住)|remind|alarm|wake me|\badd\b|\bset\b|schedule|create|\bbook\b|put "#
  static let deleteCue =
    #"删|取消|去掉|不要了|不用提醒|别(?:再)?提醒|不要(?:再)?提醒|\b(?:delete|remove|cancel|drop|get rid)\b|(?:don['’]?t|do not|no need to) remind"#
  static let doneCue =
    #"完成|做完|搞定|办好|办完|买好了|买了|交了|做了|弄完|标记?|勾|\bdone\b|finish|complete|check(?:ed)? off|\bmark\b|\bi (?:already )?(?:bought|did|paid|called|sent)\b"#
  static let reopenCue = #"重新打开|没(?:有)?(?:做|完成)|未完成|取消完成|reopen|not done|undone|uncheck|unmark"#
  static let onCue = #"打开|开启|启用|开一?下|turn (?:\S+ ){0,6}?on\b|enable|switch (?:\S+ ){0,6}?on\b"#
  static let offCue = #"关掉|关闭|关上|关了|停用|turn (?:\S+ ){0,6}?off\b|disable|switch (?:\S+ ){0,6}?off\b"#
  static let renameCue =
    #"(?:改名(?:为|成|叫)?|重命名(?:为|成)?|名字改(?:为|成)|标题改(?:为|成)|改叫|rename (?:.+?) (?:to|as)|(?:title|name) to)\s*[“"「]?(.+?)[”"」]?[。.!！]?$"#
  static let destination =
    #"^(.*)(?:改到|改成|改为|推迟到|延后到|延期到|提前到|推到|挪到|移到|移动到|调到|调整到|换到|换成|延到|安排到|安排在|放到|放在|→|\bto\b|\bmake (?:it|that)\b|\bfor\b|\buntil\b)\s*([^，,。;；]+)(.*)$"#
  static let editCue =
    #"改|推迟|延后|延期|提前|挪|移|调|换|重命名|放到|每|\b(?:move|change|reschedule|push|postpone|delay|shift|make|rename|snooze|put|bring|repeat)\b"#
  static let pronoun = #"它|这个|那个|这条|那条|刚才|刚刚|\b(?:it|that|this|that one)\b"#

  let turn: LocalTurn
  let context: LocalContext

  static func parse(_ raw: String) -> [Draft] {
    let text = LocalPlanner.clean(raw)
    guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end,
      let root = JSONValue.parse(String(text[start...end]))
    else { return [] }
    func field(_ value: JSONValue, _ key: String) -> String? {
      guard let text = value[key]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
        !text.isEmpty, !["null", "none", "..."].contains(text.lowercased())
      else { return nil }
      return text
    }
    return (root["actions"]?.array ?? [root]).prefix(8).compactMap { action in
      guard let verb = field(action, "do") else { return nil }
      return Draft(
        verb: verb, id: field(action, "id"), kind: field(action, "kind"),
        title: field(action, "title"), when: field(action, "when"), rule: field(action, "repeat"),
        list: field(action, "list"))
    }
  }

  static func grams(_ text: String) -> Set<String> {
    var result = Set<String>()
    var word = ""
    var previous: Character?
    func flush() {
      if word.count >= 3 { result.insert(word) }
      word = ""
    }
    for character in text.lowercased() {
      let han = character.unicodeScalars.allSatisfy { (0x4E00...0x9FFF).contains($0.value) }
      if han {
        flush()
        if let previous { result.insert(String([previous, character])) }
        previous = character
      } else {
        previous = nil
        if character.isLetter || character.isNumber { word.append(character) } else { flush() }
      }
    }
    flush()
    return result
  }

  static func numbers(_ text: String) -> Set<Int> {
    var result = Set<Int>()
    var arabic = ""
    var chinese = ""
    let digits: [Character: Int] = [
      "零": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9,
    ]
    func flush() {
      if let value = Int(arabic) { result.insert(value) }
      arabic = ""
      if let ten = chinese.firstIndex(of: "十") {
        let high = chinese[..<ten].last.flatMap { digits[$0] } ?? 1
        let low = chinese[chinese.index(after: ten)...].first.flatMap { digits[$0] } ?? 0
        result.insert(high * 10 + low)
      } else {
        for character in chinese { digits[character].map { _ = result.insert($0) } }
      }
      chinese = ""
    }
    for character in text {
      if character.isASCII, character.isNumber {
        if !chinese.isEmpty { flush() }
        arabic.append(character)
      } else if character == "十" || digits[character] != nil {
        if !arabic.isEmpty { flush() }
        chinese.append(character)
      } else {
        flush()
        if character == "半" { result.insert(30) }
      }
    }
    flush()
    return result
  }

  static func first(_ pattern: String, in text: String, group: Int = 0) -> String? {
    guard let match = RegexCache.firstMatch(pattern, in: text, caseInsensitive: true),
      let range = Range(match.range(at: group), in: text)
    else { return nil }
    return String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func clocks(_ text: String) -> Int {
    let ranges = #"(?:-|–|—|~|到|至|\bto\b|\buntil\b)\s*(?:早上|上午|中午|下午|晚上)?\s*(?:"# + clockWords + ")"
    let single = RegexCache.replacingMatches(ranges, in: text, with: " ", caseInsensitive: true)
    return RegexCache.matches(clockWords, in: single, caseInsensitive: true).count
  }

  static func residue(_ text: String) -> String {
    var rest = text
    for pattern in [
      dayWords, clockWords, lengthWords, partWords, repeatWords,
      #"提醒我?|帮我|请|麻烦|给我|设置?(?:一?个)?|一个|[我你他她它的把在到要去了那这个就是吧啊呢再也]|\b(?:please|remind|me|set|an?|the|to|at|on|by|for|in|from|now|and|it|that|this|one|of|my|i|make|is)\b"#,
      #"[\p{P}\p{S}\s\d]+"#,
    ] {
      rest = RegexCache.replacingMatches(pattern, in: rest, with: "", caseInsensitive: true)
    }
    return rest
  }

  static func namesDay(_ text: String) -> Bool { LocalPlanner.has(text, dayWords) }

  static func segments(_ text: String) -> [String] {
    let mark = "\u{1F}"
    let split = RegexCache.replacingMatches(
      #"[，,。；;!！\n]+|(?:然后|接着|顺便|并且|另外|还有)(?:再|也)?|再(?=把|提醒|设|加)|\b(?:and then|then|and also|also)\b"#,
      in: text, with: mark, caseInsensitive: true)
    var clauses: [String] = []
    for piece in split.components(separatedBy: mark) {
      let parts = RegexCache.replacingMatches(
        #"\s+and\s+|和(?=提醒|把|设|删)"#, in: piece, with: mark, caseInsensitive: true
      ).components(separatedBy: mark)
      var current = parts[0]
      for part in parts.dropFirst() {
        let timed = clocks(current) > 0 && clocks(part) > 0
        let commanded =
          LocalPlanner.has(current, "^\\s*(?:\(editCue)|\(deleteCue)|\(addCue)|\(doneCue))")
          && LocalPlanner.has(
            part,
            #"^\s*(?:move|change|reschedule|push|postpone|delete|remove|cancel|turn|mark|set|add|remind|wake|rename|提醒|把|设|删)"#
          )
        if timed || commanded {
          clauses.append(current)
          current = part
        } else {
          current += (piece.contains(" and ") ? " and " : "和") + part
        }
      }
      clauses.append(current)
    }
    var result: [String] = []
    for clause in clauses.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
    where !clause.isEmpty {
      let opens =
        !LocalPlanner.has(
          clause,
          #"^(?:放到|放进|放在|加到|(?:put|add) (?:it|them) (?:in|to|on|under)\b|(?:in|to|on) (?:my|the)\b).{0,24}(?:列表|清单|里|list)?$"#
        )
        && LocalPlanner.has(
          clause,
          "\(dayWords)|\(clockWords)|\(addCue)|\(deleteCue)|\(doneCue)|\(editCue)|\(offCue)|\(onCue)"
        )
      if let last = result.last, residue(last).isEmpty || residue(clause).isEmpty || !opens {
        result[result.count - 1] = last + (AgentReply.isChinese(text) ? "，" : ", ") + clause
      } else {
        result.append(clause)
      }
    }
    return result.isEmpty ? [text] : result
  }

  func items(for drafts: [Draft]) -> [JSONValue] {
    let segments = Self.segments(turn.text)
    let proposed = drafts.filter { $0.verb == "add" }
    let said = Self.grams(turn.text)
    let adds = proposed.filter { draft in
      let words = Self.grams(draft.title ?? "")
      return proposed.count == 1 || draft.kind == "alarm" || words.isEmpty
        || AgentReply.isChinese(draft.title ?? "") != turn.chinese
        || !words.isDisjoint(with: said)
    }
    var changes: [JSONValue] = []
    var questions: [String] = []
    var seen = Set<String>()

    for (index, draft) in drafts.enumerated() where draft.verb != "add" {
      let segment = segment(
        for: draft, among: segments, index: drafts.count == segments.count ? index : nil)
      switch change(draft, segment: segment) {
      case .success(let calls):
        for call in calls where seen.insert(call["arguments"]?.string ?? "").inserted {
          changes.append(call)
        }
      case .failure(let question): questions.append(question.text)
      }
    }
    if adds.isEmpty {
      if !changes.isEmpty { return changes }
      if turn.reportsDone { return [] }
      return questions.first.map { [AgentItem.assistantMessage($0)] } ?? []
    }

    guard !turn.declines else {
      return changes.isEmpty ? [] : changes
    }
    var used: [(segment: String, drafts: [Draft])] = []
    for (index, draft) in adds.enumerated() {
      let segment = segment(
        for: draft, among: segments, index: adds.count == segments.count ? index : nil)
      if let at = used.firstIndex(where: { $0.segment == segment }) {
        used[at].drafts.append(draft)
      } else {
        used.append((segment, [draft]))
      }
    }
    var created: [JSONValue] = []
    for group in used {
      let background =
        used.count > 1 && !LocalPlanner.has(group.segment, Self.addCue)
        && LocalPlanner.has(
          group.segment, #"有(?:一?个|场)|要开|\bi have\b|\bi['’]?ve got\b|there['’]?s"#)
        && used.contains { LocalPlanner.has($0.segment, Self.remindCue) }
      if background { continue }
      let several = group.drafts.count > 1 && Self.clocks(group.segment) >= group.drafts.count
      var merged = group.drafts[0]
      if group.drafts.count > 1, !several {
        let titles = group.drafts.compactMap(\.title)
        merged.title = titles.joined(separator: turn.chinese ? "、" : " and ")
      }
      for draft in several ? group.drafts : [merged] {
        switch add(draft, segment: group.segment, segments: segments, shared: several) {
        case .success(let item): created.append(item)
        case .failure(let question): questions.append(question.text)
        }
      }
    }
    if !created.isEmpty {
      changes.append(LocalPlanner.call("propose_create", ["items": .array(created)]))
    }
    if changes.isEmpty { return questions.first.map { [AgentItem.assistantMessage($0)] } ?? [] }
    return changes
  }

  struct Question: Error { var text: String }

  private func ask(_ zh: String, _ en: String) -> Question { Question(text: turn.say(zh, en)) }

  private func segment(for draft: Draft, among segments: [String], index: Int?) -> String {
    guard segments.count > 1 else { return segments[0] }
    let title = Self.grams(
      (draft.title ?? "") + " "
        + (draft.id.flatMap { id in context.items.first { $0.id == id }?.title } ?? ""))
    let when = draft.when?.lowercased()
    let scores = segments.map { segment in
      2 * title.intersection(Self.grams(segment)).count
        + (when.map { segment.lowercased().contains($0) ? 1 : 0 } ?? 0)
    }
    guard let best = scores.max(), best > 0 else {
      return index.map { segments[$0] } ?? turn.text
    }
    if let index, scores[index] > 0 { return segments[index] }
    return segments[scores.firstIndex(of: best) ?? 0]
  }

  private func parsed(_ text: String, alarm: Bool = false) -> Capture {
    CaptureParser.parse(text, now: turn.now, calendar: turn.calendar, alarm: alarm)
  }

  private func timed(_ text: String) -> Bool {
    let capture = parsed(text)
    return capture.hasDay || capture.hour != nil || capture.timeWindow != nil
  }

  private func grounded(_ when: String?, in segment: String) -> String? {
    guard let when, Self.numbers(when).isSubset(of: Self.numbers(turn.text)),
      !Self.namesDay(when) || Self.namesDay(turn.text)
    else { return nil }
    return timed(when) || Editing.postponeAmount(in: when) != nil ? when : nil
  }

  private func add(_ draft: Draft, segment: String, segments: [String], shared: Bool)
    -> Result<JSONValue, Question>
  {
    let alarmCue = LocalPlanner.has(segment, Self.alarmCue)
    let remindCue = LocalPlanner.has(segment, Self.remindCue)
    var kind = draft.kind ?? "reminder"
    if remindCue {
      kind = "reminder"
    } else if alarmCue {
      kind = "alarm"
    } else if kind == "alarm", !LocalPlanner.has(turn.text, Self.alarmCue) {
      kind = "reminder"
    } else if kind == "reminder", ChatRouting.requestsEvent(segment) {
      kind = "event"
    } else if kind == "reminder", LocalPlanner.has(segment, #"约(?:一?个)?会|约.{1,8}(?:见面|吃饭|开会)"#) {
      kind = "event"
    } else if kind == "event",
      LocalPlanner.has(segment, #"记(?:一?下|得|住)|别忘|don['’]?t forget|remember to"#),
      !ChatRouting.requestsEvent(segment)
    {
      kind = "reminder"
    }
    let capture = parsed(segment, alarm: kind == "alarm")
    var when: String?
    if let lead = leadTime(segment, segments: segments) {
      when = lead
    } else if !shared, Self.clocks(segment) <= 1, timed(segment) {
      when = segment
    } else {
      when = grounded(draft.when, in: segment)
    }
    let relative = LocalPlanner.has(
      segment, #"\b(?:in|from now)\b.*(?:min|hour|day|week)|(?:分钟|小时|天|周)(?:之?后|以后)"#)
    if let value = when, !Self.namesDay(value), !relative, capture.repeatRule == nil,
      RegexCache.firstMatch(#"^\d{4}-"#, in: value) == nil, let day = carriedDay(segment, segments)
    {
      when = day + " " + value
    } else if when == nil, kind != "alarm", let day = carriedDay(segment, segments) {
      when = day
    }
    if kind == "alarm", when.map({ parsed($0, alarm: true).hour == nil }) ?? true {
      return .failure(ask("想几点响？", "What time should it ring?"))
    }
    if kind == "event", when == nil {
      return .failure(ask("安排在哪一天、几点？", "Which day and time?"))
    }
    var title = title(draft.title, capture: shared ? nil : capture, segment: segment)
    if title.isEmpty, kind == "alarm" { title = turn.say("闹钟", "Alarm") }
    guard !title.isEmpty else { return .failure(ask("要提醒什么事？", "What should it be about?")) }
    var rule: String?
    if capture.repeatRule != nil {
      rule = segment
    } else if let words = draft.rule, LocalPlanner.has(turn.text, Self.repeatWords),
      parsed(words).repeatRule != nil
    {
      rule = words
    }
    return .success([
      "kind": .string(kind), "title": .string(title),
      "when_text": when.map(JSONValue.string) ?? .null,
      "repeat": rule.map(JSONValue.string) ?? .null, "ring": .bool(kind == "alarm"),
      "list": list(in: segment).map(JSONValue.string) ?? .null,
    ])
  }

  private func title(_ proposed: String?, capture: Capture?, segment: String) -> String {
    let own = capture?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard let proposed else { return own }
    let words = Self.grams(proposed)
    let covered = words.intersection(Self.grams(segment)).count
    let literal = segment.lowercased().contains(proposed.lowercased())
    guard literal || (!words.isEmpty && Double(covered) >= 0.6 * Double(words.count)) else {
      return own.isEmpty && AgentReply.isChinese(proposed) == AgentReply.isChinese(segment)
        ? proposed : own
    }
    if capture?.ringsAsAlarm == true || LocalPlanner.has(segment, #"叫我|叫醒"#), !own.isEmpty,
      !Self.grams(own).isSubset(of: words)
    {
      return own
    }
    if own.count > proposed.count, own.lowercased().contains(proposed.lowercased()),
      LocalPlanner.has(own, #"、|和|以及|然后|再|，|\band\b|,"#)
    {
      return own
    }
    return proposed
  }

  private func leadTime(_ segment: String, segments: [String]) -> String? {
    guard
      LocalPlanner.has(
        turn.text,
        #"提前.{0,8}(?:提醒|叫)|(?:minutes?|mins?|hours?|hour)\s+(?:before|early|ahead|in advance)"#),
      let length = Self.first(Self.lengthWords, in: segment)
        ?? Self.first(Self.lengthWords, in: turn.text),
      let minutes = Editing.postponeAmount(in: "推迟" + length)
        ?? Editing.postponeAmount(in: "postpone by " + length)
    else { return nil }
    let event = parsed(turn.text)
    guard let hour = event.hour,
      let start = turn.calendar.date(
        bySettingHour: hour, minute: event.minute, second: 0, of: event.day)
    else { return nil }
    let date = start.addingTimeInterval(TimeInterval(-abs(minutes) * 60))
    let clock = turn.calendar.dateComponents([.hour, .minute], from: date)
    return LocalContext.key(date, turn.calendar)
      + String(format: " %02d:%02d", clock.hour ?? 0, clock.minute ?? 0)
  }

  private func carriedDay(_ segment: String, _ segments: [String]) -> String? {
    guard !Self.namesDay(segment) else { return nil }
    var sources = Array(segments.prefix { $0 != segment }.reversed())
    if let request = turn.previousRequest,
      turn.answersQuestion || LocalPlanner.has(turn.text, #"顺便|也|还要|\b(?:also|too|as well)\b"#)
    {
      sources.append(request)
    }
    for source in sources {
      guard let day = Self.first(Self.dayWords, in: source) else { continue }
      return ["明早": "明天", "明晚": "明天", "今早": "今天", "今晚": "今天", "tonight": "today"][
        day.lowercased()] ?? day
    }
    return nil
  }

  private func list(in segment: String) -> String? {
    guard LocalPlanner.has(segment, #"列表|清单|里面?|放到|放进|加到|移到|\blist\b|\b(?:in|to|into|under)\b"#)
    else { return nil }
    let lower = segment.lowercased()
    return context.lists.filter { name in
      let word = name.lowercased()
      if AgentReply.isChinese(word) {
        return LocalPlanner.has(
          lower, #"(?:到|进|在)\s*[“"「]?"# + NSRegularExpression.escapedPattern(for: word))
          || lower.contains(word + "列表") || lower.contains(word + "清单")
      }
      return LocalPlanner.has(
        lower,
        #"(?:\b(?:in|to|into|under)\s+(?:my |the )?|到\s*|进\s*|在\s*)[“"「]?"#
          + NSRegularExpression.escapedPattern(for: word) + #"(?![a-z])"#)
        || LocalPlanner.has(
          lower, NSRegularExpression.escapedPattern(for: word) + #"[”"」]?\s*(?:list\b|列表|清单)"#)
    }.max { $0.count < $1.count }
  }

  private func change(_ draft: Draft, segment: String) -> Result<[JSONValue], Question> {
    let deletes = LocalPlanner.has(segment, Self.deleteCue)
    let reopens = LocalPlanner.has(segment, Self.reopenCue)
    var fields: [String: JSONValue] = [:]
    var scope = segment
    if let name = Self.first(Self.renameCue, in: segment, group: 1) {
      fields = ["title": .string(name)]
      scope = segment.replacingOccurrences(of: name, with: "")
    } else if reopens {
      fields = ["done": false]
    } else if draft.verb == "delete" || deletes && !timed(draft.when ?? "") {
      guard deletes else {
        return .failure(ask("想怎么处理这一项？", "What should I do with it?"))
      }
    } else {
      var target: String?
      if let match = RegexCache.firstMatch(Self.destination, in: segment, caseInsensitive: true),
        let head = Range(match.range(at: 1), in: segment),
        let body = Range(match.range(at: 2), in: segment),
        let tail = Range(match.range(at: 3), in: segment)
      {
        target = String(segment[body])
        scope = String(segment[head]) + " " + String(segment[tail])
      }
      let listed = list(in: segment)
      if let target, parsed(target).repeatRule != nil {
        fields = ["repeat": .string(target)]
      } else if let target, timed(target) || Self.clocks(target) > 0 {
        fields = ["when_text": .string(target)]
      } else if let listed {
        fields = ["list": .string(listed)]
      } else if draft.verb != "done", Editing.postponeAmount(in: segment) != nil {
        fields = ["when_text": .string(segment)]
        scope = RegexCache.replacingMatches(
          Self.lengthWords, in: segment, with: " ", caseInsensitive: true)
      } else if LocalPlanner.has(segment, Self.offCue) {
        fields = ["enabled": false]
      } else if LocalPlanner.has(segment, Self.onCue) {
        fields = ["enabled": true]
      } else if LocalPlanner.has(segment, Self.doneCue) {
        fields = ["done": true]
      } else if let when = grounded(draft.when, in: segment) {
        fields = ["when_text": .string(when)]
        scope = segment.replacingOccurrences(of: when, with: " ")
      } else if parsed(segment).repeatRule != nil {
        fields = ["repeat": .string(segment)]
      } else {
        return .failure(ask("想改成什么？", "What should I change?"))
      }
    }

    if !fields.isEmpty, Editing.mentionsEverything(segment) {
      let matching = filtered(context.items.filter { !$0.done }, by: scope, strict: true)
      if matching.count > 8 {
        return .failure(
          ask("一次最多改 8 项，请说得具体一点。", "I can change up to 8 at once. Please narrow it down."))
      }
      if matching.count > 1 {
        return .success(
          matching.map { item in
            LocalPlanner.call("propose_edit", fields.merging(["id": .string(item.id)]) { $1 })
          })
      }
    }
    switch target(
      draft, scope: scope, reopening: reopens, enabling: fields["enabled"] != nil,
      finishing: fields["done"] == true)
    {
    case .ask(let question): return .failure(Question(text: question))
    case .card(let proposal):
      guard !fields.isEmpty else {
        return .failure(
          ask("这张卡片还没添加，点“不要”就可以。", "That card isn’t added yet. You can just drop it."))
      }
      return .success([
        LocalPlanner.call(
          "revise_proposal", fields.merging(["proposal_id": .string(proposal)]) { $1 })
      ])
    case .item(let item):
      if fields.isEmpty {
        return .success([
          LocalPlanner.call("propose_delete", ["id": .string(item.id), "scope": "this"])
        ])
      }
      if item.kind == "reminder", fields["enabled"] == true { fields = ["done": false] }
      return .success([
        LocalPlanner.call("propose_edit", fields.merging(["id": .string(item.id)]) { $1 })
      ])
    }
  }

  private func filtered(_ items: [LocalItem], by scope: String, strict: Bool = false)
    -> [LocalItem]
  {
    var result = items
    func narrow(_ keep: (LocalItem) -> Bool) {
      let kept = result.filter(keep)
      if strict || !kept.isEmpty { result = kept }
    }
    if LocalPlanner.has(scope, #"闹钟|闹铃|\balarms?\b"#) {
      narrow { $0.kind == "alarm" }
    } else if LocalPlanner.has(scope, #"提醒|待办|\b(?:reminder|task|to-?do)s?\b"#) {
      narrow { $0.kind == "reminder" }
    } else if LocalPlanner.has(scope, #"日程|会议|\b(?:event|meeting|appointment)s?\b"#) {
      narrow { $0.kind == "event" }
    }
    if let day = Self.first(Self.dayWords, in: scope) {
      let capture = parsed(day)
      if capture.hasDay {
        let key = LocalContext.key(capture.day, turn.calendar)
        narrow { $0.day == key || ($0.day.isEmpty && $0.kind == "alarm") }
      }
    }
    if let part = Self.first(#"(?:早上|上午|中午|下午|傍晚|晚上|凌晨)?\s*(?:"# + Self.clockWords + ")", in: scope)
    {
      let capture = parsed(part)
      if let hour = capture.hour {
        let exact = String(format: "%02d:%02d", hour, capture.minute)
        let other = String(format: "%02d:%02d", (hour + 12) % 24, capture.minute)
        if result.contains(where: { $0.time == exact }) {
          narrow { $0.time == exact }
        } else if result.contains(where: { $0.time == other }) {
          narrow { $0.time == other }
        } else if strict {
          result = []
        }
      }
    }
    return result
  }

  private func target(
    _ draft: Draft, scope: String, reopening: Bool, enabling: Bool, finishing: Bool
  )
    -> Target
  {
    let lower = scope.lowercased()
    let pool = context.items.filter { reopening ? $0.done : !$0.done }
      .filter { !enabling || $0.kind == "alarm" || reopening }
      .filter { !finishing || $0.kind == "reminder" }
    var candidates: [LocalItem] = []
    let exact = pool.filter { $0.title.count > 1 && lower.contains($0.title.lowercased()) }
    if let longest = exact.map(\.title.count).max() {
      candidates = exact.filter { $0.title.count == longest }
    } else {
      let words = Self.grams(Self.stripped(scope))
      let scores = pool.map { words.intersection(Self.grams($0.title)).count }
      if let best = scores.max(), best > 0 {
        candidates = zip(pool, scores).filter { $0.1 == best }.map(\.0)
      } else {
        let subject = Self.stripped(scope)
        candidates = pool.filter { Editing.sharesConcept(subject, $0.title) }
      }
    }
    if !candidates.isEmpty {
      candidates = filtered(candidates, by: scope)
      if candidates.count == 1 { return .item(candidates[0]) }
      let names = Set(candidates.map(\.title))
      if names.count == 1, let name = names.first {
        return .ask(
          turn.say(
            "有 \(candidates.count) 项“\(name)”，你指哪一项？",
            "There are \(candidates.count) items named “\(name)”. Which one?"))
      }
      return .ask(turn.say("你指的是哪一项？", "Which item do you mean?"))
    }

    let words = Self.residue(Self.stripped(scope))
    if LocalPlanner.has(scope, Self.pronoun), words.count <= 2,
      !LocalPlanner.has(scope, "\(Self.clockWords)|\(Self.dayWords)"), let recent = recent(scope)
    {
      return recent
    }
    let described = LocalPlanner.has(
      scope,
      "\(Self.clockWords)|闹钟|闹铃|提醒|待办|日程|会议|\\b(?:alarm|reminder|task|event|meeting|appointment)\\b"
    )
    if described {
      let matching = filtered(pool, by: scope, strict: true)
      if matching.count == 1, words.count <= 4 || LocalPlanner.has(scope, Self.clockWords) {
        return .item(matching[0])
      }
      if matching.count > 1 {
        return .ask(turn.say("你指的是哪一项？", "Which item do you mean?"))
      }
    }
    guard words.count <= 2 || LocalPlanner.has(scope, Self.pronoun) else {
      return .ask(turn.say("没有找到这一项，你指的是哪一项？", "I can’t find that item. Which one do you mean?"))
    }
    if let id = turn.attachedID, let item = context.items.first(where: { $0.id == id }) {
      return .item(item)
    }
    if let recent = recent(scope) { return recent }
    for message in turn.history.reversed() {
      let named = context.items.filter {
        $0.title.count > 1 && message.content.lowercased().contains($0.title.lowercased())
      }
      if named.count == 1 { return .item(named[0]) }
      if named.count > 1 { break }
    }
    return .ask(turn.say("你指的是哪一项？", "Which item do you mean?"))
  }

  private func recent(_ scope: String) -> Target? {
    for card in turn.cards.reversed() {
      if card["status"]?.string == "open", let id = card["proposal_id"]?.string { return .card(id) }
      if card["status"]?.string == "added", let id = card["item_id"]?.string,
        let item = context.items.first(where: { $0.id == id }),
        filtered([item], by: scope, strict: true).count == 1
      {
        return .item(item)
      }
    }
    return nil
  }

  static func stripped(_ text: String) -> String {
    var rest = text
    for pattern in [
      deleteCue, doneCue, reopenCue, onCue, offCue, editCue,
      #"算了|其实|还是|对了|不对|闹[钟铃]|\b(?:actually|oh|sorry|wait|no|just|instead|ok(?:ay)?)\b|提醒|会议|日程|\b(?:alarm|reminder|task|event|meeting|appointment)s?\b"#,
      pronoun,
    ] {
      rest = RegexCache.replacingMatches(pattern, in: rest, with: " ", caseInsensitive: true)
    }
    return rest
  }
}
