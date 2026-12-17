import XCTest

@testable import TodayCore

/// The on-phone agent loop with a scripted model (docs/engineering/ai-agent-architecture.md §1.4, §3 O7).
@MainActor
final class AgentRunnerTests: XCTestCase {
  typealias Call = ScriptedModelClient.Call

  /// A toolbox that behaves like the planner's: reads return data, writes register a card in an
  /// `AgentProposalBook` and never write.
  final class Toolbox: AgentToolbox {
    var book = AgentProposalBook()
    var run = "run-1"
    var log: [String] = []
    var canFinish = false

    func run(_ call: AgentToolCall) async -> AgentToolOutcome {
      log.append(call.name)
      guard let tool = call.tool else { return .error("unknown_tool", call.name) }
      if !tool.isWrite {
        return AgentToolOutcome(["items": [["id": "t17", "title": "[QA] Dentist"]]])
      }
      switch tool {
      case .reviseProposal:
        let id = call.args["proposal_id"]?.string ?? ""
        switch book.revisable(id) {
        case .success: return AgentToolOutcome(["proposal_id": .string(id), "status": "revised"])
        case .failure(.decided(let status, let item)):
          return AgentToolOutcome([
            "error": "proposal_decided", "status": .string(status.rawValue),
            "item_id": item.map(JSONValue.string) ?? .null,
          ])
        case .failure(.unknown): return .error("unknown_proposal", id)
        }
      case .proposeDelete:
        let id = book.open(
          tool: tool, kind: "event", tier: .confirmConsequence([.deletesEvent]), run: run)
        return AgentToolOutcome(["proposal_id": .string(id.id), "status": "shown"], cards: 1)
      default:
        let key = call.args["items"]?.text
        let opened = book.open(
          tool: tool, kind: "reminder", tier: .preview, itemID: call.args["id"]?.string,
          run: run, contentKey: tool == .proposeCreate ? key : nil)
        var outcome = AgentToolOutcome(
          ["proposal_id": .string(opened.id), "status": "shown"], cards: opened.duplicate ? 0 : 1)
        outcome.terminate = canFinish && !opened.duplicate
        return outcome
      }
    }
  }

  private func runner(
    _ steps: [ScriptedModelClient.Step], toolbox: Toolbox = Toolbox(), maxSteps: Int = 6
  ) -> (PiAgent, ScriptedModelClient, Toolbox) {
    let client = ScriptedModelClient(steps)
    return (
      PiAgent(client: client, toolbox: toolbox, maxSteps: maxSteps),
      client, toolbox
    )
  }

  // MARK: The loop

  private struct Stream: ModelClient {
    let events: [AgentEvent]
    var failure: ModelClientError? = nil

    func respond(_ request: AgentRequest) -> AsyncThrowingStream<AgentEvent, any Error> {
      AsyncThrowingStream { continuation in
        for event in events { continuation.yield(event) }
        continuation.finish(throwing: failure)
      }
    }
  }

  func testTruncatedChangedOrDuplicatedCallsNeverReachThePlanner() async {
    let early = AgentEvent.functionCall(callID: "a", name: "propose_create", arguments: "{}")
    let call = AgentItem.functionCall(callID: "a", name: "propose_create", arguments: "{}")
    let changed = AgentItem.functionCall(callID: "a", name: "propose_delete", arguments: "{}")
    let malformed = AgentItem.functionCall(callID: "b", name: "propose_edit", arguments: "[")
    for stream in [
      Stream(events: [early]), Stream(events: [early], failure: .network),
      Stream(events: [early, .completed(output: [], usage: nil)]),
      Stream(events: [.textDelta("Done"), .completed(output: [], usage: nil)]),
      Stream(events: [.completed(output: [["type": "reasoning"]], usage: nil)]),
      Stream(events: [.completed(output: [call, .null], usage: nil)]),
      Stream(events: [.completed(output: [AgentItem.userMessage("Done")], usage: nil)]),
      Stream(events: [
        .completed(
          output: [["role": "assistant", "status": "incomplete", "content": "OK"]], usage: nil)
      ]),
      Stream(events: [early, .completed(output: [changed], usage: nil)]),
      Stream(events: [.completed(output: [call, malformed], usage: nil)]),
      Stream(events: [.completed(output: [call, call], usage: nil)]),
      Stream(events: [.completed(output: [call], usage: nil), early]),
    ] {
      let box = Toolbox()
      let result = await PiAgent(client: stream, toolbox: box).run(
        history: [], message: "Add a reminder", runID: "r", chinese: false)
      XCTAssertEqual(result.stop, .failed(.incomplete))
      XCTAssertFalse(result.canFallBack)
      XCTAssertTrue(box.log.isEmpty)
      XCTAssertTrue(result.items.isEmpty)
    }
  }

