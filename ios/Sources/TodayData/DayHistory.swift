import Foundation
import TodayCore

/// Actual actions on a past day, rebuilt from retained Activity records. Plans are detail context,
/// never evidence of attendance, completion or ringing. Read-only: nothing here writes to Today or Apple.
/// Pure (no SQLite, no SwiftData), so the rules run under `./dev test unit`; `DayHistory.load` pages the store.
public struct DayHistory: Equatable, Sendable {
  /// One immutable action. Identity is the Activity uid, never the current series id.
  public struct Fact: Equatable, Sendable, Identifiable {
    public var event: ActivityEvent
    public var undone: Bool
    public var outcomeUnknown = false
    public var related: [ActivityEvent] = []
    public var id: String { event.uid }
    public var at: Date { event.date }
    public var title: String { event.title ?? "Untitled item" }
    public var action: String {
      if event.kind == ActivityKind.sysAlarmStopped { return "Alarm stopped" }
      switch event.kind {
      case "change.completed":
        if outcomeUnknown { return "Marked complete · Later reopen (occurrence unknown)" }
        return undone ? "Marked complete · No longer complete" : "Marked complete"
      case "change.reopened": return "Reopened"
      case "change.undone": return "Undone"
      default: return event.kind.replacingOccurrences(of: "change.", with: "").capitalized
      }
    }
    public var isPrimary: Bool {
      ["change.completed", "change.reopened", "change.undone", ActivityKind.sysAlarmStopped]
        .contains(event.kind)
    }
  }
  public var facts: [Fact] = []

