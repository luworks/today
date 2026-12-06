#if os(iOS)
  import SwiftUI
  import TodayCore
  import TodayDesignSystem
  import TodayPlatform

  /// The Health sheet's state: which metrics are shown (saved), and their chart history and trailing lookback from Apple Health (memory only).
  /// Today never writes to Apple Health; nothing here goes to SwiftData, the widget snapshot or disk, except the choice
  /// and order of metrics.
  ///
  /// Nothing here can hang the sheet: access requests and every metric's query run through `HealthLoader` with an 8 s
  /// timeout each. A row that is still waiting shows a spinner of its own; a row whose call stalled keeps its old data, or
  /// shows "—" with a quiet line and an action. The list itself is always on screen.
  @MainActor
  @Observable
  public final class HealthModel {
    public static let days = MovingAverage.historyDays
    private static let summaryFreshnessSeconds: TimeInterval = 60

    private let source: any HealthSource
    private let store: HealthSelectionStore
    private let timeout: Double
    public let runtime: PlannerRuntime
    private let gate: HealthAccessGate
    public private(set) var selection: HealthSelection
    public private(set) var series: [HealthMetric: HealthSeries] = [:]
    /// Per metric: waiting, answered, or failed. A metric not listed has not started yet and counts as waiting.
    public private(set) var states: [HealthMetric: HealthMetricState] = [:]
    /// lb or kg, mi or km: what Apple Health is set to (the region until it has answered).
    public private(set) var units: HealthUnits
    /// Cached Today health summary line, updated only when summary metrics, selection, or units change.
    package private(set) var summaryLine: String?

    /// The latest fetch started for each metric; an older fetch that answers late must not overwrite a newer answer.
    @ObservationIgnored private var generation: [HealthMetric: Int] = [:]
    @ObservationIgnored private var loadedDays: [HealthMetric: Int] = [:]
    @ObservationIgnored private var active: [HealthMetric: Int] = [:]
    @ObservationIgnored private var lastLoadedAt: [HealthMetric: Date] = [:]
    @ObservationIgnored private var cachedRows: [HealthMetric: HealthRowModel] = [:]
    @ObservationIgnored private var cachedRowsDay: Date?
    @ObservationIgnored private var summaryLineDay: Date?

    /// App assembly owns one model for the Today line and every Health sheet. Workbench supplies its own source.
    public init(
      source: any HealthSource, store: HealthSelectionStore, runtime: PlannerRuntime,
      gate: HealthAccessGate, timeout: Double = HealthTimeout.seconds
    ) {
      self.source = source
      self.runtime = runtime
      self.gate = gate
      self.units = HealthUnits(locale: runtime.locale)
      self.store = store
      self.timeout = timeout
      selection = store.selection
    }

    public var recordSource: (any HealthRecordSource)? { source as? any HealthRecordSource }

    public var isAvailable: Bool { source.isAvailable }
    /// The page shows made-up numbers (UI tests and the simulator).
    public var isSample: Bool { source.isSample }

    public func state(for metric: HealthMetric) -> HealthMetricState { states[metric] ?? .loading }

    /// Opening the sheet, pull to refresh, and the app becoming active again (which also asks again for access that
    /// was never answered).
    public func load() async {
      guard !Task.isCancelled, source.isAvailable else { return }
      async let preferred: Void = refreshUnits()
      await run(selection.shown)
      await preferred
    }

    /// Existing Today lifecycle events refresh at most two metrics; active reads already supply their values.
    /// Lens switches pass `force: false` to skip queries within 60 s unless a metric hasn't loaded yet;
    /// explicit refreshes and foreground transitions pass `force: true`.
    /// The computed summary only formats this model's state; it never starts a native query while rendering.
    package func loadSummary(force: Bool = true) async {
      let now = runtime.now()
      let metrics = HealthLine.metrics(for: selection).filter { metric in
        guard active[metric] == nil else { return false }
        if force { return true }
        guard let loadedAt = lastLoadedAt[metric] else { return true }
        let age = now.timeIntervalSince(loadedAt)
        return age < 0 || age >= Self.summaryFreshnessSeconds
      }
      guard !metrics.isEmpty else { return }
      async let preferred: Void = refreshUnits()
      await run(metrics, days: HealthSpark.days)
      await preferred
    }

    /// Adds metrics at the end, then asks Apple Health for those types only (the caller has dismissed the picker, so
    /// Apple's sheet can show), then reads them. The new rows are on screen at once, each with its own spinner.
    public func add(_ metrics: [HealthMetric]) async {
      let fresh = metrics.filter { !selection.shown.contains($0) }
      guard !fresh.isEmpty else { return }
      update { $0.add(fresh) }
      await run(fresh)
    }

    /// "Allow" / "Try Again" on one row.
    public func retry(_ metric: HealthMetric) async {
      states[metric] = .loading
      await run([metric])
    }

    /// Requests access (once per new batch of types), then reads each metric on its own.
    private func run(_ metrics: [HealthMetric], days: Int = HealthModel.days) async {
      guard !Task.isCancelled, !metrics.isEmpty else { return }
      for metric in metrics where states[metric] == nil { states[metric] = .loading }
      var tokens: [HealthMetric: Int] = [:]
      for metric in metrics {
        generation[metric, default: 0] += 1
        tokens[metric] = generation[metric]
        active[metric] = generation[metric]
      }
      let tokenSnapshot = tokens
      let now = runtime.now()
      defer {
        for metric in metrics where active[metric] == tokenSnapshot[metric] {
          active[metric] = nil
        }
        if Task.isCancelled {
          for metric in metrics
          where generation[metric] == tokenSnapshot[metric] && states[metric] == .loading {
            states[metric] = series[metric]?.points.isEmpty == false ? .loaded : .idle
          }
        }
      }
      await HealthLoader.load(
        metrics, source: source, gate: gate, days: days, now: now, timeout: timeout,
        onLateAccess: { [weak self] in
          // The permission sheet answered after the timeout: read what it allowed.
          Task { @MainActor in await self?.run(metrics, days: days) }
        },
        onResult: { [weak self] metric, result, access in
          await self?.apply(
            metric, result, access: access, token: tokenSnapshot[metric] ?? 0, days: days, now: now)
        })
    }

    private func apply(
      _ metric: HealthMetric, _ result: HealthFetchResult, access: HealthAccessOutcome, token: Int,
      days: Int, now: Date
    ) {
      guard !Task.isCancelled, generation[metric] == token else { return }
      if case .series(let incoming) = result {
        // A short refresh replaces its covered dates, preserving older chart history from a longer read.
        let window = HealthWindow(days: days, now: now, calendar: runtime.calendar)
        let retainedWindow = HealthWindow(
          days: max(loadedDays[metric] ?? 0, days), now: now, calendar: runtime.calendar)
        let older =
          series[metric]?.points.filter {
            $0.date >= retainedWindow.start && $0.date < window.start
          } ?? []
        let updated = HealthSeries(points: older + incoming.points)
        series[metric] = updated
        loadedDays[metric] = max(loadedDays[metric] ?? 0, days)
        lastLoadedAt[metric] = now
        updateCachedRow(for: metric, series: updated, now: now)
        if HealthLine.metrics(for: selection).contains(metric) {
          refreshSummaryLine(now: now)
        }
      }
      let hadData = series[metric].map { !$0.points.isEmpty } ?? false
      states[metric] = HealthMetricState.settled(result, access: access, hadData: hadData)
    }

    private func refreshUnits() async {
      let source = source
      if case .value(let preferred) = await HealthTimeout.race(
        seconds: timeout, { await source.preferredUnits() }), let preferred
      {
        guard !Task.isCancelled else { return }
        guard preferred != units else { return }
        units = preferred
        rebuildCachedRows()
        refreshSummaryLine()
      }
    }

    /// Hides the row only. Nothing is deleted from Apple Health.
    public func hide(_ metric: HealthMetric) { update { $0.hide(metric) } }

    public func move(in group: HealthGroup, from source: IndexSet, to destination: Int) {
      update { $0.move(in: group, from: source, to: destination) }
    }

    public func move(from source: IndexSet, to destination: Int) {
      update { $0.move(from: source, to: destination) }
    }

    public func moveToTop(_ metric: HealthMetric) { update { $0.moveToTop(metric) } }

    /// Apply visibility and order together; permission requests only cover explicitly added metrics.
    public func customize(_ next: HealthSelection) async {
      let fresh = next.shown.filter { !selection.shown.contains($0) }
      update { $0 = next }
      if !fresh.isEmpty { await run(fresh) }
    }

    public func nudge(_ metric: HealthMetric, by step: Int) {
      update { $0.nudge(metric, by: step) }
    }

    private func update(_ change: (inout HealthSelection) -> Void) {
      var next = selection
      change(&next)
      selection = next
      store.save(next)
      refreshSummaryLine()
    }

    package func currentSummaryLine() -> String? {
      let cached = summaryLine
      let now = runtime.now()
      let day = runtime.calendar.startOfDay(for: now)
      if summaryLineDay == day { return cached }
      return HealthLine.text(
        selection: selection, series: series, now: now, calendar: runtime.calendar,
        units: units, locale: runtime.locale)
    }

    public func row(for metric: HealthMetric) -> HealthRowModel {
      let currentSeries = series[metric]
      let currentUnits = units
      let now = runtime.now()
      let day = runtime.calendar.startOfDay(for: now)
      if cachedRowsDay == day, let cached = cachedRows[metric] {
        return cached
      }
      if cachedRowsDay != day {
        cachedRows.removeAll(keepingCapacity: true)
        cachedRowsDay = day
      }
      let built = HealthRowModel(
        metric: metric, series: currentSeries, now: now, calendar: runtime.calendar,
        units: currentUnits, locale: runtime.locale)
      cachedRows[metric] = built
      return built
    }

    private func updateCachedRow(for metric: HealthMetric, series: HealthSeries?, now: Date) {
      let day = runtime.calendar.startOfDay(for: now)
      if cachedRowsDay != day {
        cachedRows.removeAll(keepingCapacity: true)
        cachedRowsDay = day
      }
      cachedRows[metric] = HealthRowModel(
        metric: metric, series: series, now: now, calendar: runtime.calendar,
        units: units, locale: runtime.locale)
    }

    private func rebuildCachedRows() {
      let now = runtime.now()
      let day = runtime.calendar.startOfDay(for: now)
      let keys = Array(cachedRows.keys)
      cachedRows.removeAll(keepingCapacity: true)
      cachedRowsDay = day
      for metric in keys {
        cachedRows[metric] = HealthRowModel(
          metric: metric, series: series[metric], now: now, calendar: runtime.calendar,
          units: units, locale: runtime.locale)
      }
    }

    private func refreshSummaryLine(now: Date? = nil) {
      let instant = now ?? runtime.now()
      let day = runtime.calendar.startOfDay(for: instant)
      let next = HealthLine.text(
        selection: selection, series: series, now: instant, calendar: runtime.calendar,
        units: units, locale: runtime.locale)
      summaryLineDay = day
      if summaryLine != next { summaryLine = next }
    }
  }
#endif
