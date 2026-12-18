import Foundation

/// Resolves only new items whose kind and fields can be verified from the submitted words.
/// A decision selects a script. It cannot supply missing fields or authorize a partial batch.
public enum DecisionCapture {
  public static func resolve(
    _ text: String, intent: AgentDecision.Intent, now: Date, calendar: Calendar
  ) -> [Capture]? {
    guard intent == .reminder || intent == .event || intent == .alarm else { return nil }
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, !ChatRouting.isQuestion(text), !OneOffReminderRequest.isQuestion(text),
      !Editing.hasEditCue(text), !AgentRouting.userAskedToMove(text),
      !matches(ambiguousRequest, in: text), let clocks = clockCount(in: text),
      ActionPolicy.asksForAction(text)
    else { return nil }

    let items: [Capture]
    if intent == .reminder {
      guard !FastLane.asksForAlarm(text), !ChatRouting.requestsEvent(text) else { return nil }
      items = OneOffReminderRequest.plan(
        text, intent: ChatRouting.intent(text), now: now, calendar: calendar)
      guard !items.isEmpty,
        items.allSatisfy({ FastLane.ruleKind(text, parsed: $0) == .task })
      else { return nil }
    } else {
      guard !ChatRouting.requestsReminder(text), !ChatRouting.hasMultipleActions(text),
        var item = FastLane.localPreview(text, items: [], now: now, calendar: calendar),
        let hour = item.hour, let start = item.clockTime(calendar: calendar)
      else { return nil }
      if intent == .alarm {
        // A later date would become a reminder that rings instead of a one-off alarm.
        // Allow default "Alarm"/"起床" or a clean custom label (e.g. "赶高铁", "Airport", "收衣服").
        guard ChatRouting.requestsAlarm(text), item.policyKind == .alarm,
          !item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          start.timeIntervalSince(now) <= 86_400,
          AlarmPlan.nextFire(
            hour: hour, minute: item.minute, weekdays: [], after: now, calendar: calendar) == start
        else { return nil }
      } else {
        // A bare clock in the past rolls forward to tomorrow. Only an explicit day
        // still resolves to a date when parsed from the start of today.
        guard !FastLane.asksForAlarm(text),
          item.policyKind == .event, item.hasDay,
          CaptureParser.parse(text, now: calendar.startOfDay(for: now), calendar: calendar).hasDay,
          !matches(#"和|与|跟|邀请|一起|@|\b(?:with|invite|attendees?|guests?)\b"#, in: text)
        else { return nil }
        if !ChatRouting.requestsEvent(text) {
          guard item.durationMinutes != nil, let title = scheduledMeetingTitle(text) else {
            return nil
          }
          item.title = title
        }
      }
      items = [item]
    }
    let starts = items.filter { $0.hour != nil }.count
    let ends = items.filter { $0.durationMinutes != nil }.count
    guard clocks == starts + ends,
      items.allSatisfy({ valid($0, now: now, calendar: calendar) })
    else { return nil }
    return items
  }

  private static func valid(_ item: Capture, now: Date, calendar: Calendar) -> Bool {
    guard ActionPolicy.autoAddReady(item), item.repeatRule == nil, item.notes == nil,
      item.title.contains(where: { $0.isLetter }),
      !Dialogue.isDismissal(item.title), !Dialogue.startsNewItem(item.title)
    else { return false }
    if !item.ringsAsAlarm {
      // A missing subject can make the draft parser keep the original date as a
      // fallback title. A second date or clock can also remain in the title.
      let subject = CaptureParser.parse(item.title, now: now, calendar: calendar)
      guard !FastLane.isGenericTitle(item.title), !matches(unfinishedTitle, in: item.title),
        !subject.hasDay, subject.hour == nil, subject.repeatRule == nil,
        subject.durationMinutes == nil, CaptureTimeWindow.detect(in: item.title) == nil
      else { return false }
    }
    guard let hour = item.hour else { return item.policyKind == .reminder }
    // Calendar can normalize a nonexistent local clock through a daylight-saving gap.
    guard let start = item.clockTime(calendar: calendar), start > now,
      calendar.isDate(start, inSameDayAs: item.day),
      calendar.component(.hour, from: start) == hour,
      calendar.component(.minute, from: start) == item.minute
    else { return false }
    if let minutes = item.durationMinutes {
      guard item.kind == .event, minutes > 0,
        let end = calendar.date(byAdding: .minute, value: minutes, to: start),
        calendar.isDate(end, inSameDayAs: start),
        calendar.timeZone.secondsFromGMT(for: start) == calendar.timeZone.secondsFromGMT(for: end)
      else { return false }
    }
    return true
  }

  /// The general parser also handles incomplete drafts. Require a one-to-one match
  /// between explicit clocks and resulting start/end fields before using a script.
  private static func clockCount(in text: String) -> Int? {
    let remainder = RegexCache.replacingMatches(clock, in: text, with: " ", caseInsensitive: true)
    guard !matches(unresolvedTime, in: remainder) else { return nil }
    return RegexCache.numberOfMatches(clock, in: text, caseInsensitive: true)
  }

  private static func matches(_ pattern: String, in text: String) -> Bool {
    RegexCache.containsMatch(pattern, in: text, caseInsensitive: true)
  }

  // "Schedule a meeting" need not say "event". Require the complete command,
  // including a bounded title, so removing the verb cannot lose another request.
  private static func scheduledMeetingTitle(_ text: String) -> String? {
    for pattern in meetingRequests {
      if let match = RegexCache.firstMatch(pattern, in: text, caseInsensitive: true),
        let title = Range(match.range(at: 1), in: text)
      {
        return String(text[title])
      }
    }
    return nil
  }

  private static let twelveHourClock = #"\b(?:0?[1-9]|1[0-2])(?::[0-5]\d)?\s*[ap]m\b"#
  private static let relativeClock =
    #"(?:\d+|[零一二两三四五六七八九十]{1,3}|半)\s*(?:个)?(?:分钟|小时|钟头)\s*(?:以后|之后|后)"#
    + #"|\b(?:in|after)\s+(?:\d+|a|an|one|two|three|four|five|six|ten|fifteen|twenty|thirty|forty|forty-five|half\s+an?)\s*(?:minutes?|mins?|hours?|hrs?)\b"#
    + #"|\b(?:\d+|a|an|one|two|three|four|five|six|ten|fifteen|twenty|thirty|forty|forty-five)\s*(?:minutes?|mins?|hours?|hrs?)\s+(?:later|from\s+now)\b"#
  private static let clock =
    twelveHourClock + #"|(?:[01]?\d|2[0-3])[:：][0-5]\d"#
    + #"|(?:今早|明早|今晚|明晚|早上|上午|下午|晚上|中午|凌晨|到|至)\s*(?:[零一二两三四五六七八九十]{1,3}|\d{1,2})\s*点(?:钟|半|[一三]刻|\s*[零一二两三四五六七八九十\d]{1,3}\s*分?)?"#
    + "|" + relativeClock
  // Both endpoints inherit the same explicit day part. Leave ambiguous noon,
  // midnight and conflicting 24-hour notation to the agent.
  private static let meetingClock =
    #"\s*(?:[一二两三四五六七八九]|十一?|0?[1-9]|1[01])\s*点"#
    + #"(?:钟|半|[一三]刻|\s*[0-5]?\d\s*分?|(?:零?[一二三四五六七八九]|[二三四五]?十[一二三四五六七八九]?)分)?"#
  private static let meetingRequests = [
    #"^(?:今天|明天|后天)\s*(?:上午|早上|下午|晚上)"# + meetingClock + #"\s*(?:到|至)"#
      + meetingClock + #"\s*[，,]?\s*请?(?:帮我)?安排(?:一?[个场])?\s*"#
      + #"((?:团队|部门|全员|小组|项目|产品|设计|研发)?(?:例行|同步|评审|启动|复盘)?会议?)[。！!]?$"#,
    #"^(?:please\s+)?schedule\s+(?:a\s+)?((?:(?:team|project|planning|design|review)\s+)?(?:meeting|workshop|sync|standup))"#
      + #"\s+(?:today|tomorrow)\s+from\s+"# + twelveHourClock + #"\s+to\s+"#
      + twelveHourClock + #"[.!]?$"#,
  ]
  private static let unresolvedTime =
    #"\d+\s*[:：]\s*\d+|\d+\s*(?:am|pm|点|分|时|号|日|月|年)|\d+[/.-]\d+|[零一二两三四五六七八九十]\s*[年月日号点分时]|今早|明早|今晚|明晚|早上|上午|下午|晚上|中午|凌晨|过会|稍后|左右|大约|下个|明年|明日|时间|时区"#
    + #"|\b(?:around|about|ish|later|sometime|morning|afternoon|evening|night|next|UTC|GMT|[ECMP][DS]T)\b"#
  private static let ambiguousRequest =
    #"[;；\n“”「」"]|不对|不必|不要|不用|不是|别|说错|如果|否则|或者|还是|其实|每|重复|另[外一]|顺便|倒计时|邀请|(?:他|她|别人)说|\b(?:actually|instead|if|unless|otherwise|don['’]t|do not|not|never|also|or|said|asked|told|repeat|every|timer)\b"#
  private static let unfinishedTitle =
    #"[，,](?!\s*(?:然后|接着))|[。；;]|提醒|闹钟|事件|日程|[上下这本](?:周|月|星期|礼拜)|^(?:这个|那个|它|的)$"#
    + #"|(?:^|\s)(?:it|that|this|to|for|at)$|\b(?:remind|reminder|alarm|event|this (?:week|month)|and(?!\s+then\b))\b"#
}
