import Foundation

/// Calendar compares uninterrupted time on one day. The largest opening can be
/// much shorter than the total time left, especially between overlapping calls.
package struct CalendarOpenings {
  package let first: DateInterval?
  package let longest: DateInterval?
  /// The first busy interval still in progress or ahead, including outside planning hours.
  package let nextCommitment: DateInterval?
  package let close: Date

  package init?(day: Date, busy: [DateInterval], now: Date, calendar: Calendar) {
    guard let bounds = calendar.dateInterval(of: .day, for: day), bounds.end > now,
      let close = calendar.date(
        bySettingHour: DaySchedule.closeHour, minute: 0, second: 0, of: bounds.start)
    else { return nil }
    self.close = close
    let remaining = busy.filter {
      $0.duration > 0 && $0.start < bounds.end && $0.end > max(now, bounds.start)
    }
    nextCommitment = remaining.min { a, b in
      a.start == b.start ? a.end > b.end : a.start < b.start
    }
    let gaps = DaySchedule.freeGaps(
      busy: remaining, day: day, now: now, minimum: 1, calendar: calendar)
    first = gaps.first
    longest = gaps.max { a, b in
      a.duration == b.duration ? a.start > b.start : a.duration < b.duration
    }
  }
}
