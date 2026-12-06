import Foundation

/// Source identity only. Content changes never change a focus decision; identity changes never inherit it.
public struct FocusIdentity: Hashable, Codable, Sendable {
  public let provider: String
  public let account: String
  public let calendar: String
  public let item: String
  public let occurrence: Date?

  public init(
    provider: String, account: String, calendar: String, item: String, occurrence: Date? = nil
  ) {
    self.provider = provider
    self.account = account
    self.calendar = calendar
    self.item = item
    self.occurrence = occurrence
  }
  /// Source-item equality deliberately excludes the occurrence within a repeating series.
  public func sameItem(as other: FocusIdentity) -> Bool {
    provider == other.provider && account == other.account
      && calendar == other.calendar && item == other.item
  }

}

public enum TodayFocusState: Equatable, Codable, Sendable {
  case active
  case settled
  case snoozed(until: Date)
}

public struct FocusRecord: Equatable, Codable, Sendable {
  public let identity: FocusIdentity
  public let state: TodayFocusState
  public let changedAt: Date
  /// The selected agenda day; absent in older records, which apply to the day they were changed.
  public let settledDay: Date?
  /// Time zone in which the selected civil day was recorded.
  public let settledTimeZone: String?
  /// Opaque local record anchor; it never substitutes for a resolved source identity.
  public let localReference: String?

  public init(
    identity: FocusIdentity, state: TodayFocusState, changedAt: Date, localReference: String? = nil,
    settledDay: Date? = nil, settledTimeZone: String? = nil
  ) {
    self.identity = identity
    self.state = state
    self.changedAt = changedAt
    self.settledDay = settledDay
    self.settledTimeZone = settledTimeZone
    self.localReference = localReference
  }
  /// Reconstruct the selected civil day in the current time zone after travel.
  public func agendaDay(calendar: Calendar) -> Date {
    guard let settledDay, let settledTimeZone,
      let zone = TimeZone(identifier: settledTimeZone)
    else { return self.settledDay ?? changedAt }
    var original = calendar
    original.timeZone = zone
    let components = original.dateComponents([.era, .year, .month, .day], from: settledDay)
    return calendar.date(from: components) ?? settledDay
  }
}

public enum TodayFocusStoreError: Error, Equatable {
  case unsupportedVersion(Int)
  case corruptPayload
  case invalidIdentity
  case invalidTime
  case concurrentChange
}

/// A small Today-only overlay, independent of Activity retention and recovery.
public final class TodayFocusStore {
  public enum Location: Equatable {
    case memory
    case file(URL)
  }

  // All overlay instances in the app process share the commit lock.
  private static let diskLock = NSLock()
  private struct Payload: Codable {
    let version: Int
    let records: [FocusRecord]

    enum CodingKeys: String, CodingKey {
      case version
      case records
    }

