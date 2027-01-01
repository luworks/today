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
  import UIKit
  import UserNotifications

  /// Settings is its own screen (opened from the sidebar). Each screen's options live here, not in the sidebar;
  /// the destructive "Delete All Data" is the last row and needs two confirmations.
  package struct SettingsView: View {
    /// SceneCatalog selects the same production sections rather than recreating their controls.
    package enum Selection: Equatable {
      case all, appearance, apple, today, calendar, reminders, smartLists, alarms, holidays, ai,
        activity, about, data
    }

    private let selection: Selection
    private let calendar: any CalendarService
    private let reminders: any ReminderService
    private let notifications: any NotificationService
    private let alarms: any AlarmService
    private let soundPreview: any SoundPreviewing
    private let ledger: Ledger
    private let openSettings: @MainActor () -> Void
    private let rewriteWidgets: @MainActor () -> Void
    private let diagnostics: LocalDiagnostics
    private let calendars: @MainActor () -> AnyView
    private let holidays: @MainActor () -> AnyView
    private let activityData: @MainActor () -> AnyView
    private let exportDiagnostics: @MainActor () throws -> URL
    private let shareDiagnostics: @MainActor (URL) -> AnyView
    private let reset: @MainActor (ModelContext) -> Void
    /// Debug builds only: the alarm wheel lab (Developer section).
    private let wheelLab: (@MainActor () -> AnyView)?

    package init(
      selection: Selection = .all,
      calendar: any CalendarService, reminders: any ReminderService,
      notifications: any NotificationService,
      alarms: any AlarmService, soundPreview: any SoundPreviewing, ledger: Ledger,
      openSettings: @escaping @MainActor () -> Void,
      rewriteWidgets: @escaping @MainActor () -> Void,
      diagnostics: LocalDiagnostics,
      exportDiagnostics: @escaping @MainActor () throws -> URL,
      calendars: @escaping @MainActor () -> AnyView,
      holidays: @escaping @MainActor () -> AnyView,
      activityData: @escaping @MainActor () -> AnyView,
      shareDiagnostics: @escaping @MainActor (URL) -> AnyView,
      reset: @escaping @MainActor (ModelContext) -> Void,
      wheelLab: (@MainActor () -> AnyView)? = nil
    ) {
      self.alarms = alarms
      self.soundPreview = soundPreview
      self.ledger = ledger
      self.openSettings = openSettings
      self.rewriteWidgets = rewriteWidgets
      self.selection = selection
      self.calendar = calendar
      self.reminders = reminders
      self.notifications = notifications
      self.diagnostics = diagnostics
      self.exportDiagnostics = exportDiagnostics
      self.calendars = calendars
      self.holidays = holidays
      self.activityData = activityData
      self.shareDiagnostics = shareDiagnostics
      self.reset = reset
      self.wheelLab = wheelLab
      _systemColorScheme = State(initialValue: Self.currentSystemColorScheme())
      _calendarOn = State(initialValue: calendar.isOn)
      _remindersOn = State(initialValue: reminders.isConnected)
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context

    @AppStorage(Appearance.storageKey) private var appearance = Appearance.default.rawValue

    @State private var systemColorScheme: ColorScheme
    @State private var systemAppearanceObservation: (UIWindowScene, any UITraitChangeRegistration)?
    @State private var calendarOn: Bool
    @State private var remindersOn: Bool
    @State private var notificationStatus: UNAuthorizationStatus = .notDetermined
    @State private var showsCalendars = false
    @State private var diagnosticExport: DiagnosticExport?
    @State private var diagnosticExportFailed = false
    @State private var askingFirst = false
    @State private var askingSecond = false

    package var body: some View {
      NavigationStack {
        Form {
          if includes(.appearance) { appearanceSection }
          if includes(.apple) { appleSection }
          if includes(.today) {
            TodaySettingsSection(
              upNextChanged: { on in
                ledger.activity.record(ActivityEvents.upNextSetting(on: on))
                rewriteWidgets()
              },
              upNextOptionChanged: { key, value in
                recordSetting(key, value)
                rewriteWidgets()
              },
              settingChanged: recordSetting,
              rewriteWidgets: rewriteWidgets)
          }
          if includes(.calendar) {
            CalendarSettingsSection(
              calendars: calendar.calendars(), settingChanged: recordSetting,
              soundChosen: soundChosen)
          }
          if includes(.reminders) {
            RemindersSettingsSection(
              settingChanged: recordSetting,
              interruptionChanged: { value in
                recordSetting(Preferences.reminderInterruptionKey, value)
                Task { await notifications.resync() }
              }, soundChosen: soundChosen)
          }
          if includes(.smartLists) { SmartListsSettingsSection() }
          if includes(.alarms) { AlarmsSettingsSection(soundChosen: soundChosen) }
          if includes(.holidays) { holidaysSection }
          if includes(.ai) { AISettingsSection(settingChanged: recordSetting) }
          if includes(.activity) { ActivitySettingsSection(activityData: activityData) }
          if selection == .all { BackupSettingsSection() }
          #if DEBUG
            if selection == .all, let wheelLab { developerSection(wheelLab) }
          #endif
          if includes(.about) { aboutSection }
          if includes(.data) { dataSection }
        }
        .performanceDestination("settings")
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        .task {
          ledger.flush(context)
          notificationStatus = await notifications.authorizationStatus()
        }
        .onChange(of: calendarOn) { _, on in
          guard on != calendar.isOn else { return }
          Task {
            await calendar.setEnabled(on)
            calendarOn = calendar.isOn  // stays off if access was refused
          }
        }
        .onChange(of: remindersOn) { _, on in
          guard on != reminders.isConnected else { return }
          Task {
            if on { await reminders.connect() } else { reminders.disconnect() }
            remindersOn = reminders.isConnected
          }
        }
        .confirmationDialog(
          "Delete all data stored in Today?", isPresented: $askingFirst, titleVisibility: .visible
        ) {
          Button("Continue…", role: .destructive) { askingSecond = true }
          Button("Cancel", role: .cancel) {}
        } message: {
          Text(
            "This deletes the reminders, events, alarms, lists and Activity Today keeps on this device. It can't be undone."
          )
        }
        .sheet(isPresented: $showsCalendars) {
          calendars().performanceDestination("settings.calendars")
        }
        .sheet(item: $diagnosticExport) { export in
          shareDiagnostics(export.url)
        }
        .alert("Couldn’t export diagnostics", isPresented: $diagnosticExportFailed) {
          Button("OK", role: .cancel) {}
        } message: {
          Text("Please try again.")
        }
        .sheet(isPresented: $askingSecond) {
          DeleteDataConfirmation {
            reset(context)
            dismiss()
          }
        }
      }
      // Update the open sheet without retaining a presentation-level override when returning to System.
      .environment(\.colorScheme, Appearance(stored: appearance).colorScheme ?? systemColorScheme)
      .onAppear {
        guard let scene = Self.activeWindowScene() else { return }
        let latest: ColorScheme =
          scene.traitCollection.userInterfaceStyle == .dark ? .dark : .light
        if systemColorScheme != latest { systemColorScheme = latest }
        let registration = scene.registerForTraitChanges([UITraitUserInterfaceStyle.self]) {
          (scene: UIWindowScene, _: UITraitCollection) in
          systemColorScheme = scene.traitCollection.userInterfaceStyle == .dark ? .dark : .light
        }
        systemAppearanceObservation = (scene, registration)
      }
      .onDisappear {
        soundPreview.stop()
        if let (scene, registration) = systemAppearanceObservation {
          scene.unregisterForTraitChanges(registration)
          systemAppearanceObservation = nil
        }
      }
    }

    private static func activeWindowScene() -> UIWindowScene? {
      let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
      return scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
    }

    private static func currentSystemColorScheme() -> ColorScheme {
      activeWindowScene()?.traitCollection.userInterfaceStyle == .dark ? .dark : .light
    }

    private func soundChosen(_ key: String, _ name: String) {
      recordSetting(key, name.isEmpty ? "default" : name)
      if let tone = AlarmSound.named(name) { soundPreview.play(tone) } else { soundPreview.stop() }
      if key != Preferences.newAlarmSoundKey { Task { await notifications.resync() } }
    }

    private func recordSetting(_ key: String, _ value: String) {
      ledger.activity.record(ActivityEvents.settingChanged(key: key, value: value))
    }

    private func includes(_ section: Selection) -> Bool {
      selection == .all || selection == section
    }

    private var appearanceSection: some View {
      Section {
        AppearanceSettingsRow()
        TodayButtonColorRow()
      }
    }

    private var appleSection: some View {
      Section {
        Toggle(isOn: $calendarOn) { Label("Apple Calendar", systemImage: "calendar") }
        Toggle(isOn: $remindersOn) { Label("Apple Reminders", systemImage: "checklist") }
        Button {
          PerformanceTrace.shared.beginPage("settings.calendars")
          showsCalendars = true
        } label: {
          HStack {
            Label("Calendars", systemImage: "calendar.badge.checkmark")
            Spacer()
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(
              .tertiary)
          }
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Choose which calendars show in Today")
        statusRow(
          title: "Alarms", icon: "alarm",
          value: alarms.isAvailable
            ? (alarms.authorization == .denied ? "Not allowed" : "Allowed") : "Needs iOS 26",
          showsSettings: alarms.authorization == .denied)
        statusRow(
          title: "Notifications", icon: "bell.badge",
          value: notificationStatus == .authorized || notificationStatus == .provisional
            ? "Allowed"
            : (notificationStatus == .denied ? "Not allowed" : "Off"),
          showsSettings: notificationStatus == .denied,
          turnOn: notificationStatus == .notDetermined
            ? {
              Task {
                _ = await notifications.requestPermission()
                notificationStatus = await notifications.authorizationStatus()
              }
            } : nil)
      } header: {
        Text("Apple Calendar, Reminders and Alarms")
      } footer: {
        Text(
          "Today shows your Apple Calendar events and Apple Reminders next to your alarms. Your data stays in Apple's apps; Today does not send it anywhere."
        )
      }
    }

    private var holidaysSection: some View {
      Section {
        NavigationLink {
          holidays().performanceDestination("settings.holidays")
        } label: {
          Label("Holidays in Year", systemImage: "flag")
        }
        .performanceControlledNavigation("settings.holidays") {
          holidays().performanceDestination("settings.holidays")
        } label: {
          Label("Holidays in Year", systemImage: "flag")
        }
        .accessibilityIdentifier("settings.yearHolidays")
      } header: {
        Text("Calendar")
      } footer: {
        Text("Which holidays and festivals the Year view marks.")
      }
    }

    #if DEBUG
      private func developerSection(_ wheelLab: @escaping @MainActor () -> AnyView) -> some View {
        Section {
          NavigationLink {
            wheelLab()
          } label: {
            Label("Alarm wheel lab", systemImage: "dial.medium")
          }
          .accessibilityIdentifier("settings.wheelLab")
        } header: {
          Text("Developer")
        } footer: {
          Text("Debug builds only. Compares alarm time pickers; never creates an alarm.")
        }
      }
    #endif

    private var aboutSection: some View {
      Section {
        LabeledContent("Version", value: Self.version)
        if let url = URL(string: "https://github.com/luworks/today/blob/main/PRIVACY.md") {
          Link("Privacy Policy", destination: url)
        }
        Button("Export diagnostics") {
          do {
            diagnosticExport = DiagnosticExport(url: try exportDiagnostics())
          } catch {
            diagnosticExportFailed = true
          }
        }
        .accessibilityIdentifier("settings.exportDiagnostics")
      } header: {
        Text("About")
      }
    }

    private var dataSection: some View {
      // Last, on purpose: nothing destructive sits anywhere else in the app.
      Section {
        Button(role: .destructive) {
          askingFirst = true
        } label: {
          Text("Delete All Data…")
        }
      } header: {
        Text("Data")
      } footer: {
        Text(
          "Clears what Today stores on this device. Your Apple Calendar and Apple Reminders are not changed."
        )
      }
    }

    private func statusRow(
      title: String, icon: String, value: String, showsSettings: Bool, turnOn: (() -> Void)? = nil
    ) -> some View {
      HStack {
        Label(title, systemImage: icon)
        Spacer()
        if let turnOn {
          Button("Turn On", action: turnOn).font(.subheadline)
        } else if showsSettings {
          Button("Open Settings") {
            openSettings()
          }
          .font(.subheadline)
        } else {
          Text(value).foregroundStyle(.secondary)
        }
      }
    }

    private struct DiagnosticExport: Identifiable {
      let id = UUID()
      let url: URL
    }

    private static var version: String {
      let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
      let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
      return "\(v) (\(b))"
    }
  }

  /// Second confirmation: the user must type DELETE before the button works.
  package struct DeleteDataConfirmation: View {
    package init(onConfirm: @escaping () -> Void) { self.onConfirm = onConfirm }
    @Environment(\.dismiss) private var dismiss
    var onConfirm: () -> Void
    @State private var typed = ""
    @FocusState private var focused: Bool

    package var body: some View {
      NavigationStack {
        Form {
          Section {
            Text(
              "Everything Today stores on this device will be deleted: reminders, events, alarms and lists. Apple Calendar and Apple Reminders are not touched."
            )
            TextField("Type DELETE to confirm", text: $typed)
              .textInputAutocapitalization(.characters)
              .autocorrectionDisabled()
              .focused($focused)
          }
          Section {
            Button("Delete All Data", role: .destructive) {
              OfflineModelController.shared.deleteModel()
              onConfirm()
              dismiss()
            }
            .disabled(typed.trimmingCharacters(in: .whitespaces).uppercased() != "DELETE")
          }
        }
        .navigationTitle("Are you sure?")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        .onAppear { focused = true }
      }
      .presentationDetents([.medium])
    }
  }

#endif
