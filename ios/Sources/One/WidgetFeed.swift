#if os(iOS)
  import BackgroundTasks
  import Foundation
  import SwiftData
  import TodayCore
  import TodayData
  import TodayPlatform
  import TodayShared
  import WidgetKit

  /// Feeds the TodayWidgets extension: writes the next few days' items (events, reminders with a time, alarms)
  /// as a small JSON snapshot into the App Group, then asks WidgetKit to reload. The widget never opens SwiftData;
  /// it reads Apple Calendar itself when it can (see `NextItems.merge`), so the snapshot matters most for Today's own items.
  @MainActor
  package final class WidgetFeed {
    private struct ButlerDayCacheKey: Equatable {
      let dayStart: Date
      let calendarVersion: Int
      let focusRevision: Int
      let currentMinute: Int
    }

    private let calendarService: any CalendarService
    private let reminders: any ReminderService
    private let runtime: PlannerRuntime
    private let travel: (String, Date, Bool, TravelPlace?, Date) -> (minutes: Int, leaveBy: Date)?
    private let save: @Sendable (WidgetSnapshot) -> Bool
    private let reload: @Sendable () -> Void
    private let saveQueue = DispatchQueue(label: "com.luworks.today.widget.save", qos: .utility)
    private let enabled: Bool
    private let upNext: UpNextActivity?
    private let focus: TodayFocus?
    private var disposed = false
    private var scheduleWork: Task<Void, Never>?
    private var refreshWork: Task<Void, Never>?
    private var coalesceWork: Task<Void, Never>?
    private var butlerDayCache: (key: ButlerDayCacheKey, day: ButlerGreeting.Day)?

    package init(
      container: ModelContainer, calendar: any CalendarService, reminders: any ReminderService,
      runtime: PlannerRuntime, enabled: Bool,
      travel: @escaping (String, Date, Bool, TravelPlace?, Date) -> (minutes: Int, leaveBy: Date)?,
      save: @escaping @Sendable (WidgetSnapshot) -> Bool, reload: @escaping @Sendable () -> Void,
      upNext: UpNextActivity? = nil, focus: TodayFocus? = nil
    ) {
      self.container = container
      self.calendarService = calendar
      self.reminders = reminders
      self.runtime = runtime
      self.enabled = enabled
      self.travel = travel
      self.save = save
      self.reload = reload
      self.upNext = upNext
      self.focus = focus
    }
    package func dispose() {
      disposed = true
      scheduleWork?.cancel()
      scheduleWork = nil
      refreshWork?.cancel()
      refreshWork = nil
      coalesceWork?.cancel()
      coalesceWork = nil
      butlerDayCache = nil
      upNext?.dispose()
      container = nil
    }

    private var lastWritten: WidgetSnapshot?
    private var container: ModelContainer?

    /// Background refresh: rewrites the snapshot while the app isn't open (at midnight, and whenever iOS allows).
    package nonisolated static let refreshTaskID = "com.luworks.today.widgetRefresh"

    /// Coalesces rapid follow-up triggers (travel estimate updates, focus changes) into one rewrite.
    package func scheduleUpdate(delay: Duration = .milliseconds(250)) {
      butlerDayCache = nil
      guard enabled, !disposed else { return }
      coalesceWork?.cancel()
      coalesceWork = Task { @MainActor [weak self] in
        do { try await Task.sleep(for: delay) } catch { return }
        guard let self, !self.disposed, !Task.isCancelled else { return }
        self.coalesceWork = nil
        self.rewriteFromStore()
      }
    }

    package func update(
      tasks: [OneTask], events: [OneEvent], alarms: [OneAlarm], now: Date, calendar: Calendar
    ) {
      butlerDayCache = nil
      coalesceWork?.cancel()
      coalesceWork = nil
      // UI tests run on a throwaway store; keep them from replacing what the widget shows.
      guard enabled, !disposed else { return }
      // Right after launch EventKit is still warming up and system events read as none; writing now would blank them
      // on the widget. The store bumps `CalendarSync.version` when it's ready, which calls this again.
      let sync = calendarService
      guard sync.isReady else { return }
      let (items, settledEvents) = visibleItems(
        tasks: tasks, events: events, alarms: alarms, now: now, calendar: calendar)
      // Before the unchanged-snapshot return: the card's three-hour window moves even when the items do not.
      upNext?.refresh(items: items, now: now)
      let settings = WidgetSnapshot.CalendarSettings(
        isOn: sync.isOn, hiddenCalendarIDs: sync.hiddenCalendarIDs.sorted())
      if let last = lastWritten, last.items == items, last.calendar == settings,
        last.settledEvents ?? [] == settledEvents
      {
        return
      }
      let snapshot = WidgetSnapshot(
        generatedAt: now, items: items, calendar: settings, settledEvents: settledEvents)
      lastWritten = snapshot
      let save = self.save
      let reload = self.reload
      saveQueue.async { [weak self] in
        if save(snapshot) {
          reload()
        } else {
          Task { @MainActor [weak self] in
            if self?.lastWritten == snapshot { self?.lastWritten = nil }
          }
        }
      }
    }

    private func drainPendingSaves() async {
      await withCheckedContinuation { continuation in
        saveQueue.async { continuation.resume() }
      }
    }

    /// What Siri reads: the same list as the card and the widgets.
    package func items(
      tasks: [OneTask], events: [OneEvent], alarms: [OneAlarm], now: Date, calendar: Calendar
    ) -> [WidgetItem] {
      visibleItems(tasks: tasks, events: events, alarms: alarms, now: now, calendar: calendar).items
    }

    /// One list for the card, every widget and Siri, so one Settle, Unsettle or Undo moves them together.
    private func visibleItems(
      tasks: [OneTask], events: [OneEvent], alarms: [OneAlarm], now: Date, calendar: Calendar
    ) -> (items: [WidgetItem], settledEvents: [String]) {
      let (all, settledIDs) = itemsAndSettled(
        tasks: tasks, events: events, alarms: alarms, now: now, calendar: calendar)
      return NextItems.removingSettled(all, settledIDs: settledIDs)
    }

    /// Every item, plus the IDs of those settled on their day, which the card, the widgets and Siri leave out.
    package func itemsAndSettled(
      tasks: [OneTask], events: [OneEvent], alarms: [OneAlarm], now: Date, calendar: Calendar
    ) -> (items: [WidgetItem], settledIDs: Set<String>) {
      buildItemsAndSettled(
        tasks: tasks, events: events, alarms: alarms, now: now, calendar: calendar,
        dayCount: WidgetSnapshot.days, includeTravel: true)
    }

    private func buildItemsAndSettled(
      tasks: [OneTask], events: [OneEvent], alarms: [OneAlarm], now: Date, calendar: Calendar,
      dayCount: Int, includeTravel: Bool
    ) -> (items: [WidgetItem], settledIDs: Set<String>) {
      let today = calendar.startOfDay(for: now)
      let days = (0..<dayCount).compactMap {
        calendar.date(byAdding: .day, value: $0, to: today)
      }
      guard let end = calendar.date(byAdding: .day, value: dayCount, to: today) else {
        return ([], [])
      }
      var result: [WidgetItem] = []
      var settledIDs = Set<String>()
      var settledByDay: [Date: Set<FocusIdentity>] = [:]
      if let focus {
        for day in days where SettleGate.applies(to: day, now: now, calendar: calendar) {
          let active = focus.activeSettledIdentities(on: day, calendar: calendar)
          if !active.isEmpty { settledByDay[day] = active }
        }
      }
      let focus = settledByDay.isEmpty ? nil : focus
      // The same read as Today's timeline. It does not depend on Show Settle, which only hides the action and the section.
      func noteSettled(_ rows: [WidgetItem], _ identity: (TodayFocus) -> FocusIdentity?) {
        guard let focus else { return }
        let candidateRows = rows.filter { row in
          let rowDay = calendar.startOfDay(for: row.start)
          return SettleGate.applies(to: rowDay, now: now, calendar: calendar)
            && settledByDay[rowDay] != nil
        }
        guard !candidateRows.isEmpty, let id = identity(focus) else { return }
        for row in candidateRows {
          if settledByDay[calendar.startOfDay(for: row.start)]?.contains(id) == true {
            settledIDs.insert(row.id)
          }
        }
      }

      // Apple Calendar events and Today's own events; reminders and alarms are added directly below.
      let entries = CalendarEntries.make(
        in: DateInterval(start: today, end: end), events: events, tasks: [],
        calendarService: calendarService, now: now, calendar: calendar)
      for entry in entries {
        switch entry.source {
        case .system(let id):
          let rows = WidgetItem.eventRows(
            id: entry.id, title: entry.title, start: entry.start, end: entry.end,
            isAllDay: entry.isAllDay, externalID: id, days: days, calendar: calendar)
          noteSettled(rows) {
            $0.identity(
              ofSystemEvent: id, start: entry.start, repeats: entry.repeats,
              calendar: calendarService)
          }
          if includeTravel {
            result += withTravel(
              rows, externalID: id, start: entry.start, isAllDay: entry.isAllDay,
              fallbackAddress: entry.location, now: now)
          } else {
            result += rows
          }
        case .local(let e):
          let rows = WidgetItem.eventRows(
            id: entry.id, title: entry.title, start: entry.start, end: entry.end,
            isAllDay: entry.isAllDay, externalID: e.externalID, days: days, calendar: calendar)
          noteSettled(rows) { $0.identity(of: e, start: entry.start, calendar: calendarService) }
          if includeTravel {
            result += withTravel(
              rows, externalID: e.externalID, start: entry.start, isAllDay: entry.isAllDay,
              fallbackAddress: e.location ?? "", now: now)
          } else {
            result += rows
          }
        case .task, .alarm:
          break  // both are added below, one row each; `make` is not given any tasks or alarms
        }
      }

      // Reminders with a time on their deadline.
      for t in tasks {
        guard let due = UpNextLive.timedDue(t.due, isDone: t.isDone, calendar: calendar),
          due >= today, due < end
        else { continue }
        let row = WidgetItem(
          id: "d\(t.persistentModelID.hashValue)", title: t.title, start: due, kind: .reminder)
        noteSettled([row]) { $0.identity(of: t, reminders: reminders) }
        result.append(row)
      }

      // Alarms that ring on those days.
      for a in alarms where a.isOn {
        for day in days {
          guard
            let fire = AlarmPlan.fire(
              on: day, hour: a.hour, minute: a.minute, weekdays: a.weekdays, now: now,
              calendar: calendar)
          else { continue }
          let title = a.label.isEmpty ? AlarmPlan.defaultLabel : a.label
          let row = WidgetItem(
            id: "a\(a.persistentModelID.hashValue)#\(Int(day.timeIntervalSince1970))",
            title: title,
            start: fire, kind: .alarm)
          noteSettled([row]) { $0.identity(of: a, fireDate: fire) }
          result.append(row)
        }
      }
      return (result.sorted(by: NextItems.ordered), settledIDs)
    }

    /// Adds "Drive 18 min · Leave by" data to the row where the event starts, when Travel time has an estimate.
    /// Reads the cache only (a missing estimate is looked up in the background and rewrites the snapshot when it lands).
    private func withTravel(
      _ rows: [WidgetItem], externalID: String?, start: Date, isAllDay: Bool,
      fallbackAddress: String, now: Date
    ) -> [WidgetItem] {
      guard let externalID else { return rows }
      let place =
        calendarService.place(forExternalID: externalID)
        ?? (fallbackAddress.isEmpty ? nil : TravelPlace(address: fallbackAddress))
      guard let travel = travel(externalID, start, isAllDay, place, now)
      else { return rows }
      return rows.map { row in
        guard row.start == start, !row.isAllDay else { return row }
        var r = row
        r.travelMinutes = travel.minutes
        r.leaveBy = travel.leaveBy
        return r
      }
    }

    // MARK: Background refresh

    /// Must run before launch finishes (`application(_:didFinishLaunchingWithOptions:)`).
    package func registerBackgroundRefresh() {
      guard enabled, !disposed else { return }
      BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.refreshTaskID, using: .main) {
        task in
        // BackgroundTasks promises this callback on the explicitly supplied main queue.
        // The ObjC BGTask API carries no actor annotation; no task or context crosses a thread here.
        dispatchPrecondition(condition: .onQueue(.main))
        nonisolated(unsafe) let mainQueueTask = task
        MainActor.assumeIsolated { self.runBackgroundRefresh(mainQueueTask) }
      }
    }

    /// Asks iOS to wake the app in about three hours, and no later than just after midnight (one pending request;
    /// each run books the next one, so this repeats while iOS allows).
    package func scheduleBackgroundRefresh() {
      guard enabled, !disposed else { return }
      scheduleWork?.cancel()
      scheduleWork = Task {
        await submitRefreshRequest(now: runtime.now(), calendar: runtime.calendar)
      }
    }

    private func submitRefreshRequest(now: Date, calendar: Calendar) async {
      guard enabled, !disposed, !Task.isCancelled else { return }
      let midnight =
        calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now))
        ?? now.addingTimeInterval(86_400)
      let request = BGAppRefreshTaskRequest(identifier: Self.refreshTaskID)
      request.earliestBeginDate = min(
        now.addingTimeInterval(3 * 3600), midnight.addingTimeInterval(60))
      try? await BGTaskScheduler.shared.submitTaskRequest(request)
    }

    @MainActor
    private final class RefreshCompletion {
      private let task: BGTask
      private var finished = false
      init(task: BGTask) { self.task = task }
      func finish(_ success: Bool) {
        guard !finished else { return }
        finished = true
        task.setTaskCompleted(success: success)
      }
    }

    private func runBackgroundRefresh(_ task: BGTask) {
      let completion = RefreshCompletion(task: task)
      guard enabled, !disposed else {
        completion.finish(false)
        return
      }
      let work = Task { @MainActor in
        if enabled { await submitRefreshRequest(now: runtime.now(), calendar: runtime.calendar) }
        guard !disposed, !Task.isCancelled else {
          completion.finish(false)
          return
        }
        await reminders.reconcile()
        guard !disposed, !Task.isCancelled else {
          completion.finish(false)
          return
        }
        calendarService.prepareStore()
        rewriteFromStore()
        await drainPendingSaves()
        await upNext?.settle()
        completion.finish(true)
      }
      refreshWork = work
      task.expirationHandler = {
        work.cancel()
        Task { @MainActor in completion.finish(false) }
      }
    }

    /// Rewrites the snapshot from the data store (no views needed).
    package func rewriteFromStore() {
      butlerDayCache = nil
      coalesceWork?.cancel()
      coalesceWork = nil
      guard enabled, !disposed, calendarService.isReady else { return }
      guard let contents = storeContents() else { return }
      let (tasks, events, alarms) = contents
      update(
        tasks: tasks, events: events, alarms: alarms, now: runtime.now(), calendar: runtime.calendar
      )
    }

    package func butlerDay() -> ButlerGreeting.Day {
      let now = runtime.now()
      let calendar = runtime.calendar
      guard calendarService.isReady, let context = container?.mainContext else {
        return ButlerGreeting.Day(isComplete: false)
      }
      let today = calendar.startOfDay(for: now)
      let cacheKey = ButlerDayCacheKey(
        dayStart: today, calendarVersion: calendarService.version,
        focusRevision: focus?.revision ?? 0,
        currentMinute: Int(floor(now.timeIntervalSince1970 / 60)))
      if let cached = butlerDayCache, cached.key == cacheKey {
        return cached.day
      }
      guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: today),
        let dayAfterTomorrow = calendar.date(byAdding: .day, value: 2, to: today)
      else {
        return ButlerGreeting.Day(isComplete: false)
      }
      guard
        let tasks = try? context.fetch(
          FetchDescriptor<OneTask>(predicate: #Predicate { !$0.isDone })),
        let events = try? context.fetch(
          FetchDescriptor<OneEvent>(predicate: #Predicate { $0.start < dayAfterTomorrow })),
        let alarms = try? context.fetch(
          FetchDescriptor<OneAlarm>(predicate: #Predicate { $0.isOn }))
      else { return ButlerGreeting.Day(isComplete: false) }
      let (all, settledIDs) = buildItemsAndSettled(
        tasks: tasks, events: events, alarms: alarms, now: now, calendar: calendar,
        dayCount: 2, includeTravel: false)
      let items = NextItems.removingSettled(all, settledIDs: settledIDs).items
      let settledIdentities = focus?.activeSettledIdentities(on: now, calendar: calendar) ?? []
      let open = tasks.filter { task in
        guard let focus, !settledIdentities.isEmpty else { return true }
        guard let id = focus.identity(of: task, reminders: reminders) else { return true }
        return !settledIdentities.contains(id)
      }
      func greetingItem(_ item: WidgetItem) -> ButlerGreeting.Item {
        let kind: ButlerGreeting.Item.Kind
        switch item.kind {
        case .event: kind = .event
        case .alarm: kind = .alarm
        case .reminder: kind = .reminder
        }
        let continuation = item.startedEarlier == true && item.start >= tomorrow
        return ButlerGreeting.Item(
          title: item.title, start: item.start,
          isAllDay: item.isAllDay || continuation, end: item.end, kind: kind)
      }
      let day = ButlerGreeting.Day(
        today: items.filter {
          calendar.isDate($0.start, inSameDayAs: now)
            && ($0.kind == .reminder || NextItems.isLeft($0, now: now, calendar: calendar))
        }.map(greetingItem),
        anytime: open.filter { task in
          guard let due = task.due, calendar.isDate(due, inSameDayAs: now) else { return false }
          return UpNextLive.timedDue(due, isDone: task.isDone, calendar: calendar) == nil
        }.count,
        overdue: open.filter { $0.due.map { $0 < today } == true }.count,
        tomorrow: items.filter { calendar.isDate($0.start, inSameDayAs: tomorrow) }.map(
          greetingItem))
      butlerDayCache = (cacheKey, day)
      return day
    }

    package func offlineAgenda() -> OfflineAgenda {
      let now = runtime.now()
      let calendar = runtime.calendar
      let today = calendar.startOfDay(for: now)
      guard calendarService.isReady, let context = container?.mainContext,
        let end = calendar.date(byAdding: .day, value: OfflineAgenda.dayCount, to: today),
        let tasks = try? context.fetch(
          FetchDescriptor<OneTask>(predicate: #Predicate { !$0.isDone })),
        let events = try? context.fetch(
          FetchDescriptor<OneEvent>(predicate: #Predicate { $0.start < end })),
        let alarms = try? context.fetch(
          FetchDescriptor<OneAlarm>(predicate: #Predicate { $0.isOn }))
      else { return OfflineAgenda(isComplete: false) }
      let (all, settledIDs) = buildItemsAndSettled(
        tasks: tasks, events: events, alarms: alarms, now: now, calendar: calendar,
        dayCount: OfflineAgenda.dayCount, includeTravel: false)
      var items = NextItems.removingSettled(all, settledIDs: settledIDs).items.filter {
        $0.kind == .reminder || !calendar.isDate($0.start, inSameDayAs: now)
          || NextItems.isLeft($0, now: now, calendar: calendar)
      }.map { item in
        let kind: ButlerGreeting.Item.Kind =
          switch item.kind {
          case .event: .event
          case .alarm: .alarm
          case .reminder: .reminder
          }
        return OfflineAgenda.Item(
          title: item.title, start: item.start, kind: kind, hasTime: !item.isAllDay,
          continues: item.startedEarlier == true)
      }
      var overdue: [OfflineAgenda.Item] = []
      for task in tasks {
        guard let due = task.due, due < end else { continue }
        let timed = UpNextLive.timedDue(due, isDone: false, calendar: calendar) != nil
        guard due < today || !timed else { continue }
        if let focus, let id = focus.identity(of: task, reminders: reminders),
          focus.activeSettledIdentities(on: max(due, today), calendar: calendar).contains(id)
        {
          continue
        }
        let item = OfflineAgenda.Item(
          title: task.title, start: due, kind: .reminder, hasTime: timed)
        if due < today { overdue.append(item) } else { items.append(item) }
      }
      return OfflineAgenda(items: items, overdue: overdue)
    }

    private func storeContents() -> ([OneTask], [OneEvent], [OneAlarm])? {
      guard let context = container?.mainContext else { return nil }
      let tasks =
        (try? context.fetch(FetchDescriptor<OneTask>(predicate: #Predicate { !$0.isDone }))) ?? []
      let events = (try? context.fetch(FetchDescriptor<OneEvent>())) ?? []
      let alarms = (try? context.fetch(FetchDescriptor<OneAlarm>())) ?? []
      return (tasks, events, alarms)
    }
  }
#endif
