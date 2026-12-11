import Foundation

/// One possible allocation of continuous calendar openings. Indices belong to this input only.
/// Nothing here is persisted or turned into a reminder date.
package struct TimePreview {
  package enum Scope {
    /// One-off deadlines inside the calendar horizon, plus an explicitly selected reminder.
    case deadlines
    /// Every currently open reminder in a user-selected list, including undated work and the
    /// current occurrence of a repeat. Never expand future occurrences or change the series.
    case openList
  }

  package struct Slot: Equatable {
    package let index: Int
    package let interval: DateInterval
  }

  package struct Shortfall: Equatable {
    package let index: Int
    package enum Reason: Equatable { case elapsed, noOpening, competingWork }
    package let longestMinutes: Int
    package let reason: Reason
  }

  package let slots: [Slot]
  package let unplaced: [Shortfall]
  package let unknown: [Int]
  package let freeMinutes: Int

  package static func range(from day: Date, days: Int, now: Date, calendar: Calendar)
    -> DateInterval?
  {
    let start = calendar.startOfDay(for: max(day, now))
    guard days > 0, let end = calendar.date(byAdding: .day, value: days, to: start) else {
      return nil
    }
    return DateInterval(start: start, end: end)
  }

  /// The day view can supply already computed openings. Larger ranges use the same day rule.
  package static func gaps(
    in range: DateInterval, busy: [DateInterval], now: Date, calendar: Calendar
  ) -> [DateInterval] {
    var day = range.start
    var result: [DateInterval] = []
    while day < range.end {
      guard let next = calendar.date(byAdding: .day, value: 1, to: day), next > day else { break }
      result += DaySchedule.freeGaps(
        busy: busy.filter { $0.start < next && $0.end > day }, day: day, now: now,
        minimum: 1, calendar: calendar)
      day = next
    }
    return result
  }

  /// Start with the earliest deadline. Within one deadline, protect flagged and longer work.
  /// An explicit "Try first" changes only this simulation.
  package init(
    reminders: [GapFit.Reminder], gaps: [DateInterval], range: DateInterval,
    now: Date, calendar: Calendar, selected: Int? = nil, first: Int? = nil,
    scope: Scope = .deadlines
  ) {
    var work: [(index: Int, deadline: Date, minutes: Int)] = []
    var unknown: [Int] = []
    for (index, reminder) in reminders.enumerated() {
      if scope == .deadlines && reminder.repeats { continue }
      let deadline: Date
      if let due = reminder.due {
        guard scope == .openList || index == selected || (due >= range.start && due < range.end)
        else { continue }
        if reminder.dueHasTime {
          deadline = due
        } else {
          guard let end = calendar.dateInterval(of: .day, for: due)?.end else { continue }
          deadline = end
        }
      } else if scope == .openList {
        deadline = .distantFuture
      } else if index == selected {
        deadline = range.end
      } else {
        continue
      }
      guard let minutes = reminder.statedMinutes else {
        unknown.append(index)
        continue
      }
      work.append((index, deadline, minutes))
    }
    work.sort { a, b in
      if a.index != b.index && (a.index == first || b.index == first) { return a.index == first }
      if a.deadline != b.deadline { return a.deadline < b.deadline }
      if reminders[a.index].flagged != reminders[b.index].flagged {
        return reminders[a.index].flagged
      }
      if a.minutes != b.minutes { return a.minutes > b.minutes }
      return a.index < b.index
    }

    var remaining: [DateInterval] = []
    var cursor = max(now, range.start)
    for gap in gaps.sorted(by: { $0.start < $1.start }) {
      let end = min(gap.end, range.end)
      guard let start = GapFit.start(of: gap, now: cursor, calendar: calendar), start < end else {
        continue
      }
      remaining.append(DateInterval(start: start, end: end))
      cursor = end
    }
    freeMinutes = remaining.reduce(0) { $0 + Int($1.duration / 60) }
    let original = remaining
    var slots: [Slot] = []
    var unplaced: [Shortfall] = []
    for item in work {
      var longest = 0
      var chosen: Int?
      for i in remaining.indices {
        let gap = remaining[i]
        guard gap.start < item.deadline else { break }
        let room = Int(min(item.deadline, gap.end).timeIntervalSince(gap.start) / 60)
        longest = max(longest, room)
        if room >= item.minutes {
          chosen = i
          break
        }
      }
      guard let chosen else {
        let fitsAlone = original.contains { gap in
          min(gap.end, item.deadline).timeIntervalSince(gap.start) >= Double(item.minutes) * 60
        }
        let reason: Shortfall.Reason =
          item.deadline <= now
          ? .elapsed : (fitsAlone ? .competingWork : .noOpening)
        unplaced.append(Shortfall(index: item.index, longestMinutes: longest, reason: reason))
        continue
      }
      let gap = remaining[chosen]
      let slot = DateInterval(start: gap.start, duration: Double(item.minutes) * 60)
      slots.append(Slot(index: item.index, interval: slot))
      remaining[chosen] = DateInterval(start: slot.end, end: gap.end)
    }
    self.slots = slots.sorted { $0.interval.start < $1.interval.start }
    self.unplaced = unplaced
    self.unknown = unknown
  }
}
