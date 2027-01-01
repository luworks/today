#if os(iOS)
  import EventKit
  import Foundation
  import SwiftData
  import TodayCore
  import TodayData
  import os

  /// Facts about the message the agent is answering, read by rules from the user's own words.
  package struct AgentTurn: Sendable {
    package var text: String
    package var chinese: Bool
    package var runID: String
    package var words: ActionPolicy.Words
    /// The message reports someone else's words or plans (rules, not the model).
    package var reportedSpeech: Bool
    /// The message clearly asks for an action (rules, not the model): its cards are applied right
    /// after the reply, with Undo (`ActionPolicy.asksForAction`).
    package var askedForAction: Bool
    /// Settings > AI Changes is Preview First.
    package var previewFirst: Bool
    package var onDeviceModel: Bool

    package init(
      text: String, chinese: Bool, runID: String, words: ActionPolicy.Words = .user,
      previewFirst: Bool = false, onDeviceModel: Bool = false
    ) {
      self.text = text
      self.chinese = chinese
      self.runID = runID
      self.words = words
      self.reportedSpeech = FastLane.isReportedSpeech(text)
      self.askedForAction = ActionPolicy.asksForAction(text)
      self.previewFirst = previewFirst
      self.onDeviceModel = onDeviceModel
    }
  }

  /// A change to an existing item, prepared by the agent and written by `apply`: right after the reply
  /// when the message clearly asked for it, else on the user's Apply.
  /// Everything the card says is rendered here by code; the model's `why` is shown as an AI note.
  @MainActor
  package struct AgentChange {
    package enum Target {
      case task(OneTask)
      case event(OneEvent)
      case system(CalendarMoveSnapshot)
      case alarm(OneAlarm)
    }
    package enum Operation: Equatable {
      case move(Date)
      case rename(String)
      case done
      case reopen
      case setList(String)
      case setRepeat(String?)
      case setEnabled(Bool)
      case delete
    }
    package var target: Target
    package var operation: Operation
    package var title: String
    /// Code-rendered "before" and "after" (the card shows before → after).
    package var before: String
    package var after: String
    package var attendees: Int
    package var isOrganizer: Bool
    /// What the item looked like when the card was prepared (§4.2).
    package var expectedTask: TaskSnapshot?
    package var expectedEvent: ProposalSnapshot?
    package var expectedAlarm: AlarmSnapshot?
    /// The item's start when the card was prepared; a revision recomputes from here.
    package var baseStart: Date?
    package var itemID: String
    package var userAskedToMove: Bool
    /// Set from the turn when the card is shown (`AgentTurn.askedForAction`).
    package var askedForAction = false
    package var previewFirst = false
    package var onDeviceModel = false
    package var isBulkDelete = false

    package var kind: ActionPolicy.Kind {
      switch target {
      case .task: .reminder
      case .event, .system: .event
      case .alarm: .alarm
      }
    }

    package var isDelete: Bool { operation == .delete }

    /// The policy facts of this change, with the live attendee count and staleness.
    package func request(attendees live: Int? = nil, changed: Bool = false) -> ActionPolicy.Request
    {
      let fields: Set<ActionPolicy.Field>
      switch operation {
      case .move: fields = kind == .reminder ? [.due] : [.start]
      case .rename: fields = [.title]
      case .done, .reopen: fields = [.done]
      case .setList: fields = [.list]
      case .setRepeat: fields = [.repeatRule]
      case .setEnabled: fields = [.enabled]
      case .delete: fields = []
      }
      return ActionPolicy.Request(
        tool: isDelete ? .proposeDelete : .proposeEdit, source: .agent, kind: kind,
        fields: fields, askedForAction: askedForAction, userAskedToMoveEvent: userAskedToMove,
        attendees: live ?? attendees, changedSincePreview: changed, previewFirst: previewFirst,
        isBulkDelete: isBulkDelete, onDeviceModel: onDeviceModel)
    }
  }

  /// One card the agent put on screen, by proposal id.
  @MainActor
  package struct AgentCard: Identifiable {
    package enum Body {
      case create(Capture)
      case change(AgentChange)
      case tidy([TidyProposal.Row])
    }
    package let id: String
    package var body: Body
    package var tier: ActionPolicy.Tier
    package var why: String?
    package var chinese: Bool

    /// Code-rendered consequences, shown on the card and required before Apply (§4.2 后果确认).
    package var consequences: [String] {
      guard case .confirmConsequence(let set) = tier else { return [] }
      var lines: [String] = []
      for c in set.sorted(by: { "\($0)" < "\($1)" }) {
        switch c {
        case .notifies(let n):
          lines.append(chinese ? "会通知 \(n) 人" : "Notifies \(n) attendee\(n == 1 ? "" : "s")")
        case .wholeSeries: lines.append(chinese ? "影响整个系列" : "Affects the whole series")
        case .deletesEvent:
          lines.append(chinese ? "会从日历删除这个事件" : "Deletes this event from your calendar")
        }
      }
      return lines
    }
  }

  /// Where cards go: the Ask screen shows them as soon as a tool prepares them.
  @MainActor
  package protocol AgentCardSink: AnyObject {
    func show(_ card: AgentCard)
    func revise(_ card: AgentCard)
  }

  /// The result of the user's Apply on a change card.
  @MainActor
  package struct AgentApplyOutcome {
    package enum Kind: Equatable {
      case applied
      /// The item changed since the preview; the card is void (§4.2).
      case void
      /// The stakes went up (e.g. attendees added): the card shows its new consequences; tap again.
      case reconfirm(ActionPolicy.Tier)
      case failed
    }
    package var kind: Kind
    package var message: String?
    package var undo: (() async -> String?)?
  }

  /// The twelve agent tools, run on the phone against the user's own planner (§1.3). Reads return
  /// bounded data with short ids; writes only prepare cards, tiered by `ActionPolicy`; Ask applies
  /// `direct` cards right after the reply, and `apply` is the code-owned write, re-checked against
  /// the item's live state.
  @MainActor
  package final class AgentPlannerTools: AgentToolbox {
    package var history: AgentHistory
    package var book: AgentProposalBook
    package var turn = AgentTurn(text: "", chinese: false, runID: "") {
      didSet {
        guard oldValue.runID != turn.runID else { return }
        eveningAnswerID = turn.words == .user ? eveningTargetID : nil
        eveningTargetID = nil
      }
    }
    package private(set) var cards: [String: AgentCard] = [:]
    package weak var sink: (any AgentCardSink)?

    // An evening clarification belongs to one item and only the immediately following user turn.
    private var eveningTargetID: String?
    private var eveningAnswerID: String?
    private var cachedTurnRunID: String?
    private var cachedLists: [OneList]?
    private var cachedAlarms: [OneAlarm]?

    private let context: ModelContext
    private let calendar: any CalendarService
    private let actions: PlannerActions
    private let ledger: Ledger
    private let runtime: PlannerRuntime
    private var cal: Calendar { runtime.calendar }
    private var now: Date { runtime.now() }

    package init(
      history: AgentHistory, context: ModelContext, calendar: any CalendarService,
      actions: PlannerActions, ledger: Ledger, runtime: PlannerRuntime
    ) {
      self.history = history
      book = AgentProposalBook(next: history.nextProposalNumber ?? 1)
      self.context = context
      self.calendar = calendar
      self.actions = actions
      self.ledger = ledger
      self.runtime = runtime
    }

    package func run(_ call: AgentToolCall) async -> AgentToolOutcome {
      let a = call.args
      #if DEBUG && targetEnvironment(simulator)
        // Simulator QA only (synthetic data): log the calls so a run can be reviewed. Never on a phone.
        Self.log.debug(
          "AGENT_TOOL \(call.name, privacy: .public) \(call.arguments, privacy: .public)")
      #endif
      switch call.tool {
      case .getAgenda?: return agenda(a)
      case .findItems?: return find(a)
      case .getItem?: return item(a)
      case .freeTime?: return freeTime(a)
      case .listLists?: return listLists()
      case .getActivity?: return activity(a)
      case .proposeCreate?: return create(a)
      case .proposeEdit?: return edit(a)
      case .proposeDelete?: return delete(a)
      case .proposeUndo?:
        return .error(
          "not_supported",
          "Undo from chat isn't available yet. Tell the user to use Undo on the card or in Activity."
        )
      case .reviseProposal?: return revise(a)
      case .proposeTidy?: return tidy(a)
      case nil: return .error("unknown_tool", call.name)
      }
    }

    // MARK: Data (bounded fetches; never whole stores)

    private func tasks(includeDone: Bool) -> [OneTask] {
      var d =
        includeDone
        ? FetchDescriptor<OneTask>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        : FetchDescriptor<OneTask>(
          predicate: #Predicate { !$0.isDone },
          sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
      d.fetchLimit = 3000
      return (try? context.fetch(d)) ?? []
    }

    private func events(before end: Date) -> [OneEvent] {
      var d = FetchDescriptor<OneEvent>(
        predicate: #Predicate { $0.start < end }, sortBy: [SortDescriptor(\.start)])
      d.fetchLimit = 5000
      return (try? context.fetch(d)) ?? []
    }

    private func invalidateTurnCaches() {
      cachedLists = nil
      cachedAlarms = nil
    }

    private func syncTurnCacheScope() {
      let key = turn.runID
      guard !key.isEmpty else {
        invalidateTurnCaches()
        return
      }
      if cachedTurnRunID != key {
        cachedTurnRunID = key
        invalidateTurnCaches()
      }
    }

    private func alarms() -> [OneAlarm] {
      syncTurnCacheScope()
      if let cached = cachedAlarms,
        !cached.contains(where: { $0.isDeleted || $0.modelContext == nil })
      {
        return cached
      }
      var d = FetchDescriptor<OneAlarm>(sortBy: [SortDescriptor(\.hour), SortDescriptor(\.minute)])
      d.fetchLimit = 200
      let fetched = (try? context.fetch(d)) ?? []
      if !turn.runID.isEmpty { cachedAlarms = fetched }
      return fetched
    }

    private func lists() -> [OneList] {
      syncTurnCacheScope()
      if let cached = cachedLists,
        !cached.contains(where: { $0.isDeleted || $0.modelContext == nil })
      {
        return cached
      }
      var d = FetchDescriptor<OneList>(sortBy: [SortDescriptor(\.order)])
      d.fetchLimit = 200
      let fetched = (try? context.fetch(d)) ?? []
      if !turn.runID.isEmpty { cachedLists = fetched }
      return fetched
    }

    private func entries(
      in interval: DateInterval, includeDone: Bool,
      includeEvents: Bool = true, includeTasks: Bool = true, includeAlarms: Bool = true,
      preFetchedTasks: [OneTask]? = nil
    ) -> [CalEntry] {
      CalendarEntries.make(
        in: interval,
        events: includeEvents ? events(before: interval.end) : [],
        tasks: includeTasks ? (preFetchedTasks ?? tasks(includeDone: includeDone)) : [],
        alarms: includeAlarms ? alarms() : [],
        calendarService: calendar, now: now, calendar: cal,
        systemEvents: includeEvents ? nil : [])
    }

    // MARK: Short ids

    private func id(for model: some PersistentModel, prefix: String) -> String {
      let ref = Ledger.ref(model.persistentModelID).map(Ledger.comparisonKey) ?? UUID().uuidString
      return history.shortID(for: ref, prefix: prefix)
    }

    package func id(for task: OneTask) -> String { id(for: task, prefix: "t") }

    private func id(for entry: CalEntry) -> String {
      switch entry.source {
      case .task(let t): return id(for: t, prefix: "t")
      case .local(let e): return id(for: e, prefix: "e")
      case .alarm(let a): return id(for: a, prefix: "a")
      case .system(let identifier):
        return history.shortID(
          for: "sys:\(identifier)@\(Int(entry.start.timeIntervalSince1970))", prefix: "e")
      }
    }

    private enum Resolved {
      case task(OneTask)
      case event(OneEvent)
      case alarm(OneAlarm)
      case system(identifier: String, occurrence: Date)
    }

    private func resolve(_ shortID: String?) -> Resolved? {
      guard let shortID, let ref = history.ref(for: shortID.trimmingCharacters(in: .whitespaces))
      else { return nil }
      if ref.hasPrefix("sys:") {
        let body = ref.dropFirst(4)
        guard let at = body.lastIndex(of: "@"), let seconds = Double(body[body.index(after: at)...])
        else { return nil }
        return .system(
          identifier: String(body[..<at]), occurrence: Date(timeIntervalSince1970: seconds))
      }
      switch CaptureUndo.resolve(ref, in: context) {
      case .task(let t)?: return .task(t)
      case .event(let e)?: return .event(e)
      case .alarm(let a)?: return .alarm(a)
      case nil: return nil
      }
    }

    // MARK: Dates

    private static let stamp: DateFormatter = {
      let f = DateFormatter()
      f.locale = Locale(identifier: "en_US_POSIX")
      f.dateFormat = "EEE yyyy-MM-dd HH:mm"
      return f
    }()
    private static let dayStamp: DateFormatter = {
      let f = DateFormatter()
      f.locale = Locale(identifier: "en_US_POSIX")
      f.dateFormat = "EEE yyyy-MM-dd"
      return f
    }()
    private static let momentFormatters: [(formatter: DateFormatter, hasTime: Bool)] = [
      ("yyyy-MM-dd'T'HH:mm:ssXXXXX", true), ("yyyy-MM-dd'T'HH:mm:ss", true),
      ("yyyy-MM-dd'T'HH:mm", true), ("yyyy-MM-dd HH:mm", true), ("yyyy-MM-dd", false),
    ].map { format, hasTime in
      let f = DateFormatter()
      f.locale = Locale(identifier: "en_US_POSIX")
      f.dateFormat = format
      return (f, hasTime)
    }
    private static let eveningSlotFormatter: DateFormatter = {
      let f = DateFormatter()
      f.locale = Locale(identifier: "en_US_POSIX")
      f.dateFormat = "yyyy-MM-dd HH:mm"
      return f
    }()

    private func stamp(_ date: Date?, allDay: Bool = false) -> JSONValue {
      guard let date else { return .null }
      let f = allDay ? Self.dayStamp : Self.stamp
      if f.timeZone != cal.timeZone { f.timeZone = cal.timeZone }
      return .string(f.string(from: date))
    }

    /// A day (and maybe a time) from ISO 8601 or the user's words; nil when it can't be read.
    private func moment(_ words: String?) -> (date: Date, hasTime: Bool)? {
      guard let raw = words?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
        return nil
      }
      for (f, hasTime) in Self.momentFormatters {
        if f.timeZone != cal.timeZone { f.timeZone = cal.timeZone }
        if let d = f.date(from: raw) { return (d, hasTime) }
      }
      let parsed = CaptureParser.parse(raw, now: now, calendar: cal)
      guard parsed.hasDay || parsed.hour != nil else { return nil }
      let day = cal.startOfDay(for: parsed.hasDay ? parsed.day : now)
      if let hour = parsed.hour,
        let d = cal.date(bySettingHour: hour, minute: parsed.minute, second: 0, of: day)
      {
        return (d, true)
      }
      return (day, false)
    }

    /// Date/time words as a create, revise or edit reads them (`when_text`).
    private struct When {
      /// The day the words resolve to, or nil when they name none and the time is still ahead today.
      var day: Date?
      /// The words name the day ("tomorrow", "周一", a date, "in 2 hours"), not only a time.
      var namesDay: Bool
      var hour: Int?
      var minute: Int
      /// A range or length in the words ("9am to 5pm", "for 2 hours").
      var minutes: Int?
    }

    private func when(_ words: String, alarm: Bool) -> When? {
      var raw = words.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !raw.isEmpty else { return nil }
      if raw.range(of: #"^\d{4}-\d{2}-\d{2}"#, options: .regularExpression) != nil,
        let iso = moment(raw)
      {
        let c = cal.dateComponents([.hour, .minute], from: iso.date)
        return When(
          day: cal.startOfDay(for: iso.date), namesDay: true, hour: iso.hasTime ? c.hour : nil,
          minute: iso.hasTime ? (c.minute ?? 0) : 0, minutes: nil)
      }
      // A bare clock number ("10", "6:45") is a time, also next to day words ("tomorrow 10",
      // "10 Friday") when the rest names a day and no time ("Nov 5" stays a date).
      if raw.range(of: #"^\d{1,2}(?:[:：]\d{2})?$"#, options: .regularExpression) != nil {
        raw = "at " + raw
      } else {
        var tokens = raw.split(whereSeparator: \.isWhitespace).map(String.init)
        let isNumber = { (t: String) in
          t.range(of: #"^\d{1,2}$"#, options: .regularExpression) != nil
        }
        let number =
          tokens.count > 1 && isNumber(tokens.last!)
          ? tokens.removeLast()
          : (tokens.count > 1 && isNumber(tokens[0]) ? tokens.removeFirst() : nil)
        if let number {
          let rest = tokens.joined(separator: " ")
          let dayOnly = CaptureParser.parse(rest, now: now, calendar: cal)
          if dayOnly.hasDay, dayOnly.hour == nil { raw = rest + " at " + number }
        }
      }
      let parsed = CaptureParser.parse(raw, now: now, calendar: cal, alarm: alarm)
      guard parsed.hasDay || parsed.hour != nil else { return nil }
      // Read again as of midnight: a time that has passed is not rolled to tomorrow there, so only
      // words that name a day (or a relative time, whose clock differs) still give one.
      let atMidnight = CaptureParser.parse(
        raw, now: cal.startOfDay(for: now), calendar: cal, alarm: alarm)
      let namesDay =
        atMidnight.hasDay || atMidnight.hour != parsed.hour || atMidnight.minute != parsed.minute
      return When(
        day: parsed.hasDay ? cal.startOfDay(for: parsed.day) : nil, namesDay: namesDay,
        hour: parsed.hour, minute: parsed.hour == nil ? 0 : parsed.minute,
        minutes: parsed.durationMinutes)
    }

    private func range(_ start: String?, _ end: String?, default fallback: DateInterval)
      -> DateInterval?
    {
      guard start != nil || end != nil else { return fallback }
      guard let s = moment(start) ?? moment(end) else { return nil }
      let from = s.hasTime ? s.date : cal.startOfDay(for: s.date)
      var to = from
      if let e = moment(end) {
        to =
          e.hasTime
          ? e.date : (cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: e.date)) ?? e.date)
      }
      if to <= from {
        to = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: from)) ?? from
      }
      // At most two months per read.
      let cap = cal.date(byAdding: .day, value: 62, to: from) ?? to
      return DateInterval(start: from, end: min(to, cap))
    }

    private func kinds(_ value: JSONValue?) -> Set<String> {
      Set((value?.array ?? []).compactMap(\.string))
    }

    // MARK: Read tools

    private func describe(_ e: CalEntry) -> JSONValue {
      var o: [String: JSONValue] = [
        "id": .string(id(for: e)), "title": .string(e.title),
        "start": stamp(e.start, allDay: e.isAllDay),
      ]
      switch e.source {
      case .task(let t):
        o["kind"] = "reminder"
        o["done"] = .bool(t.isDone)
        if !t.listName.isEmpty { o["list"] = .string(t.listName) }
      case .alarm(let alarm):
        o["kind"] = "alarm"
        o["repeat"] = .string(alarm.repeatValue)
      case .local, .system:
        o["kind"] = "event"
        if e.isAllDay { o["all_day"] = true } else { o["end"] = stamp(e.end) }
        if e.repeats { o["repeats"] = true }
      }
      return .object(o)
    }

    private func describe(_ t: OneTask) -> JSONValue {
      var o: [String: JSONValue] = [
        "id": .string(id(for: t, prefix: "t")), "kind": "reminder", "title": .string(t.title),
        "due": stamp(t.due, allDay: !t.dueHasTime), "done": .bool(t.isDone),
      ]
      if !t.listName.isEmpty { o["list"] = .string(t.listName) }
      if t.flagged { o["flagged"] = true }
      if t.repeatRule != nil { o["repeats"] = true }
      return .object(o)
    }

    private func matches(_ kinds: Set<String>, _ kind: String) -> Bool {
      kinds.isEmpty || kinds.contains(kind)
    }

    private func agenda(_ a: JSONValue) -> AgentToolOutcome {
      let today = cal.startOfDay(for: now)
      guard
        let interval = range(
          a["start"]?.string, a["end"]?.string,
          default: DateInterval(start: today, duration: 86_400))
      else {
        return .error("unreadable_date", "Couldn't read that date range. Ask the user which day.")
      }
      let want = kinds(a["kinds"])
      let wantEvents = matches(want, "event")
      let wantReminders = matches(want, "reminder")
      let wantAlarms = matches(want, "alarm")
      let allTasks = wantReminders ? tasks(includeDone: true) : []
      var rows = entries(
        in: interval, includeDone: true, includeEvents: wantEvents, includeTasks: wantReminders,
        includeAlarms: wantAlarms, preFetchedTasks: allTasks
      ).sorted { $0.start < $1.start }.map(describe)
      // Reminders due on a day without a time ("Anytime").
      if wantReminders {
        rows += allTasks.filter {
          guard let due = $0.due, !$0.dueHasTime else { return false }
          return interval.contains(due)
        }.prefix(20).map(describe)
      }
      let total = rows.count
      return AgentToolOutcome([
        "range": [stamp(interval.start), stamp(interval.end)],
        "items": .array(Array(rows.prefix(40))), "total": .number(Double(total)),
      ])
    }

    private nonisolated static func fold(_ s: String) -> String {
      let folded = s.folding(
        options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
      return RegexCache.replacingMatches(
        #"[\s\[\]【】"“”'‘’]+"#, in: folded, with: " "
      ).trimmingCharacters(in: .whitespaces)
    }

    private struct PreparedQuery {
      let folded: String
      let words: [String]
      let hanPairs: [String]
      let listAll: Bool

      private static let genericQueries: Set<String> = [
        "all", "alarm", "alarms", "reminder", "reminders", "event", "events",
        "闹钟", "提醒", "日程", "事件", "所有", "全部",
      ]

      init(_ query: String) {
        let q = AgentPlannerTools.fold(query)
        folded = q
        listAll = q.isEmpty || Self.genericQueries.contains(q)
        words = q.split(separator: " ").filter { $0.count >= 2 }.map(String.init)
        let han = Array(
          q.filter {
            $0.unicodeScalars.first.map { (0x4E00...0x9FFF).contains($0.value) } ?? false
          })
        if han.count >= 2 {
          var pairs: [String] = []
          pairs.reserveCapacity(han.count - 1)
          for i in 0..<(han.count - 1) { pairs.append(String(han[i...i + 1])) }
          hanPairs = pairs
        } else {
          hanPairs = []
        }
      }

      /// 2 = one contains the other or shares a bilingual concept; 1 = shared word/pair or listAll; 0 = no match.
      func score(_ title: String, allowListAll: Bool = false) -> Int {
        if listAll { return allowListAll ? 1 : 0 }
        let t = AgentPlannerTools.fold(title)
        guard !t.isEmpty else { return 0 }
        if t.contains(folded) || folded.contains(t) { return 2 }
        if Editing.sharesConcept(folded, t) { return 2 }
        if words.contains(where: { t.contains($0) }) { return 1 }
        if hanPairs.contains(where: { t.contains($0) }) { return 1 }
        return 0
      }

      /// Matches clock expressions like "7点", "6点半", "7:00", "07:00", "6:30am" against an alarm's hour/minute.
      func matchesClock(hour: Int, minute: Int) -> Bool {
        guard !folded.isEmpty else { return false }
        let hhmm = String(format: "%02d:%02d", hour, minute)
        let hm = String(format: "%d:%02d", hour, minute)
        let h12 = hour == 0 ? 12 : (hour > 12 ? hour - 12 : hour)
        let suffix = hour < 12 ? "am" : "pm"
        let zhMin = minute == 30 ? "半" : (minute == 0 ? "" : "\(minute)分")
        let tokens = [
          hhmm, hm, "\(h12):\(String(format: "%02d", minute))",
          "\(h12)\(suffix)", "\(h12) \(suffix)", "\(hour)点\(zhMin)", "\(hour)点",
        ]
        return tokens.contains { folded.contains($0) }
      }
    }

    /// 2 = one contains the other; 1 = a shared word (or two Han characters); 0 = no match.
    private static func score(_ title: String, _ query: String) -> Int {
      PreparedQuery(query).score(title)
    }

    private static let log = Logger(subsystem: "com.luworks.today", category: "Agent")

    /// Finds by name. When the kinds the model asked for have no match, other kinds are offered
    /// (a "dentist appointment" may be a reminder, not an event).
    private func find(_ a: JSONValue) -> AgentToolOutcome {
      let requested = kinds(a["kinds"])
      let first = search(a)
      guard first.total == 0, !requested.isEmpty, case .object(var fallback) = a else {
        return AgentToolOutcome([
          "items": .array(first.items), "total": .number(Double(first.total)),
        ])
      }
      let unsearched = Set(["reminder", "event", "alarm"]).subtracting(requested)
      guard !unsearched.isEmpty else {
        return AgentToolOutcome([
          "items": .array(first.items), "total": .number(Double(first.total)),
        ])
      }
      fallback["kinds"] = .array(unsearched.sorted().map(JSONValue.string))
      let other = search(.object(fallback))
      var out: [String: JSONValue] = [
        "items": .array(other.items), "total": .number(Double(other.total)),
      ]
      if other.total > 0 {
        out["note"] = "Nothing of the requested kinds matched; these items of other kinds do."
      }
      return AgentToolOutcome(.object(out))
    }

    private func search(_ a: JSONValue) -> (items: [JSONValue], total: Int) {
      let prepared = PreparedQuery(a["query"]?.string ?? "")
      let want = kinds(a["kinds"])
      let includeDone = a["include_done"]?.bool ?? false
      let today = cal.startOfDay(for: now)
      let window =
        range(
          a["start"]?.string, a["end"]?.string,
          default: DateInterval(
            start: cal.date(byAdding: .day, value: -14, to: today) ?? today,
            end: cal.date(byAdding: .day, value: 60, to: today) ?? today))
        ?? DateInterval(start: today, duration: 86_400 * 60)
      var found: [(score: Int, distance: TimeInterval, value: JSONValue)] = []
      let hasExplicitRange = a["start"]?.string != nil || a["end"]?.string != nil
      let allowListAll = !want.isEmpty
      if matches(want, "reminder") {
        for t in tasks(includeDone: includeDone) {
          let s = prepared.score(t.title, allowListAll: allowListAll)
          guard s > 0 else { continue }
          if let due = t.due, hasExplicitRange, !window.contains(due) {
            continue
          }
          found.append((s, abs((t.due ?? now).timeIntervalSince(now)), describe(t)))
        }
      }
      let wantEvents = matches(want, "event")
      let wantAlarms = matches(want, "alarm")
      var foundIDs = Set<JSONValue>()
      if wantEvents || wantAlarms {
        for e in entries(
          in: window, includeDone: false, includeEvents: wantEvents, includeTasks: false,
          includeAlarms: wantAlarms)
        {
          let s = prepared.score(e.title, allowListAll: allowListAll)
          guard s > 0 else { continue }
          let value = describe(e)
          if let valueID = value["id"] { foundIDs.insert(valueID) }
          found.append((s, abs(e.start.timeIntervalSince(now)), value))
        }
      }
      // An alarm with no ring in the window (including OFF alarms) is findable by label, time, or generic list query.
      if wantAlarms {
        for alarm in alarms() {
          let labelScore = prepared.score(alarm.label, allowListAll: allowListAll || wantAlarms)
          let clockScore = prepared.matchesClock(hour: alarm.hour, minute: alarm.minute) ? 2 : 0
          let s = max(labelScore, clockScore)
          guard s > 0 else { continue }
          let alarmID = JSONValue.string(id(for: alarm, prefix: "a"))
          guard !foundIDs.contains(alarmID) else { continue }
          foundIDs.insert(alarmID)
          let v: JSONValue = [
            "id": alarmID, "kind": "alarm",
            "title": .string(alarm.label),
            "time": .string(String(format: "%02d:%02d", alarm.hour, alarm.minute)),
            "repeat": .string(alarm.repeatValue), "on": .bool(alarm.isOn),
          ]
          found.append((s, 0, v))
        }
      }
      found.sort { $0.score != $1.score ? $0.score > $1.score : $0.distance < $1.distance }
      // One item per id (a repeating event shows its nearest occurrence).
      var seen = Set<JSONValue>()
      let items = found.map(\.value).filter { seen.insert($0["id"] ?? .null).inserted }
      return (Array(items.prefix(10)), items.count)
    }

    private func item(_ a: JSONValue) -> AgentToolOutcome {
      switch resolve(a["id"]?.string) {
      case .task(let t)?:
        var o = describe(t)
        if case .object(var d) = o {
          if let rule = t.repeatRule { d["repeat"] = .string(rule) }
          if !t.note.isEmpty { d["note"] = .string(String(t.note.prefix(200))) }
          d["rings_as_alarm"] = .bool(t.ringsAsAlarm)
          o = .object(d)
        }
        return AgentToolOutcome(o)
      case .event(let e)?:
        let audience = calendar.audience(externalID: e.externalID)
        var o: [String: JSONValue] = [
          "id": .string(a["id"]?.string ?? ""), "kind": "event", "title": .string(e.title),
          "start": stamp(e.start, allDay: e.isAllDay),
          "minutes": .number(Double(e.durationMinutes)),
          "attendees": .number(Double(audience?.attendees ?? 0)),
          "calendar": .string(e.calendarName),
        ]
        if let rule = e.repeatRule { o["repeat"] = .string(rule) }
        if let loc = e.location, !loc.isEmpty { o["location"] = .string(String(loc.prefix(120))) }
        if let org = audience?.isOrganizer, (audience?.attendees ?? 0) > 0 {
          o["organizer"] = .bool(org)
        }
        return AgentToolOutcome(.object(o))
      case .alarm(let alarm)?:
        return AgentToolOutcome([
          "id": .string(a["id"]?.string ?? ""), "kind": "alarm", "title": .string(alarm.label),
          "time": .string(String(format: "%02d:%02d", alarm.hour, alarm.minute)),
          "repeat": .string(alarm.repeatValue), "on": .bool(alarm.isOn),
        ])
      case .system(let identifier, let occurrence)?:
        guard let e = calendar.cachedEvent(externalID: identifier, occurrence: occurrence) else {
          return .error("not_found", "That event is no longer in the calendar.")
        }
        let audience = calendar.audience(externalID: identifier)
        return AgentToolOutcome([
          "id": .string(a["id"]?.string ?? ""), "kind": "event", "title": .string(e.title),
          "start": stamp(e.start, allDay: e.isAllDay), "end": stamp(e.end),
          "attendees": .number(Double(audience?.attendees ?? 0)), "repeats": .bool(e.repeats),
          "calendar": .string(e.calendarTitle),
        ])
      case nil:
        return .error("unknown_id", "No item with that id. Call find_items first.")
      }
    }

    /// Calendar availability is independent of which rows are in focus today.
    private func busyIntervals(in day: DateInterval, excluding target: String? = nil)
      -> [DateInterval]?
    {
      guard calendar.isReady else { return nil }
      return entries(
        in: day, includeDone: false, includeEvents: true, includeTasks: false, includeAlarms: false
      ).compactMap { entry in
        guard entry.blocksTime else { return nil }
        if let target, id(for: entry) == target { return nil }
        return DateInterval(start: entry.start, end: entry.end)
      }
    }

    package func suggestCaptureTime(_ capture: Capture) -> Capture {
      guard let window = capture.timeWindow, capture.hour == nil,
        let day = cal.dateInterval(of: .day, for: capture.day),
        let busy = busyIntervals(in: day)
      else { return capture }
      let minutes = capture.kind == .event ? capture.durationMinutes ?? actions.newEventMinutes : 1
      var usual: Date?
      if capture.policyKind == .reminder {
        let title = capture.title
        var query = FetchDescriptor<OneTask>(
          predicate: #Predicate { $0.title == title && $0.isDone },
          sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        query.fetchLimit = 12
        let past = ((try? context.fetch(query)) ?? []).filter(\.dueHasTime).map {
          ReminderSuggest.Past(title: $0.title, createdAt: $0.createdAt, due: $0.due, isOpen: false)
        }
        usual = ReminderSuggest.suggest(from: past, now: now, calendar: cal, limit: 1).first?.when
      }
      guard
        let slot = window.suggestedTime(
          day: day.start, now: now, busy: busy, durationMinutes: minutes, preferred: usual,
          calendar: cal)
      else { return capture }
      var result = capture
      result.setTiming(day: slot, time: slot, calendar: cal)
      result.timeWindow = window
      return result
    }

    private func freeTime(_ a: JSONValue) -> AgentToolOutcome {
      guard let day = moment(a["day"]?.string)?.date,
        let interval = cal.dateInterval(of: .day, for: day)
      else {
        return .error("unreadable_date", "Couldn't read that day. Ask the user which day.")
      }
      guard let busy = busyIntervals(in: interval) else {
        return .error("not_available", "Calendar is still loading. Try again shortly.")
      }
      let start = interval.start
      let minimum = max(5, a["min_minutes"]?.int ?? 30)
      let gaps = DaySchedule.freeGaps(
        busy: busy, day: start, now: now, minimum: minimum, calendar: cal)
      return AgentToolOutcome([
        "day": stamp(start, allDay: true),
        "free": .array(
          gaps.map {
            [
              "start": stamp($0.start), "end": stamp($0.end),
              "minutes": .number(Double(Int($0.duration / 60))),
            ]
          }),
      ])
    }

    private func listLists() -> AgentToolOutcome {
      var open: [String: Int] = [:]
      for t in tasks(includeDone: false) { open[t.listName, default: 0] += 1 }
      return AgentToolOutcome([
        "lists": .array(
          lists().map { ["name": .string($0.name), "open": .number(Double(open[$0.name] ?? 0))] })
      ])
    }

    private func activity(_ a: JSONValue) -> AgentToolOutcome {
      guard let store = ledger.activity.store else {
        return .error("not_available", "Activity data is off on this device.")
      }
      let today = cal.startOfDay(for: now)
      guard
        let interval = range(
          a["start"]?.string, a["end"]?.string,
          default: DateInterval(start: today, duration: 86_400))
      else { return .error("unreadable_date", "Couldn't read that period.") }
      let since = Int64(interval.start.timeIntervalSince1970 * 1000)
      let until = Int64(interval.end.timeIntervalSince1970 * 1000)
      let rows =
        ((try? store.page(ActivityQuery(tiers: [.changes], sinceMs: since), limit: 60)) ?? [])
        .filter { $0.ts < until }
      return AgentToolOutcome([
        "changes": .array(
          rows.prefix(30).map { r in
            [
              "ledger_id": .string(r.uid), "kind": .string(r.kind),
              "who": .string(LedgerActor(raw: r.actor).name),
              "item": .string(r.subjectKind ?? ""),
              "title": .string(String((r.title ?? "").prefix(80))),
              "at": stamp(Date(timeIntervalSince1970: Double(r.ts) / 1000)),
              "undone": .bool(r.undoOf != nil),
            ]
          })
      ])
    }

    // MARK: Write tools: cards only

    private func why(_ a: JSONValue) -> String? {
      a["why"]?.string.map { String($0.prefix(80)) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    private func listName(_ raw: String?) -> String? {
      guard let raw = raw?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
      let prepared = PreparedQuery(raw)
      let names = lists().map(\.name)
      return names.first { Self.fold($0) == prepared.folded }
        ?? names.first { prepared.score($0) == 2 }
    }

    /// The capture a create item describes, or the reason it can't be prepared.
    private func capture(
      _ item: JSONValue, base: Capture? = nil, userWindow: (CaptureTimeWindow, Date)? = nil
    ) -> Result<Capture, AgentToolOutcome> {
      let kind =
        item["kind"]?.string
        ?? (base.map { $0.kind == .event ? "event" : ($0.ringsAsAlarm ? "alarm" : "reminder") }
          ?? "reminder")
      let title = (item["title"]?.string ?? base?.title ?? "").trimmingCharacters(
        in: .whitespacesAndNewlines)
      guard !title.isEmpty else {
        return .failure(.error("missing_title", "Give the item a short title."))
      }
      var c = base ?? Capture(title: title, day: cal.startOfDay(for: now), hasDay: false)
      c.title = title
      c.kind = kind == "event" ? .event : .task
      if let (window, day) = userWindow {
        c.timeWindow = window
        c.day = day
        c.hasDay = true
      } else if let words = item["when_text"]?.string,
        !words.trimmingCharacters(in: .whitespaces).isEmpty
      {
        let parsedWhen = when(words, alarm: kind == "alarm")
        let window = parsedWhen?.hour == nil ? CaptureTimeWindow.detect(in: words) : nil
        guard parsedWhen != nil || window != nil else {
          return .failure(
            .error("unreadable_when", "Couldn't read “\(words)”. Ask the user for the day or time.")
          )
        }
        // A revision keeps the card's own day unless the words name a new one ("改成11点" on
        // next Monday's card stays on Monday), and its time unless they give a new one.
        if let base, base.hasDay, parsedWhen?.namesDay != true {
          c.day = base.day
        } else {
          c.day = parsedWhen?.day ?? cal.startOfDay(for: now)
        }
        c.hasDay = true
        if let hour = parsedWhen?.hour {
          let bareTime =
            words.trimmingCharacters(in: .whitespacesAndNewlines).range(
              of: #"^\d{1,2}(?:[:：]\d{2})?$"#, options: .regularExpression) != nil
          c.hour =
            bareTime && base?.timeWindow?.hours.contains(hour + 12) == true
            ? hour + 12 : hour
          c.minute = parsedWhen?.minute ?? 0
          c.timeWindow = nil
        } else if let window {
          c.timeWindow = window
          c.hour = nil
          c.minute = 0
        }
        if c.kind == .event, let minutes = parsedWhen?.minutes { c.durationMinutes = minutes }
      }
      if c.kind == .event, userWindow != nil, let words = item["when_text"]?.string,
        let minutes = when(words, alarm: false)?.minutes
      {
        c.durationMinutes = minutes
      }
      if let list = item["list"]?.string {
        guard let name = listName(list) else {
          return .failure(
            .error("unknown_list", "There's no list named “\(list)”. Call list_lists."))
        }
        c.listName = name
      }
      if let words = item["repeat"]?.string, !words.isEmpty {
        let parsed = CaptureParser.parse(words, now: now, calendar: cal)
        if ["never", "once", "不重复", "一次"].contains(words.lowercased()) {
          c.repeatRule = nil
        } else if let rule = parsed.repeatRule {
          c.repeatRule = rule
        } else {
          return .failure(.error("unreadable_repeat", "Couldn't read the repeat rule “\(words)”."))
        }
      }
      if kind == "alarm" || item["ring"]?.bool == true { c.ringsAsAlarm = true }
      // A free calendar slot cannot decide when to wake someone.
      if c.ringsAsAlarm && c.hour == nil {
        return .failure(
          .error("missing_time", "An alarm needs a time. Ask the user when it should ring."))
      }
      if c.timeWindow != nil, c.hour == nil, !calendar.isReady {
        return .failure(.error("not_available", "Calendar is still loading. Try again shortly."))
      }
      c = suggestCaptureTime(c)
      if c.timeWindow != nil, c.hour == nil {
        return .failure(
          .error(
            "no_slot_in_window", "No time fits this part of the day. Ask for another time or day."))
      }
      if c.kind == .event, !c.hasDay {
        return .failure(.error("missing_day", "An event needs a day. Ask the user which day."))
      }
      if c.kind == .event, c.hour == nil {
        c.isAllDay = true
      } else if c.kind == .event {
        c.isAllDay = false
      }
      return .success(c)
    }

    private func parsed(_ c: Capture) -> JSONValue {
      var o: [String: JSONValue] = [
        "kind": .string(
          c.kind == .event
            ? "event"
            : (c.ringsAsAlarm && c.title.isEmpty
              ? "alarm" : (c.ringsAsAlarm ? "alarm" : "reminder"))),
        "title": .string(c.title),
        "day": c.hasDay ? stamp(c.day, allDay: true) : .null,
        "time": c.hour.map { .string(String(format: "%02d:%02d", $0, c.minute)) } ?? .null,
      ]
      if c.timeWindow != nil { o["suggested_time"] = true }
      if let list = c.listName { o["list"] = .string(list) }
      if let rule = c.repeatRule { o["repeat"] = .string(rule) }
      if c.kind == .event && c.hour == nil {
        o["note"] = "No time given: shown as all-day. Ask if a time is wanted."
      } else if c.kind == .event, let start = c.clockTime(calendar: cal) {
        // What Add writes: an event without a length lasts Settings → "New event length".
        let minutes = c.durationMinutes ?? actions.newEventMinutes
        o["minutes"] = .number(Double(minutes))
        o["end"] = stamp(start.addingTimeInterval(TimeInterval(minutes * 60)))
      }
      return .object(o)
    }

    package func rememberCapture(
      _ capture: Capture, proposalID: String?, status: CardStatus,
      itemRef: String?
    ) -> JSONValue {
      let item = itemRef.map {
        history.shortID(for: Ledger.comparisonKey($0), prefix: itemPrefix(capture.policyKind))
      }
      if let proposalID {
        if let existing = cards[proposalID] {
          var card = existing
          card.body = .create(capture)
          cards[proposalID] = card
        } else if let state = AgentProposalBook.Status(rawValue: status.rawValue) {
          book.restoreCreate(
            id: proposalID, kind: capture.policyKind.rawValue, status: state,
            itemID: item)
          cards[proposalID] = AgentCard(
            id: proposalID, body: .create(capture), tier: .preview, why: nil, chinese: false)
        }
      }
      return [
        "proposal_id": proposalID.map(JSONValue.string) ?? .null,
        "item_id": item.map(JSONValue.string) ?? .null,
        "status": .string(status.rawValue),
        "parsed": parsed(capture),
      ]
    }

    private func itemPrefix(_ kind: ActionPolicy.Kind) -> String {
      switch kind {
      case .event: "e"
      case .alarm: "a"
      case .reminder, .list: "t"
      }
    }

    private func create(_ a: JSONValue) -> AgentToolOutcome {
      let items = a["items"]?.array ?? []
      guard !items.isEmpty else { return .error("no_items", "items is empty.") }
      var results: [JSONValue] = []
      var shown = 0
      var allDirect = true
      var singleMatchesRequest = false
      var hasExtendedCreation = false
      let needsSubject = OneOffReminderRequest.missingSubject(turn.text, now: now, calendar: cal)
      let userWindow: (CaptureTimeWindow, Date)?
      if items.count == 1, !FastLane.hasMultipleActions(turn.text),
        let window = CaptureTimeWindow.detect(in: turn.text)
      {
        let requested = CaptureParser.parse(turn.text, now: now, calendar: cal)
        userWindow = requested.hour == nil ? (window, requested.day) : nil
      } else {
        userWindow = nil
      }
      for item in items.prefix(8) {
        if needsSubject {
          allDirect = false
          results.append([
            "error": "missing_title",
            "message": "Only a time was supplied. Ask what to remind the user about.",
          ])
          continue
        }
        switch capture(item, userWindow: userWindow) {
        case .failure(let error):
          allDirect = false
          results.append(JSONValue.parse(error.output) ?? .null)
        case .success(let c):
          let kind: ActionPolicy.Kind =
            c.kind == .event ? .event : (c.ringsAsAlarm ? .alarm : .reminder)
          var fields: Set<ActionPolicy.Field> = [.title]
          if c.hasDay { fields.insert(kind == .event ? .start : .due) }
          if c.repeatRule != nil { fields.insert(.repeatRule) }
          if c.ringsAsAlarm { fields.insert(.ringsAsAlarm) }
          let tier = ActionPolicy.tier(
            .init(
              tool: .proposeCreate, source: .agent, words: turn.words, kind: kind, fields: fields,
              askedForAction: turn.askedForAction, reportedSpeech: turn.reportedSpeech,
              previewFirst: turn.previewFirst || c.timeWindow != nil,
              onDeviceModel: turn.onDeviceModel,
              clearlyAdds: LocalPlanner.clearlyAdds(turn.text)))
          if case .refuse(let reason) = tier {
            allDirect = false
            var refused: [String: JSONValue] = [
              "error": "refused", "reason": .string(reason.rawValue),
            ]
            if reason == .reportedSpeech {
              refused["message"] =
                "The user is reporting what someone else said or plans; that is not a request. Create nothing. Reply briefly and offer to add it only if the user wants it for themselves."
            }
            results.append(.object(refused))
            continue
          }
          if tier != .direct || !ActionPolicy.autoAddReady(c) { allDirect = false }
          let key = [
            kind.rawValue, Self.fold(c.title), c.hasDay ? "\(c.day.timeIntervalSince1970)" : "",
            "\(c.hour ?? -1):\(c.minute)", "\(c.durationMinutes ?? 0)", c.listName ?? "",
            c.repeatRule ?? "",
          ].joined(separator: "|")
          let opened = book.open(
            tool: .proposeCreate, kind: kind.rawValue, tier: tier, run: turn.runID, contentKey: key)
          if !opened.duplicate {
            let card = AgentCard(
              id: opened.id, body: .create(c), tier: tier, why: why(item), chinese: turn.chinese)
            cards[opened.id] = card
            sink?.show(card)
            shown += 1
            if items.count == 1 && matchesRequestedCreation(c) { singleMatchesRequest = true }
            if items.count > 1 || c.repeatRule != nil || c.listName != nil
              || c.durationMinutes != nil
            {
              hasExtendedCreation = true
            }
          }
          results.append([
            "proposal_id": .string(opened.id),
            "status": .string(opened.duplicate ? "already_shown" : "shown_to_user"),
            "parsed": parsed(c),
            // Applied by the app right after your reply, with Undo; the app writes the receipt.
            "applied_after_reply": .bool(tier == .direct),
          ])
        }
      }
      var outcome = AgentToolOutcome(["results": .array(results)], cards: shown)
      // Skip the redundant closing LLM round-trip when every proposal is a clean direct creation
      // whose receipt will be written by code (preserving single-item mismatch checks).
      outcome.terminate =
        allDirect && shown > 0 && sink != nil
        && !ChatRouting.isQuestion(turn.text) && !OneOffReminderRequest.isQuestion(turn.text)
        && (singleMatchesRequest || hasExtendedCreation)
      return outcome
    }

    private func matchesRequestedCreation(_ capture: Capture) -> Bool {
      guard ActionPolicy.autoAddReady(capture), !FastLane.hasMultipleActions(turn.text),
        let requested = FastLane.localPreview(turn.text, items: [], now: now, calendar: cal)
      else { return false }
      return requested.policyKind == capture.policyKind
        && requested.hasDay == capture.hasDay && requested.listName == capture.listName
        && requested.ringsAsAlarm == capture.ringsAsAlarm && capture.timeWindow == nil
        && requested.repeatRule == capture.repeatRule
        && requested.timeWindow == nil && requested.hour == capture.hour
        && requested.minute == capture.minute && requested.day == capture.day
        && requested.durationMinutes == capture.durationMinutes
        && Self.fold(requested.title) == Self.fold(capture.title)
    }

    private func editItem(_ type: String, title: String, start: Date?, minutes: Int) -> EditItem {
      EditItem(id: "x", type: type, title: title, start: start, minutes: minutes, attendees: 0)
    }

    /// The new start an edit's `when_text` names. The words are only the destination ("今天12点半",
    /// "Friday", "6:45"), never a whole sentence, so a time in them is never read as naming the item.
    /// A day or time they name replaces that part of the item's start; a bare time stays on the
    /// item's day (an edit, not a new item); an alarm's ambiguous hour is in the morning. Words with
    /// neither ("推迟一小时") shift the start.
    private func newStart(_ words: String, item: EditItem) -> Date? {
      // A relative shift on an existing item ("1 hour later", "back 1 hour", "推迟半小时", "提前15分钟")
      // shifts the item's own start rather than adding to `now`.
      if let start = item.start,
        !RegexCache.containsMatch(#"\b(?:in|from\s+now)\b"#, in: words, caseInsensitive: true),
        let shift = Editing.postponeAmount(in: words)
      {
        return start.addingTimeInterval(TimeInterval(shift * 60))
      }
      guard let w = when(words, alarm: item.type == "alarm") else {
        return Editing.newStart(for: item, text: words, now: now, calendar: cal)
      }
      let today = cal.startOfDay(for: now)
      let day =
        w.namesDay ? (w.day ?? today) : (item.start.map { cal.startOfDay(for: $0) } ?? today)
      guard let hour = w.hour ?? item.start.map({ cal.component(.hour, from: $0) }) else {
        return nil
      }
      let minute =
        w.hour != nil ? w.minute : item.start.map { cal.component(.minute, from: $0) } ?? 0
      return cal.date(bySettingHour: hour, minute: minute, second: 0, of: day)
    }

    private func label(_ date: Date?) -> String {
      date.map { plannerDayLabel($0, runtime: runtime) } ?? (turn.chinese ? "无日期" : "No date")
    }

    /// Builds the change a propose_edit / propose_delete describes, or why it can't.
    private func change(
      _ shortID: String, resolved preResolved: Resolved? = nil,
      systemSnapshot preSnapshot: CalendarMoveSnapshot? = nil,
      operation op: (Date?) -> Result<AgentChange.Operation, AgentToolOutcome>
    ) -> Result<AgentChange, AgentToolOutcome> {
      let asked = AgentRouting.userAskedToMove(turn.text)
      switch preResolved ?? resolve(shortID) {
      case .task(let t)?:
        let operation: AgentChange.Operation
        switch op(t.due) {
        case .failure(let e): return .failure(e)
        case .success(let o): operation = o
        }
        let before: String
        switch operation {
        case .setList:
          before = t.listName.isEmpty ? (turn.chinese ? "提醒事项" : "Reminders") : t.listName
        case .setRepeat: before = t.repeatRule ?? (turn.chinese ? "不重复" : "Once")
        case .reopen: before = turn.chinese ? "已完成" : "Completed"
        default: before = label(t.due)
        }
        return .success(
          AgentChange(
            target: .task(t), operation: operation, title: t.title, before: before,
            after: after(operation, title: t.title), attendees: 0, isOrganizer: true,
            expectedTask: Ledger.snapshot(of: t), baseStart: t.due, itemID: shortID,
            userAskedToMove: asked))
      case .event(let e)?:
        guard e.repeatRule == nil else {
          return .failure(
            .error(
              "repeating_event",
              "Repeating events can't be changed from chat yet. Tell the user to open it in Calendar."
            ))
        }
        let operation: AgentChange.Operation
        switch op(e.start) {
        case .failure(let err): return .failure(err)
        case .success(let o): operation = o
        }
        if case .rename = operation {
          return .failure(
            .error("not_supported", "Renaming events isn't supported. Open the event to rename it.")
          )
        }
        if operation == .done || operation == .reopen {
          return .failure(.error("not_supported", "Events can't be marked done."))
        }
        if case .setList = operation {
          return .failure(.error("not_supported", "Events don't belong to reminder lists."))
        }
        if case .setRepeat = operation {
          return .failure(
            .error("not_supported", "Changing event recurrence isn't supported here."))
        }
        if case .setEnabled = operation {
          return .failure(.error("not_supported", "Only alarms can be turned on or off."))
        }
        let audience = calendar.audience(externalID: e.externalID)
        let n = audience?.attendees ?? 0
        return .success(
          AgentChange(
            target: .event(e), operation: operation, title: e.title,
            before: label(e.start), after: after(operation, title: e.title), attendees: n,
            isOrganizer: audience?.isOrganizer ?? true,
            expectedEvent: ToolRegistry.snapshot(of: .event(e), attendees: n), baseStart: e.start,
            itemID: shortID, userAskedToMove: asked))
      case .system(let identifier, let occurrence)?:
        let operation: AgentChange.Operation
        switch op(occurrence) {
        case .failure(let err): return .failure(err)
        case .success(let o): operation = o
        }
        guard case .move = operation else {
          return .failure(
            .error(
              "not_supported",
              "Only moving an Apple Calendar event is supported here. Tell the user to open it in Calendar."
            ))
        }
        guard
          let snapshot = preSnapshot
            ?? (try? calendar.moveSnapshot(externalID: identifier, occurrence: occurrence))
        else {
          return .failure(
            .error("not_available", "This event can't be changed here. Open it in Calendar."))
        }
        return .success(
          AgentChange(
            target: .system(snapshot), operation: operation, title: snapshot.title,
            before: label(snapshot.start), after: after(operation, title: snapshot.title),
            attendees: snapshot.audience.attendeeCount,
            isOrganizer: snapshot.audience.isOrganizer ?? true, baseStart: snapshot.start,
            itemID: shortID, userAskedToMove: asked))
      case .alarm(let alarm)?:
        let next = cal.nextDate(
          after: now, matching: DateComponents(hour: alarm.hour, minute: alarm.minute),
          matchingPolicy: .nextTime)
        let operation: AgentChange.Operation
        switch op(next) {
        case .failure(let err): return .failure(err)
        case .success(let o): operation = o
        }
        if operation == .done || operation == .reopen {
          return .failure(
            .error(
              "not_supported",
              "Stopping an alarm is not finishing a task; alarms can't be marked done."))
        }
        if case .setList = operation {
          return .failure(.error("not_supported", "Alarms don't belong to reminder lists."))
        }
        if case .setRepeat = operation {
          return .failure(.error("not_supported", "Changing alarm repeat isn't supported here."))
        }
        let before: String
        if case .setEnabled = operation {
          before = alarm.isOn ? (turn.chinese ? "开启" : "On") : (turn.chinese ? "关闭" : "Off")
        } else {
          before = ring(alarm, hour: alarm.hour, minute: alarm.minute)
        }
        return .success(
          AgentChange(
            target: .alarm(alarm), operation: operation, title: alarm.label,
            before: before,
            after: after(operation, title: alarm.label, alarm: alarm), attendees: 0,
            isOrganizer: true, expectedAlarm: alarm.activitySnapshot, baseStart: next,
            itemID: shortID,
            userAskedToMove: asked))
      case nil:
        return .failure(.error("unknown_id", "No item with that id. Call find_items first."))
      }
    }

    private func ring(_ alarm: OneAlarm, hour: Int, minute: Int) -> String {
      let time = String(format: "%02d:%02d", hour, minute)
      guard !alarm.weekdays.isEmpty else { return time }
      return AlarmPlan.repeatValue(weekdays: alarm.weekdays, calendar: cal) + " " + time
    }

    private func after(_ op: AgentChange.Operation, title: String, alarm: OneAlarm? = nil)
      -> String
    {
      switch op {
      case .move(let d):
        if let alarm, !alarm.weekdays.isEmpty {
          ring(alarm, hour: cal.component(.hour, from: d), minute: cal.component(.minute, from: d))
        } else {
          label(d)
        }
      case .rename(let name): name
      case .done: turn.chinese ? "标为完成" : "Mark completed"
      case .reopen: turn.chinese ? "重新打开" : "Reopen"
      case .setList(let name): name
      case .setRepeat(let rule): rule ?? (turn.chinese ? "不重复" : "Once")
      case .setEnabled(let on): on ? (turn.chinese ? "开启" : "On") : (turn.chinese ? "关闭" : "Off")
      case .delete: turn.chinese ? "删除" : "Delete"
      }
    }

    /// The single operation an edit's fields describe (one change per card).
    private func operation(_ a: JSONValue, kind: String, start: Date?, title: String)
      -> Result<AgentChange.Operation, AgentToolOutcome>
    {
      if let words = a["when_text"]?.string, !words.isEmpty {
        guard
          let date = newStart(
            words, item: editItem(kind, title: title, start: start, minutes: 60))
        else {
          return .failure(
            .error("unreadable_when", "Couldn't read “\(words)”. Ask the user for the new time."))
        }
        return .success(.move(date))
      }
      if let name = a["title"]?.string?.trimmingCharacters(in: .whitespaces), !name.isEmpty {
        return .success(.rename(name))
      }
      if let done = a["done"]?.bool {
        return .success(done ? .done : .reopen)
      }
      if let enabled = a["enabled"]?.bool {
        guard kind == "alarm" else {
          return .failure(.error("not_supported", "Only alarms can be turned on or off."))
        }
        return .success(.setEnabled(enabled))
      }
      if let rawList = a["list"]?.string, !rawList.trimmingCharacters(in: .whitespaces).isEmpty {
        guard kind == "task" else {
          return .failure(.error("not_supported", "Only reminders belong to lists."))
        }
        guard let resolvedList = listName(rawList) else {
          return .failure(
            .error("unknown_list", "There's no list named “\(rawList)”. Call list_lists."))
        }
        return .success(.setList(resolvedList))
      }
      if let rawRepeat = a["repeat"]?.string,
        !rawRepeat.trimmingCharacters(in: .whitespaces).isEmpty
      {
        guard kind == "task" else {
          return .failure(
            .error("not_supported", "Changing repeat is only supported for reminders."))
        }
        let lower = rawRepeat.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if ["never", "once", "不重复", "一次"].contains(lower) {
          return .success(.setRepeat(nil))
        }
        let parsed = CaptureParser.parse(rawRepeat, now: now, calendar: cal)
        guard let rule = parsed.repeatRule else {
          return .failure(
            .error("unreadable_repeat", "Couldn't read the repeat rule “\(rawRepeat)”."))
        }
        return .success(.setRepeat(rule))
      }
      return .failure(.error("no_change", "No field to change was given."))
    }

    private func show(_ change: AgentChange, why: String?) -> AgentToolOutcome {
      var change = change
      change.askedForAction = turn.askedForAction
      change.previewFirst = turn.previewFirst
      change.onDeviceModel = turn.onDeviceModel
      let tier = ActionPolicy.tier(change.request())
      if case .refuse(let reason) = tier {
        let hint: String
        switch reason {
        case .meetingsStayFixed:
          hint = "Meetings stay where they are unless the user explicitly asks to move this one."
        case .bulkDelete:
          hint =
            "Bulk deletion isn't supported from chat. Delete items one at a time or in Calendar/Reminders."
        default:
          hint = "This change isn't allowed."
        }
        return AgentToolOutcome([
          "error": "refused", "reason": .string(reason.rawValue), "message": .string(hint),
        ])
      }
      let opened = book.open(
        tool: change.isDelete ? .proposeDelete : .proposeEdit, kind: change.kind.rawValue,
        tier: tier, itemID: change.itemID, run: turn.runID)
      let card = AgentCard(
        id: opened.id, body: .change(change), tier: tier, why: why, chinese: turn.chinese)
      cards[opened.id] = card
      sink?.show(card)
      var out: [String: JSONValue] = [
        "proposal_id": .string(opened.id), "status": "shown_to_user",
        "before": .string(change.before), "after": .string(change.after),
        "applied_after_reply": .bool(tier == .direct),
      ]
      if !tier.allowsAddAll {
        out["needs_confirmation"] = .array(card.consequences.map(JSONValue.string))
      }
      var outcome = AgentToolOutcome(.object(out), cards: 1)
      outcome.terminate =
        tier == .direct && sink != nil
        && !ChatRouting.isQuestion(turn.text) && !OneOffReminderRequest.isQuestion(turn.text)
      return outcome
    }

    private func kindName(_ id: String) -> String {
      id.hasPrefix("e") ? "event" : (id.hasPrefix("a") ? "alarm" : "task")
    }

    private func edit(_ a: JSONValue) -> AgentToolOutcome {
      let shortID = a["id"]?.string ?? ""
      var fields = a
      let originalTurn = turn
      defer { turn = originalTurn }
      let answer = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
      if eveningAnswerID == shortID,
        answer.range(of: #"^([1-9]|1[01])(?:[:：][0-5][0-9])?$"#, options: .regularExpression) != nil
      {
        let parts = answer.replacingOccurrences(of: "：", with: ":").split(separator: ":")
        if let hour = Int(parts[0]), case .object(var object) = fields {
          object["when_text"] = .string(
            String(format: "%02d:%02d", hour + 12, parts.count > 1 ? Int(parts[1]) ?? 0 : 0))
          fields = .object(object)
          eveningAnswerID = nil
          turn.askedForAction = true
          turn.text = "move this item to " + answer + " pm"
        }
      }
      var preResolved: Resolved?
      var preSnapshot: CalendarMoveSnapshot?
      // A clock time supplied in a follow-up wins even if the tool repeats the old window.
      // Support any-day evening/afternoon/morning window expressions ("明天晚上", "tomorrow evening", etc.).
      if let words = fields["when_text"]?.string,
        let parsedEditWhen = Optional(when(words, alarm: kindName(shortID) == "alarm")),
        parsedEditWhen?.hour == nil,
        let editTimeWindow = CaptureTimeWindow.detect(in: words)
          ?? (["evening", "tonight", "晚上", "改到晚上"].contains(words.lowercased()) ? .evening : nil)
      {
        eveningTargetID = nil
        let start: Date?
        let duration: TimeInterval
        let target = resolve(shortID)
        preResolved = target
        switch target {
        case .event(let event)?:
          start = event.start
          duration = TimeInterval(event.durationMinutes * 60)
        case .system(let identifier, let occurrence)?:
          guard
            let snapshot = try? calendar.moveSnapshot(
              externalID: identifier, occurrence: occurrence)
          else {
            return .error("not_available", "Calendar access or this occurrence is unavailable.")
          }
          preSnapshot = snapshot
          start = snapshot.start
          duration = snapshot.end.timeIntervalSince(snapshot.start)
        case .task(let task)?:
          start = task.due
          duration = TimeInterval(task.durationMinutes * 60)
        case .alarm?:
          start = now
          duration = 0
        case nil: return .error("unknown_id", "Resolve the target first.")
        }
        let targetDay =
          parsedEditWhen?.namesDay == true ? (parsedEditWhen?.day ?? start) : (start ?? now)
        guard let targetDay, let interval = cal.dateInterval(of: .day, for: targetDay)
        else { return .error("missing_day", "Ask which day to use.") }
        guard let busy = busyIntervals(in: interval, excluding: shortID) else {
          return .error("not_available", "Calendar is still loading. Try again shortly.")
        }
        if editTimeWindow == .evening, turn.words == .user, turn.askedForAction,
          AgentRouting.userAskedToMove(turn.text)
        {
          eveningTargetID = shortID
        }
        guard
          let slot = editTimeWindow.suggestedTime(
            day: interval.start, now: now, busy: busy,
            durationMinutes: max(1, Int(duration / 60)), calendar: cal)
        else {
          return .error(
            "no_evening_gap",
            "No full-duration slot is available in that part of the day. Ask whether to use another day; do not move another item."
          )
        }
        let f = Self.eveningSlotFormatter
        if f.timeZone != cal.timeZone { f.timeZone = cal.timeZone }
        if case .object(var object) = fields {
          object["when_text"] = .string(f.string(from: slot))
          fields = .object(object)
        }
      }
      let result = change(shortID, resolved: preResolved, systemSnapshot: preSnapshot) { start in
        self.operation(fields, kind: self.kindName(shortID), start: start, title: "")
      }
      switch result {
      case .failure(let e): return e
      case .success(let c): return show(c, why: why(a))
      }
    }

    private func delete(_ a: JSONValue) -> AgentToolOutcome {
      if a["scope"]?.string == "series" {
        return .error(
          "not_supported", "Deleting a whole series isn't supported from chat. Open it in Calendar."
        )
      }
      let priorDeleteInRun = book.entries.contains {
        $0.run == turn.runID && $0.tool == .proposeDelete
      }
      let isBulkDelete =
        !turn.onDeviceModel && Editing.mentionsEverything(turn.text) || priorDeleteInRun
      if isBulkDelete {
        return AgentToolOutcome([
          "error": "refused", "reason": .string(ActionPolicy.Refusal.bulkDelete.rawValue),
          "message":
            "Bulk deletion isn't supported from chat. Delete items one at a time or open Calendar/Reminders.",
        ])
      }
      switch change(a["id"]?.string ?? "", operation: { _ in .success(.delete) }) {
      case .failure(let e): return e
      case .success(var c):
        c.isBulkDelete = isBulkDelete
        return show(c, why: why(a))
      }
    }

    private func revise(_ a: JSONValue) -> AgentToolOutcome {
      let id = a["proposal_id"]?.string ?? ""
      switch book.revisable(id) {
      case .failure(.unknown):
        return .error("unknown_proposal", "No card with that id.")
      case .failure(.decided(let status, let item)):
        return AgentToolOutcome([
          "error": "proposal_decided", "status": .string(status.rawValue),
          "item_id": item.map(JSONValue.string) ?? .null,
          "message":
            "That card was already decided by the user. Use propose_edit with item_id instead.",
        ])
      case .success(let entry):
        guard var card = cards[entry.id] else {
          return .error("unknown_proposal", "No card with that id.")
        }
        switch card.body {
        case .create(let c):
          var fields = a
          if case .object(var o) = fields {
            o["kind"] = nil
            fields = .object(o)
          }
          switch capture(fields, base: c) {
          case .failure(let e): return e
          case .success(let revised):
            card.body = .create(revised)
            if revised.timeWindow != nil {
              card.tier = .preview
              book.retier(id, .preview)
            }
            if let w = why(a) { card.why = w }
            cards[id] = card
            sink?.revise(card)
            return AgentToolOutcome(
              ["proposal_id": .string(id), "status": "revised", "parsed": parsed(revised)], cards: 1
            )
          }
        case .change(var change):
          switch operation(
            a, kind: kindName(change.itemID), start: change.baseStart, title: change.title)
          {
          case .failure(let e): return e
          case .success(let op):
            if change.isDelete != (op == .delete) {
              return .error("not_supported", "Make a new card for a different kind of change.")
            }
            change.operation = op
            if case .alarm(let alarm) = change.target {
              change.after = after(op, title: change.title, alarm: alarm)
            } else {
              change.after = after(op, title: change.title)
            }
            let tier = ActionPolicy.tier(change.request())
            if case .refuse(let reason) = tier {
              return AgentToolOutcome(["error": "refused", "reason": .string(reason.rawValue)])
            }
            card.body = .change(change)
            card.tier = tier
            book.retier(id, tier)
            cards[id] = card
            sink?.revise(card)
            return AgentToolOutcome(
              [
                "proposal_id": .string(id), "status": "revised", "before": .string(change.before),
                "after": .string(change.after),
              ], cards: 1)
          }
        case .tidy:
          return .error("not_supported", "Change rows on the Tidy card directly.")
        }
      }
    }

    private func tidy(_ a: JSONValue) -> AgentToolOutcome {
      let start = cal.startOfDay(for: now)
      var overdue = tasks(includeDone: false).filter { ($0.due ?? .distantFuture) < start }
      if let ids = a["ids"]?.array?.compactMap(\.string), !ids.isEmpty {
        let wanted: [OneTask] = ids.compactMap {
          if case .task(let t)? = resolve($0) { return t }
          return nil
        }
        overdue = overdue.filter { t in wanted.contains { $0 === t } }
      }
      guard !overdue.isEmpty else {
        return AgentToolOutcome(["status": "nothing_overdue"])
      }
      overdue = Array(overdue.prefix(50))
      let items = overdue.enumerated().compactMap { i, t in
        t.due.map {
          OverdueTidy.Item(id: i, due: $0, flagged: t.flagged, repeats: t.repeats != nil)
        }
      }
      let rows = OverdueTidy.suggest(items, now: now, calendar: cal).compactMap { s in
        overdue[s.id].due.map {
          TidyProposal.Row(task: overdue[s.id], expectedDue: $0, choice: s.choice)
        }
      }
      let tier = ActionPolicy.tier(
        .init(
          tool: .proposeTidy, source: .agent, words: turn.words, kind: .reminder, fields: [.due],
          askedForAction: turn.askedForAction, previewFirst: turn.previewFirst,
          onDeviceModel: turn.onDeviceModel))
      let opened = book.open(tool: .proposeTidy, kind: "reminder", tier: tier, run: turn.runID)
      let card = AgentCard(
        id: opened.id, body: .tidy(rows), tier: tier, why: why(a), chinese: turn.chinese)
      cards[opened.id] = card
      sink?.show(card)
      var outcome = AgentToolOutcome(
        [
          "proposal_id": .string(opened.id), "status": "shown_to_user",
          "rows": .number(Double(rows.count)), "applied_after_reply": .bool(tier == .direct),
        ],
        cards: 1)
      outcome.terminate =
        tier == .direct && sink != nil
        && !ChatRouting.isQuestion(turn.text) && !OneOffReminderRequest.isQuestion(turn.text)
      return outcome
    }

    // MARK: Card decisions (from the screen)

    /// Records what the user did with a card, so the model can read it back (revise, receipts).
    package func mark(_ id: String, _ status: AgentProposalBook.Status, created ref: String? = nil)
    {
      invalidateTurnCaches()
      var itemID: String?
      if let ref, let key = Optional(Ledger.comparisonKey(ref)) {
        let prefix = ref.contains("OneEvent") ? "e" : (ref.contains("OneAlarm") ? "a" : "t")
        itemID = history.shortID(for: key, prefix: prefix)
      }
      book.set(id, status: status, itemID: itemID)
    }

    /// One line per decided card, for compacted history.
    package var receipts: [String] {
      book.entries.filter(\.status.isDecided).map {
        "\($0.id) \($0.kind) \($0.status.rawValue)" + ($0.itemID.map { " item \($0)" } ?? "")
      }
    }

    // MARK: Apply (the code-owned write)

    /// Writes a change card after re-checking the item and the tier (§4.2). Nothing else writes.
    package func apply(_ id: String) async -> AgentApplyOutcome {
      guard let card = cards[id], case .change(let change) = card.body,
        book.entry(id)?.status == .open
      else { return AgentApplyOutcome(kind: .failed, message: nil) }
      let zh = card.chinese
      let stale =
        zh
        ? "这个条目在预览之后变了，卡片已作废。需要的话请重新说一次。"
        : "This item changed since the preview, so the card is void. Ask again for a current one."
      // Live facts, then the policy again.
      var live = change.attendees
      var changed = false
      switch change.target {
      case .task(let t):
        changed =
          t.isDeleted || t.modelContext == nil || change.expectedTask != Ledger.snapshot(of: t)
      case .event(let e):
        if e.isDeleted || e.modelContext == nil {
          changed = true
        } else {
          live = calendar.audience(externalID: e.externalID)?.attendees ?? 0
          changed =
            change.expectedEvent.map {
              $0 != ToolRegistry.snapshot(of: .event(e), attendees: $0.attendees)
            } ?? false
        }
      case .system(let s):
        if let now = try? calendar.moveSnapshot(externalID: s.externalID, occurrence: s.occurrence)
        {
          live = now.audience.attendeeCount
          changed = now.lastModified != s.lastModified || now.start != s.start
        } else {
          changed = true
        }
      case .alarm(let a):
        changed =
          a.isDeleted || a.modelContext == nil || change.expectedAlarm != a.activitySnapshot
      }
      switch ActionPolicy.recheck(
        shown: card.tier, now: change.request(attendees: live, changed: changed))
      {
      case .void:
        book.set(id, status: .void)
        return AgentApplyOutcome(kind: .void, message: stale)
      case .reconfirm(let tier):
        var c = card
        c.tier = tier
        if case .change(var ch) = c.body {
          ch.attendees = live
          c.body = .change(ch)
        }
        cards[id] = c
        book.retier(id, tier)
        return AgentApplyOutcome(
          kind: .reconfirm(tier),
          message: zh
            ? "情况有变：" + c.consequences.joined(separator: "，") + "。确认后再点一次。"
            : "Something changed: " + c.consequences.joined(separator: ", ")
              + ". Tap again to confirm.")
      case .apply: break
      }
      let outcome = await write(change, chinese: zh)
      invalidateTurnCaches()
      if outcome.kind == .applied {
        book.set(id, status: .applied)
        followAlarm(change, appliedBy: id)
      }
      if outcome.kind == .void { book.set(id, status: .void) }
      return outcome
    }

    private func followAlarm(_ change: AgentChange, appliedBy id: String) {
      guard case .alarm(let alarm) = change.target, !alarm.isDeleted, alarm.modelContext != nil
      else { return }
      for (other, card) in cards
      where other != id && book.entry(other)?.status == .open
        && book.entry(other)?.run == book.entry(id)?.run
      {
        guard case .change(var next) = card.body, case .alarm(let same) = next.target,
          same === alarm, next.expectedAlarm == change.expectedAlarm
        else { continue }
        next.expectedAlarm = alarm.activitySnapshot
        cards[other]?.body = .change(next)
      }
    }

    private func write(_ change: AgentChange, chinese zh: Bool) async -> AgentApplyOutcome {
      switch change.target {
      case .task(let task):
        guard let expected = change.expectedTask else { return AgentApplyOutcome(kind: .failed) }
        let op: AttachedItemEdit.Operation
        switch change.operation {
        case .move(let d): op = .move(d)
        case .rename(let n): op = .rename(n)
        case .done: op = .done
        case .reopen: op = .reopen
        case .setList(let l): op = .setList(l)
        case .setRepeat(let r): op = .setRepeat(r)
        case .setEnabled: return AgentApplyOutcome(kind: .failed)
        case .delete: op = .delete
        }
        do {
          let receipt = try actions.applyAttachedReminder(
            op, task: task, expected: expected, context: context)
          return AgentApplyOutcome(
            kind: .applied, message: nil,
            undo: {
              do {
                try receipt.undo()
                return nil
              } catch { return error.localizedDescription }
            })
        } catch AttachedReminderActions.Failure.changed {
          return AgentApplyOutcome(
            kind: .void,
            message: zh
              ? "这个提醒在预览之后变了，卡片已作废。需要的话请重新说一次。"
              : "This reminder changed since the preview, so the card is void. Ask again for a current one."
          )
        } catch {
          return AgentApplyOutcome(kind: .failed, message: error.localizedDescription)
        }
      case .event(let event):
        let edit: ChangeProposal.Edit
        switch change.operation {
        case .move(let d): edit = .move(d)
        case .delete: edit = .delete
        default: return AgentApplyOutcome(kind: .failed)
        }
        let result = ToolRegistry.apply(
          ChangeProposal(
            target: .event(event), edit: edit, oldText: change.before, attendees: change.attendees,
            expected: change.expectedEvent),
          context: context, calendar: calendar, actions: actions, ledger: ledger)
        // Undo of a calendar write is checked, not assumed: the card says Undone only if the event is back.
        let title = change.title
        let old = change.baseStart
        let context = self.context
        return outcome(result) {
          switch change.operation {
          case .move:
            return !event.isDeleted && event.modelContext != nil && event.start == old
          default:
            guard let old else { return false }
            var d = FetchDescriptor<OneEvent>(
              predicate: #Predicate { $0.title == title && $0.start == old })
            d.fetchLimit = 1
            return ((try? context.fetchCount(d)) ?? 0) > 0
          }
        }
      case .system(let snapshot):
        guard case .move(let start) = change.operation else {
          return AgentApplyOutcome(kind: .failed)
        }
        let result = ToolRegistry.apply(
          SystemMoveProposal(expected: snapshot, start: start), context: context,
          calendar: calendar, ledger: ledger, report: { _ in })
        return outcome(result.result)
      case .alarm(let alarm):
        let edit: AttachedAlarmChange.Edit
        switch change.operation {
        case .move(let d): edit = .move(d)
        case .rename(let n): edit = .rename(n)
        case .setEnabled(let on): edit = .setEnabled(on)
        case .delete: edit = .delete
        case .done, .reopen, .setList, .setRepeat: return AgentApplyOutcome(kind: .failed)
        }
        do {
          let proposal = try AttachedAlarmChange(alarm: alarm, edit: edit)
          let entry = try await actions.applyAttachedAlarm(proposal, context: context)
          let actions = self.actions
          let context = self.context
          return AgentApplyOutcome(
            kind: .applied, message: nil,
            undo: { await actions.undo(entry, context: context) })
        } catch {
          return AgentApplyOutcome(kind: .failed, message: error.localizedDescription)
        }
      }
    }

    private func outcome(_ result: WriteResult, verify: (() -> Bool)? = nil) -> AgentApplyOutcome {
      guard result.applied else {
        let stale = result.replies.contains { $0.contains("changed since the preview") }
        return AgentApplyOutcome(kind: stale ? .void : .failed, message: result.replies.last)
      }
      let undo = result.undo
      return AgentApplyOutcome(
        kind: .applied, message: nil,
        undo: undo.map { u in
          {
            u.run()
            if let verify, !verify() {
              return "Undo didn't go through, so the change stays. Open Calendar to check it."
            }
            return nil
          }
        })
    }
  }
#endif
