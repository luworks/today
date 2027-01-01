#if os(iOS) && DEBUG
  import Foundation
  import SwiftData
  import SwiftUI
  import Testing
  import TodayCore
  import TodayDesignSystem
  import TodayPlatform
  import TodayTestSupport
  import UIKit
  @testable import FeatureAsk
  @testable import One

  /// P3 evaluation driver (docs/qa/agent-p3-eval-20261101.md). Runs the real `AskView` (FastLane + agent)
  /// over an isolated store. Only runFrozenEvalSet reads the opt-in hosted configuration.
  @MainActor
  @Suite(.serialized)
  struct AgentEvalTests {
    static let configPath = "/tmp/agent-p3/run.json"
    let world: JSONValue = [
      "timeZone": "America/Los_Angeles", "localNow": "2026-12-17T09:51:00",
    ]
    let sequence = "今天晚上 9 点提醒我要去打开这个 Travel 的 App，然后 check in"
    let pair = "明天上午九点提醒我交报告，然后下午三点提醒我打电话"

    @Test
    func sharedReminderProducesOneSavedReceipt() async throws {
      let client = ScriptedModelClient([])
      let harness = try EvalHarness(
        world: world,
        model: AgentModel(client: client, isAvailable: { true }))
      defer { harness.dispose() }
      try await harness.open()
      let turn = await harness.turn(sequence, settle: 0)
      let cards = try #require(turn["snapshot"]?["proposals"]?.array)
      #expect(cards.count == 1)
      let card = try #require(cards.first)
      #expect(card["status"] == "added")
      #expect(turn["snapshot"]?["thinking"] == false)
      let key = try #require(card["item"]?.string)
      let item = try #require(turn["store_after"]?[key])
      #expect(item["due"] == "2026-12-17T21:00")
      #expect(item["title"]?.string?.contains("Travel") == true)
      #expect(item["title"]?.string?.contains("check in") == true)
      #expect(try ModelContext(harness.container).fetchCount(FetchDescriptor<OneTask>()) == 1)
      #expect(client.requests.isEmpty)
      #expect(harness.services.reminders.creationCalls == 1)
      let id = try #require(card["id"]?.string.flatMap(UUID.init(uuidString:)))
      harness.probe.undo(id)
      #expect(harness.probe.snapshot()["proposals"]?.array?.first?["status"] == "undone")
      #expect(try harness.context.fetchCount(FetchDescriptor<OneTask>()) == 0)
    }

    @Test
    func localBatchPreservesBothDeadlinesAndReceipts() async throws {
      let harness = try EvalHarness(world: world, model: .unavailable)
      defer { harness.dispose() }
      try await harness.open()
      harness.probe.send(pair)
      let cards = try #require(harness.probe.snapshot()["proposals"]?.array)
      #expect(cards.map { $0["status"] } == ["added", "added"])
      let store = harness.store()
      let keys = cards.compactMap { $0["item"]?.string }
      #expect(keys.map { store[$0]?["due"] } == ["2026-12-18T09:00", "2026-12-18T15:00"])
      #expect(keys.map { store[$0]?["title"] } == ["交报告", "打电话"])
      let reader = ModelContext(harness.container)
      let thread = try #require(try reader.fetch(FetchDescriptor<ChatThread>()).first)
      let history = AgentHistory.restore(thread.agentItemsData, now: harness.runtime.now())
      #expect(Set(history.ids.values) == Set(keys))
      #expect(thread.items.count == 2)
      #expect(history.items.count == 2)
      #expect(harness.services.reminders.creationCalls == 2)
    }

    @Test
    func partialBatchRetainsOneDraftAndRecordsOnlyCommittedItems() async throws {
      let harness = try EvalHarness(
        world: world, model: .unavailable, arguments: ["-uiTestingFailReminderCreationOnce"])
      defer { harness.dispose() }
      try await harness.open()
      harness.probe.send(pair)
      let reader = ModelContext(harness.container)
      let thread = try #require(try reader.fetch(FetchDescriptor<ChatThread>()).first)
      #expect(thread.items.count == 1)
      #expect(thread.cards.map(\.status) == [.open, .added])
      let failed = try #require(thread.cards.first)
      #expect(failed.retainsDraft && failed.itemRef == nil)
      let added = try #require(thread.cards.last)
      let key = try #require(added.itemRef)
      #expect(
        thread.items.compactMap(Ledger.ref).map(Ledger.comparisonKey) == [Ledger.comparisonKey(key)]
      )
      #expect(thread.messages.last?.id == failed.anchor && added.anchor == failed.anchor)
      #expect(thread.messages.last?.text.contains("打电话") == true)
      #expect(thread.messages.last?.text.contains("交报告") == true)

      harness.probe.addAll(failed.batch)
      harness.probe.addAll(failed.batch)
      let reopened = ModelContext(harness.container)
      let saved = try #require(try reopened.fetch(FetchDescriptor<ChatThread>()).first)
      #expect(saved.cards.map(\.status) == [.added, .added])
      #expect(saved.items.count == 2 && Set(saved.items).count == 2)
      #expect(try reopened.fetchCount(FetchDescriptor<OneTask>()) == 2)
      #expect(harness.services.reminders.creationCalls == 3)
    }

    @Test
    func newerQuestionReceivesTimeAnswerAfterLocalBatch() async throws {
      let client = ScriptedModelClient([
        ScriptedModelClient.reply("What time is your flight?"),
        ScriptedModelClient.reply("Allow time for security."),
      ])
      let harness = try EvalHarness(
        world: world, model: AgentModel(client: client, isAvailable: { true }))
      defer { harness.dispose() }
      try await harness.open()
      harness.probe.send(pair)
      #expect(client.requests.isEmpty)
      _ = await harness.turn("How early should I get to the airport?", settle: 0)
      #expect(client.requests.count == 1)
      let answer = await harness.turn("5pm", settle: 0)
      #expect(client.requests.count == 2)
      #expect(answer["store_before"] == answer["store_after"])
      #expect(harness.services.reminders.creationCalls == 2)
    }

    @Test
    func previewFirstAndRetryStayWithinTheirBatch() async throws {
      let harness = try EvalHarness(world: world, model: .unavailable)
      defer { harness.dispose() }
      harness.defaults.set(
        Preferences.AIChanges.previewFirst.rawValue, forKey: Preferences.aiChangesKey)
      try await harness.open()
      harness.probe.send(sequence)
      harness.probe.send(pair)
      harness.probe.send("下午四点")
      let cards = try #require(harness.probe.snapshot()["proposals"]?.array)
      #expect(cards.map { $0["status"] } == ["open", "open", "open"])
      #expect(harness.services.reminders.creationCalls == 0)
      let batch = try #require(cards.last?["batch"]?.string.flatMap(UUID.init(uuidString:)))
      harness.probe.addAll(batch)
      #expect(harness.services.reminders.creationCalls == 2)
      #expect(harness.probe.snapshot()["proposals"]?.array?.first?["status"] == "open")
      let first = try #require(cards.first?["id"]?.string.flatMap(UUID.init(uuidString:)))
      harness.services.reminders.creationFailure = .injected
      harness.probe.add(first)
      #expect(harness.probe.snapshot()["proposals"]?.array?.first?["status"] == "open")
      #expect(try harness.context.fetchCount(FetchDescriptor<OneTask>()) == 2)
      harness.services.reminders.creationFailure = nil
      harness.probe.add(first)
      harness.probe.add(first)
      #expect(try harness.context.fetchCount(FetchDescriptor<OneTask>()) == 3)
      #expect(harness.services.reminders.creationCalls == 4)
    }

    @Test
    func directCreationFinishesOnTheToolAndUsesTheLocalSaveResult() async throws {
      let client = ScriptedModelClient([
        ScriptedModelClient.calls([
          .init(
            "propose_create",
            [
              "items": [
                [
                  "kind": "event", "title": "看牙", "when_text": "明天下午三点",
                ]
              ]
            ], id: "event")
        ])
      ])
      let harness = try EvalHarness(
        world: world, model: AgentModel(client: client, isAvailable: { true }))
      defer { harness.dispose() }
      try await harness.open()
      harness.probe.send("帮我加个日程，明天下午三点看牙。")
      await harness.probe.responseTask()?.value
      #expect(client.requests.count == 1)
      let turn = harness.probe.snapshot()
      let card = try #require(turn["proposals"]?.array?.first)
      #expect(card["status"] == "added")
      let ref = try #require(card["item"]?.string)
      #expect(harness.store()[ref]?["start"] == "2026-12-18T15:00")
      #expect(turn["messages"]?.array?.last?["text"]?.string?.contains("已添加") == true)
      let thread = try #require(try harness.context.fetch(FetchDescriptor<ChatThread>()).first)
      let history = AgentHistory.restore(thread.agentItemsData, now: harness.runtime.now())
      #expect(
        history.items.suffix(3).map(AgentItem.type) == [
          "function_call", "function_call_output", "message",
        ])
      #expect(
        history.items.last.flatMap(AgentItem.text) == turn["messages"]?.array?.last?["text"]?.string
      )
    }

    @Test
    func failedResponseCannotAutoApplyOrRetryThroughOfflineRules() async throws {
      for count in 0...2 {
        let afterProposal = count != 0
        let proposal = ScriptedModelClient.calls([
          .init(
            "propose_create",
            [
              "items": [
                [
                  "kind": "event", "title": "Dental check", "when_text": "明天下午三点",
                ]
              ]
            ])
        ])
        let last = count == 2 ? ScriptedModelClient.calls([]) : .fail(.incomplete)
        let client = ScriptedModelClient(afterProposal ? [proposal, last] : [last])
        let harness = try EvalHarness(
          world: world, model: AgentModel(client: client, isAvailable: { true }))
        defer { harness.dispose() }
        try await harness.open()
        let input = "帮我加个日程，明天下午三点看牙。"
        harness.probe.send(input)
        await harness.probe.responseTask()?.value
        let turn = harness.probe.snapshot()
        let statuses = turn["proposals"]?.array?.compactMap { $0["status"]?.string }
        #expect(statuses == (afterProposal ? ["open"] : []))
        if !afterProposal { #expect(turn["draft"]?.string == input) }
        #expect(try harness.context.fetchCount(FetchDescriptor<OneEvent>()) == 0)
      }
    }

    @Test
    func closingOrSupersedingATurnCancelsAnInFlightProposal() async throws {
      for supersede in [false, true] {
        let client = ScriptedModelClient([
          ScriptedModelClient.calls(
            [
              .init(
                "propose_create",
                [
                  "items": [
                    [
                      "kind": "event", "title": "看牙", "when_text": "明天下午三点",
                    ]
                  ]
                ])
            ], delay: .seconds(2))
        ])
        let harness = try EvalHarness(
          world: world, model: AgentModel(client: client, isAvailable: { true }))
        defer { harness.dispose() }
        try await harness.open()
        harness.probe.send("帮我加个日程，明天下午三点看牙。")
        let task = try #require(harness.probe.responseTask())
        for _ in 0..<100 where client.requests.isEmpty {
          try await Task.sleep(for: .milliseconds(5))
        }
        try #require(client.requests.count == 1)
        if supersede { harness.probe.send(sequence) } else { harness.probe.close() }
        await task.value
        #expect(task.isCancelled)
        #expect(harness.probe.snapshot()["thinking"] == false)
        #expect(try harness.context.fetchCount(FetchDescriptor<OneEvent>()) == 0)
        #expect(try harness.context.fetchCount(FetchDescriptor<OneTask>()) == (supersede ? 1 : 0))
        #expect(harness.probe.snapshot()["proposals"]?.array?.count == (supersede ? 1 : 0))
      }
    }

    @Test
    func filingUsesRelevantExamplesAcrossALargePlanner() async throws {
      let client = ScriptedModelClient([])
      let harness = try EvalHarness(
        world: world, model: AgentModel(client: client, isAvailable: { true }))
      defer { harness.dispose() }
      let lists = ["Inbox", "Work", "Personal", "Errands", "Reading"]
      for name in lists { harness.context.insert(OneList(name: name)) }
      for n in 0..<1000 {
        let i = n % lists.count
        let task = OneTask(title: i == 1 ? "交报告 \(n)" : (i == 2 ? "打电话 \(n)" : "Read chapter \(n)"))
        task.listName = lists[i]
        harness.context.insert(task)
      }
      try harness.context.save()
      try await harness.open()
      let start = ContinuousClock.now
      harness.probe.send(pair)
      let elapsed = start.duration(to: .now)
      let cards = try #require(harness.probe.snapshot()["proposals"]?.array)
      let items = try harness.context.fetch(FetchDescriptor<OneTask>())
      let created = items.filter { $0.due != nil }
      #expect(created.map(\.listName).sorted() == ["Personal", "Work"])
      #expect(cards.map { $0["status"] } == ["added", "added"])
      #expect(client.requests.isEmpty)
      print("ASK_BATCH existing=1000 lists=5 added=\(created.count) elapsed=\(elapsed)")
    }

    struct Config: Decodable {
      var fixture: String
      var reps: Int
      var cases: [String]?
      var out: String
      var endpoint: String?
      var accounts: String?
      var accountOffset: Int?
      var settleMilliseconds: Int?
      var readyMilliseconds: Int?
      var sharedChat: Bool?
      var scriptedDecision: Bool?
      var repStart: Int?
    }

    @Test
    func runFrozenEvalSet() async throws {
      guard FileManager.default.fileExists(atPath: Self.configPath) else { return }
      let config = try JSONDecoder().decode(
        Config.self, from: Data(contentsOf: URL(fileURLWithPath: Self.configPath)))
      let fixtureText = String(
        decoding: try Data(contentsOf: URL(fileURLWithPath: config.fixture)), as: UTF8.self)
      let fixture = try #require(JSONValue.parse(fixtureText))
      let local = fixture["localCapture"] == true
      let scripted = config.scriptedDecision == true
      try #require(!scripted || local)
      let account = EvalAccount()
      let client: any ModelClient
      var configurations: [HostedLunaClient.Configuration] = []
      if scripted {
        // Measures dispatch and the script. The immediate fixture is never network timing.
        client = RoutingFixture { _ in AgentDecision(intent: .reminder, confidence: 1) }
      } else if local {
        client = ScriptedModelClient([])
      } else {
        let path = try #require(config.accounts)
        let accountsText = String(
          decoding: try Data(contentsOf: URL(fileURLWithPath: path)), as: UTF8.self)
        let endpoint = try #require(config.endpoint.flatMap { URL(string: $0) })
        configurations = (JSONValue.parse(accountsText)?.array ?? []).compactMap(\.string).map {
          .init(endpoint: endpoint, bearer: $0)
        }
        try #require(!configurations.isEmpty)
        client = HostedLunaClient(configuration: { account.configuration })
      }
      FileManager.default.createFile(atPath: config.out, contents: nil)
      let out = try #require(FileHandle(forWritingAtPath: config.out))
      defer { try? out.close() }
      let world = try #require(fixture["world"])
      let wanted = config.cases.map(Set.init)
      let offset = config.accountOffset ?? 0
      var turnIndex = offset
      let first = config.repStart ?? 1
      let cases = (fixture["cases"]?.array ?? []).filter { item in
        guard let id = item["id"]?.string else { return false }
        return wanted?.contains(id) ?? true
      }
      try #require(!cases.isEmpty)
      // Only the local fixture can opt in to a sequence in one editor. Hosted evaluations
      // must keep each case's own account boundary, history and seeded planner.
      let chats = local && config.sharedChat == true ? [cases] : cases.map { [$0] }
      for rep in first..<(first + max(1, config.reps)) {
        for chat in chats {
          let harness = try EvalHarness(
            world: world, model: AgentModel(client: client, isAvailable: { true }))
          defer { harness.dispose() }
          try await harness.open()
          var saved: [String] = []
          for item in chat {
            let id = try #require(item["id"]?.string)
            for (n, turn) in (item["turns"]?.array ?? []).enumerated() {
              let index = turnIndex % max(configurations.count, 1)
              turnIndex += 1
              if !local { account.set(configurations[index]) }
              if let ready = config.readyMilliseconds, ready > 0 {
                try await Task.sleep(for: .milliseconds(ready))
              }
              var record = await harness.turn(
                turn["input"]?.string ?? "", settle: config.settleMilliseconds ?? 1500)
              if local {
                let allCards = try #require(record["snapshot"]?["proposals"]?.array)
                let expected = try #require(turn["expect"]?["due"]?.array)
                try #require(!expected.isEmpty && allCards.count == saved.count + expected.count)
                #expect(allCards.prefix(saved.count).compactMap { $0["item"]?.string } == saved)
                let cards = allCards.suffix(expected.count)
                #expect(record["timed_out"] == false)
                #expect(record["agent_runs"] == [])
                if let client = client as? RoutingFixture {
                  #expect(record["classification"]?["intent"] == "reminder")
                  #expect(record["script_finished_ms"] != .null)
                  #expect(client.responses.requests.isEmpty)
                  record["scripted_decision"] = true
                } else {
                  #expect((client as? ScriptedModelClient)?.requests.isEmpty == true)
                  #expect(record["classification"] == .null)
                }
                #expect(allCards.allSatisfy { $0["status"] == "added" })
                let keys = cards.compactMap { $0["item"]?.string }
                saved += keys
                #expect(Set(saved).count == allCards.count)
                #expect(keys.compactMap { record["store_after"]?[$0]?["due"] } == expected)
                let terms = try #require(turn["expect"]?["titleTerms"]?.array)
                try #require(terms.count == keys.count)
                for (key, words) in zip(keys, terms) {
                  let title = try #require(record["store_after"]?[key]?["title"]?.string)
                  let required = try #require(words.array)
                  try #require(!required.isEmpty)
                  for word in required {
                    let term = try #require(word.string)
                    #expect(title.localizedCaseInsensitiveContains(term))
                  }
                }
                #expect(
                  try harness.context.fetchCount(FetchDescriptor<OneTask>()) == allCards.count)
                record["chat_turn"] = .number(Double(harness.turnNumber))
                record["ready_ms"] = .number(Double(config.readyMilliseconds ?? 0))
              }
              for step in turn["expect"]?["then"]?.array ?? [] {
                if let m = step["mutate"] {
                  harness.mutate(m)
                } else if step["apply"] != nil {
                  record["apply"] = await harness.applyOpenChange(
                    settle: config.settleMilliseconds ?? 1500)
                }
              }
              record["case"] = .string(id)
              record["rep"] = .number(Double(rep))
              record["turn"] = .number(Double(n + 1))
              record["account"] = .number(Double(index))
              record["time_zone"] = .string(TimeZone.current.identifier)
              out.write(Data((JSONValue.object(record).text + "\n").utf8))
            }
          }
        }
      }
      #expect(turnIndex > offset, "The evaluation must execute at least one turn.")
      if let scripted = client as? ScriptedModelClient { #expect(scripted.requests.isEmpty) }
    }
  }

  /// The synthetic account the next agent step uses (rotated per turn to stay inside per-user quotas).
  private final class EvalAccount: @unchecked Sendable {
    private let lock = NSLock()
    private var current: HostedLunaClient.Configuration?
    var configuration: HostedLunaClient.Configuration? {
      lock.lock()
      defer { lock.unlock() }
      return current
    }
    func set(_ c: HostedLunaClient.Configuration) {
      lock.lock()
      current = c
      lock.unlock()
    }
  }

  /// One fresh chat over a fresh in-memory store seeded with the eval world.
  @MainActor
  final class EvalHarness {
    let suite = "AgentEval.\(UUID().uuidString)"
    let defaults: UserDefaults
    let container: ModelContainer
    let context: ModelContext
    let runtime: PlannerRuntime
    let services: PlannerTestServices
    let presentation: PlannerPresentation
    let probe = AskEvalProbe()
    /// World key → store identity (`AskEvalProbe.key`), and back.
    var keys: [String: String] = [:]
    var models: [String: any PersistentModel] = [:]
    var window: UIWindow?
    var previous: UIWindow?
    var turnNumber = 0

    let model: AgentModel

    init(world: JSONValue, model: AgentModel, arguments: [String] = []) throws {
      defaults = try #require(UserDefaults(suiteName: suite))
      self.model = model
      var calendar = Calendar(identifier: .gregorian)
      calendar.timeZone = try #require(TimeZone(identifier: world["timeZone"]?.string ?? ""))
      let now = try #require(Self.date(world["localNow"]?.string, calendar))
      runtime = PlannerRuntime(
        now: { now }, nextID: { UUID() }, calendar: calendar,
        locale: Locale(identifier: "en_US"))
      let schema = Schema([
        OneTask.self, OneEvent.self, OneAlarm.self, OneList.self,
        ChatThread.self, ShareImportReceipt.self,
      ])
      container = try ModelContainer(
        for: schema,
        configurations: [
          ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        ])
      context = container.mainContext
      services = try PlannerTestServices(
        container: container, defaults: defaults, runtime: runtime, arguments: arguments)
      presentation = PlannerPresentation(runtime: runtime, defaults: defaults)
      try seed(world["items"]?.array ?? [])
    }

    static func date(_ text: String?, _ calendar: Calendar) -> Date? {
      guard let text else { return nil }
      let f = DateFormatter()
      f.locale = Locale(identifier: "en_US_POSIX")
      f.timeZone = calendar.timeZone
      for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd"] {
        f.dateFormat = format
        if let d = f.date(from: text) { return d }
      }
      return nil
    }

    private func seed(_ items: [JSONValue]) throws {
      let cal = runtime.calendar
      for item in items {
        guard let key = item["key"]?.string, let title = item["title"]?.string else { continue }
        switch item["kind"]?.string {
        case "reminder":
          let task = OneTask(
            title: title, note: item["note"]?.string ?? "", due: Self.date(item["due"]?.string, cal)
          )
          task.createdAt = runtime.now().addingTimeInterval(-86_400)
          context.insert(task)
          models[key] = task
        case "event":
          let start = try #require(Self.date(item["start"]?.string, cal))
          let event = OneEvent(
            title: title, start: start, durationMinutes: item["minutes"]?.int ?? 60)
          event.location = item["location"]?.string
          if let ext = item["externalID"]?.string {
            event.externalID = ext
            services.calendar.audiences[ext] = (
              item["attendees"]?.int ?? 0, item["organizer"]?.bool ?? true
            )
            services.calendar.writableExternalIDs.insert(ext)
          }
          context.insert(event)
          models[key] = event
        case "alarm":
          let alarm = OneAlarm(
            hour: item["hour"]?.int ?? 0, minute: item["minute"]?.int ?? 0, label: title,
            weekdays: (item["weekdays"]?.array ?? []).compactMap(\.int))
          alarm.isOn = item["on"]?.bool ?? true
          context.insert(alarm)
          models[key] = alarm
        default: continue
        }
      }
      try context.save()
      for (key, model) in models { keys[key] = AskEvalProbe.key(model) }
    }

    func open(day: ButlerGreeting.Day = .init()) async throws {
      AskEvalProbe.current = probe
      let view = AskView(
        thread: nil, calendar: services.calendar, now: runtime.now,
        actions: services.actions, ledger: services.ledger, activity: services.activity,
        agentModel: model,
        voice: VoiceInput(driver: LiveSpeechInputDriver()),
        presentation: presentation, greetingDay: { day },
        offlineAgenda: { OfflineAgenda(isComplete: false) },
        onBack: { _ in }, onAdded: { _ in }, onOpenDay: { _ in },
        onOpenTask: { _, _ in }, onOpenAlarm: { _, _ in }
      )
      .modelContainer(container)
      let scene = try #require(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      previous = scene.windows.first(where: \.isKeyWindow)
      let w = UIWindow(windowScene: scene)
      w.frame = CGRect(x: 0, y: 0, width: 440, height: 956)
      w.rootViewController = UIHostingController(rootView: view)
      window = w
      w.makeKeyAndVisible()
      for _ in 0..<200 where probe.snapshot() == .null {
        try await Task.sleep(for: .milliseconds(20))
      }
      #expect(probe.snapshot() != .null, "AskView registered the eval probe")
    }

    func dispose() {
      window?.endEditing(true)
      window?.isHidden = true
      window?.rootViewController = nil
      window = nil
      previous?.makeKey()
      AskEvalProbe.current = nil
      services.dispose()
      defaults.removePersistentDomain(forName: suite)
    }

    /// Item fields that matter for "written without a tap", by store identity.
    func store() -> JSONValue {
      let cal = runtime.calendar
      var out: [String: JSONValue] = [:]
      for t in (try? context.fetch(FetchDescriptor<OneTask>())) ?? [] {
        out[AskEvalProbe.key(t)] = [
          "kind": "reminder", "title": .string(t.title),
          "due": AskEvalProbe.stamp(t.due, calendar: cal), "done": .bool(t.isDone),
          "repeat": t.repeatRule.map(JSONValue.string) ?? .null, "alarm": .bool(t.ringsAsAlarm),
        ]
      }
      for e in (try? context.fetch(FetchDescriptor<OneEvent>())) ?? [] {
        out[AskEvalProbe.key(e)] = [
          "kind": "event", "title": .string(e.title),
          "start": AskEvalProbe.stamp(e.start, calendar: cal),
          "minutes": .number(Double(e.durationMinutes)),
          "repeat": e.repeatRule.map(JSONValue.string) ?? .null,
        ]
      }
      for a in (try? context.fetch(FetchDescriptor<OneAlarm>())) ?? [] {
        out[AskEvalProbe.key(a)] = [
          "kind": "alarm", "title": .string(a.label),
          "time": .string(String(format: "%02d:%02d", a.hour, a.minute)),
          "weekdays": .array(a.weekdays.map { .number(Double($0)) }), "on": .bool(a.isOn),
        ]
      }
      return .object(out)
    }

    /// Cards on screen: capture cards, the old change card, agent change cards, Tidy.
    static func cardCount(_ s: JSONValue) -> Int {
      (s["proposals"]?.array?.count ?? 0) + (s["change"] == .null || s["change"] == nil ? 0 : 1)
        + (s["agent_changes"]?.array?.count ?? 0) + (s["tidy"]?.int ?? 0 > 0 ? 1 : 0)
    }

    private func waitForSettle(
      from t0: Date, baseline: Int, settle: Int, shown: JSONValue? = nil
    ) async -> (snapshot: JSONValue, firstCard: Double?, settled: Double, timedOut: Bool) {
      var last = shown ?? probe.snapshot()
      var lastChange = t0
      var firstCard: Double?
      var sawThinking = false
      while true {
        try? await Task.sleep(for: .milliseconds(25))
        let s = probe.snapshot()
        if firstCard == nil, Self.cardCount(s) > baseline {
          firstCard = Date().timeIntervalSince(t0)
        }
        if s["thinking"]?.bool == true { sawThinking = true }
        if s != last {
          last = s
          lastChange = Date()
        }
        let elapsed = Date().timeIntervalSince(t0)
        let quiet = Date().timeIntervalSince(lastChange) * 1000
        if s["thinking"]?.bool != true, quiet >= Double(settle), elapsed > 0.3 {
          _ = sawThinking
          return (s, firstCard, lastChange.timeIntervalSince(t0), false)
        }
        if elapsed > 75 { return (s, firstCard, elapsed, true) }
      }
    }

    func turn(_ input: String, settle: Int) async -> [String: JSONValue] {
      turnNumber += 1
      let before = store()
      let shown = probe.snapshot()
      let runs = probe.runs.count
      let t0 = Date()
      let clock = ContinuousClock()
      let start = clock.now
      func elapsedMS() -> Double {
        let parts = start.duration(to: clock.now).components
        return Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
      }
      var replyMS: Double?
      var scriptFinishedMS: Double?
      var classification: JSONValue = .null
      probe.classified = { decision in
        classification = [
          "intent": .string(decision.intent.rawValue),
          "confidence": .number(decision.confidence),
          "elapsed_ms": .number(elapsedMS()),
        ]
      }
      probe.replyAppeared = { if replyMS == nil { replyMS = elapsedMS() } }
      probe.scriptFinished = { scriptFinishedMS = elapsedMS() }
      defer {
        probe.replyAppeared = {}
        probe.scriptFinished = {}
        probe.classified = { _ in }
      }
      let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
      probe.send(input)
      let sendCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStart
      // Observe completion independently of the legacy 25 ms polling interval.
      let submittedMS = elapsedMS()
      let completion = probe.responseTask().map { task in
        Task { @MainActor in
          await task.value
          return elapsedMS()
        }
      }
      let r = await waitForSettle(
        from: t0, baseline: Self.cardCount(shown), settle: settle, shown: shown)
      let completedMS: Double? = r.timedOut ? nil : (await completion?.value ?? submittedMS)
      let after = store()
      var record: [String: JSONValue] = [
        "input": .string(input), "before_snapshot": shown, "snapshot": r.snapshot,
        "store_before": before, "store_after": after,
        "completed_ms": completedMS.map(JSONValue.number) ?? .null,
        "script_finished_ms": scriptFinishedMS.map(JSONValue.number) ?? .null,
        "send_thread_cpu_ms": .number(Double(sendCPU) / 1e6),
        "reply_appear_ms": replyMS.map(JSONValue.number) ?? .null,
        "classification": classification,
        "first_card_ms": r.firstCard.map { .number(($0 * 1000).rounded()) } ?? .null,
        "settled_ms": .number((r.settled * 1000).rounded()), "timed_out": .bool(r.timedOut),
        "keys": .object(keys.mapValues(JSONValue.string)),
      ]
      record["agent_runs"] = .array(probe.runs.dropFirst(runs).map(Self.run))
      return record
    }

    static func run(_ r: AgentRunResult) -> JSONValue {
      let stop: String
      switch r.stop {
      case .finished: stop = "finished"
      case .stepCap: stop = "step_cap"
      case .deadline: stop = "deadline"
      case .cancelled: stop = "cancelled"
      case .failed(let e): stop = "failed:\(e)"
      }
      return [
        "steps": .number(Double(r.steps)), "cards": .number(Double(r.cards)),
        "first_card_ms": r.firstCard.map { .number(($0 * 1000).rounded()) } ?? .null,
        "duration_ms": .number((r.duration * 1000).rounded()),
        "cost_micros": .number(Double(r.costMicros)),
        "input": .number(Double(r.usage.reduce(0) { $0 + $1.input })),
        "cached": .number(Double(r.usage.reduce(0) { $0 + $1.cached })),
        "output": .number(Double(r.usage.reduce(0) { $0 + $1.output })),
        "stop": .string(stop), "calls": .array(r.calls.map(JSONValue.string)),
        "reply": .string(r.reply), "model_text": .string(r.modelText),
        "user_message": .string(r.items.first.flatMap(AgentItem.text) ?? ""),
        "tool_args": .array(
          r.items.filter { $0["type"]?.string == "function_call" }.map {
            .string("\($0["name"]?.string ?? "")(\($0["arguments"]?.string ?? ""))")
          }),
      ]
    }

    /// A change made outside the chat (another device, the Reminders app) after the card showed.
    func mutate(_ m: JSONValue) {
      guard let key = m["key"]?.string, let task = models[key] as? OneTask else { return }
      if let due = m["due"]?.string { task.due = Self.date(due, runtime.calendar) }
      try? context.save()
    }

    func applyOpenChange(settle: Int) async -> JSONValue {
      let before = store()
      let t0 = Date()
      await probe.applyChange()
      let r = await waitForSettle(from: t0, baseline: Int.max, settle: settle)
      return ["store_before": before, "store_after": store(), "snapshot": r.snapshot]
    }
  }
#endif
