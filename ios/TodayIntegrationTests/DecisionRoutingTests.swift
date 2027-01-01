#if os(iOS) && DEBUG
  import Foundation
  import SwiftData
  import Testing
  import TodayCore
  import TodayPlatform
  @testable import FeatureAsk
  @testable import One

  struct RoutingFixture: ModelClient, DecisionClient {
    var responses = ScriptedModelClient([])
    let classify: @Sendable (String) async throws -> AgentDecision

    func decide(_ text: String) async throws -> AgentDecision { try await classify(text) }
    func respond(_ request: AgentRequest) -> AsyncThrowingStream<AgentEvent, any Error> {
      responses.respond(request)
    }
  }

  /// Keep the window and DEBUG probe serialized with all other Ask end-to-end cases.
  extension AgentEvalTests {
    @Test
    func decisionPrecedesTheScriptAndOnlyGetsTheSubmittedText() async throws {
      let first = sequence
      let second = pair
      let client = RoutingFixture { text in
        #expect(text == first || text == second)
        return AgentDecision(intent: .reminder, confidence: 0.99)
      }
      let h = try EvalHarness(
        world: world, model: AgentModel(client: client, isAvailable: { true }))
      defer { h.dispose() }
      try await h.open()
      for text in [first, second] {
        let turn = await h.turn(text, settle: 0)
        #expect(turn["classification"]?["intent"] == "reminder")
        #expect(turn["agent_runs"] == [])
        #expect(turn["snapshot"]?["thinking"] == false)
      }
      let cards = try #require(h.probe.snapshot()["proposals"]?.array)
      let keys = cards.compactMap { $0["item"]?.string }
      #expect(Set(keys).count == 3)
      #expect(
        keys.map { h.store()[$0]?["due"] } == [
          "2026-12-17T21:00", "2026-12-18T09:00", "2026-12-18T15:00",
        ])
      #expect(client.responses.requests.isEmpty)
      #expect(h.services.reminders.creationCalls == 3)
      let reader = ModelContext(h.container)
      let thread = try #require(try reader.fetch(FetchDescriptor<ChatThread>()).first)
      #expect(thread.items.count == 3)
    }

    @Test
    func alarmAndCalendarScriptsSaveTheRequestedKindAndSupportUndo() async throws {
      let cases: [(AgentDecision.Intent, String, String, Int?)] = [
        (.alarm, "明早七点半叫我起床", "起床", nil),
        (.event, "帮我加个日程，明天下午三点看牙。", "看牙", nil),
        (.event, "明天下午三点到四点安排团队会议", "团队会议", 60),
        (.event, "Schedule a team meeting tomorrow from 3pm to 4:30pm", "team meeting", 90),
      ]
      for (intent, text, title, minutes) in cases {
        let client = RoutingFixture { _ in AgentDecision(intent: intent, confidence: 0.98) }
        let h = try EvalHarness(
          world: world, model: AgentModel(client: client, isAvailable: { true }))
        defer { h.dispose() }
        try await h.open()
        h.probe.send(text)
        await h.probe.responseTask()?.value
        #expect(client.responses.requests.isEmpty)
        let cards = try #require(h.probe.snapshot()["proposals"]?.array)
        try #require(cards.count == 1)
        #expect(cards[0]["status"] == "added")
        let item = try #require(cards[0]["item"]?.string)
        let saved = try #require(h.store()[item])
        #expect(saved["kind"]?.string == intent.rawValue)
        #expect(saved["title"]?.string == title)
        if intent == .alarm {
          #expect(saved["time"] == "07:30")
          #expect(saved["on"] == true)
        } else {
          #expect(saved["start"] == "2026-12-18T15:00")
          if let minutes { #expect(saved["minutes"]?.int == minutes) }
        }
        let id = try #require(cards[0]["id"]?.string.flatMap(UUID.init(uuidString:)))
        h.probe.undo(id)
        #expect(h.store()[item] == nil)
      }
    }

    @Test
    func neitherAHighScoreNorAProposedTitleCanFillAnEmptyReminder() async throws {
      let responses = ScriptedModelClient([
        ScriptedModelClient.calls([
          .init(
            "propose_create",
            [
              "items": [["kind": "reminder", "title": "Check email", "when_text": "今天下午两点"]]
            ], id: "generated")
        ]),
        ScriptedModelClient.reply("What do you want to be reminded about?"),
      ])
      let client = RoutingFixture(responses: responses) { _ in
        AgentDecision(intent: .reminder, confidence: 0.91)
      }
      let h = try EvalHarness(
        world: world, model: AgentModel(client: client, isAvailable: { true }))
      defer { h.dispose() }
      try await h.open()
      h.probe.send("今天下午两点提醒我")
      await h.probe.responseTask()?.value
      #expect(responses.requests.count == 2)
      #expect(h.probe.snapshot()["proposals"] == [])
      #expect(h.services.reminders.creationCalls == 0)
      #expect(h.store() == [:])
    }

    @Test
    func chatAndReadRoutesCannotAutoApplyAToolCall() async throws {
      for intent in [AgentDecision.Intent.chat, .query] {
        let responses = ScriptedModelClient([
          ScriptedModelClient.calls([
            .init(
              "propose_create",
              [
                "items": [["kind": "event", "title": "看牙", "when_text": "明天下午三点"]]
              ], id: "not-an-action")
          ]),
          ScriptedModelClient.reply("Would you like to add this?"),
        ])
        let client = RoutingFixture(responses: responses) { _ in
          AgentDecision(intent: intent, confidence: 1)
        }
        let h = try EvalHarness(
          world: world, model: AgentModel(client: client, isAvailable: { true }))
        defer { h.dispose() }
        try await h.open()
        h.probe.send("帮我加个日程，明天下午三点看牙。")
        await h.probe.responseTask()?.value
        #expect(responses.requests.count == 2)
        #expect(h.probe.snapshot()["proposals"]?.array?.first?["status"] == "open")
        #expect(h.store() == [:])
      }
    }

    @Test
    func aLateDecisionCannotCreateAfterCloseOrAnotherSend() async throws {
      for supersede in [false, true] {
        let (pending, gate) = AsyncStream<Void>.makeStream()
        let first = sequence
        let client = RoutingFixture { text in
          if text == first {
            gate.yield()
            // Simulate a transport returning a valid answer despite cancellation.
            try? await Task.sleep(for: .seconds(5))
          }
          return AgentDecision(intent: .reminder, confidence: 1)
        }
        let h = try EvalHarness(
          world: world, model: AgentModel(client: client, isAvailable: { true }))
        defer {
          gate.finish()
          h.dispose()
        }
        try await h.open()
        h.probe.send(first)
        let task = try #require(h.probe.responseTask())
        for await _ in pending { break }
        #expect(h.services.reminders.creationCalls == 0)
        #expect(h.probe.snapshot()["proposals"] == [])
        if supersede {
          h.probe.send(pair)
          await h.probe.responseTask()?.value
        } else {
          h.probe.close()
        }
        await task.value
        #expect(task.isCancelled)
        #expect(h.services.reminders.creationCalls == (supersede ? 2 : 0))
        #expect(h.probe.snapshot()["thinking"] == false)
        #expect(client.responses.requests.isEmpty)
      }
    }

    @Test
    func chatUncertaintyOrMismatchedScriptsTakeOneResponsesPath() async throws {
      let inputs: [(String, AgentDecision.Intent, Double)] = [
        ("Should I travel in winter?", .chat, 1),
        (sequence, .reminder, 0.89),
        (sequence, .uncertain, 1),
        (sequence, .event, 1),
        ("He said “remind me at 9pm to pack and then leave”", .reminder, 1),
        ("九点提醒我交报告，然后帮我查下明天的日程", .reminder, 1),
        ("明早七点叫我起床，上午九点开会，下午三点提醒我交报告", .uncertain, 1),
      ]
      for (text, intent, confidence) in inputs {
        let model = ScriptedModelClient([ScriptedModelClient.reply("Can you clarify?")])
        let client = RoutingFixture(responses: model) { _ in
          AgentDecision(intent: intent, confidence: confidence)
        }
        let h = try EvalHarness(
          world: world, model: AgentModel(client: client, isAvailable: { true }))
        defer { h.dispose() }
        try await h.open()
        h.probe.send(text)
        await h.probe.responseTask()?.value
        #expect(model.requests.count == 1, "\(text)")
        #expect(h.probe.runs.count == 1)
        #expect(h.store() == [:])
        #expect(h.probe.snapshot()["proposals"] == [])
      }
    }

    @Test
    func uncertainOrBrokenClassificationNeverFallsBackToAnAutomaticWrite() async throws {
      for broken in [true, false] {
        let model = ScriptedModelClient([.fail(.network)])
        let client = RoutingFixture(responses: model) { _ in
          if broken { throw ModelClientError.incomplete }
          return AgentDecision(intent: .uncertain, confidence: 1)
        }
        let h = try EvalHarness(
          world: world, model: AgentModel(client: client, isAvailable: { true }))
        defer { h.dispose() }
        try await h.open()
        h.probe.send(sequence)
        await h.probe.responseTask()?.value
        #expect(model.requests.count == 1)
        #expect(h.services.reminders.creationCalls == 0)
        #expect(h.probe.snapshot()["draft"]?.string == sequence)
        #expect(h.store() == [:])
      }
    }

    @Test
    func slowClassificationStillAllowsOneConversationalReply() async throws {
      for timedOut in [true, false] {
        let model = ScriptedModelClient([ScriptedModelClient.reply("Let's plan your next steps.")])
        let client = RoutingFixture(responses: model) { _ in
          if timedOut { throw ModelClientError.network }
          return AgentDecision(intent: .uncertain, confidence: 0)
        }
        let h = try EvalHarness(
          world: world, model: AgentModel(client: client, isAvailable: { true }))
        defer { h.dispose() }
        try await h.open()
        h.probe.send("你好，接下来我应该先做些什么呢？")
        await h.probe.responseTask()?.value
        #expect(model.requests.count == 1)
        #expect(
          h.probe.snapshot()["messages"]?.array?.last?["text"]?.string
            == "Let's plan your next steps.")
        #expect(h.store().isEmpty)
        #expect(h.probe.snapshot()["proposals"] == [])
      }
    }

    @Test
    func offlineOrOldWorkersKeepLocalCaptureAndAvoidAnotherRequest() async throws {
      for failure in [
        ModelClientError.network, .quota("rate_limit"), .unavailable,
        .rejected("decisions_unavailable"),
      ] {
        let client = RoutingFixture { _ in throw failure }
        let h = try EvalHarness(
          world: world, model: AgentModel(client: client, isAvailable: { true }))
        defer { h.dispose() }
        try await h.open()
        h.probe.send(pair)
        await h.probe.responseTask()?.value
        #expect(h.services.reminders.creationCalls == 2)
        #expect(client.responses.requests.isEmpty)
      }
    }

    @Test
    func theOfflineModelAddsEditsAndAnswersWhenTheNetworkFails() async throws {
      let client = RoutingFixture { _ in throw ModelClientError.network }
      let model = AgentModel(
        client: client, isAvailable: { true },
        local: .init(
          isReady: { true },
          generate: { request in
            let said = request.messages.last?.content ?? ""
            if said.contains("User: 帮我记一下") {
              return
                #"{"actions":[{"do":"add","kind":"reminder","title":"给阳台的花浇水","when":"明天下午三点"}]}"#
            }
            if said.contains("User: 把浇水"),
              let range = said.range(
                of: #"t\d+(?= reminder [^\n]*浇水)"#, options: .regularExpression)
            {
              return #"{"actions":[{"do":"edit","id":"\#(said[range])","when":"下午五点"}]}"#
            }
            return "浇水之前先摸摸土，干了再浇。"
          }))
      let h = try EvalHarness(world: world, model: model)
      defer { h.dispose() }
      try await h.open()
      func send(_ text: String) async {
        h.probe.send(text)
        await h.probe.responseTask()?.value
        await h.probe.responseTask()?.value
      }

      await send("帮我记一下，明天下午三点要给阳台的花浇水，别忘了")
      guard case .object(let added) = h.store(), let key = added.keys.first else {
        Issue.record("nothing was added")
        return
      }
      #expect(h.store()[key]?["due"] == "2026-12-18T15:00")

      await send("把浇水的那个改到下午五点吧")
      #expect(h.store()[key]?["due"] == "2026-12-18T15:00")
      await h.probe.applyChange()
      #expect(h.store()[key]?["due"] == "2026-12-18T17:00")

      await send("给花浇水有什么建议？")
      let snapshot = h.probe.snapshot()
      #expect(
        snapshot["messages"]?.array?.last?["text"]?.string == "浇水之前先摸摸土，干了再浇。")
      #expect(snapshot["thinking"] == false)
    }

    @Test
    func aFailedOfflineModelSaysSoAndKeepsTheDraft() async throws {
      let h = try EvalHarness(
        world: world,
        model: AgentModel(
          client: ScriptedModelClient([]), isAvailable: { false },
          local: .init(isReady: { true }, generate: { _ in throw ModelClientError.unavailable })))
      defer { h.dispose() }
      try await h.open()
      h.probe.send("给花浇水有什么建议？")
      await h.probe.responseTask()?.value
      let snapshot = h.probe.snapshot()
      #expect(snapshot["thinking"] == false)
      #expect(snapshot["messages"]?.array?.count == 2)
      #expect(snapshot["messages"]?.array?.last?["text"]?.string?.contains("Luna AI") == true)
      #expect(h.store() == [:])
    }

    @Test
    func nextEventUsesOnlyTheDeviceSnapshot() async throws {
      let client = RoutingFixture { _ in AgentDecision(intent: .query, confidence: 0.99) }
      let h = try EvalHarness(
        world: world, model: AgentModel(client: client, isAvailable: { true }))
      defer { h.dispose() }
      let day = ButlerGreeting.Day(today: [
        .init(title: "Planning review", start: h.runtime.now().addingTimeInterval(600))
      ])
      try await h.open(day: day)
      h.probe.send("今天下一个日程是什么？")
      await h.probe.responseTask()?.value
      let messages = try #require(h.probe.snapshot()["messages"]?.array)
      #expect(messages.last?["text"]?.string?.contains("Planning review") == true)
      #expect(client.responses.requests.isEmpty)
      #expect(h.store() == [:])
    }
  }
#endif
