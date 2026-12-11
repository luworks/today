import Foundation

/// A rolling hour, clipped at midnight because the caller owns only one day's events.
/// A settled meeting may lose its name in the UI, but its time still belongs here.
package struct HourOutlook: Equatable {
  package let isBusy: Bool
  package let boundary: Date
  package let minutes: Int
  package let nextMeeting: Date?

  package init(now: Date, dayEnd: Date, busy: [DateInterval]) {
    let limit = min(now.addingTimeInterval(3600), max(now, dayEnd))
    var through = now
    var next: Date?
    for span in busy.sorted(by: { $0.start < $1.start })
    where span.duration > 0 && span.end > now && span.start < dayEnd {
      if span.start > through {
        next = span.start
        break
      }
      through = max(through, span.end)
    }
    isBusy = through > now
    nextMeeting = next
    boundary = isBusy ? min(dayEnd, through) : min(limit, next ?? limit)
    // Never offer an extra minute to work or understate how long the calendar is occupied.
    minutes = Int((boundary.timeIntervalSince(now) / 60).rounded(isBusy ? .up : .down))
  }
}

/// The clock runs while the sheet is open. Anchor a trial only on the user's tap.
/// An end-of-day choice follows the local day boundary, including on DST weekends.
package struct WorkPause: Equatable {
  package let until: Date
  package let minutes: Int?

  package init?(opening: DateInterval, minutes: Int) {
    guard minutes > 0 else { return nil }
    self.minutes = minutes
    until = opening.start.addingTimeInterval(Double(minutes) * 60)
  }

  package init?(through day: Date, calendar: Calendar) {
    guard let end = calendar.dateInterval(of: .day, for: day)?.end else { return nil }
    until = end
    minutes = nil
  }

  package func active(at now: Date) -> WorkPause? { now < until ? self : nil }
}

/// Delay the first possible start by wall-clock time. A meeting during the delay
/// already consumes those minutes. Never deduct the overlap twice or move a deadline.
package struct TimeTrial {
  package let plan: TimePreview
  package let resume: Date?
  package let previousStarts: [Int: Date]
  package let nextOpening: DateInterval?
  package let displaced: Set<Int>
  package let delayed: [Int: Date]
  package let gained: Set<Int>

  package init(
    reminders: [GapFit.Reminder], gaps: [DateInterval], range: DateInterval, now: Date,
    calendar: Calendar, selected: Int?, first: Int?, pause: WorkPause?
  ) {
    // Compare taking on extra work with the original deadlines. When trying a break,
    // hold that work and its priority fixed so only the cost of the break is shown.
    let resume = pause?.active(at: now)?.until
    let baseline = TimePreview(
      reminders: reminders, gaps: gaps, range: range, now: now, calendar: calendar,
      selected: resume == nil ? nil : selected, first: resume == nil ? nil : first)
    self.resume = resume
    guard resume != nil || first != nil || selected != nil else {
      plan = baseline
      previousStarts = [:]
      nextOpening = gaps.first
      displaced = []
      delayed = [:]
      gained = []
      return
    }
    let available = gaps.compactMap { gap -> DateInterval? in
      guard let resume else { return gap }
      guard let start = GapFit.start(of: gap, now: resume, calendar: calendar),
        gap.end.timeIntervalSince(start) >= 60
      else { return nil }
      return DateInterval(start: start, end: gap.end)
    }
    let proposed = TimePreview(
      reminders: reminders, gaps: available, range: range, now: now, calendar: calendar,
      selected: selected, first: first)
    let before = Dictionary(
      uniqueKeysWithValues: baseline.slots.map { ($0.index, $0.interval.start) })
    let after = Dictionary(
      uniqueKeysWithValues: proposed.slots.map { ($0.index, $0.interval.start) })
    plan = proposed
    nextOpening = available.first
    previousStarts = before
    displaced = Set(before.keys).subtracting(after.keys)
    gained = Set(after.keys).subtracting(before.keys)
    delayed = before.filter { index, start in
      guard let new = after[index] else { return false }
      return new > start
    }
  }
}

/// An upper bound, using only the planning day. If an estimate cannot fit even on an
/// empty tomorrow, it competes for today's openings. Do not imply tomorrow is free.
package struct TomorrowWindow {
  package let day: DateInterval
  private let opening: DateInterval

  package init?(now: Date, calendar: Calendar) {
    guard let tomorrow = calendar.dateInterval(of: .day, for: now)?.end,
      let day = calendar.dateInterval(of: .day, for: tomorrow),
      let opening = DaySchedule.freeGaps(
        busy: [], day: tomorrow, now: now, minimum: 1, calendar: calendar
      ).first
    else { return nil }
    self.day = day
    self.opening = opening
  }

  package func needsEarlierOpening(_ item: GapFit.Reminder) -> Bool {
    guard !item.repeats, let minutes = item.statedMinutes, let due = item.due,
      due >= day.start, due < day.end, item.dueHasTime
    else { return false }
    return min(opening.end, due).timeIntervalSince(opening.start) < Double(minutes) * 60
  }
}