  func testRejectionCompactsOnlyBeforeFirstSuccessAndCountsBothAttempts() async {
    let history = [AgentItem.userMessage("earlier")]
    let compact = [AgentItem.userMessage("short")]
    let (agent, client, _) = runner([.fail(.replayRejected), ScriptedModelClient.reply("Welcome")])
    var retries = 0
    let result = await agent.run(history: history, message: "Hello", runID: "r", chinese: false) {
      retries += 1
      return compact
    }
    XCTAssertEqual(retries, 1)
    XCTAssertEqual(client.requests.map(\.runID), ["r", "r"])
    XCTAssertEqual(client.requests.last?.input, compact + [AgentItem.userMessage("Hello")])
    XCTAssertEqual(result.steps, 2)
    XCTAssertEqual(result.reply, "Welcome")

    let (another, next, box) = runner([
      ScriptedModelClient.calls([Call("propose_create", id: "p")]), .fail(.replayRejected),
      ScriptedModelClient.reply("Should not run"),
    ])
    let failed = await another.run(
      history: history, message: "Add milk", runID: "s", chinese: false
    ) {
      XCTFail("A prepared card cannot be replayed")
      return []
    }
    XCTAssertEqual(failed.stop, .failed(.replayRejected))
    XCTAssertFalse(failed.canFallBack)
    XCTAssertEqual(next.requests.count, 2)
    XCTAssertEqual(box.log, ["propose_create"])
    XCTAssertEqual(failed.items.last?["call_id"], "p")
  }

  func testUnreplayableHistoryCanRecoverButCannotResetTheRunBudget() async {
    let invalid = AgentItem.functionCall(callID: "c", name: "unknown", arguments: "{}")
    let (agent, client, _) = runner([
      .fail(.rejected("invalid_item")), .fail(.replayRejected),
      ScriptedModelClient.reply("Unexpected"),
    ])
    let result = await agent.run(history: [invalid], message: "Hi", runID: "r", chinese: false) {
      []
    }
    XCTAssertEqual(
      client.requests.map(\.input),
      [[invalid, AgentItem.userMessage("Hi")], [AgentItem.userMessage("Hi")]])
    XCTAssertEqual(result.stop, .failed(.replayRejected))
    XCTAssertFalse(result.canFallBack)
  }

  func testTerminalToolRetainsAllReplayItemsAndNeverClaimsToHaveSaved() async {
    let box = Toolbox()
    box.canFinish = true
    let (agent, client, _) = runner(
      [
        ScriptedModelClient.calls([Call("propose_create", id: "p")]),
        ScriptedModelClient.reply("I saved it"),
      ], toolbox: box)
    let result = await agent.run(history: [], message: "Add milk", runID: "r", chinese: false)
    XCTAssertEqual(result.stop, .finished)
    XCTAssertEqual(client.requests.count, 1)
    XCTAssertEqual(result.usage.count, 1)
    XCTAssertEqual(
      result.items.map(AgentItem.type), ["message", "function_call", "function_call_output"])
    XCTAssertEqual(result.items.last?["call_id"], "p")
    XCTAssertEqual(result.reply, AgentReply.cardsReady(1, chinese: false))
    XCTAssertTrue(result.modelText.isEmpty)
  }

