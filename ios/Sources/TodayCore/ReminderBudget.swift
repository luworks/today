import Foundation

/// A block the person offers for list work. It says nothing about calendar availability.
/// The end stays fixed across completions, edits, trying another order and returning from a break.
package struct ReminderBudget: Equatable {
  package let minutes: Int
  package let interval: DateInterval

  package init(minutes: Int, now: Date, calendar: Calendar) {
    let minute = calendar.dateInterval(of: .minute, for: now)
    let start = minute.map { $0.start < now ? $0.end : now } ?? now
    self.minutes = minutes
    interval = DateInterval(start: start, duration: Double(max(0, minutes)) * 60)
  }

  package func preview(
    _ reminders: [GapFit.Reminder], now: Date, calendar: Calendar, first: Int? = nil
  ) -> (plan: TimePreview, displaced: Set<Int>) {
    func allocate(first: Int?) -> TimePreview {
      TimePreview(
        reminders: reminders, gaps: [interval], range: interval, now: now, calendar: calendar,
        first: first, scope: .openList)
    }
    let plan = allocate(first: first)
    guard first != nil else { return (plan, []) }
    let original = allocate(first: nil)
    let before = Set(original.slots.map(\.index))
    return (plan, before.subtracting(plan.slots.map(\.index)))
  }
}
