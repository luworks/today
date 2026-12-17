import Foundation

/// A time belongs to the explicit reminder that introduces it. Only merge untimed
/// continuations into that title. Never pass two clock expressions to one date parser.
enum ReminderSequence {
  private static let clock =
    #"(?:[零一二两三四五六七八九十\d]{1,3}\s*点(?:钟|半|\s*[零一二两三四五六七八九十\d]{1,3}\s*分?)?|\d{1,2}[:：]\d{2}\s*(?:am|pm)?|\b\d{1,2}\s*(?:am|pm)\b)"#
  private static let edge = CharacterSet.whitespaces.union(CharacterSet(charactersIn: ",，。."))

  static func plan(_ text: String, now: Date, calendar: Calendar) -> [Capture]? {
    var joins = RegexCache.matches(ChatRouting.sequenceJoin, in: text, caseInsensitive: true)
    // Dictation can leave only a comma between two complete reminder commands.
    // A bare second clock ("9点") might refer to either half of the day.
    if joins.isEmpty, text.contains("，") || text.contains(","),
      OneOffReminderRequest.reminderVerbs(text) > 1
    {
      joins = RegexCache.matches(
        #"[,，](?=\s*(?:今天|明天|后天)?(?:早上|上午|下午|晚上|中午|凌晨|今早|今晚|明早|明晚))"#,
        in: text, caseInsensitive: false)
    }
    guard !joins.isEmpty, joins.count < 8,
      !Editing.hasEditCue(text), !AgentRouting.userAskedToMove(text),
      !ChatRouting.hasMaterialCorrection(text),
      !OneOffReminderRequest.isQuestion(text),
      !RegexCache.containsMatch(
        #"[;；\n?!！？“”「」"]|不对|说错|不要|不用|别再|如果|否则|另外|顺便|帮我查|帮我看|其实|还是算|(?:他|她|别人)说|\b(?:actually|instead|if|unless|otherwise|don['’]t|do not|also|what|where|how|when|said|asked)\b"#,
        in: text, caseInsensitive: true)
    else { return nil }

    var parts: [String] = []
    var start = text.startIndex
    for join in joins {
      guard let range = Range(join.range, in: text) else { return nil }
      parts.append(text[start..<range.lowerBound].trimmingCharacters(in: edge))
      start = range.upperBound
    }
    parts.append(text[start...].trimmingCharacters(in: edge))
    guard parts.allSatisfy({ !$0.isEmpty }) else { return nil }

    var result: [Capture] = []
    let midnight = calendar.startOfDay(for: now)
    for (index, part) in parts.enumerated() {
      let reminders = OneOffReminderRequest.reminderVerbs(part)
      if reminders == 0 {
        guard let previous = result.indices.last, index > 0,
          let range = Range(joins[index - 1].range, in: text),
          text[range] != ",", text[range] != "，",
          isTitle(part, midnight: midnight, calendar: calendar)
        else { return nil }
        let connector = String(text[range])
        let chinese = connector.first?.isASCII == false
        let lead = chinese ? "，" : " "
        let spacer = chinese && part.first?.isASCII == false ? "" : " "
        result[previous].title += lead + connector + spacer + part
        continue
      }
      // Resolve later clocks from midnight. Otherwise a bare time already past today
      // automatically advances to tomorrow and is indistinguishable from a named day.
      let reference = result.isEmpty ? now : midnight
      guard reminders == 1, RegexCache.numberOfMatches(clock, in: part, caseInsensitive: true) == 1,
        !CaptureParser.hasRelativeTime(part),
        !RegexCache.containsMatch(
          #"\d+[日号月]|\d+[/.-]\d+|下月|下个|明年|下星期|下周|\bnext\b"#, in: part, caseInsensitive: true),
        var item = OneOffReminderRequest.single(
          part, intent: ChatRouting.intent(part), now: reference, calendar: calendar),
        let hour = item.hour, item.durationMinutes == nil,
        isTitle(item.title, midnight: midnight, calendar: calendar)
      else { return nil }
      if !item.hasDay, let previous = result.last, let previousHour = previous.hour {
        // Only carry the previous day forward when the second clock is later that day.
        guard hour * 60 + item.minute > previousHour * 60 + previous.minute else { return nil }
        item.day = previous.day
        item.hasDay = previous.hasDay
      }
      guard let time = item.clockTime(calendar: calendar),
        calendar.isDate(time, inSameDayAs: item.day),
        calendar.component(.hour, from: time) == hour,
        calendar.component(.minute, from: time) == item.minute,
        !result.contains(where: { OneOffReminderRequest.matches($0, item) })
      else { return nil }
      result.append(item)
    }
    return result
  }

  private static func isTitle(_ text: String, midnight: Date, calendar: Calendar) -> Bool {
    guard text.contains(where: { $0.isLetter }),
      !Dialogue.startsNewItem(text), !Dialogue.isDismissal(text),
      !ChatRouting.requestsAlarm(text), !ChatRouting.isQuestion(text),
      !ChatRouting.hasMultipleActions(text), !OverdueTidy.isRequest(text),
      !RegexCache.containsMatch(
        #"[，,。0-9０-９]|第二天|次日|过会|稍后|下个|明年|明日|以后|之后|多久|几点|闹钟|计时|倒数|闹铃|叫我|起床|叫醒|帮我|给我|告诉我|查询|查一下|查查|撤销|标记|改为|提醒|别|安排|日程|待办|任务|会议|开会|创建|重复|每|或者|还是"#,
        in: text),
      !RegexCache.containsMatch(
        #"\b(?:wake|undo|mark|repeat|skip|snooze|countdown|could you|can you|please|at|by|on|before|after|next|later|every|show|tell|find|list|remind|create|add|schedule|set|alarm|timer|meeting|appointment|event|calendar|or)\b"#,
        in: text, caseInsensitive: true)
    else { return false }
    let remainder = CaptureParser.parse(text, now: midnight, calendar: calendar)
    return !remainder.hasDay && remainder.hour == nil && remainder.repeatRule == nil
      && remainder.durationMinutes == nil && CaptureTimeWindow.detect(in: text) == nil
  }
}
