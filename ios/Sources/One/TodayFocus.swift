#if os(iOS)
  import Foundation
  import Observation
  import SwiftData
  import TodayCore
  import TodayData

  /// Today-only attention decisions. It never mutates a source model or invokes a source write.
  @MainActor @Observable
  package final class TodayFocus {
    @ObservationIgnored private let store: TodayFocusStore?
    @ObservationIgnored private let ledger: Ledger
    @ObservationIgnored private let runtime: PlannerRuntime
    @ObservationIgnored private var invalidatedReferences: Set<String> = []
    @ObservationIgnored private var pendingDetachedAnchors: [String: FocusIdentity] = [:]
    @ObservationIgnored private var scheduledDetachReferences: Set<String> = []
    /// Runs after every committed change, Undo included, so what depends on Settle off-screen can recompute.
    @ObservationIgnored package var onChange: (@MainActor () -> Void)?
    package private(set) var revision = 0
    package private(set) var errorMessage: String?

    private static var referenceCache: [PersistentIdentifier: String] = [:]
    private static let referenceCacheLimit = 2048
    private static let referenceEncoder: JSONEncoder = {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      return encoder
    }()

    package init(ledger: Ledger, runtime: PlannerRuntime) {
      self.ledger = ledger
      self.runtime = runtime
      do {
        guard let location = ledger.activity.store?.location else {
          throw CocoaError(.fileNoSuchFile)
        }
        let focusLocation: TodayFocusStore.Location
        switch location {
        case .memory: focusLocation = .memory
        case .file(let url):
          // The stable path survives Activity history clear and damaged-file recovery.
          focusLocation = .file(url.deletingPathExtension().appendingPathExtension("focus-v1.json"))
        }
        store = try TodayFocusStore(location: focusLocation)
      } catch {
        store = nil
        errorMessage = "Couldn't read saved Focus choices. Your saved file was kept."
      }
    }

    package var records: [FocusRecord] {
      _ = revision
      return store?.records ?? []
    }

    package func identity(
      resolution: FocusIdentityResolution, localReference: String?, kind: String,
      occurrence: Date?
    ) -> FocusIdentity? {
      switch resolution {
      case .available(let identity):
        reconcileAnchor(localReference, with: identity)
        return identity
      case .localOnly:
        guard let localReference else { return nil }
        let identity = FocusIdentity(
          provider: "today.local", account: "local-store", calendar: kind,
          item: localReference, occurrence: occurrence)
        reconcileAnchor(localReference, with: identity)
        return identity
      case .unavailable, .permissionDenied:
        // An opaque local anchor only protects the same mirror during a permission interruption.
        guard let localReference, !invalidatedReferences.contains(localReference) else {
          return nil
        }
        _ = revision
        let detachedFor = pendingDetachedAnchors[localReference]
        return store?.records(forLocalReference: localReference).first { record in
          if let detachedFor, !record.identity.sameItem(as: detachedFor) { return false }
          return record.identity.occurrence == occurrence
        }?.identity
      case .notFound: return nil
      }
    }

    /// Invalidate only an opaque association, preserving the user's decision as a recoverable orphan.
    /// The store is not Observable: read-only source resolution never blocks view rendering on disk I/O.
    private func reconcileAnchor(_ reference: String?, with identity: FocusIdentity) {
      guard let reference, let store else { return }
      let anchored = store.records(forLocalReference: reference)
      guard anchored.contains(where: { !$0.identity.sameItem(as: identity) }) else { return }
      pendingDetachedAnchors[reference] = identity
      guard scheduledDetachReferences.insert(reference).inserted else { return }
      Task { @MainActor [weak self] in
        guard let self else { return }
        self.scheduledDetachReferences.remove(reference)
        let currentIdentity = self.pendingDetachedAnchors[reference] ?? identity
        guard
          self.store?.records(forLocalReference: reference).contains(where: {
            !$0.identity.sameItem(as: currentIdentity)
          }) == true
        else {
          self.pendingDetachedAnchors.removeValue(forKey: reference)
          return
        }
        do {
          try self.store?.detachReference(reference, except: currentIdentity)
          if self.pendingDetachedAnchors[reference] == currentIdentity {
            self.pendingDetachedAnchors.removeValue(forKey: reference)
          }
        } catch {
          if self.invalidatedReferences.insert(reference).inserted {
            self.errorMessage =
              "Couldn't reconcile saved Focus identities. Saved choices were kept; reconnect and retry."
          }
        }
      }
    }

    // The single mapping from an item to its Settle identity, shared by Today's rows and the Lock Screen card.

    package func identity(of task: OneTask, reminders: any ReminderService) -> FocusIdentity? {
      identity(
        resolution: reminders.focusIdentity(task),
        localReference: Self.reference(task.persistentModelID), kind: "reminder",
        occurrence: task.repeats == nil ? nil : task.due)
    }

    package func identity(of event: OneEvent, start: Date, calendar: any CalendarService)
      -> FocusIdentity?
    {
      identity(
        resolution: calendar.cachedFocusIdentity(externalID: event.externalID, occurrence: start),
        localReference: Self.reference(event.persistentModelID), kind: "event",
        occurrence: event.repeats == nil ? nil : start)
    }

    package func identity(
      ofSystemEvent id: String, start: Date, repeats: Bool, calendar: any CalendarService
    ) -> FocusIdentity? {
      identity(
        resolution: calendar.cachedFocusIdentity(externalID: id, occurrence: start),
        localReference: "eventkit:" + id, kind: "event", occurrence: repeats ? start : nil)
    }

    package func identity(of alarm: OneAlarm, fireDate: Date) -> FocusIdentity? {
      identity(
        resolution: .localOnly, localReference: Self.reference(alarm.persistentModelID),
        kind: "alarm", occurrence: fireDate)
    }

    package func state(for identity: FocusIdentity?, now: Date, on day: Date? = nil)
      -> TodayFocusState?
    {
      _ = revision
      guard let identity else { return nil }
      return store?.state(for: identity, now: now, on: day, calendar: runtime.calendar)
    }

    package func activeSettledIdentities(on day: Date, calendar: Calendar = .current)
      -> Set<FocusIdentity>
    {
      _ = revision
      return store?.activeSettledIdentities(on: day, calendar: calendar) ?? []
    }

    package func activeRecords(on day: Date, calendar: Calendar = .current) -> [FocusRecord] {
      _ = revision
      return store?.activeRecords(on: day, calendar: calendar) ?? []
    }

    package static func reference(_ id: PersistentIdentifier) -> String? {
      if let cached = referenceCache[id] { return cached }
      guard let data = try? referenceEncoder.encode(id),
        let encoded = String(data: data, encoding: .utf8)
      else { return nil }
      if id.storeIdentifier != nil {
        if referenceCache.count >= referenceCacheLimit {
          referenceCache.removeAll(keepingCapacity: true)
        }
        referenceCache[id] = encoded
      }
      return encoded
    }

    @discardableResult
    package func change(
      _ state: TodayFocusState?, identity: FocusIdentity?, localReference: String?,
      title: String, context: ModelContext, toast: UndoToast?, on day: Date? = nil
    ) -> Bool {
      guard let store, let identity else {
        toast?.showNotice(
          errorMessage ?? "This source is unavailable. Refresh its connection and try again.")
        return false
      }
      let selectedDay = day ?? runtime.now()
      let oldRecord = store.record(for: identity, on: selectedDay, calendar: runtime.calendar)
      let old = oldRecord?.state
      // An expired Settle can be chosen again today for the same overdue reminder.
      let expiredSettle =
        old == .settled
        && store.state(
          for: identity, now: runtime.now(), on: selectedDay, calendar: runtime.calendar) == nil
      guard old != state || (state == .settled && expiredSettle) else { return true }
      do {
        try store.set(
          state: state, for: identity, now: runtime.now(), localReference: localReference,
          on: selectedDay, calendar: runtime.calendar)
      } catch {
        toast?.showNotice("Couldn't save this Focus choice. Nothing was changed. Try again.")
        return false
      }
      changed()
      let committed = store.record(for: identity, on: selectedDay, calendar: runtime.calendar)
      let action: LedgerAction
      let message: String
      switch state {
      case .settled:
        action = .settled
        message = "Hidden on this day in Today: “\(title)”"
      case .snoozed:
        action = .snoozed
        message = "Snoozed in Today only: “\(title)”"
      case .active, nil:
        action = .restored
        message = "Shown on this day in Today: “\(title)”"
      }
      let entry = ledger.record(
        action, kind: "focus", title: title, before: label(old), after: label(state),
        context: context)
      toast?.show(message) { [weak self] in
        guard let self else { return }
        guard
          store.record(for: identity, on: selectedDay, calendar: self.runtime.calendar) == committed
        else {
          toast?.showNotice("This Focus choice changed again. Use Restore in Today.")
          return
        }
        do {
          let restored: TodayFocusState?
          if case .snoozed(let until) = old, until <= self.runtime.now() {
            restored = .active
          } else if case .settled = old,
            let end = self.runtime.calendar.date(
              byAdding: .day, value: 1, to: self.runtime.calendar.startOfDay(for: selectedDay)),
            end <= self.runtime.now()
          {
            restored = nil
          } else {
            restored = old
          }
          try store.set(
            state: restored, for: identity, now: self.runtime.now(), localReference: localReference,
            on: selectedDay, calendar: self.runtime.calendar)
          self.changed()
          self.ledger.recordUndo(of: entry, context: context)
        } catch {
          toast?.showNotice("Couldn't undo this Focus choice. Use Restore in Today to retry.")
        }
      }
      return true
    }

    package func clear() throws {
      guard let store else { throw CocoaError(.fileReadCorruptFile) }
      try store.clear()
      changed()
    }

    private func changed() {
      revision += 1
      onChange?()
    }

    private func label(_ state: TodayFocusState?) -> String {
      switch state {
      case .settled: "Settled in Today"
      case .snoozed(let until): "Snoozed until " + ledger.timeLabel(until)
      case .active, nil: "Active in Today"
      }
    }
  }
#endif
