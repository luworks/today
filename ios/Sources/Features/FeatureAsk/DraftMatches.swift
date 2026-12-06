#if os(iOS)
  import One
  import SwiftData
  import SwiftUI
  import TodayCore

  /// Hosts live candidate loading for `DraftMatches` only while the user is actively typing a
  /// matchable draft, isolating SwiftData reads and candidate construction from `AskView`.
  struct DraftMatchesHost: View {
    @Environment(\.modelContext) private var context
    let draft: String
    let now: Date
    let label: (Date?) -> String
    let openTask: (OneTask) -> Void
    let openEvent: (OneEvent) -> Void

    @State private var cache: CandidateCache?

    private struct CandidateCache {
      let tasks: [OneTask]
      let events: [OneEvent]
      let candidates: [DraftMatch.Candidate]
    }

    var body: some View {
      Group {
        if let cache {
          DraftMatches(
            draft: draft, tasks: cache.tasks, events: cache.events,
            candidates: cache.candidates, now: now, label: label,
            openTask: openTask, openEvent: openEvent)
        }
      }
      .onAppear { loadCandidates() }
      .onReceive(NotificationCenter.default.publisher(for: ModelContext.didSave, object: context)) {
        _ in
        loadCandidates()
      }
    }

    private func loadCandidates() {
      var taskDescriptor = FetchDescriptor<OneTask>(
        predicate: #Predicate { !$0.isDone },
        sortBy: [SortDescriptor(\.createdAt)]
      )
      taskDescriptor.fetchLimit = 1000
      let tasks = (try? context.fetch(taskDescriptor)) ?? []

      var eventDescriptor = FetchDescriptor<OneEvent>(
        sortBy: [SortDescriptor(\.start)]
      )
      eventDescriptor.fetchLimit = 1000
      let events = (try? context.fetch(eventDescriptor)) ?? []

      var candidates: [DraftMatch.Candidate] = []
      candidates.reserveCapacity(tasks.count + events.count)
      for (index, task) in tasks.enumerated() {
        var fields = [task.title, task.note, task.listName]
        if !task.tags.isEmpty { fields.append(contentsOf: task.tags) }
        candidates.append(
          DraftMatch.Candidate(id: index, fields: fields, date: task.due, isDone: false))
      }
      let offset = tasks.count
      for (index, event) in events.enumerated() {
        candidates.append(
          DraftMatch.Candidate(
            id: offset + index, fields: [event.title, event.calendarName], date: event.start))
      }
      cache = CandidateCache(tasks: tasks, events: events, candidates: candidates)
    }
  }

  /// While the user types in Chat, the existing reminders and events that match, so Chat doubles as search.
  /// Tapping one opens it; sending the text still goes to the AI as before.
  struct DraftMatches: View {
    let draft: String
    let tasks: [OneTask]
    let events: [OneEvent]
    let candidates: [DraftMatch.Candidate]
    let now: Date
    let label: (Date?) -> String
    let openTask: (OneTask) -> Void
    let openEvent: (OneEvent) -> Void

    private enum Hit: Identifiable {
      case task(OneTask)
      case event(OneEvent)
      var id: PersistentIdentifier {
        switch self {
        case .task(let t): t.persistentModelID
        case .event(let e): e.persistentModelID
        }
      }
    }

    private var hits: [Hit] {
      DraftMatch.pick(draft, from: candidates, now: now).compactMap { index in
        if index < tasks.count { return .task(tasks[index]) }
        let eventIndex = index - tasks.count
        guard eventIndex < events.count else { return nil }
        return .event(events[eventIndex])
      }
    }

    var body: some View {
      let hits = hits
      if !hits.isEmpty {
        VStack(alignment: .leading, spacing: 0) {
          ForEach(hits) { hit in
            Button {
              switch hit {
              case .task(let t): openTask(t)
              case .event(let e): openEvent(e)
              }
            } label: {
              row(hit)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("ask.match")
          }
        }
        .padding(.vertical, 4)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Matching items")
      }
    }

    private func row(_ hit: Hit) -> some View {
      let icon: String
      let title: String
      let date: Date?
      switch hit {
      case .task(let t): (icon, title, date) = ("circle", t.title, t.due)
      case .event(let e): (icon, title, date) = ("calendar", e.title, e.start)
      }
      return HStack(spacing: 10) {
        Image(systemName: icon).foregroundStyle(.secondary).frame(width: 20)
        Text(title).lineLimit(1)
        Spacer(minLength: 8)
        Text(label(date)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
      }
      .font(.subheadline)
      .padding(.horizontal, 14)
      .frame(minHeight: 44)
      .contentShape(Rectangle())
    }
  }
#endif
