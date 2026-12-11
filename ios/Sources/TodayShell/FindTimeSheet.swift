#if os(iOS)
  import FeatureReminders
  import One
  import SwiftData
  import SwiftUI
  import TodayCore
  import TodayDesignSystem
  import TodayPlannerUI

  struct FindTimeRequest: Identifiable {
    let id = UUID()
    let day: Date
    let days: Int
    let selected: PersistentIdentifier?
  }

  /// All what-if choices live as long as this sheet. An editor save is a separate, explicit action.
  struct FindTimeSheet: View {
    let request: FindTimeRequest
    let session: PlannerSession
    @Environment(PlannerPresentation.self) private var presentation
    @Environment(\.dismiss) private var dismiss
    @Environment(\.askAbout) private var askAbout
    @Environment(\.scenePhase) private var phase
    @Query(sort: \OneEvent.start) private var events: [OneEvent]
    @Query(
      filter: #Predicate<OneTask> { !$0.isDone && $0.repeatRule == nil },
      sort: \OneTask.createdAt) private var tasks: [OneTask]
    @State private var external: [ExternalEvent] = []
    @State private var loaded: Read?
    @State private var days: Int
    @State private var first: PersistentIdentifier?
    @State private var estimates: [PersistentIdentifier: Int] = [:]
    @State private var editing: OneTask?
    @State private var startingTimer = false
    @State private var timerFailure: String?

    init(request: FindTimeRequest, session: PlannerSession) {
      self.request = request
      self.session = session
      _days = State(initialValue: request.days)
      _first = State(initialValue: request.selected)
    }

    private struct Read: Equatable {
      let interval: DateInterval
      let version: Int
      let ready: Bool
      let connected: Bool
      let active: Bool
    }

    var body: some View {
      NavigationStack {
        TimelineView(.everyMinute) { _ in
          let now = presentation.now
          if let range = TimePreview.range(
            from: request.day, days: days, now: now, calendar: presentation.calendar)
          {
            let read = Read(
              interval: range, version: session.calendar.version,
              ready: session.calendar.isReady, connected: session.calendar.isOn,
              active: phase == .active)
            List {
              Section {
                Picker("Look ahead", selection: $days) {
                  Text("1 day").tag(1)
                  Text("7 days").tag(7)
                  Text("30 days").tag(30)
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
              } footer: {
                Text(scope(range) + " · Preview only. Deadlines stay put.")
              }
              if loaded == read && read.ready {
                results(range: range, now: now)
              } else {
                ProgressView("Reading calendar…")
              }
            }
            .task(id: read) {
              guard read.active, read.ready else {
                loaded = nil
                return
              }
              let rows = await session.calendar.loadEvents(in: range, excluding: [])
              guard !Task.isCancelled, session.calendar.version == read.version else { return }
              external = rows
              loaded = read
            }
          }
        }
        .navigationTitle("Find Time")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
          if first != nil || !estimates.isEmpty {
            ToolbarItem(placement: .confirmationAction) {
              Button("Reset") {
                first = nil
                estimates = [:]
              }
            }
          }
        }
        .sheet(item: $editing) { task in
          TaskEditor(
            task: task, actions: session.actions, ledger: session.ledger,
            reminders: session.reminders, alarms: session.alarms, presentation: presentation
          )
          .onChange(of: task.durationMinutes) { _, _ in estimates[task.persistentModelID] = nil }
        }
        .overlay(alignment: .bottom) { UndoToastView() }
        .alert(
          "Couldn’t Start Timer",
          isPresented: Binding(
            get: { timerFailure != nil }, set: { if !$0 { timerFailure = nil } })
        ) {
          Button("OK", role: .cancel) {}
        } message: {
          Text(timerFailure ?? "")
        }
      }
      .accessibilityIdentifier("findTime.sheet")
    }

    private func scope(_ range: DateInterval) -> String {
      let start = session.ledger.dayLabel(range.start)
      return days == 1
        ? start : start + " – " + session.ledger.dayLabel(range.end.addingTimeInterval(-1))
    }

    private func clock(_ date: Date) -> String {
      date.plannerFormatted(date: .omitted, time: .shortened, runtime: presentation.runtime)
    }

    private func candidates(range: DateInterval, now: Date) -> [OneTask] {
      let cal = presentation.calendar
      let settled =
        cal.isDate(range.start, inSameDayAs: now)
        ? session.actions.focus.activeSettledIdentities(on: now, calendar: cal) : []
      return tasks.filter { task in
        guard !task.isDeleted, !task.isDone, task.repeatRule == nil else { return false }
        if task.persistentModelID != request.selected {
          guard let due = task.due, due >= range.start, due < range.end else { return false }
        }
        if !settled.isEmpty,
          let identity = session.actions.focus.identity(of: task, reminders: session.reminders),
          settled.contains(identity)
        {
          return false
        }
        return true
      }
    }

    @ViewBuilder
    private func results(range: DateInterval, now: Date) -> some View {
      let cal = presentation.calendar
      let reminders = candidates(range: range, now: now)
      let inputs = reminders.map { task in
        var value = task.timeEstimate(calendar: cal)
        if let trial = estimates[task.persistentModelID] { value.minutes = trial }
        return value
      }
      let entries = CalendarEntries.make(
        in: range, events: events, tasks: [], calendarService: session.calendar, now: now,
        calendar: cal, systemEvents: external)
      let busy = entries.filter(\.blocksTime).map { DateInterval(start: $0.start, end: $0.end) }
      let gaps = TimePreview.gaps(in: range, busy: busy, now: now, calendar: cal)
      let preview = TimePreview(
        reminders: inputs, gaps: gaps, range: range, now: now, calendar: cal,
        selected: reminders.firstIndex { $0.persistentModelID == request.selected },
        first: reminders.firstIndex { $0.persistentModelID == first })
      if let selected = request.selected,
        !reminders.contains(where: { $0.persistentModelID == selected })
      {
        Text("This reminder is no longer available for this preview.").foregroundStyle(.secondary)
      }
      if !preview.unplaced.isEmpty {
        Section("Needs a decision") {
          ForEach(preview.unplaced, id: \.index) { issue in
            row(reminders[issue.index], detail: explanation(issue))
          }
        }
      }
      if !preview.slots.isEmpty {
        Section("Suggested times") {
          ForEach(preview.slots, id: \.index) { slot in
            let span = clock(slot.interval.start) + "–" + clock(slot.interval.end)
            let day = days == 1 ? "" : session.ledger.dayLabel(slot.interval.start) + " · "
            row(
              reminders[slot.index], detail: day + span,
              nearNow: slot.interval.start.timeIntervalSince(now) < 60)
          }
        }
      }
      if !preview.unknown.isEmpty {
        Section {
          ForEach(preview.unknown, id: \.self) { index in row(reminders[index], detail: nil) }
        } header: {
          Text("Time needed")
        } footer: {
          Text("Tap a reminder to try a length here. To save an estimate, open its details.")
        }
      }
      Section {
        if reminders.isEmpty {
          Text("No one-off reminders due in this range.").foregroundStyle(.secondary)
        }
        DisclosureGroup("Calendar openings · " + DurationLabel.text(minutes: preview.freeMinutes)) {
          ForEach(gaps, id: \.start) { gap in
            LabeledContent(
              session.ledger.dayLabel(gap.start),
              value: clock(gap.start) + "–" + clock(gap.end)
            )
            .font(.subheadline.monospacedDigit())
          }
        }.disabled(gaps.isEmpty)
      } footer: {
        let source = session.calendar.isOn ? "Visible calendars" : "Local events only"
        Text(
          source
            + " · 8 AM–9 PM. Allow for travel, all-day plans and subscribed calendars. One-off reminders go in deadline order unless you choose Try first."
        )
      }
    }

    private func explanation(_ issue: TimePreview.Shortfall) -> String {
      let length = DurationLabel.text(minutes: issue.longestMinutes)
      switch issue.reason {
      case .elapsed: return "Deadline passed"
      case .noOpening:
        return issue.longestMinutes == 0 ? "No opening" : "Longest opening · " + length
      case .competingWork: return "Competes with other work · try first"
      }
    }

    private func row(_ task: OneTask, detail: String?, nearNow: Bool = false) -> some View {
      let id = task.persistentModelID
      let estimate = ReminderEstimate(minutes: task.durationMinutes)
      let minutes = estimates[id] ?? estimate.selection
      let due = task.due == nil ? "No date" : "Due " + session.ledger.timeLabel(task.due)
      let length = minutes.map { DurationLabel.text(minutes: $0) } ?? ""
      let suffix = minutes == nil ? "" : " · " + length + (estimates[id] == nil ? "" : " trial")
      return Menu {
        if nearNow, let minutes, let seconds = IntentTimer.seconds(minutes: minutes) {
          Button("Start " + length + " timer now", systemImage: "timer") {
            guard !startingTimer else { return }
            startingTimer = true
            Task { @MainActor in
              defer { startingTimer = false }
              // A neutral label keeps private titles off the Lock Screen and avoids replacing a Focus preset.
              if await session.timers.start(seconds: seconds, label: "Work session") != nil {
                dismiss()
              } else {
                timerFailure = session.timers.message ?? "Try again in a moment."
              }
            }
          }.disabled(startingTimer)
        }
        if minutes != nil {
          Button(first == id ? "Use deadline order" : "Try first") {
            first = first == id ? nil : id
          }
        }
        Menu("Try a length") {
          if estimates[id] != nil {
            Button("Use saved estimate") { estimates[id] = nil }
          }
          ForEach(estimate.choices, id: \.self) { value in
            Button(DurationLabel.text(minutes: value)) { estimates[id] = value }
          }
        }
        Button("Show Details", systemImage: "info.circle") {
          editing = task
        }
        if let askAbout {
          Button("Ask AI", systemImage: "sparkles") {
            let subject = AskSubject(task: task)
            dismiss()
            askAbout(subject)
          }
        }
      } label: {
        HStack {
          VStack(alignment: .leading, spacing: 3) {
            if let detail {
              Text(detail).font(.footnote.weight(.medium).monospacedDigit()).foregroundStyle(
                Color.accentColor)
            }
            Text(task.title).foregroundStyle(.primary).lineLimit(2)
            Text(due + suffix).font(.footnote).foregroundStyle(.secondary)
            if !task.listName.isEmpty {
              Text(task.listName).font(.caption).foregroundStyle(.secondary)
            }
          }
          Spacer(minLength: 4)
          if first == id {
            Image(systemName: "arrow.up.to.line").accessibilityLabel("First choice")
          }
          Image(systemName: "ellipsis").accessibilityHidden(true)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
      }
      .accessibilityHint("Try a different order or length, open the reminder, or ask AI.")
    }
  }
#endif