  func testReadsFinishBeforeTheProposalAndReplayInModelOrder() async {
    final class Reads: AgentToolbox {
      let first = AsyncStream<Void>.makeStream()
      let second = AsyncStream<Void>.makeStream()
      var completed: [String] = []

      func run(_ call: AgentToolCall) async -> AgentToolOutcome {
        // Neither read can finish alone. Force b to complete before a even if b starts first.
        if call.callID == "a" {
          first.continuation.finish()
          for await _ in second.stream {}
        } else if call.callID == "b" {
          for await _ in first.stream {}
          second.continuation.finish()
        }
        completed.append(call.callID)
        var outcome = AgentToolOutcome(output: call.callID)
        outcome.terminate = call.callID == "p"
        return outcome
      }
    }
    let box = Reads()
    let client = ScriptedModelClient([
      ScriptedModelClient.calls([
        Call("get_agenda", id: "a"), Call("find_items", id: "b"), Call("propose_create", id: "p"),
        Call("find_items", id: "after"),
      ]),
      ScriptedModelClient.reply("Here is the agenda."),
    ])
    let agent = PiAgent(client: client, toolbox: box, deadline: 5)
    let result = await agent.run(
      history: [], message: "Show my day and add milk", runID: "r", chinese: false)
    XCTAssertEqual(box.completed, ["b", "a", "p", "after"])
    XCTAssertEqual(client.requests.count, 2)
    XCTAssertEqual(result.calls, ["get_agenda", "find_items", "propose_create", "find_items"])
    let outputs = result.items.filter { AgentItem.type($0) == "function_call_output" }
    XCTAssertEqual(outputs.compactMap { $0["call_id"]?.string }, ["a", "b", "p", "after"])
    XCTAssertEqual(outputs.compactMap { $0["output"]?.string }, ["a", "b", "p", "after"])
    XCTAssertEqual(result.reply, "Here is the agenda.")
  }

  func testDeadlineAndCancelledRunsDoNotExecutePendingProposals() async {
    let delayed = ScriptedModelClient.calls([Call("propose_create", id: "a")], delay: .seconds(30))
    let box = Toolbox()
    let client = ScriptedModelClient([delayed, delayed])
    let limited = PiAgent(client: client, toolbox: box, deadline: 0.01)
    let timed = await limited.run(history: [], message: "Add milk", runID: "one", chinese: false)
    XCTAssertEqual(timed.stop, .deadline)
    let agent = PiAgent(client: client, toolbox: box)
    let task = Task {
      await agent.run(history: [], message: "Add bread", runID: "two", chinese: false)
    }
    await Task.yield()
    task.cancel()
    let cancelled = await task.value
    XCTAssertEqual(cancelled.stop, .cancelled)
    XCTAssertTrue(box.log.isEmpty)
    XCTAssertTrue(cancelled.items.isEmpty)
  }

  func testMultiStepLoopReplaysItemsAndShowsTwoCards() async {
    let (r, client, box) = runner([
      ScriptedModelClient.calls([Call("find_items", ["query": "牙医"], id: "c1")]),
      ScriptedModelClient.calls([
        Call("propose_edit", ["id": "t17", "when_text": "4点"], id: "c2"),
        Call("propose_create", ["items": [["kind": "reminder", "title": "买牛奶"]]], id: "c3"),
      ]),
      ScriptedModelClient.reply("准备好了两张卡，点了才会生效。"),
    ])
    let result = await r.run(
      history: [], message: "把牙医改到4点，顺便提醒我买牛奶", runID: "run-1", chinese: true)
    XCTAssertEqual(result.stop, .finished)
    XCTAssertEqual(result.steps, 3)
    XCTAssertEqual(result.cards, 2)
    XCTAssertNotNil(result.firstCard)
    XCTAssertEqual(box.log, ["find_items", "propose_edit", "propose_create"])
    XCTAssertEqual(result.reply, "准备好了两张卡，点了才会生效。")
    // Each step replays everything before it, verbatim, with the outputs right after their calls.
    XCTAssertEqual(client.requests.count, 3)
    XCTAssertTrue(client.requests.allSatisfy { $0.runID == "run-1" && $0.toolsVersion == "v1" })
    let third = client.requests[2].input
    XCTAssertEqual(
      third.map { AgentItem.type($0) },
      [
        "message", "function_call", "function_call_output", "function_call", "function_call",
        "function_call_output", "function_call_output",
      ])
    XCTAssertEqual(third[2]["call_id"], "c1")
    XCTAssertEqual(result.items.count, third.count + 1)
    XCTAssertEqual(result.usage.count, 3)
    XCTAssertEqual(result.costMicros, result.usage.map(\.costMicros).reduce(0, +))
  }

  func testHistoryComesFirstAndTheUserMessageCarriesTheContext() async {
    let history = [AgentItem.userMessage("earlier"), AgentItem.assistantMessage("ok")]
    let (r, client, _) = runner([ScriptedModelClient.reply("Hi.")])
    _ = await r.run(
      history: history, message: "hello\n\n[Context] now: 2026-11-01", runID: "r", chinese: false)
    let input = client.requests[0].input
    XCTAssertEqual(Array(input.prefix(2)), history)
    XCTAssertEqual(AgentItem.text(input[2]), "hello\n\n[Context] now: 2026-11-01")
    XCTAssertFalse(
      input.contains { AgentItem.role($0) == "system" || AgentItem.role($0) == "developer" })
  }

