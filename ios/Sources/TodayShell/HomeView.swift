#if os(iOS)
  import FeatureActivity
  import FeatureAsk
  import FeatureCalendar
  import FeatureClock
  import FeatureHealth
  import FeatureReminders
  import FeatureSearch
  import FeatureSettings
  import FeatureToday
  import One
  import SwiftData
  import SwiftUI
  import TodayCore
  import TodayData
  import TodayDesignSystem
  import TodayPlannerUI
  import TodayPlatform
  import TodayShared

  enum TodayLens: String, CaseIterable, Identifiable {
    case day, week, month, year, lists

    var id: Self { self }

    var title: String {
      switch self {
      case .day: "Day"
      case .week: "Week"
      case .month: "Month"
      case .year: "Year"
      case .lists: "Reminders"
      }
    }

    var calendarMode: CalendarView.Mode? {
      switch self {
      case .week: .week
      case .month: .month
      case .year: .year
      case .day, .lists: nil
      }
    }

    init(_ mode: CalendarView.Mode) {
      switch mode {
      case .week: self = .week
      case .month: self = .month
      case .year: self = .year
      }
    }

    var route: String {
      switch self {
      case .day: "today"
      case .lists: "tasks"
      case .week, .month, .year: "calendar.\(rawValue)"
      }
    }
  }

  /// App shell: Day · Week · Month · Year · Reminders on top; a glass capsule with + and the Ask field beside the Today button.
  /// A swipe from the left edge opens conversation history in the sidebar.
  public struct HomeView: View {
    private let composition: ShellComposition
    private var session: PlannerSession { composition.session }
    private var presentation: PlannerPresentation { composition.presentation }
    private let diagnostics: LocalDiagnostics
    private let prepareData: (@MainActor (ModelContext) async -> Bool)?
    package init(
      composition: ShellComposition, diagnostics: LocalDiagnostics,
      prepareData: (@MainActor (ModelContext) async -> Bool)? = nil
    ) {
      self.composition = composition
      self.diagnostics = diagnostics
      self.prepareData = prepareData
      let defaults = composition.session.defaults
      let args = composition.arguments
      let today = composition.session.runtime.calendar.startOfDay(
        for: composition.session.runtime.now())
      _todayDay = State(initialValue: today)
      _todayReferenceNow = State(initialValue: composition.session.runtime.now())
      _lens = State(
        initialValue: Self.restored(
          TodayLens.self, key: Self.lensKey, defaults: defaults, arguments: args) ?? .day)
      _clockSection = State(
        initialValue: Self.restored(
          ClockSection.self, key: Self.clockSectionKey, defaults: defaults, arguments: args)
          ?? .alarms)
    }
    @State private var editor: OpenedEntry?

    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase

    /// Day · Week · Month · Year · Reminders on the top row. All of them share one day (`todayDay`).
    @State private var lens: TodayLens
    /// Alarms · World Clock · Stopwatch · Timer inside the Clock sheet.
    @State private var clockSection: ClockSection
    @State private var showsClock = false
    // The lens and the Clock section survive a restart (not in UI tests, which always start the same way).
    private static let lensKey = "today.last.lens"
    private static let clockSectionKey = "today.last.clockSection"
    private static let lastActivityPruneDayKey = "today.activity.lastPruneDay"
    private static func restored<T: RawRepresentable>(
      _: T.Type, key: String, defaults: UserDefaults, arguments: [String]
    ) -> T? where T.RawValue == String {
      guard !arguments.contains("-uiTesting") else { return nil }
      guard let raw = defaults.string(forKey: key) else { return nil }
      return T(rawValue: raw)
    }
    @State private var remindersPath: [ReminderTarget] = []
    /// The day Day shows; Week, Month and Year start from it and picking a day there opens it in Day.
    @State private var todayNowRequest = false
    @State private var todayReturnTicks = 0
    @State private var todayDay: Date
    @State private var todayReferenceNow: Date
    /// Isolated overlay state for the full-screen Chat page so opening, closing or prebuilding Chat
    /// never re-evaluates `HomeView.body` or any underlying lens.
    @State private var askOverlay = AskOverlayModel()
    @State private var pullWelcomes = 0
    @State private var showsSearch = false
    @State private var newItem: NewItem?
    @State private var timePreview: FindTimeRequest?
    // Session-only join. AlarmKit, recents and shared storage never receive reminder titles.
    @State private var workTimers: [UUID: PersistentIdentifier] = [:]
    @State private var showsSettings = false
    @State private var showsActivity = false
    /// The left drawer (conversation history). See `Drawer.swift` for how the drag works.
    @State private var drawer = DrawerModel()
    /// Preserved across lens switches (Day ↔ Week ↔ Month ↔ Year ↔ Reminders).
    @State private var yearMarks = YearMarksCache()
    @State private var monthMarks = MonthMarksCache()
    /// Deduplicates cold-launch `bootstrap()` against the initial `.inactive -> .active` transition.
    @State private var didCompleteInitialActivation = false
    /// A list screen is pushed inside Reminders; its back swipe owns the left edge.
    @State private var remindersPushed = false
    @State private var toast = UndoToast()
    @State private var tidying: TidyRoute?
    #if DEBUG
      @State private var shareImportTestState = ""
    #endif
    @Environment(\.undoManager) private var undoManager
    /// The keyboard is up (typing a new reminder inline, a list name, …): the floating bar steps aside instead of
    /// riding on top of the keyboard, where it would cover the row being edited and a tap would open Ask.
    @State private var keyboardUp = false

    public var body: some View {
      #if DEBUG
        let _ = StoreChurnProbe.countShellBody()
      #endif
      GeometryReader { geo in
        // The sidebar takes most of the width; the page slides aside and stays visible beside it.
        let full = geo.size.width
        let width = full * DrawerLayout.widthFraction
        ZStack(alignment: .leading) {
          DrawerSidebarHost(
            drawer: drawer, askOverlay: askOverlay, width: width,
            onNewChat: { openAsk(nil, fromSidebar: true) },
            onOpen: { openAsk($0, fromSidebar: true) },
            onSearch: {
              PerformanceTrace.shared.beginPage("search")
              showsSearch = true
            },
            onReminders: {
              select(.lists)
              drawer.set(open: false)
            },
            onClock: { openClock(clockSection) },
            onSettings: {
              PerformanceTrace.shared.beginPage("settings")
              showsSettings = true
            },
            onActivity: {
              PerformanceTrace.shared.beginPage("activity")
              showsActivity = true
            }
          )

          main
            .modifier(AskBackdropBehavior(model: askOverlay))
            .background(Color(.systemBackground))
            .background {
              if lens != .day { drawerPan(width: width) }
            }
            .modifier(
              DrawerMainSlide(
                model: drawer, width: width, size: geo.size, insets: geo.safeAreaInsets))

          // The visible strip of the page: a tap or a drag to the left closes the sidebar.
          DrawerDismissOverlay(drawer: drawer, fullWidth: full, drawerWidth: width)
        }
      }
      .overlay {
        AskOverlayHost(
          model: askOverlay, toast: toast, composition: composition,
          onClose: closeAsk, onMenu: openSidebarFromAsk,
          onOpenDay: { day in
            closeAsk()
            drawer.set(open: false, animated: false)
            lens = .day
            todayDay = session.runtime.calendar.startOfDay(for: day)
          }
        )
      }
      .overlay { PullToAskWelcomeEdge(trigger: pullWelcomes) }
      .sheet(item: $editor) {
        PlannerEditor(destination: $0, toast: toast, composition: composition)
      }
      .sheet(isPresented: $showsSettings) {
        ShellSettings(diagnostics: diagnostics, composition: composition)
      }
      .sheet(isPresented: $showsActivity) {
        ActivityView(
          activity: session.activity, flush: { session.ledger.flush(context) },
          undo: { await session.actions.undo($0, context: context) })
      }
      .environment(toast)
      .environment(session.actions)
      .environment(presentation)
      .environment(\.calendarCityDatabase, composition.world.database)
      .environment(\.askAbout, { openAsk(nil, subject: $0) })
      .environment(
        \.pullToAsk,
        {
          guard !askOverlay.isVisible, !drawer.isOpen, !keyboardUp else { return }
          openAsk(nil)
          pullWelcomes += 1
        }
      )
      .defaultAppStorage(session.defaults)
      .environment(\.calendar, session.runtime.calendar)
      .environment(\.locale, session.runtime.locale)
      .environment(\.timeZone, session.runtime.calendar.timeZone)
      .onAppear { toast.undoManager = undoManager }
      .onChange(of: undoManager) { _, new in toast.undoManager = new }
      .task {
        // Build the sidebar shortly after launch (off the cold-start path) so the first swipe is smooth.
        try? await Task.sleep(for: .seconds(1.5))
        drawer.isBuilt = true
      }
    }

    private var traceRoute: String { lens.route }

    private func select(_ destination: TodayLens) {
      if PerformanceTrace.enabled, destination != lens {
        PerformanceTrace.shared.begin(
          "\(traceRoute)_to_\(destination.route)", destination: destination.route)
      }
      lens = destination
    }

    /// Week, Month and Year are one Calendar page; its own mode changes (a month picked in Year) move the lens.
    private var calendarMode: Binding<CalendarView.Mode> {
      Binding(
        get: { lens.calendarMode ?? .week },
        set: { select(TodayLens($0)) })
    }

    private var listPushed: Bool { lens == .lists && remindersPushed }

    private var edgeSwipeEnabled: Bool { !listPushed }

    private func openClock(_ section: ClockSection) {
      clockSection = section
      PerformanceTrace.shared.beginPage("clock.\(section.rawValue)")
      showsClock = true
    }

    /// The bottom field and sidebar New chat start a new conversation; a sidebar row reopens that one.
    /// A new conversation uses the page built hidden ahead of time, so opening only reveals it.
    /// A chat about one item ("Ask AI" in its menu) is always a fresh page that carries the item.
    private func openAsk(
      _ thread: ChatThread?, subject: AskSubject? = nil, fromSidebar: Bool = false
    ) {
      PerformanceTrace.shared.beginPage("ai")
      // Opened from the sidebar, the sidebar stays underneath: Close goes back to it.
      if !fromSidebar { drawer.set(open: false, animated: false) }
      var transaction = Transaction()
      transaction.disablesAnimations = true
      withTransaction(transaction) {
        if thread != nil || subject != nil || askOverlay.route == nil
          || askOverlay.route?.used == true
        {
          askOverlay.route = AskRoute(thread: thread, subject: subject)
        }
        askOverlay.route?.used = true
        askOverlay.isVisible = true
      }
    }

    /// Back to the page. The conversation is already saved in the sidebar (from its first message); an unsent draft
    /// goes with it, since the next tap starts a new chat.
    private func closeAsk() {
      if PerformanceTrace.enabled { PerformanceTrace.shared.mark("chat.close_requested") }
      var transaction = Transaction()
      transaction.disablesAnimations = true
      withTransaction(transaction) { askOverlay.isVisible = false }
      // Once this page is off screen, build the next new chat hidden.
      Task {
        try? await Task.sleep(for: .milliseconds(350))
        prepareNewAsk()
      }
    }

    /// Builds a new, hidden Chat page unless an unused one is ready or Chat is on screen.
    private func prepareNewAsk() {
      guard !askOverlay.isVisible, askOverlay.route == nil || askOverlay.route?.used == true else {
        return
      }
      var transaction = Transaction()
      transaction.disablesAnimations = true
      withTransaction(transaction) { askOverlay.route = AskRoute(thread: nil) }
    }

    /// Chat's menu button: past chats are in the sidebar beside the page.
    private func openSidebarFromAsk() {
      closeAsk()
      drawer.set(open: true)
    }

    /// Reminders added from the Share sheet wait in the App Group (`ShareInbox`) until the app is active; they come in
    /// here as new reminders, with an Undo toast. UI tests leave the inbox alone unless they pass `-uiTestingShare <title>`,
    /// which puts one there first, or `-uiTestingShareInbox`, which reads what the real Share sheet left.
    private static var sharedTestItemQueued = false

    private func importShared() {
      let args = composition.arguments
      var inboxURL = ShareInbox.fileURL
      #if DEBUG
        let test = ShareImportUITesting(arguments: args)
        if let test { inboxURL = test.inboxURL }
      #endif
      if args.contains("-uiTesting"), !args.contains("-uiTestingShareInbox") {
        guard let i = args.firstIndex(of: "-uiTestingShare"), i + 1 < args.count else { return }
        if !Self.sharedTestItemQueued {
          Self.sharedTestItemQueued = true
          var item = SharedReminder(
            title: args[i + 1], note: "https://example.com", due: ShareInbox.due(for: .tomorrow))
          #if DEBUG
            if let test { item.id = test.id }
          #endif
          ShareInbox.append(item, at: inboxURL)
        }
      }
      // A separate context makes this transaction independent of unrelated, unsaved editor changes.
      // Autosave stays off: failure leaves only the durable inbox, never partially inserted tasks.
      let importing = ModelContext(context.container)
      importing.autosaveEnabled = false
      let listNames = ((try? context.fetch(FetchDescriptor<OneList>())) ?? []).map(\.name)
      let chosenList = Preferences.newReminderList(existing: listNames)
      let added: [OneTask]
      var acknowledge: ((Set<UUID>) -> Bool)? = nil
      #if DEBUG
        if test?.failAcknowledgment == true { acknowledge = { _ in false } }
      #endif
      do {
        let result = try ShareImport.run(
          at: inboxURL,
          committedIDs: {
            Set(try importing.fetch(FetchDescriptor<ShareImportReceipt>()).map(\.sharedID))
          },
          persist: { shared in
            let tasks = shared.map { s in
              let task = OneTask(title: s.title, note: s.note, due: s.due)
              if let chosenList { task.listName = chosenList }
              importing.insert(task)
              importing.insert(ShareImportReceipt(sharedID: s.id))
              return task
            }
            #if DEBUG
              // Explicit injection before save, not a spontaneous SwiftData failure.
              if test?.failSave == true { throw ShareImportUITesting.InjectedFailure.save }
            #endif
            try importing.save()
            return tasks.map(\.persistentModelID)
          }, acknowledge: acknowledge)
        added = result.added.compactMap { context.model(for: $0) as? OneTask }
        #if DEBUG
          shareImportTestState =
            test?.state(
              in: context.container, outcome: result.acknowledged ? "acknowledged" : "ack-failed")
            ?? ""
        #endif
      } catch {
        // Keep the original drafts for the next activation. Do not roll back the UI's context.
        #if DEBUG
          importing.rollback()
          shareImportTestState = test?.state(in: context.container, outcome: "save-failed") ?? ""
        #endif
        return
      }
      guard !added.isEmpty else { return }
      session.activity.record(ActivityEvents.shareImport(count: added.count))
      let entries = added.map {
        session.ledger.record(
          .created, task: $0, title: $0.title, after: LedgerFormat.time($0.due, none: ""),
          actor: .share,
          channel: .share, context: context)
      }
      toast.show(
        added.count == 1
          ? "Added “\(added[0].title)” from Share" : "Added \(added.count) reminders from Share"
      ) {
        // Receipts survive Undo, including when inbox acknowledgment failed.
        added.forEach { context.delete($0) }
        try? context.save()
        entries.forEach { session.ledger.recordUndo(of: $0, context: context) }
        #if DEBUG
          shareImportTestState = test?.state(in: context.container, outcome: "undone") ?? ""
        #endif
      }
    }

    /// UI tests only (`-uiTesting -uiTestingAddReminder <title>`): adds one reminder without typing it.
    private static func seedUITestReminder(_ context: ModelContext, arguments: [String]) {
      let args = arguments
      guard args.contains("-uiTesting"), let i = args.firstIndex(of: "-uiTestingAddReminder"),
        i + 1 < args.count
      else { return }
      context.insert(OneTask(title: args[i + 1]))
    }

    private func drawerPan(width: CGFloat) -> some View {
      HomeDrawerPan(
        drawer: drawer, askOverlay: askOverlay, width: width, agenda: lens == .day,
        edgeSwipeEnabled: edgeSwipeEnabled, openSidebarFromAsk: openSidebarFromAsk)
    }

    private var page: some View {
      VStack(spacing: 0) {
        Color.clear
          .frame(width: ButtonConfiguration.minimumHitSize, height: 1)
          .accessibilityElement()
          .accessibilityLabel("Open menu")
          .accessibilityHint(
            "Shows chats, Search, Clock and Settings. You can also swipe from the left edge."
          )
          .accessibilityAddTraits(.isButton)
          .accessibilityAction { drawer.set(open: true) }
          .accessibilityIdentifier("Open menu")
          .frame(maxWidth: .infinity, alignment: .leading)
        Group {
          switch lens {
          case .day:
            MonthCalendar(
              calendar: session.calendar, day: $todayDay, foldKey: "today.today.monthWeekMode",
              startsFolded: true, namesMonth: true,
              monthAccessory: AnyView(
                HStack(spacing: 8) {
                  TodayHealthSummary(isToday: showsToday)
                  addPill
                }
              ),
              monthMarks: monthMarks
            ) { _ in
              DayAgenda(
                day: $todayDay, nowRequest: $todayNowRequest,
                openTask: { editor = .task($0) },
                openEvent: { editor = .local($0) }, openAlarm: { editor = .alarm($0) },
                openTimer: { openClock(.timer) }, actions: session.actions,
                calendar: session.calendar, timers: session.timers,
                reminders: session.reminders, ledger: session.ledger, travel: session.travel,
                presentation: presentation, showsUndoToast: false,
                openTidy: { tidying = TidyRoute(overdue: $0) },
                openAlarms: { openClock(.alarms) },
                lookAhead: {
                  timePreview = FindTimeRequest(day: todayDay, days: 7, selected: nil)
                }, workTimers: workTimers
              )
              .background {
                GeometryReader { geometry in
                  drawerPan(width: geometry.size.width * DrawerLayout.widthFraction)
                }
              }
              .overlay(alignment: .bottom) {
                DrawerGatedUndoToast(drawer: drawer, isVisible: !keyboardUp)
              }
            }
          case .week, .month, .year:
            CalendarView(
              day: $todayDay, mode: calendarMode,
              calendar: session.calendar, actions: session.actions, ledger: session.ledger,
              alarms: session.alarms, onOpenTask: { editor = .task($0) },
              onOpenAlarm: { editor = .alarm($0) },
              onOpenDay: { picked in
                todayDay = picked
                select(.day)
              },
              yearMarks: yearMarks, monthMarks: monthMarks)
          case .lists:
            RemindersView(
              isPushed: $remindersPushed,
              path: $remindersPath.performanceAction { $0.isEmpty ? nil : "reminders.list" },
              sync: session.reminders, actions: session.actions, ledger: session.ledger,
              alarms: session.alarms, presentation: presentation,
              openSettings: composition.openSettings,
              requestAccess: {
                await FirstRun.reminders(
                  session.reminders, defaults: session.defaults, arguments: composition.arguments)
              })
          }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
          if PerformanceTrace.enabled {
            PerformanceContentProbe(
              route: traceRoute, generation: PerformanceTrace.shared.generation,
              bootstrapComplete: PerformanceTrace.shared.bootstrapComplete)
          }
        }
      }
      .safeAreaInset(edge: .bottom) { if !keyboardUp { bottomBar } }
      .onReceive(
        NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)
      ) { _ in
        // Chat covers the page and owns its keyboard; the page does not re-lay out under it.
        if !askOverlay.isVisible, !KeyboardWarmup.isRunning { keyboardUp = true }
      }
      .onReceive(
        NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)
      ) { _ in
        keyboardUp = false
      }
      .sheet(item: $timePreview) { request in
        FindTimeSheet(request: request, session: session, workTimers: workTimers) { timer, task in
          let running = Set(session.timers.timers.map(\.id))
          workTimers = workTimers.filter { running.contains($0.key) }
          workTimers[timer] = task
        }
      }
      .environment(\.findTime, { findTime(for: $0) })
      .sheet(isPresented: $showsSearch) {
        SearchView(calendar: session.calendar, defaults: session.defaults) { destination in
          PlannerEditor(destination: destination, toast: toast, composition: composition)
        }
      }
      .sheet(item: $tidying) { route in
        TidySheet(
          overdue: route.overdue, actions: session.actions, ledger: session.ledger,
          presentation: presentation, toast: toast)
      }
      .sheet(isPresented: $showsClock) {
        AlarmsView(
          section: $clockSection, alarms: session.alarms, timers: session.timers,
          notifications: session.notifications, soundPreview: session.soundPreview,
          worldClock: composition.world, stopwatch: composition.stopwatch,
          now: session.runtime.now, defaults: session.defaults,
          arguments: composition.arguments, onAlarmCreated: composition.recordCreatedAlarm,
          showUndo: toast.show
        )
        .padding(.top, 12)
        .safeAreaInset(edge: .bottom) { UndoToastView() }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
      }
      .sheet(item: $newItem) { item in
        switch item {
        case .reminder(let listName):
          TaskEditor(
            actions: session.actions, ledger: session.ledger, reminders: session.reminders,
            alarms: session.alarms, presentation: presentation, newReminderList: listName)
        case .event:
          EventEditor(
            day: newEventDay, calendar: session.calendar,
            actions: session.actions, ledger: session.ledger, alarms: session.alarms,
            presentation: presentation)
        case .alarm:
          AlarmEditor(
            alarms: session.alarms, soundPreview: session.soundPreview, runtime: session.runtime,
            defaults: session.defaults, onCreated: composition.recordCreatedAlarm
          ).performanceDestination("alarm.editor")
        }
      }
    }

    private var addPill: some View {
      plusButton {
        Image(systemName: "plus")
          .font(PillStyle.Control.font)
          .frame(width: PillStyle.Control.height + 10, height: PillStyle.Control.height)
          .background(PillStyle.fill(selected: false), in: Capsule())
          .foregroundStyle(PillStyle.text(selected: false))
          .frame(minHeight: PillStyle.tapHeight)
          .contentShape(Rectangle())
      }
    }

    private var main: some View {
      page
        .task { await bootstrap() }
        .onAppear { LaunchTimer.markFirstFrame() }
        .overlay(alignment: .topLeading) {
          if PerformanceTrace.enabled {
            Text(PerformanceTrace.shared.report).font(.system(size: 1)).opacity(0.01)
              .accessibilityIdentifier("performance.trace")
              .accessibilityLabel(PerformanceTrace.shared.report)
              .allowsHitTesting(false)
          }
          // UI tests read the cold start time from this invisible label.
          if ProcessInfo.processInfo.arguments.contains("-uiTesting"),
            let ms = LaunchTimer.milliseconds
          {
            Text(String(ms)).font(.system(size: 1)).opacity(0.01).accessibilityIdentifier(
              "coldStartMs"
            ).accessibilityLabel(String(ms))
          }
          #if DEBUG
            if composition.arguments.contains("-uiTestingStoreChurn") { StoreChurnProbe() }
            if composition.arguments.contains("-uiTestingSyncDump"),
              let sync = session.reminders as? RemindersSync
            {
              SyncDumpProbe(sync: sync)
            }
            if !shareImportTestState.isEmpty {
              Text(shareImportTestState).font(.system(size: 1)).opacity(0.01)
                .accessibilityIdentifier("shareImport.testState")
                .accessibilityLabel(shareImportTestState)
                .allowsHitTesting(false)
            }
          #endif
        }
        // Timers follow AlarmKit on every page, so the Today row appears the moment one starts (also from Siri).
        .task { await session.timers.watch() }
        // Store observation lives in children so saves and EventKit changes never re-run the shell.
        .background { ReminderSignatureObserver(session: session) }
        .background { FocusHydrationObserver(session: session) }
        .background {
          CalendarVersionObserver(session: session, dropDeletedMirrors: dropDeletedMirrors)
        }
        .onChange(of: QuickAction.shared.pending, initial: true) { _, type in
          guard let type else { return }
          QuickAction.shared.pending = nil
          dismissOverlays()
          switch type {
          case "com.luworks.today.ask": openAsk(nil)
          case "com.luworks.today.newTask": newReminder()
          case "com.luworks.today.newAlarm": presentNewItem(.alarm)
          case "com.luworks.today.newEvent": newEvent()
          default: break
          }
        }
        .onChange(of: lens) { previous, l in
          if l == .day {
            todayDay = session.runtime.refreshedTodayDay(
              todayDay, previousNow: todayReferenceNow, now: session.runtime.now())
          }
          if previous == .day || l == .day { todayReferenceNow = session.runtime.now() }
          session.defaults.set(l.rawValue, forKey: Self.lensKey)
          session.activity.record(ActivityEvents.screenOpen(l.route))
        }
        .onChange(of: showsClock) { _, shown in
          if shown { session.activity.record(ActivityEvents.screenOpen("clock")) }
        }
        .onChange(of: clockSection) { _, s in
          session.defaults.set(s.rawValue, forKey: Self.clockSectionKey)
        }
        .onChange(of: scenePhase) { previous, phase in
          if previous == .active {
            didCompleteInitialActivation = true
          }
          if phase == .active {
            let isInitialActivation = !didCompleteInitialActivation
            didCompleteInitialActivation = true
            todayDay = session.runtime.refreshedTodayDay(
              todayDay, previousNow: todayReferenceNow, now: session.runtime.now())
            todayReferenceNow = session.runtime.now()
            if PerformanceTrace.enabled, PerformanceTrace.shared.launchComplete {
              // Covered roots cannot prove the visible page resumed. Keep those samples absent.
              if !askOverlay.isVisible, !showsSettings, !showsActivity, !showsSearch,
                newItem == nil, timePreview == nil, !showsClock, !drawer.isOpen,
                remindersPath.isEmpty
              {
                PerformanceTrace.shared.begin("resume_to_content_layout", destination: traceRoute)
              } else {
                PerformanceTrace.shared.mark("skip.resume_covered_root")
              }
            }
            if !isInitialActivation {
              dropDeletedMirrors()
              importShared()
              session.timers.refresh()
              session.widget.scheduleUpdate()
              Task {
                await session.activity.importOutboxAsync()
                await session.notifications.resync()
              }
            }
          }
          if phase == .background {
            didCompleteInitialActivation = true
            session.ledger.flush(context)
            session.activity.flushInBackground()
            updateWidgets()
            session.widget.scheduleBackgroundRefresh()
          }
        }
        // Widget rows link here (today://today?day=…): open Today on that day.
        .onOpenURL { url in
          guard let day = WidgetLink.day(from: url) else { return }
          dismissOverlays()
          lens = .day
          todayDay = day
        }
    }

    private func bootstrap() async {
      if PerformanceTrace.enabled { PerformanceTrace.shared.mark("bootstrap_start") }
      if let prepareData {
        guard await prepareData(context) else { return }
      }
      // Live starts empty. Only an injected development composition may prepare fixtures.
      ListActions.ensureLists(in: context, runtime: session.runtime)
      #if DEBUG
        // UI-test hooks on the simulator's own calendar (see CalendarSync and ios/README.md).
        let args = composition.arguments
        if let i = args.firstIndex(of: "-debugDeleteSystemEvent"), i + 1 < args.count {
          (session.calendar as? CalendarSync)?.debugDeleteSystemEvents(titled: args[i + 1])
        }
        if let i = args.firstIndex(of: "-debugCreateSystemEvent"), i + 1 < args.count {
          (session.calendar as? CalendarSync)?.debugCreateSystemEvent(
            titled: args[i + 1], repeating: false)
        }
        if let i = args.firstIndex(of: "-debugCreateRepeatingEvent"), i + 1 < args.count {
          (session.calendar as? CalendarSync)?.debugCreateSystemEvent(
            titled: args[i + 1], repeating: true)
        }
      #endif
      Self.seedUITestReminder(context, arguments: composition.arguments)
      importShared()
      await FirstRun.calendar(
        session.calendar, defaults: session.defaults, arguments: composition.arguments)
      if PerformanceTrace.enabled { PerformanceTrace.shared.finishBootstrap() }
      // Off the cold-start path, build the Chat page hidden on the very next turn so even the
      // first tap only reveals it.
      await Task.yield()
      prepareNewAsk()
      // The first keyboard of the process is slow to load; load it now so the first Chat tap is
      // as quick as later ones.
      if !askOverlay.isVisible, editor == nil, newItem == nil, timePreview == nil, !showsSearch,
        !showsSettings,
        !showsActivity, !showsClock
      {
        KeyboardWarmup.run()
      }
      await session.activity.importOutboxAsync()
      await pruneActivityIfNeeded()
    }

    private func pruneActivityIfNeeded() async {
      let calendar = session.runtime.calendar
      let today = calendar.startOfDay(for: session.runtime.now())
      let lastInterval = session.defaults.double(forKey: Self.lastActivityPruneDayKey)
      if lastInterval > 0 {
        let lastDay = Date(timeIntervalSince1970: lastInterval)
        if calendar.isDate(lastDay, inSameDayAs: today) { return }
      }
      await session.activity.pruneAsync()
      guard !Task.isCancelled else { return }
      session.defaults.set(today.timeIntervalSince1970, forKey: Self.lastActivityPruneDayKey)
    }

    /// Rewrites the Lock Screen / Home Screen widget snapshot synchronously (used before backgrounding).
    private func updateWidgets() {
      session.widget.rewriteFromStore()
    }

    private func dropDeletedMirrors() {
      let mirrored =
        (try? context.fetch(
          FetchDescriptor<OneEvent>(predicate: #Predicate { $0.externalID != nil }))) ?? []
      guard !mirrored.isEmpty else { return }
      let gone = session.calendar.removedMirrors(mirrored)
      guard !gone.isEmpty else { return }
      for event in gone {
        session.ledger.record(
          .deleted, kind: "event", title: event.title, before: DayLabel.withTime(event.start),
          actor: .agent("Apple Calendar"), channel: .sync, approval: .observed, context: context)
        context.delete(event)
      }
      try? context.save()
    }

    // MARK: Bottom controls

    private var bottomBar: some View {
      VStack(spacing: 8) {
        if lens != .day { DrawerGatedUndoToast(drawer: drawer) }
        dock
      }
    }

    /// The "Ask or add…" field in a glass capsule; the Today circle sits beside it.
    private var dock: some View {
      GlassEffectContainer(spacing: 10) {
        HStack(spacing: 10) {
          HStack(spacing: 0) {
            if lens != .day {
              plusButton {
                Image(systemName: "plus")
                  .font(ButtonConfiguration.Icon.font)
                  .frame(
                    width: ButtonConfiguration.minimumHitSize,
                    height: ButtonConfiguration.minimumHitSize
                  )
                  .contentShape(Rectangle())
              }
            }
            askField
            Button {
              findTime(for: nil)
            } label: {
              Image(systemName: "calendar.badge.clock")
                .font(.title3.weight(.medium))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressScale())
            .accessibilityLabel("Find Time")
            .accessibilityHint("Compare your reminders with calendar openings.")
            .accessibilityIdentifier("dock.findTime")
          }
          .padding(.horizontal, 5)
          .frame(height: 56)
          .glassEffect(.regular, in: Capsule())

          todayButton
            .glassEffect(.regular.interactive(), in: Circle())
        }
      }
      .padding(.horizontal, 20)
      .padding(.top, 4)
      .padding(.bottom, 2)
      .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    private var showsToday: Bool {
      todayDay == session.runtime.calendar.startOfDay(for: session.runtime.now())
    }

    /// Back to Day, on today, scrolled to Now. Marked with a dot while anything else is on screen.
    private var todayButton: some View {
      let tint = TodayButtonColor(stored: todayButtonColor).color
      let marked = lens != .day || !showsToday
      return Button {
        let alreadyDay = lens == .day
        todayNowRequest = true
        todayDay = session.runtime.calendar.startOfDay(for: session.runtime.now())
        select(.day)
        if alreadyDay { todayReturnTicks += 1 }
      } label: {
        Image(systemName: "sun.max")
          .symbolVariant(marked ? .none : .fill)
          .font(ButtonConfiguration.Icon.font)
          .foregroundStyle(tint)
          .overlay(alignment: .topTrailing) {
            if marked {
              Circle().fill(tint).frame(width: 7, height: 7).offset(x: 5, y: -2)
            }
          }
          .frame(width: 56, height: 56)
          .contentShape(.interaction, Circle())
      }
      .buttonStyle(PressScale())
      .sensoryFeedback(InteractionFeedback.selection, trigger: todayReturnTicks)
      .accessibilityLabel("Today")
      .accessibilityValue(marked ? "Showing another day" : "")
      .accessibilityIdentifier("today.button")
      .contextMenu {
        ForEach([TodayLens.day, .week, .month, .year]) { item in
          Button(item.title) { select(item) }
            .accessibilityIdentifier("today.lens.\(item.rawValue)")
        }
      }
      .sensoryFeedback(InteractionFeedback.selection, trigger: lens)
    }

    private var askField: some View {
      Button {
        openAsk(nil)
      } label: {
        Text("Ask or add…")
          .font(.body)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .padding(.leading, lens == .day ? 14 : 4)
          .frame(
            maxWidth: .infinity, minHeight: ButtonConfiguration.minimumHitSize, alignment: .leading
          )
          .contentShape(Rectangle())
      }
      .buttonStyle(PressScale())
      .accessibilityLabel("Chat")
      .accessibilityIdentifier("Ask AI or add anything")
      .accessibilityHint("Starts a new chat. You can also pull down on Today or Calendar.")
    }

    private var newEventDay: Date {
      lens == .lists ? session.runtime.now() : todayDay
    }

    private func dismissOverlays() {
      if askOverlay.isVisible { closeAsk() }
      editor = nil
      showsSettings = false
      showsActivity = false
      showsSearch = false
      showsClock = false
      tidying = nil
      timePreview = nil
      newItem = nil
      drawer.set(open: false, animated: false)
    }

    /// A new event: Apple's own editor when Calendar access is on (presented by UIKit, see `NativeEvents`), else ours.
    private func newEvent() {
      guard session.calendar.usesNativeEditor else {
        presentNewItem(.event)
        return
      }
      guard let native = session.calendar as? any NativeCalendarService else {
        presentNewItem(.event)
        return
      }
      native.edit(
        identifier: nil,
        start: EventEditor.defaultStart(
          for: newEventDay, now: session.runtime.now(),
          calendar: session.runtime.calendar), end: nil, onComplete: nil)
    }

    @AppStorage(TodayButtonColor.storageKey) private var todayButtonColor = TodayButtonColor.green
      .stored

    private var newReminderListName: String? {
      guard lens == .lists, let target = remindersPath.last else { return nil }
      switch target {
      case .defaultList: return ""
      case .list(let id):
        guard let list: OneList = context.registeredModel(for: id), !list.isDeleted else {
          return nil
        }
        return list.name
      default: return nil
      }
    }

    private func newReminder() {
      if let listName = newReminderListName {
        presentNewItem(.reminder(listName: listName))
      } else {
        let lists = (try? context.fetch(FetchDescriptor<OneList>())) ?? []
        let listName = Preferences.newReminderList(
          existing: lists.filter { !$0.isDeleted }.map(\.name), session.defaults)
        presentNewItem(.reminder(listName: listName ?? ""))
      }
    }

    private func presentNewItem(_ item: NewItem) {
      let route: String
      switch item {
      case .reminder: route = "reminder.editor"
      case .event: route = "event.editor"
      case .alarm: route = "alarm.editor"
      }
      PerformanceTrace.shared.beginPage(route)
      newItem = item
    }

    private func findTime(for task: OneTask?) {
      let days = lens == .month || lens == .year ? 30 : (lens == .week ? 7 : 1)
      let day = task == nil && lens != .lists ? todayDay : presentation.now
      timePreview = FindTimeRequest(day: day, days: days, selected: task?.persistentModelID)
    }

    /// Keep the direct creation paths ahead of the optional planning tools.
    private func plusButton<PlusLabel: View>(@ViewBuilder label: () -> PlusLabel) -> some View {
      Menu {
        Button {
          newReminder()
        } label: {
          Label("New Reminder", systemImage: "checklist")
        }
        Button {
          newEvent()
        } label: {
          Label("New Event", systemImage: "calendar")
        }
        Button {
          presentNewItem(.alarm)
        } label: {
          Label("New Alarm", systemImage: "alarm")
        }
        Divider()
        Button {
          openClock(.timer)
        } label: {
          Label("Timer", systemImage: "timer")
        }
        Button {
          findTime(for: nil)
        } label: {
          Label("Find Time", systemImage: "calendar.badge.clock")
        }
      } label: {
        label()
      }
      .tint(.primary)
      .accessibilityIdentifier("New")
      .accessibilityLabel("Add")
      .accessibilityHint("Add a reminder, event or alarm, open Timer, or find time.")
    }

  }

  /// Isolated overlay model for the full-screen Chat page, mirroring `DrawerModel`.
  @MainActor
  @Observable
  private final class AskOverlayModel {
    var route: AskRoute?
    var isVisible = false
  }

  /// Hosts the prebuilt/visible Ask overlay so opening, closing or preparing Chat never re-renders
  /// `HomeView.body` or the underlying planner lenses.
  private struct AskOverlayHost: View {
    let model: AskOverlayModel
    let toast: UndoToast
    let composition: ShellComposition
    let onClose: () -> Void
    let onMenu: () -> Void
    let onOpenDay: (Date) -> Void

    var body: some View {
      GeometryReader { geometry in
        if let route = model.route {
          AskScreen(
            thread: route.thread, subject: route.subject, toast: toast, composition: composition,
            isPresented: model.isVisible,
            onClose: onClose,
            onMenu: onMenu,
            onBack: { _ in },
            onAdded: { _ in },
            onOpenDay: onOpenDay
          )
          .id(route.id)
          .background(Color(.systemBackground).ignoresSafeArea())
          // A hidden page stays mounted below the screen, out of hit testing; AskView drops its header and editor.
          .offset(y: model.isVisible ? 0 : geometry.size.height + 640)
          .opacity(model.isVisible ? 1 : 0)
          .transaction { if !model.isVisible { $0.disablesAnimations = true } }
          .allowsHitTesting(model.isVisible)
          .accessibilityAddTraits(model.isVisible ? .isModal : [])
          .accessibilityHidden(!model.isVisible)
        }
      }
      .allowsHitTesting(model.isVisible)
    }
  }

  private struct AskAccessibilityHidden: ViewModifier {
    let model: AskOverlayModel

    func body(content: Content) -> some View {
      content.accessibilityHidden(model.isVisible)
    }
  }

  private struct AskBackdropBehavior: ViewModifier {
    let model: AskOverlayModel

    func body(content: Content) -> some View {
      content
        .accessibilityHidden(model.isVisible)
        .ignoresSafeArea(.keyboard, edges: model.isVisible ? .bottom : [])
    }
  }

  private struct HomeDrawerPan: View {
    let drawer: DrawerModel
    let askOverlay: AskOverlayModel
    let width: CGFloat
    let agenda: Bool
    let edgeSwipeEnabled: Bool
    let openSidebarFromAsk: () -> Void

    var body: some View {
      DrawerPan(
        isEnabled: !drawer.isOpen && (askOverlay.isVisible || edgeSwipeEnabled),
        onAgenda: agenda && !askOverlay.isVisible,
        changed: { translation in
          if !askOverlay.isVisible {
            drawer.dragChanged(translation: translation, directionConfirmed: agenda)
          }
        },
        ended: { translation, projected in
          if askOverlay.isVisible {
            if translation.width > 60 { openSidebarFromAsk() }
          } else if agenda {
            drawer.set(
              open: AgendaSwipe.shouldOpen(distance: translation.width, projected: projected))
          } else {
            drawer.dragEnded(width: width, projected: projected)
          }
        },
        cancelled: { drawer.dragCancelled(width: width) })
    }
  }

  private struct DrawerSidebarHost: View {
    let drawer: DrawerModel
    let askOverlay: AskOverlayModel
    let width: CGFloat
    let onNewChat: () -> Void
    let onOpen: (ChatThread) -> Void
    let onSearch: () -> Void
    let onReminders: () -> Void
    let onClock: () -> Void
    let onSettings: () -> Void
    let onActivity: () -> Void

    var body: some View {
      if drawer.isBuilt {
        Sidebar(
          drawer: drawer, width: width,
          onNewChat: onNewChat,
          onOpen: onOpen,
          onSearch: onSearch,
          onReminders: onReminders,
          onClock: onClock,
          onSettings: onSettings,
          onActivity: onActivity,
          close: { drawer.set(open: false) }
        )
        .frame(width: width)
        .modifier(AskAccessibilityHidden(model: askOverlay))
        .modifier(DrawerSidebarSlide(model: drawer, width: width))
      }
    }
  }

  private struct DrawerDismissOverlay: View {
    let drawer: DrawerModel
    let fullWidth: CGFloat
    let drawerWidth: CGFloat

    var body: some View {
      if drawer.isOpen {
        Button {
          drawer.set(open: false)
        } label: {
          Color.clear
            .frame(width: fullWidth - drawerWidth)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Close sidebar")
        .modifier(DrawerDrag(model: drawer, width: drawerWidth))
        .frame(maxWidth: .infinity, alignment: .trailing)
        .ignoresSafeArea()
      }
    }
  }

  private struct DrawerGatedUndoToast: View {
    let drawer: DrawerModel
    var isVisible = true

    var body: some View {
      if isVisible, !drawer.isOpen { UndoToastView() }
    }
  }

  /// Watches Apple Calendar changes in an isolated child so `HomeView.body` never observes
  /// `session.calendar.version`.
  private struct CalendarVersionObserver: View {
    let session: PlannerSession
    let dropDeletedMirrors: @MainActor () -> Void
    @State private var initialVersion: Int?

    var body: some View {
      let version = session.calendar.version
      Color.clear
        .accessibilityHidden(true)
        .task(id: version) {
          if initialVersion == nil {
            initialVersion = version
            return
          }
          do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
          guard !Task.isCancelled else { return }
          dropDeletedMirrors()
          session.widget.scheduleUpdate()
        }
    }
  }

  /// What the AI screen opens on. A fresh id per conversation, so a new chat always starts clean.
  /// Today's overdue reminders waiting in the Tidy sheet.
  struct TidyRoute: Identifiable {
    let id = UUID()
    let overdue: [OneTask]
  }

  struct AskRoute: Identifiable {
    let id = UUID()
    let thread: ChatThread?
    /// The item this chat was opened about, from an item's "Ask AI" menu row.
    var subject: AskSubject? = nil
    /// Shown at least once: the next new chat needs a new page.
    var used = false
  }

  enum NewItem: Hashable, Identifiable {
    case reminder(listName: String), event, alarm
    var id: Self { self }
  }

  #if DEBUG
    /// Isolates the inbox beside a named UI-test store. No real App Group data is read or cleared.
    private struct ShareImportUITesting {
      let id: UUID
      let title: String
      let inboxURL: URL
      let failAcknowledgment: Bool
      let failSave: Bool

      enum InjectedFailure: Error { case save }

      init?(arguments args: [String]) {
        func value(_ flag: String) -> String? {
          guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
          return args[i + 1]
        }
        guard args.contains("-uiTesting"), let store = value("-uiTestingStore"),
          let rawID = value("-uiTestingShareID"), let id = UUID(uuidString: rawID),
          let title = value("-uiTestingShareProbeTitle")
        else { return nil }
        self.id = id
        self.title = title
        inboxURL = FileManager.default.temporaryDirectory.appendingPathComponent(
          "\(store).share-inbox.json")
        failAcknowledgment = args.contains("-uiTestingShareFailAcknowledgment")
        failSave = args.contains("-uiTestingShareFailSave")
      }

      @MainActor
      func state(in container: ModelContainer, outcome: String) -> String {
        // Read committed rows through a fresh context, rather than the UI's pending inserts/deletes.
        let saved = ModelContext(container)
        do {
          let tasks = try saved.fetch(FetchDescriptor<OneTask>()).filter { $0.title == title }.count
          let receipts = try saved.fetch(FetchDescriptor<ShareImportReceipt>()).filter {
            $0.sharedID == id
          }.count
          let pending = try ShareInbox.read(at: inboxURL).filter { $0.id == id }.count
          return "\(outcome);tasks=\(tasks);receipts=\(receipts);pending=\(pending)"
        } catch { return "probe-failed" }
      }
    }
  #endif

#endif