  public struct Completion: Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
    /// When it was marked done (for a completion seen in Apple Reminders, Apple's completion time).
    public var at: Date
    /// The reminder's `subject_ref`, already normalised by the caller's `key`.
    public var ref: String?
  }

  public struct AlarmStop: Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var at: Date
    /// The AlarmKit id (`OneAlarm.alarmKitID`), as a UUID string.
    public var alarmID: String?
  }

  public struct DeletedEvent: Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var start: Date
    public var end: Date
    public var deletedAt: Date
  }

  /// Legacy context summaries. Only `facts` supplies action-history rows and emptiness.
  public var completions: [Completion] = []
  public var alarmStops: [AlarmStop] = []
  public var deletedEvents: [DeletedEvent] = []

  public init(
    completions: [Completion] = [], alarmStops: [AlarmStop] = [],
    deletedEvents: [DeletedEvent] = []
  ) {
    self.completions = completions
    self.alarmStops = alarmStops
    self.deletedEvents = deletedEvents
  }

  public var isEmpty: Bool {
    facts.isEmpty
  }

  public static let observationKind = "change.observed"

  public static let dayKinds = [
    ActivityKind.changePrefix + LedgerAction.completed.rawValue,
    ActivityKind.changePrefix + LedgerAction.reopened.rawValue,
    ActivityKind.sysAlarmStopped,
    "change.created", "change.moved", "change.redated", "change.renamed",
    "change.deleted", "change.unscheduled", "change.planned", "change.updated", "change.undone",
  ]
  public static let deletedKind = ActivityKind.changePrefix + LedgerAction.deleted.rawValue
  private static let dayKindSet = Set(dayKinds)
  private static let validSubjectKinds: Set<String> = ["task", "alarm", "event"]
  private static let moveKinds: Set<String> = ["change.moved", "change.redated"]

  private struct RefBeforeKey: Hashable {
    let ref: String
    let beforeTs: Int64
  }

  /// The rules.
  /// - A completion counts unless it was undone (`undone` holds the uids that have an Undo row) or a later `reopened` of the
  ///   same reminder on the same day took it back.
  /// - `shownLive`: reminders whose live copy is done on this day; the live row shows them, so the ledger row is dropped.
  /// - `reopened`: one-off reminders whose live copy is open again; a completion of theirs was taken back on a later day.
  ///   (A repeating reminder is open again after every completion, so it is never in this set.)
  /// - Legacy deletion intervals remain available as context; elapsed scheduled time never proves attendance.
  /// - `facts` is the action-facing projection. Every action keeps its uid and execution timestamp.
  public static func reconstruct(
    dayEvents: [ActivityEvent], deletions: [ActivityEvent], undone: Set<String>,
    observations: [ActivityEvent] = [], related: [ActivityEvent] = [],
    shownLive: Set<String> = [], reopened: Set<String> = [], key: (String) -> String = { $0 }
  ) -> DayHistory {
    var refCache: [String: String] = [:]
    func normalizedRef(_ raw: String?) -> String? {
      guard let raw else { return nil }
      if let cached = refCache[raw] { return cached }
      let value = key(raw)
      refCache[raw] = value
      return value
    }

    let ordered = dayEvents.sorted { ($0.ts, $0.rowID ?? 0) < ($1.ts, $1.rowID ?? 0) }
    var completions: [Completion] = []
    var open: [String: [Int]] = [:]  // ref -> indices of standing completions, latest last
    var dropped = Set<Int>()
    var stops: [AlarmStop] = []
    var maxReopenTsByRef: [String: Int64] = [:]
    var maxReopenTsByRefAndBefore: [RefBeforeKey: Int64] = [:]
    let completed = ActivityKind.changePrefix + LedgerAction.completed.rawValue
    let reopenedKind = ActivityKind.changePrefix + LedgerAction.reopened.rawValue
    for e in ordered {
      switch e.kind {
      case completed where (e.subjectKind ?? "task") == "task" && !undone.contains(e.uid):
        let ref = normalizedRef(e.subjectRef)
        completions.append(
          Completion(id: e.uid, title: e.title ?? "", at: e.date, ref: ref))
        if let ref { open[ref, default: []].append(completions.count - 1) }
      case reopenedKind:
        if let ref = normalizedRef(e.subjectRef) {
          if let last = open[ref]?.popLast() {
            dropped.insert(last)
          }
          if let existing = maxReopenTsByRef[ref] {
            if e.ts > existing { maxReopenTsByRef[ref] = e.ts }
          } else {
            maxReopenTsByRef[ref] = e.ts
          }
          if let beforeTs = e.beforeTs {
            let pair = RefBeforeKey(ref: ref, beforeTs: beforeTs)
            if let existing = maxReopenTsByRefAndBefore[pair] {
              if e.ts > existing { maxReopenTsByRefAndBefore[pair] = e.ts }
            } else {
              maxReopenTsByRefAndBefore[pair] = e.ts
            }
          }
        }
      case ActivityKind.sysAlarmStopped:
        stops.append(
          AlarmStop(id: e.uid, title: e.title ?? "", at: e.date, alarmID: e.subjectRef))
      default: break
      }
    }
    let kept = completions.indices.filter { i in
      guard !dropped.contains(i) else { return false }
      guard let ref = completions[i].ref else { return true }
      return !shownLive.contains(ref) && !reopened.contains(ref)
    }.map { completions[$0] }

    let events = deletions.compactMap { e -> DeletedEvent? in
      guard e.kind == deletedKind, e.subjectKind == "event", !undone.contains(e.uid),
        let startMs = e.beforeTs, e.ts >= startMs
      else { return nil }
      let start = ActivityClock.date(ms: startMs)
      let end = e.afterTs.map(ActivityClock.date(ms:)) ?? start
      return DeletedEvent(
        id: e.uid, title: e.title ?? "", start: start, end: max(start, end), deletedAt: e.date)
    }.sorted { $0.start < $1.start }

    var history = DayHistory(completions: kept, alarmStops: stops, deletedEvents: events)
    history.facts = ordered.filter {
      dayKindSet.contains($0.kind) && validSubjectKinds.contains($0.subjectKind ?? "task")
    }
    .map { event in
      var reopenedLater = false
      var uncertainReopen = false
      if event.kind == completed, let ref = normalizedRef(event.subjectRef) {
        if let beforeTs = event.beforeTs {
          if let maxTs = maxReopenTsByRefAndBefore[RefBeforeKey(ref: ref, beforeTs: beforeTs)],
            maxTs >= event.ts
          {
            reopenedLater = true
          }
        } else if let maxTs = maxReopenTsByRef[ref], maxTs >= event.ts {
          uncertainReopen = true
        }
      }
      return Fact(
        event: event, undone: undone.contains(event.uid) || reopenedLater,
        outcomeUnknown: uncertainReopen)
    }
    // Enrich each action without replacing it with a plan or collapsing other actions in its occurrence.
    var seen = Set<String>()
    seen.reserveCapacity(dayEvents.count + related.count + observations.count + deletions.count)
    var byReference: [String: [ActivityEvent]] = [:]
    var moveEditsByReference: [String: [(from: Int64, to: Int64)]] = [:]
    var maxCandidateReopenTsByRef: [String: Int64] = [:]
    var byUndoOf: [String: [ActivityEvent]] = [:]
    func ingest(_ list: [ActivityEvent]) {
      for e in list where seen.insert(e.uid).inserted {
        if let ref = normalizedRef(e.subjectRef) {
          byReference[ref, default: []].append(e)
          if moveKinds.contains(e.kind), let from = e.beforeTs, let to = e.afterTs {
            moveEditsByReference[ref, default: []].append((from, to))
          }
          if e.kind == reopenedKind {
            if let existing = maxCandidateReopenTsByRef[ref] {
              if e.ts > existing { maxCandidateReopenTsByRef[ref] = e.ts }
            } else {
              maxCandidateReopenTsByRef[ref] = e.ts
            }
          }
        }
        if let undoOf = e.undoOf {
          byUndoOf[undoOf, default: []].append(e)
        }
      }
    }
    ingest(dayEvents)
    ingest(related)
    ingest(observations)
    ingest(deletions)
    for index in history.facts.indices {
      let action = history.facts[index].event
      guard let ref = normalizedRef(action.subjectRef) else { continue }
      let candidates = byReference[ref] ?? []
      var anchors = Set([action.beforeTs, action.afterTs].compactMap { $0 })
      // Explicit move edges alone connect occurrences. Titles and adjacent series dates never do.
      if !anchors.isEmpty, let moveEdits = moveEditsByReference[ref], !moveEdits.isEmpty {
        for _ in 0..<min(candidates.count, 200) {
          let before = anchors.count
          for edit in moveEdits where anchors.contains(edit.from) || anchors.contains(edit.to) {
            anchors.insert(edit.from)
            anchors.insert(edit.to)
          }
          if anchors.count == before { break }
        }
      }
      var chain: [ActivityEvent] = []
      var chainUIDs = Set<String>()
      for event in candidates {
        guard event.uid != action.uid else { continue }
        if event.beforeTs.map(anchors.contains) == true
          || event.afterTs.map(anchors.contains) == true
          || event.undoOf == action.uid
          || (action.subjectKind == "alarm" && event.kind == deletedKind && event.ts >= action.ts)
        {
          chain.append(event)
          chainUIDs.insert(event.uid)
        }
      }
      var linkedIDs = chainUIDs
      linkedIDs.insert(action.uid)
      for linkedID in linkedIDs {
        guard let undos = byUndoOf[linkedID] else { continue }
        for event in undos where event.uid != action.uid && chainUIDs.insert(event.uid).inserted {
          chain.append(event)
        }
      }
      history.facts[index].related = chain.sorted { ($0.ts, $0.uid) < ($1.ts, $1.uid) }
      if action.kind == completed {
        if !history.facts[index].undone {
          history.facts[index].undone = chain.contains {
            $0.ts >= action.ts && ($0.kind == reopenedKind || $0.undoOf == action.uid)
          }
        }
        if !history.facts[index].outcomeUnknown, action.beforeTs == nil,
          let maxTs = maxCandidateReopenTsByRef[ref], maxTs >= action.ts
        {
          history.facts[index].outcomeUnknown = true
        }
      }
    }
    history.facts.sort { ($0.at, $0.id) < ($1.at, $1.id) }
    return history
  }

  /// Which scheduled rings of the day were stopped. `rings` are (AlarmKit id, ring time); a stop belongs to the latest ring of
  /// the same alarm at or before it, within `window` (snoozes included). Returns the stop time per ring index, and the stops
  /// that matched no ring (an alarm since deleted, or a one-time alarm that has switched itself off): those show on their own.
  public static func matchStops(
    rings: [(alarmID: String?, date: Date)], stops: [AlarmStop], window: TimeInterval = 3 * 3600
  ) -> (stopped: [Int: Date], unmatched: [AlarmStop]) {
    var stopped: [Int: Date] = [:]
    var unmatched: [AlarmStop] = []
    for stop in stops.sorted(by: { $0.at < $1.at }) {
      let candidates = rings.indices.filter { i in
        guard let id = rings[i].alarmID, id == stop.alarmID, stopped[i] == nil else { return false }
        let d = rings[i].date
        return d <= stop.at && stop.at.timeIntervalSince(d) <= window
      }
      if let best = candidates.max(by: { rings[$0].date < rings[$1].date }) {
        stopped[best] = stop.at
      } else {
        unmatched.append(stop)
      }
    }
    return (stopped, unmatched)
  }
}

