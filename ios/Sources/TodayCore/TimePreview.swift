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
  /// A second feasible sequence, as late as possible in the same order. It can span openings.
  package let startBy: [Int: Date]

  /// An impossible estimate should not obscure a start that could still save other work.
  /// If a different order could change the choice, let the person resolve it first.
  package func pressingStart(at now: Date) -> Slot? {
    guard let slot = slots.first, let latest = startBy[slot.index],
      latest >= now, latest.timeIntervalSince(now) <= 3600,
      !unplaced.contains(where: { $0.reason == .competingWork })
    else { return nil }
    return slot
  }

  private struct Work {
    let index: Int
    let deadline: Date
    let minutes: Int
    var seconds: TimeInterval { Double(minutes) * 60 }
  }

  private struct Opening {
    let span: DateInterval
    var scheduled: [Work] = []
    var used: TimeInterval = 0
    var cursor: Date { span.start.addingTimeInterval(used) }

    func room(until deadline: Date) -> Int {
      max(0, Int(min(deadline, span.end).timeIntervalSince(cursor) / 60))
    }

    mutating func append(_ item: Work) {
      used += item.seconds
      scheduled.append(item)
    }

    func emit(into slots: inout [Slot]) {
      var next = span.start
      for item in scheduled {
        let interval = DateInterval(start: next, duration: item.seconds)
        slots.append(Slot(index: item.index, interval: interval))
        next = interval.end
      }
    }
  }

  /// Walk the same sequence backwards across all openings. A later task with room
  /// tomorrow must not make tonight look urgent. Never split work across a boundary.
  /// The forward plan guarantees a fit at least as early as each original slot.
  private static func latestStarts(in openings: [Opening]) -> [Int: Date] {
    var result: [Int: Date] = [:]
    var cursor = openings.count
    var end = Date.distantFuture
    for opening in openings.reversed() {
      for item in opening.scheduled.reversed() {
        while cursor > 0 {
          let gap = openings[cursor - 1].span
          let limit = min(end, gap.end, item.deadline)
          let minutes = Int(limit.timeIntervalSince(gap.start) / 60)
          if minutes >= item.minutes {
            end = gap.start.addingTimeInterval(Double(minutes - item.minutes) * 60)
            result[item.index] = end
            break
          }
          cursor -= 1
        }
      }
    }
    return result
  }

  /// If a short suggestion blocks the only long opening, try one relocation.
  /// Only the last item in an opening may move, and only if both deadlines still hold.
  /// The search budget caps extra work across the entire preview on a crowded calendar.
  private static func makeRoom(
    for item: Work, in openings: inout [Opening], first: Int?, budget: inout Int
  ) -> Bool {
    guard openings.count > 1, budget > 0 else { return false }
    for source in openings.indices {
      let from = openings[source]
      guard let last = from.scheduled.last, last.index != first,
        from.cursor.addingTimeInterval(item.seconds - last.seconds)
          <= min(item.deadline, from.span.end)
      else { continue }
      for destination in openings.indices where source != destination {
        guard budget > 0 else { return false }
        budget -= 1
        guard openings[destination].room(until: last.deadline) >= last.minutes else { continue }
        openings[source].scheduled.removeLast()
        openings[source].used -= last.seconds
        openings[source].append(item)
        openings[destination].append(last)
        return true
      }
    }
    return false
  }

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
    var work: [Work] = []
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
      work.append(Work(index: index, deadline: deadline, minutes: minutes))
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
    var openings = remaining.map { Opening(span: $0) }
    var budget = 64 * openings.count
    var unplaced: [Shortfall] = []
    for item in work {
      var longest = 0
      var chosen: Int?
      for i in openings.indices {
        guard openings[i].cursor < item.deadline else { break }
        let room = openings[i].room(until: item.deadline)
        longest = max(longest, room)
        if room >= item.minutes {
          chosen = i
          break
        }
      }
      guard let chosen else {
        let fitsAlone = remaining.contains { gap in
          min(gap.end, item.deadline).timeIntervalSince(gap.start) >= Double(item.minutes) * 60
        }
        if fitsAlone, Self.makeRoom(for: item, in: &openings, first: first, budget: &budget) {
          continue
        }
        let reason: Shortfall.Reason =
          item.deadline <= now
          ? .elapsed : (fitsAlone ? .competingWork : .noOpening)
        unplaced.append(Shortfall(index: item.index, longestMinutes: longest, reason: reason))
        continue
      }
      openings[chosen].append(item)
    }
    var slots: [Slot] = []
    for opening in openings { opening.emit(into: &slots) }
    self.slots = slots
    self.startBy = Self.latestStarts(in: openings)
    self.unplaced = unplaced
    self.unknown = unknown
  }
}
