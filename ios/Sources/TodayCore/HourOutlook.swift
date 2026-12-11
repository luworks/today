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

/// Delay the first possible start by wall-clock time. A meeting during the delay
/// already consumes those minutes. Never deduct the overlap twice or move a deadline.
package struct TimeTrial {
  package let plan: TimePreview
  package let resume: Date?
  package let displaced: Set<Int>
  package let delayed: [Int: Date]
  package let gained: Set<Int>

  package init(
    reminders: [GapFit.Reminder], gaps: [DateInterval], range: DateInterval, now: Date,
    calendar: Calendar, selected: Int?, first: Int?, delay: Int
  ) {
    let baseline = TimePreview(
      reminders: reminders, gaps: gaps, range: range, now: now, calendar: calendar,
      selected: selected)
    let start = gaps.map(\.start).min().map { max(now, $0, range.start) }
    let resume = delay > 0 ? start?.addingTimeInterval(Double(delay) * 60) : nil
    self.resume = resume
    guard resume != nil || first != nil else {
      plan = baseline
      displaced = []
      delayed = [:]
      gained = []
      return
    }
    let available = gaps.compactMap { gap -> DateInterval? in
      guard let resume else { return gap }
      guard gap.end > resume else { return nil }
      return DateInterval(start: max(resume, gap.start), end: gap.end)
    }
    let proposed = TimePreview(
      reminders: reminders, gaps: available, range: range, now: now, calendar: calendar,
      selected: selected, first: first)
    let before = Dictionary(
      uniqueKeysWithValues: baseline.slots.map { ($0.index, $0.interval.start) })
    let after = Dictionary(
      uniqueKeysWithValues: proposed.slots.map { ($0.index, $0.interval.start) })
    plan = proposed
    displaced = Set(before.keys).subtracting(after.keys)
    gained = Set(after.keys).subtracting(before.keys)
    delayed = before.filter { index, start in
      guard let new = after[index] else { return false }
      return new > start
    }
  }
}
