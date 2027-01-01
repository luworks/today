#if os(iOS)
  import One
  import SwiftData
  import SwiftUI
  import TodayCore
  import TodayDesignSystem
  import TodayPlatform

  extension View {
    /// A switch draws about 2 points wider than its layout box on its trailing side, so in a row with hand-set margins it
    /// ends past the text and divider edge. This pulls it back so its visible edge sits on the same margin.
    func switchOnRowMargin() -> some View { offset(x: -2.5) }
  }

  /// One alarm in the list, as Clock draws it: a big light time with a small AM/PM, the label and repeat under it,
  /// and a green switch. Disabled alarms are gray.
  struct AlarmRow: View {
    @Bindable var alarm: OneAlarm
    var state: AlarmLiveState?
    let alarms: any AlarmService
    @Environment(PlannerPresentation.self) private var presentation
    @Environment(\.modelContext) private var context
    @Environment(PlannerActions.self) private var actions
    var onEdit: () -> Void

    @ScaledMetric(relativeTo: .largeTitle) private var timeSize = 48
    @ScaledMetric(relativeTo: .title) private var suffixSize = 26

    private var parts: (time: String, suffix: String?) {
      AlarmPlan.timeParts(hour: alarm.hour, minute: alarm.minute, locale: presentation.locale)
    }

    private var isRinging: Bool { state == .ringing }

    var body: some View {
      let parts = self.parts
      let subtitle = self.subtitle
      let spokenTime = "\(parts.time) \(parts.suffix ?? "")"
      HStack(spacing: 12) {
        Button(action: onEdit) {
          VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
              Text(parts.time)
                .font(.system(size: timeSize, weight: .light).monospacedDigit())
              if let suffix = parts.suffix {
                Text(suffix).font(.system(size: suffixSize, weight: .regular))
              }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            Text(subtitle)
              .font(.callout)
          }
          .foregroundStyle(alarm.isOn ? Color.primary : Color.secondary)
          .frame(maxWidth: .infinity, alignment: .leading)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(spokenTime), \(subtitle)")
        .accessibilityIdentifier("alarm.row")

        if isRinging {
          Button("Stop") { if let id = alarm.alarmKitID { alarms.stop(id) } }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(.orange)
            .accessibilityIdentifier("alarm.stop")
        } else {
          Toggle(
            "Alarm on",
            isOn: Binding(
              get: { alarm.isOn },
              set: { on in
                let before = alarm.activitySnapshot
                if on && !alarm.isOn {
                  alarm.createdAt = presentation.now
                  alarm.alarmKitSignature = nil
                }
                alarm.isOn = on
                if (try? context.save()) != nil {
                  actions.recordChange(alarm, from: before, context: context)
                }
                Task { await alarms.sync(context) }
              })
          )
          .labelsHidden()
          .tint(Color(.systemGreen))
          .switchOnRowMargin()
          .accessibilityLabel("\(spokenTime) \(subtitle)")
          .accessibilityIdentifier("alarm.toggle")
        }
      }
      .padding(.vertical, 2)
      .listRowInsets(EdgeInsets(top: 6, leading: 20, bottom: 6, trailing: 20))
    }

    /// "Alarm, Every day"; says so while the alarm rings or is snoozing.
    private var subtitle: String {
      let text = AlarmPlan.rowSubtitle(
        label: alarm.label, weekdays: alarm.weekdays, calendar: presentation.calendar)
      switch state {
      case .ringing: return text + ", Ringing"
      case .snoozing: return text + ", Snoozed"
      default: return text
      }
    }
  }

  package struct AlarmEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(PlannerActions.self) private var actions
    @Environment(UndoToast.self) private var toast
    private let alarms: any AlarmService
    private let soundPreview: any SoundPreviewing
    private let runtime: PlannerRuntime
    private let defaults: UserDefaults
    private let onCreated: (OneAlarm, ModelContext) -> Void
    let alarm: OneAlarm?
    /// The sound this editor opened with, to tell a new choice from an untouched one when saving.
    private let openedSound: String

    @State private var time: Date
    @State private var label: String
    @State private var weekdays: Set<Int>
    @State private var snooze: Bool
    @State private var sound: String
    @State private var pendingAlarm: OneAlarm?
    @State private var saving = false
    @State private var errorMessage: String?
    @State private var snoozeMinutes: Int
    static let snoozeChoices = AlarmPlan.snoozeChoices

    package init(
      alarm: OneAlarm? = nil,
      alarms: any AlarmService, soundPreview: any SoundPreviewing,
      runtime: PlannerRuntime, defaults: UserDefaults,
      onCreated: @escaping (OneAlarm, ModelContext) -> Void
    ) {
      self.alarm = alarm
      self.alarms = alarms
      self.soundPreview = soundPreview
      self.runtime = runtime
      self.defaults = defaults
      self.onCreated = onCreated
      _time = State(
        initialValue: AlarmPlan.editorTime(
          alarm?.spec, now: runtime.now(), calendar: runtime.calendar))
      _label = State(initialValue: alarm?.label ?? "")
      _weekdays = State(initialValue: Set(alarm?.weekdays ?? []))
      // A new alarm starts like one made in the chat or by Siri (Settings > Alarms); an existing one keeps its own.
      let fresh = AlarmPlan.newAlarmDefaults(defaults)
      _snooze = State(initialValue: alarm?.snooze ?? fresh.snooze)
      let startingSound = alarm?.sound ?? fresh.sound
      openedSound = startingSound
      _sound = State(initialValue: startingSound)
      _snoozeMinutes = State(
        initialValue: AlarmPlan.snoozeMinutes(nearest: alarm?.snoozeMinutes ?? fresh.snoozeMinutes))
    }

    package var body: some View {
      NavigationStack {
        Form {
          Section {
            AlarmTimePicker(time: $time)
              .frame(maxWidth: .infinity)
              .listRowInsets(EdgeInsets())
              .listRowBackground(Color.clear)
              .accessibilityIdentifier("alarm.time")
          }
          Section {
            LabeledContent(
              "Repeat",
              value: AlarmPlan.repeatValue(weekdays: weekdays.sorted(), calendar: runtime.calendar)
            )
            .accessibilityIdentifier("alarm.repeat")
            HStack(spacing: 0) {
              ForEach(AlarmPlan.orderedWeekdays(calendar: runtime.calendar), id: \.self) { day in
                DayCircle(day: day, isOn: weekdays.contains(day)) {
                  if weekdays.contains(day) { weekdays.remove(day) } else { weekdays.insert(day) }
                }
              }
            }
            .listRowInsets(EdgeInsets(top: 10, leading: 8, bottom: 10, trailing: 8))
          }
          Section {
            LabeledContent("Label") {
              TextField("Label", text: $label, prompt: Text(AlarmPlan.defaultLabel))
                .multilineTextAlignment(.trailing)
                .submitLabel(.done)
                .accessibilityIdentifier("alarm.label")
            }
            if let alarm, !alarm.note.isEmpty {
              Text(alarm.note).foregroundStyle(.secondary).accessibilityIdentifier("alarm.notes")
            }
            NavigationLink {
              SoundScreen(sound: $sound, preview: soundPreview).performanceDestination(
                "alarm.sound")
            } label: {
              LabeledContent("Sound", value: sound.isEmpty ? "Default" : sound)
            }
            .accessibilityIdentifier("alarm.sound")
            .performanceNavigationAction("alarm.sound")
            Toggle("Snooze", isOn: $snooze.animation(.snappy))
              .tint(Color(.systemGreen))
              .accessibilityIdentifier("alarm.snooze")
            if snooze {
              LabeledContent("Snooze Duration") {
                Menu {
                  Picker("Snooze Duration", selection: $snoozeMinutes) {
                    ForEach(Self.snoozeChoices, id: \.self) { Text("\($0) min").tag($0) }
                  }
                } label: {
                  Text("\(snoozeMinutes) min").foregroundStyle(Color(.systemOrange))
                }
                .accessibilityIdentifier("alarm.snoozeDuration")
              }
            }
          }
          if let alarm { Section { deleteButton(alarm) } }
        }
        .disabled(saving)
        .navigationTitle(alarm == nil ? "Add Alarm" : "Edit Alarm")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("Cancel", systemImage: "xmark") { dismiss() }
              .labelStyle(.iconOnly)
              .disabled(saving)
          }
          ToolbarItem(placement: .confirmationAction) {
            Button("Save", systemImage: "checkmark", action: save)
              .labelStyle(.iconOnly)
              .buttonStyle(.glassProminent)
              .tint(Color(.systemOrange))
              .disabled(saving)
              .accessibilityIdentifier("alarm.save")
          }
        }
      }
      .environment(\.calendar, runtime.calendar)
      .environment(\.locale, runtime.locale)
      .environment(\.timeZone, runtime.calendar.timeZone)
      .presentationDetents([.large])
      .interactiveDismissDisabled(saving)
      .alert(
        "Couldn’t Update Alarm",
        isPresented: Binding(
          get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
        )
      ) {
        Button("OK", role: .cancel) { errorMessage = nil }
      } message: {
        Text(errorMessage ?? "")
      }
    }

    private func deleteButton(_ alarm: OneAlarm) -> some View {
      Button(role: .destructive) {
        if actions.delete(alarm, context: context, toast: toast) {
          dismiss()
        } else {
          errorMessage =
            toast.message ?? "The alarm could not be fully updated. Keep it open and retry."
        }
      } label: {
        Text("Delete Alarm")
          .frame(maxWidth: .infinity)
      }
      .disabled(saving)
      .accessibilityIdentifier("alarm.delete")
    }

    private func save() {
      guard !saving else { return }
      if let alarm, alarm.isDeleted || alarm.modelContext !== context {
        errorMessage = AlarmActions.Failure.stale.localizedDescription
        return
      }
      saving = true
      let c = runtime.calendar.dateComponents([.hour, .minute], from: time)
      let before = alarm?.snapshot()
      let target = alarm ?? pendingAlarm ?? OneAlarm(hour: 0, minute: 0)
      if alarm == nil { pendingAlarm = target }
      target.hour = c.hour ?? 7
      target.minute = c.minute ?? 0
      target.label = label.trimmingCharacters(in: .whitespaces)
      target.weekdays = weekdays.sorted()
      target.snooze = snooze
      target.sound = sound
      target.snoozeMinutes = snoozeMinutes
      target.isOn = true
      target.createdAt = runtime.now()  // a one-time alarm counts from the last save
      target.alarmKitSignature = nil  // forces a reschedule of exactly this alarm
      Task { @MainActor in
        defer { saving = false }
        do {
          try await alarms.commit(target, context: context)
          // After the commit, so cancelling or a failed save leaves the remembered sound alone.
          AlarmPlan.rememberSound(saved: sound, opened: openedSound, defaults)
          if let before {
            actions.recordChange(target, from: before.activitySnapshot, context: context)
          } else {
            onCreated(target, context)
          }
          dismiss()
        } catch {
          // A new unsaved row may have been removed after a failed disk write.
          // Retain its system identity, including when cancellation compensation failed.
          if let before {
            // Also protect the visible row if reading its saved state failed.
            let recoverySignature = target.alarmKitSignature
            target.restoreSettings(from: before)
            target.alarmKitSignature = recoverySignature
          } else {
            pendingAlarm = target.snapshot()
          }
          errorMessage = error.localizedDescription
        }
      }
    }
  }

  /// A weekday circle: gray, orange when the alarm repeats that day. Reads as "Every Monday".
  private struct DayCircle: View {
    @Environment(PlannerPresentation.self) private var presentation
    @Environment(\.colorScheme) private var colorScheme
    let day: Int
    let isOn: Bool
    let action: () -> Void

    var body: some View {
      let name = "Every " + presentation.calendar.weekdaySymbols[day - 1]
      Button(action: action) {
        Text(presentation.calendar.veryShortWeekdaySymbols[day - 1])
          .font(.system(size: 17, weight: .medium))
          .foregroundStyle(
            isOn ? Color(.systemOrange).contrastForeground(for: colorScheme) : Color.primary
          )
          .frame(width: 35, height: 35)
          .background(isOn ? Color(.systemOrange) : Color(.tertiarySystemFill), in: Circle())
          .frame(maxWidth: .infinity, minHeight: 44)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel(name)
      .accessibilityAddTraits(isOn ? .isSelected : [])
      .accessibilityIdentifier("alarm.day.\(day)")
    }
  }

  /// Sound: the system alarm sound and the app's own tones, with a check mark on the chosen one. Tapping a tone plays it.
  package struct SoundScreen: View {
    @Binding var sound: String
    @Environment(\.dismiss) private var dismiss

    private let preview: any SoundPreviewing

    package init(sound: Binding<String>, preview: any SoundPreviewing) {
      self.preview = preview
      _sound = sound
    }

    package var body: some View {
      List {
        Section {
          row(title: "Default", value: "", subtitle: "The standard alarm sound")
        }
        Section("Tones") {
          ForEach(AlarmSound.alarms) { tone in
            row(title: tone.name, value: tone.name, subtitle: nil)
          }
        }
      }
      .navigationTitle("Sound")
      .navigationBarTitleDisplayMode(.inline)
      .onDisappear { preview.stop() }
    }

    private func row(title: String, value: String, subtitle: String?) -> some View {
      Button {
        sound = value
        if let tone = AlarmSound.named(value) { preview.play(tone) } else { preview.stop() }
      } label: {
        HStack {
          VStack(alignment: .leading, spacing: 2) {
            Text(title).foregroundStyle(.primary)
            if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
          }
          Spacer()
          if sound == value {
            Image(systemName: "checkmark").foregroundStyle(Color(.systemOrange)).fontWeight(
              .semibold)
          }
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel(title)
      .accessibilityAddTraits(sound == value ? .isSelected : [])
    }
  }

#endif
