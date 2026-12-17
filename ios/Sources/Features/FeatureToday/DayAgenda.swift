#if os(iOS)
  import One
  import TodayPlannerUI
  import TodayCore
  import TodayShared
  import TodayData
  import TodayPlatform
  import TodayDesignSystem
  import SwiftUI
  import SwiftData
  import UIKit

  package struct DayAgenda: View {
    private let actions: PlannerActions
    private let calendar: any CalendarService
    private let timers: any TimerService
    private let reminders: any ReminderService
    private let ledger: Ledger
    private let travel: any TravelTimeProviding
    private let showsUndoToast: Bool
    private let workTimers: [UUID: PersistentIdentifier]
    @Environment(PlannerPresentation.self) private var presentation
    @Binding var day: Date
    @Binding private var nowRequest: Bool
    /// Opens the Timer tab (a tap on a running timer's row).
    let openTimer: @MainActor () -> Void
    let openTask: @MainActor (OneTask) -> Void
    let openEvent: @MainActor (OneEvent) -> Void
    let openAlarm: @MainActor (OneAlarm) -> Void
    /// Opens "Tidy overdue" for these reminders (a preview; nothing changes until Apply). Nil hides the button.
    let openTidy: (@MainActor ([OneTask]) -> Void)?
    let openAlarms: (@MainActor () -> Void)?
    let lookAhead: (@MainActor () -> Void)?

    package init(
      day: Binding<Date>, nowRequest: Binding<Bool> = .constant(false),
      openTask: @escaping @MainActor (OneTask) -> Void,
      openEvent: @escaping @MainActor (OneEvent) -> Void,
      openAlarm: @escaping @MainActor (OneAlarm) -> Void,
      openTimer: @escaping @MainActor () -> Void, actions: PlannerActions,
      calendar: any CalendarService, timers: any TimerService, reminders: any ReminderService,
      ledger: Ledger, travel: any TravelTimeProviding, presentation: PlannerPresentation,
      showsUndoToast: Bool = false,
      openTidy: (@MainActor ([OneTask]) -> Void)? = nil,
      openAlarms: (@MainActor () -> Void)? = nil, lookAhead: (@MainActor () -> Void)? = nil,
      workTimers: [UUID: PersistentIdentifier] = [:]
    ) {
      self.actions = actions
      self.calendar = calendar
      self.timers = timers
      self.reminders = reminders
      self.ledger = ledger
      self.travel = travel
      self.showsUndoToast = showsUndoToast
      _now = State(initialValue: presentation.now)
      _showsAlarms = AppStorage(
        wrappedValue: true, SettingsKey.showAlarms, store: presentation.defaults)
      _showsWeather = AppStorage(
        wrappedValue: Preferences.weatherSummary, Preferences.weatherSummaryKey,
        store: presentation.defaults)
      _showsSettle = AppStorage(
        wrappedValue: Preferences.showSettle, Preferences.showSettleKey,
        store: presentation.defaults)
      _showsFreeTime = AppStorage(
        wrappedValue: Preferences.showFreeTime, Preferences.showFreeTimeKey,
        store: presentation.defaults)
      _showsTimeRibbon = AppStorage(
        wrappedValue: Preferences.showTimeRibbon, Preferences.showTimeRibbonKey,
        store: presentation.defaults)
      _freeRowMinutes = AppStorage(
        wrappedValue: Preferences.freeRowMinutes, Preferences.freeRowMinutesKey,
        store: presentation.defaults)
      _day = day
      _nowRequest = nowRequest
      self.openTask = openTask
      self.openEvent = openEvent
      self.openAlarm = openAlarm
      self.openTimer = openTimer
      self.openTidy = openTidy
      self.openAlarms = openAlarms
      self.lookAhead = lookAhead
      self.workTimers = workTimers
    }

    @Query(sort: \OneEvent.start) private var events: [OneEvent]
    @Query(sort: \OneTask.createdAt) private var tasks: [OneTask]
    @Query private var alarms: [OneAlarm]
    @AppStorage(SettingsKey.showAlarms) private var showsAlarms = true
    @AppStorage(Preferences.weatherSummaryKey) private var showsWeather = Preferences.weatherSummary
    @AppStorage(Preferences.showSettleKey) private var showsSettle = Preferences.showSettle
    @AppStorage(Preferences.showFreeTimeKey) private var showsFreeTime = Preferences.showFreeTime
    @AppStorage(Preferences.showTimeRibbonKey) private var showsTimeRibbon = Preferences
      .showTimeRibbon
    @AppStorage(Preferences.freeRowMinutesKey) private var freeRowMinutes = Preferences
      .freeRowMinutes
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(WeatherModel.self) private var weather
    private var currentCalendar: Calendar {
      Preferences.firstWeekdayChoice(presentation.defaults).calendar(base: presentation.calendar)
    }

    private static let focusIdentityEncoder = JSONEncoder()

    private struct ObserveKey: Hashable {
      let dayStart: Date
      let scheduleDigest: Int
      let calendarVersion: Int
    }

    private struct HistoryKey: Hashable {
      let dayStart: Date
      let isPastDay: Bool
      let active: Bool
      let scheduleDigest: Int
      let calendarVersion: Int
      let activityRevision: Int
    }

    private struct ResolvedSettled {
      let record: FocusRecord
      let target: FocusTarget
      let isAvailable: Bool
      let canDelete: Bool
    }

    @State private var showsAllOverdue = false
    /// Refreshed every minute for the Now line and time-dependent timeline content.
    @State private var now: Date
    /// A repeating system event whose Delete is waiting for "this event or the series?".
    @State private var pendingDelete: CalEntry?
    @State private var timeRequest: TimelineMoveRequest?
    @State private var pendingTime: Date?
    @State private var timeError: String?
    @State private var timeBusy = false
    @State private var drag = TimelineDragModel()
    @State private var frozenDayItems: DayItems?
    @State private var retryTime: Date?
    /// What Activity says happened on `day` (past days only), and the day it was read for.
    @State private var history = DayHistory()
    @State private var historyDay: Date?
    @State private var historyRevision = 0
    @State private var lastObservedKey: ObserveKey?
    @Environment(\.findTime) private var findTime
    @State private var freeChoice: FreeTimeChoice?
    @State private var settledOpen = false
    @State private var viewport = TimelineViewport()
    @State private var picked: AnyHashable?
    @Environment(\.modelContext) private var context
    @Environment(UndoToast.self) private var toast: UndoToast?

    package var body: some View {
      let cal = currentCalendar
      let dayStart = cal.startOfDay(for: day)
      let todayStart = cal.startOfDay(for: now)
      let isPast = dayStart < todayStart
      let isToday = dayStart == todayStart
      let settlesDay = SettleGate.applies(to: day, now: now, calendar: cal)
      let settledIDs =
        settlesDay ? actions.focus.activeSettledIdentities(on: day, calendar: cal) : []
      let settledRecords =
        settlesDay && showsSettle && !settledIDs.isEmpty
        ? actions.focus.activeRecords(on: day, calendar: cal).filter { $0.state == .settled }
        : []
      let digest = scheduleDigest
      let observeKey = ObserveKey(
        dayStart: dayStart, scheduleDigest: digest, calendarVersion: calendar.version)
      let historyKey = HistoryKey(
        dayStart: dayStart, isPastDay: isPast, active: scenePhase == .active,
        scheduleDigest: digest, calendarVersion: calendar.version,
        activityRevision: historyRevision)
      ScrollViewReader { proxy in
        let dayItems =
          frozenDayItems
          ?? items(
            on: day, now: now, calendar: cal, isPast: isPast, isToday: isToday,
            settlesDay: settlesDay, settledIDs: settledIDs)
        let plan = makePlan(dayItems, isToday: isToday)
        let rows = timelineRows(plan)
        let marks = showsTimeRibbon && !isPast ? ribbonMarks(plan, isToday: isToday) : []
        let currentOverdue =
          isToday
          ? overdue(calendar: cal, settlesDay: settlesDay, settledIDs: settledIDs) : []
        VStack(spacing: 0) {
          if !marks.isEmpty {
            ribbon(plan, marks: marks, isToday: isToday, calendar: cal, proxy: proxy)
          }
          list(
            items: dayItems, rows: rows, overdue: currentOverdue, dayStart: dayStart,
            isPast: isPast, isToday: isToday, settlesDay: settlesDay,
            settledIDs: settledIDs, settledRecords: settledRecords, calendar: cal
          )
          .contentMargins(
            .bottom, isToday ? TodayTimeline.continuationHeight : 0, for: .scrollContent
          )
          .overlay(alignment: .bottom) {
            if isToday {
              TodayContinuation(
                viewport: viewport, disabled: drag.session != nil || timeBusy
              ) { id in
                withAnimation(reduceMotion ? nil : .snappy) {
                  proxy.scrollTo(id, anchor: .top)
                }
              }
            }
          }
        }
        .overlay(alignment: .bottom) {
          if showsUndoToast { UndoToastView() }
        }
        .onAppear { refreshClock() }
        .onChange(of: workTimers) { _, _ in refreshClock() }
        .onChange(of: workTimers.isEmpty ? [] : timers.timers) { _, _ in refreshClock() }
        .task(id: nowRequest) {
          guard nowRequest else { return }
          refreshClock()
          guard currentCalendar.isDate(day, inSameDayAs: now) else { return }
          withAnimation(reduceMotion ? nil : .snappy) {
            proxy.scrollTo(TimelineItem.nowID, anchor: UnitPoint(x: 0.5, y: 0.22))
          }
          nowRequest = false
        }
        .onChange(of: day) { _, _ in
          picked = nil
          settledOpen = false
          showsAllOverdue = false
          timeRequest = nil
          pendingTime = nil
          drag.end()
          frozenDayItems = nil
          retryTime = nil
        }
        .onChange(of: marks.isEmpty ? [:] : timelineSpans(rows), initial: true) { _, spans in
          viewport.setSpans(spans)
        }
        .onChange(of: continuationIDs(rows, isToday: isToday), initial: true) { _, ids in
          viewport.setUpcoming(ids)
        }
        .onChange(of: settledIDs.isEmpty) { _, empty in
          if empty { settledOpen = false }
        }
      }
      .overlay { TimelineDragOverlay(model: drag).allowsHitTesting(false) }
      .onChange(of: scenePhase) { _, phase in
        if phase == .active { refreshClock() }
      }
      .onReceive(NotificationCenter.default.publisher(for: ledger.activity.didChange)) { _ in
        let c = currentCalendar
        if c.startOfDay(for: day) < c.startOfDay(for: now) {
          historyRevision += 1
        }
      }
      .task(id: observeKey) {
        guard lastObservedKey != observeKey else { return }
        lastObservedKey = observeKey
        observePlans(calendar: cal)
      }
      // Re-read when the day changes, the app comes back (the outbox brings in alarm stops) or a reminder changes.
      .task(id: historyKey) {
        await loadHistory(dayStart: dayStart, isPast: isPast, calendar: cal)
      }
      .alert(
        "Calendar may notify attendees",
        isPresented: Binding(
          get: { pendingTime != nil }, set: { if !$0 { pendingTime = nil } })
      ) {
        Button("Cancel", role: .cancel) { pendingTime = nil }
        Button("Move this occurrence") {
          if let date = pendingTime { submitTime(date) }
          pendingTime = nil
        }
      } message: {
        Text(
          "Updates may be sent to \(timeRequest?.attendees ?? 0) attendees. Undo may send another update."
        )
      }
      .alert(
        "Couldn't change time",
        isPresented: Binding(
          get: { timeError != nil }, set: { if !$0 { timeError = nil } })
      ) {
        if let date = retryTime {
          Button("Try again") {
            timeError = nil
            submitTime(date)
          }
        }
        Button("Close", role: .cancel) { timeError = nil }
      } message: {
        Text(timeError ?? "")
      }
      .environment(actions)
      .defaultAppStorage(presentation.defaults)
      .task(id: [showsWeather, isToday, scenePhase == .active]) {
        weather.update(enabled: showsWeather && isToday && scenePhase == .active)
      }
      .onDisappear {
        weather.update(enabled: false)
      }
      .task {
        while !Task.isCancelled {
          let seconds = presentation.now.timeIntervalSinceReferenceDate.truncatingRemainder(
            dividingBy: 60)
          let delay = max(0.5, 60 - (seconds < 0 ? seconds + 60 : seconds) + 0.1)
          do { try await Task.sleep(for: .seconds(delay)) } catch { break }
          refreshClock()
          let c = currentCalendar
          if !Task.isCancelled, showsWeather, c.isDate(day, inSameDayAs: now),
            scenePhase == .active
          {
            weather.update(enabled: true)
          }
        }
      }
    }

    private func refreshClock() {
      let cal = currentCalendar
      let next = presentation.now
      if !cal.isDate(next, inSameDayAs: now) {
        settledOpen = false
        picked = nil
      }
      day = presentation.runtime.refreshedTodayDay(day, previousNow: now, now: next)
      now = next
    }

    private var scheduleDigest: Int {
      var h = Hasher()
      for task in tasks {
        h.combine(task.title)
        h.combine(task.due)
        h.combine(task.isDone)
      }
      for event in events {
        h.combine(event.title)
        h.combine(event.start)
      }
      for alarm in alarms {
        h.combine(alarm.label)
        h.combine(alarm.hour)
        h.combine(alarm.minute)
        h.combine(alarm.isOn)
      }
      return h.finalize()
    }

    /// Reads the day's history from the Activity store: indexed, paged day-range queries (`DayHistory.loadAsync`). Read-only.
    private func loadHistory(dayStart start: Date, isPast: Bool, calendar cal: Calendar) async {
      guard isPast, let store = ledger.activity.store else {
        if historyDay != nil || !history.facts.isEmpty {
          history = DayHistory()
          historyDay = nil
        }
        return
      }
      ledger.activity.recorder.flush()
      let loaded =
        (try? await DayHistory.loadAsync(
          from: store, day: start, calendar: cal, shownLive: [], reopened: [],
          key: Ledger.comparisonKey)) ?? DayHistory()
      guard !Task.isCancelled, cal.startOfDay(for: day) == start else { return }
      history = loaded
      historyDay = start
    }

    /// Capture only occurrences actually loaded for the viewed date. No claim of daily background coverage.
    private func observePlans(calendar cal: Calendar) {
      let local = events.filter { $0.externalID == nil || !calendar.usesSystemEventSnapshots }
      var observations: [PlanObservation] = []
      func append(
        _ title: String, _ kind: String, _ ref: String?, _ start: Date,
        _ end: Date? = nil, _ allDay: Bool = false
      ) {
        guard let ref else { return }
        observations.append(
          PlanObservation(
            title: title, kind: kind, reference: Ledger.comparisonKey(ref),
            start: start, end: end, allDay: allDay))
      }
      for event in local {
        for start in event.occurs(on: day, calendar: cal) {
          append(
            event.title, "event", Ledger.ref(event.persistentModelID), start,
            start.addingTimeInterval(event.duration), event.isAllDay)
        }
      }
      for event in calendar.events(on: day, excluding: Set(local.compactMap(\.externalID))) {
        // Resolve the existing normalized source identity; a transient EventKit ID is not identity.
        if case .available(let identity) = calendar.cachedFocusIdentity(
          externalID: event.eventIdentifier, occurrence: event.start),
          let bytes = try? Self.focusIdentityEncoder.encode(identity),
          let ref = String(data: bytes, encoding: .utf8)
        {
          append(event.title, "event", ref, event.start, event.end, event.isAllDay)
        }
      }
      for task in tasks where !task.isDone {
        if let due = task.due, cal.isDate(due, inSameDayAs: day) {
          append(
            task.title, "task", Ledger.ref(task.persistentModelID), due, nil,
            !plannerDueHasTime(task, calendar: presentation.calendar))
        }
      }
      for ring in CalendarAlarms.occurrences(
        of: alarms.map(\.spec), on: day, now: now, calendar: cal)
      {
        let alarm = alarms[ring.index]
        append(alarm.label, "alarm", alarm.alarmKitID?.uuidString, ring.date)
      }
      guard !observations.isEmpty else { return }
      ledger.activity.observePlans(observations, calendar: cal)
    }

    private var nextAlarm: AlarmPlan.NextAlarm? {
      AlarmPlan.nextAlarm(
        rings: alarms.map { $0.nextRing(now: now) }, now: now)
    }

    private func nextAlarmLine(
      _ next: AlarmPlan.NextAlarm, calendar cal: Calendar, open: @escaping @MainActor () -> Void
    ) -> some View {
      let text = AlarmPlan.nextAlarmLine(next, now: now, calendar: cal)
      return Button(action: open) {
        HStack(spacing: 6) {
          Image(systemName: "alarm.fill").font(.caption2).foregroundStyle(.tint)
          Text(text).font(.footnote).foregroundStyle(.secondary).monospacedDigit()
          Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
            .foregroundStyle(.tertiary)
        }
        .frame(minHeight: ButtonConfiguration.minimumHitSize)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(text)
      .accessibilityAddTraits(.isButton)
      .accessibilityHint("Opens Alarms")
      .accessibilityIdentifier("today.nextAlarm")
      .listRowSeparator(.hidden)
    }

    private func list(
      items: DayItems, rows: [TimelineItem], overdue: [OneTask], dayStart: Date, isPast: Bool,
      isToday: Bool, settlesDay: Bool, settledIDs: Set<FocusIdentity>,
      settledRecords: [FocusRecord], calendar cal: Calendar
    ) -> some View {
      List {
        if isToday, showsFreeTime, calendar.isReady, !calendar.isOn || calendar.hasAccess,
          let findTime
        {
          HourLine(items: items, now: now, calendar: cal, connected: calendar.isOn) {
            ledger.activity.record(ActivityEvents.screenOpen("today.hour"))
            if let lookAhead, !items.earlyTomorrow.isEmpty { lookAhead() } else { findTime(nil) }
          }
        }
        if isToday {
          TodayTimerRows(controller: timers, open: openTimer) { timer in
            guard let id = workTimers[timer.id],
              let task = tasks.first(where: { !$0.isDeleted && $0.persistentModelID == id }),
              !task.isDone,
              !isHidden(target(task), settlesDay: settlesDay, settledIDs: settledIDs)
            else { return nil }
            var resuming: WorkReturn?
            if timer.isPaused, calendar.isReady, !calendar.isOn || calendar.hasAccess,
              let dayEnd = cal.dateInterval(of: .day, for: now)?.end
            {
              resuming = WorkReturn(
                timer: timer, now: now, dayEnd: dayEnd, busy: items.busy,
                deadline: plannerDueHasTime(task, calendar: cal) ? task.due : nil,
                occupied: items.work?.occupied)
            }
            return (task.title, resuming, { openTask(task) })
          }
        }
        if isToday, let openAlarms, let next = nextAlarm {
          nextAlarmLine(next, calendar: cal, open: openAlarms)
        }
        if isToday, showsWeather, weather.isAvailable {
          if let snapshot = weather.snapshot {
            TodayWeatherLine(snapshot: snapshot)
          } else if weather.state == .loading {
            Text("Loading weather…")
              .font(.footnote).foregroundStyle(.secondary)
              .accessibilityIdentifier("weather.loading")
              .listRowSeparator(.hidden)
          } else if weather.state == .locationDenied || weather.state == .unavailable {
            Button {
              if weather.state == .locationDenied,
                let url = URL(string: UIApplication.openSettingsURLString)
              {
                UIApplication.shared.open(url)
              } else {
                weather.update(enabled: true, force: true)
              }
            } label: {
              Label(
                weather.state == .locationDenied
                  ? "Allow location for weather" : "Weather unavailable · Try again",
                systemImage: "cloud"
              )
              .font(.footnote).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("weather.retry")
            .listRowSeparator(.hidden)
          }
        }
        if settlesDay, let error = actions.focus.errorMessage {
          Text(error).font(.footnote).foregroundStyle(.secondary)
        }
        if !overdue.isEmpty { overdueSection(overdue, calendar: cal) }
        if !items.allDay.isEmpty || !items.externalAllDay.isEmpty {
          Section {
            AgendaHeader(title: "All day")
              .accessibilityAddTraits(.isHeader)
              .listRowSeparator(.hidden)
            ForEach(items.allDay) { item in
              EventRow(
                event: item.event, start: item.start, pendingDelete: $pendingDelete,
                open: openEvent, calendar: calendar, travel: travel,
                attention: attention(
                  target(item.event, start: item.start), canDelete: canDelete(item.event),
                  calendar: cal)
              )
            }
            ForEach(items.externalAllDay) {
              ExternalEventRow(
                event: $0, pendingDelete: $pendingDelete, calendar: calendar, travel: travel,
                attention: attention(target($0), canDelete: canDelete($0), calendar: cal)
              )
            }
          }
        }
        if !items.anytime.isEmpty {
          AnytimeLabel(title: isToday ? "Anytime today" : "Anytime")
          ForEach(items.anytime) { task in
            TaskRow(
              task: task, compact: true, agendaDay: day, onDelete: { requestDelete(task) },
              open: openTask,
              attention: attention(target(task), canDelete: canDelete(task), calendar: cal)
            )
          }
        }
        timelineContent(items, rows: rows, dayStart: dayStart, isPast: isPast, calendar: cal)
        settledSection(settlesDay: settlesDay, settledRecords: settledRecords)
      }
      .listStyle(.plain)
      .transaction(value: settledIDs) { transaction in
        if settlesDay { transaction.animation = nil }
      }
      .animation(reduceMotion ? nil : .snappy, value: items.timeline.map(\.start))
      .environment(\.defaultMinListRowHeight, 0)
      .listSectionSpacing(0)
      .scrollContentBackground(.hidden)
      .onGeometryChange(for: CGRect.self) {
        $0.frame(in: .global)
      } action: { frame in
        viewport.setList(frame, footer: isToday ? TodayTimeline.continuationHeight : 0)
      }
      .pullToAsk()
      .background {
        TimelineHoldDragInstaller(
          model: drag,
          canLift: { canLift(at: $0, rows: rows, isPast: isPast, calendar: cal) },
          touched: {},
          began: { beginDrag(at: $0, calendar: cal) },
          ended: { endDrag(cancelled: $0) })
      }
      .entryDeleteDialog($pendingDelete)
      .sheet(item: $freeChoice) { freeSheet($0) }
    }

    private func timelineSpans(_ rows: [TimelineItem]) -> [AnyHashable: DateInterval] {
      var spans: [AnyHashable: DateInterval] = [:]
      for item in rows { spans[item.id] = item.span }
      return spans
    }

    private func continuationIDs(_ rows: [TimelineItem], isToday: Bool) -> [AnyHashable] {
      guard isToday else { return [] }
      return rows.compactMap { item in
        guard item.start >= now, item.isPlanned, !timelineEntry(item).isDone else { return nil }
        return item.id
      }
    }

    @ViewBuilder
    private func timelineContent(
      _ items: DayItems, rows: [TimelineItem], dayStart: Date, isPast: Bool, calendar cal: Calendar
    ) -> some View {
      if isPast {
        ForEach(rows) { item in
          dayItemRow(item, isPast: true, calendar: cal)
            .listRowBackground(Color.clear)
        }
        if historyDay == dayStart {
          ForEach(history.facts.filter(\.isPrimary)) { fact in
            HistoricalFactRow(fact: fact, todayStyle: true)
              .listRowBackground(Color.clear)
          }
          let changes = history.facts.filter { !$0.isPrimary }
          if !changes.isEmpty {
            DisclosureGroup("Changes (\(changes.count))") {
              ForEach(changes) { fact in HistoricalFactRow(fact: fact, todayStyle: true)
              }
            }
          }
          if history.facts.isEmpty, rows.isEmpty, items.allDay.isEmpty, items.externalAllDay.isEmpty
          {
            Text("No recorded actions").foregroundStyle(.secondary)
          }
        }
      } else {
        if items.allDay.isEmpty, items.externalAllDay.isEmpty, items.anytime.isEmpty,
          !rows.contains(where: \.isPlanned)
        {
          Text("Nothing planned").foregroundStyle(.secondary)
            .listRowSeparator(.hidden)
        }
        ForEach(rows) { item in
          dayItemRow(item, isPast: isPast, calendar: cal)
            .modifier(drag.frameReader(item.id, viewport: viewport))
            .listRowBackground(Color.clear)
        }
      }
    }

    private func timelineRows(_ plan: DayPlan) -> [TimelineItem] {
      guard let session = drag.session else { return shownRows(plan) }
      var rows = session.anchors
      rows.insert(session.item, at: session.stops[drag.stopIndex].index)
      return rows
    }

    private func shownRows(_ plan: DayPlan) -> [TimelineItem] {
      plan.rows.map { row in
        switch row {
        case .item(let index): plan.planned[index]
        case .free(let index): .gap(plan.free[index])
        case .now: .nowMarker(now)
        }
      }
    }

    private func makePlan(_ items: DayItems, isToday: Bool) -> DayPlan {
      let planned = items.timeline.filter(\.isPlanned)
      let free = items.timeline.compactMap { item -> DateInterval? in
        if case .gap(let gap) = item { return gap }
        return nil
      }
      let marks = planned.map(timelineEntry)
      let current = isToday ? now : nil
      return DayPlan(
        planned: planned, free: free, marks: marks,
        rows: TodayTimeline.rows(items: marks, free: free, now: current))
    }

    private func timelineEntry(_ item: TimelineItem) -> TodayTimeline.Item {
      switch item {
      case .event(let event, let start):
        TodayTimeline.Item(
          start: start, end: start.addingTimeInterval(event.duration), kind: .event)
      case .external(let event):
        TodayTimeline.Item(start: event.start, end: max(event.start, event.end), kind: .event)
      case .due(let task):
        TodayTimeline.Item(
          start: item.start, kind: .reminder, isDone: task.isDone)
      case .alarm(_, let date, _): TodayTimeline.Item(start: date, kind: .alarm)
      case .gap(let gap): TodayTimeline.Item(start: gap.start, kind: .reminder)
      case .nowMarker(let date): TodayTimeline.Item(start: date, kind: .reminder)
      }
    }

    private func ribbonMarks(_ plan: DayPlan, isToday: Bool) -> [DayRibbon.Mark] {
      let current = isToday ? now : nil
      return zip(plan.planned, plan.marks).filter {
        !TodayTimeline.isHidden($0.1, now: current)
      }.map { item, entry in
        let repeats: Bool = if case .due(let task) = item { task.repeats != nil } else { false }
        return DayRibbon.Mark(
          start: entry.start, end: entry.end, kind: entry.kind, repeats: repeats,
          faded: entry.isDone, late: TodayTimeline.isOpenPast(entry, now: current))
      }
    }

    private func ribbon(
      _ plan: DayPlan, marks: [DayRibbon.Mark], isToday: Bool, calendar cal: Calendar,
      proxy: ScrollViewProxy
    ) -> some View {
      let current = isToday ? now : nil
      let targets = ribbonTargets(plan)
      return DayRibbon(
        marks: marks, range: TodayTimeline.ribbonRange(items: plan.marks, day: day, calendar: cal),
        calendar: cal, now: current, viewport: viewport,
        label: {
          $0.plannerFormatted(date: .omitted, time: .shortened, runtime: presentation.runtime)
        },
        pick: { pick($0, animated: $1, targets: targets, proxy: proxy) },
        showNow: {
          withAnimation(reduceMotion ? nil : .snappy) {
            proxy.scrollTo(TimelineItem.nowID, anchor: .center)
          }
        }
      )
      .padding(.horizontal, 16)
      .disabled(drag.session != nil || timeBusy)
    }

    private struct RibbonTarget {
      let id: AnyHashable
      let span: DateInterval
    }

    private func ribbonTargets(_ plan: DayPlan) -> [RibbonTarget] {
      shownRows(plan).compactMap { item in
        item.span.map { RibbonTarget(id: item.id, span: $0) }
      }
    }

    private func pick(
      _ date: Date, animated: Bool, targets: [RibbonTarget], proxy: ScrollViewProxy
    ) -> Bool {
      guard let index = TodayTimeline.scrollTarget(for: date, in: targets.map(\.span)) else {
        return false
      }
      let id = targets[index].id
      let changed = id != picked
      guard changed || animated else { return false }
      if changed { picked = id }
      withAnimation(animated && !reduceMotion ? .snappy : nil) {
        proxy.scrollTo(id, anchor: .top)
      }
      return changed
    }

    @ViewBuilder
    private func dayItemRow(_ item: TimelineItem, isPast: Bool, calendar cal: Calendar) -> some View
    {
      if !isPast, dragTiming(item, calendar: cal) != nil {
        timelineRow(item, on: day, isPast: isPast, calendar: cal)
          .environment(\.agendaTimeEdit, { editTime(item) })
          .accessibilityAction(named: "Change time") { editTime(item) }
          .modifier(TimelineDragRowChrome(model: drag, id: item.id))
          .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12))
          .listRowSeparator(.hidden)
          .disabled(timeBusy)
      } else {
        timelineRow(item, on: day, isPast: isPast, calendar: cal)
      }
    }

    private func canLift(
      at point: CGPoint, rows: [TimelineItem], isPast: Bool, calendar cal: Calendar
    ) -> Bool {
      guard let id = dragHit(at: point, isPast: isPast),
        let item = rows.first(where: { $0.id == id })
      else {
        return false
      }
      return dragTiming(item, calendar: cal) != nil
    }

    private func dragHit(at point: CGPoint, isPast: Bool) -> AnyHashable? {
      guard !isPast, !timeBusy, pendingTime == nil else { return nil }
      return drag.rowID(at: point)
    }

    private func beginDrag(at point: CGPoint, calendar cal: Calendar) -> Bool {
      let dayStart = cal.startOfDay(for: day)
      let todayStart = cal.startOfDay(for: now)
      let isPast = dayStart < todayStart
      let isToday = dayStart == todayStart
      guard let id = dragHit(at: point, isPast: isPast) else { return false }
      let settlesDay = SettleGate.applies(to: day, now: now, calendar: cal)
      let settledIDs =
        settlesDay ? actions.focus.activeSettledIdentities(on: day, calendar: cal) : []
      let items = items(
        on: day, now: now, calendar: cal, isPast: isPast, isToday: isToday,
        settlesDay: settlesDay, settledIDs: settledIDs)
      let plan = makePlan(items, isToday: isToday)
      let others = shownRows(plan).filter { if case .gap = $0 { false } else { true } }
      guard let originalIndex = others.firstIndex(where: { $0.id == id }) else { return false }
      let item = others[originalIndex]
      guard let timing = dragTiming(item, calendar: cal) else { return false }
      prepareTime(item, timing: timing)
      guard timeRequest != nil else { return false }
      var anchors = others
      anchors.remove(at: originalIndex)
      let stops = TimelineDropPlan.stops(
        anchors: anchors.map(\.dropAnchor), originalIndex: originalIndex, timing: timing, day: day,
        calendar: cal
      )
      guard let original = stops.firstIndex(where: { $0.index == originalIndex }) else {
        return false
      }
      frozenDayItems = items
      return drag.begin(
        TimelineDragModel.Session(
          item: item, timing: timing, anchors: anchors, stops: stops, originalStop: original,
          row: AnyView(timelineRow(item, on: day, isPast: isPast, calendar: cal)),
          overlaps: { date in
            anchors.contains { $0.overlaps(date, timing: timing) }
          }),
        at: point, reduceMotion: reduceMotion)
    }

    private func endDrag(cancelled: Bool) {
      drag.release(cancelled: cancelled, reduceMotion: reduceMotion) { target in
        guard let target, timeRequest != nil else {
          finishDrag()
          return
        }
        if (timeRequest?.attendees ?? 0) > 0 {
          pendingTime = target
          finishDrag()
        } else {
          // The frozen list holds the new order until the source has saved, so nothing jumps back.
          submitTime(target, then: finishDrag)
        }
      }
    }

    private func finishDrag() {
      drag.end()
      frozenDayItems = nil
    }

    @ViewBuilder
    private func timelineRow(
      _ item: TimelineItem, on rowDay: Date, isPast: Bool, calendar cal: Calendar
    ) -> some View {
      switch item {
      case .event(let event, let start):
        EventRow(
          event: event, start: start, pendingDelete: $pendingDelete, open: openEvent,
          calendar: calendar, travel: travel,
          attention: attention(
            target(event, start: start), canDelete: canDelete(event), on: rowDay, calendar: cal)
        )
      case .external(let e):
        ExternalEventRow(
          event: e, pendingDelete: $pendingDelete, calendar: calendar, travel: travel,
          attention: attention(target(e), canDelete: canDelete(e), on: rowDay, calendar: cal)
        )
      case .due(let task):
        TaskRow(
          task: task, showsTime: true, time: task.due, compact: true, agendaDay: rowDay,
          onDelete: { requestDelete(task) }, open: openTask,
          attention: attention(target(task), canDelete: canDelete(task), on: rowDay, calendar: cal)
        )
      case .alarm(let alarm, let date, let stoppedAt):
        AlarmMarkRow(
          alarm: alarm, date: date, open: openAlarm,
          attention: attention(
            target(alarm, fireDate: date), canDelete: true, on: rowDay, calendar: cal),
          onDelete: { _ = actions.delete(alarm, context: context, toast: toast) },
          stoppedAt: stoppedAt)
      case .gap(let free):
        FreeRow(free: free) { openFree(free, from: "today.freeRow", isPast: isPast) }
      case .nowMarker(let date):
        NowRow(date: date).id(TimelineItem.nowID)
      }
    }

    private func dragTiming(_ item: TimelineItem, calendar cal: Calendar) -> TimelineDragTime? {
      let duration: TimeInterval
      switch item {
      case .event(let event, let start):
        duration = TimeInterval(event.durationMinutes * 60)
        guard start.addingTimeInterval(duration) > now else { return nil }
      case .external(let event):
        guard event.end > now else { return nil }
        duration = event.end.timeIntervalSince(event.start)
      case .due(let task):
        guard !task.isDone else { return nil }
        duration = 0
      case .alarm(_, _, let stopped):
        guard stopped == nil else { return nil }
        duration = 0
      default: return nil
      }
      let minimum: Date?
      var maximum: Date?
      if case .due = item {
        // Midnight is the existing date-only sentinel, not a representable timed deadline.
        minimum = cal.startOfDay(for: day).addingTimeInterval(60)
      } else if case .alarm(let alarm, _, _) = item, alarm.weekdays.isEmpty {
        // The existing AlarmKit relative model can represent only the next matching clock time.
        let minute = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970 / 60) * 60)
        minimum = minute.addingTimeInterval(60)
        maximum = cal.date(byAdding: .day, value: 1, to: minute)
      } else {
        minimum = nil
      }
      return TimelineDragTime(
        original: item.start, day: day, duration: duration,
        calendar: cal, minimumStart: minimum, maximumStart: maximum)
    }

    private func editTime(_ item: TimelineItem) {
      switch item {
      case .due(let task): openTask(task)
      case .event(let event, _): openEvent(event)
      case .alarm(let alarm, _, _): openAlarm(alarm)
      case .external(let event):
        (calendar as? any NativeCalendarService)?.edit(
          identifier: event.eventIdentifier, start: event.start, end: event.end, onComplete: nil)
      default: break
      }
    }

    private func prepareTime(_ item: TimelineItem, timing: TimelineDragTime) {
      timeRequest = nil
      retryTime = nil
      guard timing.duration == 0 || timing.original <= timing.latest else {
        timeError = "This event continues into another day. Open its editor to change its time."
        return
      }
      do {
        switch item {
        case .due(let task):
          guard !task.isDone else { throw CocoaError(.userCancelled) }
          let snapshot = Ledger.snapshot(of: task)
          let apply: (Date) throws -> AttachedReminderActions.Receipt
          if snapshot.repeatRule != nil {
            let move = try ReminderOccurrenceMove(
              series: task, expected: snapshot, context: context, reminders: reminders,
              ledger: ledger, runtime: presentation.runtime)
            apply = { try move.apply(to: $0) }
          } else {
            // A native repeat rule may be richer than the local model. Reject only this drag path.
            _ = try reminders.prepareOccurrenceMove(task, expected: snapshot)
            apply = { date in
              try actions.applyAttachedReminder(
                .move(date), task: task, expected: snapshot, context: context, actor: .you,
                channel: .app)
            }
          }
          timeRequest = TimelineMoveRequest(timing: timing) { date in
            let receipt = try apply(date)
            @MainActor func restore() {
              do { try receipt.undo() } catch {
                toast?.show(
                  "Couldn't restore reminder. " + error.localizedDescription, undo: restore)
              }
            }
            return restore
          }
        case .alarm(let alarm, _, _):
          guard alarm.weekdays.isEmpty else {
            timeError =
              "Repeating alarms use a weekly AlarmKit schedule. A single ring cannot be moved without changing later rings. Open the alarm for an explicit repeat edit."
            return
          }
          // Construct at release only after comparing the captured settings.
          let before = alarm.activitySnapshot
          let created = alarm.createdAt
          timeRequest = TimelineMoveRequest(timing: timing) { date in
            guard alarm.activitySnapshot == before, alarm.createdAt == created else {
              throw AttachedAlarmChange.Failure.changed
            }
            let change = try AttachedAlarmChange(alarm: alarm, edit: .move(date))
            let entry = try await actions.applyAttachedAlarm(
              change, context: context, actor: .you, channel: .app)
            @MainActor func restore() {
              Task { @MainActor in
                if let error = await actions.undo(entry, context: context) {
                  toast?.show("Couldn't restore alarm. " + error, undo: restore)
                }
              }
            }
            return restore
          }
        case .event(let event, let occurrence):
          guard let id = event.externalID else {
            prepareLocalTime(event, timing: timing)
            return
          }
          try prepareCalendarTime(id: id, occurrence: occurrence, timing: timing)
        case .external(let event):
          try prepareCalendarTime(
            id: event.eventIdentifier, occurrence: event.start, timing: timing)
        default: break
        }
      } catch CalendarMoveError.readOnly {
        timeError = "This calendar is read-only. Its events cannot be moved."
      } catch {
        timeError = "This item cannot be moved safely: " + error.localizedDescription
      }
    }

    private func prepareLocalTime(_ event: OneEvent, timing: TimelineDragTime) {
      let before = localEventSnapshot(event)
      timeRequest = TimelineMoveRequest(timing: timing) { date in
        guard !event.isDeleted, event.modelContext === context,
          localEventSnapshot(event) == before,
          try savedLocalEventMatches(event, snapshot: before)
        else {
          throw NSError(
            domain: "TimelineMove", code: 2,
            userInfo: [NSLocalizedDescriptionKey: "This event changed since the preview."])
        }
        let original = event.start
        let overrides = event.occurrenceOverrides
        if event.repeatRule != nil {
          event.occurrenceOverrides = OccurrenceTimes.moving(
            overrides, from: timing.original, to: date)
        } else {
          event.start = date
        }
        do { try context.save() } catch {
          event.start = original
          event.occurrenceOverrides = overrides
          throw error
        }
        let after = localEventSnapshot(event)
        let entry = ledger.record(
          .moved, kind: "event", title: event.title,
          before: ledger.timeLabel(timing.original), after: ledger.timeLabel(date),
          beforeDate: timing.original, afterDate: date, actor: .you, channel: .app,
          approval: .userMade, context: context)
        return {
          guard !event.isDeleted, event.modelContext === context,
            localEventSnapshot(event) == after,
            (try? savedLocalEventMatches(event, snapshot: after)) == true
          else {
            toast?.showNotice("Changed since. Open the event to check its time.")
            return
          }
          let afterOverrides = event.occurrenceOverrides
          event.start = original
          event.occurrenceOverrides = overrides
          do {
            try context.save()
            ledger.recordUndo(of: entry, channel: .app, context: context)
          } catch {
            event.start = event.repeatRule == nil ? date : original
            event.occurrenceOverrides = afterOverrides
            toast?.showNotice(error.localizedDescription)
          }
        }
      }
    }

    private func savedLocalEventMatches(_ event: OneEvent, snapshot: [String]) throws -> Bool {
      let reader = ModelContext(context.container)
      let saved = try reader.fetch(FetchDescriptor<OneEvent>()).first {
        $0.persistentModelID == event.persistentModelID
      }
      return saved.map { localEventSnapshot($0) == snapshot } ?? false
    }

    private func localEventSnapshot(_ event: OneEvent) -> [String] {
      [
        event.title, event.note, event.location ?? "", event.url ?? "",
        String(describing: event.busy),
        String(event.start.timeIntervalSince1970), String(event.durationMinutes),
        event.calendarName,
        String(describing: event.reminderOffsetMinutes), String(event.isAllDay),
        String(event.ringsAsAlarm),
        event.externalID ?? "", event.repeatRule ?? "",
        String(describing: event.occurrenceOverrides),
      ]
    }

    private func prepareCalendarTime(id: String, occurrence: Date, timing: TimelineDragTime) throws
    {
      let snapshot = try calendar.moveSnapshot(externalID: id, occurrence: occurrence)
      timeRequest = TimelineMoveRequest(timing: timing, attendees: snapshot.audience.attendeeCount)
      { date in
        var lastUndoReport: String?
        let result = ToolRegistry.apply(
          SystemMoveProposal(expected: snapshot, start: date), context: context,
          calendar: calendar, ledger: ledger, actor: .you, channel: .app,
          report: { message in
            lastUndoReport = message
            toast?.showNotice(message)
          })
        guard let undo = result.result.undo, result.moved != nil else {
          throw NSError(
            domain: "TimelineMove", code: 1,
            userInfo: [NSLocalizedDescriptionKey: result.result.replies.joined(separator: " ")])
        }
        @MainActor func restore() {
          undo.run()
          if undo.canRetry?() == true {
            toast?.show(lastUndoReport ?? "Couldn't restore event. Try Undo again.", undo: restore)
          }
        }
        return restore
      }
    }

    private func submitTime(_ date: Date, then finished: @escaping () -> Void = {}) {
      guard !timeBusy, let request = timeRequest else {
        finished()
        return
      }
      timeBusy = true
      retryTime = date
      Task { @MainActor in
        defer {
          timeBusy = false
          finished()
        }
        do {
          let time = date.plannerFormatted(
            date: .omitted, time: .shortened, runtime: presentation.runtime)
          try await request.apply(date, label: "Moved to \(time)", toast: toast)
          timeRequest = nil
          retryTime = nil
        } catch { timeError = error.localizedDescription }
      }
    }

    // MARK: One day's items

    private func items(
      on day: Date, now: Date, calendar cal: Calendar, isPast: Bool, isToday: Bool,
      settlesDay: Bool, settledIDs: Set<FocusIdentity>
    ) -> DayItems {
      let local = events.filter { $0.externalID == nil || !calendar.usesSystemEventSnapshots }
      let external = calendar.events(on: day, excluding: Set(local.compactMap(\.externalID)))
      var allDay: [DayItems.LocalAllDay] = []
      var timeline: [TimelineItem] = []
      var busy: [DateInterval] = []
      for e in local {
        let starts = e.occurs(on: day, calendar: cal)
        guard !starts.isEmpty else { continue }
        if e.isAllDay {
          let first = starts[0]
          if !isHidden(
            target(e, start: first), settlesDay: settlesDay, settledIDs: settledIDs)
          {
            allDay.append(DayItems.LocalAllDay(event: e, start: first))
          }
        } else {
          for start in starts {
            timeline.append(.event(e, start))
            if e.blocksTime { busy.append(DateInterval(start: start, duration: e.duration)) }
          }
        }
      }
      for e in external where !e.isAllDay {
        timeline.append(.external(e))
        if e.blocksTime { busy.append(DateInterval(start: e.start, end: e.end)) }
      }
      if isPast {
        return DayItems(
          allDay: allDay, externalAllDay: external.filter(\.isAllDay),
          timeline: timeline.sorted { $0.start < $1.start }, anytime: [])
      }
      let open = tasks.filter {
        !$0.isDone
          && (!isToday || !plannerIsOverdue($0, now: now, calendar: cal))
      }
      var anytime: [OneTask] = []
      var earlyTomorrow: [OneTask] = []
      let tomorrow =
        isToday && showsFreeTime && calendar.isReady && (!calendar.isOn || calendar.hasAccess)
        ? TomorrowWindow(now: now, calendar: cal) : nil
      let tomorrowSettledIDs =
        tomorrow.map { actions.focus.activeSettledIdentities(on: $0.day.start, calendar: cal) }
        ?? []
      for task in open {
        guard let due = task.due else { continue }
        if let tomorrow, due >= tomorrow.day.start, due < tomorrow.day.end,
          tomorrow.needsEarlierOpening(task.timeEstimate(calendar: cal)),
          !isHidden(target(task), settlesDay: settlesDay, settledIDs: settledIDs),
          !isHidden(target(task), settlesDay: true, settledIDs: tomorrowSettledIDs)
        {
          earlyTomorrow.append(task)
        }
        guard cal.isDate(due, inSameDayAs: day) else { continue }
        if plannerDueHasTime(task, calendar: presentation.calendar) {
          timeline.append(.due(task))
        } else {
          anytime.append(task)
        }
      }
      for task in tasks where task.isDone {
        guard let due = task.due, cal.isDate(due, inSameDayAs: day),
          plannerDueHasTime(task, calendar: presentation.calendar)
        else { continue }
        timeline.append(.due(task))
      }
      anytime.sort { ($0.flagged ? 0 : 1, $0.createdAt) < ($1.flagged ? 0 : 1, $1.createdAt) }
      let work = isToday && showsFreeTime ? workClock(at: now) : nil
      let openings =
        showsFreeTime && calendar.isReady && (!calendar.isOn || calendar.hasAccess)
        ? DaySchedule.freeGaps(
          busy: work?.includingWork(in: busy) ?? busy, day: day, now: now, minimum: 1, calendar: cal
        ) : []
      let minimum = Double(Preferences.freeRowMinutes(stored: freeRowMinutes)) * 60
      timeline += openings.filter { $0.duration >= minimum }.map(TimelineItem.gap)
      let rings =
        showsAlarms
        ? CalendarAlarms.occurrences(of: alarms.map(\.spec), on: day, now: now, calendar: cal)
        : []
      timeline += rings.map { ring in
        TimelineItem.alarm(alarms[ring.index], ring.date, nil)
      }
      return DayItems(
        allDay: allDay,
        externalAllDay: external.filter {
          $0.isAllDay
            && !isHidden(target($0), settlesDay: settlesDay, settledIDs: settledIDs)
        },
        timeline: timeline.filter {
          !isHidden($0, settlesDay: settlesDay, settledIDs: settledIDs)
        }.sorted { $0.start < $1.start },
        anytime: anytime.filter {
          !isHidden(target($0), settlesDay: settlesDay, settledIDs: settledIDs)
        }, openings: openings, busy: busy, earlyTomorrow: earlyTomorrow, work: work)
    }

    /// Deleting a reminder never asks: the Undo toast is the safety net.
    private func requestDelete(_ task: OneTask) { deleteConfirmed(task) }

    private func deleteConfirmed(_ task: OneTask) {
      do {
        try actions.deleteConfirmed(task, context: context, toast: toast)
      } catch {
        toast?.showNotice(
          "Couldn't delete this reminder. " + error.localizedDescription + " Try again.")
      }
    }

    // MARK: Local attention overlay

    private func target(_ task: OneTask) -> FocusTarget {
      let ref = TodayFocus.reference(task.persistentModelID)
      return FocusTarget(
        identity: actions.focus.identity(of: task, reminders: reminders),
        reference: ref, title: task.title, subject: AskSubject(task: task))
    }

    private func target(_ event: OneEvent, start: Date) -> FocusTarget {
      let ref = TodayFocus.reference(event.persistentModelID)
      return FocusTarget(
        identity: actions.focus.identity(of: event, start: start, calendar: calendar),
        reference: ref, title: event.title, subject: AskSubject(event: event, start: start))
    }

    private func target(_ event: ExternalEvent) -> FocusTarget {
      FocusTarget(
        identity: actions.focus.identity(
          ofSystemEvent: event.eventIdentifier, start: event.start, repeats: event.repeats,
          calendar: calendar),
        reference: "eventkit:" + event.eventIdentifier, title: event.title,
        subject: AskSubject(event: event))
    }

    private func target(_ alarm: OneAlarm, fireDate: Date) -> FocusTarget {
      let ref = TodayFocus.reference(alarm.persistentModelID)
      return FocusTarget(
        identity: actions.focus.identity(of: alarm, fireDate: fireDate),
        reference: ref, title: alarm.label.isEmpty ? "Alarm" : alarm.label,
        subject: AskSubject(alarm: alarm))
    }

    /// Settle applies to today and future days (`SettleGate`); past days never offer or apply it.
    private func settles(on rowDay: Date? = nil, calendar cal: Calendar) -> Bool {
      SettleGate.applies(to: day, now: now, calendar: cal)
        && SettleGate.applies(to: rowDay ?? day, now: now, calendar: cal)
    }

    /// `target` is built only when the row can be settled; `canDelete` comes straight from the row's own model.
    private func attention(
      _ target: @autoclosure () -> FocusTarget, canDelete: Bool, on rowDay: Date? = nil,
      calendar cal: Calendar
    ) -> TodayRowAttention? {
      var settle: (() -> Void)?
      if showsSettle, settles(on: rowDay, calendar: cal) {
        let target = target()
        if target.identity != nil {
          settle = { _ = changeFocus(.settled, target: target, on: rowDay ?? day) }
        }
      }
      return TodayRowAttention(settle: settle, canDelete: canDelete)
    }

    /// Whether the source accepts a delete (a read-only calendar, or a reminder whose source can't be reached, does not).
    private func canDelete(_ task: OneTask) -> Bool {
      switch reminders.focusIdentity(task) {
      case .available, .localOnly: true
      default: false
      }
    }

    private func canDelete(_ event: OneEvent) -> Bool {
      event.externalID == nil || calendar.cachedCanDelete(externalID: event.externalID)
    }

    private func canDelete(_ event: ExternalEvent) -> Bool {
      calendar.cachedCanDelete(externalID: event.eventIdentifier)
    }

    /// Settled items leave their settled day's timeline. A past day shows every row, whatever was settled on it.
    /// (An older Snooze record no longer hides anything.)
    private func isHidden(
      _ target: @autoclosure () -> FocusTarget, settlesDay: Bool,
      settledIDs: Set<FocusIdentity>
    ) -> Bool {
      guard settlesDay, !settledIDs.isEmpty, let id = target().identity else { return false }
      return settledIDs.contains(id)
    }

    private func isHidden(
      _ item: TimelineItem, settlesDay: Bool, settledIDs: Set<FocusIdentity>
    ) -> Bool {
      guard settlesDay, !settledIDs.isEmpty else { return false }
      return switch item {
      case .event(let event, let start):
        isHidden(target(event, start: start), settlesDay: settlesDay, settledIDs: settledIDs)
      case .external(let event):
        isHidden(target(event), settlesDay: settlesDay, settledIDs: settledIDs)
      case .due(let task):
        isHidden(target(task), settlesDay: settlesDay, settledIDs: settledIDs)
      case .alarm(let alarm, let date, _):
        isHidden(
          target(alarm, fireDate: date), settlesDay: settlesDay, settledIDs: settledIDs)
      case .gap, .nowMarker: false
      }
    }

    @discardableResult
    private func changeFocus(_ state: TodayFocusState?, target: FocusTarget, on rowDay: Date? = nil)
      -> Bool
    {
      withAnimation(reduceMotion ? nil : .snappy) {
        actions.focus.change(
          state, identity: target.identity, localReference: target.reference,
          title: target.title, context: context, toast: toast, on: rowDay ?? day)
      }
    }

    private func overdueRows(_ overdue: [OneTask], calendar cal: Calendar) -> some View {
      ForEach(overdue) { task in
        TaskRow(
          task: task, compact: true, agendaDay: day, onDelete: { requestDelete(task) },
          open: openTask,
          attention: attention(target(task), canDelete: canDelete(task), calendar: cal)
        )
      }
    }

    @ViewBuilder private func overdueSection(_ overdue: [OneTask], calendar cal: Calendar)
      -> some View
    {
      HStack(spacing: 12) {
        Button {
          withAnimation(reduceMotion ? nil : .snappy) { showsAllOverdue.toggle() }
        } label: {
          HStack(spacing: 6) {
            Text("\(overdue.count) overdue").font(.subheadline.weight(.semibold))
              .foregroundStyle(.red)
            Image(systemName: showsAllOverdue ? "chevron.down" : "chevron.right")
              .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Spacer(minLength: 0)
          }
          .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier("today.overdueShortcut")
        .accessibilityLabel("\(overdue.count) overdue")
        .accessibilityValue(showsAllOverdue ? "Expanded" : "Collapsed")
        if let openTidy {
          Button("Tidy") { openTidy(overdue) }
            .font(.subheadline.weight(.semibold))
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .tint(.red)
            .accessibilityIdentifier("today.tidyOverdue")
            .accessibilityHint(
              "Suggests a new date for each overdue reminder. Nothing changes until Apply.")
        }
      }
      .listRowSeparator(.hidden)
      .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
      if showsAllOverdue { overdueRows(overdue, calendar: cal) }
    }

    @ViewBuilder
    private func settledSection(settlesDay: Bool, settledRecords: [FocusRecord]) -> some View {
      let settled = settlesDay && showsSettle ? settledRecords.count : 0
      if settled > 0 {
        TodaySectionHeader(
          title: "Settled", count: settled, isOpen: settledOpen, identifier: "focus.settled"
        ) {
          withAnimation(reduceMotion ? nil : .snappy) { settledOpen.toggle() }
        }
        if settledOpen { settledRows(records: settledRecords) }
      }
    }

    private func settledRows(records: [FocusRecord]) -> some View {
      let resolved = resolveSettled(records)
      return ForEach(resolved, id: \.record.identity) { item in
        let restoreLabel = item.isAvailable ? "Unsettle" : "Clear choice"
        let target = item.target
        HStack {
          Text(target.title).font(AgendaRowStyle.title).foregroundStyle(.secondary)
            .lineLimit(1)
          Spacer()
          Button {
            changeFocus(item.isAvailable ? .active : nil, target: target)
          } label: {
            Group {
              if item.isAvailable {
                Image(systemName: "arrow.uturn.backward")
                  .font(ButtonConfiguration.Icon.actionFont)
                  .frame(minWidth: ButtonConfiguration.minimumHitSize)
              } else {
                Text(restoreLabel)
              }
            }
            .frame(minHeight: ButtonConfiguration.minimumHitSize)
            .contentShape(Rectangle())
          }
          .buttonStyle(.borderless)
          .help(restoreLabel)
          .accessibilityLabel(
            item.isAvailable ? restoreLabel + " " + target.title : "Clear unavailable Focus choice")
        }
        .modifier(TodayItemSurface(enabled: true))
        .modifier(
          TodayFocusRowActions(
            enabled: true, settle: {}, ask: item.isAvailable ? target.subject : nil,
            open: item.isAvailable ? { openAttentionItem(target) } : nil,
            delete: item.isAvailable && item.canDelete
              ? { requestDeleteAttention(target) } : nil,
            restore: { _ = changeFocus(item.isAvailable ? .active : nil, target: target) },
            restoreLabel: restoreLabel)
        )
        .listRowSeparator(.hidden)
      }
    }

    /// Resolve content from the current source in a single pass, never from an overlay copy or a title match.
    private func resolveSettled(_ records: [FocusRecord]) -> [ResolvedSettled] {
      guard !records.isEmpty else { return [] }
      let needed = Set(records.map(\.identity))
      var matched: [FocusIdentity: (target: FocusTarget, canDelete: Bool)] = [:]
      matched.reserveCapacity(needed.count)

      for task in tasks {
        let candidate = target(task)
        if let id = candidate.identity, needed.contains(id), matched[id] == nil {
          matched[id] = (candidate, canDelete(task))
          if matched.count == needed.count { break }
        }
      }

      if matched.count < needed.count {
        let unresolvedAlarms = records.filter {
          matched[$0.identity] == nil && $0.localReference != nil && $0.identity.occurrence != nil
        }
        if !unresolvedAlarms.isEmpty {
          var alarmsByRef: [String: OneAlarm] = [:]
          alarmsByRef.reserveCapacity(alarms.count)
          for alarm in alarms {
            if let ref = TodayFocus.reference(alarm.persistentModelID) {
              alarmsByRef[ref] = alarm
            }
          }
          for record in unresolvedAlarms {
            if let ref = record.localReference, let alarm = alarmsByRef[ref],
              let fireDate = record.identity.occurrence
            {
              let candidate = target(alarm, fireDate: fireDate)
              if candidate.identity == record.identity {
                matched[record.identity] = (candidate, true)
              }
            }
          }
        }
      }

      if matched.count < needed.count {
        let decoder = JSONDecoder()
        for record in records where matched[record.identity] == nil {
          var foundEvent: (target: FocusTarget, canDelete: Bool)?
          let identity = record.identity
          if identity.provider == "today.local", identity.calendar == "event",
            let data = identity.item.data(using: .utf8),
            let localID = try? decoder.decode(PersistentIdentifier.self, from: data),
            let event = events.first(where: { $0.persistentModelID == localID })
          {
            let start = identity.occurrence ?? event.start
            if event.repeats == nil
              || event.occurrences(in: DateInterval(start: start, duration: 1)).contains(start)
            {
              let candidate = target(event, start: start)
              if candidate.identity == identity {
                foundEvent = (candidate, canDelete(event))
              }
            }
          }
          if foundEvent == nil {
            for event in events {
              let start = identity.occurrence ?? event.start
              if event.repeats != nil,
                !event.occurrences(in: DateInterval(start: start, duration: 1)).contains(start)
              {
                continue
              }
              let candidate = target(event, start: start)
              if candidate.identity == identity {
                foundEvent = (candidate, canDelete(event))
                break
              }
            }
          }
          if let foundEvent {
            matched[identity] = foundEvent
          } else if let event = calendar.cachedFocusEvent(
            identity: identity, reference: record.localReference)
          {
            matched[identity] = (
              FocusTarget(
                identity: identity, reference: record.localReference, title: event.title,
                subject: AskSubject(event: event)),
              canDelete(event)
            )
          }
        }
      }

      return records.map { record in
        if let hit = matched[record.identity] {
          return ResolvedSettled(
            record: record, target: hit.target, isAvailable: true, canDelete: hit.canDelete)
        }
        return ResolvedSettled(
          record: record,
          target: FocusTarget(
            identity: record.identity, reference: record.localReference, title: "Unavailable item"),
          isAvailable: false, canDelete: false)
      }
    }

    private func openAttentionItem(_ target: FocusTarget) {
      if let task = tasks.first(where: { self.target($0).identity == target.identity }) {
        openTask(task)
        return
      }
      if let alarm = alarms.first(where: {
        self.target($0, fireDate: target.identity?.occurrence ?? now).identity == target.identity
      }) {
        openAlarm(alarm)
        return
      }
      if let event = events.first(where: {
        self.target($0, start: target.identity?.occurrence ?? $0.start).identity == target.identity
      }) {
        openEvent(event)
        return
      }
      if let identity = target.identity,
        let event = calendar.cachedFocusEvent(identity: identity, reference: target.reference),
        let native = calendar as? any NativeCalendarService
      {
        native.edit(
          identifier: event.eventIdentifier, start: event.start, end: nil,
          onComplete: nil)
      } else {
        toast?.showNotice("This source is unavailable. Reconnect and try again.")
      }
    }

    private func attentionEntry(_ target: FocusTarget) -> CalEntry? {
      guard let identity = target.identity else { return nil }
      // A local identity carries its model ID. Prefer that candidate, but decoded
      // PersistentIdentifier equality can differ after migration: retain the full
      // canonical identity lookup as a fallback, and always revalidate the candidate.
      let localKind = identity.provider == "today.local" ? identity.calendar : nil
      let localID: PersistentIdentifier? =
        localKind == nil
        ? nil
        : identity.item.data(using: .utf8).flatMap {
          try? JSONDecoder().decode(PersistentIdentifier.self, from: $0)
        }
      func matching<Model: PersistentModel>(
        _ models: [Model], kind: String, matches: (Model) -> Bool
      ) -> Model? {
        guard localKind == nil || localKind == kind else { return nil }
        if let localID, let candidate = models.first(where: { $0.persistentModelID == localID }),
          matches(candidate)
        {
          return candidate
        }
        return models.first(where: matches)
      }
      if let task = matching(
        tasks, kind: "reminder",
        matches: {
          self.target($0).identity == identity
        })
      {
        let start = task.due ?? now
        return CalEntry(
          id: target.id, source: .task(task), title: task.title,
          start: start, end: start.addingTimeInterval(Double(task.durationMinutes) * 60),
          isAllDay: false, color: .accentColor, repeats: task.repeats != nil)
      }
      if let alarm = matching(
        alarms, kind: "alarm",
        matches: {
          self.target($0, fireDate: identity.occurrence ?? now).identity == identity
        })
      {
        let start = identity.occurrence ?? now
        return CalEntry(
          id: target.id, source: .alarm(alarm), title: target.title,
          start: start, end: start.addingTimeInterval(60), isAllDay: false, color: .accentColor,
          repeats: false)
      }
      if let event = matching(
        events, kind: "event",
        matches: {
          self.target($0, start: identity.occurrence ?? $0.start).identity == identity
        })
      {
        let start = identity.occurrence ?? event.start
        return CalEntry(
          id: "r\(event.persistentModelID.hashValue)@\(start.timeIntervalSince1970)",
          source: .local(event), title: event.title, start: start,
          end: start.addingTimeInterval(event.duration), isAllDay: event.isAllDay,
          color: calendar.cachedEvent(
            externalID: event.externalID ?? "", occurrence: start)?.color ?? .blue,
          repeats: event.repeats != nil)
      }
      if let ref = target.reference, ref.hasPrefix("eventkit:"),
        let event = calendar.cachedEvent(
          externalID: String(ref.dropFirst("eventkit:".count)), occurrence: identity.occurrence),
        self.target(event).identity == identity
      {
        return CalEntry(
          id: event.id, source: .system(event.eventIdentifier), title: event.title,
          location: event.location, start: event.start, end: event.end, isAllDay: event.isAllDay,
          color: event.color, calendarTitle: event.calendarTitle, repeats: event.repeats)
      }
      return nil
    }

    private func canDeleteAttention(_ target: FocusTarget) -> Bool {
      guard let entry = attentionEntry(target) else { return false }
      return switch entry.source {
      case .task(let task):
        switch reminders.focusIdentity(task) {
        case .available, .localOnly: true
        default: false
        }
      case .alarm: true
      case .local(let event):
        event.externalID == nil || calendar.cachedCanDelete(externalID: event.externalID)
      case .system(let id): calendar.cachedCanDelete(externalID: id)
      }
    }

    /// An event Undo can bring back is deleted at once (Undo toast); a series or an event with attendees asks first.
    private func requestEventDelete(_ entry: CalEntry) {
      if actions.deleteAsksFirst(entry) {
        pendingDelete = entry
      } else {
        actions.delete(entry, span: .futureEvents, context: context, toast: toast)
      }
    }

    private func requestDeleteAttention(_ target: FocusTarget) {
      guard canDeleteAttention(target), let entry = attentionEntry(target) else {
        toast?.showNotice("This source is unavailable or read-only. Its item was kept.")
        return
      }
      switch entry.source {
      case .task(let task): requestDelete(task)
      case .alarm(let alarm): _ = actions.delete(alarm, context: context, toast: toast)
      case .local, .system: requestEventDelete(entry)
      }
    }

    private func workClock(at date: Date) -> WorkClock<PersistentIdentifier>? {
      guard !workTimers.isEmpty else { return nil }
      return WorkClock(timers: timers.timers, ringing: timers.ringing, links: workTimers, now: date)
    }

    private func openTasks(calendar cal: Calendar) -> [OneTask] {
      let isToday = cal.isDate(day, inSameDayAs: now)
      let settlesDay = SettleGate.applies(to: day, now: now, calendar: cal)
      let settledIDs =
        settlesDay ? actions.focus.activeSettledIdentities(on: day, calendar: cal) : []
      let running = isToday ? workClock(at: presentation.now)?.running : nil
      return tasks.filter {
        !$0.isDone && running?.contains($0.persistentModelID) != true
          && !isHidden(target($0), settlesDay: settlesDay, settledIDs: settledIDs)
      }
    }

    private func openFree(_ gap: DateInterval, from source: String, isPast: Bool) {
      guard !isPast else { return }
      ledger.activity.record(ActivityEvents.screenOpen(source))
      freeChoice = FreeTimeChoice(gap: gap)
    }

    private func freeSheet(_ choice: FreeTimeChoice) -> some View {
      let cal = currentCalendar
      let open = openTasks(calendar: cal)
      let result = GapFit.candidates(
        for: choice.gap, reminders: open.map { $0.timeEstimate(calendar: cal) },
        now: presentation.now, calendar: cal)
      let format = { (date: Date) in
        date.plannerFormatted(date: .omitted, time: .shortened, runtime: presentation.runtime)
      }
      let span = format(choice.gap.start) + "–" + format(choice.gap.end)
      let rows = (result?.candidates ?? []).compactMap { candidate -> FreeTimeSheet.Row? in
        guard let result else { return nil }
        let task = open[candidate.index]
        let length =
          candidate.fit == .fits
          ? "Fits · " + DurationLabel.text(minutes: task.durationMinutes) : "Length not set"
        let move =
          ledger.timeLabel(task.due, none: "No date") + " → "
          + ledger.timeLabel(result.start, none: "")
        return FreeTimeSheet.Row(
          task: task, detail: length + " · " + move, start: result.start,
          snapshot: Ledger.snapshot(of: task), externalID: task.externalID)
      }
      let tooLong = result?.tooLong ?? 0
      return FreeTimeSheet(
        title: DaySchedule.freeLabel(choice.gap.duration),
        subtitle: result.map { "\(span) · due \(format($0.start)) if you pick one" }
          ?? "This free time has passed.",
        rows: rows,
        footer: (tooLong > 0 ? "\(tooLong) longer reminders need more time. " : "")
          + "Nothing changes until you tap. Undo follows.",
        place: { place($0, in: choice.gap) })
    }

    private func place(_ row: FreeTimeSheet.Row, in gap: DateInterval) {
      let task = row.task
      let cal = currentCalendar
      let current = presentation.now
      let today = cal.isDate(day, inSameDayAs: current)
      let settlesDay = SettleGate.applies(to: day, now: current, calendar: cal)
      let active = settlesDay ? actions.focus.activeSettledIdentities(on: day, calendar: cal) : []
      let open = openTasks(calendar: cal)
      guard !task.isDeleted, task.modelContext === context, task.externalID == row.externalID,
        Ledger.snapshot(of: task) == row.snapshot, cal.isDate(day, inSameDayAs: gap.start),
        calendar.isReady,
        let result = GapFit.candidates(
          for: gap, reminders: open.map { $0.timeEstimate(calendar: cal) }, now: current,
          calendar: cal),
        result.start == row.start,
        items(
          on: day, now: current, calendar: cal, isPast: false, isToday: today,
          settlesDay: settlesDay, settledIDs: active
        ).openings.contains(where: {
          $0.start <= row.start && $0.end >= gap.end
        }),
        result.candidates.contains(where: { open[$0.index] === task })
      else {
        toast?.showNotice("This free time changed. Tap it again.")
        return
      }
      let time = result.start.plannerFormatted(
        date: .omitted, time: .shortened, runtime: presentation.runtime)
      do {
        try TaskActions.place(
          task, at: result.start, label: "“\(task.title)” due \(time)", context: context,
          toast: toast, reminders: reminders, ledger: ledger, runtime: presentation.runtime)
      } catch {
        toast?.showNotice("Couldn't move this reminder. " + error.localizedDescription)
      }
    }

    /// Oldest deadline first.
    private func overdue(
      calendar cal: Calendar, settlesDay: Bool, settledIDs: Set<FocusIdentity>
    ) -> [OneTask] {
      tasks.filter {
        plannerIsOverdue($0, now: now, calendar: cal)
          && !isHidden(target($0), settlesDay: settlesDay, settledIDs: settledIDs)
      }.sorted {
        ($0.due ?? .distantPast) < ($1.due ?? .distantPast)
      }
    }
  }

  struct DayItems {
    struct LocalAllDay: Identifiable {
      let event: OneEvent
      let start: Date
      var id: PersistentIdentifier { event.persistentModelID }
    }

    var allDay: [LocalAllDay]
    var externalAllDay: [ExternalEvent]
    var timeline: [TimelineItem]
    var anytime: [OneTask]
    var openings: [DateInterval] = []
    var busy: [DateInterval] = []
    var earlyTomorrow: [OneTask] = []
    var work: WorkClock<PersistentIdentifier>?
  }

  struct DayPlan {
    var planned: [TimelineItem]
    var free: [DateInterval]
    var marks: [TodayTimeline.Item]
    var rows: [TodayTimeline.Row]
  }

  @MainActor @Observable final class TimelineViewport {
    struct Continuation: Equatable {
      let first: AnyHashable
      let count: Int
    }

    private(set) var range: DateInterval?
    private(set) var continuation: Continuation?
    @ObservationIgnored private var upcoming: [AnyHashable] = []
    @ObservationIgnored private var upcomingIDs: Set<AnyHashable> = []
    @ObservationIgnored private var frames: [AnyHashable: CGRect] = [:]
    @ObservationIgnored private var spans: [AnyHashable: DateInterval] = [:]
    @ObservationIgnored private var list = CGRect.zero
    @ObservationIgnored private var footer: CGFloat = 0
    @ObservationIgnored private var updatePending = false

    private var top: CGFloat { list.minY }
    private var bottom: CGFloat { list.maxY - footer }

    func setSpans(_ spans: [AnyHashable: DateInterval]) {
      self.spans = spans
      scheduleUpdate()
    }

    func setUpcoming(_ ids: [AnyHashable]) {
      upcoming = ids
      upcomingIDs = Set(ids)
      scheduleUpdate()
    }

    func setList(_ list: CGRect, footer: CGFloat) {
      self.list = list
      self.footer = footer
      scheduleUpdate()
    }

    func setFrame(_ frame: CGRect?, for id: AnyHashable) {
      let old = frames[id]
      frames[id] = frame
      let changesRange = spans[id] != nil && isVisible(old) != isVisible(frame)
      let changesContinuation =
        upcomingIDs.contains(id) && isAboveFooter(old) != isAboveFooter(frame)
      if changesRange || changesContinuation { scheduleUpdate() }
    }

    private func isVisible(_ frame: CGRect?) -> Bool {
      guard let frame else { return false }
      return TodayTimeline.intersects(minY: frame.minY, maxY: frame.maxY, top: top, bottom: bottom)
    }

    private func isAboveFooter(_ frame: CGRect?) -> Bool {
      guard let frame else { return false }
      return frame.maxY > top && frame.maxY <= bottom + 1
    }

    private func scheduleUpdate() {
      guard !updatePending else { return }
      updatePending = true
      DispatchQueue.main.async { [weak self] in self?.updateRange() }
    }

    private func updateRange() {
      updatePending = false
      let next: DateInterval?
      if spans.isEmpty {
        next = nil
      } else {
        let visible = frames.lazy.compactMap { id, frame -> TodayTimeline.Frame? in
          guard let span = self.spans[id] else { return nil }
          return TodayTimeline.Frame(span: span, minY: frame.minY, maxY: frame.maxY)
        }
        next = TodayTimeline.viewport(visible, top: top, bottom: bottom)
      }
      if next != range { range = next }
      let more = TodayTimeline.continuation(
        upcoming.map { id in frames[id].map { (minY: $0.minY, maxY: $0.maxY) } },
        top: top, bottom: bottom
      ).map { Continuation(first: upcoming[$0.index], count: $0.count) }
      if more != continuation { continuation = more }
    }
  }

  private struct TodayContinuation: View {
    let viewport: TimelineViewport
    let disabled: Bool
    let scrollTo: (AnyHashable) -> Void

    var body: some View {
      if let more = viewport.continuation {
        Button {
          scrollTo(more.first)
        } label: {
          HStack {
            Text("\(more.count) more today").lineLimit(1)
            Spacer(minLength: 0)
            Image(systemName: "arrow.down")
          }
          .font(.footnote)
          .foregroundStyle(.secondary)
          .frame(height: TodayTimeline.continuationHeight)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .background(Color(.systemBackground))
        .disabled(disabled)
        .accessibilityIdentifier("today.more")
      }
    }
  }

  enum TimelineItem: Identifiable {
    case event(OneEvent, Date)
    case external(ExternalEvent)
    case due(OneTask)
    case alarm(OneAlarm, Date, Date?)
    case gap(DateInterval)
    case nowMarker(Date)

    static let nowID = "now-line"

    var id: AnyHashable {
      switch self {
      case .event(let e, let d): return [AnyHashable(e.persistentModelID), AnyHashable(d)]
      case .external(let e): return e.id
      case .due(let t): return ["due", AnyHashable(t.persistentModelID)]
      case .alarm(let a, let d, _): return [AnyHashable(a.persistentModelID), AnyHashable(d)]
      case .gap(let free): return ["gap", AnyHashable(free.start)]
      case .nowMarker: return Self.nowID
      }
    }

    var isPlanned: Bool {
      switch self {
      case .gap, .nowMarker: false
      default: true
      }
    }

    var span: DateInterval? {
      switch self {
      case .event(let event, let start):
        DateInterval(start: start, duration: max(0, event.duration))
      case .external(let event): DateInterval(start: event.start, end: max(event.start, event.end))
      case .gap(let free): free
      default: DateInterval(start: start, duration: 0)
      }
    }

    var dropAnchor: TimelineDropAnchor {
      switch self {
      case .event(let event, let start):
        TimelineDropAnchor(start: start, end: start.addingTimeInterval(event.duration))
      case .external(let event): TimelineDropAnchor(start: event.start, end: event.end)
      default: TimelineDropAnchor(start: start)
      }
    }

    func overlaps(_ date: Date, timing: TimelineDragTime) -> Bool {
      let length: TimeInterval
      switch self {
      case .event(let event, _): length = event.duration
      case .external(let event): length = event.end.timeIntervalSince(event.start)
      case .due(let task):
        guard !task.isDone else { return false }
        length = 0
      case .alarm(_, _, let stopped):
        guard stopped == nil else { return false }
        length = 0
      default: return false
      }
      if timing.duration == 0 {
        return length == 0
          ? date == start
          : date >= start && date < start.addingTimeInterval(length)
      }
      if length == 0 {
        return start >= date && start < date.addingTimeInterval(timing.duration)
      }
      return date < start.addingTimeInterval(length)
        && date.addingTimeInterval(timing.duration) > start
    }

    var title: String {
      switch self {
      case .event(let event, _): event.title
      case .external(let event): event.title
      case .due(let task): task.title
      case .alarm(let alarm, _, _): alarm.label.isEmpty ? "Alarm" : alarm.label
      case .gap, .nowMarker: ""
      }
    }

    var start: Date {
      switch self {
      case .event(_, let d): return d
      case .external(let e): return e.start
      case .due(let t): return t.due ?? .distantFuture
      case .alarm(_, let d, _): return d
      case .gap(let free): return free.start
      case .nowMarker(let d): return d
      }
    }
  }

  struct AgendaHeader: View {
    let title: String
    package var body: some View {
      Text(title)
        .font(.caption.weight(.semibold))
        .foregroundStyle(Color(.secondaryLabel))
        .textCase(nil)
        .listRowInsets(EdgeInsets(top: 2, leading: 20, bottom: 0, trailing: 20))
    }
  }

  /// Heads the reminders that are due this day with no time.
  struct AnytimeLabel: View {
    let title: String
    package var body: some View {
      Text(title)
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 10, leading: 20, bottom: 0, trailing: 20))
    }
  }

  /// Free time between items, with paired start times when the selected city is at work.
  struct FreeRow: View {
    @Environment(PlannerPresentation.self) private var presentation
    private var secondaryTime = AgendaSecondaryTime()
    let free: DateInterval
    let open: () -> Void

    init(free: DateInterval, open: @escaping () -> Void) {
      self.free = free
      self.open = open
    }

    package var body: some View {
      let title = DaySchedule.freeLabel(free.duration)
      let start = free.start.plannerFormatted(
        date: .omitted, time: .shortened, runtime: presentation.runtime)
      let remote = secondaryTime.label(at: free.start)
      HStack(alignment: .firstTextBaseline, spacing: 18) {
        if let remote {
          VStack(alignment: .leading, spacing: 0) {
            Text(start)
              .font(AgendaRowStyle.detail.monospacedDigit())
              .lineLimit(1)
              .minimumScaleFactor(0.75)
            AgendaSecondaryTime.line(remote)
          }
          .frame(width: AgendaRowStyle.timeWidth, alignment: .leading)
        }
        Text(title)
          .padding(.leading, remote == nil ? 68 : 0)
      }
      .font(AgendaRowStyle.detail)
      .foregroundStyle(Color(.secondaryLabel))
      .frame(maxWidth: .infinity, alignment: .leading)
      .fixedSize(horizontal: false, vertical: true)
      .listRowSeparator(.hidden)
      .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
      .contentShape(Rectangle())
      .onTapGesture(perform: open)
      .accessibilityElement(children: .combine)
      .accessibilityLabel(
        Text(verbatim: title + " from " + start + (remote.map { ", " + $0.spoken } ?? ""))
      )
      .accessibilityAddTraits(.isButton)
      .accessibilityHint("Shows reminders that could fit here")
      .accessibilityIdentifier("today.freeRow")
    }
  }

#endif
