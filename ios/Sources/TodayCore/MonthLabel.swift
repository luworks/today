import Foundation
import os

/// Localized month headings: "December 2026" or "Dec 2026".
public enum MonthLabel {
  public enum Length: Hashable, Sendable { case full, short }

  private struct Key: Hashable, Sendable {
    let length: Length
    let localeID: String
    let calendarID: Calendar.Identifier
    let timeZoneID: String
  }

  private struct Cache: @unchecked Sendable {
    var formatters: [Key: DateFormatter] = [:]
  }

  private static let cache = OSAllocatedUnfairLock(initialState: Cache())

  public static func text(
    now: Date, length: Length = .short, calendar: Calendar, locale: Locale
  ) -> String {
    let key = Key(
      length: length, localeID: locale.identifier, calendarID: calendar.identifier,
      timeZoneID: calendar.timeZone.identifier)
    return cache.withLock { state in
      let formatter: DateFormatter
      if let cached = state.formatters[key] {
        formatter = cached
      } else {
        if state.formatters.count >= 32 { state.formatters.removeAll(keepingCapacity: true) }
        let created = DateFormatter()
        created.calendar = calendar
        created.locale = locale
        created.timeZone = calendar.timeZone
        created.setLocalizedDateFormatFromTemplate(length == .full ? "MMMMy" : "MMMy")
        state.formatters[key] = created
        formatter = created
      }
      return formatter.string(from: now)
    }
  }
}
