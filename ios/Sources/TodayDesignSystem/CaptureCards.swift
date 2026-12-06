#if os(iOS)
  import SwiftUI
  import TodayCore

  /// AI preview: what will be created. The user can switch reminder / event / alarm before tapping Add.
  package struct CaptureCard: View {
    @Environment(PlannerPresentation.self) private var presentation
    @Environment(\.colorScheme) private var colorScheme
    package init(
      capture: Binding<Capture>, lists: [String] = [], status: CardStatus = .open,
      onAdd: @escaping () -> Void, onCancel: @escaping () -> Void, cancelTitle: String = "Cancel",
      onUndo: @escaping () -> Void = {}, onOpen: @escaping () -> Void = {},
      onRename: @escaping (String) -> Bool = { _ in false },
      calendars: [EventCalendarOption] = [],
      onEventOptions: @escaping (String?, Int) -> Bool = { _, _ in true },
      canEditTime: Bool = true
    ) {
      _capture = capture
      self.lists = lists
      self.calendars = calendars
      self.onEventOptions = onEventOptions
      self.status = status
      self.onAdd = onAdd
      self.onCancel = onCancel
      self.cancelTitle = cancelTitle
      self.onUndo = onUndo
      self.onOpen = onOpen
      self.onRename = onRename
      self.canEditTime = canEditTime
    }
    @Binding package var capture: Capture
    /// The user's Reminders lists; when given, a task shows which one it goes to, changeable with one tap.
    package var lists: [String] = []
    /// Open until the user decides. The card stays in the conversation afterwards (see `CardFooter`).
    package var status: CardStatus = .open
    package var onAdd: () -> Void
    package var onCancel: () -> Void
    package var cancelTitle = "Cancel"
    package var onUndo: () -> Void = {}
    package var onOpen: () -> Void = {}

    package var onRename: (String) -> Bool = { _ in false }
    package var canEditTime: Bool
    /// Writable Apple calendars, for an event's calendar menu.
    package var calendars: [EventCalendarOption] = []
    /// Applies a new calendar / alert (minutes, `Preferences.noEventAlert` = none); true when the card may show it.
    package var onEventOptions: (String?, Int) -> Bool = { _, _ in true }

    package enum Mode: Hashable, CaseIterable { case task, event, alarm }

    /// An alarm is a task that rings; it needs a time, so switching to Alarm with none picks the next full hour.
    private var mode: Binding<Mode> {
      Binding(
        get: { capture.kind == .event ? .event : (capture.ringsAsAlarm ? .alarm : .task) },
        set: { new in
          switch new {
          case .task:
            capture.kind = .task
            capture.ringsAsAlarm = false
          case .event:
            capture.kind = .event
            capture.ringsAsAlarm = false
          case .alarm:
            capture.kind = .task
            capture.ringsAsAlarm = true
            capture.isAllDay = false
            if capture.hour == nil {
              let next =
                presentation.calendar.date(byAdding: .hour, value: 1, to: presentation.now)
                ?? presentation.now
              let c = presentation.calendar.dateComponents([.hour], from: next)
              capture.hour = c.hour ?? 9
              capture.minute = 0
              if !presentation.calendar.isDate(next, inSameDayAs: presentation.now) {
                capture.day = presentation.calendar.startOfDay(for: next)
                capture.hasDay = true
              }
            }
          }
        })
    }

    package var body: some View {
      let summary = capture.summary(
        now: presentation.now, calendar: presentation.calendar, locale: presentation.locale)
      VStack(alignment: .leading, spacing: 8) {
        Label(capture.kindLabel, systemImage: "sparkles")
          .font(.caption)
          .foregroundStyle(.secondary)
        if status == .open {
          PillSwitcher(
            items: Mode.allCases, selection: mode,
            title: { kind in
              switch kind {
              case .task: "Reminder"
              case .event: "Event"
              case .alarm: "Alarm"
              }
            },
            identifier: { "capture.kind." + String(describing: $0) })
        }
        CaptureTitleButton(
          title: capture.title, editable: status == .open || status == .added,
          onSave: { title in
            if status == .open {
              capture.title = title
              return true
            }
            return onRename(title)
          }
        ).font(.headline)
        CaptureTimeButton(
          capture: $capture, status: status, canEdit: canEditTime, summary: summary, onOpen: onOpen
        ).font(.subheadline)
        if let notes = capture.notes, !notes.isEmpty {
          Text(notes).font(.callout).foregroundStyle(.secondary).accessibilityIdentifier(
            "capture-notes")
        }
        if capture.kind == .task, !capture.ringsAsAlarm {
          if status == .open {
            if !lists.isEmpty { ListMenu(capture: $capture, lists: lists).font(.subheadline) }
          } else {
            Label(capture.listLabel, systemImage: "list.bullet").font(.subheadline).foregroundStyle(
              .secondary
            ).lineLimit(1)
          }
        }
        if capture.kind == .event {
          EventOptionsMenu(
            capture: $capture, calendars: calendars,
            editable: status == .open || status == .added, apply: onEventOptions
          ).font(.subheadline)
        }
        if status == .open {
          HStack {
            Button(cancelTitle, action: onCancel).buttonStyle(.bordered)
            Spacer()
            Button(action: onAdd) {
              Text("Add").foregroundStyle(Color.accentColor.contrastForeground(for: colorScheme))
            }.buttonStyle(.borderedProminent).disabled(
              !capture.isReadyToAdd(calendar: presentation.calendar))
          }
          .padding(.top, 4)
        } else {
          CardFooter(status: status, onAdd: onAdd, onUndo: onUndo, onOpen: onOpen)
            .padding(.top, 4)
        }
      }
      .padding(14)
      .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 16))
      .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.secondary.opacity(0.25)))
      .opacity(status == .dropped ? 0.55 : 1)
      .modifier(DecidedCardLabel(status: status, title: capture.title, summary: summary))
    }
  }

  /// A decided card reads as one thing to VoiceOver ("Added: Call Alex, Tomorrow 15:00 · alerts you") with its buttons inside.
  private struct DecidedCardLabel: ViewModifier {
    let status: CardStatus
    let title: String
    let summary: String

    func body(content: Content) -> some View {
      if status == .open {
        content
      } else {
        content
          .accessibilityElement(children: .contain)
          .accessibilityLabel("\(status.footerTitle): \(title), \(summary)")
      }
    }
  }

  package struct CaptureTimeButton: View {
    @Environment(PlannerPresentation.self) private var presentation
    @Binding private var capture: Capture
    @State private var editor = false
    private let status: CardStatus
    private let canEdit: Bool
    private let precomputedSummary: String?
    private let onOpen: () -> Void

    package init(
      capture: Binding<Capture>, status: CardStatus, canEdit: Bool = true,
      summary: String? = nil, onOpen: @escaping () -> Void
    ) {
      _capture = capture
      self.status = status
      self.canEdit = canEdit
      precomputedSummary = summary
      self.onOpen = onOpen
    }

    package var body: some View {
      let summary =
        precomputedSummary
        ?? capture.summary(
          now: presentation.now, calendar: presentation.calendar, locale: presentation.locale)
      if canEdit && (status == .open || (status == .added && capture.kind == .task)) {
        Button {
          if status == .open { editor = true } else { onOpen() }
        } label: {
          HStack {
            Text(summary)
            if status == .open, capture.timeWindow != nil, capture.hour != nil {
              Text("Suggested").font(.caption)
            }
            Image(systemName: "pencil").font(.caption)
          }
          .multilineTextAlignment(.leading)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.accentColor)
        .accessibilityHint("Edit date and time")
        .accessibilityIdentifier("capture-edit-time")
        .sheet(isPresented: $editor) {
          CaptureTimingEditor(
            capture: capture, now: presentation.now, calendar: presentation.calendar
          ) { date, time in
            guard canEdit, status == .open else { return }
            capture.setTiming(day: date, time: time, calendar: presentation.calendar)
          }
        }
      } else {
        Text(summary).foregroundStyle(.secondary)
      }
    }
  }

  private struct CaptureTimingEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var date: Date
    @State private var hasDay: Bool
    @State private var hasTime: Bool
    let capture: Capture
    let calendar: Calendar
    let save: (Date?, Date?) -> Void

    init(capture: Capture, now: Date, calendar: Calendar, save: @escaping (Date?, Date?) -> Void) {
      self.capture = capture
      self.calendar = calendar
      self.save = save
      let day = capture.hasDay ? capture.day : now
      _date = State(
        initialValue: capture.clockTime(calendar: calendar)
          ?? calendar.date(bySettingHour: 9, minute: 0, second: 0, of: day) ?? day)
      _hasDay = State(
        initialValue: capture.hasDay || capture.hour != nil || capture.kind == .event
          || capture.ringsAsAlarm)
      _hasTime = State(
        initialValue: capture.hour != nil || capture.ringsAsAlarm || capture.timeWindow != nil)
    }

    private var canRemoveDay: Bool { capture.kind == .task && !capture.ringsAsAlarm }

    private var validTime: Bool {
      // Reminders store a date-only deadline at midnight.
      !hasDay || !hasTime || !canRemoveDay
        || calendar.dateComponents([.hour, .minute], from: date)
          != DateComponents(hour: 0, minute: 0)
    }

    var body: some View {
      NavigationStack {
        Form {
          if canRemoveDay { Toggle("Date", isOn: $hasDay) }
          if hasDay {
            DatePicker("Date", selection: $date, displayedComponents: .date)
            if !capture.ringsAsAlarm {
              Toggle(capture.kind == .event ? "Start time" : "Time", isOn: $hasTime)
            }
            if hasTime { DatePicker("Time", selection: $date, displayedComponents: .hourAndMinute) }
            if !validTime {
              Text("Midnight is stored as a date-only reminder. Choose a different time.").font(
                .caption)
            }
          }
        }
        .navigationTitle("Date and time")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("Cancel") { dismiss() }
          }
          ToolbarItem(placement: .confirmationAction) {
            Button("Done") {
              save(hasDay ? date : nil, hasDay && hasTime ? date : nil)
              dismiss()
            }.disabled(!validTime)
          }
        }
      }
      .environment(\.calendar, calendar)
      .environment(\.timeZone, calendar.timeZone)
    }
  }

  package struct CaptureTitleButton: View {
    package init(title: String, editable: Bool = true, onSave: @escaping (String) -> Bool) {
      self.title = title
      self.editable = editable
      self.onSave = onSave
    }
    package let title: String
    package var editable = true
    package var onSave: (String) -> Bool
    @State private var editing = false

    package var body: some View {
      Group {
        if editable {
          Button {
            editing = true
          } label: {
            Text(title).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityHint("Change title")
          .accessibilityIdentifier("capture-title")
        } else {
          Text(title)
        }
      }
      .sheet(isPresented: $editing) { CaptureTitleEditor(title: title, onSave: onSave) }
    }
  }

  private struct CaptureTitleEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var failed = false
    @FocusState private var focused: Bool
    let onSave: (String) -> Bool

    init(title: String, onSave: @escaping (String) -> Bool) {
      _title = State(initialValue: title)
      self.onSave = onSave
    }

    private var trimmed: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
      NavigationStack {
        Form {
          TextField("Title", text: $title, axis: .vertical)
            .focused($focused)
            .accessibilityIdentifier("capture-title-field")
          if failed {
            Text("Couldn't save this title. The item may have been deleted.").foregroundStyle(
              .secondary)
          }
        }
        .navigationTitle("Title")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("Cancel") { dismiss() }.accessibilityIdentifier("capture-title-cancel")
          }
          ToolbarItem(placement: .confirmationAction) {
            Button("Save") {
              if onSave(trimmed) { dismiss() } else { failed = true }
            }
            .disabled(trimmed.isEmpty)
            .accessibilityIdentifier("capture-title-save")
          }
        }
        .task { focused = true }
      }
    }
  }
  /// The bottom line of a card once it is decided: a green check "Added" with Undo and Open, "Undone" with Add again, or a
  /// quiet "Dropped" with nothing to tap. The same on the full card and on a row of a list.
  package struct CardFooter: View {
    @Environment(\.colorScheme) private var colorScheme
    package init(
      status: CardStatus, compact: Bool = false, onAdd: @escaping () -> Void = {},
      onUndo: @escaping () -> Void = {}, onOpen: @escaping () -> Void = {}
    ) {
      self.status = status
      self.compact = compact
      self.onAdd = onAdd
      self.onUndo = onUndo
      self.onOpen = onOpen
    }
    package let status: CardStatus
    package var compact = false
    package var onAdd: () -> Void = {}
    package var onUndo: () -> Void = {}
    package var onOpen: () -> Void = {}

    private var font: Font { compact ? .caption.weight(.semibold) : .subheadline.weight(.semibold) }

    package var body: some View {
      HStack(spacing: 8) {
        switch status {
        case .open:
          EmptyView()
        case .added:
          Label("Added", systemImage: "checkmark.circle.fill")
            .font(font)
            .foregroundStyle(.green)
            .symbolEffect(.bounce, value: status)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("capture-added")
          Spacer(minLength: 8)
          small("Undo", id: "capture-undo", action: onUndo)
          small("Open", id: "capture-open", action: onOpen)
        case .undone:
          Label("Undone", systemImage: "arrow.uturn.backward.circle")
            .font(font)
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("capture-undone")
          Spacer(minLength: 8)
          Button(action: onAdd) {
            Text("Add again")
              .foregroundStyle(Color.accentColor.contrastForeground(for: colorScheme))
          }
          .buttonStyle(.borderedProminent)
          .buttonBorderShape(.capsule)
          .controlSize(.small)
          .accessibilityIdentifier("capture-add-again")
        case .dropped:
          Label("Dropped", systemImage: "xmark.circle")
            .font(font)
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("capture-dropped")
          Spacer(minLength: 0)
        }
      }
    }

    private func small(_ title: String, id: String, action: @escaping () -> Void) -> some View {
      Button(title, action: action)
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .controlSize(.small)
        .accessibilityIdentifier(id)
    }
  }

  /// Where a task will be filed. One tap opens the user's lists.
  package struct ListMenu: View {
    package init(capture: Binding<Capture>, lists: [String]) {
      _capture = capture
      self.lists = lists
    }
    @Binding package var capture: Capture
    package let lists: [String]

    package var body: some View {
      Menu {
        Picker(
          "List",
          selection: Binding(
            get: { capture.listName == "Reminders" ? "" : capture.listName ?? "" },
            set: { capture.listName = $0.isEmpty ? nil : $0 })
        ) {
          // The list with no name of its own is Apple's "Reminders" (`listName == ""`).
          Text("Reminders").tag("")
          ForEach(lists.filter { !$0.isEmpty && $0 != "Reminders" }, id: \.self) {
            Text($0).tag($0)
          }
        }
      } label: {
        Label(capture.listLabel, systemImage: "list.bullet")
          .lineLimit(1)
      }
      .tint(.secondary)
      .accessibilityLabel("List: \(capture.listLabel)")
      .accessibilityIdentifier("capture-list")
    }
  }

  /// One writable Apple calendar for the card's menu.
  package struct EventCalendarOption: Identifiable, Hashable {
    package let id: String
    package let title: String
    package let color: Color
    package init(id: String, title: String, color: Color) {
      self.id = id
      self.title = title
      self.color = color
    }
  }

  /// "● Family · 10 minutes before" under an event card. Before Add it edits the card; after Added it changes the
  /// event in place (`apply` writes it and says whether it worked), so the user never has to open Apple Calendar.
  package struct EventOptionsMenu: View {
    @Binding package var capture: Capture
    package let calendars: [EventCalendarOption]
    package let editable: Bool
    package let apply: (String?, Int) -> Bool

    private var alert: Int { capture.alertMinutes ?? Preferences.newEventAlert }
    private var selected: EventCalendarOption? { calendars.first { $0.id == capture.calendarID } }
    private var calendarName: String? { selected?.title ?? capture.calendarTitle }

    package var body: some View {
      if editable {
        Menu {
          if !calendars.isEmpty {
            Picker(
              "Calendar",
              selection: Binding(
                get: { capture.calendarID ?? "" },
                set: { change(calendarID: $0, alert: alert) })
            ) {
              ForEach(calendars) { c in
                Label {
                  Text(c.title)
                } icon: {
                  Image(systemName: "circle.fill").foregroundStyle(c.color)
                }.tag(c.id)
              }
            }
            .pickerStyle(.menu)
          }
          Picker(
            "Alert",
            selection: Binding(
              get: { alert }, set: { change(calendarID: capture.calendarID, alert: $0) })
          ) {
            ForEach(Preferences.newEventAlertChoices, id: \.self) {
              Text(Preferences.newEventAlertLabel($0)).tag($0)
            }
          }
          .pickerStyle(.menu)
        } label: {
          label
        }
        .accessibilityIdentifier("capture-event-options")
        .accessibilityLabel(accessibility)
      } else {
        label.foregroundStyle(.secondary)
          .accessibilityElement(children: .ignore)
          .accessibilityLabel(accessibility)
      }
    }

    private var label: some View {
      HStack(spacing: 6) {
        if let calendarName {
          Image(systemName: "circle.fill").font(.caption2)
            .foregroundStyle(selected?.color ?? .secondary)
          Text(calendarName).lineLimit(1)
          Text("·").foregroundStyle(.secondary)
        }
        Image(systemName: alert == Preferences.noEventAlert ? "bell.slash" : "bell")
        Text(Preferences.newEventAlertLabel(alert)).lineLimit(1)
      }
    }

    private var accessibility: String {
      (calendarName.map { "Calendar: \($0). " } ?? "") + "Alert: "
        + Preferences.newEventAlertLabel(alert)
    }

    private func change(calendarID: String?, alert: Int) {
      guard apply(calendarID, alert) else { return }
      capture.calendarID = calendarID
      capture.calendarTitle =
        calendars.first { $0.id == calendarID }?.title ?? capture.calendarTitle
      capture.alertMinutes = alert
    }
  }
#endif
