#if os(iOS)
  import One
  import SwiftUI
  import TodayCore
  import TodayData
  import TodayDesignSystem
  import TodayPlatform

  /// Activity, from the sidebar: what changed, newest first, grouped by day. Each row: time · who · what, before → after,
  /// and Undo where Today can put it back. Filter chips: All / AI / You / Agents, and a search field. Read-only apart from Undo.
  ///
  /// The rows come from the Activity data store (`ActivityStore`), one page of 150 at a time: "Show more" asks for the next page
  /// from where the last one ended, so a long history never loads at once. Search asks the store too (titles and before/after,
  /// within the current chip), paged the same way; its results sit over the full list, which stays put so clearing the search
  /// returns to the same place.
  @MainActor
  package struct ActivityView: View {
    private struct DaySection: Identifiable {
      let day: Date
      let title: String
      let items: [LedgerItem]
      var id: Date { day }
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var filter: ActivityFilter = .all
    @State private var items: [LedgerItem] = []
    @State private var sections: [DaySection] = []
    @State private var undone: Set<UUID> = []
    @State private var moreAfter: ActivityCursor?
    @State private var canLoadMore = false
    @State private var loaded = false
    @State private var recording = true
    @State private var now = Date.distantPast
    @State private var search = ""
    @State private var found: [LedgerItem] = []
    @State private var foundSections: [DaySection] = []
    @State private var foundAfter: ActivityCursor?
    @State private var canFindMore = false
    @State private var searched = ""
    @State private var loadTask: Task<Void, Never>?
    @State private var searchTask: Task<Void, Never>?
    @Environment(PlannerPresentation.self) private var presentation

    private let pageSize = 150
    private let activity: ActivityCenter
    private let flush: @MainActor () -> Void
    private let undo: @MainActor (LedgerItem) async -> String?

    /// `undo` returns nil when it put the change back, else what the row says instead (e.g. "Changed since").
    package init(
      activity: ActivityCenter, flush: @escaping @MainActor () -> Void,
      undo: @escaping @MainActor (LedgerItem) async -> String?
    ) {
      self.activity = activity
      self.flush = flush
      self.undo = undo
    }

    package var body: some View {
      NavigationStack {
        VStack(spacing: 0) {
          chips
          ZStack {
            content
              .opacity(searching ? 0 : 1)
              .accessibilityHidden(searching)
            if searching { results }
          }
        }
        .searchable(
          text: $search, placement: .navigationBarDrawer(displayMode: .always),
          prompt: "Search Activity"
        )
        .performanceDestination("activity")
        .navigationTitle("Activity")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        .safeAreaInset(edge: .bottom, spacing: 0) { note }
        .task { reload() }
        .onChange(of: filter) { reload(keepCount: false) }
        .task(id: search) {
          guard searching else {
            searchTask?.cancel()
            searchTask = nil
            clearSearch()
            return
          }
          try? await Task.sleep(for: .milliseconds(200))
          guard !Task.isCancelled else { return }
          find()
        }
        .onReceive(NotificationCenter.default.publisher(for: activity.didChange, object: activity))
        { _ in reload() }
        .onDisappear {
          loadTask?.cancel()
          loadTask = nil
          searchTask?.cancel()
          searchTask = nil
        }
      }
    }

    private func makeSections(_ list: [LedgerItem], now: Date) -> [DaySection] {
      let cal = presentation.calendar
      let todayStart = cal.startOfDay(for: now)
      let yesterdayStart = cal.date(byAdding: .day, value: -1, to: todayStart)
      let dateStyle = Date.FormatStyle(
        locale: presentation.locale, calendar: cal, timeZone: cal.timeZone
      ).weekday(.abbreviated).month(.abbreviated).day()
      return LedgerFormat.groupByDay(list, date: \.date, now: now, calendar: cal).map { group in
        let title: String
        if group.day == todayStart {
          title = "Today"
        } else if let yesterdayStart, group.day == yesterdayStart {
          title = "Yesterday"
        } else {
          title = group.day.formatted(dateStyle)
        }
        return DaySection(day: group.day, title: title, items: group.items)
      }
    }

    private var chips: some View {
      PillSwitcher(
        items: ActivityFilter.allCases, selection: $filter,
        title: { $0.rawValue }, identifier: { "activity.filter.\($0.rawValue)" }
      )
      .padding(.horizontal, 20)
      .padding(.vertical, 8)
    }

    @ViewBuilder private var content: some View {
      if items.isEmpty {
        ContentUnavailableView(
          "No activity yet", systemImage: "clock.arrow.circlepath",
          description: Text(
            "Changes made by you, Today AI, Siri, Share and other apps show here, with Undo where possible."
          ))
      } else {
        List {
          groups(sections)
          if canLoadMore {
            Button("Show more", action: loadMore)
              .frame(maxWidth: .infinity, minHeight: 44)
              .listRowSeparator(.hidden)
          }
        }
        .listStyle(.plain)
      }
    }

    /// Search results for the current chip; their own pages, so the full list underneath keeps its place.
    @ViewBuilder private var results: some View {
      if found.isEmpty {
        if searched == query(text: search).search {
          ContentUnavailableView.search(
            text: search.trimmingCharacters(in: .whitespacesAndNewlines))
        } else {
          Color(.systemBackground)
        }
      } else {
        List {
          groups(foundSections)
          if canFindMore {
            Button("Show more", action: findMore)
              .frame(maxWidth: .infinity, minHeight: 44)
              .listRowSeparator(.hidden)
          }
        }
        .listStyle(.plain)
        .accessibilityIdentifier("activity.results")
      }
    }

    @ViewBuilder private func groups(_ sections: [DaySection]) -> some View {
      ForEach(sections) { section in
        Section {
          ForEach(section.items) { item in
            ActivityRow(item: item, undone: undone.contains(item.id)) {
              let failure = await undo(item)
              reload()
              return failure
            }
          }
        } header: {
          Text(section.title).font(.footnote.weight(.semibold)).foregroundStyle(
            .secondary
          ).textCase(nil)
        }
      }
    }

    /// One quiet line: where this lives, and that Settings has pause, clear and export.
    private var note: some View {
      Text(
        recording
          ? ActivityNote.screenLine
          : "Recording is paused, so new changes are not listed. " + ActivityNote.screenLine
      )
      .font(.caption)
      .foregroundStyle(.secondary)
      .multilineTextAlignment(.center)
      .padding(.horizontal, 24)
      .padding(.vertical, 8)
      .frame(maxWidth: .infinity)
      .background(.bar)
      .accessibilityIdentifier("activity.note")
    }

    // MARK: Paging

    private var searching: Bool { !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var query: ActivityQuery { query(text: nil) }

    /// The chip's query; with `text`, only changes whose title or before/after contain it (matched as plain text in the store).
    private func query(text: String?) -> ActivityQuery {
      let actors: ActivityQuery.Actors =
        switch filter {
        case .all: .all
        case .ai: .ai
        case .you: .you
        case .agents: .others
        }
      let since = activity.settings.retention.cutoff(
        now: presentation.now, calendar: presentation.calendar
      ).map(ActivityClock.ms)
      let text = text?.trimmingCharacters(in: .whitespacesAndNewlines)
      return ActivityQuery(
        tiers: [.changes], actors: actors, sinceMs: since,
        search: text?.isEmpty == false ? text : nil)
    }

    /// Reads the newest rows again (keeping as many as are shown), after Undo, a new change or another filter.
    private func reload(keepCount: Bool = true) {
      flush()
      recording = activity.recorder.isRecording(.changes)
      guard let store = activity.store else {
        loaded = true
        return
      }
      let q = query
      let want = keepCount ? max(pageSize, items.count) : pageSize
      loadTask?.cancel()
      loadTask = Task { @MainActor in
        let page = (try? await store.pageAsync(q, limit: want + 1)) ?? []
        guard !Task.isCancelled else { return }
        let slice = Array(page.prefix(want))
        let fresh = slice.map { LedgerItem(event: $0) }
        let undoneIDs =
          (try? await store.undoneAsync(among: fresh.map { $0.id.uuidString })) ?? []
        guard !Task.isCancelled else { return }
        show(slice, fresh: fresh, undoneIDs: undoneIDs, more: page.count > want, replacing: true)
      }
      if searching { find(keepCount: true) }
    }

    private func loadMore() {
      guard let store = activity.store, let after = moreAfter else { return }
      let q = query
      let limit = pageSize
      loadTask?.cancel()
      loadTask = Task { @MainActor in
        let page = (try? await store.pageAsync(q, after: after, limit: limit + 1)) ?? []
        guard !Task.isCancelled else { return }
        let slice = Array(page.prefix(limit))
        let fresh = slice.map { LedgerItem(event: $0) }
        let undoneIDs =
          (try? await store.undoneAsync(among: fresh.map { $0.id.uuidString })) ?? []
        guard !Task.isCancelled else { return }
        show(slice, fresh: fresh, undoneIDs: undoneIDs, more: page.count > limit, replacing: false)
      }
    }

    /// First page of matches for the search text (or as many as are shown, after Undo or a new change).
    private func find(keepCount: Bool = false) {
      guard let store = activity.store else { return }
      let q = query(text: search)
      let want = keepCount && searched == q.search ? max(pageSize, found.count) : pageSize
      searchTask?.cancel()
      searchTask = Task { @MainActor in
        let page = (try? await store.pageAsync(q, limit: want + 1)) ?? []
        guard !Task.isCancelled else { return }
        let slice = Array(page.prefix(want))
        let fresh = slice.map { LedgerItem(event: $0) }
        let undoneIDs =
          (try? await store.undoneAsync(among: fresh.map { $0.id.uuidString })) ?? []
        guard !Task.isCancelled else { return }
        showFound(
          slice, fresh: fresh, undoneIDs: undoneIDs, more: page.count > want, replacing: true)
        searched = q.search ?? ""
      }
    }

    private func findMore() {
      guard let store = activity.store, let after = foundAfter else { return }
      let q = query(text: search)
      let limit = pageSize
      searchTask?.cancel()
      searchTask = Task { @MainActor in
        let page = (try? await store.pageAsync(q, after: after, limit: limit + 1)) ?? []
        guard !Task.isCancelled else { return }
        let slice = Array(page.prefix(limit))
        let fresh = slice.map { LedgerItem(event: $0) }
        let undoneIDs =
          (try? await store.undoneAsync(among: fresh.map { $0.id.uuidString })) ?? []
        guard !Task.isCancelled else { return }
        showFound(
          slice, fresh: fresh, undoneIDs: undoneIDs, more: page.count > limit, replacing: false)
      }
    }

    private func showFound(
      _ events: [ActivityEvent], fresh: [LedgerItem], undoneIDs: Set<String>, more: Bool,
      replacing: Bool
    ) {
      let instant = presentation.now
      now = instant
      let all = replacing ? fresh : found + fresh
      undone.formUnion(undoneIDs.compactMap(UUID.init(uuidString:)))
      foundAfter = ActivityCursor(after: events.last) ?? (replacing ? nil : foundAfter)
      canFindMore = more
      found = all
      foundSections = makeSections(all, now: instant)
    }

    private func clearSearch() {
      found = []
      foundSections = []
      foundAfter = nil
      canFindMore = false
      searched = ""
    }

    private func show(
      _ events: [ActivityEvent], fresh: [LedgerItem], undoneIDs: Set<String>, more: Bool,
      replacing: Bool
    ) {
      let instant = presentation.now
      now = instant
      let all = replacing ? fresh : items + fresh
      let parsedUndone = undoneIDs.compactMap(UUID.init(uuidString:))
      if replacing {
        undone = Set(parsedUndone)
      } else {
        undone.formUnion(parsedUndone)
      }
      moreAfter = ActivityCursor(after: events.last) ?? (replacing ? nil : moreAfter)
      canLoadMore = more
      loaded = true
      let grouped = makeSections(all, now: instant)
      withAnimation(reduceMotion ? nil : .snappy) {
        items = all
        sections = grouped
      }
    }
  }

  /// Cached short-time formatter on `@MainActor`, refreshed only when locale, calendar, or time zone changes.
  @MainActor
  private enum ActivityTimeFormat {
    private static var key = ""
    private static let formatter: DateFormatter = {
      let formatter = DateFormatter()
      formatter.dateStyle = .none
      formatter.timeStyle = .short
      return formatter
    }()

    static func string(from date: Date, presentation: PlannerPresentation) -> String {
      let cal = presentation.calendar
      let locale = presentation.locale
      let nextKey = "\(locale.identifier)|\(cal.identifier)|\(cal.timeZone.identifier)"
      if key != nextKey {
        key = nextKey
        formatter.locale = locale
        formatter.calendar = cal
        formatter.timeZone = cal.timeZone
      }
      return formatter.string(from: date)
    }
  }

  private struct ActivityRow: View {
    @Environment(PlannerPresentation.self) private var presentation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let item: LedgerItem
    let undone: Bool
    /// Runs Undo; nil when done, else why it could not (the item is gone or changed again, or AlarmKit refused).
    let onUndo: @MainActor () async -> String?
    @State private var failure: String?
    @State private var working = false
    @State private var undoSucceeded = 0
    @State private var undoFailed = 0

    private var actor: LedgerActor { item.actorValue }

    var body: some View {
      let change = LedgerFormat.change(before: item.before, after: item.after)
      let canUndo = LedgerFormat.canUndo(
        action: item.actionValue, itemKind: item.itemKind, approval: item.approvalValue,
        hasItem: item.itemRef != nil, hasSnapshot: item.hasSnapshot, alreadyUndone: undone)
      HStack(alignment: .top, spacing: 12) {
        Image(systemName: actor.symbol)
          .font(.footnote.weight(.semibold))
          .foregroundStyle(actor == .todayAI ? Color.purple : Color.secondary)
          .frame(width: 30, height: 30)
          .background(
            actor == .todayAI ? Color.purple.opacity(0.14) : Color(.secondarySystemFill),
            in: Circle()
          )
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          Text(LedgerFormat.headline(item.actionValue, title: item.title))
            .font(.subheadline)
            .lineLimit(2)
          if !change.isEmpty {
            Text(change).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
          }
          Text(meta).font(.caption).foregroundStyle(.secondary)
          if canUndo && item.itemKind == "event" {
            Text(EventUndo.restoresAsNew).font(.caption).foregroundStyle(.secondary)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        if canUndo && failure == nil {
          Button("Undo") {
            working = true
            Task { @MainActor in
              let result = await onUndo()
              working = false
              if result == nil {
                undoSucceeded += 1
              } else {
                undoFailed += 1
              }
              withAnimation(reduceMotion ? nil : .snappy) { failure = result }
            }
          }
          .disabled(working)
          .font(.subheadline.weight(.semibold))
          .buttonStyle(.bordered)
          .buttonBorderShape(.capsule)
          .controlSize(.small)
          .accessibilityLabel("Undo \(LedgerFormat.headline(item.actionValue, title: item.title))")
          .accessibilityIdentifier("activity.undo")
        } else if undone {
          Text("Undone").font(.caption).foregroundStyle(.secondary)
        } else if let failure {
          Text(failure).font(.caption).foregroundStyle(.secondary).lineLimit(3)
            .frame(maxWidth: 120, alignment: .trailing)
        }
      }
      .padding(.vertical, 4)
      .sensoryFeedback(InteractionFeedback.commitSucceeded, trigger: undoSucceeded)
      .sensoryFeedback(InteractionFeedback.commitFailed, trigger: undoFailed)
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("activity.row")
    }

    /// "09:41 · Today AI · Automatic".
    private var meta: String {
      var parts = [
        ActivityTimeFormat.string(from: item.date, presentation: presentation),
        actor.name,
      ]
      if let label = item.approvalValue.label { parts.append(label) }
      return parts.joined(separator: " · ")
    }
  }

#endif
