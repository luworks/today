#if os(iOS)
  import One
  import SwiftData
  import SwiftUI
  import TodayCore
  import TodayDesignSystem
  import TodayPlannerUI
  import TodayPlatform

  /// Where a row or pill in Reminders leads. Lists are referenced by id so a rename or delete can't leave a stale model behind.
  package enum ReminderTarget: Hashable {
    case smart(SmartList)
    case list(PersistentIdentifier)
    /// Reminders that belong to no list (`listName == ""`); Apple calls this list "Reminders".
    case defaultList
  }

  /// The Reminders tab: small pills above the List (smart lists, then pinned lists), My Lists, Add List. Everything
  /// else is pushed inside this stack.
  /// No Edit button and no edit mode: editing works as everywhere else in the app. Press and hold a list for Rename,
  /// Color & Icon, Pin and Delete; press, hold and drag a row to reorder; swipe a row from the right for Delete, Info
  /// and Pin (`RowAction`). Which smart lists show, and in what order, is in Settings (or Hide in a pill's menu).
  package struct RemindersView: View {
    @Environment(PlannerPresentation.self) private var presentation
    /// True while a list screen is pushed, so the shell can leave the left-edge swipe to "back".
    @Binding var isPushed: Bool

    @Environment(\.modelContext) private var context
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Query(sort: \OneList.order) private var lists: [OneList]
    @Query private var tasks: [OneTask]

    @AppStorage(SmartListLayout.orderKey) private var smartOrder = ""
    @AppStorage(SmartListLayout.hiddenKey) private var smartHidden = ""
    /// False until the user first drags My Lists; until then numbered lists ("01 工作") sort by their number.
    @AppStorage("reminders.listsReordered") private var listsReordered = false

    /// Which list is open. Kept by `HomeView`, so switching tabs and back returns to the same list.
    @Binding var path: [ReminderTarget]
    @State private var budget: ReminderBudget?
    @State private var addingList = false
    @State private var editing: OneList?
    @State private var pendingDelete: PendingListDeletion?
    @State private var renaming: OneList?
    @State private var renameText = ""

    private let sync: any ReminderService
    private let actions: PlannerActions
    private let ledger: Ledger
    private let alarms: any AlarmService
    private let openSettings: @MainActor () -> Void
    private let requestAccess: @MainActor () async -> Void

    package init(
      isPushed: Binding<Bool>, path: Binding<[ReminderTarget]>,
      sync: any ReminderService, actions: PlannerActions, ledger: Ledger, alarms: any AlarmService,
      presentation: PlannerPresentation, openSettings: @escaping @MainActor () -> Void,
      requestAccess: @escaping @MainActor () async -> Void
    ) {
      _isPushed = isPushed
      _path = path
      self.actions = actions
      self.ledger = ledger
      self.alarms = alarms
      self.openSettings = openSettings
      _smartOrder = AppStorage(
        wrappedValue: "", SmartListLayout.orderKey, store: presentation.defaults)
      _smartHidden = AppStorage(
        wrappedValue: "", SmartListLayout.hiddenKey, store: presentation.defaults)
      _listsReordered = AppStorage(
        wrappedValue: false, "reminders.listsReordered", store: presentation.defaults)
      self.sync = sync
      self.requestAccess = requestAccess
    }

    /// My Lists in display order: the user's own order once they have dragged, else numbered lists first by number.
    private var sortedLists: [OneList] {
      let lists = self.lists.filter { !$0.isDeleted }
      guard !listsReordered else { return lists }
      return lists.enumerated().sorted { a, b in
        let na = ListName.number(a.element.name)
        let nb = ListName.number(b.element.name)
        switch (na, nb) {
        case (let x?, let y?) where x != y: return x < y
        case (_?, nil): return true
        case (nil, _?): return false
        default: return a.offset < b.offset
        }
      }.map(\.element)
    }
    private var layout: SmartListLayout { SmartListLayout(order: smartOrder, hidden: smartHidden) }

    package var body: some View {
      TimelineView(.everyMinute) { _ in listsPage }
    }

    @ViewBuilder
    private var listsPage: some View {
      let stats = RemindersStats(
        tasks: tasks.filter { !$0.isDeleted }, now: presentation.now,
        calendar: presentation.calendar)
      let orderedLists = sortedLists
      let pinnedLists = orderedLists.filter(\.pinned)
      let smartLayout = layout
      let smarts = smartLayout.visible
      NavigationStack(path: $path) {
        VStack(spacing: 0) {
          RemindersPillStrip(
            smarts: smarts,
            pinned: pinnedLists,
            stats: stats,
            onOpenSmart: { path.append(.smart($0)) },
            onOpenList: { path.append(.list($0.persistentModelID)) },
            onMoveSmart: { smart, offset in
              reorderSmart(PillOrder.move(smarts, smart, by: offset))
            },
            onReorderSmart: reorderSmart,
            onHideSmart: hide,
            onMovePinned: { list, offset in
              reorderPinned(
                PillOrder.move(pinnedLists, list, by: offset), orderedLists: orderedLists)
            },
            onReorderPinned: { reorderPinned($0, orderedLists: orderedLists) },
            onRenameList: startRename,
            onEditList: { editing = $0 },
            onTogglePinList: togglePinned,
            onDeleteList: askDelete)
          List {
            if (stats.smart[.all] ?? 0) > 0 {
              ReminderBudgetPicker(budget: nil) { offered in
                budget = offered
                path.append(.smart(.all))
              }
            }
            myLists(stats, orderedLists: orderedLists)
            if showsAccessOff {
              Section {
                Button {
                  openSettings()
                } label: {
                  Label(
                    "Apple Reminders is off for Today. Open Settings",
                    systemImage: "exclamationmark.circle"
                  )
                  .font(.subheadline)
                  .foregroundStyle(.secondary)
                }
                .listRowBackground(Color.clear)
              }
              .listSectionSeparator(.hidden)
            }
          }
          .listStyle(.plain)
          .environment(\.defaultMinListRowHeight, 0)
          .scrollContentBackground(.hidden)
          .background(Color(.systemBackground))
          // No empty band: My Lists sits right under the pills.
          .contentMargins(.top, 4, for: .scrollContent)
          // Room to scroll the last row clear of the app's floating bottom bar (search, Ask AI, +): the bar's
          // safe-area inset doesn't reach this list through the NavigationStack, so the rows ran under it.
          .contentMargins(.bottom, 96, for: .scrollContent)
          // Never in edit mode, and saying so explicitly matters: without a pinned-inactive edit mode, deleting a
          // list while the default "Reminders" row appears in the same update crashed UICollectionView (invalid
          // number of items in section), seen when a swipe deleted a list and kept its reminders.
          .environment(\.editMode, .constant(.inactive))
        }
        .background(Color(.systemBackground))
        // This is the title the pushed screen's back button shows.
        .navigationTitle("Lists")
        .toolbar(.hidden, for: .navigationBar)
        .navigationDestination(for: ReminderTarget.self) {
          ReminderListScreen(
            target: $0, budget: budget, actions: actions, ledger: ledger, reminders: sync,
            alarms: alarms)
        }
      }
      // Apple's Reminders is blue whatever the app's accent is.
      .tint(Color(.systemBlue))
      .sheet(isPresented: $addingList) { ListEditor(ledger: ledger, reminders: sync) }
      .sheet(item: $editing) { ListEditor(list: $0, ledger: ledger, reminders: sync) }
      .deleteListAlert($pendingDelete, reminders: sync, ledger: ledger)
      // The same Rename as a conversation's in the sidebar. `presenting:` hands the list to the buttons: the alert
      // clears `renaming` as it closes, which can happen before Save's action runs.
      .alert(
        "Rename List",
        isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }),
        presenting: renaming
      ) { list in
        TextField("List Name", text: $renameText)
        Button("Cancel", role: .cancel) {}
        Button("Save") {
          guard !list.isDeleted else { return }
          withAnimation(reduceMotion ? nil : .snappy) {
            _ = ListActions.rename(list, to: renameText, in: context, ledger: ledger)
          }
        }
      }
      .task {
        await requestAccess()
      }
      .onChange(of: path.count) { _, n in
        isPushed = n > 0
        if n == 0 { budget = nil }
      }
      .onAppear { isPushed = !path.isEmpty }
      .onDisappear { isPushed = false }
      .environment(actions)
      .defaultAppStorage(presentation.defaults)
    }

    // MARK: Actions

    private func reorderSmart(_ newVisible: [SmartList]) {
      var l = layout
      l.reorderVisible(newVisible)
      withAnimation(reduceMotion ? nil : .snappy) { smartOrder = l.orderString }
    }

    /// Pinned lists have no order of their own: they show in My Lists order, so moving a pill moves the list among the
    /// pinned ones in My Lists too (unpinned lists keep their places).
    private func reorderPinned(_ newPinned: [OneList], orderedLists: [OneList]) {
      let full = PillOrder.merge(visible: newPinned, into: orderedLists)
      withAnimation(reduceMotion ? nil : .snappy) {
        ListActions.reorder(full, in: context)
        listsReordered = true
      }
    }

    private func hide(_ smart: SmartList) {
      var l = layout
      l.hidden.insert(smart)
      withAnimation(reduceMotion ? nil : .snappy) { smartHidden = l.hiddenString }
    }

    private func startRename(_ list: OneList) {
      renameText = list.name
      renaming = list
    }

    private func togglePinned(_ list: OneList) {
      withAnimation(reduceMotion ? nil : .snappy) { ListActions.togglePinned(list, in: context) }
    }

    // MARK: My Lists

    private func myLists(_ stats: RemindersStats, orderedLists: [OneList]) -> some View {
      Section {
        if showsDefaultList(stats, orderedLists: orderedLists) {
          Button {
            path.append(.defaultList)
          } label: {
            ListRow(
              name: "Reminders", color: ReminderPalette.color(6), symbol: "list.bullet",
              count: stats.open[""] ?? 0, due: stats.due[""] ?? ListDueCounts())
          }
          .moveDisabled(true)
          .deleteDisabled(true)
          .buttonStyle(.plain)
          .stackedCardRow()
          .accessibilityIdentifier("list.default")
        }
        // .onMove lets a row be pressed, held and dragged with no edit mode (iOS 16+), like Apple Reminders:
        // a long press opens the row's menu, and moving the finger without lifting picks the row up instead.
        ForEach(orderedLists) { list in
          listRow(list, stats: stats)
        }
        .onMove { from, to in
          var reordered = orderedLists
          reordered.move(fromOffsets: from, toOffset: to)
          ListActions.reorder(reordered, in: context)
          listsReordered = true
        }
        // The system Delete swipe is replaced by the row's own swipe actions; this stays as the List's delete hook.
        .onDelete { offsets in
          if let i = offsets.first, orderedLists.indices.contains(i) {
            askDelete(orderedLists[i])
          }
        }

        // An inline row at the end of the list, not a floating button: the app's own bottom bar owns
        // the bottom of the screen, so this stays visible and tappable.
        Button {
          PerformanceTrace.shared.beginPage("list.editor")
          addingList = true
        } label: {
          HStack(spacing: 12) {
            Image(systemName: "plus.circle.fill")
              .font(.system(size: 26))
              .frame(width: 30)
            Text("Add List")
          }
          .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color(.systemBlue))
        .stackedCardRow()
        .moveDisabled(true)
        .deleteDisabled(true)
        .accessibilityIdentifier("addList")
      } header: {
        Text("My Lists")
          .font(.title3.weight(.bold))
          .foregroundStyle(Color(.label))
          .textCase(nil)
          .accessibilityAddTraits(.isHeader)
      }
    }

    private func listRow(_ list: OneList, stats: RemindersStats) -> some View {
      let displayName = ListName.display(list.name)
      let openCount = stats.open[list.name] ?? 0
      return Button {
        path.append(.list(list.persistentModelID))
      } label: {
        ListRow(
          name: displayName, color: list.color, symbol: list.symbol,
          count: openCount, due: stats.due[list.name] ?? ListDueCounts(), pinned: list.pinned)
      }
      .buttonStyle(.plain)
      .stackedCardRow()
      .accessibilityIdentifier("list.\(list.name)")
      .swipeActions(edge: .trailing, allowsFullSwipe: false) {
        RowAction.delete(asksFirst: true) { askDelete(list) }
        RowAction.info { editing = list }
        RowAction.pin(list.pinned) { ListActions.togglePinned(list, in: context) }
      }
      .contextMenu {
        ReminderListMenu(
          list: list,
          onRename: { startRename(list) },
          onEdit: { editing = list },
          onTogglePin: { togglePinned(list) },
          onDelete: { askDelete(list) })
      } preview: {
        // Keep the presented card a drag source after the context menu opens.
        ListRow(
          name: displayName, color: list.color, symbol: list.symbol,
          count: openCount, due: stats.due[list.name] ?? ListDueCounts(), pinned: list.pinned
        )
        .draggable(list.name)
      }
      // Press, hold and drag: the menu gives way to the system drag (as in Files or Apple Reminders); dropping the
      // row on another row puts it just before that row.
      .draggable(list.name) {
        ListRow(
          name: displayName, color: list.color, symbol: list.symbol,
          count: openCount, due: stats.due[list.name] ?? ListDueCounts(), pinned: list.pinned)
      }
      .dropDestination(for: String.self) { names, _ in
        guard let name = names.first else { return false }
        moveList(named: name, before: list)
        return true
      }
    }

    /// Moves the list called `name` to sit just before `target` (a press-hold-drag and drop in My Lists).
    private func moveList(named name: String, before target: OneList) {
      var ordered = sortedLists
      guard let from = ordered.firstIndex(where: { $0.name == name }), ordered[from] !== target
      else { return }
      let moved = ordered.remove(at: from)
      guard let to = ordered.firstIndex(where: { $0 === target }) else { return }
      ordered.insert(moved, at: to)
      withAnimation(reduceMotion ? nil : .snappy) {
        ListActions.reorder(ordered, in: context)
        listsReordered = true
      }
    }

    /// Only when the user said "Don't Allow": the first request is iOS's own prompt, shown when this tab first opens.
    private var showsAccessOff: Bool { sync.isDenied }

    /// The default list hides when it has nothing and other lists exist.
    private func showsDefaultList(_ stats: RemindersStats, orderedLists: [OneList]) -> Bool {
      (stats.total[""] ?? 0) > 0 || orderedLists.isEmpty
    }

    private func askDelete(_ list: OneList) {
      pendingDelete = .make(list, context: context)
    }
  }

  private struct ListDueCounts {
    var overdue = 0
    var today = 0

    var summary: String {
      var facts: [String] = []
      if overdue > 0 { facts.append("\(overdue) overdue") }
      if today > 0 { facts.append("\(today) due today") }
      return facts.joined(separator: " · ")
    }
  }

  /// Counts for the pills and rows, computed in one pass per body with hoisted day boundaries.
  @MainActor
  private struct RemindersStats {
    let smart: [SmartList: Int]
    let open: [String: Int]
    let total: [String: Int]
    let due: [String: ListDueCounts]

    init(tasks: [OneTask], now: Date, calendar cal: Calendar) {
      let startOfToday = cal.startOfDay(for: now)
      let startOfTomorrow =
        cal.date(byAdding: .day, value: 1, to: startOfToday)
        ?? startOfToday.addingTimeInterval(86_400)
      var dueCounts: [String: ListDueCounts] = [:]
      var openCounts: [String: Int] = [:]
      var totalCounts: [String: Int] = [:]
      var todayCount = 0
      var scheduledCount = 0
      var allCount = 0
      var flaggedCount = 0
      var completedCount = 0
      for t in tasks {
        totalCounts[t.listName, default: 0] += 1
        if t.isDone {
          completedCount += 1
        } else {
          openCounts[t.listName, default: 0] += 1
          allCount += 1
          if t.flagged { flaggedCount += 1 }
          if let due = t.due {
            scheduledCount += 1
            if due < startOfTomorrow {
              todayCount += 1
              if due < startOfToday || (due < now && plannerDueHasTime(t, calendar: cal)) {
                dueCounts[t.listName, default: ListDueCounts()].overdue += 1
              } else {
                dueCounts[t.listName, default: ListDueCounts()].today += 1
              }
            }
          }
        }
      }
      due = dueCounts
      open = openCounts
      total = totalCounts
      smart = [
        .today: todayCount,
        .scheduled: scheduledCount,
        .all: allCount,
        .flagged: flaggedCount,
        .completed: completedCount,
      ]
    }
  }

  /// The smart lists that are shown, then pinned lists, as the app's shared pills (`PillChip`): one left-aligned row
  /// that scrolls sideways when it doesn't fit, like the Calendar and Alarms switchers. They sit above the List, not
  /// in it: inside a List (a row or a section header) a pill's own long-press menu never opens.
  /// Press, hold and drag a pill to reorder it within its kind (smart lists among themselves, pinned lists among
  /// themselves), as My Lists rows do; the long-press menu has Move Left / Move Right for the same thing.
  /// Dragging and drop-hover state live here so hovering never invalidates `RemindersView.body`, `RemindersStats` or My Lists.
  private struct RemindersPillStrip: View {
    @Environment(PlannerPresentation.self) private var presentation
    let smarts: [SmartList]
    let pinned: [OneList]
    let stats: RemindersStats
    let onOpenSmart: (SmartList) -> Void
    let onOpenList: (OneList) -> Void
    let onMoveSmart: (SmartList, Int) -> Void
    let onReorderSmart: ([SmartList]) -> Void
    let onHideSmart: (SmartList) -> Void
    let onMovePinned: (OneList, Int) -> Void
    let onReorderPinned: ([OneList]) -> Void
    let onRenameList: (OneList) -> Void
    let onEditList: (OneList) -> Void
    let onTogglePinList: (OneList) -> Void
    let onDeleteList: (OneList) -> Void

    @State private var dragging: String?
    @State private var dropTarget: String?
    @State private var liftTick = 0
    @State private var reorderTick = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
      if !smarts.isEmpty || !pinned.isEmpty {
        let pillIndices = makePillIndices()
        PillChipRow {
          ForEach(smarts) { smart in
            reorderable(token: "smart:\(smart.rawValue)", indices: pillIndices) {
              smartChip(smart, id: "smart.\(smart.rawValue)") { onOpenSmart(smart) }
            } preview: {
              smartChip(smart, id: nil) {}
            } menu: {
              moveButtons(canLeft: smart != smarts.first, canRight: smart != smarts.last) {
                onMoveSmart(smart, $0)
                reorderTick += 1
              }
              Button {
                onHideSmart(smart)
              } label: {
                Label("Hide “\(smart.title)”", systemImage: "eye.slash")
              }
            } drop: { dragged in
              guard dragged.hasPrefix("smart:"),
                let from = SmartList(rawValue: String(dragged.dropFirst(6)))
              else { return false }
              let reordered = PillOrder.move(smarts, from, onto: smart)
              guard reordered != smarts else { return false }
              onReorderSmart(reordered)
              reorderTick += 1
              return true
            }
          }
          ForEach(pinned) { list in
            reorderable(token: "list:\(list.name)", indices: pillIndices) {
              pinnedChip(list, id: "pinned.\(list.name)") { onOpenList(list) }
            } preview: {
              pinnedChip(list, id: nil) {}
            } menu: {
              moveButtons(canLeft: list !== pinned.first, canRight: list !== pinned.last) {
                onMovePinned(list, $0)
                reorderTick += 1
              }
              Divider()
              ReminderListMenu(
                list: list,
                onRename: { onRenameList(list) },
                onEdit: { onEditList(list) },
                onTogglePin: { onTogglePinList(list) },
                onDelete: { onDeleteList(list) })
            } drop: { dragged in
              guard dragged.hasPrefix("list:"),
                let from = pinned.first(where: { $0.name == String(dragged.dropFirst(5)) })
              else { return false }
              let reordered = PillOrder.move(pinned, from, onto: list)
              guard reordered.map(\.persistentModelID) != pinned.map(\.persistentModelID) else {
                return false
              }
              onReorderPinned(reordered)
              reorderTick += 1
              return true
            }
          }
        }
        .sensoryFeedback(InteractionFeedback.lift, trigger: liftTick)
        .sensoryFeedback(InteractionFeedback.settle, trigger: reorderTick)
        // The same breathing room as the Alarms and Calendar sub-row under the tab pills.
        .padding(.top, 2)
        .padding(.bottom, 6)
      }
    }

    private func makePillIndices() -> [String: Int] {
      var indices: [String: Int] = Dictionary(minimumCapacity: smarts.count + pinned.count)
      var offset = 0
      for smart in smarts {
        indices["smart:\(smart.rawValue)"] = offset
        offset += 1
      }
      for list in pinned {
        indices["list:\(list.name)"] = offset
        offset += 1
      }
      return indices
    }

    private func smartChip(
      _ smart: SmartList, id: String?, action: @escaping () -> Void
    ) -> some View {
      let n = stats.smart[smart] ?? 0
      return PillChip(
        title: smart.title, count: n, accessibilityText: "\(smart.title), \(reminderCountText(n))",
        identifier: id, leading: { smartMark(smart) }, action: action)
    }

    private func pinnedChip(
      _ list: OneList, id: String?, action: @escaping () -> Void
    ) -> some View {
      let n = stats.open[list.name] ?? 0
      let name = ListName.display(list.name)
      return PillChip(
        title: name, count: n, accessibilityText: "\(name), \(reminderCountText(n))",
        identifier: id, leading: { listMark(list) }, action: action)
    }

    /// A pill that can be picked up: long-press shows its menu, and moving the finger after the lift drags it (the same
    /// way My Lists rows do). While a pill of the same kind hovers over another, a bar shows where it will land.
    private func reorderable<Chip: View, Preview: View, Menu: View>(
      token: String,
      indices: [String: Int],
      @ViewBuilder chip: () -> Chip,
      @ViewBuilder preview: @escaping () -> Preview,
      @ViewBuilder menu: () -> Menu,
      drop: @escaping (String) -> Bool
    ) -> some View {
      let kind = token.prefix(while: { $0 != ":" })
      let sameKind = dragging.map { $0.prefix(while: { $0 != ":" }) == kind } ?? false
      let after = (dragging.flatMap { indices[$0] } ?? 0) < (indices[token] ?? 0)
      return chip()
        .overlay(alignment: after ? .trailing : .leading) {
          if dropTarget == token, sameKind, dragging != token {
            Capsule().fill(Color.accentColor)
              .frame(width: 3, height: PillStyle.Control.height - 8)
              .offset(x: after ? PillStyle.spacing / 2 + 1.5 : -(PillStyle.spacing / 2 + 1.5))
              .allowsHitTesting(false)
              .transition(.opacity)
          }
        }
        .contextMenu { menu() }
        .draggable(token) {
          preview().environment(presentation).onAppear {
            dragging = token
            liftTick += 1
          }
        }
        .dropDestination(for: String.self) { items, _ in
          defer {
            dragging = nil
            dropTarget = nil
          }
          guard let dragged = items.first else { return false }
          return drop(dragged)
        } isTargeted: { targeted in
          withAnimation(reduceMotion ? nil : .snappy(duration: 0.15)) {
            if targeted { dropTarget = token } else if dropTarget == token { dropTarget = nil }
          }
        }
    }

    @ViewBuilder
    private func moveButtons(canLeft: Bool, canRight: Bool, move: @escaping (Int) -> Void)
      -> some View
    {
      if canLeft {
        Button {
          move(-1)
        } label: {
          Label("Move Left", systemImage: "arrow.left")
        }
      }
      if canRight {
        Button {
          move(1)
        } label: {
          Label("Move Right", systemImage: "arrow.right")
        }
      }
    }

    /// The small tinted mark of a smart list's pill: its symbol, or for Today the day of the month in a calendar outline.
    @ViewBuilder
    private func smartMark(_ smart: SmartList) -> some View {
      if smart == .today {
        DayMark(color: smart.color)
      } else {
        Image(systemName: smart.symbol)
          .font(.system(size: 15, weight: .semibold))
          .foregroundStyle(smart.color)
      }
    }

    private func listMark(_ list: OneList) -> some View {
      Image(systemName: list.symbol)
        .font(.system(size: 15, weight: .semibold))
        .foregroundStyle(list.color)
    }
  }

  /// A list's long-press menu, the same on its row and on its pill.
  private struct ReminderListMenu: View {
    let list: OneList
    let onRename: () -> Void
    let onEdit: () -> Void
    let onTogglePin: () -> Void
    let onDelete: () -> Void

    var body: some View {
      Button(action: onRename) {
        Label("Rename", systemImage: "pencil")
      }
      Button(action: onEdit) {
        Label("Color & Icon", systemImage: "paintpalette")
      }
      Button(action: onTogglePin) {
        if list.pinned {
          Label("Unpin", systemImage: "pin.slash")
        } else {
          Label("Pin", systemImage: "pin")
        }
      }
      Divider()
      Button(role: .destructive, action: onDelete) {
        Label("Delete", systemImage: "trash")
      }
    }
  }

  /// Today's mark in its pill: the day of the month inside a small tinted calendar outline (no filled circle).
  private struct DayMark: View {
    @Environment(PlannerPresentation.self) private var presentation
    let color: Color

    var body: some View {
      Text("\(presentation.calendar.component(.day, from: presentation.now))")
        .font(.system(size: 11, weight: .bold, design: .rounded))
        .monospacedDigit()
        .foregroundStyle(color)
        .minimumScaleFactor(0.7)
        .frame(width: PillStyle.Chip.markSize, height: PillStyle.Chip.markSize)
        .overlay {
          RoundedRectangle(cornerRadius: 4.5, style: .continuous).strokeBorder(
            color, lineWidth: 1.6)
        }
    }
  }

  /// The count at the trailing edge includes every open item. The subtitle names just the
  /// deadlines that need attention, so the person can compare many lists without opening each.
  private struct ListRow: View {
    let name: String
    let color: Color
    let symbol: String
    let count: Int
    let due: ListDueCounts
    var pinned = false

    var body: some View {
      let summary = due.summary
      HStack(spacing: 12) {
        Image(systemName: symbol)
          .font(.body.weight(.semibold))
          .foregroundStyle(color)
          .frame(width: 32, height: 32)
          .background(color.opacity(0.14), in: Circle())
        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 4) {
            Text(name)
              .font(.body.weight(.medium))
              .lineLimit(summary.isEmpty ? 2 : 1)
            if pinned {
              Image(systemName: "pin.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
          if !summary.isEmpty {
            Text(summary)
              .font(.caption)
              .foregroundStyle(due.overdue > 0 ? Color.red : Color.secondary)
          }
        }
        Spacer(minLength: 4)
        Text("\(count)")
          .font(.headline.monospacedDigit())
          .contentTransition(.numericText())
          .fixedSize()
        Image(systemName: "chevron.right")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.tertiary)
      }
      .padding(.vertical, 4)
      .frame(minHeight: 48)
      .contentShape(Rectangle())
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(
        [name, pinned ? "pinned" : "", reminderCountText(count), summary]
          .filter { !$0.isEmpty }.joined(separator: ", "))
    }
  }

  extension SmartList {
    /// Today includes overdue reminders. Scheduled includes everything with a deadline.
    /// All: every open reminder. Flagged: open and flagged. Completed: done.
    @MainActor package func includes(_ task: OneTask, now: Date, calendar: Calendar) -> Bool {
      if self == .completed { return task.isDone }
      guard !task.isDone else { return false }
      switch self {
      case .today:
        return plannerIsOverdue(task, now: now, calendar: calendar)
          || (task.due.map { calendar.isDate($0, inSameDayAs: now) } ?? false)
      case .scheduled: return task.due != nil
      case .all: return true
      case .flagged: return task.flagged
      case .completed: return task.isDone
      }
    }
  }

#endif
