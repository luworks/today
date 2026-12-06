#if os(iOS)
  import One
  import SwiftData
  import SwiftUI
  import TodayCore
  import TodayDesignSystem
  import TodayPlatform
  import UserNotifications

  /// Clock, a sheet over Today (from the sidebar, + → Timer, the Next alarm line and a running timer row). Its Alarms
  /// section is modeled on the Alarms tab of Apple's Clock app: big light times with a small AM/PM and a green switch per row.
  /// No Edit button or large title; swipe left or long-press a row to delete. + at the right of the switcher adds an
  /// alarm (Alarms) or a city (World Clock).
  /// Alarms are real: each one is an AlarmKit alarm (they ring through Silent and Focus). The tasks and events
  /// you marked "Ring as alarm" follow in their own section. Reminders and event alerts live in Apple Reminders / Calendar.
  /// Like Clock, it has four sections (Alarms · World Clock · Stopwatch · Timer), picked from a quiet switcher at the
  /// top. The section lives in `HomeView`, so closing Clock and coming back finds the same one.
  /// The Timer section (`TimerSection`) is a copy of Apple's Timers screen: wheel picker, Recents, running timers (AlarmKit countdowns).
  package struct AlarmsView: View {
    @Binding var section: ClockSection
    @Environment(\.modelContext) private var context
    @Environment(PlannerPresentation.self) private var presentation
    @State private var editing: OneAlarm?
    @State private var adding = false
    @State private var addingCity = false
    private let center: any AlarmService
    private let timers: any TimerService
    private let notifications: any NotificationService
    private let soundPreview: any SoundPreviewing
    private let worldClock: WorldClockStore
    private let stopwatch: StopwatchModel
    private let now: () -> Date
    private let defaults: UserDefaults
    private let arguments: [String]
    private let onAlarmCreated: (OneAlarm, ModelContext) -> Void
    private let showUndo: (String, @escaping () -> Void) -> Void

    package init(
      section: Binding<ClockSection>, alarms: any AlarmService, timers: any TimerService,
      notifications: any NotificationService, soundPreview: any SoundPreviewing,
      worldClock: WorldClockStore, stopwatch: StopwatchModel, now: @escaping () -> Date,
      defaults: UserDefaults, arguments: [String],
      onAlarmCreated: @escaping (OneAlarm, ModelContext) -> Void,
      showUndo: @escaping (String, @escaping () -> Void) -> Void
    ) {
      _section = section
      center = alarms
      self.timers = timers
      self.notifications = notifications
      self.soundPreview = soundPreview
      self.worldClock = worldClock
      self.stopwatch = stopwatch
      self.now = now
      self.defaults = defaults
      self.arguments = arguments
      self.onAlarmCreated = onAlarmCreated
      self.showUndo = showUndo
    }

    package var body: some View {
      VStack(spacing: 0) {
        ClockSectionBar(
          selection: $section.performanceAction { "clock.\($0.rawValue)" }, add: addAction
        )
        .padding(.horizontal, 20)
        .padding(.top, 2)
        .padding(.bottom, 6)
        Group {
          switch section {
          case .alarms:
            AlarmsSectionView(
              center: center, notifications: notifications, now: now, defaults: defaults,
              arguments: arguments, onAlarmCreated: onAlarmCreated, onEdit: { editing = $0 })
          case .worldClock: WorldClockView(store: worldClock, now: now, showUndo: showUndo)
          case .stopwatch: StopwatchView(model: stopwatch)
          case .timer: TimerSection(controller: timers, alarms: center, soundPreview: soundPreview)
          }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .performanceDestination("clock.\(section.rawValue)")
      }
      .background(Color(.systemBackground))
      .sheet(item: $editing) {
        AlarmEditor(
          alarm: $0, alarms: center, soundPreview: soundPreview, runtime: presentation.runtime,
          defaults: defaults, onCreated: onAlarmCreated)
      }
      .sheet(isPresented: $adding) {
        AlarmEditor(
          alarms: center, soundPreview: soundPreview, runtime: presentation.runtime,
          defaults: defaults, onCreated: onAlarmCreated
        ).performanceDestination("alarm.editor")
      }
      .sheet(isPresented: $addingCity) {
        CityPicker(store: worldClock, now: now)
      }
      .task { await center.watch(context: context) }
    }

    /// + beside the switcher: a new alarm on Alarms, a city on World Clock, nothing on Stopwatch or Timer.
    private var addAction: ClockSectionBar.Add? {
      switch section {
      case .alarms:
        return ClockSectionBar.Add(label: "New Alarm") {
          PerformanceTrace.shared.beginPage("alarm.editor")
          adding = true
        }
      case .worldClock:
        return ClockSectionBar.Add(label: "Add City") {
          PerformanceTrace.shared.beginPage("clock.cityPicker")
          addingCity = true
        }
      case .stopwatch, .timer: return nil
      }
    }
  }

  private struct RingingItem: Identifiable {
    let id: String
    let title: String
    let fire: Date
  }

  /// Mounted only when `section == .alarms`, so World Clock / Stopwatch / Timer load zero SwiftData alarm/task/event queries.
  private struct AlarmsSectionView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @Environment(\.modelContext) private var context
    @Environment(PlannerActions.self) private var actions
    @Environment(PlannerPresentation.self) private var presentation
    @Environment(UndoToast.self) private var toast

    @Query(sort: [SortDescriptor(\OneAlarm.hour), SortDescriptor(\OneAlarm.minute)])
    private var alarms: [OneAlarm]
    @Query(
      filter: #Predicate<OneEvent> { $0.ringsAsAlarm },
      sort: [SortDescriptor(\OneEvent.start)])
    private var events: [OneEvent]
    @Query(
      filter: #Predicate<OneTask> { $0.ringsAsAlarm && !$0.isDone },
      sort: [SortDescriptor(\OneTask.createdAt)])
    private var tasks: [OneTask]

    @State private var notificationStatus: UNAuthorizationStatus = .authorized
    /// The one-time "Alarms live in Today" card, decided once when the tab first appears.
    @State private var showsIntro = false
    @State private var showsImportHelp = false
    /// Alarms the user's Shortcut brought over from the Clock app, waiting for Add or Skip.
    @State private var staged: [AlarmImport.Staged] = []
    @State private var importing = false

    let center: any AlarmService
    let notifications: any NotificationService
    let now: () -> Date
    let defaults: UserDefaults
    let arguments: [String]
    let onAlarmCreated: (OneAlarm, ModelContext) -> Void
    let onEdit: (OneAlarm) -> Void

    var body: some View {
      let ringingItems = ringing
      List {
        if showsIntro { introCard }
        importSection
        nextAlarmRow
        permissionRow
        Section {
          if alarms.isEmpty { emptyState }
          ForEach(alarms) { alarm in
            AlarmRow(alarm: alarm, state: center.state(of: alarm), alarms: center) {
              onEdit(alarm)
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
              RowAction.delete { delete(alarm) }
            }
            .contextMenu {
              Button {
                onEdit(alarm)
              } label: {
                Label("Edit", systemImage: "pencil")
              }
              Button(role: .destructive) {
                delete(alarm)
              } label: {
                Label("Delete", systemImage: "trash")
              }
            }
          }
        }

        if !ringingItems.isEmpty {
          Section {
            ForEach(ringingItems) { item in
              ItemAlarmRow(item: item)
            }
          } header: {
            SectionTitle("From reminders and events")
          }
        }
      }
      .listStyle(.plain)
      .onAppear(perform: decideIntro)
      .task(id: scenePhase) {
        guard scenePhase == .active else { return }
        loadStaged()
        await FirstRun.alarms(center, notifications: notifications, arguments: arguments)
        notificationStatus = await notifications.authorizationStatus()
        await center.sync(context)
      }
    }

    // MARK: Alarms live in Today (once)

    /// Shown once, the first time the Clock tab opens after this arrived; UI tests opt in with `-uiTestingAlarmIntro`.
    private func decideIntro() {
      guard !Preferences.alarmIntroSeen(defaults) else { return }
      if arguments.contains("-uiTesting") && !arguments.contains("-uiTestingAlarmIntro") { return }
      showsIntro = true
      Preferences.markAlarmIntroSeen(defaults)
    }

    private var introCard: some View {
      VStack(alignment: .leading, spacing: 10) {
        HStack(alignment: .firstTextBaseline) {
          Text("Set your alarms in Today").font(.headline)
          Spacer()
          Button {
            withAnimation(reduceMotion ? nil : .snappy) { showsIntro = false }
          } label: {
            Image(systemName: "xmark")
              .font(.footnote.weight(.semibold))
              .foregroundStyle(.secondary)
              .frame(width: 30, height: 30)
              .background(Color(.tertiarySystemFill), in: Circle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel("Close")
          .accessibilityIdentifier("alarms.intro.close")
        }
        introLine("plus", "Tap + above, or New Alarm in the + menu on Today.")
        introLine("mic", "Say “Hey Siri, set an alarm in Today”.")
        introLine("bubble.left", "Or tell the chat: “wake me at 7”.")
        Divider()
        Button {
          withAnimation(reduceMotion ? nil : .snappy) { showsImportHelp.toggle() }
        } label: {
          HStack {
            Text("Bring alarms over from Clock (optional)")
            Spacer()
            Image(systemName: showsImportHelp ? "chevron.up" : "chevron.down")
              .font(.footnote.weight(.semibold))
          }
          .font(.subheadline)
          .foregroundStyle(Color(.systemOrange))
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("alarms.intro.import")
        if showsImportHelp {
          Text(
            "Today can’t see the Clock app’s alarms. To bring them over once, make a Shortcut: “Get All Alarms”, then “Import Alarm” from Today for each one, and run it. They show up here to add; nothing changes in Clock."
          )
          .font(.footnote)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          Button("Open Shortcuts") {
            if let url = URL(string: "shortcuts://create-shortcut") { openURL(url) }
          }
          .font(.subheadline.weight(.semibold))
          .accessibilityIdentifier("alarms.intro.shortcuts")
        }
        Button("Got It") { withAnimation(reduceMotion ? nil : .snappy) { showsIntro = false } }
          .font(.subheadline.weight(.semibold))
          .frame(maxWidth: .infinity, alignment: .trailing)
          .accessibilityIdentifier("alarms.intro.done")
      }
      .padding(14)
      .background(
        Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 16, style: .continuous)
      )
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("alarms.intro")
      .plainRow(top: 4, bottom: 10)
    }

    private func introLine(_ symbol: String, _ text: String) -> some View {
      Label {
        Text(text).font(.subheadline)
      } icon: {
        Image(systemName: symbol).foregroundStyle(Color(.systemOrange))
      }
    }

    // MARK: From the Clock app (staged by the user's Shortcut)

    @ViewBuilder private var importSection: some View {
      if !staged.isEmpty {
        Section {
          ForEach(staged) { item in
            let parts = AlarmPlan.timeParts(
              hour: item.hour, minute: item.minute, locale: presentation.locale)
            HStack(spacing: 12) {
              VStack(alignment: .leading, spacing: 2) {
                Text([parts.time, parts.suffix].compactMap { $0 }.joined(separator: " "))
                  .font(.title3.monospacedDigit())
                Text(
                  AlarmPlan.rowSubtitle(
                    label: item.label, weekdays: item.weekdays, calendar: presentation.calendar)
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
              }
              Spacer()
              if isInToday(item) {
                Text("In Today").font(.subheadline).foregroundStyle(.secondary)
              } else {
                Button("Add") { add([item]) }
                  .font(.subheadline.weight(.semibold))
                  .buttonStyle(.bordered)
                  .buttonBorderShape(.capsule)
                  .disabled(importing)
                  .accessibilityIdentifier("alarms.import.add")
              }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("alarms.import.row")
          }
          HStack {
            Button("Skip") { skipImport() }
              .accessibilityIdentifier("alarms.import.skip")
            Spacer()
            Button("Add All") { add(staged) }
              .fontWeight(.semibold)
              .disabled(importing)
              .accessibilityIdentifier("alarms.import.addAll")
          }
          .font(.subheadline)
          .buttonStyle(.borderless)
        } header: {
          SectionTitle("From the Clock app")
        } footer: {
          Text("After adding, turn these off in the Clock app so they don’t ring twice.")
            .font(.footnote)
        }
      }
    }

    private func isInToday(_ item: AlarmImport.Staged) -> Bool {
      alarms.contains { item.matches(hour: $0.hour, minute: $0.minute, weekdays: $0.weekdays) }
    }

    #if DEBUG
      @MainActor private static var seededStaged = false
    #endif

    private func loadStaged() {
      #if DEBUG
        // `-uiTestingStagedClockAlarms "07:00|Wake up|Weekdays;22:30||Never"`: what a run of the Shortcut leaves.
        if !Self.seededStaged, let i = arguments.firstIndex(of: "-uiTestingStagedClockAlarms"),
          i + 1 < arguments.count
        {
          Self.seededStaged = true
          for entry in arguments[i + 1].split(separator: ";") {
            let f = entry.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            let hm = (f.first ?? "").split(separator: ":").compactMap { Int($0) }
            guard hm.count == 2 else { continue }
            AlarmImport.stage(
              .init(
                hour: hm[0], minute: hm[1], label: f.count > 1 ? f[1] : "",
                weekdays: AlarmImport.weekdays(fromRepeat: f.count > 2 ? f[2] : nil), isOn: true),
              defaults)
          }
        }
      #endif
      staged = AlarmImport.staged(defaults)
    }

    /// Adds what the user tapped as real alarms (the new-alarm sound and snooze from Settings), then forgets them.
    private func add(_ items: [AlarmImport.Staged]) {
      guard !importing else { return }
      importing = true
      Task { @MainActor in
        defer { importing = false }
        var done = Set<UUID>()
        for item in items {
          if !isInToday(item) {
            let alarm = OneAlarm.new(
              hour: item.hour, minute: item.minute, label: item.label, weekdays: item.weekdays,
              defaults: AlarmPlan.newAlarmDefaults(defaults), now: now())
            alarm.isOn = item.isOn
            do {
              try await center.commit(alarm, context: context)
              onAlarmCreated(alarm, context)
            } catch {
              continue  // Stays staged; the permission row says why alarms can't be set.
            }
          }
          done.insert(item.id)
        }
        AlarmImport.remove(done, defaults)
        withAnimation(reduceMotion ? nil : .snappy) { staged = AlarmImport.staged(defaults) }
      }
    }

    private func skipImport() {
      AlarmImport.save([], defaults)
      withAnimation(reduceMotion ? nil : .snappy) { staged = [] }
    }

    // MARK: Next alarm

    /// "Next alarm in 7 hr 12 min" while an alarm is on. The tab icon names it, so no title is repeated here.
    @ViewBuilder private var nextAlarmRow: some View {
      if let hint = nextAlarmHint {
        Text(hint)
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .accessibilityIdentifier("alarms.next")
          .frame(maxWidth: .infinity, alignment: .leading)
          .plainRow(top: 4, bottom: 8)
      }
    }

    // MARK: Data

    /// Items that will ring as an alarm, soonest first.
    private var ringing: [RingingItem] {
      let now = presentation.now
      var out: [RingingItem] = []
      for task in tasks where task.ringsAsAlarm && !task.isDone {
        if let fire = plannerReminderDate(task, runtime: presentation.runtime), fire > now {
          out.append(
            RingingItem(id: "t\(task.persistentModelID.hashValue)", title: task.title, fire: fire))
        }
      }
      for event in events where event.ringsAsAlarm {
        if let fire = plannerReminderDate(event, runtime: presentation.runtime), fire > now {
          out.append(
            RingingItem(id: "e\(event.persistentModelID.hashValue)", title: event.title, fire: fire)
          )
        }
      }
      return out.sorted { $0.fire < $1.fire }
    }

    /// "Next alarm in 7 hr 12 min" while at least one alarm is on.
    private var nextAlarmHint: String? {
      let now = presentation.now
      return AlarmPlan.nextAlarmText(
        rings: alarms.compactMap {
          $0.isOn
            ? AlarmPlan.nextRing(
              hour: $0.hour, minute: $0.minute, weekdays: $0.weekdays, switchedOn: $0.createdAt,
              now: now, calendar: presentation.calendar) : nil
        }, now: now)
    }

    private func delete(_ alarm: OneAlarm) {
      actions.delete(alarm, context: context, toast: toast)
    }

    private var emptyState: some View {
      VStack(spacing: 8) {
        Image(systemName: "alarm").font(.largeTitle).foregroundStyle(.secondary)
        Text("No Alarms").font(.title3.weight(.semibold))
        Text("Tap + to add an alarm. Alarms ring through Silent and Focus.")
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
      }
      .frame(maxWidth: .infinity)
      .padding(.vertical, 32)
      .accessibilityElement(children: .combine)
      .accessibilityIdentifier("alarms.empty")
      .plainRow(top: 0, bottom: 0)
    }

    // MARK: Permission

    /// What is missing, in the words of one slim row: "Alarms and notifications are off". AlarmKit can be undecided,
    /// denied or unavailable (older iOS); notifications can be undecided or denied. Nothing shows when both are allowed.
    private var permissionNotice: (text: String, button: String?)? {
      let alarmsUndecided = center.authorization == .notDetermined
      let alarmsOff = center.authorization == .denied || alarmsUndecided
      let notificationsUndecided = notificationStatus == .notDetermined
      let notificationsOff = notificationStatus == .denied || notificationsUndecided
      if center.authorization == .unavailable && !notificationsOff {
        return ("Update iOS to ring alarms", nil)
      }
      let text: String
      switch (alarmsOff, notificationsOff) {
      case (true, true): text = "Alarms and notifications are off"
      case (true, false): text = "Alarms are off"
      case (false, true): text = "Notifications are off"
      case (false, false): return nil
      }
      // Undecided: the button asks. Denied: only Settings can change it.
      return (text, alarmsUndecided || notificationsUndecided ? "Allow" : "Open")
    }

    @ViewBuilder private var permissionRow: some View {
      if let notice = permissionNotice {
        HStack(spacing: 10) {
          Image(systemName: "bell.slash").foregroundStyle(.secondary)
          Text(notice.text)
            .font(.subheadline)
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity, alignment: .leading)
          if let button = notice.button {
            Button {
              resolvePermission()
            } label: {
              Text(button).foregroundStyle(Color.accentColor.contrastForeground(for: colorScheme))
            }
            .font(.subheadline.weight(.semibold))
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .accessibilityIdentifier("alarms.permission")
          }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
          Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("alarms.permissionRow")
        .plainRow(top: 0, bottom: 8)
      }
    }

    /// Asks for what is still undecided; when everything is decided (denied), opens Settings.
    private func resolvePermission() {
      let alarmsUndecided = center.authorization == .notDetermined
      let notificationsUndecided = notificationStatus == .notDetermined
      guard alarmsUndecided || notificationsUndecided else {
        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        return
      }
      Task {
        if alarmsUndecided { await center.requestAuthorization() }
        if notificationsUndecided {
          _ = await notifications.requestPermission()
          notificationStatus = await notifications.authorizationStatus()
        }
      }
    }
  }

  extension View {
    /// A row with no separator and no background, for text and cards between Clock's sections.
    fileprivate func plainRow(top: CGFloat, bottom: CGFloat) -> some View {
      listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets(top: top, leading: 20, bottom: bottom, trailing: 20))
    }
  }

  /// The section switcher: the same pills as the Calendar tab's Week / Month / Year row (`PillSwitcher`).
  /// The selected section shows its icon and name, the others only their icon; + sits at the right when the section adds.
  struct ClockSectionBar: View {
    struct Add {
      let label: String
      let action: () -> Void
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var selection: ClockSection
    var add: Add?

    var body: some View {
      HStack(spacing: PillStyle.spacing) {
        ForEach(ClockSection.allCases) { item in
          pill(item)
        }
        Spacer(minLength: 0)
        if let add {
          Button(action: add.action) {
            Image(systemName: "plus")
              .font(.title3.weight(.semibold))
              .foregroundStyle(.tint)
              .frame(width: PillStyle.tapHeight, height: PillStyle.tapHeight)
              .contentShape(Rectangle())
          }
          .buttonStyle(PressScale())
          .accessibilityLabel(add.label)
          .accessibilityIdentifier("clock.add")
        }
      }
      .animation(reduceMotion ? nil : PillStyle.selectionAnimation, value: selection)
      .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
      .sensoryFeedback(InteractionFeedback.selection, trigger: selection)
    }

    private func pill(_ item: ClockSection) -> some View {
      let selected = item == selection
      return Button {
        selection = item
      } label: {
        HStack(spacing: PillStyle.Control.iconLabelSpacing) {
          Image(systemName: item.icon)
          if selected { Text(item.title).lineLimit(1).fixedSize() }
        }
        .font(PillStyle.Control.font)
        .padding(.horizontal, selected ? PillStyle.Control.padding : 0)
        .frame(minWidth: PillStyle.Control.height + 10, minHeight: PillStyle.Control.height)
        .background(PillStyle.fill(selected: selected), in: Capsule())
        .foregroundStyle(PillStyle.text(selected: selected))
        .frame(minHeight: PillStyle.tapHeight)
        .contentShape(Rectangle())
      }
      .buttonStyle(PressScale())
      .accessibilityLabel(item.title)
      .accessibilityAddTraits(selected ? .isSelected : [])
      .accessibilityIdentifier("clock.section." + item.rawValue)
    }
  }

  /// Section header as Clock draws it: bold, primary, not capitalized.
  private struct SectionTitle: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
      Text(text)
        .font(.title3.weight(.bold))
        .foregroundStyle(Color(.label))
        .textCase(nil)
        .accessibilityAddTraits(.isHeader)
    }
  }

  /// A task or event that rings as an alarm: read-only, it is edited where it lives.
  private struct ItemAlarmRow: View {
    @Environment(PlannerPresentation.self) private var presentation
    let item: RingingItem

    var body: some View {
      HStack(spacing: 12) {
        VStack(alignment: .leading, spacing: 2) {
          Text(item.title)
          Text("Rings " + plannerDayLabel(item.fire, runtime: presentation.runtime))
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        Spacer(minLength: 0)
        Image(systemName: "alarm").foregroundStyle(Color.accentColor)
      }
      .accessibilityElement(children: .combine)
      .listRowInsets(EdgeInsets(top: 8, leading: 20, bottom: 8, trailing: 20))
    }
  }
#endif
