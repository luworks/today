#if os(iOS)
  import FeatureClock
  import FeatureHealth
  import One
  import SwiftData
  import SwiftUI
  import TodayCore
  import TodayData
  import TodayDesignSystem
  import TodayPlannerUI
  import TodayPlatform
  import TodayShared

  /// Left drawer, like the ChatGPT / Claude iOS apps: most of the screen, with the page peeking out
  /// on the right, the list of past conversations with the AI (newest first, grouped by day), Search
  /// at the top, and New chat and Settings at the bottom. Reminders and Clock (Alarms · World Clock
  /// · Timer, as a sheet) open from here; Day, Week, Month and Year are on the page's top row.
  struct Sidebar: View {
    let drawer: DrawerModel
    let width: CGFloat
    var onNewChat: () -> Void
    var onOpen: (ChatThread) -> Void
    var onSearch: () -> Void
    var onReminders: () -> Void
    var onClock: () -> Void
    var onSettings: () -> Void
    /// Opens Activity (the ledger of changes) over the sidebar, like Settings.
    var onActivity: () -> Void = {}
    var close: () -> Void

    @Environment(\.modelContext) private var context
    /// Refreshed each time the sidebar opens, so "Today" is right after the app sat open overnight.
    @State private var now = Date.now

    var body: some View {
      VStack(alignment: .leading, spacing: 0) {
        header
        SidebarRow(icon: "checklist", title: "Reminders", action: onReminders)
          .accessibilityIdentifier("sidebar.reminders")
          .modifier(DrawerDrag(model: drawer, width: width))
        SidebarRow(
          icon: "clock", title: "Clock", subtitle: "Alarms · World Clock · Timer", action: onClock
        )
        .accessibilityIdentifier("sidebar.clock")
        .modifier(DrawerDrag(model: drawer, width: width))
        SidebarRow(icon: "clock.arrow.circlepath", title: "Activity", action: onActivity)
          .accessibilityIdentifier("sidebar.activity")
          .modifier(DrawerDrag(model: drawer, width: width))
        SidebarThreadList(drawer: drawer, width: width, now: now, onOpen: onOpen)
        footer
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .background(Color(.systemBackground))
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("sidebar")
      // On the container itself: a hide applied from outside does not reach an explicit accessibility container.
      .accessibilityHidden(!drawer.isOpen)
      .onChange(of: drawer.isOpen, initial: true) { _, open in
        if open { now = .now }
      }
      .task(id: drawer.isOpen) {
        guard drawer.isOpen else { return }
        do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
        guard !Task.isCancelled, drawer.isOpen else { return }
        ChatAutoArchive.run(context)
      }
    }

    // MARK: Top: title and search

    private var header: some View {
      HStack(spacing: 10) {
        Text("Chats")
          .font(.title2.weight(.bold))
          .frame(maxWidth: .infinity, alignment: .leading)
          .accessibilityAddTraits(.isHeader)

        Button(action: onSearch) {
          Image(systemName: "magnifyingglass")
            .font(.body.weight(.semibold))
            .foregroundStyle(.primary)
            .modifier(SidebarCircle())
        }
        .buttonStyle(PressScale())
        .accessibilityLabel("Search")
      }
      .padding(.leading, 20)
      .padding(.trailing, 16)
      .padding(.top, 12)
      .padding(.bottom, 8)
      // Fixed-size round buttons, capped like the page's top and bottom bars so they never clip.
      .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
      .modifier(DrawerDrag(model: drawer, width: width))
    }

    // MARK: Bottom: New chat and Settings

    /// Like the ChatGPT iOS drawer: a solid capsule "New chat" on the left and a round, outlined Settings
    /// button on the right. The capsule uses the primary color, so it is black in light mode and white in dark.
    private var footer: some View {
      VStack(spacing: 0) {
        // The page has its own toast; only one of the two may exist at a time (two Undo buttons confuse VoiceOver).
        if drawer.isOpen {
          UndoToastView()
            .padding(.bottom, 8)
        }
        HStack {
          Button {
            onNewChat()
            close()
          } label: {
            HStack(spacing: 8) {
              Image(systemName: "square.and.pencil")
                .font(.body.weight(.semibold))
              Text("New chat")
                .font(.body.weight(.semibold))
            }
            .foregroundStyle(Color(.systemBackground))
            .padding(.horizontal, 20)
            .frame(minHeight: 52)
            .background(Color.primary, in: Capsule())
            .contentShape(Capsule())
          }
          .buttonStyle(PressScale())
          .accessibilityLabel("New chat")

          Spacer()

          Button {
            // Settings opens over the sidebar; closing it first would flash the Today page.
            onSettings()
          } label: {
            Image(systemName: "gearshape")
              .font(.title3)
              .foregroundStyle(.primary)
              .modifier(SidebarCircle(size: 52))
          }
          .buttonStyle(PressScale())
          .accessibilityLabel("Settings")
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 12)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
      }
      .background(Color(.systemBackground))
      .modifier(DrawerDrag(model: drawer, width: width))
    }
  }

  /// Value snapshot of grouped conversations so the hidden sidebar never recomputes buckets or
  /// retains deleted SwiftData objects while chat messages arrive.
  private struct ThreadItem: Identifiable, Equatable {
    let id: PersistentIdentifier
    let title: String
    let updatedAt: Date
    let archived: Bool
  }

  private struct ThreadGroup: Identifiable, Equatable {
    let bucket: ConversationBucket
    let items: [ThreadItem]
    var id: ConversationBucket { bucket }
  }

  private struct ThreadSnapshot: Equatable {
    var isEmpty = true
    var groups: [ThreadGroup] = []
    var archived: [ThreadItem] = []

    @MainActor
    static func build(from threads: [ChatThread], now: Date) -> Self {
      guard !threads.isEmpty else { return ThreadSnapshot() }
      var active: [ThreadItem] = []
      var archived: [ThreadItem] = []
      active.reserveCapacity(threads.count)
      for thread in threads {
        let item = ThreadItem(
          id: thread.persistentModelID, title: thread.title, updatedAt: thread.updatedAt,
          archived: thread.archived)
        if thread.archived {
          archived.append(item)
        } else {
          active.append(item)
        }
      }
      let groups = ConversationHistory.group(active, date: \.updatedAt, now: now).map {
        ThreadGroup(bucket: $0.bucket, items: $0.items)
      }
      return ThreadSnapshot(isEmpty: false, groups: groups, archived: archived)
    }
  }

  /// Isolates the `ChatThread` query and grouping work so chat updates never re-render `Sidebar`
  /// chrome or re-bucket conversations while the drawer is closed.
  private struct SidebarThreadList: View {
    let drawer: DrawerModel
    let width: CGFloat
    let now: Date
    let onOpen: (ChatThread) -> Void

    @Environment(\.modelContext) private var context
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(UndoToast.self) private var toast: UndoToast?
    @Query(sort: \ChatThread.updatedAt, order: .reverse) private var threads: [ChatThread]
    @State private var snapshot = ThreadSnapshot()
    @State private var showArchived = false
    @State private var renaming: ChatThread?
    @State private var renameText = ""

    var body: some View {
      let displayed = drawer.isOpen ? ThreadSnapshot.build(from: threads, now: now) : snapshot
      Group {
        if displayed.isEmpty {
          emptyState
        } else {
          conversationList(displayed)
        }
      }
      .onAppear {
        snapshot = ThreadSnapshot.build(from: threads, now: now)
      }
      .onChange(of: drawer.isOpen) { _, open in
        if !open {
          snapshot = ThreadSnapshot.build(from: threads, now: now)
        }
      }
    }

    private var emptyState: some View {
      Text("Your conversations with AI will appear here.")
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .modifier(DrawerDrag(model: drawer, width: width))
    }

    private func conversationList(_ displayed: ThreadSnapshot) -> some View {
      List {
        ForEach(displayed.groups) { group in
          Section {
            ForEach(group.items) { item in
              row(item)
            }
          } header: {
            sectionHeader(group.bucket.title)
          }
          .listSectionSeparator(.hidden)
        }
        if !displayed.archived.isEmpty {
          Section {
            if showArchived {
              ForEach(displayed.archived) { item in
                row(item)
              }
            }
          } header: {
            Button {
              withAnimation(reduceMotion ? nil : .snappy) { showArchived.toggle() }
            } label: {
              HStack(spacing: 6) {
                sectionHeader("Archived (\(displayed.archived.count))")
                Image(systemName: "chevron.right")
                  .font(.caption2.weight(.semibold))
                  .foregroundStyle(.secondary)
                  .rotationEffect(.degrees(showArchived ? 90 : 0))
                Spacer()
              }
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Archived, \(displayed.archived.count)")
            .accessibilityValue(showArchived ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("conversation.archived")
          }
          .listSectionSeparator(.hidden)
        }
      }
      .listStyle(.plain)
      .scrollContentBackground(.hidden)
      // No close-drag on the list itself: a right-to-left swipe on a row shows its actions, like every other list.
      // The sidebar closes from the page strip on the right, the header, the footer or the empty state.
      // `presenting:` hands the thread to the buttons: the alert clears `renaming` as it closes, which can happen
      // before Save's action runs.
      .alert(
        "Rename Conversation",
        isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }),
        presenting: renaming
      ) { thread in
        TextField("Title", text: $renameText)
        Button("Cancel", role: .cancel) {}
        Button("Save") {
          let title = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
          if !title.isEmpty {
            thread.title = title
            try? context.save()
          }
        }
      }
    }

    private func sectionHeader(_ title: String) -> some View {
      Text(title)
        .font(.footnote.weight(.semibold))
        // secondaryLabel, not .secondary: a list header is already dimmed, and .secondary on top read too faint.
        .foregroundStyle(Color(.secondaryLabel))
        .textCase(nil)
    }

    private func thread(for item: ThreadItem) -> ChatThread? {
      threads.first { $0.persistentModelID == item.id }
    }

    /// Swipe right to left shows Delete and Archive (as on every list), press and hold for Rename /
    /// Archive / Delete. Archive and Delete both have Undo.
    private func row(_ item: ThreadItem) -> some View {
      ConversationRow(title: item.title, updatedAt: item.updatedAt, now: now) {
        if let thread = thread(for: item) { onOpen(thread) }
      }
      .listRowBackground(Color.clear)
      .listRowSeparator(.hidden)
      .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
      // The same swipe actions as every other list (see `RowAction`): Delete, then Archive, from the trailing edge.
      .swipeActions(edge: .trailing, allowsFullSwipe: false) {
        RowAction.delete {
          if let thread = thread(for: item) { delete(thread) }
        }
        RowAction.archive(item.archived) {
          if let thread = thread(for: item) { setArchived(thread, !thread.archived) }
        }
      }
      .contextMenu {
        Button {
          if let thread = thread(for: item) {
            renameText = thread.title
            renaming = thread
          }
        } label: {
          Label("Rename", systemImage: "pencil")
        }
        archiveButton(item)
        Divider()
        Button(role: .destructive) {
          if let thread = thread(for: item) { delete(thread) }
        } label: {
          Label("Delete", systemImage: "trash")
        }
      }
    }

    private func archiveButton(_ item: ThreadItem) -> some View {
      Button {
        if let thread = thread(for: item) { setArchived(thread, !thread.archived) }
      } label: {
        if item.archived {
          Label("Unarchive", systemImage: "tray.and.arrow.up")
        } else {
          Label("Archive", systemImage: "archivebox")
        }
      }
      .tint(.indigo)
    }

    private func setArchived(_ thread: ChatThread, _ archived: Bool) {
      withAnimation(reduceMotion ? nil : .default) { thread.archived = archived }
      try? context.save()
      toast?.show(archived ? "Archived “\(thread.title)”" : "Unarchived “\(thread.title)”") {
        withAnimation(reduceMotion ? nil : .default) { thread.archived = !archived }
        try? context.save()
      }
    }

    private func delete(_ thread: ChatThread) {
      if renaming === thread { renaming = nil }
      let backup = thread.copy()
      withAnimation(reduceMotion ? nil : .default) { context.delete(thread) }
      try? context.save()
      toast?.show("Deleted “\(backup.title)”") {
        withAnimation(reduceMotion ? nil : .default) { context.insert(backup) }
        try? context.save()
      }
    }
  }

  /// A round button face with a hairline border and a soft shadow, as in the ChatGPT drawer.
  private struct SidebarCircle: ViewModifier {
    var size: CGFloat = 44

    func body(content: Content) -> some View {
      content
        .frame(width: size, height: size)
        .background(Color(.systemBackground), in: Circle())
        .overlay(Circle().strokeBorder(Color(.separator), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.06), radius: 6, y: 2)
        .contentShape(Circle())
    }
  }

  private struct ConversationRow: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let title: String
    let updatedAt: Date
    let now: Date
    var action: () -> Void

    var body: some View {
      // No time on the row: the list is already ordered by time and grouped by day. VoiceOver still reads it.
      Button(action: action) {
        Text(title)
          .font(.body)
          .lineLimit(typeSize.isAccessibilitySize ? 3 : 2)
          .multilineTextAlignment(.leading)
          .frame(
            maxWidth: .infinity, minHeight: ButtonConfiguration.minimumHitSize, alignment: .leading
          )
          .padding(.vertical, 6)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel(title)
      .accessibilityValue(ConversationHistory.timeText(updatedAt, now: now))
      .accessibilityIdentifier("conversation.row")
    }
  }

  struct SidebarRow: View {
    let icon: String
    let title: String
    var subtitle: String? = nil
    var action: () -> Void

    var body: some View {
      Button(action: action) {
        HStack(spacing: 12) {
          Image(systemName: icon)
            .frame(width: 22)
          VStack(alignment: .leading, spacing: 1) {
            Text(title)
            if let subtitle {
              Text(subtitle).font(.footnote).foregroundStyle(.secondary)
            }
          }
          Spacer()
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
      }
      .buttonStyle(PressScale())
      .foregroundStyle(Color.primary)
      .accessibilityLabel(title)
      .accessibilityValue(subtitle ?? "")
      .padding(.horizontal, 6)
    }
  }

#endif
