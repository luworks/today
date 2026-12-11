#if os(iOS)
  import One
  import SwiftData
  import SwiftUI
  import TodayCore
  import TodayData
  import TodayDesignSystem
  import TodayPlatform
  import TodayShared

  private enum SearchScope: String, CaseIterable, Identifiable {
    case all = "All"
    case reminders = "Reminders"
    case events = "Events"
    case alarms = "Alarms"
    var id: Self { self }
  }

  /// Suggested searches shown before you type: they list things without needing words.
  private enum SearchQuick: String, CaseIterable, Identifiable {
    case overdue = "Overdue"
    case today = "Due today"
    case flagged = "Flagged"
    case events = "Upcoming events"
    case alarms = "Alarms on"
    var id: Self { self }
    var symbol: String {
      switch self {
      case .overdue: "exclamationmark.circle"
      case .today: "sun.max"
      case .flagged: "flag"
      case .events: "calendar"
      case .alarms: "alarm"
      }
    }
    var tint: Color {
      switch self {
      case .overdue: .red
      case .today: .blue
      case .flagged: .orange
      case .events: .indigo
      case .alarms: .orange
      }
    }
  }

  private enum SearchOpened: Identifiable {
    case task(OneTask)
    case event(OneEvent)
    case system(String)
    case alarm(OneAlarm)

    var id: String {
      switch self {
      case .task(let t): "t\(t.persistentModelID.hashValue)"
      case .event(let e): "e\(e.persistentModelID.hashValue)"
      case .system(let s): "s\(s)"
      case .alarm(let a): "a\(a.persistentModelID.hashValue)"
      }
    }
  }

  /// Search everything in one place: reminders, calendar events (Today's and the whole system calendar) and alarms.
  /// Native search field with scopes; results are grouped, and tapping one opens it in its own editor.
  package struct SearchView<Editor: View>: View {
    private let editor: @MainActor (OpenedEntry) -> Editor
    private let calendar: any CalendarService
    private let memory: SearchMemory

    package init(
      calendar: any CalendarService, defaults: UserDefaults,
      @ViewBuilder editor: @escaping @MainActor (OpenedEntry) -> Editor
    ) {
      self.calendar = calendar
      self.memory = SearchMemory(defaults: defaults)
      self.editor = editor
      _recents = State(initialValue: SearchMemory(defaults: defaults).load())
    }

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @FocusState private var focused: Bool
    @State private var scope: SearchScope = .all
    @State private var opened: SearchOpened?
    @State private var recents: [String]
    @State private var quick: SearchQuick?

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    package var body: some View {
      let trimmed = trimmedQuery
      let showingQuery = !trimmed.isEmpty
      NavigationStack {
        ZStack {
          if !showingQuery, quick == nil {
            suggestionsList
          } else {
            SearchResultsHost(
              trimmedQuery: trimmed,
              scope: $scope,
              quick: $quick,
              calendar: calendar,
              onOpen: { opened = $0 })
          }
        }
        .performanceDestination(!showingQuery ? "search" : "search.results")
        .safeAreaInset(edge: .top, spacing: 0) { searchBar }
        .toolbar(.hidden, for: .navigationBar)
        .onAppear { focused = true }
        .onChange(of: query) { _, _ in
          if !trimmedQuery.isEmpty { quick = nil }
        }
        .sheet(item: $opened) { item in
          switch item {
          case .task(let t): editor(.task(t))
          case .event(let e): editor(.local(e))
          case .system(let id): editor(.system(id))
          case .alarm(let a): editor(.alarm(a))
          }
        }
      }
    }

    private var suggestionsList: some View {
      List {
        Section("Suggestions") {
          ForEach(SearchQuick.allCases) { q in
            Button {
              quick = q
            } label: {
              Label {
                Text(q.rawValue).foregroundStyle(.primary)
              } icon: {
                Image(systemName: q.symbol).foregroundStyle(q.tint)
              }
            }
          }
        }
        if !recents.isEmpty {
          Section {
            ForEach(recents, id: \.self) { term in
              Button {
                query = term
              } label: {
                Label(term, systemImage: "clock.arrow.circlepath").foregroundStyle(.primary)
              }
            }
          } header: {
            HStack {
              Text("Recent")
              Spacer()
              Button("Clear") {
                memory.clear()
                recents = []
              }.font(.footnote)
            }
          }
        }
      }
      .listStyle(.insetGrouped)
    }

    /// Our own search bar: the field, and an X that closes Search straight away (no empty page or pop-up left behind).
    private var searchBar: some View {
      HStack(spacing: 10) {
        HStack(spacing: 8) {
          Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
          TextField(
            "Reminders, events, alarms", text: $query.performanceAction { _ in "search.results" }
          )
          .focused($focused)
          .submitLabel(.search)
          .autocorrectionDisabled()
          .onSubmit {
            memory.add(query)
            recents = memory.load()
          }
          .accessibilityIdentifier("search.field")
          if !query.isEmpty {
            Button {
              query = ""
              focused = true
            } label: {
              Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .accessibilityLabel("Clear text")
          }
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .background(Color(.secondarySystemFill), in: Capsule())
        Button {
          dismiss()
        } label: {
          Image(systemName: "xmark")
            .font(.body.weight(.semibold))
            .foregroundStyle(.primary)
            .frame(width: 44, height: 44)
            .glassCircle()
        }
        .buttonStyle(PressScale())
        .accessibilityLabel("Close search")
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 8)
      .background(.bar)
    }
  }

  /// Mounted only when a query or quick filter is active, so opening Search executes zero SwiftData fetches.
  private struct SearchResultsHost: View {
    let trimmedQuery: String
    @Binding var scope: SearchScope
    @Binding var quick: SearchQuick?
    let calendar: any CalendarService
    let onOpen: (SearchOpened) -> Void

    @Environment(PlannerPresentation.self) private var presentation
    @Environment(\.scenePhase) private var scenePhase
    @Query(sort: \OneTask.createdAt, order: .reverse) private var tasks: [OneTask]
    @Query(sort: \OneEvent.start) private var events: [OneEvent]
    @Query private var alarms: [OneAlarm]

    @State private var showAllTasks = false
    @State private var showAllEvents = false
    @State private var calendarSnapshot: CalendarSnapshot?

    private let limit = 25

    private struct CalendarRequest: Equatable {
      let day: Date
      let upcomingOnly: Bool
      let version: Int
      let ready: Bool
      let hiddenCalendars: Set<String>
      let calendar: Calendar

      func window(now: Date) -> DateInterval {
        if upcomingOnly {
          return DateInterval(
            start: now, end: calendar.date(byAdding: .day, value: 7, to: now) ?? now)
        }
        return DateInterval(
          start: calendar.date(byAdding: .year, value: -2, to: now) ?? now,
          end: calendar.date(byAdding: .year, value: 2, to: now) ?? now)
      }
    }

    private struct CalendarSnapshot {
      let request: CalendarRequest
      /// Keep the source intact. A local mirror may appear or disappear after this read.
      let events: [ExternalEvent]
    }

    private struct EventHit: Identifiable {
      let id: String
      let title: String
      let calendarName: String
      let start: Date
      let color: Color
      let opened: SearchOpened
    }

    private struct Results {
      var tasks: [OneTask] = []
      var events: [EventHit] = []
      var alarms: [OneAlarm] = []
      var isEmpty: Bool { tasks.isEmpty && events.isEmpty && alarms.isEmpty }
    }

    /// Query characters only filter values. Source reads run once per range/version in the view task.
    private var calendarRequest: CalendarRequest? {
      guard calendar.isOn else { return nil }
      let cal = presentation.calendar
      let today = cal.startOfDay(for: presentation.now)
      let empty = trimmedQuery.isEmpty
      if empty {
        guard quick == .events else { return nil }
      } else {
        guard scope == .all || scope == .events else { return nil }
      }
      return CalendarRequest(
        day: today, upcomingOnly: empty, version: calendar.version,
        ready: calendar.isReady, hiddenCalendars: calendar.hiddenCalendarIDs, calendar: cal)
    }

    /// Reject stale/disabled snapshots immediately, before the replacement task gets its turn.
    private var systemEvents: [ExternalEvent] {
      guard let request = calendarRequest, let calendarSnapshot,
        calendarSnapshot.request == request
      else { return [] }
      return calendarSnapshot.events
    }

    /// Keep one range read per source version. Check local identities when consuming it,
    /// so an insert hides the matching occurrence and a deletion immediately reveals it.
    private var unmirrored: some Sequence<ExternalEvent> {
      let mirrors = Set(events.compactMap(\.externalID))
      return systemEvents.lazy.filter { !mirrors.contains($0.eventIdentifier) }
    }

    var body: some View {
      let r = computeResults()
      let showingQuery = !trimmedQuery.isEmpty
      List {
        if showingQuery {
          PillSwitcher(
            items: SearchScope.allCases, selection: $scope,
            title: { $0.rawValue }, identifier: { "search.scope." + $0.rawValue.lowercased() }
          )
          .listRowBackground(Color.clear)
          .listRowSeparator(.hidden)
          .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
        }
        if let quick {
          Section {
            Button {
              self.quick = nil
            } label: {
              Label("\(quick.rawValue) · Clear", systemImage: "xmark.circle.fill")
                .foregroundStyle(.secondary)
            }
          }
        }
        if !r.tasks.isEmpty {
          Section(header: header("Reminders", r.tasks.count)) {
            ForEach(showAllTasks ? r.tasks : Array(r.tasks.prefix(limit))) { task in
              Button {
                PerformanceTrace.shared.beginPage("reminder.editor")
                onOpen(.task(task))
              } label: {
                ResultRow(
                  symbol: task.isDone ? "checkmark.circle.fill" : "circle",
                  tint: task.isDone ? .green : .blue,
                  title: task.title, detail: detail(task), dimmed: task.isDone)
              }
              .accessibilityIdentifier("search.result")
            }
            if !showAllTasks, r.tasks.count > limit {
              Button("Show all \(r.tasks.count) reminders") { showAllTasks = true }
            }
          }
        }
        if !r.events.isEmpty {
          Section(header: header("Events", r.events.count)) {
            ForEach(showAllEvents ? r.events : Array(r.events.prefix(limit))) { hit in
              Button {
                if case .system(let id) = hit.opened {
                  if let native = calendar as? any NativeCalendarService {
                    native.edit(identifier: id, start: hit.start, end: nil, onComplete: nil)
                  } else {
                    onOpen(hit.opened)
                  }
                } else {
                  onOpen(hit.opened)
                }
              } label: {
                ResultRow(
                  symbol: "calendar", tint: hit.color, title: hit.title,
                  detail: dateLabel(hit.start) + " · " + hit.calendarName,
                  dimmed: hit.start < presentation.now)
              }
              .accessibilityIdentifier("search.result")
            }
            if !showAllEvents, r.events.count > limit {
              Button("Show all \(r.events.count) events") { showAllEvents = true }
            }
          }
        }
        if !r.alarms.isEmpty {
          Section(header: header("Alarms", r.alarms.count)) {
            ForEach(r.alarms) { alarm in
              Button {
                onOpen(.alarm(alarm))
              } label: {
                alarmRow(alarm)
              }
              .accessibilityIdentifier("search.result")
            }
          }
        }
      }
      .listStyle(.insetGrouped)
      .overlay {
        if showingQuery, r.isEmpty {
          ContentUnavailableView.search(text: trimmedQuery)
        } else if let quick, !showingQuery, r.isEmpty {
          ContentUnavailableView {
            Label("No \(quick.rawValue.lowercased())", systemImage: quick.symbol)
          } description: {
            Text("Nothing matches this filter right now.")
          } actions: {
            Button("Clear filter") { self.quick = nil }
          }
        }
      }
      .onChange(of: trimmedQuery) { _, _ in
        showAllTasks = false
        showAllEvents = false
      }
      .onChange(of: scope) { _, _ in
        showAllTasks = false
        showAllEvents = false
      }
      .onChange(of: quick) { _, _ in
        showAllTasks = false
        showAllEvents = false
      }
      .task(id: calendarRequest) {
        guard !Task.isCancelled else { return }
        if let request = calendarRequest {
          let values = await calendar.loadEvents(
            in: request.window(now: presentation.now), excluding: [])
          guard !Task.isCancelled else { return }
          calendarSnapshot = CalendarSnapshot(request: request, events: values)
        } else {
          calendarSnapshot = nil
        }
      }
      .onChange(of: scenePhase) { _, phase in
        if phase == .active, calendarRequest != nil { calendar.refresh() }
      }
    }

    private func header(_ title: String, _ count: Int) -> some View {
      HStack {
        Text(title)
        Spacer()
        Text("\(count)").monospacedDigit()
      }
    }

    private func computeResults() -> Results {
      if trimmedQuery.isEmpty, let quick {
        return quickResults(quick)
      }
      let words = SearchMatch.words(for: trimmedQuery)
      guard !words.isEmpty else { return Results() }
      let now = presentation.now
      let cal = presentation.calendar
      var out = Results()
      if scope == .all || scope == .reminders {
        out.tasks = tasks.filter { task in
          let fields =
            task.tags.isEmpty
            ? [task.title, task.note, task.listName]
            : [task.title, task.note, task.listName] + task.tags
          return SearchMatch.matches(words: words, in: fields)
        }
        .sorted {
          ($0.isDone ? 1 : 0, $0.due ?? .distantFuture) < (
            $1.isDone ? 1 : 0, $1.due ?? .distantFuture
          )
        }
      }
      if scope == .all || scope == .events {
        var upcoming: [EventHit] = []
        var past: [EventHit] = []
        // Match text before `calendar.isHidden(externalID:)` so non-matching events never touch EventKit.
        for e in events
        where SearchMatch.matches(
          words: words, in: [e.title, e.location ?? "", e.note, e.calendarName])
          && !calendar.isHidden(externalID: e.externalID)
        {
          let hit = EventHit(
            id: "o\(e.persistentModelID.hashValue)", title: e.title, calendarName: e.calendarName,
            start: e.start, color: calendar.color(forExternalID: e.externalID) ?? .blue,
            opened: .event(e))
          if hit.start >= now { upcoming.append(hit) } else { past.append(hit) }
        }
        // The whole system calendar, two years either side of today (events Today mirrored are already deduplicated).
        let windowStart = cal.date(byAdding: .year, value: -2, to: now) ?? now
        let windowEnd = cal.date(byAdding: .year, value: 2, to: now) ?? now
        for s in unmirrored
        where s.start < windowEnd && s.end > windowStart
          && SearchMatch.matches(words: words, in: [s.title, s.location, s.calendarTitle])
        {
          let hit = EventHit(
            id: "s\(s.id)", title: s.title, calendarName: s.calendarTitle,
            start: s.start, color: s.color, opened: .system(s.eventIdentifier))
          if hit.start >= now { upcoming.append(hit) } else { past.append(hit) }
        }
        // Upcoming first (soonest first), then the past (most recent first).
        upcoming.sort { $0.start < $1.start }
        past.sort { $0.start > $1.start }
        out.events = upcoming + past
      }
      if scope == .all || scope == .alarms {
        out.alarms = alarms.filter {
          SearchMatch.matches(
            words: words, in: [$0.label, alarmTime($0), $0.repeatValue, "alarm"])
        }
        .sorted { ($0.hour, $0.minute) < ($1.hour, $1.minute) }
      }
      return out
    }

    private func quickResults(_ q: SearchQuick) -> Results {
      let cal = presentation.calendar
      let now = presentation.now
      var out = Results()
      switch q {
      case .overdue:
        let todayStart = cal.startOfDay(for: now)
        out.tasks = tasks.filter { task in
          guard !task.isDone, let due = task.due else { return false }
          return due < todayStart
        }.sorted { ($0.due ?? .distantPast) < ($1.due ?? .distantPast) }
      case .today:
        let todayStart = cal.startOfDay(for: now)
        let tomorrowStart =
          cal.date(byAdding: .day, value: 1, to: todayStart)
          ?? todayStart.addingTimeInterval(86_400)
        out.tasks = tasks.filter { t in
          guard !t.isDone, let due = t.due else { return false }
          return due >= todayStart && due < tomorrowStart
        }
      case .flagged:
        out.tasks = tasks.filter { $0.flagged && !$0.isDone }
      case .events:
        let end = cal.date(byAdding: .day, value: 7, to: now) ?? now
        let window = DateInterval(start: now, end: end)
        var hits: [EventHit] = events.compactMap { e in
          guard
            let next = e.occurrences(in: window, calendar: cal).first(where: { $0 >= now }),
            !calendar.isHidden(externalID: e.externalID)
          else { return nil }
          return EventHit(
            id: "o\(e.persistentModelID.hashValue)", title: e.title, calendarName: e.calendarName,
            start: next, color: calendar.color(forExternalID: e.externalID) ?? .blue,
            opened: .event(e))
        }
        for s in unmirrored where s.start >= now && s.start < window.end {
          hits.append(
            EventHit(
              id: "s\(s.id)", title: s.title, calendarName: s.calendarTitle,
              start: s.start, color: s.color, opened: .system(s.eventIdentifier)))
        }
        out.events = hits.sorted { $0.start < $1.start }
      case .alarms:
        out.alarms = alarms.filter(\.isOn).sorted { ($0.hour, $0.minute) < ($1.hour, $1.minute) }
      }
      return out
    }

    private func dateLabel(_ date: Date) -> String {
      plannerDayLabel(date, runtime: presentation.runtime)
    }

    private func detail(_ t: OneTask) -> String {
      var parts: [String] = []
      if let due = t.due {
        parts.append("Due " + dateLabel(due))
      }
      if !t.listName.isEmpty { parts.append(ListName.display(t.listName)) }
      return parts.joined(separator: " · ")
    }

    private func alarmRow(_ alarm: OneAlarm) -> some View {
      let title = alarm.label.isEmpty ? "Alarm" : alarm.label
      let detail = alarmTime(alarm) + " · " + alarm.repeatValue
      return ResultRow(
        symbol: "alarm", tint: .orange, title: title, detail: detail, dimmed: !alarm.isOn)
    }

    private func alarmTime(_ a: OneAlarm) -> String {
      let p = AlarmPlan.timeParts(hour: a.hour, minute: a.minute, locale: presentation.locale)
      return p.time + (p.suffix.map { " " + $0 } ?? "")
    }
  }

  private struct ResultRow: View {
    @Environment(\.colorScheme) private var colorScheme
    let symbol: String
    let tint: Color
    let title: String
    let detail: String
    var dimmed = false

    var body: some View {
      HStack(spacing: 12) {
        Image(systemName: symbol)
          .font(.body.weight(.semibold))
          .foregroundStyle(tint.contrastForeground(for: colorScheme))
          .frame(width: 30, height: 30)
          .background(tint.gradient, in: Circle())
        TitleDetail(
          title: Text(title).foregroundStyle(dimmed ? .secondary : .primary),
          hasDetail: !detail.isEmpty
        ) {
          Text(detail).font(.caption).foregroundStyle(.secondary)
        }
        Spacer(minLength: 0)
      }
      .frame(minHeight: 44)
      .contentShape(Rectangle())
      .accessibilityElement(children: .combine)
    }
  }

  /// The last few searches the user submitted, kept on the device.
  private struct SearchMemory {
    let defaults: UserDefaults
    private let key = "today.search.recents"
    func load() -> [String] { defaults.stringArray(forKey: key) ?? [] }
    func clear() { defaults.removeObject(forKey: key) }
    func add(_ term: String) {
      let t = term.trimmingCharacters(in: .whitespaces)
      guard !t.isEmpty else { return }
      let list = ([t] + load().filter { $0.caseInsensitiveCompare(t) != .orderedSame }).prefix(6)
      defaults.set(Array(list), forKey: key)
    }
  }

#endif