  func testTheRunStopsAtSixStepsAndSaysItIsUnfinished() async {
    let looping = (1...8).map { i in
      ScriptedModelClient.calls([Call("find_items", ["query": .string("x\(i)")], id: "c\(i)")])
    }
    let (r, client, _) = runner(looping)
    let result = await r.run(history: [], message: "loop", runID: "r", chinese: true)
    XCTAssertEqual(result.stop, .stepCap)
    XCTAssertEqual(result.steps, 6)
    XCTAssertEqual(client.requests.count, 6, "the Worker would refuse a 7th step")
    XCTAssertEqual(result.reply, AgentReply.unfinished(cards: 0, chinese: true))
    // Every call has its output, so the history stays replayable.
    let calls = result.items.filter { AgentItem.type($0) == "function_call" }.count
    let outputs = result.items.filter { AgentItem.type($0) == "function_call_output" }.count
    XCTAssertEqual(calls, outputs)
  }

  func testAFailedFirstStepLeavesNoHistoryAndKeepsTheDraft() async {
    let (r, _, _) = runner([.fail(.network)])
    let result = await r.run(history: [], message: "offline", runID: "r", chinese: true)
    XCTAssertEqual(result.stop, .failed(.network))
    XCTAssertTrue(result.items.isEmpty)
    XCTAssertEqual(result.reply, AgentReply.unavailable(.network, chinese: true))
    XCTAssertTrue(result.reply.contains("草稿"))
  }

  func testAnUnknownToolGetsAnErrorOutputNotACrash() async {
    let (r, client, _) = runner([
      ScriptedModelClient.calls([Call("send_email", ["to": "x"], id: "c1")]),
      ScriptedModelClient.reply("I can't send email."),
    ])
    let result = await r.run(history: [], message: "email Alex", runID: "r", chinese: false)
    XCTAssertEqual(result.stop, .finished)
    let output = client.requests[1].input.last
    XCTAssertEqual(AgentItem.type(output!), "function_call_output")
    XCTAssertTrue(output?["output"]?.string?.contains("unknown_tool") ?? false)
  }

  // MARK: The reply can't claim a write

  func testTheReplyCanNeverClaimItIsDone() async {
    for claim in [
      "I've added the reminder.", "Done! Moved to 4pm.", "The dentist has been moved to 4.",
      "已帮你添加买牛奶的提醒。", "已经把牙医改到4点了", "设置好了", "搞定！",
    ] {
      let (r, _, _) = runner([
        ScriptedModelClient.calls([
          Call("propose_create", ["items": [["kind": "reminder", "title": "Milk"]]], id: "c1")
        ]),
        ScriptedModelClient.reply(claim),
      ])
      let chinese = AgentReply.isChinese(claim)
      let result = await r.run(history: [], message: claim, runID: "r", chinese: chinese)
      XCTAssertEqual(result.reply, AgentReply.cardsReady(1, chinese: chinese), claim)
      XCTAssertEqual(result.modelText, claim)
    }
  }

  func testOrdinaryAnswersAreKept() {
    for answer in [
      "你明天有两个安排：上午10点的会议和下午3点的牙医。", "A card is ready to move your dentist appointment to 4pm.",
      "You have nothing scheduled tomorrow.", "卡片准备好了，你点 Add 才会添加。",
    ] {
      XCTAssertFalse(AgentReply.claimsDone(answer), answer)
      XCTAssertEqual(AgentReply.finalize(answer, cards: 1, chinese: true), answer)
    }
    XCTAssertEqual(AgentReply.finalize("", cards: 0, chinese: false), "Nothing was changed.")
  }

  // MARK: Cards

