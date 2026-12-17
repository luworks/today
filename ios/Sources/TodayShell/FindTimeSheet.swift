#if os(iOS)
  import FeatureReminders
  import One
  import SwiftData
  import SwiftUI
  import TodayCore
  import TodayData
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
    let workTimers: [UUID: PersistentIdentifier]
    let onStart: (UUID, PersistentIdentifier) -> Void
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
    @State private var selecting = false
    @State private var selected: PersistentIdentifier?
    @State private var first: PersistentIdentifier?
    @State private var estimates: [PersistentIdentifier: Int] = [:]
    @State private var editing: OneTask?
    @State private var pause: WorkPause?
    @State private var startingTimer = false
    @State private var timerFailure: String?

    init(
      request: FindTimeRequest, session: PlannerSession, workTimers: [UUID: PersistentIdentifier],
      onStart: @escaping (UUID, PersistentIdentifier) -> Void
    ) {
      self.onStart = onStart
      self.workTimers = workTimers
      self.request = request
      self.session = session
      _days = State(initialValue: request.days)
      _selected = State(initialValue: request.selected)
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
                .onChange(of: days) { _, value in
                  if value == 1, pause?.minutes == nil { pause = nil }
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
              } footer: {
                Text(scope(range) + " · Preview only. Deadlines stay put.")
              }
              if read.connected && !session.calendar.hasAccess {
                Text("Calendar access is unavailable. Check access before finding time.")
              } else if loaded == read && read.ready {
                results(range: range, now: now)
              } else {
                ProgressView("Reading calendar…")
              }
            }
            .onChange(of: now) { _, value in
              if let pause, pause.until <= value { self.pause = nil }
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
          if selected != nil || first != nil || !estimates.isEmpty || pause != nil {
            ToolbarItem(placement: .confirmationAction) {
              Button("Reset") {
                pause = nil
                selected = nil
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

    private func candidates(range: DateInterval, now: Date, extras: Bool = false) -> [OneTask] {
      let cal = presentation.calendar
      let todayStart = cal.startOfDay(for: now)
      let settledToday =
        cal.isDate(range.start, inSameDayAs: now)
        ? session.actions.focus.activeSettledIdentities(on: now, calendar: cal) : []
      let hasSettledRecords =
        !settledToday.isEmpty || session.actions.focus.records.contains { $0.state == .settled }
      var settledByDay: [Date: Set<FocusIdentity>] = [:]
      func isSettled(_ identity: FocusIdentity, on due: Date?) -> Bool {
        if settledToday.contains(identity) { return true }
        guard let due, SettleGate.applies(to: due, now: now, calendar: cal) else { return false }
        let dueDay = cal.startOfDay(for: due)
        guard dueDay > todayStart else { return false }
        if let cached = settledByDay[dueDay] { return cached.contains(identity) }
        let ids = session.actions.focus.activeSettledIdentities(on: dueDay, calendar: cal)
        settledByDay[dueDay] = ids
        return ids.contains(identity)
      }
      return tasks.filter { task in
        guard !task.isDeleted, !task.isDone, task.repeatRule == nil else { return false }
        if extras {
          if let due = task.due, due < range.end { return false }
        } else if task.persistentModelID != selected {
          guard let due = task.due, due >= range.start, due < range.end else { return false }
        }
        if hasSettledRecords,
          let identity = session.actions.focus.identity(of: task, reminders: session.reminders),
          isSettled(identity, on: task.due)
        {
          return false
        }
        return true
      }
    }

    @ViewBuilder
    private func results(range: DateInterval, now: Date) -> some View {
      let cal = presentation.calendar
      let work = WorkClock(
        timers: session.timers.timers, ringing: session.timers.ringing,
        links: workTimers, now: now)
      let currentDay = cal.isDate(range.start, inSameDayAs: now)
      let reminders = candidates(range: range, now: now).filter {
        !currentDay || !work.running.contains($0.persistentModelID)
      }
      let inputs = reminders.map { task in
        var value = task.timeEstimate(calendar: cal)
        if let trial = estimates[task.persistentModelID] { value.minutes = trial }
        return value
      }
      let entries = CalendarEntries.make(
        in: range, events: events, tasks: [], calendarService: session.calendar, now: now,
        calendar: cal, systemEvents: external)
      let busy = entries.filter(\.blocksTime).map { DateInterval(start: $0.start, end: $0.end) }
      let gaps = TimePreview.gaps(
        in: range, busy: work.includingWork(in: busy), now: now, calendar: cal)
      let choice = reminders.firstIndex { $0.persistentModelID == selected }
      let extra = choice.flatMap { index -> Int? in
        if let due = reminders[index].due, due >= range.start, due < range.end { return nil }
        return index
      }
      let trial = TimeTrial(
        reminders: inputs, gaps: gaps, range: range, now: now, calendar: cal,
        selected: choice,
        first: reminders.firstIndex { $0.persistentModelID == first }, pause: pause)
      let preview = trial.plan
      let suggestion = { (slot: TimePreview.Slot) in
        let span = clock(slot.interval.start) + "–" + clock(slot.interval.end)
        let previous = trial.delayed[slot.index].map { moment($0) }
        let change =
          trial.gained.contains(slot.index)
          ? "Now fits" : previous.map { "Instead of " + $0 }
        let latest = preview.startBy[slot.index].map { start in
          start > slot.interval.start
            ? "Last start in this order · " + moment(start) : "No spare time in this order"
        }
        let day = days == 1 ? "" : session.ledger.dayLabel(slot.interval.start) + " · "
        return row(
          reminders[slot.index], detail: day + span,
          change: change ?? latest,
          paused: work.paused[reminders[slot.index].persistentModelID],
          nearNow: work.occupied == nil && slot.interval.start.timeIntervalSince(now) < 60
            && !busy.contains { $0.start < slot.interval.start && $0.end > now })
      }
      if currentDay, let occupied = work.occupied {
        if let conflict = work.conflict(in: busy) {
          Label(
            conflict <= now
              ? "Work timer overlaps a calendar event"
              : "Work timer runs past the event at " + clock(conflict),
            systemImage: "exclamationmark.circle"
          )
          .font(.subheadline)
        } else {
          Label(
            "Work timer until " + clock(occupied.end) + " · Time set aside", systemImage: "timer"
          )
          .font(.subheadline)
        }
      }
      if let opening = gaps.first {
        experiment(opening: opening, trial: trial, reminders: reminders, now: now)
      } else {
        Text("No calendar openings between 8 AM and 9 PM.").foregroundStyle(.secondary)
      }
      if let extra {
        let task = reminders[extra]
        Section("Trying in this preview") {
          if preview.unknown.contains(extra) {
            row(task, detail: "How long would it take?")
          } else {
            if let slot = preview.slots.first(where: { $0.index == extra }) {
              LabeledContent(task.title, value: moment(slot.interval.start))
            } else {
              Label(task.title + " · No slot", systemImage: "exclamationmark.circle")
            }
          }
          Button("Remove from preview", systemImage: "minus.circle") { removeChoice() }
        }
      } else if tasks.contains(where: { task in
        !task.isDeleted && (task.due == nil || (task.due ?? .distantPast) >= range.end)
          && (!currentDay || !work.running.contains(task.persistentModelID))
      }) {
        Button("Try another reminder", systemImage: "plus.circle") { selecting = true }
          .accessibilityHint("Preview an undated or later reminder from any list.")
          .sheet(isPresented: $selecting) {
            let options = candidates(range: range, now: now, extras: true).filter {
              !currentDay || !work.running.contains($0.persistentModelID)
            }
            TrialPicker(tasks: options, due: { session.ledger.timeLabel($0) }) { id in
              selected = id
              first = id
              selecting = false
            }
          }
      }
      if let selected, !(currentDay && work.running.contains(selected)),
        !reminders.contains(where: { $0.persistentModelID == selected })
      {
        Text("This reminder is no longer available for this preview.").foregroundStyle(.secondary)
      }
      let lost = preview.unplaced.filter { trial.displaced.contains($0.index) }
      if !lost.isEmpty {
        Section {
          ForEach(lost, id: \.index) { issue in
            let start = trial.previousStarts[issue.index].map { moment($0) }
            row(
              reminders[issue.index], detail: start.map { "Previously fit at " + $0 },
              warning: true)
          }
          Button(
            trial.resume != nil
              ? "Restore earlier start"
              : extra == nil ? "Use deadline order" : "Remove from preview"
          ) {
            if trial.resume != nil {
              pause = nil
            } else if extra != nil {
              removeChoice()
              first = nil
            } else {
              first = nil
            }
          }
          .accessibilityIdentifier("findTime.restore")
        } header: {
          Text("Would lose a slot")
        }
      }
      let other = preview.unplaced.filter { !trial.displaced.contains($0.index) }
      let pressing = lost.isEmpty && !other.isEmpty ? preview.pressingStart(at: now) : nil
      if let pressing {
        Section("Next start") { suggestion(pressing) }
      }
      if !other.isEmpty {
        Section(
          trial.resume != nil || first != nil ? "Already needed a decision" : "Needs a decision"
        ) {
          ForEach(other, id: \.index) { issue in
            row(reminders[issue.index], detail: explanation(issue), warning: true)
          }
        }
      }
      let later = preview.slots.dropFirst(pressing == nil ? 0 : 1)
      if !later.isEmpty {
        Section(pressing == nil ? "Suggested times" : "Later suggestions") {
          ForEach(later, id: \.index) { slot in
            suggestion(slot)
          }
        }
      }
      let unknown = preview.unknown.filter { $0 != extra }
      if !unknown.isEmpty {
        Section {
          ForEach(unknown, id: \.self) { index in row(reminders[index], detail: nil) }
        } header: {
          Text("Time needed")
        } footer: {
          Text("Tap a reminder to try a length here. To save an estimate, open its details.")
        }
      }
      Section {
        if reminders.isEmpty {
          Text(
            currentDay && work.occupied != nil
              ? "No other one-off reminders due in this range."
              : "No one-off reminders due in this range."
          ).foregroundStyle(.secondary)
        }
        DisclosureGroup(
          (currentDay && work.occupied != nil ? "Open after work · " : "Calendar openings · ")
            + DurationLabel.text(
              minutes: gaps.reduce(0) { $0 + Int($1.duration / 60) })
        ) {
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
            + " · 8 AM–9 PM. Allow for travel, all-day plans and subscribed calendars. Deadlines guide the order. A shorter task can move to make room. Try first keeps your choice in its first opening."
        )
      }
    }

    private func removeChoice() {
      if first == selected { first = nil }
      if let selected { estimates[selected] = nil }
      selected = nil
    }

    private func moment(_ date: Date) -> String {
      let day = days == 1 ? "" : session.ledger.dayLabel(date) + " · "
      return day + clock(date)
    }

    private func experiment(
      opening: DateInterval, trial: TimeTrial, reminders: [OneTask], now: Date
    ) -> some View {
      let active = pause?.active(at: now)
      let skippingToday = active != nil && active?.minutes == nil
      let firstLost = trial.plan.unplaced.first { trial.displaced.contains($0.index) }
      let firstDelayed = trial.plan.slots.first { trial.delayed[$0.index] != nil }
      let isToday = presentation.calendar.isDate(opening.start, inSameDayAs: now)
      return Section {
        VStack(alignment: .leading, spacing: 8) {
          if let next = trial.nextOpening {
            HStack(alignment: .firstTextBaseline) {
              Text(active == nil ? "First opening" : "Next opening after the break")
                .foregroundStyle(.secondary)
              Spacer()
              Text(DurationLabel.text(minutes: Int(next.duration / 60))).fontWeight(.semibold)
            }.font(.subheadline)
            Text(moment(next.start) + "–" + clock(next.end))
              .font(.title3.weight(.semibold).monospacedDigit())
              .fixedSize(horizontal: false, vertical: true)
          } else {
            Text("No opening left in this range").font(.headline)
          }
          if skippingToday {
            Button("Include today again", systemImage: "arrow.uturn.backward") {
              pause = nil
            }
            .frame(minHeight: 44)
            .buttonStyle(.borderless)
          } else {
            Text("What if I start later?").font(.subheadline.weight(.medium))
            Picker(
              "Delay from the first opening",
              selection: Binding(
                get: { active?.minutes ?? 0 },
                set: { pause = WorkPause(opening: opening, minutes: $0) }
              )
            ) {
              Text("On time").tag(0)
              Text("+15 min").tag(15)
              Text("+30 min").tag(30)
              Text("+1 h").tag(60)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("findTime.delay")
            if isToday {
              Button {
                pause = WorkPause(through: now, calendar: presentation.calendar)
                if days == 1 { days = 7 }
              } label: {
                HStack {
                  Label("What if I stop for today?", systemImage: "moon")
                  Spacer()
                  Text(days == 30 ? "30 days" : "7 days").foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
              }
              .buttonStyle(.borderless)
              .accessibilityHint("Compare upcoming deadlines with the rest of today left free.")
              .accessibilityIdentifier("findTime.stopToday")
            }
          }
          if let lost = firstLost {
            Label(
              "Would lose its slot · " + reminders[lost.index].title,
              systemImage: "exclamationmark.circle")
          } else if let moved = firstDelayed {
            Label(
              reminders[moved.index].title + " now fits at " + moment(moved.interval.start),
              systemImage: "arrow.right")
          } else if active != nil || !trial.gained.isEmpty {
            if trial.plan.slots.isEmpty {
              Text("No suggested times to compare.").foregroundStyle(.secondary)
            } else {
              Label("Every previous suggestion still fits.", systemImage: "checkmark")
            }
          }
          if let active {
            if selected != nil || first != nil {
              Text("Comparing the same work and order with and without this break.")
                .foregroundStyle(.secondary)
            }
            Text(
              skippingToday
                ? "Keeping the rest of today free" : "Preview from " + moment(active.until)
            )
            .foregroundStyle(.secondary)
            if !trial.plan.unknown.isEmpty {
              Text("Missing estimates · \(trial.plan.unknown.count) left out").foregroundStyle(
                .secondary)
            }
          }
        }
        .font(.footnote)
        .padding(.vertical, 4)
      }
    }

    private func startTimer(minutes: Int, taskID: PersistentIdentifier) {
      guard !startingTimer, let seconds = IntentTimer.seconds(minutes: minutes) else { return }
      let work = WorkClock(
        timers: session.timers.timers, ringing: session.timers.ringing,
        links: workTimers, now: presentation.now)
      guard work.occupied == nil, work.paused[taskID] == nil else {
        timerFailure = "Check the existing work timer in Clock."
        return
      }
      startingTimer = true
      Task { @MainActor in
        defer { startingTimer = false }
        // Never put a private reminder title on the Lock Screen.
        if let timer = await session.timers.start(seconds: seconds, label: "Work session") {
          onStart(timer.id, taskID)
          dismiss()
        } else {
          timerFailure = session.timers.message ?? "Try again in a moment."
        }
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

    private func row(
      _ task: OneTask, detail: String?, change: String? = nil, paused: RunningTimer? = nil,
      nearNow: Bool = false,
      warning: Bool = false
    ) -> some View {
      let id = task.persistentModelID
      let estimate = ReminderEstimate(minutes: task.durationMinutes)
      let minutes = estimates[id] ?? estimate.selection
      let due = task.due == nil ? "No date" : "Due " + session.ledger.timeLabel(task.due)
      let length = minutes.map { DurationLabel.text(minutes: $0) } ?? ""
      let suffix = minutes == nil ? "" : " · " + length + (estimates[id] == nil ? "" : " trial")
      return VStack(alignment: .leading, spacing: 0) {
        Menu {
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
                HStack(spacing: 5) {
                  if warning {
                    Image(systemName: "exclamationmark.circle").accessibilityHidden(true)
                  }
                  Text(detail)
                }
                .font(.footnote.weight(.medium).monospacedDigit())
                .foregroundStyle(warning ? Color.primary : Color.accentColor)
              }
              if let change {
                Text(change).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
              }
              Text(task.title).font(.body.weight(.medium)).foregroundStyle(.primary).lineLimit(2)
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
        .buttonStyle(.borderless)
        .accessibilityHint("Try a different order or length, open the reminder, or ask AI.")
        if nearNow, let paused, let remaining = paused.pausedRemaining, let minutes {
          if remaining <= Double(minutes) * 60 {
            Button {
              session.timers.resume(paused.id)
              if session.timers.timers.contains(where: { $0.id == paused.id && !$0.isPaused }) {
                dismiss()
              } else {
                timerFailure = session.timers.message ?? "The timer is no longer paused."
              }
            } label: {
              Label(
                "Resume " + TimerList.totalText(Int(remaining.rounded(.up))) + " timer",
                systemImage: "play.fill"
              )
              .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityHint("Resumes the existing timer. The reminder stays open.")
          } else {
            Text("The paused timer needs more time than this estimate.").font(.footnote)
              .foregroundStyle(.secondary)
          }
        } else if nearNow, let minutes, IntentTimer.seconds(minutes: minutes) != nil {
          Button {
            startTimer(minutes: minutes, taskID: id)
          } label: {
            Label("Start " + length + " timer", systemImage: "play.fill")
              .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
          }
          .buttonStyle(.borderless)
          .disabled(startingTimer)
          .accessibilityHint("Starts a work timer. The reminder stays open.")
        } else if minutes == nil {
          HStack(spacing: 8) {
            ForEach([15, 30, 60], id: \.self) { value in
              Button(DurationLabel.text(minutes: value)) { estimates[id] = value }
                .font(.footnote.weight(.medium))
                .buttonStyle(.borderless)
                .frame(minWidth: 54, minHeight: 44)
                .accessibilityLabel(
                  "Try " + DurationLabel.text(minutes: value) + " for " + task.title)
            }
          }
        }
      }
    }
  }

  private struct TrialPicker: View {
    let tasks: [OneTask]
    let due: (Date) -> String
    let choose: (PersistentIdentifier) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    var body: some View {
      let matches = tasks.reversed().filter {
        search.isEmpty || $0.title.localizedStandardContains(search)
          || $0.listName.localizedStandardContains(search)
      }
      NavigationStack {
        List {
          Section {
            ForEach(matches, id: \.persistentModelID) { task in
              Button {
                choose(task.persistentModelID)
              } label: {
                VStack(alignment: .leading, spacing: 3) {
                  Text(task.title).foregroundStyle(.primary).lineLimit(2)
                  let length =
                    ReminderEstimate(minutes: task.durationMinutes).selection
                    .map { DurationLabel.text(minutes: $0) } ?? "Time needed"
                  let when = task.due.map { "Due " + due($0) } ?? "No date"
                  Text(
                    [task.listName, when, length].filter { !$0.isEmpty }.joined(separator: " · ")
                  )
                  .font(.footnote).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
              }.buttonStyle(.plain)
            }
            if matches.isEmpty { Text("No matching reminders").foregroundStyle(.secondary) }
          } header: {
            Text("No date or due later")
          } footer: {
            Text("Try one first and see what would move. Its date stays the same.")
          }
        }
        .navigationTitle("Try a Reminder")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, prompt: "Reminder or list")
        .toolbar {
          ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        }
      }
    }
  }
#endif
