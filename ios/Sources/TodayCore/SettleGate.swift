import Foundation

/// Settle applies to today and future days, scoped to each day. A past day shows what happened on it (`DayHistory`)
/// and never offers Settle, lists Settled items or hides a row because of a Settle choice.
public enum SettleGate {
  /// Whether Settle (the action, the Settled section and hiding settled rows) applies to `day` at `now`.
  public static func applies(to day: Date, now: Date, calendar: Calendar) -> Bool {
    calendar.startOfDay(for: day) >= calendar.startOfDay(for: now)
  }
}