  func testReviseProposalOnADecidedCardFailsWithTheItemID() async {
    let box = Toolbox()
    let first = box.book.open(tool: .proposeCreate, kind: "reminder", tier: .preview, run: "r0")
    box.book.set(first.id, status: .added, itemID: "t7")
    let (r, client, _) = runner(
      [
        ScriptedModelClient.calls([
          Call("revise_proposal", ["proposal_id": .string(first.id), "when_text": "5点"], id: "c1")
        ]),
        ScriptedModelClient.calls([Call("propose_edit", ["id": "t7", "when_text": "5点"], id: "c2")]
        ),
        ScriptedModelClient.reply("卡片准备好了。"),
      ], toolbox: box)
    let result = await r.run(history: [], message: "其实是5点", runID: "r1", chinese: true)
    let output = JSONValue.parse(client.requests[1].input.last?["output"]?.string ?? "")
    XCTAssertEqual(output?["error"], "proposal_decided")
    XCTAssertEqual(output?["status"], "added")
    XCTAssertEqual(output?["item_id"], "t7")
    XCTAssertEqual(box.log, ["revise_proposal", "propose_edit"])
    XCTAssertEqual(result.cards, 1)
    XCTAssertEqual(box.book.entry("p2")?.itemID, "t7")
    XCTAssertEqual(box.book.entry(first.id)?.status, .added, "the decided card is untouched")
  }

  func testReviseProposalOnAnOpenCardIsAllowed() {
    var book = AgentProposalBook()
    let p = book.open(tool: .proposeCreate, kind: "reminder", tier: .preview, run: "r")
    if case .failure = book.revisable(p.id) { XCTFail("open cards are revisable") }
    XCTAssertEqual(book.revisable("p9"), .failure(.unknown))
    for status in [AgentProposalBook.Status.added, .applied, .dropped, .undone, .void] {
      book.set(p.id, status: status)
      XCTAssertEqual(book.revisable(p.id), .failure(.decided(status, itemID: nil)))
    }
  }

  func testConfirmConsequenceCardsAreExcludedFromAddAll() async {
    let (r, _, box) = runner([
      ScriptedModelClient.calls([
        Call("propose_create", ["items": [["kind": "reminder", "title": "Milk"]]], id: "c1"),
        Call("propose_delete", ["id": "e1", "scope": "this"], id: "c2"),
        Call("propose_create", ["items": [["kind": "reminder", "title": "Bread"]]], id: "c3"),
      ]),
      ScriptedModelClient.reply("Three cards are ready."),
    ])
    box.run = "run-1"
    let result = await r.run(history: [], message: "x", runID: "run-1", chinese: false)
    XCTAssertEqual(result.cards, 3)
    XCTAssertEqual(box.book.entries.map(\.id), ["p1", "p2", "p3"])
    XCTAssertEqual(box.book.addAll(), ["p1", "p3"])
    XCTAssertEqual(box.book.addAll(run: "run-1"), ["p1", "p3"])
    XCTAssertFalse(box.book.entry("p2")!.tier.allowsAddAll)
  }

  func testTheSameCreateTwiceInOneRunIsOneCard() async {
    let item: JSONValue = ["items": [["kind": "reminder", "title": "Milk"]]]
    let (r, _, box) = runner([
      ScriptedModelClient.calls([Call("propose_create", item, id: "c1")]),
      ScriptedModelClient.calls([Call("propose_create", item, id: "c2")]),
      ScriptedModelClient.reply("A card is ready."),
    ])
    let result = await r.run(history: [], message: "milk", runID: "run-1", chinese: false)
    XCTAssertEqual(result.cards, 1)
    XCTAssertEqual(box.book.entries.count, 1)
  }

  func testAStaleCardIsVoidedAtApply() {
    // Shown as a preview; by Apply the reminder changed under it (§4.2): the recheck voids the card.
    var book = AgentProposalBook()
    let p = book.open(tool: .proposeEdit, kind: "reminder", tier: .preview, itemID: "t3", run: "r")
    let now = ActionPolicy.Request(
      tool: .proposeEdit, source: .agent, kind: .reminder, fields: [.due],
      changedSincePreview: true)
    XCTAssertEqual(ActionPolicy.recheck(shown: .preview, now: now), .void(.changedSincePreview))
    book.set(p.id, status: .void)
    XCTAssertFalse(book.hasOpen)
    XCTAssertEqual(book.addAll(), [])
    // Attendees added since the card was shown: confirm again rather than apply.
    let louder = ActionPolicy.Request(
      tool: .proposeEdit, source: .agent, kind: .event, fields: [.start],
      userAskedToMoveEvent: true, attendees: 3)
    XCTAssertEqual(
      ActionPolicy.recheck(shown: .preview, now: louder),
      .reconfirm(.confirmConsequence([.notifies(attendees: 3)])))
  }

  // MARK: Routing

