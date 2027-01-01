#if os(iOS)
  import One
  import SwiftData
  import SwiftUI
  import TodayCore
  import TodayData
  import TodayDesignSystem
  import TodayPlatform

  /// Tracks the last persisted snapshots for a chat thread without triggering SwiftUI invalidations
  /// or decoding `thread.cards` JSON to detect changes.
  @MainActor
  final class AskPersistenceState {
    var savedMessages: [ChatMessage]?
    var savedSubject: AskSubject?
    var savedCards: [StoredCard]?
    var savedAgentData: Data?
    var pendingItems: [PersistentIdentifier] = []
    var needsSave = false

    func flush(_ context: ModelContext) {
      guard needsSave else { return }
      do {
        try context.save()
        needsSave = false
      } catch {
        // Keep the receipt dirty so the next persistence callback can retry.
      }
    }
  }

  /// Full-screen AI page, modeled on ChatGPT / Claude mobile. The shell builds it hidden ahead of time and reveals it.
  /// Conversation stays conversational; only requests to add items become capture previews.
  /// Explicit Send approves a clear one-off reminder; other changes keep their Add / Apply gate.
  package struct AskView: View {
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) var dismiss
    let isPresented: Bool
    let onClose: (() -> Void)?
    /// Opens the sidebar (past chats); no menu button when nil.
    let onMenu: (() -> Void)?
    @Environment(\.modelContext) var context
    @Environment(UndoToast.self) var toast: UndoToast?

    let calendarSync: any CalendarService
    let actions: PlannerActions
    let ledger: Ledger
    let activity: ActivityCenter
    let agentModel: AgentModel
    let presentation: PlannerPresentation
    var runtime: PlannerRuntime { presentation.runtime }
    let now: () -> Date
    /// The item this chat was opened about (its "Ask AI" menu row); nil for an ordinary chat.
    @State var subject: AskSubject?

    let onAdded: (Capture) -> Void
    /// Asks the presenter to show what this screen goes back to (`true`), underneath it, or to undo that
    /// when a back swipe is cancelled (`false`). Called before the screen closes, by the close button or a swipe.
    let onBack: (Bool) -> Void
    /// "Open" on an added event: closes this screen and shows that day in Today.
    let onOpenDay: (Date) -> Void

    /// The saved conversation this screen continues. nil = a new chat; the thread is created on the first user message.
    @State var thread: ChatThread?
    /// The chat's id from the first message on (the saved thread takes it), so Activity data events can point at it.
    @State var threadID: UUID
    /// When the last message was sent / the last card appeared: latency and dwell time for Activity data.
    @State var turnStart: Date
    @State var cardShownAt: Date?
    @State var messages: [ChatMessage]
    @State var composer: AskComposerState
    @State var persistence = AskPersistenceState()
    @State var hydratedThread: Bool
    let quickList: String?
    @State var followsTail = true
    @State var scrollPhase: ScrollPhase = .idle

    struct ConversationGeometry: Equatable {
      let nearEnd: Bool
      let offset: CGFloat
      let content: CGSize
      let viewport: CGSize
    }

    struct AnchorBatch: Identifiable {
      let id: UUID
      let hasEvent: Bool
    }

    var isUserScrolling: Bool {
      scrollPhase == .tracking || scrollPhase == .interacting || scrollPhase == .decelerating
    }

    var cardTransition: AnyTransition {
      reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity)
    }

    func followEnd(_ proxy: ScrollViewProxy, animated: Bool = true) {
      guard followsTail else { return }
      if animated, !reduceMotion {
        withAnimation(.default) {
          proxy.scrollTo(Self.endID, anchor: .bottom)
        }
      } else {
        proxy.scrollTo(Self.endID, anchor: .bottom)
      }
    }

    /// The preview cards of this conversation, each under the AI message that proposed it. They stay after Add / Cancel
    /// (Added, Dropped, Undone) and are saved with the conversation.
    @State var proposals: [CaptureProposal] = []
    /// Shell presents the typed editor above this Ask modal and calls the supplied handler on dismiss.
    let onOpenTask: (OneTask, @escaping () -> Void) -> Void
    let onOpenAlarm: (OneAlarm, @escaping () -> Void) -> Void

    static let endID = "chat-end"
    @State var cachedListNames: [String] = []
    @State var classifying = false
    @State var offlineThinking = false
    @State var thinking = false
    /// The agent side of this conversation; created on its first use.
    @State var agent: AskAgentSession?
    /// The Tidy card the agent prepared, so Apply/Cancel are recorded against its proposal.
    @State var agentTidyID: String?
    @State var captureTask: Task<Void, Never>?
    /// "Tidy overdue": a new date per overdue reminder, waiting for Apply.
    @State var tidy: [TidyRow] = []
    @State var voice: VoiceInput
    @State var change: PendingChange?
    @State var openSystemEvent = false
    @State var undoRow: UndoRow?
    /// What the last turn left open (a "which one?" with real items, or a "when?"), so the next message can answer it.
    @State var followup: Followup?
    @State var greeting: String?
    @State private var question: String?
    @State var revealed = false
    let greetingDay: @MainActor () -> ButlerGreeting.Day
    let offlineAgenda: @MainActor () -> OfflineAgenda

    package init(
      thread: ChatThread? = nil, subject: AskSubject? = nil, kind: AskQuickKind? = nil,
      listName: String? = nil, isPresented: Bool = true,
      onClose: (() -> Void)? = nil,
      onMenu: (() -> Void)? = nil, calendar: any CalendarService, now: @escaping () -> Date,
      actions: PlannerActions, ledger: Ledger, activity: ActivityCenter,
      agentModel: AgentModel, voice: VoiceInput,
      presentation: PlannerPresentation,
      greetingDay: @escaping @MainActor () -> ButlerGreeting.Day,
      offlineAgenda: @escaping @MainActor () -> OfflineAgenda,
      onBack: @escaping (Bool) -> Void, onAdded: @escaping (Capture) -> Void,
      onOpenDay: @escaping (Date) -> Void,
      onOpenTask: @escaping (OneTask, @escaping () -> Void) -> Void,
      onOpenAlarm: @escaping (OneAlarm, @escaping () -> Void) -> Void
    ) {
      _subject = State(initialValue: subject)
      let initialQuick = kind.map {
        AskQuickDraft(
          kind: $0, now: now(), calendar: presentation.calendar,
          eventMinutes: Preferences.newEventMinutes(presentation.defaults))
      }
      _composer = State(initialValue: AskComposerState(quick: initialQuick))
      quickList = listName
      self.isPresented = isPresented
      self.onClose = onClose
      self.onMenu = onMenu
      self.calendarSync = calendar
      self.now = now
      self.actions = actions
      self.ledger = ledger
      self.activity = activity
      self.agentModel = agentModel
      self.presentation = presentation
      self.greetingDay = greetingDay
      self.offlineAgenda = offlineAgenda
      _voice = State(initialValue: voice)
      _turnStart = State(initialValue: now())
      self.onOpenTask = onOpenTask
      self.onOpenAlarm = onOpenAlarm
      self.onAdded = onAdded
      self.onBack = onBack
      self.onOpenDay = onOpenDay
      _thread = State(initialValue: thread)
      _threadID = State(initialValue: thread?.id ?? UUID())
      _messages = State(initialValue: [])
      _proposals = State(initialValue: [])
      _hydratedThread = State(initialValue: thread == nil)
    }

    package var body: some View {
      VStack(spacing: 0) {
        // The header and editor exist only on screen: hidden pages must not leave controls in the accessibility tree.
        if isPresented { panelHeader }
        conversation
          .safeAreaInset(edge: .bottom) { inputArea }
          .onAppear { hydrateThreadIfNeeded() }
          .task {
            hydrateThreadIfNeeded()
            if isPresented {
              // A reopened conversation starts at its end with the keyboard down; a new chat is
              // ready to type (built hidden, it takes focus in the same update that reveals it).
              if messages.isEmpty { composer.focused = true }
              reveal()
              refreshCardTitles()
              refreshListNames()
            }
            #if DEBUG
              registerEvalProbe()
            #endif
          }
          .onChange(of: scenePhase) { _, phase in
            // The permission prompt itself temporarily makes the scene inactive.
            if isPresented,
              phase == .background || (phase == .inactive && voice.state == .listening)
            {
              if voice.hasLiveTranscript {
                voice.finish(andSend: false)
              } else {
                voice.stop()
              }
            }
          }
          .onChange(of: isPresented) { _, presented in
            if PerformanceTrace.enabled {
              PerformanceTrace.shared.mark(presented ? "chat.shown" : "chat.hidden")
            }
            if !presented {
              cancelTurn()
              composer.focused = false
              voice.stop()
              greeting = nil
              question = nil
              revealed = false
              return
            }
            hydrateThreadIfNeeded()
            composer.focused = messages.isEmpty || !composer.draft.isEmpty
            reveal()
            refreshCardTitles()
            refreshListNames()
          }
          .onDisappear {
            cancelTurn()
            voice.stop()
            closeOpenCards("ignored")
          }
      }
      .environment(actions)
      .environment(presentation)
      .defaultAppStorage(presentation.defaults)
      .background(Color(.systemBackground))
      .accessibilityAction(.escape) { close() }
    }

    /// Hydrates a saved thread's messages, cards and subject once on first mount instead of
    /// decoding JSON on every parent body evaluation of `AskView.init`.
    func hydrateThreadIfNeeded() {
      guard !hydratedThread else { return }
      hydratedThread = true
      guard let thread else { return }
      if let savedSubject = thread.subject { subject = savedSubject }
      let decodedMessages = thread.messages
      if !decodedMessages.isEmpty { messages = decodedMessages }
      let decodedCards = thread.cards
      if !decodedCards.isEmpty { proposals = decodedCards.map(CaptureProposal.init) }
      persistence.savedMessages = decodedMessages
      persistence.savedSubject = subject
      persistence.savedCards = decodedCards
      persistence.savedAgentData = thread.agentItemsData
    }

    /// Menu (past chats) on the left, Close back to the page on the right, like ChatGPT's top bar.
    var panelHeader: some View {
      HStack(spacing: 8) {
        if let onMenu {
          CircleButton(
            systemImage: "line.3.horizontal", label: "Show chats",
            size: ButtonConfiguration.minimumHitSize
          ) {
            composer.focused = false
            voice.stop()
            onMenu()
          }
          .accessibilityIdentifier("chat.menu")
        } else {
          Color.clear.frame(width: 44, height: 44).accessibilityHidden(true)
        }
        Spacer(minLength: 0)
        Text("AI").font(.headline)
        Spacer(minLength: 0)
        CircleButton(systemImage: "xmark", label: "Close", size: ButtonConfiguration.minimumHitSize)
        {
          close()
        }
        .accessibilityIdentifier("chat.close")
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 8)
      .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    var conversation: some View {
      let batchesByAnchor = Self.groupProposalBatches(proposals)
      let localReceipt =
        messages.last.map {
          $0.role == .ai && proposals.last?.anchor == $0.id
        } ?? false
      let changesByAnchor = Self.groupAgentChanges(agent?.changes ?? [])
      let hasEventProposal = proposals.contains { $0.capture.kind == .event }
      let writableCalendars: [EventCalendarOption] =
        hasEventProposal
        ? calendarSync.calendars().filter(\.allowsContentModifications).map {
          EventCalendarOption(id: $0.id, title: $0.title, color: $0.color)
        }
        : []
      let initiallyEmpty = messages.isEmpty && (thread?.messagesData.isEmpty ?? true)
      return ScrollViewReader { proxy in
        ScrollView {
          if !hydratedThread {
            Color.clear
          } else if messages.isEmpty {
            emptyState
          } else {
            LazyVStack(alignment: .leading, spacing: 16) {
              if let subject { subjectCard(subject) }
              ForEach(messages) { message in
                // Give the lazy stack one stable row per message, including its cards.
                VStack(alignment: .leading, spacing: 16) {
                  MessageView(message: message)
                    #if DEBUG
                      .onAppear {
                        if message.role == .ai, message.id == messages.last?.id {
                          AskEvalProbe.current?.replyAppeared()
                        }
                      }
                    #endif
                  if let batches = batchesByAnchor[message.id] {
                    cards(for: batches, calendars: writableCalendars)
                  }
                  if let changes = changesByAnchor[message.id] {
                    agentChanges(changes)
                  }
                }
              }
              if thinking || offlineThinking {
                ProgressView()
                  .controlSize(.small)
                  .accessibilityLabel("Waiting for a response")
              }
              Color.clear.frame(height: 1).id(Self.endID)
            }
            .padding(20)
          }
        }
        .performanceDestination("ai")
        .scrollDismissesKeyboard(.interactively)
        .defaultScrollAnchor(initiallyEmpty ? .top : .bottom, for: .initialOffset)
        .onScrollPhaseChange { previous, phase in
          scrollPhase = phase
          if phase == .idle,
            previous == .tracking || previous == .interacting || previous == .decelerating
          {
            followEnd(proxy)
          }
        }
        .onScrollGeometryChange(for: ConversationGeometry.self) { geometry in
          ConversationGeometry(
            nearEnd: geometry.contentSize.height - geometry.contentOffset.y
              - geometry.containerSize.height <= 64,
            offset: geometry.contentOffset.y,
            content: geometry.contentSize, viewport: geometry.containerSize)
        } action: { before, after in
          // Only a real pan changes reading intent. Programmatic follow animations cannot turn it off.
          if isUserScrolling, before.content == after.content, before.viewport == after.viewport,
            before.offset != after.offset
          {
            if after.nearEnd {
              followsTail = true
            } else if after.offset < before.offset {
              followsTail = false
            }
          }
          if !isUserScrolling, after.content.height > after.viewport.height,
            before.content != after.content || before.viewport != after.viewport
          {
            let viewportResized = before.viewport != after.viewport
            followEnd(proxy, animated: !viewportResized && !localReceipt)
          }
        }
        // Follow once when the new content has a size, including a simultaneous reply and cards.
        .onChange(of: messages) { persist() }
        .onChange(of: proposals) { persistCards() }

      }
    }

    static func groupProposalBatches(_ proposals: [CaptureProposal]) -> [UUID: [AnchorBatch]] {
      guard !proposals.isEmpty else { return [:] }
      var result: [UUID: [AnchorBatch]] = [:]
      for proposal in proposals {
        guard let anchor = proposal.anchor else { continue }
        let isEvent = proposal.capture.kind == .event
        if let existingIndex = result[anchor]?.firstIndex(where: { $0.id == proposal.batch }) {
          if isEvent {
            result[anchor]?[existingIndex] = AnchorBatch(id: proposal.batch, hasEvent: true)
          }
        } else {
          result[anchor, default: []].append(AnchorBatch(id: proposal.batch, hasEvent: isEvent))
        }
      }
      return result
    }

    static func groupAgentChanges(_ changes: [AskAgentSession.Change])
      -> [UUID: [AskAgentSession.Change]]
    {
      guard !changes.isEmpty else { return [:] }
      return Dictionary(grouping: changes, by: \.anchor)
    }

    // MARK: Going back

    func cancelTurn() {
      captureTask?.cancel()
      captureTask = nil
      classifying = false
      offlineThinking = false
      thinking = false
    }

    /// Closes the screen and returns to where it was opened from (the sidebar, when opened there).
    func close() {
      cancelTurn()
      composer.focused = false
      voice.stop()
      onBack(true)
      if let onClose { onClose() } else { dismiss() }
    }

    /// Saves the conversation as it grows: the thread is created with the first user message and updated after
    /// every later message (AI replies included). Only text is kept.
    func persist(save: Bool = true) {
      guard let first = messages.first(where: { $0.role == .user }) else { return }
      if let thread {
        var dirty = false
        if persistence.savedMessages != messages {
          thread.messages = messages
          persistence.savedMessages = messages
          dirty = true
        }
        if persistence.savedSubject != subject {
          thread.subject = subject
          persistence.savedSubject = subject
          dirty = true
        }
        if dirty {
          thread.updatedAt = now()
          // Continuing an archived conversation brings it back to the main list.
          thread.archived = false
          persistence.needsSave = true
        }
      } else {
        let stamp = now()
        let created = ChatThread(
          title: ConversationHistory.title(from: first.text), messages: messages, createdAt: stamp,
          updatedAt: stamp, id: threadID)
        created.subject = subject
        context.insert(created)
        thread = created
        persistence.savedMessages = messages
        persistence.savedSubject = subject
        persistence.savedCards = []
        persistence.savedAgentData = Data()
        persistence.needsSave = true
      }
      if save { persistence.flush(context) }
    }

    var emptyState: some View {
      VStack(alignment: .leading, spacing: 24) {
        if let subject {
          Text("What about this?")
            .font(.title2.weight(.medium))
          subjectCard(subject)
        } else if let greeting {
          TimelineView(.everyMinute) { tick in
            Text(greeting)
              .font(.title3.weight(.medium))
              .monospacedDigit()
              .lineSpacing(4)
              .frame(maxWidth: .infinity, alignment: .leading)
              .accessibilityIdentifier("ask.greeting")
              .onChange(of: tick.date) { _, _ in
                if isPresented && scenePhase == .active { updateGreeting() }
              }
          }
          .onChange(of: scenePhase) { _, phase in
            if isPresented && phase == .active { updateGreeting() }
          }
          .onChange(of: calendarSync.isReady) { _, _ in
            if isPresented && scenePhase == .active { updateGreeting() }
          }
          .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 8)))
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, 20)
      .padding(.top, 20)
    }

    var inputArea: some View {
      VStack(spacing: 8) {
        if !tidy.isEmpty {
          TidyCard(
            rows: $tidy, onApply: applyTidy,
            onCancel: {
              recordCard(resolved: "tidy", "cancelled", items: tidy.count)
              if let id = agentTidyID { agent?.tools.mark(id, .dropped) }
              agentTidyID = nil
              tidy = []
            }
          )
          .transition(cardTransition)
        }
        if let undo = undoRow {
          HStack(spacing: 12) {
            Text(undo.label).font(.subheadline).lineLimit(2)
            Spacer(minLength: 8)
            Button("Undo") {
              undo.action()
              undoRow = nil
            }
            .font(.subheadline.weight(.semibold))
            .accessibilityIdentifier("ask-undo")
          }
          .padding(.horizontal, 16)
          .padding(.vertical, 12)
          .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
          .transition(cardTransition)
        }
        if openSystemEvent, let subject, let identifier = subject.itemRef,
          let start = subject.start, let native = calendarSync as? any NativeCalendarService
        {
          Button("Open in Calendar") {
            native.edit(
              identifier: identifier, start: start, end: nil, onComplete: nil)
          }
          .buttonStyle(.bordered)
          .accessibilityIdentifier("ask-open-system-event")
        }
        if let change {
          ChangeCard(
            change: change, onApply: { apply(change) },
            onCancel: {
              recordCard(resolved: "change", "cancelled")
              self.change = nil
            }
          )
          .transition(cardTransition)
        }
        AskInputSection(
          composer: composer,
          voice: voice,
          isPresented: isPresented,
          revealed: revealed,
          hasSubject: subject != nil,
          question: messages.isEmpty ? question : nil,
          runtime: runtime,
          defaults: presentation.defaults,
          now: now,
          timeLabel: { ledger.timeLabel($0, none: "No date") },
          onSend: { send($0) },
          onOpenTask: { onOpenTask($0, refreshCardTitles) },
          onOpenEvent: { onOpenDay($0.start) },
          voiceContextPhrases: { currentVoiceContextPhrases() }
        )
      }
      .padding(.horizontal, 12)
      .padding(.bottom, 6)
      .background(Color(.systemBackground))
      .animation(reduceMotion ? nil : .snappy, value: change)
      .animation(reduceMotion ? nil : .snappy, value: followup)
      .animation(reduceMotion ? nil : .snappy, value: undoRow?.id)
    }

    /// The item this chat is about: what "it" means in the next message.
    func subjectCard(_ subject: AskSubject) -> some View {
      let symbol =
        switch subject.kind {
        case .event: "calendar"
        case .reminder: "checklist"
        case .alarm: "alarm"
        }
      return HStack(spacing: 12) {
        Image(systemName: symbol).foregroundStyle(.secondary)
        VStack(alignment: .leading, spacing: 2) {
          Text(subject.title).font(.body.weight(.medium)).lineLimit(2)
          Text(subject.whenLabel(calendar: runtime.calendar))
            .font(.subheadline).foregroundStyle(.secondary)
        }
        Spacer(minLength: 0)
        Button {
          self.subject = nil
          thread?.subject = nil
          persistence.savedSubject = nil
          try? context.save()
        } label: {
          Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
        }
        .accessibilityLabel("Remove item context")
        .accessibilityIdentifier("ask-subject-remove")
      }
      .padding(14)
      .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("ask-subject")
    }

    var revealAnimation: Animation {
      reduceMotion ? .easeOut(duration: 0.3) : .spring(duration: 0.4, bounce: 0.15)
    }

    func reveal() {
      Task { @MainActor in
        guard isPresented else { return }
        voice.prewarm()
        withAnimation(revealAnimation) {
          updateGreeting()
          revealed = true
        }
      }
    }

    private func currentVoiceContextPhrases() -> [String] {
      var titles: [String] = []
      if let subjectTitle = subject?.title {
        titles.append(subjectTitle)
      }
      var taskFetch = FetchDescriptor<OneTask>(
        predicate: #Predicate { !$0.isDone },
        sortBy: [SortDescriptor(\.due)]
      )
      taskFetch.fetchLimit = 24
      if let tasks = try? context.fetch(taskFetch) {
        titles.append(contentsOf: tasks.map(\.title))
      }
      let todayStart = runtime.calendar.startOfDay(for: now())
      var eventFetch = FetchDescriptor<OneEvent>(
        predicate: #Predicate { $0.start >= todayStart },
        sortBy: [SortDescriptor(\.start)]
      )
      eventFetch.fetchLimit = 24
      if let events = try? context.fetch(eventFetch) {
        titles.append(contentsOf: events.map(\.title))
      }
      var alarmFetch = FetchDescriptor<OneAlarm>(predicate: #Predicate { $0.isOn })
      alarmFetch.fetchLimit = 12
      if let alarms = try? context.fetch(alarmFetch) {
        titles.append(contentsOf: alarms.map(\.label))
      }
      return VoiceContextPhrases.extract(from: titles)
    }

    private func updateGreeting() {
      guard messages.isEmpty, subject == nil else { return }
      let day = greetingDay()
      let date = now()
      let calendar = presentation.calendar
      greeting = ButlerGreeting.text(
        day, now: date, calendar: calendar, locale: presentation.locale)
      question =
        agentModel.isAvailable()
        ? ButlerGreeting.question(day, now: date, calendar: calendar) : nil
    }

    func reply(_ text: String) -> ChatMessage {
      ChatMessage(role: .ai, text: text, timestamp: now())
    }

    func send(_ raw: String) {
      let typed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      if let quick = composer.quick {
        guard quick.canSend(typed) else { return }
        sendQuick(quick, typed: typed)
        return
      }
      guard !typed.isEmpty else { return }
      followsTail = true
      composer.draft = ""
      cancelTurn()
      let sentAt = now()
      let user = ChatMessage(role: .user, text: typed, timestamp: sentAt)
      messages.append(user)
      turnStart = sentAt
      openSystemEvent = false
      beginTurn(typed, sentAt: sentAt, anchor: user.id)
    }

    /// A follow-up may address an existing card. A classifier cannot promote it to a new item.
    /// Signed-out and older clients can also use the complete local reminder grammar here.
    func handleLocalTurn(
      _ text: String, sentAt: Date, followupOnly: Bool = false, offline: Bool = false
    ) -> Bool {
      if routeAttachedEdit(text) {
        recordTurn("edit", text)
        return true
      }
      if let last = proposals.last, last.agentID == nil, last.batchSize > 1,
        last.anchor == messages.dropLast().last?.id, !hasLocalTimeContext, change == nil,
        SavedReminderRefinement.isRequest(text)
          || FastLane.isOnlyWhen(
            text, now: sentAt, calendar: runtime.calendar)
          || CaptureConversation.isOneOffAnswer(text)
      {
        recordTurn("clarify", text)
        messages.append(reply("Which reminder should change? Open its card to edit it."))
        return true
      }
      if pending == nil, SavedReminderRefinement.isRequest(text) {
        recordTurn("edit", text)
        guard let receipt = proposals.last, receipt.status == .added,
          let ref = receipt.itemRef,
          case .task(let task)? = CaptureUndo.resolve(ref, in: context),
          !task.isDone, let due = task.due, !task.ringsAsAlarm
        else {
          messages.append(
            reply("Which saved reminder should repeat every day? Open it to edit its repeat rule."))
          return true
        }
        var capture = receipt.capture
        capture.title = task.title
        capture.day = runtime.calendar.startOfDay(for: due)
        capture.hasDay = true
        capture.hour = runtime.calendar.component(.hour, from: due)
        capture.minute = runtime.calendar.component(.minute, from: due)
        capture.repeatRule = task.repeatRule
        guard
          let refined = SavedReminderRefinement.preview(
            capture, text: text, now: now(), calendar: runtime.calendar)
        else {
          messages.append(
            reply(
              "Should this reminder repeat every day at its current time? Please open it to confirm the repeat rule."
            ))
          return true
        }
        clearPreviews()
        var card = PendingChange(
          subject: .task(task), delete: false, title: task.title,
          oldText: plannerDayLabel(due, runtime: runtime),
          newStart: refined.taskTiming(calendar: runtime.calendar).due,
          notes: ["Repeat every day."], attendees: 0)
        card.newRepeatRule = refined.repeatRule
        card.expectedTask = Ledger.snapshot(of: task)
        present(card)
        return true
      }
      let route = PiAgent.plan(
        text,
        context: ConversationContext(
          turns: messages.dropLast().map {
            .init(isUser: $0.role == .user, text: $0.text, timestamp: $0.timestamp)
          }),
        pending: pending,
        savedDraft: proposals.last.map { $0.status != .open || $0.batchSize > 1 } ?? false,
        agentHasOpenCards: agent?.hasOpenCards == true
          || proposals.contains { $0.agentID != nil && $0.status == .open },
        hasLocalTimeContext: hasLocalTimeContext,
        agentAvailable: !offline && agentModel.isAvailable(),
        editItems: { editItems() },
        now: sentAt, calendar: runtime.calendar)
      let decision = route.decision
      if let answer = route.previewAnswer, answerOpenPreview(answer) {
        recordTurn("answer", text)
        return true
      }
      guard !route.useAgent else { return false }
      switch decision {
      case .clarifyCorrection:
        recordTurn("clarify", text)
        messages.append(
          reply(
            text.range(of: #"\p{Han}"#, options: .regularExpression) != nil
              ? "请重新说一次要提醒的事项、日期和时间，避免用错日期。还没有添加任何事项。"
              : "Please restate the item, date and time so I use the corrected date. Nothing has been added."
          ))
        return true
      case .directReminder(let capture):
        guard !followupOnly else { return false }
        captureLocally([capture], typed: text)
        return true
      case .reminders(let items):
        guard !followupOnly else { return false }
        captureLocally(items, typed: text)
        return true
      case .continuation(let resolved):
        recordTurn("answer", text)
        let chinese = AgentReply.isChinese(text)
        // A continuation never duplicates a previously decided card, including after reopening
        // the chat. Undo/Cancel require a deliberate Add again or a new request.
        if let existing = proposals.last(where: { FastLane.sameOneOff($0.capture, resolved) }),
          existing.status != .open
        {
          messages.append(
            reply(
              existing.status == .added
                ? (chinese ? "已经添加过了，可在卡片上打开或撤销。" : "Already added. Use Open or Undo on its card.")
                : (chinese ? "需要的话在卡片上重新添加。" : "Use the card to add it again.")))
          return true
        }
        if pending != nil {
          pending = resolved
          commitPending(chinese: chinese, save: false)
        } else {
          clearPreviews()
          show([resolved], chinese: chinese, save: false)
        }
        recordFastLaneReceipt(typed: text, save: true)
        return true
      case .notFastLane: return false
      }
    }

    func captureLocally(_ items: [Capture], typed: String) {
      recordTurn("capture", typed)
      clearPreviews()
      show(items, chinese: AgentReply.isChinese(typed), save: false)
      recordFastLaneReceipt(typed: typed)
    }

    /// A preview of FastLane's own is open (or the last turn asked for an alarm's time).
    var hasLocalTimeContext: Bool {
      followup == .alarmTime || pending != nil || (change != nil && change?.delete == false)
    }

    /// Reads `text` as an answer to FastLane's own open preview or change card. False: something new.
    func answerOpenPreview(_ text: String) -> Bool {
      let now = now()
      let cal = runtime.calendar
      if followup == .alarmTime, let capture = pending,
        case .updated(let c) = FastLane.refine(
          capture, with: "alarm " + text, now: now, calendar: cal)
      {
        followup = nil
        pending = c
        commitPending(chinese: AgentReply.isChinese(text))
        return true
      }
      if pending != nil || change != nil,
        FastLane.refine(
          Capture(title: "_", day: now, hasDay: false), with: text, now: now, calendar: cal)
          == .dismissed
      {
        clearPreviews()
        messages.append(reply("OK, dropped it."))
        return true
      }
      if let capture = pending {
        switch FastLane.refine(capture, with: text, now: now, calendar: cal) {
        case .updated(let c):
          pending = c
          commitPending(chinese: AgentReply.isChinese(text))
          return true
        case .needsTime:
          followup = .alarmTime
          messages.append(reply("What time should it ring?"))
          return true
        case .dismissed, .notARefinement:
          break
        }
      }
      if let current = change, !current.delete,
        FastLane.isOnlyWhen(text, now: now, calendar: cal),
        let new = FastLane.answerTime(text, keeping: current.newStart, now: now, calendar: cal)
      {
        var updated = current
        updated.newStart = new
        change = updated
        messages.append(reply("Updated. It still applies only when you tap Apply."))
        return true
      }
      return false
    }

    /// FastLane's own open draft was completed by an answer: add it now, with Undo.
    func commitPending(chinese: Bool, save: Bool = true) {
      guard let index = pendingIndex else { return }
      let text = applyOpenProposals([proposals[index].id], chinese: chinese, save: false)
      if !text.isEmpty {
        messages.append(reply(text))
        persist(save: false)
      }
      persistCards(save: save)
    }

    /// Moving on drops pending cards in place, recording their resolution without removing chat history.
    func clearPreviews() {
      closeOpenCards("ignored")
      dropOpenCards()
      agent?.dropOpenChanges()
      if let id = agentTidyID, !tidy.isEmpty { agent?.tools.mark(id, .dropped) }
      agentTidyID = nil
      change = nil
      tidy = []
      undoRow = nil
      followup = nil
    }

    /// A short answer can only address an unambiguous single local card.
    var pendingIndex: Int? {
      guard let index = proposals.lastIndex(where: { $0.agentID == nil }),
        proposals[index].batchSize == 1, proposals[index].status == .open
      else { return nil }
      return index
    }

    var pending: Capture? {
      get { pendingIndex.map { proposals[$0].capture } }
      nonmutating set {
        guard let newValue else {
          dropOpenCards()
          return
        }
        if let i = pendingIndex {
          guard proposals[i].pendingExternalID == nil else { return }
          proposals[i].capture = newValue
        }
      }
    }

    // MARK: Multi-turn

    /// What the last turn left open: "what time should the alarm ring?" for FastLane's own preview.
    enum Followup: Equatable {
      case alarmTime
    }

  }
  #if DEBUG
    // MARK: Evaluation probe (AskEvalProbe; docs/qa/agent-p3-eval-20261101.md)

    extension AskView {
      fileprivate func registerEvalProbe() {
        guard let probe = AskEvalProbe.current else { return }
        probe.send = { send($0) }
        probe.close = { close() }
        probe.responseTask = { captureTask }
        probe.add = { add($0) }
        probe.addAll = { addAll(in: $0) }
        probe.undo = { undo($0) }
        probe.snapshot = { evalSnapshot() }
        probe.applyChange = {
          if let agent, let open = agent.changes.last(where: { $0.status == .open }) {
            await agent.apply(open.id)
          }
        }
      }

      /// What the chat shows: replies, capture cards (incl. FastLane receipts) and agent change cards.
      fileprivate func evalSnapshot() -> JSONValue {
        let cal = runtime.calendar
        let shown: [JSONValue] = proposals.map { p in
          var o = AskEvalProbe.capture(p.capture, calendar: cal)
          o["id"] = .string(p.id.uuidString)
          o["status"] = .string(p.status.rawValue)
          o["batch"] = .string(p.batch.uuidString)
          o["agent"] = .bool(p.agentID != nil)
          if let ref = p.itemRef { o["item"] = .string(Ledger.comparisonKey(ref)) }
          return .object(o)
        }
        return [
          "thinking": .bool(thinking || classifying || offlineThinking),
          "messages": .array(
            messages.map {
              ["role": .string($0.role == .user ? "user" : "ai"), "text": .string($0.text)]
            }),
          "proposals": .array(shown),
          "agent_changes": .array(
            (agent?.changes ?? []).map { AskEvalProbe.agentChange($0, calendar: cal) }),
          "tidy": .number(Double(tidy.count)),
          "draft": .string(composer.draft),
        ]
      }
    }
  #endif
#endif
