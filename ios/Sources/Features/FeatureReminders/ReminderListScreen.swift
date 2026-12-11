#if os(iOS)
  import One
  import SwiftData
  import SwiftUI
  import TodayCore
  import TodayDesignSystem
  import TodayPlannerUI
  import TodayPlatform

  /// One list pushed from Reminders: a smart list (Today, Scheduled, All, Flagged, Completed), the default
  /// list, or a list from My Lists. Big colored title, the reminders, and an inline "New Reminder" row.
  package struct ReminderListScreen: View {
    @Environment(PlannerPresentation.self) private var presentation
    private let actions: PlannerActions
    private let ledger: Ledger
    private let reminders: any ReminderService
    private let alarms: any AlarmService
    let target: ReminderTarget

    package init(
      target: ReminderTarget, budget: ReminderBudget? = nil, actions: PlannerActions,
      ledger: Ledger,
      reminders: any ReminderService, alarms: any AlarmService
    ) {
      self.actions = actions
      self.ledger = ledger
      self.reminders = reminders
      self.alarms = alarms
      self.target = target
      _budget = State(initialValue: budget)
      let sort = [SortDescriptor(\OneTask.createdAt)]
      switch target {
      case .defaultList:
        _allTasks = Query(filter: #Predicate<OneTask> { $0.listName == "" }, sort: sort)
      case .smart(.flagged):
        _allTasks = Query(filter: #Predicate<OneTask> { $0.flagged && !$0.isDone }, sort: sort)
      case .smart(.completed):
        _allTasks = Query(filter: #Predicate<OneTask> { $0.isDone }, sort: sort)
      case .smart(.scheduled), .smart(.today):
        _allTasks = Query(filter: #Predicate<OneTask> { !$0.isDone && $0.due != nil }, sort: sort)
      case .smart(.all):
        _allTasks = Query(filter: #Predicate<OneTask> { !$0.isDone }, sort: sort)
      case .list:
        _allTasks = Query(sort: sort)
      }
    }

    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(\.findTime) private var findTime
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // `@Query` can hand back a model for one more render after it was deleted; reading it then crashes.
    @Query(sort: \OneList.order) private var allLists: [OneList]
    @Query private var allTasks: [OneTask]

    @State private var budget: ReminderBudget?
    @State private var first: PersistentIdentifier?
    @State private var trialMinutes: [PersistentIdentifier: Int] = [:]
    @State private var showsCompleted = false
    @State private var editing: OneList?
    @State private var editingTask: OneTask?
    @State private var pendingDelete: PendingListDeletion?

    private struct Group: Identifiable {
      let id: String
      var title: String?
      var color: Color = .primary
      var tasks: [OneTask]
    }

    private struct ListSnapshot {
      let openCount: Int
      let done: [OneTask]
      let groups: [Group]
      let count: Int
      var note: String?
    }

    // MARK: What the screen is

    /// Looked up on every render, so a list deleted elsewhere resolves to nil instead of a dead model.
    private func resolveList(in liveLists: [OneList]) -> OneList? {
      if case .list(let id) = target { return liveLists.first { $0.persistentModelID == id } }
      return nil
    }

    private var smart: SmartList? {
      if case .smart(let s) = target { return s }
      return nil
    }

    private func screenTitle(for currentList: OneList?) -> String {
      switch target {
      case .smart(let s): s.title
      case .defaultList: "Reminders"
      case .list: currentList.map { ListName.display($0.name) } ?? ""
      }
    }

    private func screenColor(for currentList: OneList?) -> Color {
      switch target {
      case .smart(let s): s.color
      case .defaultList: ReminderPalette.color(6)
      case .list: currentList?.color ?? .accentColor
      }
    }

    // MARK: What it shows

    private func scopedTasks(currentList: OneList?) -> [OneTask] {
      let liveTasks = allTasks.filter { !$0.isDeleted }
      switch target {
      case .smart(let s):
        return liveTasks.filter {
          s.includes($0, now: presentation.now, calendar: presentation.calendar)
        }
      case .defaultList:
        return liveTasks.filter { $0.listName.isEmpty }
      case .list:
        return currentList.map { l in liveTasks.filter { $0.listName == l.name } } ?? []
      }
    }

    /// Time a reminder is about: its date.
    private func when(_ t: OneTask) -> Date { t.due ?? t.createdAt }

    private func makeSnapshot(liveLists: [OneList], currentList: OneList?) -> ListSnapshot {
      let cal = presentation.calendar
      let now = presentation.now
      let scoped = scopedTasks(currentList: currentList)
      var open: [OneTask] = []
      var done: [OneTask] = []
      open.reserveCapacity(scoped.count)
      for t in scoped {
        if t.isDone {
          done.append(t)
        } else {
          open.append(t)
        }
      }
      if done.count > 1 {
        done.sort { ($0.doneAt ?? .distantPast) > ($1.doneAt ?? .distantPast) }
      }

      if let budget, allowsNewReminder {
        return preview(budget, open: open, done: done, now: now)
      }

      let groups: [Group]
      switch target {
      case .smart(.today):
        let todayStart = cal.startOfDay(for: now)
        var overdue: [OneTask] = []
        var today: [OneTask] = []
        for t in open {
          if let due = t.due, due < todayStart || (due < now && plannerDueHasTime(t, calendar: cal))
          {
            overdue.append(t)
          } else {
            today.append(t)
          }
        }
        overdue.sort { ($0.due ?? .distantPast) < ($1.due ?? .distantPast) }
        today.sort { when($0) < when($1) }
        var out: [Group] = []
        if !overdue.isEmpty {
          out.append(Group(id: "overdue", title: "Overdue", color: .red, tasks: overdue))
        }
        if !today.isEmpty {
          out.append(Group(id: "today", title: "Today", color: SmartList.today.color, tasks: today))
        }
        groups = out
      case .smart(.scheduled):
        let todayStart = cal.startOfDay(for: now)
        let tomorrowStart = cal.date(byAdding: .day, value: 1, to: todayStart)
        let yesterdayStart = cal.date(byAdding: .day, value: -1, to: todayStart)
        let byDay = Dictionary(grouping: open) { t in
          cal.startOfDay(for: t.due ?? t.createdAt)
        }
        groups = byDay.keys.sorted().map { day in
          let past = day < todayStart
          return Group(
            id: "day-\(day.timeIntervalSince1970)",
            title: dayHeader(
              day, todayStart: todayStart, tomorrowStart: tomorrowStart,
              yesterdayStart: yesterdayStart),
            color: past ? .red : .primary,
            tasks: (byDay[day] ?? []).sorted { when($0) < when($1) })
        }
      case .smart(.all):
        let byList = Dictionary(grouping: open, by: \.listName)
        var out: [Group] = []
        if let defaults = byList[""], !defaults.isEmpty {
          out.append(
            Group(
              id: "default", title: "Reminders", color: ReminderPalette.color(6), tasks: defaults))
        }
        var known: Set<String> = [""]
        known.reserveCapacity(liveLists.count + 1)
        for l in liveLists {
          known.insert(l.name)
          if let items = byList[l.name], !items.isEmpty {
            out.append(
              Group(
                id: "list-\(l.name)", title: ListName.display(l.name), color: l.color, tasks: items)
            )
          }
        }
        for name in byList.keys.filter({ !known.contains($0) }).sorted() {
          if let items = byList[name], !items.isEmpty {
            out.append(
              Group(
                id: "orphan-\(name)", title: ListName.display(name), color: .secondary, tasks: items
              ))
          }
        }
        groups = out
      case .smart(.flagged):
        groups = open.isEmpty ? [] : [Group(id: "flat", title: nil, tasks: open)]
      case .smart(.completed):
        groups = done.isEmpty ? [] : [Group(id: "flat", title: nil, tasks: done)]
      case .list, .defaultList:
        groups = open.isEmpty ? [] : [Group(id: "flat", title: nil, tasks: open)]
      }

      let count = smart == .completed ? done.count : open.count
      return ListSnapshot(openCount: open.count, done: done, groups: groups, count: count)
    }

    /// Preserve every open row. A reminder can move between sections as the preview changes,
    /// but the underlying list order, dates and estimates stay untouched.
    private func preview(_ budget: ReminderBudget, open: [OneTask], done: [OneTask], now: Date)
      -> ListSnapshot
    {
      let cal = presentation.calendar
      let settled = actions.focus.activeSettledIdentities(on: now, calendar: cal)
      var active: [OneTask] = []
      var quiet: [OneTask] = []
      for task in open {
        if !settled.isEmpty, let identity = actions.focus.identity(of: task, reminders: reminders),
          settled.contains(identity)
        {
          quiet.append(task)
        } else {
          active.append(task)
        }
      }
      let inputs = active.map { task in
        var value = task.timeEstimate(calendar: cal)
        if value.statedMinutes == nil, let trial = trialMinutes[task.persistentModelID] {
          value.minutes = trial
        }
        return value
      }
      let (plan, displaced) = budget.preview(
        inputs, now: now, calendar: cal, first: active.firstIndex { $0.persistentModelID == first })
      var groups: [Group] = []
      func append(_ id: String, _ title: String, _ tasks: [OneTask], _ color: Color = .primary) {
        guard !tasks.isEmpty else { return }
        groups.append(Group(id: id, title: title, color: color, tasks: tasks))
      }
      let used = plan.slots.reduce(0) { $0 + Int($1.interval.duration / 60) }
      append(
        "fits", "Fits now · " + DurationLabel.text(minutes: used),
        plan.slots.map { active[$0.index] }, .accentColor)
      var lost: [OneTask] = []
      var alternatives: [OneTask] = []
      var overdue: [OneTask] = []
      var longer: [OneTask] = []
      var late: [OneTask] = []
      for issue in plan.unplaced {
        let task = active[issue.index]
        if displaced.contains(issue.index) {
          lost.append(task)
          continue
        }
        switch issue.reason {
        case .elapsed: overdue.append(task)
        case .competingWork: alternatives.append(task)
        case .noOpening:
          if inputs[issue.index].minutes > plan.freeMinutes {
            longer.append(task)
          } else {
            late.append(task)
          }
        }
      }
      var unknown: [OneTask] = []
      let todayStart = cal.startOfDay(for: now)
      for index in plan.unknown {
        let task = active[index]
        if let due = task.due, due < todayStart || (due < now && inputs[index].dueHasTime) {
          overdue.append(task)
        } else {
          unknown.append(task)
        }
      }
      append("lost", "No longer fits", lost, .orange)
      append("elapsed", "Overdue", overdue, .red)
      append("alternatives", "Other choices", alternatives)
      append("late", "Would finish late", late, .orange)
      append("unknown", "Time needed", unknown)
      append("longer", "Needs more time", longer)
      append("settled", "Settled today", quiet, .secondary)
      let end = budget.interval.end.plannerFormatted(
        date: .omitted, time: .shortened, runtime: presentation.runtime)
      let note: String
      if plan.freeMinutes == 0 {
        note = "Time’s up. Choose a length to start again."
      } else if active.isEmpty {
        note = "No more reminders to fit in."
      } else {
        let intro = "Assumes you’re free until \(end)."
        note = intro + (plan.slots.isEmpty ? " Nothing fits yet." : " Preview only.")
      }
      return ListSnapshot(
        openCount: open.count, done: done, groups: groups, count: open.count, note: note)
    }

    private func dayHeader(
      _ day: Date, todayStart: Date, tomorrowStart: Date?, yesterdayStart: Date?
    ) -> String {
      if day == todayStart { return "Today" }
      if let tomorrowStart, day == tomorrowStart { return "Tomorrow" }
      if let yesterdayStart, day == yesterdayStart { return "Yesterday" }
      return day.plannerFormatted(
        .dateTime.weekday(.abbreviated).month(.abbreviated).day(), runtime: presentation.runtime)
    }

    private var isListScreen: Bool { smart == nil }
    private var allowsNewReminder: Bool { smart != .completed }

    // MARK: Body

    package var body: some View {
      TimelineView(.everyMinute) { _ in screen }
    }

    @ViewBuilder
    private var screen: some View {
      let liveLists = allLists.filter { !$0.isDeleted }
      let currentList = resolveList(in: liveLists)
      let missing: Bool =
        if case .list = target {
          currentList == nil
        } else {
          false
        }
      let title = screenTitle(for: currentList)
      let color = screenColor(for: currentList)
      let snapshot = makeSnapshot(liveLists: liveLists, currentList: currentList)
      // The reader lets the New Reminder row scroll itself fully into view as it grows (note, date, flag).
      ScrollViewReader { proxy in
        List {
          if allowsNewReminder, snapshot.openCount > 0 || budget != nil {
            ReminderBudgetPicker(budget: budget) { choice in
              budget = choice
              if choice == nil {
                first = nil
                trialMinutes.removeAll()
              }
            }
            if let note = snapshot.note {
              Text(note)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 4, trailing: 20))
                .listRowSeparator(.hidden)
                .environment(\.defaultMinListRowHeight, 0)
            }
          }
          if isListScreen, !snapshot.done.isEmpty {
            titleBlock(doneCount: snapshot.done.count, color: color)
              .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 8, trailing: 20))
              .listRowSeparator(.hidden)
          }

          ForEach(snapshot.groups) { group in
            Section {
              ForEach(group.tasks) { task in
                if budget != nil, group.id != "settled" {
                  previewRow(
                    task, canPrioritize: ["alternatives", "fits", "lost"].contains(group.id))
                } else {
                  TaskRow(
                    task: task, showsList: smart != nil && (smart != .all || budget != nil),
                    open: { editingTask = $0 })
                }
              }
            } header: {
              if let heading = group.title {
                Text(heading)
                  .font(.title3.weight(.bold))
                  .foregroundStyle(group.color)
                  .textCase(nil)
                  .accessibilityAddTraits(.isHeader)
              }
            }
          }

          if allowsNewReminder {
            NewReminderRow(
              onCreate: { create($0, minutes: $1, currentList: currentList) },
              suggestions: { suggestions(currentList: currentList) }
            ) {
              withAnimation(reduceMotion ? nil : .snappy) {
                proxy.scrollTo(NewReminderRow.id, anchor: .bottom)
              }
            }
            .id(NewReminderRow.id)
          }

          if isListScreen, showsCompleted, !snapshot.done.isEmpty {
            Section {
              ForEach(snapshot.done) { task in
                TaskRow(task: task, showsList: false, open: { editingTask = $0 })
              }
            } header: {
              Text("Completed")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color(.secondaryLabel))
                .textCase(nil)
            }
          }
        }
      }
      .listStyle(.plain)
      .contentMargins(.bottom, 96, for: .scrollContent)
      .scrollDismissesKeyboard(.interactively)
      .tint(color)
      .navigationBarTitleDisplayMode(.inline)
      .navigationTitle("")
      .toolbar(.visible, for: .navigationBar)
      .toolbar {
        ToolbarItem(placement: .principal) {
          HStack(spacing: 8) {
            Text(title).font(.headline)
            Text("\(snapshot.count)")
              .font(.headline.monospacedDigit())
              .contentTransition(.numericText())
          }
          .foregroundStyle(color)
          .accessibilityElement(children: .ignore)
          .accessibilityAddTraits(.isHeader)
          .accessibilityLabel("\(title), \(reminderCountText(snapshot.count))")
        }
        menu(for: currentList)
      }
      .performanceDestination("reminders.list")
      .sheet(item: $editing) { ListEditor(list: $0, ledger: ledger, reminders: reminders) }
      .sheet(item: $editingTask) {
        TaskEditor(
          task: $0, actions: actions, ledger: ledger, reminders: reminders, alarms: alarms,
          presentation: presentation)
      }
      .deleteListAlert($pendingDelete, reminders: reminders, ledger: ledger)
      .onChange(of: missing) { _, isNowMissing in if isNowMissing { dismiss() } }
      .environment(actions)
      .defaultAppStorage(presentation.defaults)
    }

    private func previewRow(_ task: OneTask, canPrioritize: Bool) -> some View {
      let id = task.persistentModelID
      let saved = ReminderEstimate(minutes: task.durationMinutes).selection
      let trial = saved == nil ? trialMinutes[id] : nil
      let length = (saved ?? trial).map { DurationLabel.text(minutes: $0) } ?? "Try…"
      return HStack(spacing: 4) {
        TaskRow(task: task, showsList: smart != nil, open: { editingTask = $0 })
        Menu {
          if canPrioritize || first == id {
            Button(first == id ? "Reset order" : "Try first") {
              first = first == id ? nil : id
            }
          }
          if saved == nil {
            Section("Try an estimate") {
              ForEach(ReminderEstimate().choices, id: \.self) { minutes in
                Button(DurationLabel.text(minutes: minutes)) { trialMinutes[id] = minutes }
              }
              if trial != nil {
                Button("Clear trial") {
                  trialMinutes[id] = nil
                  if first == id { first = nil }
                }
              }
            }
          }
          if let findTime, task.repeatRule == nil {
            Button("Find Time", systemImage: "calendar.badge.clock") { findTime(task) }
          }
          Button("Show Details", systemImage: "info.circle") { editingTask = task }
        } label: {
          HStack(spacing: 3) {
            if first == id { Image(systemName: "arrow.up.to.line") }
            Text((trial == nil ? "" : "~") + length)
            Image(systemName: "chevron.down").font(.caption2)
          }
          .font(.footnote.weight(.medium).monospacedDigit())
          .frame(minHeight: 44)
          .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Time needed for \(task.title)")
        .accessibilityValue(trial == nil ? length : "Trial, \(length)")
      }
      .listRowInsets(EdgeInsets(top: 1, leading: 20, bottom: 1, trailing: 16))
      .listRowSeparator(.hidden)
    }

    private func titleBlock(doneCount: Int, color: Color) -> some View {
      VStack(alignment: .leading, spacing: 2) {
        Button {
          withAnimation(reduceMotion ? nil : .snappy) { showsCompleted.toggle() }
        } label: {
          // Gray count and a full-color Show, as in Apple Reminders (a tinted .secondary was too faint to read).
          Text(
            "\(Text("\(doneCount) Completed · ").foregroundStyle(Color(.secondaryLabel)))\(Text(showsCompleted ? "Hide" : "Show").foregroundStyle(color))"
          )
          .font(.subheadline)
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier("toggleCompleted")
      }
    }

    @ToolbarContentBuilder
    private func menu(for currentList: OneList?) -> some ToolbarContent {
      if isListScreen {
        ToolbarItem(placement: .topBarTrailing) {
          Menu {
            if let currentList {
              Button {
                editing = currentList
              } label: {
                Label("Name & Appearance", systemImage: "pencil")
              }
            }
            Button {
              withAnimation(reduceMotion ? nil : .snappy) { showsCompleted.toggle() }
            } label: {
              Label(
                showsCompleted ? "Hide Completed" : "Show Completed",
                systemImage: showsCompleted ? "eye.slash" : "eye")
            }
            if let currentList {
              Button(role: .destructive) {
                pendingDelete = .make(currentList, context: context) { dismiss() }
              } label: {
                Label("Delete List", systemImage: "trash")
              }
            }
          } label: {
            Image(systemName: "ellipsis.circle")
          }
          .accessibilityLabel("More")
        }
      }
    }

    // MARK: Creating

    /// Without a chosen date, Today and Scheduled get today's date so the reminder stays on the page;
    /// Flagged is always flagged; All and the lists add no date.
    private func create(_ draft: NewReminderDraft, minutes: Int, currentList: OneList?) {
      let t = OneTask(
        title: draft.trimmedTitle, note: draft.note.trimmingCharacters(in: .whitespacesAndNewlines),
        durationMinutes: minutes, due: draft.due)
      t.flagged = draft.flagged
      t.reminderOffsetMinutes = draft.due == nil ? nil : 0  // remind at the time you picked
      t.repeatRule = draft.due == nil ? nil : draft.repeatRule?.rawValue
      switch target {
      case .list: t.listName = currentList?.name ?? ""
      case .defaultList: break
      case .smart(.today), .smart(.scheduled):
        if t.due == nil { t.due = presentation.calendar.startOfDay(for: presentation.now) }
      case .smart(.flagged): t.flagged = true
      case .smart: break
      }
      t.createdAt = presentation.now
      withAnimation { context.insert(t) }
      // Saved now so its id is final: an autosave later would change the id under an open editor and close it.
      try? context.save()
      ledger.record(
        .created, task: t, title: t.title, after: ledger.timeLabel(t.due, none: ""),
        context: context)
    }

    /// Up to three guesses from this list's own past reminders (done ones too; `suggest` skips titles still open).
    private func suggestions(currentList: OneList?) -> [ReminderSuggest.Suggestion] {
      ReminderSuggest.suggest(
        from: scopedTasks(currentList: currentList).map {
          .init(
            title: $0.title, createdAt: $0.createdAt, due: $0.due,
            isOpen: !$0.isDone)
        }, now: presentation.now, calendar: presentation.calendar, limit: 3)
    }
  }

  /// "New Reminder" at the end of a list: tap, type, Return adds it and stays ready for the next one.
  /// Like Apple Reminders' inline row: while editing, an "Add Note" line and round buttons for date, flag and repeat;
  /// when empty, up to three guesses from this list's past reminders.
  /// Date and repeat open a row of chips right under the buttons, not a Menu: a Menu takes the keyboard away, and
  /// losing focus is what saves the row. Only Return, or focus going somewhere outside the row, saves it.
  private struct NewReminderRow: View {
    @Environment(PlannerPresentation.self) private var presentation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var onCreate: (NewReminderDraft, Int) -> Void
    var suggestions: () -> [ReminderSuggest.Suggestion]
    /// Called once the row has grown for editing, so the list can scroll it clear of the keyboard and the bottom bar.
    var reveal: () -> Void

    static let id = "newReminderRow"

    private enum Field { case title, note }

    @State private var draft = NewReminderDraft()
    @State private var estimate = ReminderEstimate()
    @State private var guesses: [ReminderSuggest.Suggestion] = []
    @State private var showsPicker = false
    /// Which chip row is open under the buttons.
    @State private var panel: Panel?
    @State private var blurTask: Task<Void, Never>?
    @State private var revealTask: Task<Void, Never>?
    @FocusState private var focus: Field?
    /// The round date / flag / repeat buttons grow with the text size so their glyphs never clip.
    @ScaledMetric(relativeTo: .subheadline) private var iconSize: CGFloat = 36

    private enum Panel { case date, repeating, estimate }

    private var isEditing: Bool { focus != nil || showsPicker || panel != nil }

    var body: some View {
      let dueLabel = draft.due.map { plannerDayLabel($0, runtime: presentation.runtime) }
      HStack(alignment: .firstTextBaseline, spacing: 10) {
        Image(systemName: "circle")
          .font(.title3)
          .foregroundStyle(.secondary)
          .frame(minWidth: 24)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 6) {
          TextField(
            "", text: $draft.title,
            prompt: Text("New Reminder").foregroundColor(Color(.label).opacity(0.65))
          )
          .focused($focus, equals: .title)
          .submitLabel(.done)
          .onSubmit {
            if commit() {
              Task { @MainActor in focus = .title }
            }
          }
          .accessibilityIdentifier("newReminderField")
          if isEditing {
            TextField("Add Note", text: $draft.note, axis: .vertical)
              .font(.subheadline)
              .foregroundStyle(.secondary)
              .lineLimit(1...4)
              .focused($focus, equals: .note)
              .accessibilityIdentifier("newRow.note")
            if focus == .title, draft.title.isEmpty, !guesses.isEmpty { suggestionRow }
            if let dueLabel { dateChip(dueLabel) }
            ScrollView(.horizontal, showsIndicators: false) {
              controls(dueLabel: dueLabel)
            }
            .padding(.top, 2)
            if panel == .date { dayChips }
            if panel == .repeating { repeatChips }
            if panel == .estimate { estimateChips }
          }
        }
      }
      .frame(minHeight: 44)
      .contentShape(Rectangle())
      .onTapGesture { if focus == nil { focus = .title } }
      .onChange(of: focus) { _, now in
        blurTask?.cancel()
        blurTask = nil
        if now == .title, draft.title.isEmpty { guesses = suggestions() }
        guard now == nil else { return }
        // Leaving the row saves it. Checked a moment later: a tap on the row's own buttons and chips puts focus
        // back on the title, and the date picker sheet takes the keyboard away on purpose; neither saves.
        blurTask = Task { @MainActor in
          try? await Task.sleep(for: .milliseconds(350))
          guard !Task.isCancelled, focus == nil, !showsPicker else { return }
          panel = nil
          if !commit() {
            draft.reset()
            estimate = ReminderEstimate()
          }
        }
      }
      .sheet(isPresented: $showsPicker, onDismiss: { focus = .title }) { datePickerSheet }
      .animation(reduceMotion ? nil : .snappy, value: isEditing)
      .onChange(of: isEditing) { _, editing in
        revealTask?.cancel()
        revealTask = nil
        // After the keyboard has come up and the row has grown.
        if editing {
          revealTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            reveal()
          }
        }
      }
      .onDisappear {
        blurTask?.cancel()
        blurTask = nil
        revealTask?.cancel()
        revealTask = nil
      }
      .listRowSeparator(.hidden)
      .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
    }

    // MARK: Pieces

    /// Tap a guess to fill in the title and its usual time; Return then adds it.
    private var suggestionRow: some View {
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 8) {
          ForEach(guesses, id: \.title) { s in
            Button {
              draft.apply(s)
              focus = .title
            } label: {
              HStack(spacing: 6) {
                Image(systemName: "sparkles").font(.caption).foregroundStyle(Color.accentColor)
                Text(s.title).lineLimit(1)
                if let w = s.when {
                  Text(
                    w.plannerFormatted(
                      date: .omitted, time: .shortened, runtime: presentation.runtime)
                  ).foregroundStyle(.secondary)
                }
              }
              .font(.subheadline)
              .padding(.horizontal, 12).padding(.vertical, 6)
              .background(Color(.tertiarySystemFill), in: Capsule())
            }
            .buttonStyle(PressScale())
            .tint(.primary)
            .accessibilityLabel("Suggestion, \(s.title)")
            .accessibilityIdentifier("newRow.suggestion")
          }
        }
      }
    }

    /// The chosen date (and repeat), as the row will show it once saved.
    private func dateChip(_ dueLabel: String) -> some View {
      HStack(spacing: 4) {
        Image(systemName: "calendar")
        Text(dueLabel)
        if draft.repeatRule != nil { Image(systemName: "repeat") }
      }
      .font(.caption.weight(.medium))
      .foregroundStyle(Color.accentColor)
      .padding(.horizontal, 8).padding(.vertical, 4)
      .background(Color(.tertiarySystemFill), in: Capsule())
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(draft.repeatRule.map { "\(dueLabel), \($0.label)" } ?? dueLabel)
      .accessibilityIdentifier("newRow.dateChip")
    }

    private func controls(dueLabel: String?) -> some View {
      HStack(spacing: 12) {
        Button {
          toggle(.date)
        } label: {
          roundIcon("calendar", on: draft.due != nil || panel == .date, tint: .accentColor)
        }
        .buttonStyle(PressScale())
        .accessibilityLabel(dueLabel.map { "Date, \($0)" } ?? "Date")
        .accessibilityIdentifier("newRow.date")

        Button {
          draft.flagged.toggle()
          keepFocus()
        } label: {
          roundIcon(draft.flagged ? "flag.fill" : "flag", on: draft.flagged, tint: .orange)
        }
        .buttonStyle(PressScale())
        .accessibilityLabel("Flag")
        .accessibilityValue(draft.flagged ? "On" : "Off")
        .accessibilityAddTraits(draft.flagged ? .isSelected : [])
        .accessibilityIdentifier("newRow.flag")

        Button {
          toggle(.repeating)
        } label: {
          roundIcon(
            "repeat", on: draft.repeatRule != nil || panel == .repeating, tint: .accentColor)
        }
        .buttonStyle(PressScale())
        .disabled(!draft.canRepeat)
        .opacity(draft.canRepeat ? 1 : 0.4)
        .accessibilityLabel(draft.repeatRule.map { "Repeat, \($0.label)" } ?? "Repeat")
        .accessibilityIdentifier("newRow.repeat")

        Button {
          toggle(.estimate)
        } label: {
          if estimate.selection != nil {
            Text(estimate.label)
              .font(.footnote.weight(.semibold))
              .foregroundStyle(Color.accentColor)
              .frame(minHeight: iconSize)
          } else {
            roundIcon("timer", on: panel == .estimate, tint: .accentColor)
          }
        }
        .buttonStyle(PressScale())
        .accessibilityLabel("Time needed")
        .accessibilityValue(estimate.label)
        .accessibilityIdentifier("newRow.estimate")
      }
    }

    /// Today, Tomorrow, This Weekend, Next Week, Custom… (the graphical picker) and, with a date, No Date.
    private var dayChips: some View {
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 8) {
          ForEach(QuickTime.Day.allCases) { day in
            chip(day.rawValue) {
              draft.choose(day, now: presentation.now, calendar: presentation.calendar)
              close()
            }
          }
          chip("Custom…") {
            if draft.due == nil {
              draft.due = QuickTime.start(now: presentation.now, calendar: presentation.calendar)
            }
            panel = nil
            showsPicker = true
          }
          if draft.due != nil {
            chip("No Date", tint: .red) {
              draft.clearDate()
              close()
            }
          }
        }
      }
      .accessibilityIdentifier("newRow.dayChips")
    }

    private var estimateChips: some View {
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 8) {
          if estimate.selection != nil {
            chip("Clear") {
              estimate.selection = nil
              close()
            }
          }
          ForEach(estimate.choices, id: \.self) { minutes in
            chip(DurationLabel.text(minutes: minutes)) {
              estimate.selection = minutes
              close()
            }
          }
        }
      }
    }

    private var repeatChips: some View {
      // A single choice, so it is the shared pill switcher; choosing closes the panel as the day chips do.
      PillSwitcher(
        items: [nil] + RepeatRule.allCases.map(Optional.some),
        selection: Binding(
          get: { draft.repeatRule },
          set: {
            draft.repeatRule = $0
            close()
          }),
        title: { $0?.label ?? "Never" },
        identifier: { "newRow.repeat." + ($0?.rawValue ?? "never") })
    }

    private func chip(
      _ title: String, tint: Color = .primary,
      _ action: @escaping () -> Void
    ) -> some View {
      Button(action: action) {
        Text(title)
          .font(.subheadline)
          .foregroundStyle(tint)
          .padding(.horizontal, 12).padding(.vertical, 6)
          .background(Color(.tertiarySystemFill), in: Capsule())
          .frame(minHeight: ButtonConfiguration.minimumHitSize)
          .contentShape(Rectangle())
      }
      .buttonStyle(PressScale())
    }

    private func toggle(_ p: Panel) {
      let opening = panel != p
      withAnimation(reduceMotion ? nil : .snappy) { panel = opening ? p : nil }
      keepFocus()
      if opening {
        revealTask?.cancel()
        revealTask = Task { @MainActor in
          try? await Task.sleep(for: .milliseconds(150))
          guard !Task.isCancelled else { return }
          reveal()
        }
      }
    }

    private func close() {
      withAnimation(reduceMotion ? nil : .snappy) { panel = nil }
      keepFocus()
    }

    /// The row's own controls never end editing: if a tap took the keyboard, it comes back to the title.
    private func keepFocus() {
      if focus == nil { focus = .title }
    }

    private func roundIcon(_ name: String, on: Bool, tint: Color) -> some View {
      Image(systemName: name)
        .font(.subheadline.weight(.medium))
        .foregroundStyle(on ? tint : Color.secondary)
        .frame(width: iconSize, height: iconSize)
        .background(Color(.secondarySystemFill), in: Circle())
        .contentShape(Circle())
    }

    private var datePickerSheet: some View {
      NavigationStack {
        VStack {
          DatePicker(
            "Date",
            selection: Binding(
              get: {
                draft.due ?? QuickTime.start(now: presentation.now, calendar: presentation.calendar)
              }, set: { draft.due = $0 }),
            displayedComponents: [.date, .hourAndMinute]
          )
          .datePickerStyle(.graphical)
          .padding(.horizontal, 12)
          .accessibilityIdentifier("newRow.datePicker")
          Spacer(minLength: 0)
        }
        .navigationTitle("Date")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .confirmationAction) {
            Button("Done") { showsPicker = false }
          }
        }
      }
      .presentationDetents([.large])
    }

    // MARK: Saving

    /// Adds the typed reminder with its date, flag and repeat. Returns false when there was nothing to add.
    @discardableResult
    private func commit() -> Bool {
      guard !draft.isEmpty else { return false }
      let saved = draft
      draft.reset()
      guesses = []
      panel = nil
      let minutes = estimate.minutes
      estimate = ReminderEstimate()
      onCreate(saved, minutes)
      return true
    }
  }

#endif
