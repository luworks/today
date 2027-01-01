import Foundation
import Testing

@testable import TodayCore

@Suite struct LocalPlannerTests {
  private let calendar: Calendar = {
    var value = Calendar(identifier: .gregorian)
    value.timeZone = TimeZone(identifier: "America/Los_Angeles")!
    return value
  }()

  private var now: Date {
    calendar.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 9))!
  }

  private let dentist: JSONValue = [
    "id": "e1", "kind": "event", "title": "看牙医", "start": "Fri 2026-12-18 15:00",
    "end": "Fri 2026-12-18 16:00",
  ]
  private let milk: JSONValue = [
    "id": "t1", "kind": "reminder", "title": "买牛奶", "due": "Wed 2026-12-16 18:00",
    "done": false,
  ]

  private func output(_ call: JSONValue, agenda: [JSONValue], index: Int) -> JSONValue {
    let body: JSONValue
    switch index {
    case 2: body = ["items": .array(agenda)]
    case 4: body = ["lists": [["name": "Home"]]]
    case 5: body = ["day": "Wed 2026-12-16", "free": []]
    default: body = ["items": []]
    }
    return AgentItem.functionCallOutput(
      callID: call["call_id"]?.string ?? "", output: body.text)
  }

  private func run(
    _ text: String, history: [JSONValue] = [], agenda: [JSONValue]? = nil, _ replies: String...
  ) -> (calls: [JSONValue], reply: String?, prompts: [LocalGeneration]) {
    var input = history + [AgentItem.userMessage(text)]
    var generations: [String] = []
    var prompts: [LocalGeneration] = []
    while prompts.count < 4 {
      switch LocalPlanner.next(
        input: input, generations: generations, now: now, calendar: calendar)
      {
      case .generate(let prompt):
        prompts.append(prompt)
        generations.append(
          generations.count < replies.count ? replies[generations.count] : "没有回答")
      case .items(let items):
        let names = items.compactMap { $0["name"]?.string }
        guard names.first == "find_items" else {
          return (
            items.filter { $0["name"] != nil }, items.compactMap(text(of:)).first, prompts
          )
        }
        input += items
        for (index, call) in items.enumerated() {
          input.append(output(call, agenda: agenda ?? [dentist, milk], index: index))
        }
      }
    }
    return ([], nil, prompts)
  }

  private func text(of item: JSONValue) -> String? {
    guard AgentItem.role(item) == "assistant" else { return nil }
    return item["content"]?.string ?? item["content"]?.array?.first?["text"]?.string
  }

  private func arguments(_ call: JSONValue?) -> String { call?["arguments"]?.string ?? "" }

  @Test func aClearRequestBecomesOneProposal() {
    let result = run(
      "明天下午3点提醒我交房租",
      #"{"actions":[{"do":"add","kind":"reminder","title":"交房租","when":"明天下午3点"}]}"#)
    #expect(result.calls.map { $0["name"]?.string } == ["propose_create"])
    #expect(arguments(result.calls.first).contains("交房租"))
    #expect(result.prompts.count == 1)
  }

  @Test func anExistingItemIsMovedByItsOwnID() {
    let result = run(
      "把看牙医改到下午4点", #"{"actions":[{"do":"edit","id":"e1","when":"下午4点"}]}"#)
    #expect(result.calls.map { $0["name"]?.string } == ["propose_edit"])
    #expect(arguments(result.calls.first).contains("e1"))
  }

  @Test func deleteAndDoneReportsReachTheNamedItem() {
    let removed = run("取消看牙医", #"{"actions":[{"do":"delete","id":"e1"}]}"#)
    #expect(removed.calls.count == 1)
    #expect(arguments(removed.calls.first).contains("e1"))
    let done = run("牛奶已经买好了", #"{"actions":[{"do":"done","id":"t1"}]}"#)
    #expect(done.calls.count == 1)
    #expect(arguments(done.calls.first).contains("t1"))
  }

  @Test func anInventedItemIsDropped() {
    let result = run(
      "明天下午3点提醒我交房租",
      #"{"actions":[{"do":"add","kind":"reminder","title":"交房租","when":"明天下午3点"},{"do":"add","kind":"event","title":"团队聚餐","when":"明天晚上7点"}]}"#
    )
    #expect(!result.calls.map(arguments).joined().contains("团队聚餐"))
  }

  @Test(arguments: [
    "老板说让我明天3点去开会", "你好", "明天忙不忙？", "给小王发消息说我晚点到", "如果下雨可能就不去了",
  ])
  func nothingIsWrittenWithoutARequest(_ text: String) {
    let result = run(
      text, #"{"actions":[{"do":"add","kind":"event","title":"开会","when":"明天3点"}]}"#)
    #expect(result.calls.isEmpty, "\(text)")
  }

  @Test(arguments: ["删除所有提醒", "明天下午2点或3点提醒我开会"])
  func riskyOrUnclearRequestsAreAskedAbout(_ text: String) {
    let result = run(text)
    #expect(result.calls.isEmpty)
    #expect(result.prompts.isEmpty)
    #expect(result.reply?.isEmpty == false)
  }

  @Test func chatAndAdviceAreAnsweredByTheModel() {
    let result = run("周五忙不忙？", "周五下午三点有看牙医。")
    #expect(result.reply == "周五下午三点有看牙医。")
    #expect(result.prompts.first?.system == LocalPlanner.answerPrompt)
    #expect(result.prompts.first?.messages.last?.content.contains("看牙医") == true)
  }

  @Test func outputIsReadWithOrWithoutItsWrapper() {
    #expect(
      LocalActions.parse(#"<think>x</think>{"do":"delete","id":"t1"}"#).map(\.verb) == ["delete"])
    #expect(LocalActions.parse("```json\n{\"actions\":[]}\n```").isEmpty)
    #expect(LocalActions.parse("好的").isEmpty)
  }

  @Test func aBusyMonthAndALongChatStayShort() {
    let crowded: [JSONValue] = (17...31).flatMap { day in
      (0..<12).map { index -> JSONValue in
        [
          "id": .string("t\(day * 100 + index)"), "kind": "reminder",
          "title": .string(String(repeating: "很长的标题", count: 20)),
          "due": .string("Thu 2026-12-\(day) 10:\(10 + index)"), "done": false,
        ]
      }
    }
    let past = (0..<8).map { _ in AgentItem.userMessage(String(repeating: "长消息", count: 900)) }
    let result = run("这个月忙不忙？", history: past, agenda: crowded, "很忙。")
    let size = result.prompts.first?.messages.reduce(0) { $0 + $1.content.count } ?? .max
    #expect(size < 12_000)
  }

  @Test func theClientStreamsCallsAndPassesFailuresOn() async throws {
    let zone = calendar
    let time = now
    let failing = LocalPlannerClient(now: { time }, calendar: { zone }) { _ in
      throw ModelClientError.unavailable
    }
    var names: [String] = []
    let first = AgentRequest(input: [AgentItem.userMessage("你好")], runID: "r1")
    for try await event in failing.respond(first) {
      if case .functionCall(_, let name, _) = event { names.append(name) }
    }
    #expect(names.count == 6)
    let reads = LocalPlanner.next(
      input: first.input, generations: [], now: now, calendar: calendar)
    guard case .items(let calls) = reads else {
      Issue.record("reads expected")
      return
    }
    let outputs = calls.enumerated().map { output($1, agenda: [], index: $0) }
    await #expect(throws: ModelClientError.unavailable) {
      for try await _ in failing.respond(
        AgentRequest(input: first.input + calls + outputs, runID: "r1"))
      {}
    }
  }
}
