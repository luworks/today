#if os(iOS)
  import Foundation
  import SwiftData
  import TodayCore
  import TodayData
  import TodayPlatform
  import TodayShared
  import UserNotifications

  /// Local notifications for timed tasks and events: one per item, with Done / Snooze / Tomorrow actions.
  /// One alert per item: an item that Apple already alerts for (a synced reminder's due time) or that rings as an alarm
  /// (AlarmKit) gets no notification from us. Snoozing only moves the reminder, never the task;
  /// stopping a reminder never completes the task (only Done does).
  @MainActor
  package final class Reminders: NSObject, NotificationService, UNUserNotificationCenterDelegate {

    package static let taskCategory = "ONE_TASK"
    package static let eventCategory = "ONE_EVENT"
    package enum Action: String {
      case done = "DONE"
      case snooze10 = "SNOOZE_10"
      case snooze60 = "SNOOZE_60"
      case tomorrow = "TOMORROW"
    }

    /// iOS keeps at most 64 pending requests per app.
    package static let maxPending = 60
    private static let snoozePrefix = "snooze-"

    private let center: UNUserNotificationCenter
    private let alarms: any AlarmService
    private let reminders: any ReminderService
    private let ledger: Ledger
    private let runtime: PlannerRuntime
    private let defaults: UserDefaults

    package init(
      center: UNUserNotificationCenter, alarms: any AlarmService, reminders: any ReminderService,
      ledger: Ledger, runtime: PlannerRuntime, defaults: UserDefaults
    ) {
      self.center = center
      self.alarms = alarms
      self.reminders = reminders
      self.ledger = ledger
      self.runtime = runtime
      self.defaults = defaults
      super.init()
    }

    package func dispose() {
      disposed = true
      if center.delegate === self { center.delegate = nil }
      container = nil
    }
    private var container: ModelContainer?
    private var disposed = false
    private var isResyncing = false
    private var resyncAgain = false
    private static let idEncoder = JSONEncoder()
    private static let idDecoder = JSONDecoder()

    package func configure(_ container: ModelContainer) {
      guard !disposed, self.container == nil else { return }
      self.container = container
      center.delegate = self
      let done = UNNotificationAction(identifier: Action.done.rawValue, title: "Done", options: [])
      let s10 = UNNotificationAction(
        identifier: Action.snooze10.rawValue, title: "Snooze 10 min", options: [])
      let s60 = UNNotificationAction(
        identifier: Action.snooze60.rawValue, title: "Snooze 1 hour", options: [])
      let tomorrow = UNNotificationAction(
        identifier: Action.tomorrow.rawValue, title: "Move to tomorrow", options: [])
      var categories: Set<UNNotificationCategory> = [
        UNNotificationCategory(
          identifier: "TODAY_REMINDER_OFF", actions: [done, tomorrow], intentIdentifiers: [])
      ]
      for minutes in AlarmPlan.snoozeChoices {
        categories.insert(
          UNNotificationCategory(
            identifier: "TODAY_REMINDER_\(minutes)",
            actions: [
              done,
              UNNotificationAction(
                identifier: "SNOOZE_CUSTOM", title: "Snooze \(minutes) min", options: []), tomorrow,
            ], intentIdentifiers: []))
      }
      categories.formUnion([
        UNNotificationCategory(
          identifier: Self.taskCategory, actions: [done, s10, s60, tomorrow], intentIdentifiers: []),
        UNNotificationCategory(
          identifier: Self.eventCategory, actions: [s10], intentIdentifiers: []),
      ])
      center.setNotificationCategories(categories)
    }

    // MARK: Permission

    package func authorizationStatus() async -> UNAuthorizationStatus {
      await center.notificationSettings().authorizationStatus
    }

    @discardableResult
    package func requestPermission() async -> Bool {
      guard !disposed else { return false }
      let granted =
        (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
      await resync()
      return granted
    }

    // MARK: Scheduling

    /// Rebuilds all pending reminders from the current data. Coalesces overlapping calls and diffs pending requests.
    package func resync() async {
      guard !disposed, container != nil else { return }
      if isResyncing {
        resyncAgain = true
        return
      }
      isResyncing = true
      defer { isResyncing = false }
      repeat {
        resyncAgain = false
        await performResync()
      } while resyncAgain && !disposed && !Task.isCancelled
    }

    private func performResync() async {
      guard !disposed, let context = container?.mainContext else { return }
      let status = await authorizationStatus()
      guard status == .authorized || status == .provisional else { return }

      let now = runtime.now()
      guard !disposed, !Task.isCancelled else { return }
      let horizon = now.addingTimeInterval(14 * 24 * 3600)
      let tasks =
        (try? context.fetch(FetchDescriptor<OneTask>(predicate: #Predicate { !$0.isDone }))) ?? []
      let eventDescriptor = FetchDescriptor<OneEvent>(
        predicate: #Predicate { $0.reminderOffsetMinutes != nil })
      let events = (try? context.fetch(eventDescriptor)) ?? []

      // "Ring as alarm" replaces the notification when AlarmKit can ring it; otherwise the notification is the fallback.
      let rings = alarms.authorization == .authorized
      let choice = Preferences.reminderInterruption(defaults)
      var eventTimeStyle = Date.FormatStyle(date: .omitted, time: .shortened)
      eventTimeStyle.locale = runtime.locale
      eventTimeStyle.calendar = runtime.calendar
      eventTimeStyle.timeZone = runtime.calendar.timeZone

      var requests: [(Date, UNNotificationRequest)] = []
      for task in tasks {
        guard let fire = plannerReminderDate(task, runtime: runtime), fire > now, fire < horizon
        else { continue }
        if rings, task.ringsAsAlarm { continue }
        // A synced reminder with only a due time is alerted by Apple Reminders itself; ours would be a duplicate.
        if task.externalID != nil { continue }
        let delivery = ReminderPlan.delivery(choice, isAlarmFallback: task.ringsAsAlarm)
        guard let level = Self.level(delivery) else { continue }
        let id = Self.key(task.persistentModelID)
        let when = task.due.map { "Due " + plannerDayLabel($0, runtime: runtime) } ?? ""
        let alert = ReminderAlert(rawValue: task.reminderAlert)
        requests.append(
          (
            fire,
            request(
              id: "\(id)#0", title: task.title, body: when,
              category: alert?.category ?? Self.taskCategory,
              key: id, at: fire, alert: alert, level: level)
          ))
      }
      for event in events {
        guard let fire = plannerReminderDate(event, runtime: runtime), fire > now, fire < horizon
        else { continue }
        if rings, event.ringsAsAlarm { continue }
        let id = Self.key(event.persistentModelID)
        let body = event.start.formatted(eventTimeStyle) + " · \(event.durationMinutes) min"
        requests.append(
          (
            fire,
            request(
              id: "\(id)#0", title: event.title, body: body, category: Self.eventCategory, key: id,
              at: fire)
          ))
      }

      let pending = await center.pendingNotificationRequests()
      let fallbacks = rings ? [] : Set(tasks.filter(\.ringsAsAlarm).map(\.persistentModelID))
      let openTaskIDs = Set(tasks.map(\.persistentModelID))
      let eventIDs = Set(events.map(\.persistentModelID))
      var snoozed: [UNNotificationRequest] = []
      var dropped: [String] = []
      var pendingNonSnooze: [String: UNNotificationRequest] = [:]
      for req in pending {
        guard req.identifier.hasPrefix(Self.snoozePrefix) else {
          pendingNonSnooze[req.identifier] = req
          continue
        }
        let id = (req.content.userInfo["key"] as? String).flatMap(Self.identifier(from:))
        // A snoozed event isn't a reminder; drop it only if the event was deleted.
        guard req.content.categoryIdentifier != Self.eventCategory else {
          if let id, !eventIDs.contains(id) {
            dropped.append(req.identifier)
          } else {
            snoozed.append(req)
          }
          continue
        }
        if let id, !openTaskIDs.contains(id) {
          dropped.append(req.identifier)
          continue
        }
        let delivery = ReminderPlan.delivery(
          choice, isAlarmFallback: id.map { fallbacks.contains($0) } ?? false)
        guard let level = Self.level(delivery) else {
          dropped.append(req.identifier)
          continue
        }
        snoozed.append(req)
        if req.content.interruptionLevel != level,
          let content = req.content.mutableCopy() as? UNMutableNotificationContent
        {
          content.interruptionLevel = level
          try? await center.add(
            UNNotificationRequest(
              identifier: req.identifier, content: content, trigger: req.trigger))
        }
      }

      let desired = requests.sorted(by: { $0.0 < $1.0 }).prefix(
        max(0, Self.maxPending - snoozed.count)
      ).map(\.1)
      let desiredIDs = Set(desired.map(\.identifier))
      let staleIDs = pendingNonSnooze.keys.filter { !desiredIDs.contains($0) }
      let toRemove = dropped + staleIDs
      if !toRemove.isEmpty {
        center.removePendingNotificationRequests(withIdentifiers: toRemove)
      }
      for r in desired {
        if let existing = pendingNonSnooze[r.identifier], Self.matches(existing, r) {
          continue
        }
        try? await center.add(r)
      }
      let startOfToday = runtime.calendar.startOfDay(for: now)
      try? await center.setBadgeCount(
        tasks.filter { $0.due.map { $0 < startOfToday } ?? false }.count)
    }

    private static func matches(_ existing: UNNotificationRequest, _ desired: UNNotificationRequest)
      -> Bool
    {
      let a = existing.content
      let b = desired.content
      guard a.title == b.title,
        a.body == b.body,
        a.categoryIdentifier == b.categoryIdentifier,
        a.interruptionLevel == b.interruptionLevel,
        a.sound == b.sound
      else { return false }
      guard let ta = existing.trigger as? UNCalendarNotificationTrigger,
        let tb = desired.trigger as? UNCalendarNotificationTrigger
      else { return false }
      return ta.repeats == tb.repeats && ta.dateComponents == tb.dateComponents
    }

    private func request(
      id: String, title: String, body: String, category: String, key: String, at date: Date,
      alert: ReminderAlert? = nil, level: UNNotificationInterruptionLevel = .timeSensitive
    ) -> UNNotificationRequest {
      let content = UNMutableNotificationContent()
      content.title = title
      content.body = body
      let name = Preferences.notificationSoundName(
        isEvent: category == Self.eventCategory, own: alert?.sound, defaults)
      content.sound = AlarmSound.named(name)?.notificationSound ?? .default
      content.categoryIdentifier = category
      content.threadIdentifier = key
      content.userInfo = ["key": key]
      content.interruptionLevel = level
      let parts = runtime.calendar.dateComponents(
        [.year, .month, .day, .hour, .minute, .second], from: date)
      return UNNotificationRequest(
        identifier: id, content: content,
        trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false))
    }

    private static func level(_ delivery: ReminderPlan.Delivery) -> UNNotificationInterruptionLevel?
    {
      switch delivery {
      case .timeSensitive: .timeSensitive
      case .active: .active
      case .skip: nil
      }
    }

    private static func key(_ id: PersistentIdentifier) -> String {
      (try? idEncoder.encode(id)).map { $0.base64EncodedString() } ?? UUID().uuidString
    }

    private static func identifier(from key: String) -> PersistentIdentifier? {
      Data(base64Encoded: key).flatMap {
        try? idDecoder.decode(PersistentIdentifier.self, from: $0)
      }
    }

    // MARK: Notification delegate

    package nonisolated func userNotificationCenter(
      _ center: UNUserNotificationCenter,
      willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
      [.banner, .sound, .list]
    }

    package nonisolated func userNotificationCenter(
      _ center: UNUserNotificationCenter,
      didReceive response: UNNotificationResponse
    ) async {
      let action = response.actionIdentifier
      let content = response.notification.request.content
      let key = content.userInfo["key"] as? String ?? ""
      let title = content.title
      let body = content.body
      let category = content.categoryIdentifier
      await handle(action: action, key: key, title: title, body: body, category: category)
    }

    private func handle(action: String, key: String, title: String, body: String, category: String)
      async
    {
      guard !disposed else { return }
      let snoozedTask = Self.identifier(from: key).flatMap {
        container?.mainContext.model(for: $0) as? OneTask
      }
      let alert = snoozedTask.flatMap { ReminderAlert(rawValue: $0.reminderAlert) }
      let customFire =
        action == "SNOOZE_CUSTOM"
        ? alert?.snoozeMinutes.map { runtime.now().addingTimeInterval(Double($0 * 60)) } : nil
      if let fire = customFire ?? ReminderPlan.snoozed(action, now: runtime.now()) {
        // An event's snooze stays as it was; a reminder's follows the setting.
        let delivery: ReminderPlan.Delivery =
          category == Self.eventCategory
          ? .timeSensitive
          : ReminderPlan.delivery(
            Preferences.reminderInterruption(defaults),
            isAlarmFallback: snoozedTask?.ringsAsAlarm == true
              && alarms.authorization != .authorized)
        guard let level = Self.level(delivery) else {
          await clearDelivered(key: key)
          return
        }
        let r = request(
          id: Self.snoozePrefix + runtime.nextID().uuidString, title: title, body: body,
          category: category, key: key, at: fire, alert: alert, level: level)
        do { try await center.add(r) } catch { return }
        await clearDelivered(key: key)
        return
      }

      guard !disposed, let context = container?.mainContext, let id = Self.identifier(from: key)
      else { return }
      guard let task = context.model(for: id) as? OneTask else { return }
      switch Action(rawValue: action) {
      case .done:
        if !task.isDone {
          TaskActions.toggleDone(
            task, context: context, toast: nil, reminders: reminders, ledger: ledger,
            runtime: runtime, channel: .notification)
        }
      case .tomorrow:
        let cal = runtime.calendar
        // Tomorrow, at the same time of day (a date-only reminder stays date-only).
        let time = task.due.map { cal.dateComponents([.hour, .minute], from: $0) }
        let new = cal.date(byAdding: .day, value: 1, to: runtime.now()).flatMap {
          cal.date(
            bySettingHour: time?.hour ?? 0, minute: time?.minute ?? 0, second: 0, of: $0)
        }
        TaskActions.setDue(
          task, to: new, context: context, ledger: ledger, channel: .notification)
      default:
        return
      }
      try? context.save()
      await clearDelivered(key: key)
      await removeSnoozes(key: key)
      await resync()
    }

    private func clearDelivered(key: String) async {
      let delivered = await center.deliveredNotifications()
      center.removeDeliveredNotifications(
        withIdentifiers:
          delivered
          .filter { $0.request.content.userInfo["key"] as? String == key }
          .map(\.request.identifier))
    }

    private func removeSnoozes(key: String) async {
      let pending = await center.pendingNotificationRequests()
      center.removePendingNotificationRequests(
        withIdentifiers:
          pending
          .filter { $0.content.userInfo["key"] as? String == key }
          .map(\.identifier))
    }
  }

  /// Runtime-aware equivalents of the persisted models' notification projections. No schema is changed.
  @MainActor
  package func plannerReminderDate(_ task: OneTask, runtime: PlannerRuntime) -> Date? {
    guard let offset = task.reminderOffsetMinutes else { return nil }
    let timedDue = task.due.flatMap { due -> Date? in
      runtime.calendar.dateComponents([.hour, .minute], from: due)
        == DateComponents(hour: 0, minute: 0) ? nil : due
    }
    return timedDue?.addingTimeInterval(TimeInterval(-offset * 60))
  }

  @MainActor
  package func plannerReminderDate(_ event: OneEvent, runtime: PlannerRuntime) -> Date? {
    guard let offset = event.reminderOffsetMinutes else { return nil }
    let start = runtime.now().addingTimeInterval(-60)
    guard var next = event.nextStart(after: start, calendar: runtime.calendar) else { return nil }
    if event.isAllDay {
      next = runtime.calendar.date(bySettingHour: 9, minute: 0, second: 0, of: next) ?? next
    }
    return next.addingTimeInterval(TimeInterval(-offset * 60))
  }

#endif
