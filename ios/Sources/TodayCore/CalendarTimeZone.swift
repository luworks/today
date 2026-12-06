import Foundation
import os

/// A second display zone never changes the planner's local dates or saved event instants.
public enum CalendarTimeZone {
  public static let enabledKey = "today.setting.calendarSecondZoneEnabled"
  public static let cityKey = "today.setting.calendarSecondZoneCity"
  public static let worldCitiesKey = "today.worldClock.cities"

  private static let cityCache = OSAllocatedUnfairLock(initialState: [String: CityRecord?]())

  private static let utcGregorian: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
    return calendar
  }()

  public static func city(stored: String) -> CityRecord? {
    guard !stored.isEmpty else { return nil }
    if let hit = cityCache.withLock({ $0[stored] }) {
      return hit
    }
    let decoded: CityRecord? =
      if let data = stored.data(using: .utf8),
        let city = try? JSONDecoder().decode(CityRecord.self, from: data),
        city.timeZone != nil
      {
        city
      } else {
        nil
      }
    cityCache.withLock { cache in
      if cache.count >= 16 { cache.removeAll(keepingCapacity: true) }
      cache[stored] = decoded
    }
    return decoded
  }

  public static func selected(_ defaults: UserDefaults) -> CityRecord? {
    city(stored: defaults.string(forKey: cityKey) ?? "")
  }

  /// Selecting in Calendar adds the same stable city identity to World Clock, at most once.
  public static func choose(_ city: CityRecord, defaults: UserDefaults) {
    guard city.timeZone != nil, let data = try? JSONEncoder().encode(city),
      let encoded = String(data: data, encoding: .utf8)
    else { return }
    var keys = defaults.stringArray(forKey: worldCitiesKey) ?? []
    if !keys.contains(city.key) { keys.append(city.key) }
    defaults.set(keys, forKey: worldCitiesKey)
    defaults.set(encoded, forKey: cityKey)
    defaults.set(true, forKey: enabledKey)
  }

  /// Labels are derived for each day's absolute instant, including fractional offsets and repeated hours.
  public static func label(at instant: Date, zone: TimeZone, local: Calendar) -> String {
    var remote = local
    remote.timeZone = zone
    let c = remote.dateComponents([.hour, .minute, .era, .year, .month, .day], from: instant)
    let localDate = local.dateComponents([.era, .year, .month, .day], from: instant)
    let neutral = utcGregorian
    let remoteDate = DateComponents(era: c.era, year: c.year, month: c.month, day: c.day)
    let delta =
      neutral.date(from: localDate).flatMap { start in
        neutral.date(from: remoteDate).map {
          neutral.dateComponents([.day], from: start, to: $0).day ?? 0
        }
      } ?? 0
    let hour = c.hour ?? 0
    let minute = c.minute ?? 0
    let hh = hour >= 0 && hour < 10 ? "0\(hour)" : "\(hour)"
    let mm = minute >= 0 && minute < 10 ? "0\(minute)" : "\(minute)"
    return "\(hh):\(mm)" + (delta == 0 ? "" : (delta > 0 ? " +\(delta)" : " −\(-delta)"))
  }

  /// The secondary label is visible only during the selected city's local working hours.
  public static func workingTimeLabel(at instant: Date, zone: TimeZone, local: Calendar) -> String?
  {
    var remote = local
    remote.timeZone = zone
    guard (8..<20).contains(remote.component(.hour, from: instant)) else { return nil }
    return label(at: instant, zone: zone, local: local)
  }

  public static func workingHourLabel(
    _ hour: Int, day: Date, zone: TimeZone, local: Calendar
  ) -> String? {
    let labels = CalendarDayAxis.instants(atHour: hour, on: day, calendar: local).compactMap {
      workingTimeLabel(at: $0, zone: zone, local: local)
    }
    return labels.isEmpty ? nil : labels.joined(separator: "/")
  }

  public static func hourLabel(_ hour: Int, day: Date, zone: TimeZone, local: Calendar) -> String {
    let labels = CalendarDayAxis.instants(atHour: hour, on: day, calendar: local).map {
      label(at: $0, zone: zone, local: local)
    }
    return labels.isEmpty ? "—" : labels.joined(separator: "/")
  }
}
