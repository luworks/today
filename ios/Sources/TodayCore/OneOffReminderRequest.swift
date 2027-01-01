import Foundation

/// The clear one-off reminder the rules add without asking the model (FastLane's fast route).
/// Rules must establish the action and timing; anything less goes to the agent.
public enum OneOffReminderRequest {
  public static func capture(
    _ text: String, now: Date, calendar: Calendar
  ) -> Capture? {
    let items = plan(text, intent: ChatRouting.intent(text), now: now, calendar: calendar)
    return items.count == 1 ? items.first : nil
  }

  static func plan(
    _ text: String, intent: ChatRouting.Intent, now: Date, calendar: Calendar
  ) -> [Capture] {
    guard intent == .capture, !LocalPlanner.has(text, LocalPlanner.namedChange) else { return [] }
    if let sequence = ReminderSequence.plan(text, now: now, calendar: calendar) { return sequence }
    guard let item = single(text, intent: intent, now: now, calendar: calendar) else { return [] }
    return [item]
  }

  static func single(
    _ text: String, intent: ChatRouting.Intent, now: Date, calendar: Calendar
  ) -> Capture? {
    guard intent == .capture, !ChatRouting.requestsEvent(text),
      !ChatRouting.hasMultipleActions(text), !ChatRouting.hasMaterialCorrection(text),
      CaptureParser.leadingMonth(text) == nil,
      !CaptureConversation.referencesReminder(text),
      // Someone else's plans, a question about what Today can do, an event with a length, or two
      // reminders in one message are never a clear one-off reminder (agent P3 holdout findings).
      !FastLane.isReportedSpeech(text), !isQuestion(text), !hasDuration(text),
      !missingSubject(text, now: now, calendar: calendar),
      // "整理逾期" asks for the Tidy card; it is not a reminder titled "整理逾期".
      !OverdueTidy.isRequest(text),
      reminderVerbs(text) < 2,
      !RegexCache.containsMatch(
        #"\bevery\b|\brecurr|重复|每|还是|或者|\bor\b|\b(?:alarm|timer)\b|wake me|闹钟|计时器|叫醒|叫我起床"#,
        in: text, caseInsensitive: true)
    else { return nil }
    let capture = CaptureConversation.parse(text, intent: intent, now: now, calendar: calendar)
    return capture.timeWindow == nil && eligible(capture) ? capture : nil
  }

  /// A date by itself after stripping a reminder command is not a task. Apply the
  /// same test to agent proposals so a generated title can't fill in a missing subject.
  package static func missingSubject(_ text: String, now: Date, calendar: Calendar) -> Bool {
    guard
      let cue = RegexCache.firstRange(
        #"^(?:please\s+)?remind\s+me\b|(?:请|帮我)?提醒我(?:一下)?(?=[\s，。,.!！]*$)|^(?:请|帮我)?提醒我(?:一下)?"#,
        in: text, caseInsensitive: true)
    else { return false }
    let rest = (String(text[..<cue.lowerBound]) + String(text[cue.upperBound...]))
      .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
    return rest.isEmpty || Dialogue.isOnlyWhen(rest, now: now, calendar: calendar)
  }

  /// "Can you …?", "你能…吗？": a question is not permission to write (it may be answered or previewed).
  public static func isQuestion(_ text: String) -> Bool {
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if t.hasSuffix("?") || t.hasSuffix("？") { return true }
    return RegexCache.containsMatch(
      #"^(?:can|could|would|will|do|does|is|are)\s+you\b|^(?:你|您)(?:能|可以|会)|^(?:能不能|可不可以|能否)|吗[?？]?$"#,
      in: t, caseInsensitive: true)
  }

  /// A length ("for 30 minutes", "开一小时") makes it an event, not a reminder; "in an hour"/"1小时后" is a time.
  static func hasDuration(_ text: String) -> Bool {
    RegexCache.containsMatch(
      #"\bfor\s+(?:\d+|an?|one|two|three|half an?)\s*(?:min(?:ute)?s?|hours?|hrs?)\b|^\s*schedule\b|(?:\d+|半|一|两|三|四)\s*(?:个)?(?:分钟|小时|钟头)(?!\s*(?:后|以后|之后|前|以前|之前|内))"#,
      in: text, caseInsensitive: true)
  }

  /// How many reminder instructions the message holds ("提醒我…，…提醒我…" is two items).
  static func reminderVerbs(_ text: String) -> Int {
    RegexCache.numberOfMatches(#"提醒我|remind me"#, in: text, caseInsensitive: true)
  }

  public static func eligible(_ capture: Capture) -> Bool {
    guard capture.kind == .task, !capture.ringsAsAlarm, capture.repeatRule == nil,
      !capture.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      !RegexCache.containsMatch(
        #"^(?:something|anything|a reminder|reminder|remind me|new task|task|alarm|timer|it|that|this|them|提醒|提醒我|一个提醒|任务|闹钟|计时器|某事|它|这个|那个)[.!。]*$"#,
        in: capture.title, caseInsensitive: true)
    else { return false }
    return true
  }

  /// Only continuation answers reuse a prior card. A freshly submitted action is a new request.
  public static func matches(_ lhs: Capture, _ rhs: Capture) -> Bool {
    lhs.title == rhs.title && lhs.kind == rhs.kind && lhs.day == rhs.day
      && lhs.hour == rhs.hour && lhs.minute == rhs.minute && lhs.repeatRule == rhs.repeatRule
      && lhs.ringsAsAlarm == rhs.ringsAsAlarm && lhs.isWorkBlock == rhs.isWorkBlock
  }
}
