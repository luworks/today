#if os(iOS)
  import Foundation
  import One
  import TodayCore
  import TodayShared
  import os

  private enum PlannerShortTimeCache {
    private struct Key: Hashable, Sendable {
      let localeID: String
      let calendarID: Calendar.Identifier
      let timeZoneID: String
    }

    private struct State: @unchecked Sendable {
      var formatters: [Key: DateFormatter] = [:]
    }

    private static let cache = OSAllocatedUnfairLock(initialState: State())

    static func string(from date: Date, runtime: PlannerRuntime) -> String {
      let key = Key(
        localeID: runtime.locale.identifier, calendarID: runtime.calendar.identifier,
        timeZoneID: runtime.calendar.timeZone.identifier)
      return cache.withLock { state in
        let formatter: DateFormatter
        if let cached = state.formatters[key] {
          formatter = cached
        } else {
          if state.formatters.count >= 16 { state.formatters.removeAll(keepingCapacity: true) }
          let created = DateFormatter()
          created.locale = runtime.locale
          created.calendar = runtime.calendar
          created.timeZone = runtime.calendar.timeZone
          created.dateStyle = .none
          created.timeStyle = .short
          state.formatters[key] = created
          formatter = created
        }
        return formatter.string(from: date)
      }
    }
  }

  @MainActor
  package func plannerIsOverdue(_ task: OneTask, now: Date, calendar: Calendar) -> Bool {
    !task.isDone && task.due.map { $0 < calendar.startOfDay(for: now) } == true
  }

  @MainActor
  package func plannerMove(_ task: OneTask, tomorrow: Bool, now: Date, calendar cal: Calendar)
    -> Date?
  {
    // The reminder keeps its time of day; a date-only reminder stays date-only (midnight), like Apple Reminders.
    let day = cal.date(byAdding: .day, value: tomorrow ? 1 : 0, to: now) ?? now
    let time = task.due.map { cal.dateComponents([.hour, .minute], from: $0) }
    return cal.date(
      bySettingHour: time?.hour ?? 0, minute: time?.minute ?? 0, second: 0, of: day)
  }

  @MainActor
  package func plannerDueHasTime(_ task: OneTask, calendar: Calendar) -> Bool {
    guard let due = task.due else { return false }
    return calendar.dateComponents([.hour, .minute], from: due)
      != DateComponents(hour: 0, minute: 0)
  }

  extension Date {
    package func plannerFormatted(_ style: Date.FormatStyle, runtime: PlannerRuntime) -> String {
      var format = style
      format.locale = runtime.locale
      format.calendar = runtime.calendar
      format.timeZone = runtime.calendar.timeZone
      return formatted(format)
    }

    package func plannerFormatted(
      date: Date.FormatStyle.DateStyle, time: Date.FormatStyle.TimeStyle,
      runtime: PlannerRuntime
    ) -> String {
      if date == .omitted, time == .shortened {
        return PlannerShortTimeCache.string(from: self, runtime: runtime)
      }
      return plannerFormatted(Date.FormatStyle(date: date, time: time), runtime: runtime)
    }
  }

  /// Preserve event VoiceOver wording while making interval formatting session-relative.
  package func plannerEventSpeech(
    title: String, start: Date, end: Date, isAllDay: Bool,
    location: String = "", calendar: String = "", runtime: PlannerRuntime
  ) -> String {
    var parts = [title]
    if isAllDay {
      parts.append("all-day")
    } else {
      let startText = PlannerShortTimeCache.string(from: start, runtime: runtime)
      let clampedEnd = max(end, start)
      if clampedEnd == start {
        parts.append(startText)
      } else {
        let endText = PlannerShortTimeCache.string(from: clampedEnd, runtime: runtime)
        parts.append("\(startText) to \(endText)")
      }
    }
    if !location.isEmpty { parts.append("Location: " + location) }
    if !calendar.isEmpty { parts.append("Calendar: " + calendar) }
    return parts.joined(separator: ", ")
  }

  @MainActor
  package func plannerEntrySpeech(_ entry: CalEntry, runtime: PlannerRuntime) -> String {
    let time = entry.start.plannerFormatted(date: .omitted, time: .shortened, runtime: runtime)
    if entry.isAlarm { return "Alarm \(entry.title) at \(time)" }
    if entry.isTask { return "\(entry.title), \(time)" }
    return plannerEventSpeech(
      title: entry.title, start: entry.start, end: entry.end, isAllDay: entry.isAllDay,
      location: entry.location, calendar: entry.calendarTitle, runtime: runtime)
  }

  /// The existing two-fact subtitle policy with explicit relative-day and date-formatting context.
  package func plannerRowSubtitle(_ input: RowSubtitle.Input, day: Date, runtime: PlannerRuntime)
    -> String?
  {
    let calendar = runtime.calendar
    var facts: [String] = []
    if let due = input.due {
      if !calendar.isDate(due, inSameDayAs: day) {
        facts.append("Due " + plannerDayLabel(due, runtime: runtime))
      } else if input.dueHasTime,
        input.shownTime.map({ calendar.isDate($0, equalTo: due, toGranularity: .minute) }) != true
      {
        facts.append(
          "Due " + due.plannerFormatted(date: .omitted, time: .shortened, runtime: runtime))
      }
    }
    if input.repeats { facts.append("↻") }
    if input.stepsTotal > 0 { facts.append("\(input.stepsDone)/\(input.stepsTotal)") }
    if !RowSubtitle.isDefaultList(input.listName) { facts.append(ListName.display(input.listName)) }
    return facts.isEmpty ? nil : facts.prefix(RowSubtitle.maxFacts).joined(separator: " · ")
  }

  extension OneTask {
    @MainActor package func timeEstimate(calendar: Calendar) -> GapFit.Reminder {
      GapFit.Reminder(
        minutes: durationMinutes, due: due,
        dueHasTime: plannerDueHasTime(self, calendar: calendar),
        repeats: repeatRule != nil, flagged: flagged)
    }
  }
#endif
