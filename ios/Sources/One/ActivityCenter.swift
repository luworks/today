#if os(iOS)
  import SwiftData
  import SwiftUI
  import TodayCore
  import TodayData
  import TodayPlatform
  import TodayShared
  import UIKit

  package struct PlanObservation: Sendable {
    package let title: String
    package let kind: String
    package let reference: String
    package let start: Date
    package let end: Date?
    package let allDay: Bool

    package init(
      title: String, kind: String, reference: String, start: Date, end: Date?, allDay: Bool
    ) {
      self.title = title
      self.kind = kind
      self.reference = reference
      self.start = start
      self.end = end
      self.allDay = allDay
    }
  }

  /// The app side of the Activity data store: where the file lives, the one recorder every screen writes through, the outbox the
  /// extensions leave events in, pruning, export and Clear. The pure parts are in `Activity*.swift` (tested with `swift test`).
  ///
  /// Rules (document §3): only this process opens `activity.sqlite`; extensions append to the App Group outbox; the Activity screen
  /// pages through the store (150 rows at a time); text that is personal content stays in its own columns and tables.
  @MainActor
  package final class ActivityCenter {
    private struct PlanCacheKey: Hashable {
      let reference: String
      let startMs: Int64
    }

    private struct PlanCacheValue: Equatable {
      let title: String?
      let endMs: Int64?
      let allDay: Bool?
    }

    package let store: ActivityStore?
    package let recorder: ActivityRecorder
    package let didChange = Notification.Name("ActivityCenter.didChange")
    private let defaults: UserDefaults
    private let runtime: PlannerRuntime
    private let scheduledFlushes: FlushSchedule
    private var observedPlanCache: [PlanCacheKey: PlanCacheValue] = [:]
    private var pendingChangesForFlush = false
    private var disposed = false

    /// Construction never selects or opens a database and never starts live lifecycle work.
    package init(store: ActivityStore?, defaults: UserDefaults, runtime: PlannerRuntime) {
      self.store = store
      self.defaults = defaults
      self.runtime = runtime
      let schedule = FlushSchedule()
      scheduledFlushes = schedule
      recorder = ActivityRecorder(
        store: store, session: runtime.nextID().uuidString,
        settings: { ActivitySettings(defaults) },
        schedule: { delay, work in schedule.enqueue(delay: delay, work: work) })
      recorder.didFlush = { [weak self] n in
        guard n > 0 else { return }
        Task { @MainActor [weak self] in
          guard let self, !self.disposed else { return }
          let hasChanges = self.pendingChangesForFlush
          self.pendingChangesForFlush = false
          NotificationCenter.default.post(
            name: self.didChange, object: self, userInfo: ["hasChanges": hasChanges])
        }
      }
    }

    @MainActor
    private final class FlushSchedule {
      private var tasks: [UUID: Task<Void, Never>] = [:]
      private var disposed = false
      func enqueue(delay: TimeInterval, work: @escaping @MainActor @Sendable () -> Void) {
        guard !disposed else { return }
        let id = UUID()
        tasks[id] = Task { @MainActor [weak self] in
          do { try await Task.sleep(for: .seconds(delay)) } catch { return }
          guard let self, !self.disposed, !Task.isCancelled else { return }
          work()
          self.tasks[id] = nil
        }
      }
      func dispose() {
        disposed = true
        tasks.values.forEach { $0.cancel() }
        tasks.removeAll()
      }
    }

    package func dispose() {
      recorder.flush()
      recorder.didFlush = nil
      scheduledFlushes.dispose()
      observedPlanCache.removeAll()
      pendingChangesForFlush = false
      disposed = true
    }

    package var settings: ActivitySettings { ActivitySettings(defaults) }

    // MARK: Recording

    /// Records one event (dropped when its category is off or paused).
    package func record(_ event: ActivityEvent) {
      guard !disposed else { return }
      if recorder.record(event) && event.tierValue == .changes {
        pendingChangesForFlush = true
      }
    }

    /// Values only: immutable plan observations share the Changes retention and pause policy.
    package func observePlan(
      title: String, kind: String, reference: String, start: Date,
      end: Date?, allDay: Bool, calendar: Calendar
    ) {
      observePlans(
        [
          PlanObservation(
            title: title, kind: kind, reference: reference, start: start, end: end, allDay: allDay)
        ], calendar: calendar)
    }

    /// Batched plan observation with O(1) in-memory deduplication and a single SQLite lookup for misses.
    package func observePlans(_ plans: [PlanObservation], calendar: Calendar) {
      guard !disposed, recorder.isRecording(.changes), let store, !plans.isEmpty else { return }
      let cleared = defaults.double(forKey: "activity.planClearBoundary")
      var candidates: [(plan: PlanObservation, key: PlanCacheKey, value: PlanCacheValue)] = []
      candidates.reserveCapacity(plans.count)
      for plan in plans {
        guard cleared == 0 || plan.start.timeIntervalSince1970 >= cleared else { continue }
        let startMs = ActivityClock.ms(plan.start)
        let endMs = plan.end.map(ActivityClock.ms)
        let key = PlanCacheKey(reference: plan.reference, startMs: startMs)
        let value = PlanCacheValue(title: plan.title, endMs: endMs, allDay: plan.allDay)
        if observedPlanCache[key] == value { continue }
        candidates.append((plan, key, value))
      }
      guard !candidates.isEmpty else { return }
      if recorder.bufferedCount > 0 { recorder.flush() }
      let refs = candidates.map(\.plan.reference)
      let prior =
        (try? store.events(
          forSubjectRefs: refs, kinds: [DayHistory.observationKind], limitPerRef: 200,
          includeSnapshot: false)) ?? []
      if observedPlanCache.count > 4096 {
        observedPlanCache.removeAll(keepingCapacity: true)
      }
      for event in prior {
        guard let ref = event.subjectRef, let beforeTs = event.beforeTs else { continue }
        let key = PlanCacheKey(reference: ref, startMs: beforeTs)
        guard observedPlanCache[key] == nil else { continue }
        observedPlanCache[key] = PlanCacheValue(
          title: event.title, endMs: event.afterTs,
          allDay: ActivityProps.dictionary(event.props)["all_day"] as? Bool)
      }
      let now = runtime.now()
      let nowMs = ActivityClock.ms(now)
      for candidate in candidates {
        if observedPlanCache[candidate.key] == candidate.value { continue }
        var event = ActivityEvent(
          kind: DayHistory.observationKind, tier: .changes,
          actor: "system", at: now, calendar: calendar)
        event.title = candidate.plan.title
        event.channel = "app"
        event.subjectKind = candidate.plan.kind
        event.subjectRef = candidate.plan.reference
        event.beforeTs = candidate.key.startMs
        event.afterTs = candidate.value.endMs
        event.props = ActivityProps.json([
          "observed_ms": nowMs, "all_day": candidate.plan.allDay,
          "plan_tz_minutes": calendar.timeZone.secondsFromGMT(for: candidate.plan.start) / 60,
        ])
        if recorder.record(event) {
          observedPlanCache[candidate.key] = candidate.value
          pendingChangesForFlush = true
        }
      }
    }

    /// Whether changes (tier 1) are being kept. When not, nothing applies by itself under a grant: an automatic change without
    /// an Activity entry and an Undo would break "AI prepares, the user decides".
    package var recordsChanges: Bool { recorder.isRecording(.changes) }

    /// Writes what is buffered, inside a background task so the write finishes if the app is being suspended.
    package func flushInBackground() {
      let app = UIApplication.shared
      var task = UIBackgroundTaskIdentifier.invalid
      task = app.beginBackgroundTask(withName: "activity.flush") {
        app.endBackgroundTask(task)
        task = .invalid
      }
      recorder.flush()
      if task != .invalid { app.endBackgroundTask(task) }
    }

    // MARK: Launch and activation

    /// Brings in what the Share extension and widgets left behind. Called when the app becomes active.
    package func importOutbox() {
      let files = ActivityOutbox.pendingFiles()
      guard !files.isEmpty else { return }
      let read = ActivityOutboxImport.read(files)
      for e in read.events {
        if recorder.record(e) && e.tierValue == .changes {
          pendingChangesForFlush = true
        }
      }
      // Keep the source files until the database transaction has committed. Reimports are
      // idempotent by event UUID if an earlier attempt already wrote some events.
      if recorder.flush() { ActivityOutbox.remove(read.done) }
    }

    /// Reads outbox files off the main thread and only hops back when there are events to record.
    package func importOutboxAsync() async {
      guard !disposed else { return }
      let (events, done) = await Task.detached(priority: .utility) {
        let files = ActivityOutbox.pendingFiles()
        guard !files.isEmpty else { return ([ActivityEvent](), [URL]()) }
        let read = ActivityOutboxImport.read(files)
        return (read.events, read.done)
      }.value
      guard !disposed else { return }
      if events.isEmpty {
        if !done.isEmpty {
          await Task.detached(priority: .utility) { ActivityOutbox.remove(done) }.value
        }
        return
      }
      for e in events {
        if recorder.record(e) && e.tierValue == .changes {
          pendingChangesForFlush = true
        }
      }
      if recorder.flush() {
        await Task.detached(priority: .utility) { ActivityOutbox.remove(done) }.value
      }
    }

    /// Drops expired rows (once per launch) according to the retention setting.
    package func prune() {
      guard let store = store else { return }
      _ = try? store.prune(retention: settings.retention, now: runtime.now())
    }

    /// Drops expired rows off the main thread according to the retention setting.
    package func pruneAsync() async {
      guard !disposed, let store else { return }
      _ = try? await store.pruneAsync(retention: settings.retention, now: runtime.now())
    }

    // MARK: Numbers for Settings

    package struct Summary: Sendable {
      package init(perTier: [ActivityTier: Int] = [:], fileBytes: Int64 = 0) {
        self.perTier = perTier
        self.fileBytes = fileBytes
      }
      package var perTier: [ActivityTier: Int] = [:]
      package var fileBytes: Int64 = 0
      package var total: Int { perTier.values.reduce(0, +) }
    }

    package func summary() -> Summary {
      recorder.flush()
      guard let store = store else { return Summary() }
      return Summary(perTier: (try? store.countByTier()) ?? [:], fileBytes: store.fileSize())
    }

    package func summaryAsync() async -> Summary {
      if recorder.bufferedCount > 0 { recorder.flush() }
      guard let store else { return Summary() }
      guard let result = try? await store.countByTierAndSizeAsync() else { return Summary() }
      return Summary(perTier: result.perTier, fileBytes: result.fileBytes)
    }

    // MARK: Clear and export

    /// Deletes recorded activity (all of it, or some categories) and anything still waiting to be written. Never touches
    /// reminders, events, alarms, Apple Calendar or Apple Reminders.
    package var beforeClear: (() -> Void)?

    package func clear(tiers: Set<ActivityTier>? = nil) {
      if tiers == nil || tiers?.contains(.changes) == true {
        defaults.set(runtime.now().timeIntervalSince1970, forKey: "activity.planClearBoundary")
        observedPlanCache.removeAll()
      }
      BackupController.cancelRestore(defaults: defaults)
      beforeClear?()
      recorder.discardBuffered()
      pendingChangesForFlush = false
      try? store?.clear(tiers: tiers)
      NotificationCenter.default.post(
        name: didChange, object: self, userInfo: ["hasChanges": true])
    }

    /// Writes the export to an explicitly selected artifact file and returns it (for the share sheet). Runs off the main thread.
    package func export(_ format: ActivityExportFormat, to url: URL) async throws -> URL {
      recorder.flush()
      guard let store = store else { throw ActivityStoreError.open("no store") }
      try await Task.detached(priority: .utility) {
        _ = try ActivityExport.write(format, from: store, to: url)
      }.value
      return url
    }
  }

#endif
