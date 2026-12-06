#if os(iOS)
  import Foundation
  import SwiftData
  import TodayCore
  import TodayData
  import TodayPlatform
  import TodayShared

  /// Archives conversations that are finished (rule: `ConversationHistory.shouldAutoArchive`). Runs when the sidebar opens.
  /// Off in Settings ("Archive finished chats").
  @MainActor
  package enum ChatAutoArchive {
    private static var lastRunAt: Date?
    private static var lastRunContext: ObjectIdentifier?

    package static func run(_ context: ModelContext, now: Date = .now, force: Bool = false) {
      guard UserDefaults.standard.object(forKey: SettingsKey.autoArchiveChats) as? Bool ?? true
      else { return }
      let contextID = ObjectIdentifier(context)
      if !force, lastRunContext == contextID, let lastRunAt {
        let elapsed = now.timeIntervalSince(lastRunAt)
        if elapsed >= 0, elapsed < 60 { return }
      }
      lastRunAt = now
      lastRunContext = contextID
      let open =
        (try? context.fetch(FetchDescriptor<ChatThread>(predicate: #Predicate { !$0.archived })))
        ?? []
      let idleLimit = Double(ConversationHistory.autoArchiveIdleDays) * 86_400
      var changed = false
      for thread in open {
        let idle = now.timeIntervalSince(thread.updatedAt)
        if idle >= idleLimit {
          thread.archived = true
          changed = true
          continue
        }
        if idle < 3600 || thread.itemsData.isEmpty { continue }
        let items = thread.items
        if !items.isEmpty, items.allSatisfy({ isSettled($0, in: context, now: now) }) {
          thread.archived = true
          changed = true
        }
      }
      if changed { try? context.save() }
    }

    /// Done with: a reminder completed or deleted, an event over (a repeating one never is), an alarm rung or switched off.
    private static func isSettled(_ id: PersistentIdentifier, in context: ModelContext, now: Date)
      -> Bool
    {
      switch id.entityName {
      case "OneTask":
        var descriptor = FetchDescriptor<OneTask>(
          predicate: #Predicate { $0.persistentModelID == id })
        descriptor.fetchLimit = 1
        let found = try? context.fetch(descriptor)
        return found?.first.map(\.isDone) ?? true
      case "OneEvent":
        var descriptor = FetchDescriptor<OneEvent>(
          predicate: #Predicate { $0.persistentModelID == id })
        descriptor.fetchLimit = 1
        let found = try? context.fetch(descriptor)
        guard let e = found?.first else { return true }
        return e.repeatRule == nil && e.start.addingTimeInterval(e.duration) < now
      case "OneAlarm":
        var descriptor = FetchDescriptor<OneAlarm>(
          predicate: #Predicate { $0.persistentModelID == id })
        descriptor.fetchLimit = 1
        let found = try? context.fetch(descriptor)
        return found?.first.map { !$0.isOn } ?? true
      default:
        return false
      }
    }
  }
#endif
