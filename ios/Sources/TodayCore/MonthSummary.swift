import Foundation

/// A UI-independent snapshot of an entry already selected for the calendar.
public struct MonthSummaryEntry: Sendable {
  public let start: Date
  public let end: Date
  public let isAllDay: Bool
  public let title: String
  public let isAlarm: Bool
  public let tintIndex: Int

  public init(
    start: Date, end: Date, isAllDay: Bool, title: String, isAlarm: Bool, tintIndex: Int
  ) {
    self.start = start
    self.end = end
    self.isAllDay = isAllDay
    self.title = title
    self.isAlarm = isAlarm
    self.tintIndex = tintIndex
  }
}

/// Counts and marker colors for one requested calendar day.
public struct MonthDaySummary: Sendable, Equatable {
  public let day: Date
  /// Includes reminders as well as events, but excludes alarms.
  public let eventCount: Int
  public let alarmCount: Int
  public let tintIndices: [Int]
}

public enum MonthSummary {
  /// Returns one summary per requested day, in the same order, including empty days.
  /// Days and entry boundaries are interpreted in the supplied calendar and time zone.
  public static func summarize(
    days: [Date], entries: [MonthSummaryEntry], calendar: Calendar
  ) -> [MonthDaySummary] {
    guard !days.isEmpty else { return [] }
    var intervals: [DateInterval?] = []
    intervals.reserveCapacity(days.count)
    var dayIndices: [Date: [Int]] = Dictionary(minimumCapacity: days.count)
    var minStart: Date?
    var maxEnd: Date?
    for (index, day) in days.enumerated() {
      let interval = calendar.dateInterval(of: .day, for: day)
      intervals.append(interval)
      if let interval {
        dayIndices[interval.start, default: []].append(index)
        if minStart.map({ interval.start < $0 }) ?? true { minStart = interval.start }
        if maxEnd.map({ interval.end > $0 }) ?? true { maxEnd = interval.end }
      }
    }
    var buckets = [[(offset: Int, entry: MonthSummaryEntry)]](repeating: [], count: days.count)
    if let minStart, let maxEnd {
      for (offset, entry) in entries.enumerated() {
        if entry.start == entry.end {
          guard entry.start >= minStart && entry.start < maxEnd else { continue }
          let dayStart = calendar.startOfDay(for: entry.start)
          if let indices = dayIndices[dayStart] {
            for idx in indices {
              if let iv = intervals[idx], entry.start >= iv.start && entry.start < iv.end {
                buckets[idx].append((offset, entry))
              }
            }
          }
        } else if entry.start < entry.end {
          guard entry.start < maxEnd && entry.end > minStart else { continue }
          let clampedStart = max(entry.start, minStart)
          let clampedEnd = min(entry.end, maxEnd)
          var day = calendar.startOfDay(for: clampedStart)
          while day < clampedEnd {
            if let indices = dayIndices[day] {
              for idx in indices {
                if let iv = intervals[idx], entry.start < iv.end && entry.end > iv.start {
                  buckets[idx].append((offset, entry))
                }
              }
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day), next > day else {
              break
            }
            day = next
          }
        } else if entry.start < maxEnd && entry.end > minStart {
          let dayStart = calendar.startOfDay(for: entry.end)
          if let indices = dayIndices[dayStart] {
            for idx in indices {
              if let iv = intervals[idx], entry.start < iv.end && entry.end > iv.start {
                buckets[idx].append((offset, entry))
              }
            }
          }
        }
      }
    }
    return days.indices.map { index in
      let day = days[index]
      let interval = intervals[index]
      var matched = buckets[index]
      matched.sort { lhs, rhs in
        func sortKey(_ entry: MonthSummaryEntry) -> (Bool, Date) {
          guard let interval else { return (entry.isAllDay, entry.start) }
          let allDay =
            entry.isAllDay || (entry.start <= interval.start && entry.end >= interval.end)
          return (allDay, entry.isAllDay ? interval.start : max(entry.start, interval.start))
        }
        let a = sortKey(lhs.entry)
        let b = sortKey(rhs.entry)
        if a.0 != b.0 { return a.0 }
        if a.1 != b.1 { return a.1 < b.1 }
        if lhs.entry.title != rhs.entry.title { return lhs.entry.title < rhs.entry.title }
        return lhs.offset < rhs.offset
      }
      var eventCount = 0
      var alarmCount = 0
      var eventTints: [Int] = []
      var alarmTints: [Int] = []
      for item in matched {
        if item.entry.isAlarm {
          alarmCount += 1
          if alarmTints.count < 3 { alarmTints.append(item.entry.tintIndex) }
        } else {
          eventCount += 1
          if eventTints.count < 3 { eventTints.append(item.entry.tintIndex) }
        }
      }
      var tintIndices = eventTints
      if tintIndices.count < 3 {
        tintIndices.append(contentsOf: alarmTints.prefix(3 - tintIndices.count))
      }
      return MonthDaySummary(
        day: day, eventCount: eventCount, alarmCount: alarmCount, tintIndices: tintIndices)
    }
  }
}