    init(version: Int, records: [FocusRecord]) {
      self.version = version
      self.records = records
    }

    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      let version = try container.decode(Int.self, forKey: .version)
      guard version == 1 || version == 2 else {
        throw TodayFocusStoreError.unsupportedVersion(version)
      }
      self.version = version
      self.records = try container.decode([FocusRecord].self, forKey: .records)
    }
  }

  private struct DayCache {
    let dayStart: Date
    let timeZoneID: String
    let revision: UInt64
    let activeRecords: [FocusRecord]
    let settledIdentities: Set<FocusIdentity>
  }

  public let location: Location
  private let lock = NSLock()
  private var persisted: Data?
  private var storedRecords: [FocusRecord]
  private var byIdentity: [FocusIdentity: [FocusRecord]] = [:]
  private var byLocalReference: [String: [FocusRecord]] = [:]
  private var revision: UInt64 = 0
  private var dayCache: DayCache?

  public init(location: Location) throws {
    self.location = location
    Self.diskLock.lock()
    defer { Self.diskLock.unlock() }
    let raw = try Self.read(location)
    storedRecords = try Self.decode(raw)
    persisted = raw
    rebuildIndexes()
  }

  private static func read(_ location: Location) throws -> Data? {
    guard case .file(let url) = location else { return nil }
    do { return try Data(contentsOf: url) } catch let error as CocoaError
      where error.code == .fileReadNoSuchFile
    { return nil }
  }

  public var records: [FocusRecord] {
    lock.lock()
    defer { lock.unlock() }
    return storedRecords
  }

  /// Expiration is a read-time decision: no timer, midnight reset, or source mutation is required.
  public func state(
    for identity: FocusIdentity, now: Date, on day: Date? = nil, calendar: Calendar = .current
  )
    -> TodayFocusState?
  {
    guard now.timeIntervalSinceReferenceDate.isFinite else { return nil }
    guard let record = record(for: identity, on: day ?? now, calendar: calendar) else { return nil }
    if case .active = record.state { return nil }
    if case .settled = record.state {
      let start = calendar.startOfDay(for: record.agendaDay(calendar: calendar))
      guard let end = calendar.date(byAdding: .day, value: 1, to: start), now < end else {
        return nil
      }
    }
    if case .snoozed(let until) = record.state, until <= now { return nil }
    return record.state
  }

  public func record(for identity: FocusIdentity, on day: Date, calendar: Calendar = .current)
    -> FocusRecord?
  {
    lock.lock()
    defer { lock.unlock() }
    return matchingRecord(for: identity, on: day, calendar: calendar)
  }

  public func records(forLocalReference reference: String) -> [FocusRecord] {
    lock.lock()
    defer { lock.unlock() }
    return byLocalReference[reference] ?? []
  }

  public func activeRecords(on day: Date, calendar: Calendar = .current) -> [FocusRecord] {
    lock.lock()
    defer { lock.unlock() }
    return resolveDayCache(on: day, calendar: calendar).activeRecords
  }

  public func activeSettledIdentities(on day: Date, calendar: Calendar = .current)
    -> Set<FocusIdentity>
  {
    lock.lock()
    defer { lock.unlock() }
    return resolveDayCache(on: day, calendar: calendar).settledIdentities
  }

  public func set(
    state: TodayFocusState?, for identity: FocusIdentity, now: Date, localReference: String? = nil,
    on day: Date? = nil, calendar: Calendar = .current
  ) throws {
    try Self.validate(identity)
    guard now.timeIntervalSinceReferenceDate.isFinite else {
      throw TodayFocusStoreError.invalidTime
    }
    if let state { try Self.validate(state, changedAt: now) }
    let selectedDay = calendar.startOfDay(for: day ?? now)
    lock.lock()
    defer { lock.unlock() }
    let reference = localReference ?? byIdentity[identity]?.first?.localReference
    var next = storedRecords.filter {
      $0.identity != identity
        || !calendar.isDate($0.agendaDay(calendar: calendar), inSameDayAs: selectedDay)
    }
    if let state {
      next.append(
        FocusRecord(
          identity: identity, state: state, changedAt: now, localReference: reference,
          settledDay: day == nil ? nil : selectedDay,
          settledTimeZone: day == nil ? nil : calendar.timeZone.identifier))
    }
    if next.count > 200,
      let cutoff = calendar.date(byAdding: .day, value: -2, to: calendar.startOfDay(for: now))
    {
      next.removeAll { record in
        guard case .settled = record.state else { return false }
        let agendaDay = calendar.startOfDay(for: record.agendaDay(calendar: calendar))
        return agendaDay < cutoff && agendaDay < selectedDay
      }
    }
    try commit(next)
  }

  /// Drops `.settled` records whose agenda day is strictly more than two days before `now`.
  public func pruneExpired(before now: Date, calendar: Calendar = .current) throws {
    guard now.timeIntervalSinceReferenceDate.isFinite else {
      throw TodayFocusStoreError.invalidTime
    }
    guard let cutoff = calendar.date(byAdding: .day, value: -2, to: calendar.startOfDay(for: now))
    else { return }
    lock.lock()
    defer { lock.unlock() }
    let next = storedRecords.filter { record in
      guard case .settled = record.state else { return true }
      return calendar.startOfDay(for: record.agendaDay(calendar: calendar)) >= cutoff
    }
    guard next.count != storedRecords.count else { return }
    try commit(next)
  }

  public func clear() throws {
    lock.lock()
    defer { lock.unlock() }
    try commit([])
  }

  /// A newly resolved identity invalidates older fallback anchors without discarding their source decisions.
  public func detachReference(_ reference: String, except identity: FocusIdentity) throws {
    lock.lock()
    defer { lock.unlock() }
    guard
      let anchored = byLocalReference[reference],
      anchored.contains(where: { !$0.identity.sameItem(as: identity) })
    else { return }
    let next = storedRecords.map { record in
      guard record.localReference == reference, !record.identity.sameItem(as: identity) else {
        return record
      }
      return FocusRecord(
        identity: record.identity, state: record.state, changedAt: record.changedAt,
        settledDay: record.settledDay, settledTimeZone: record.settledTimeZone)
    }
    try commit(next)
  }

  private func rebuildIndexes() {
    var identityIndex: [FocusIdentity: [FocusRecord]] = [:]
    identityIndex.reserveCapacity(storedRecords.count)
    var referenceIndex: [String: [FocusRecord]] = [:]
    for record in storedRecords {
      identityIndex[record.identity, default: []].append(record)
      if let ref = record.localReference {
        referenceIndex[ref, default: []].append(record)
      }
    }
    byIdentity = identityIndex
    byLocalReference = referenceIndex
    revision &+= 1
    dayCache = nil
  }

  private func matchingRecord(
    for identity: FocusIdentity, on day: Date, calendar: Calendar
  ) -> FocusRecord? {
    guard let matching = byIdentity[identity] else { return nil }
    return matching.first {
      calendar.isDate($0.agendaDay(calendar: calendar), inSameDayAs: day)
    }
      ?? matching.first {
        if case .snoozed = $0.state { return true }
        return false
      }
  }

  private func resolveDayCache(on day: Date, calendar: Calendar) -> DayCache {
    let dayStart = calendar.startOfDay(for: day)
    let timeZoneID = calendar.timeZone.identifier
    if let dayCache, dayCache.dayStart == dayStart, dayCache.timeZoneID == timeZoneID,
      dayCache.revision == revision
    {
      return dayCache
    }
    var active: [FocusRecord] = []
    var settled = Set<FocusIdentity>()
    var seen = Set<FocusIdentity>()
    seen.reserveCapacity(byIdentity.count)
    for record in storedRecords {
      guard seen.insert(record.identity).inserted else { continue }
      guard let winning = matchingRecord(for: record.identity, on: day, calendar: calendar) else {
        continue
      }
      switch winning.state {
      case .active: break
      case .settled:
        active.append(winning)
        settled.insert(winning.identity)
      case .snoozed:
        active.append(winning)
      }
    }
    let computed = DayCache(
      dayStart: dayStart, timeZoneID: timeZoneID, revision: revision, activeRecords: active,
      settledIdentities: settled)
    dayCache = computed
    return computed
  }

  private func commit(_ next: [FocusRecord]) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let encoded = try encoder.encode(Payload(version: 2, records: next))
    // Validate the exact bytes before any replacement, including the empty clear payload.
    guard try Self.decode(encoded) == next else { throw TodayFocusStoreError.corruptPayload }
    Self.diskLock.lock()
    defer { Self.diskLock.unlock() }
    if case .file(let url) = location {
      guard try Self.read(location) == persisted else {
        throw TodayFocusStoreError.concurrentChange
      }
      let fm = FileManager.default
      try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      let temporary = url.deletingLastPathComponent().appendingPathComponent(
        ".focus-\(UUID().uuidString).tmp")
      defer { try? fm.removeItem(at: temporary) }
      try encoded.write(to: temporary)
      guard try Data(contentsOf: temporary) == encoded else {
        throw TodayFocusStoreError.corruptPayload
      }
      if persisted == nil {
        try fm.moveItem(at: temporary, to: url)
      } else {
        _ = try fm.replaceItemAt(url, withItemAt: temporary)
      }
    }
    persisted = encoded
    storedRecords = next
    rebuildIndexes()
  }

  private static func decode(_ raw: Data?) throws -> [FocusRecord] {
    guard let raw else { return [] }
    do {
      let payload = try JSONDecoder().decode(Payload.self, from: raw)
      let version = payload.version
      struct RecordKey: Hashable {
        let identity: FocusIdentity
        let day: Date
        let timeZone: String?
      }
      var identities = Set<RecordKey>()
      var legacyIdentities = Set<FocusIdentity>()
      for record in payload.records {
        try validate(record.identity)
        try validate(record.state, changedAt: record.changedAt)
        if let day = record.settledDay, !day.timeIntervalSinceReferenceDate.isFinite {
          throw TodayFocusStoreError.invalidTime
        }
        if let zone = record.settledTimeZone, TimeZone(identifier: zone) == nil {
          throw TodayFocusStoreError.corruptPayload
        }
        let key = RecordKey(
          identity: record.identity, day: record.settledDay ?? record.changedAt,
          timeZone: record.settledTimeZone)
        guard identities.insert(key).inserted,
          version != 1 || legacyIdentities.insert(record.identity).inserted
        else {
          throw TodayFocusStoreError.corruptPayload
        }
      }
      return payload.records
    } catch let error as TodayFocusStoreError {
      throw error
    } catch {
      throw TodayFocusStoreError.corruptPayload
    }
  }

  private static func validate(_ identity: FocusIdentity) throws {
    guard
      [identity.provider, identity.account, identity.calendar, identity.item].allSatisfy({
        !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      })
    else { throw TodayFocusStoreError.invalidIdentity }
    if let occurrence = identity.occurrence, !occurrence.timeIntervalSinceReferenceDate.isFinite {
      throw TodayFocusStoreError.invalidTime
    }
  }

  private static func validate(_ state: TodayFocusState, changedAt: Date) throws {
    guard changedAt.timeIntervalSinceReferenceDate.isFinite else {
      throw TodayFocusStoreError.invalidTime
    }
    if case .snoozed(let until) = state {
      guard until.timeIntervalSinceReferenceDate.isFinite, until > changedAt else {
        throw TodayFocusStoreError.invalidTime
      }
    }
  }
}