  func testFastLaneRunsFirstAndCorrectionsGoToOpenAgentCards() {
    let capture = Capture(title: "交房租", day: Date(), hasDay: true, hour: 15)
    XCTAssertFalse(AgentRouting.useAgent(.directReminder(capture), agentHasOpenCards: true))
    XCTAssertTrue(AgentRouting.useAgent(.notFastLane, agentHasOpenCards: false))
    XCTAssertTrue(AgentRouting.useAgent(.clarifyCorrection, agentHasOpenCards: true))
    XCTAssertFalse(AgentRouting.useAgent(.clarifyCorrection, agentHasOpenCards: false))
    XCTAssertTrue(
      AgentRouting.useAgent(.continuation(capture), agentHasOpenCards: true))
    XCTAssertFalse(
      AgentRouting.useAgent(.continuation(capture), agentHasOpenCards: false))
  }

  func testOnlyTheUsersOwnWordsAskToMoveAMeeting() {
    for text in ["把会议改到4点", "推迟牙医", "move the standup to 3", "reschedule lunch", "其实是5点"] {
      XCTAssertTrue(AgentRouting.userAskedToMove(text), text)
    }
    for text in ["我明天有什么安排？", "提醒我买牛奶", "what's on tomorrow", "delete the dentist"] {
      XCTAssertFalse(AgentRouting.userAskedToMove(text), text)
    }
  }
}

/// The SSE decoder, history storage and accounting.
final class AgentStreamAndHistoryTests: XCTestCase {
  func testCacheWritesCountOnceInTheWorkerUsageEstimate() {
    let usage = AgentUsage([
      "input_tokens": 1000, "output_tokens": 20,
      "input_tokens_details": [
        "cached_tokens": 200, "cache_write_tokens": 500,
        "cache_write_tokens_details": ["ttl_30m_tokens": 300, "ttl_12h_tokens": 200],
      ],
    ])
    XCTAssertEqual(usage?.costMicros, 130)
    XCTAssertNil(
      AgentUsage([
        "input_tokens": 100, "output_tokens": 20,
        "input_tokens_details": ["cached_tokens": 75, "cache_write_tokens": 40],
      ]))
  }

  func testOnlyConfidentActionOrQueryDecisionsSelectScripts() {
    for confidence in [0.899, -1, 1.001, Double.nan, .infinity] {
      XCTAssertNil(AgentDecision(intent: .reminder, confidence: confidence).script)
    }
    XCTAssertEqual(AgentDecision(intent: .reminder, confidence: 0.90).script, .reminder)
    XCTAssertEqual(AgentDecision(intent: .query, confidence: 1).script, .query)
    XCTAssertNil(AgentDecision(intent: .chat, confidence: 1).script)
    XCTAssertNil(AgentDecision(intent: .uncertain, confidence: 1).script)
  }

