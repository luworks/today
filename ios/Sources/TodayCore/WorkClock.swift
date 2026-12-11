import Foundation

/// Only countdowns explicitly launched from an estimate participate. A timer with the
/// same label (or even the same duration) is unrelated without the in-memory link.
package struct WorkClock<ID: Hashable> {
  package let running: Set<ID>
  package let paused: [ID: RunningTimer]
  package let occupied: DateInterval?

  package init(
    timers: [RunningTimer], ringing: Set<UUID>, links: [UUID: ID], now: Date
  ) {
    var running = Set<ID>()
    var paused: [ID: RunningTimer] = [:]
    var end = now
    for timer in timers {
      guard let task = links[timer.id], !ringing.contains(timer.id),
        timer.remaining(now: now) > 0
      else { continue }
      if timer.isPaused {
        paused[task] = timer
      } else if let finish = timer.endsAt {
        running.insert(task)
        end = max(end, finish)
      }
    }
    self.running = running
    self.paused = paused.filter { !running.contains($0.key) }
    occupied = end > now ? DateInterval(start: now, end: end) : nil
  }

  /// Overlapping sessions and calendar events consume the union of their time.
  /// The original array still describes the user's actual calendar.
  package func includingWork(in busy: [DateInterval]) -> [DateInterval] {
    guard let occupied else { return busy }
    return busy + [occupied]
  }

  package func conflict(in busy: [DateInterval]) -> Date? {
    guard let occupied else { return nil }
    return busy.lazy.filter {
      $0.duration > 0 && $0.start < occupied.end && $0.end > occupied.start
    }.map { max($0.start, occupied.start) }.min()
  }
}