extension DayHistory {
  /// Reads one day from the store: the day's completions, reopens and alarm stops (`event_kind_day`), the events whose start
  /// falls in the day and that were deleted (`event_kind_before`), and which of those were undone. Paged; `maxRows` bounds a
  /// pathological day.
  public static func load(
    from store: ActivityStore, day: Date, calendar: Calendar, shownLive: Set<String>,
    reopened: Set<String>, key: (String) -> String, maxRows: Int = 2000
  ) throws -> DayHistory {
    let start = calendar.startOfDay(for: day)
    let end = calendar.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)
    let stamp = ActivityClock.stamp(start, calendar: calendar).day
    func all(_ page: (ActivityCursor?) throws -> [ActivityEvent]) throws -> [ActivityEvent] {
      var out: [ActivityEvent] = []
      var cursor: ActivityCursor?
      while out.count < maxRows {
        let rows = try page(cursor)
        out += rows
        guard rows.count == 200, let next = ActivityCursor(after: rows.last) else { break }
        cursor = next
      }
      return out
    }
    let dayEvents = try all {
      try store.dayPage(kinds: dayKinds, day: stamp, after: $0, includeSnapshot: false)
    }
    let deletions = try all {
      try store.beforePage(
        kind: deletedKind, startMs: ActivityClock.ms(start), endMs: ActivityClock.ms(end),
        after: $0, includeSnapshot: false)
    }
    let observations = try all {
      try store.beforePage(
        kind: observationKind, startMs: ActivityClock.ms(start),
        endMs: ActivityClock.ms(end), after: $0, includeSnapshot: false)
    }
    let refs = Array(Set((dayEvents + observations).compactMap(\.subjectRef)).sorted().prefix(200))
    let related = try store.events(
      forSubjectRefs: refs, limitPerRef: 200, includeSnapshot: false)
    var uids = Set<String>()
    uids.reserveCapacity(dayEvents.count + deletions.count + related.count)
    for e in dayEvents { uids.insert(e.uid) }
    for e in deletions { uids.insert(e.uid) }
    for e in related { uids.insert(e.uid) }
    let undone = try store.undone(among: Array(uids))
    return reconstruct(
      dayEvents: dayEvents, deletions: deletions, undone: undone,
      observations: observations, related: related, shownLive: shownLive,
      reopened: reopened, key: key)
  }

  public static func loadAsync(
    from store: ActivityStore, day: Date, calendar: Calendar, shownLive: Set<String>,
    reopened: Set<String>, key: @escaping @Sendable (String) -> String, maxRows: Int = 2000
  ) async throws -> DayHistory {
    try await Task.detached(priority: .userInitiated) {
      try load(
        from: store, day: day, calendar: calendar, shownLive: shownLive,
        reopened: reopened, key: key, maxRows: maxRows)
    }.value
  }
}