  func testTheStreamYieldsACardAsSoonAsItsArgumentsAreDone() throws {
    let body = """
      event: response.created
      data: {"type":"response.created","response":{"id":"resp_1"}}

      event: response.output_item.added
      data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"fc_1","call_id":"call_1","name":"propose_create","arguments":""}}

      event: response.function_call_arguments.delta
      data: {"type":"response.function_call_arguments.delta","item_id":"fc_1","delta":"{\\"items\\":[]}"}

      event: response.function_call_arguments.done
      data: {"type":"response.function_call_arguments.done","item_id":"fc_1","arguments":"{\\"items\\":[]}"}

      event: response.output_item.done
      data: {"type":"response.output_item.done","item":{"type":"function_call","id":"fc_1","call_id":"call_1","name":"propose_create","arguments":"{\\"items\\":[]}"}}

      event: response.completed
      data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"function_call","id":"fc_1","call_id":"call_1","name":"propose_create","arguments":"{\\"items\\":[]}","status":"completed"}],"usage":{"input_tokens":1828,"input_tokens_details":{"cached_tokens":1757},"output_tokens":40}}}

      """
    var decoder = LunaStreamDecoder()
    var events: [AgentEvent] = []
    for line in body.components(separatedBy: "\n") { events += try decoder.feed(line: line) }
    events += try decoder.finish()
    XCTAssertEqual(events.count, 2)
    XCTAssertEqual(
      events.first,
      .functionCall(callID: "call_1", name: "propose_create", arguments: #"{"items":[]}"#))
    guard case .completed(let output, let usage)? = events.last else { return XCTFail() }
    XCTAssertEqual(output.count, 1)
    XCTAssertEqual(output[0]["call_id"], "call_1")
    XCTAssertEqual(usage, AgentUsage(input: 1828, cached: 1757, output: 40))
    XCTAssertTrue(decoder.finished)
  }

  func testAFailedOrIncompleteStepThrows() {
    var decoder = LunaStreamDecoder()
    XCTAssertThrowsError(
      try decoder.feed(line: #"data: {"type":"response.incomplete","response":{}}"#)
        + decoder.feed(line: ""))
  }

  func testWorkerErrorsMapToClientErrors() {
    func body(_ code: String) -> Data { Data(#"{"error":"\#(code)"}"#.utf8) }
    XCTAssertEqual(
      LunaStreamDecoder.failure(status: 401, body: body("sign_in_required")), .unavailable)
    XCTAssertEqual(
      LunaStreamDecoder.failure(status: 429, body: body("run_quota")), .quota("run_quota"))
    XCTAssertEqual(
      LunaStreamDecoder.failure(status: 400, body: body("upstream_rejected")), .replayRejected)
    XCTAssertEqual(
      LunaStreamDecoder.failure(status: 400, body: body("invalid_item")), .rejected("invalid_item"))
    XCTAssertEqual(LunaStreamDecoder.failure(status: 502, body: Data()), .network)
  }

  func testCostMatchesTheWorkerLedger() {
    // docs/qa/agent-p0-20261031.md: 1828 in / 1757 cached / 40 out → 45 µ$.
    XCTAssertEqual(AgentUsage(input: 1828, cached: 1757, output: 40).costMicros, 45)
    XCTAssertEqual(AgentUsage(input: 0, output: 0).costMicros, 0)
  }

  func testJSONValuesRoundTripVerbatim() throws {
    let raw =
      #"{"type":"reasoning","id":"rs_1","encrypted_content":"gAAA+/=","summary":[],"phase":"final","n":3,"x":1.5,"ok":true,"none":null}"#
    let value = try XCTUnwrap(JSONValue.parse(raw))
    let again = try XCTUnwrap(JSONValue.parse(value.text))
    XCTAssertEqual(value, again)
    XCTAssertEqual(value["encrypted_content"], "gAAA+/=")
    XCTAssertEqual(value["n"]?.int, 3)
    XCTAssertTrue(value.text.contains(#""n":3"#), "integers stay integers")
  }

  func testShortIDsAreStablePerConversationAndSurviveStorage() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var h = AgentHistory(now: now)
    XCTAssertEqual(h.shortID(for: "ref-a", prefix: "t"), "t1")
    XCTAssertEqual(h.shortID(for: "ref-b", prefix: "t"), "t2")
    XCTAssertEqual(h.shortID(for: "ref-c", prefix: "e"), "e1")
    XCTAssertEqual(h.shortID(for: "ref-a", prefix: "t"), "t1")
    h.appendReceipt(user: "明天下午3点提醒我交房租", receipt: "Added reminder t1 “交房租”.")
    let back = AgentHistory.restore(h.encoded, now: now)
    XCTAssertEqual(back, h)
    XCTAssertEqual(back.ref(for: "t2"), "ref-b")
    XCTAssertEqual(back.items.count, 2)
    let meta = String(data: h.encoded, encoding: .utf8) ?? ""
    XCTAssertTrue(
      meta.contains(#""tools_version":"v1""#) && meta.contains(#""model":"gpt-6-luna""#))
  }

  func testOldOrBrokenHistoryIsCompactedToTextAndReceipts() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    XCTAssertEqual(AgentHistory.restore(Data("garbage".utf8), now: now).items, [])
    var h = AgentHistory(now: now)
    _ = h.shortID(for: "ref-a", prefix: "t")
    h.items = [["type": "reasoning", "encrypted_content": "x"]]
    h.meta.toolsVersion = "v0"
    XCTAssertTrue(h.needsCompaction)
    h.compact(
      transcript: [(true, "提醒我买牛奶"), (false, "卡片准备好了。")],
      receipts: ["p1 reminder “买牛奶” added as t1"], now: now)
    XCTAssertFalse(h.needsCompaction)
    XCTAssertEqual(h.items.count, 3)
    XCTAssertTrue(h.items.allSatisfy { AgentItem.type($0) == "message" })
    XCTAssertEqual(h.ids["t1"], "ref-a", "short ids survive compaction")
    XCTAssertTrue(AgentItem.text(h.items[2])?.contains("t1") ?? false)
  }
}
