#if os(iOS)
  import FeatureHealth
  import One
  import SwiftData
  import SwiftUI
  import TodayCore
  import TodayData
  import TodayDesignSystem
  import TodayPlatform
  import TodayShared

  // MARK: - Today

  /// Isolated Settings > Today section so toggling any Today switch only re-renders this section.
  struct TodaySettingsSection: View {
    @Environment(WeatherModel.self) private var weather
    @AppStorage(SettingsKey.showAlarms) private var showAlarms = true
    @AppStorage(SettingsKey.travelTime) private var travelTime = true
    @AppStorage(SettingsKey.healthSummary) private var healthSummary = true
    @AppStorage(Preferences.weatherSummaryKey) private var weatherSummary = Preferences
      .weatherSummary

    let upNextChanged: @MainActor (Bool) -> Void
    let upNextOptionChanged: @MainActor (String, String) -> Void
    let settingChanged: @MainActor (String, String) -> Void
    let rewriteWidgets: @MainActor () -> Void

    var body: some View {
      Section {
        Toggle("Show alarms in Today and Calendar", isOn: $showAlarms)
        TodayTimelineSettings(
          upNextChanged: upNextChanged,
          upNextOptionChanged: upNextOptionChanged,
          settingChanged: settingChanged)
        ExplainedToggle(
          title: "Travel time", isOn: $travelTime,
          caption:
            "Shows the drive time and when to leave for events with a location today and tomorrow. Your location and the event's address go to Apple Maps only; nothing else leaves your iPhone."
        )
        .onChange(of: travelTime) { _, _ in
          rewriteWidgets()  // add or drop "Leave by" on the widget
        }
        ExplainedToggle(
          title: "Health summary", isOn: $healthSummary,
          caption:
            "Shows one line from Apple Health on Today: your steps and last night's sleep, or the first metrics you chose. Today only reads them."
        )
        HealthMetricsLink()
        OpenHealthButton()
        if weather.isAvailable {
          ExplainedToggle(
            title: "Weather summary", isOn: $weatherSummary,
            caption:
              "Shows current weather and an hourly forecast on Today. When enabled, your location is sent to Apple Weather to obtain the forecast."
          )
        }
      } header: {
        Text("Today")
      }
    }
  }

  /// Settings > Today: the timeline's extras. Rows only; they sit inside the Today section.
  package struct TodayTimelineSettings: View {
    /// `upNextChanged` and `upNextOptionChanged` record a Lock Screen Up Next choice and apply it.
    package init(
      upNextChanged: @escaping @MainActor (Bool) -> Void = { _ in },
      upNextOptionChanged: @escaping @MainActor (String, String) -> Void = { _, _ in },
      settingChanged: @escaping @MainActor (String, String) -> Void = { _, _ in }
    ) {
      self.upNextChanged = upNextChanged
      self.upNextOptionChanged = upNextOptionChanged
      self.settingChanged = settingChanged
    }
    private let upNextChanged: @MainActor (Bool) -> Void
    private let upNextOptionChanged: @MainActor (String, String) -> Void
    private let settingChanged: @MainActor (String, String) -> Void
    @AppStorage(Preferences.upNextLiveActivityKey) private var upNext =
      Preferences.upNextLiveActivity
    @AppStorage(Preferences.showSettleKey) private var showsSettle = Preferences.showSettle
    @AppStorage(Preferences.showFreeTimeKey) private var showsFreeTime = Preferences.showFreeTime
    @AppStorage(Preferences.showTimeRibbonKey) private var showsTimeRibbon = Preferences
      .showTimeRibbon
    @AppStorage(Preferences.freeRowMinutesKey) private var freeMinutes = Preferences.freeRowMinutes

    package var body: some View {
      NavigationLink("Second Time Zone") { CalendarTimeZoneSettings() }
        .accessibilityIdentifier("settings.todaySecondTimeZone")
      Toggle("Show time ribbon", isOn: $showsTimeRibbon)
        .accessibilityIdentifier("settings.showTimeRibbon")
        .onChange(of: showsTimeRibbon) { _, on in
          settingChanged(Preferences.showTimeRibbonKey, String(on))
        }
      ExplainedToggle(
        title: "Show Settle", isOn: $showsSettle,
        caption:
          "Show Settle actions and Settled items in Today. Settle hides an item in Today and on the Lock Screen and widgets. Turn this back on to access settled items."
      )
      ExplainedToggle(
        title: "Show free time", isOn: $showsFreeTime,
        caption: "Quiet “Free 1 h” lines in the gaps between your plans.")
      if showsFreeTime {
        MenuChoiceRow(
          title: "Shortest free time",
          selection: Binding(
            get: { Preferences.freeRowMinutes(stored: freeMinutes) },
            set: { freeMinutes = $0 }),
          caption: "Gaps shorter than this get no Free row on Today.",
          identifier: "settings.freeRowMinutes"
        ) {
          ForEach(Preferences.freeRowMinutesChoices, id: \.self) { Text("\($0) min").tag($0) }
        }
        .onChange(of: freeMinutes) { _, value in
          settingChanged(Preferences.freeRowMinutesKey, String(value))
        }
      }
      ExplainedToggle(
        title: "Up Next on Lock Screen", isOn: $upNext,
        caption: "A quiet card with what's coming up soon. It never alerts you."
      )
      .onChange(of: upNext) { _, on in upNextChanged(on) }
      if upNext {
        NavigationLink("Customize Up Next") { UpNextSettingsView(changed: upNextOptionChanged) }
      }
    }
  }

  // MARK: - Calendar

  /// Settings > Calendar: how Week, Month and Year look.
  package struct CalendarSettingsSection: View {
    /// Writable Apple calendars for "New events go to"; empty when Calendar access is off (the row is hidden).
    package init(
      calendars: [SystemCalendar] = [],
      settingChanged: @escaping @MainActor (String, String) -> Void = { _, _ in },
      soundChosen: @escaping @MainActor (String, String) -> Void = { _, _ in }
    ) {
      self.calendars = calendars.filter { $0.allowsContentModifications }
      self.settingChanged = settingChanged
      self.soundChosen = soundChosen
    }
    private let calendars: [SystemCalendar]
    private let settingChanged: @MainActor (String, String) -> Void
    private let soundChosen: @MainActor (String, String) -> Void
    @AppStorage(Preferences.eventSoundKey) private var eventSound = Preferences.eventSound
    @AppStorage(Preferences.newEventMinutesKey) private var newEventMinutes =
      Preferences.newEventMinutes
    @AppStorage(Preferences.newEventCalendarKey) private var newEventCalendar = Preferences
      .newEventCalendar
    @AppStorage(Preferences.newEventAlertKey) private var newEventAlert = Preferences.newEventAlert
    @AppStorage(Preferences.compressEmptyHoursKey) private var compressesEmptyHours =
      Preferences.compressEmptyHours
    @AppStorage(Preferences.dimPastDaysKey) private var dimsPast = Preferences.dimPastDays
    @AppStorage(Preferences.firstWeekdayKey) private var firstWeekday = Preferences.firstWeekday
      .rawValue
    @AppStorage(Preferences.weekNumbersKey) private var showsWeekNumbers = Preferences.weekNumbers

    package var body: some View {
      Section {
        NavigationLink("Second Time Zone") { CalendarTimeZoneSettings() }
          .accessibilityIdentifier("settings.secondTimeZone")
        ExplainedToggle(
          title: "Compress empty hours", isOn: $compressesEmptyHours,
          caption: "Use less space for empty hours in Week.")
        ExplainedToggle(
          title: "Dim past days", isOn: $dimsPast,
          caption:
            "Days that are over show in light grey in Week and Month, and so do their events.")
        PillChoiceRow(
          title: "First day of the week",
          items: Preferences.FirstWeekday.allCases,
          selection: Binding(
            get: { Preferences.FirstWeekday(stored: firstWeekday) },
            set: { firstWeekday = $0.rawValue }),
          caption: "System follows the region set on your iPhone.",
          label: { $0.title }, identifier: { "settings.firstWeekday.\($0.rawValue)" })
        ExplainedToggle(
          title: "Show week numbers", isOn: $showsWeekNumbers,
          caption: "Beside each row in Month, and over the hours in Week.")
        if !calendars.isEmpty {
          MenuChoiceRow(
            title: "New events go to", selection: $newEventCalendar,
            caption:
              "Auto uses the calendar an Ask request names (“family dinner” goes to Family), else your default calendar. Events you already have stay where they are.",
            identifier: "settings.newEventCalendar"
          ) {
            Text("Auto").tag("")
            ForEach(calendars) { c in
              Text(c.sourceTitle.isEmpty ? c.title : "\(c.title) (\(c.sourceTitle))").tag(c.id)
            }
          }
        }
        MenuChoiceRow(
          title: "New event alert",
          selection: Binding(
            get: {
              Preferences.newEventAlertChoices.contains(newEventAlert)
                ? newEventAlert : Preferences.newEventAlert
            }, set: { newEventAlert = $0 }),
          caption: "The alert an event added by Ask starts with. Each event can still be changed.",
          identifier: "settings.newEventAlert"
        ) {
          ForEach(Preferences.newEventAlertChoices, id: \.self) {
            Text(Preferences.newEventAlertLabel($0)).tag($0)
          }
        }
        MenuChoiceRow(
          title: "New event length",
          selection: Binding(
            get: { Preferences.newEventMinutes(stored: newEventMinutes) },
            set: { newEventMinutes = $0 }),
          caption: nil, identifier: "settings.newEventMinutes"
        ) {
          ForEach(Preferences.newEventMinutesChoices, id: \.self) {
            Text(Preferences.newEventMinutesLabel($0)).tag($0)
          }
        }
        .onChange(of: newEventMinutes) { _, value in
          settingChanged(Preferences.newEventMinutesKey, String(value))
        }
        SoundChoiceRow(
          title: "Event sound", sound: $eventSound, tones: AlarmSound.events,
          key: Preferences.eventSoundKey, identifier: "settings.eventSound", chosen: soundChosen)
      } header: {
        Text("Calendar")
      }
    }
  }

  // MARK: - Reminders

  /// Settings > Reminders: where a new reminder goes when nothing else decides.
  package struct RemindersSettingsSection: View {
    package init(
      settingChanged: @escaping @MainActor (String, String) -> Void = { _, _ in },
      interruptionChanged: @escaping @MainActor (String) -> Void = { _ in },
      soundChosen: @escaping @MainActor (String, String) -> Void = { _, _ in }
    ) {
      self.settingChanged = settingChanged
      self.interruptionChanged = interruptionChanged
      self.soundChosen = soundChosen
    }
    private let settingChanged: @MainActor (String, String) -> Void
    private let interruptionChanged: @MainActor (String) -> Void
    private let soundChosen: @MainActor (String, String) -> Void
    @AppStorage(Preferences.reminderSoundKey) private var reminderSound = Preferences.reminderSound
    @AppStorage(Preferences.newReminderListKey) private var chosen = Preferences.newReminderList
    @AppStorage(Preferences.reminderInterruptionKey) private var interruption =
      Preferences.reminderInterruption
    @Query(sort: \OneList.order) private var lists: [OneList]

    package var body: some View {
      Section {
        MenuChoiceRow(
          title: "New reminders go to", selection: $chosen,
          caption:
            "Auto files an Ask reminder in the list it clearly belongs to, else your Inbox, and a quick add in Reminders. A list you choose is used when nothing else decides. Reminders you already have stay where they are.",
          identifier: "settings.newReminderList"
        ) {
          Text("Auto").tag("")
          ForEach(lists.filter { !$0.name.isEmpty && $0.name != "Reminders" }) {
            Text($0.name).tag($0.name)
          }
        }
        NavigationLink {
          QuickPresetSettings(settingChanged: settingChanged)
        } label: {
          Text("Quick-Add Times")
        }
        .accessibilityIdentifier("settings.quickPresets")
        NavigationLink {
          ReminderInterruptionSettings(changed: interruptionChanged)
        } label: {
          LabeledContent(
            "Notifications", value: Preferences.reminderInterruption(stored: interruption).title)
        }
        .accessibilityIdentifier("settings.reminderInterruption")
        SoundChoiceRow(
          title: "Reminder sound", sound: $reminderSound, tones: AlarmSound.reminders,
          key: Preferences.reminderSoundKey, identifier: "settings.reminderSound",
          chosen: soundChosen)
      } header: {
        Text("Reminders")
      }
    }
  }

  /// Settings > AI > AI Changes: whether a clear request is written right away or waits on its card.
  struct AIChangesSettings: View {
    let settingChanged: @MainActor (String, String) -> Void
    @AppStorage(Preferences.aiChangesKey) private var stored = Preferences.aiChanges

    private var choice: Binding<Preferences.AIChanges> {
      Binding(
        get: { Preferences.aiChanges(stored: stored) },
        set: { stored = $0.rawValue })
    }

    var body: some View {
      Form {
        Section {
          Picker("AI Changes", selection: choice) {
            ForEach(Preferences.AIChanges.allCases, id: \.self) {
              Text($0.title).tag($0)
            }
          }
          .pickerStyle(.inline)
          .labelsHidden()
          .accessibilityIdentifier("settings.aiChanges.picker")
        } footer: {
          Text(
            "Apply Directly makes a change you clearly ask for right away, with Undo. Preview First shows it on a card and writes nothing until you tap Add or Apply. Changes that reach other people or a whole series always wait for your tap."
          )
        }
      }
      .navigationTitle("AI Changes")
      .navigationBarTitleDisplayMode(.inline)
      .onChange(of: stored) { _, value in settingChanged(Preferences.aiChangesKey, value) }
    }
  }

  /// Settings > Reminders > Notifications: how much a reminder's notification interrupts.
  struct ReminderInterruptionSettings: View {
    let changed: @MainActor (String) -> Void
    @AppStorage(Preferences.reminderInterruptionKey) private var stored =
      Preferences.reminderInterruption

    private var choice: Binding<Preferences.ReminderInterruption> {
      Binding(
        get: { Preferences.reminderInterruption(stored: stored) },
        set: { stored = $0.rawValue })
    }

    var body: some View {
      Form {
        Section {
          Picker("Notifications", selection: choice) {
            ForEach(Preferences.ReminderInterruption.allCases, id: \.self) {
              Text($0.title).tag($0)
            }
          }
          .pickerStyle(.inline)
          .labelsHidden()
          .accessibilityIdentifier("settings.reminderInterruption.picker")
        } footer: {
          Text(
            "Alarms and Ring as Alarm always ring. Reminders synced with Apple Reminders are alerted by Apple's app, so this doesn't change them."
          )
        }
      }
      .navigationTitle("Notifications")
      .navigationBarTitleDisplayMode(.inline)
      .onChange(of: stored) { _, value in changed(value) }
    }
  }

  /// Settings > Reminders > Quick-Add Times: the four times on the quick-add grid's first row. Rows keep
  /// their place while you edit, so one doesn't jump under your finger; the grid always shows them in time order.
  struct QuickPresetSettings: View {
    let settingChanged: @MainActor (String, String) -> Void
    @AppStorage(Preferences.quickPresetsKey) private var stored = Preferences.quickPresets
    @State private var minutes: [Int] = []

    private static let reference = Date(timeIntervalSinceReferenceDate: 0)

    private func time(at index: Int) -> Binding<Date> {
      Binding(
        get: {
          let minute = minutes[index]
          return Calendar.current.date(
            bySettingHour: minute / 60, minute: minute % 60, second: 0, of: Self.reference)
            ?? Self.reference
        },
        set: { date in
          let c = Calendar.current.dateComponents([.hour, .minute], from: date)
          minutes[index] = (c.hour ?? 0) * 60 + (c.minute ?? 0)
          stored = QuickTime.storedPresets(minutes)
        })
    }

    var body: some View {
      Form {
        Section {
          ForEach(minutes.indices, id: \.self) { index in
            DatePicker(
              "Time \(index + 1)", selection: time(at: index), displayedComponents: .hourAndMinute
            )
            .accessibilityIdentifier("settings.quickPreset.\(index)")
          }
        } footer: {
          Text("The four times at the top of quick add, shown earliest first.")
        }
        Section {
          Button("Reset to Defaults") {
            stored = Preferences.quickPresets
            minutes = QuickTime.presetMinutes(stored: stored)
          }
          .accessibilityIdentifier("settings.quickPresets.reset")
        }
      }
      .navigationTitle("Quick-Add Times")
      .navigationBarTitleDisplayMode(.inline)
      .onAppear { minutes = QuickTime.presetMinutes(stored: stored).sorted() }
      .onChange(of: stored) { _, value in
        settingChanged(Preferences.quickPresetsKey, value.isEmpty ? "default" : value)
      }
    }
  }

  // MARK: - Alarms

  /// Settings > Alarms: what a new alarm starts with. Alarms you already have keep their own.
  package struct AlarmsSettingsSection: View {
    package init(soundChosen: @escaping @MainActor (String, String) -> Void = { _, _ in }) {
      self.soundChosen = soundChosen
    }
    private let soundChosen: @MainActor (String, String) -> Void
    @AppStorage(Preferences.newAlarmSnoozeKey) private var snooze = Preferences.newAlarmSnooze
    @AppStorage(Preferences.newAlarmSoundKey) private var sound = Preferences.newAlarmSound

    package var body: some View {
      Section {
        MenuChoiceRow(
          title: "Snooze length",
          selection: Binding(
            get: { AlarmPlan.snoozeMinutes(nearest: snooze) }, set: { snooze = $0 }),
          caption: nil, identifier: "settings.newAlarmSnooze"
        ) {
          ForEach(AlarmPlan.snoozeChoices, id: \.self) { Text("\($0) min").tag($0) }
        }
        SoundChoiceRow(
          title: "Sound", sound: $sound, tones: AlarmSound.alarms,
          key: Preferences.newAlarmSoundKey, identifier: "settings.newAlarmSound",
          chosen: soundChosen)
      } header: {
        Text("Alarms")
      } footer: {
        Text(
          "What a new alarm starts with. The sound follows the last one you chose for an alarm, and alarms you already have keep theirs."
        )
      }
    }
  }

  /// A Default + tones menu that plays the tone the user picks.
  struct SoundChoiceRow: View {
    let title: String
    @Binding var sound: String
    let tones: [AlarmSound]
    let key: String
    let identifier: String
    let chosen: @MainActor (String, String) -> Void

    var body: some View {
      MenuChoiceRow(
        title: title,
        selection: Binding(
          get: { sound },
          set: {
            sound = $0
            chosen(key, $0)
          }),
        caption: nil, identifier: identifier
      ) {
        Text("Default").tag("")
        ForEach(tones) { Text($0.name).tag($0.name) }
      }
    }
  }

  // MARK: - Smart Lists

  /// Isolated Reminders Smart Lists section so toggling or reordering a smart list never re-renders other Settings sections.
  struct SmartListsSettingsSection: View {
    @AppStorage(SmartListLayout.orderKey) private var smartOrder = ""
    @AppStorage(SmartListLayout.hiddenKey) private var smartHidden = ""

    var body: some View {
      let layout = SmartListLayout(order: smartOrder, hidden: smartHidden)
      Section {
        ForEach(layout.order) { smart in
          Toggle(
            isOn: Binding(
              get: { !layout.hidden.contains(smart) },
              set: { shown in
                var l = SmartListLayout(order: smartOrder, hidden: smartHidden)
                if shown { l.hidden.remove(smart) } else { l.hidden.insert(smart) }
                smartHidden = l.hiddenString
              }
            )
          ) {
            HStack(spacing: 12) {
              ListGlyph(color: smart.color, symbol: smart.symbol, size: 28)
              Text(smart.title)
            }
          }
          .accessibilityIdentifier("smartToggle.\(smart.rawValue)")
        }
        .onMove { from, to in
          var l = SmartListLayout(order: smartOrder, hidden: smartHidden)
          l.order.move(fromOffsets: from, toOffset: to)
          smartOrder = l.orderString
        }
      } header: {
        Text("Reminders Smart Lists")
      } footer: {
        Text("Shown at the top of Reminders. Press and hold one, then drag, to change the order.")
      }
    }
  }

  // MARK: - AI

  /// Isolated Settings > AI section so toggling AI options never re-renders other Settings sections.
  struct AISettingsSection: View {
    @AppStorage(SettingsKey.autoArchiveChats) private var autoArchiveChats = true
    @AppStorage(Preferences.aiChangesKey) private var aiChanges = Preferences.aiChanges
    let settingChanged: @MainActor (String, String) -> Void

    var body: some View {
      Section {
        NavigationLink("Luna AI") { AIAccountView() }
        NavigationLink {
          OfflineModelSettingsView()
        } label: {
          LabeledContent("Offline AI Model", value: OfflineModelController.shared.state.statusLabel)
        }
        .accessibilityIdentifier("settings.offlineModel")
        NavigationLink {
          AIChangesSettings(settingChanged: settingChanged)
        } label: {
          LabeledContent("AI Changes", value: Preferences.aiChanges(stored: aiChanges).title)
        }
        .accessibilityIdentifier("settings.aiChanges")
        ExplainedToggle(
          title: "Archive finished chats", isOn: $autoArchiveChats,
          caption:
            "A chat moves to Archived a week after its last message, or an hour after everything it added is done. Archived chats stay in the sidebar under Archived."
        )
      } header: {
        Text("AI")
      }
    }
  }

  // MARK: - Activity

  /// Isolated Settings > Activity section so toggling Activity pause never re-renders other Settings sections.
  struct ActivitySettingsSection: View {
    @AppStorage(ActivitySettings.pausedKey) private var activityPaused = false
    let activityData: @MainActor () -> AnyView

    var body: some View {
      Section {
        NavigationLink {
          activityData()
        } label: {
          HStack {
            Label("Activity data", systemImage: "clock.arrow.circlepath")
            Spacer()
            Text(activityPaused ? "Paused" : "On").foregroundStyle(.secondary)
          }
        }
        .performanceControlledNavigation("settings.activityData") {
          activityData()
        } label: {
          HStack {
            Label("Activity data", systemImage: "clock.arrow.circlepath")
            Spacer()
            Text(activityPaused ? "Paused" : "On").foregroundStyle(.secondary)
          }
        }
        .accessibilityIdentifier("settings.activityData")
      } header: {
        Text("Activity")
      } footer: {
        Text(
          "Today keeps a record of changes and AI decisions, only on this iPhone. See what is recorded, pause it, export it or clear it."
        )
      }
    }
  }

#endif
