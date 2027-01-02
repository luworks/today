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

  private func reminder(_ id: String, _ title: String, _ due: String, list: String = "Home")
    -> JSONValue
  {
    [
      "id": .string(id), "kind": "reminder", "title": .string(title), "due": .string(due),
      "done": false, "list": .string(list),
    ]
  }

  private func output(_ call: JSONValue, agenda: [JSONValue], index: Int, total: Int? = nil)
    -> JSONValue
  {
    let body: JSONValue
    switch index {
    case 1:
      body = ["items": .array(agenda.filter { $0["kind"]?.string == "alarm" })]
    case 2, 5:
      let day = call["arguments"]?.string.flatMap(JSONValue.parse)?["start"]?.string ?? ""
      body = [
        "items": .array(
          index == 2
            ? agenda.filter { $0["kind"]?.string != "alarm" }
            : agenda.filter { ($0["due"] ?? $0["start"])?.string?.contains(day) == true }),
        "total": .number(Double(total ?? 0)),
      ]
    case 4: body = ["lists": [["name": "Home"], ["name": "Work"], ["name": "Personal"]]]
    case 6: body = ["day": "Wed 2026-12-16", "free": []]
    default: body = ["items": []]
    }
    return AgentItem.functionCallOutput(
      callID: call["call_id"]?.string ?? "", output: body.text)
  }

  private func run(
    _ text: String, history: [JSONValue] = [], agenda: [JSONValue]? = nil,
    total: Int? = nil, _ replies: String...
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
          input.append(output(call, agenda: agenda ?? [dentist, milk], index: index, total: total))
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

  @Test(arguments: [
    "提醒我吃药的任务删掉", "提醒我吃药的闹钟关掉", "7点叫我起床的闹钟取消", "每天7点叫我起床的闹钟关掉",
    "早上7点叫我起床的闹钟不用了", "7点叫我起床的闹钟不用响了", "明天3点提醒我交房租的提醒删掉", "提醒我吃药的时间推迟半小时",
    "提醒我吃药的任务标记为完成", "提醒我吃药的提醒关掉",
    "提醒我吃药的任务重新打开", "7点叫我起床的闹钟重新打开", "提醒我吃药的提醒恢复", "提醒我吃药的闹钟打开", "提醒我吃药的那个删掉",
    "把提醒我吃药的任务删掉", "把7点叫我起床的闹钟重新打开", "重新打开提醒我吃药的任务", "删掉提醒我吃药的任务", "恢复提醒我吃药的提醒",
    "关掉7点叫我起床的闹钟", "取消每天7点叫我起床的闹钟", "提醒我吃药的任务改名为吃维生素", "提醒我吃药的闹钟先暂停", "提醒我吃药的任务挪到明天下午3点",
    "提醒我吃药的任务已经做了", "提醒我吃药的任务还没做完", "7点叫醒我的闹钟关掉",
  ])
  func rulesNeverAddAnItemTheUserAsksToChange(_ text: String) {
    #expect(FastLane.localPreview(text, items: [], now: now, calendar: calendar) == nil)
    #expect(OneOffReminderRequest.capture(text, now: now, calendar: calendar) == nil)
    for intent in [AgentDecision.Intent.reminder, .alarm, .event] {
      #expect(DecisionCapture.resolve(text, intent: intent, now: now, calendar: calendar) == nil)
    }
    let decision = FastLane.decide(
      text, intent: FastLane.intent(text), context: ConversationContext([]), pending: nil,
      editItems: { [] }, now: now, calendar: calendar)
    switch decision {
    case .directReminder, .reminders, .continuation: Issue.record("added: \(text)")
    default: break
    }
  }

  @Test(arguments: [
    "明天下午3点提醒我交房租", "每天早上8点提醒我吃药", "Remind me to cancel the gym tomorrow at 9am", "明天3点提醒我把报告完成",
    "明天3点提醒我准备项目的会议", "明天3点提醒我打开空调", "明天早上7点叫我起床", "明天3点提醒我买给妈妈的药", "明天3点提醒我把老板的任务做完",
  ])
  func rulesStillAddAPlainRequest(_ text: String) {
    #expect(FastLane.localPreview(text, items: [], now: now, calendar: calendar) != nil)
  }

  @Test func aReminderWhoseTimeMovesIsNotANewOne() {
    let result = run(
      "提醒我吃药的时间推迟半小时", agenda: [reminder("t1", "吃药", "Wed 2026-12-16 18:00")],
      #"{"actions":[{"do":"edit","id":"t1","when":"推迟半小时"}]}"#)
    #expect(result.calls.allSatisfy { $0["name"]?.string != "propose_create" })
  }

  @Test(arguments: ["提醒我吃药的任务删掉", "提醒我吃药删掉"])
  func aReminderNamedByItsOwnWordsCanBeDeleted(_ text: String) {
    let result = run(
      text, agenda: [reminder("t1", "吃药", "Wed 2026-12-16 18:00")],
      #"{"actions":[{"do":"delete","id":"t1"}]}"#)
    #expect(result.calls.map { $0["name"]?.string } == ["propose_delete"])
  }

  @Test(arguments: [
    "Delete Gym", "取消健身", "Move Gym to 5pm", "提醒我那个事", "Bump Gym to 5pm", "I bought eggs",
  ])
  func anOrderThatCameToNothingIsNeverReportedAsDone(_ text: String) {
    let result = run(text, #"{"actions":[]}"#, "Gym is deleted. 已处理。")
    #expect(result.calls.isEmpty)
    #expect(result.reply?.contains("deleted") == false)
    #expect(result.prompts.count == 1)
  }

  @Test(arguments: [
    ("给健身加一个闹钟", "已为健身添加闹钟。"), ("给明天3点的会加一个提醒", "好的，已经给明天3点的会加了一个提醒。"),
    ("给明天3点的会加一个小时", "会议已延长一小时。"), ("能给健身加一个闹钟吗", "好的，已为健身添加闹钟。"),
    ("帮我给健身加个闹钟好吗", "好的，已为健身添加闹钟。"), ("可以把健身删掉吗", "好的，健身已删除。"),
    ("Can you delete Gym?", "Sure, I deleted Gym."),
  ])
  func anAddThatCameToNothingIsNeverReportedAsDone(_ text: String, claim: String) {
    let result = run(text, #"{"actions":[]}"#, claim)
    #expect(result.calls.isEmpty)
    #expect(result.reply != nil && result.reply != claim)
    #expect(run(text, claim, claim).reply != claim)
  }

  @Test(arguments: [
    ("我今天加了什么？", "你已经加了牛奶。"), ("What did I add today?", "You added milk."),
  ])
  func aQuestionAboutPastChangesKeepsItsAnswer(_ text: String, answer: String) {
    #expect(run(text, answer, answer).reply == answer)
  }

  @Test(arguments: ["给小王发消息说我晚到", "Send Leo a message"])
  func aMessageToSomeoneIsNeverReportedAsSent(_ text: String) {
    let result = run(text, "I texted Leo.")
    #expect(result.calls.isEmpty)
    #expect(result.prompts.isEmpty)
    #expect(result.reply?.contains("texted") == false)
  }

  @Test(arguments: [
    "帮我把这句话翻译成英文：我爱你", "Help me edit this email", "Can you make a packing list for Japan?",
  ])
  func writingHelpStillReachesTheModel(_ text: String) {
    let acted = run(text, #"{"actions":[]}"#, "Here it is.")
    #expect(acted.calls.isEmpty)
    #expect(acted.reply == "Here it is." || acted.prompts.count == 1)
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

  @Test(arguments: [
    ("Delete Tidy kitchen", "Tidy kitchen", "Wed 2026-12-16 18:00", "delete", "propose_delete"),
    (
      "Mark Cancel subscription done", "Cancel subscription", "Wed 2026-12-16 18:00", "done",
      "propose_edit"
    ),
    ("把取消订阅标记完成", "取消订阅", "Wed 2026-12-16 18:00", "done", "propose_edit"),
    ("Mark Turn on heater done", "Turn on heater", "Wed 2026-12-16 18:00", "done", "propose_edit"),
  ])
  func wordsInsideATitleAreNotInstructions(
    _ said: String, title: String, due: String, verb: String, tool: String
  ) {
    let result = run(
      said, agenda: [reminder("t1", title, due)], #"{"actions":[{"do":"\#(verb)","id":"t1"}]}"#)
    #expect(result.calls.map { $0["name"]?.string } == [tool])
    if verb == "done" { #expect(arguments(result.calls.first).contains(#""done":true"#)) }
  }

  @Test(arguments: [
    ("Delete tomorrow's Dentist appointment", "Dentist", "Wed 2026-12-16 18:00"),
    ("删除明天的牙医预约", "牙医预约", "Wed 2026-12-16 18:00"),
    ("取消牙医预约", "理发预约", "Wed 2026-12-16 18:00"),
    ("Delete the 7am Gym reminder", "Gym", "Wed 2026-12-16 19:00"),
    ("Delete Start presentation", "Art", "Wed 2026-12-16 18:00"),
    ("Delete Pay rent", "Pay taxes", "Wed 2026-12-16 18:00"),
  ])
  func aTargetThatDoesNotMatchIsNeverDeleted(_ said: String, title: String, due: String) {
    let result = run(
      said, agenda: [reminder("t1", title, due)], #"{"actions":[{"do":"delete","id":"t1"}]}"#)
    #expect(result.calls.isEmpty)
  }

  @Test(arguments: [
    ("Move my 6:30 alarm to 7:15", true), ("把6点半的闹钟改成7点15", true),
    ("Move my 18:30 alarm to 19:15", false), ("把晚上6点半的闹钟改成7点15", false),
  ])
  func onlyAnUnstatedHalfOfTheDayIsFlexible(_ said: String, _ edits: Bool) {
    let result = run(
      said,
      agenda: [["id": "a1", "kind": "alarm", "title": "Gym", "time": "06:30", "on": true]],
      #"{"actions":[{"do":"edit","id":"a1","when":"7:15"}]}"#)
    #expect(result.calls.count == (edits ? 1 : 0))
  }

  @Test(arguments: [
    "Don't delete the dentist", "Please don't cancel the dentist", "别取消Dentist", "不要删除Dentist",
    "不要把Dentist取消", "I haven't finished Dentist",
  ])
  func aNegatedRequestChangesNothing(_ said: String) {
    for verb in ["delete", "done"] {
      let result = run(
        said, agenda: [reminder("t1", "Dentist", "Wed 2026-12-16 18:00")],
        #"{"actions":[{"do":"\#(verb)","id":"t1"}]}"#)
      #expect(result.calls.isEmpty)
    }
  }

  private func alarm(_ id: String, _ title: String, _ time: String, rule: String = "Never")
    -> JSONValue
  {
    [
      "id": .string(id), "kind": "alarm", "title": .string(title), "time": .string(time),
      "on": true, "repeat": .string(rule),
    ]
  }

  @Test(arguments: [
    ("Delete the 7am Yoga alarm", false), ("删除吃药闹钟", false), ("Delete the 7am alarm", true),
    ("Delete my Gym alarm", true), ("删除7点的闹钟", true), ("Delete the Gym bag alarm", false),
  ])
  func everyWordAboutTheTargetMustFit(_ said: String, _ deletes: Bool) {
    let result = run(
      said, agenda: [alarm("a1", "Gym", "07:00")], #"{"actions":[{"do":"delete","id":"a1"}]}"#)
    #expect(result.calls.count == (deletes ? 1 : 0))
  }

  @Test(arguments: [
    ("Delete Gym from my Work list", false), ("Delete the Gym meeting", false),
    ("删除工作清单里的Gym", false), ("Delete Gym from my Personal list", true),
    ("删除Personal列表里的Gym", true), ("Delete the Gym reminder", true),
  ])
  func aListOrKindThatDiffersIsAskedAbout(_ said: String, _ deletes: Bool) {
    let result = run(
      said, agenda: [reminder("t1", "Gym", "Wed 2026-12-16 19:00", list: "Personal")],
      #"{"actions":[{"do":"delete","id":"t1"}]}"#)
    #expect(result.calls.count == (deletes ? 1 : 0))
  }

  @Test(arguments: [
    ("Mark tomorrow's Gym reminder done", false), ("Mark the 7am Gym reminder done", false),
    ("标记明天的Gym完成", false), ("Mark Gym done", true), ("Mark the 7pm Gym reminder done", true),
    ("I finished Gym today", true), ("I did Gym at 7am", true),
  ])
  func doneChecksTheDayAndTime(_ said: String, _ marks: Bool) {
    let result = run(
      said, agenda: [reminder("t1", "Gym", "Wed 2026-12-16 19:00")],
      #"{"actions":[{"do":"done","id":"t1"}]}"#)
    #expect(result.calls.count == (marks ? 1 : 0))
  }

  @Test(arguments: [
    "我不想取消看牙医", "别帮我取消看牙医", "先不要帮我取消看牙医", "我不打算把看牙医取消",
    "I do not want to cancel 看牙医", "I'm not going to cancel 看牙医", "删除看牙医以外的日程",
    "Delete everything but 看牙医",
  ])
  func aRefusalOrAnExceptionDeletesNothing(_ said: String) {
    let result = run(said, #"{"actions":[{"do":"delete","id":"e1"}]}"#)
    #expect(result.calls.isEmpty)
  }

  @Test(arguments: ["别忘了取消看牙医", "取消看牙医，我不想去了", "不去了，取消看牙医"])
  func aReasonIsNotARefusal(_ said: String) {
    let result = run(said, #"{"actions":[{"do":"delete","id":"e1"}]}"#)
    #expect(result.calls.count == 1)
  }

  @Test(arguments: [
    ("关掉所有工作日闹钟", ["a1"]), ("Turn off all weekday alarms", ["a1"]),
    ("Turn off all alarms but the 7am one", ["a1", "a3"]), ("关掉所有闹钟", ["a1", "a2", "a3"]),
    ("Turn off all daily alarms", ["a3"]), ("关掉所有周末闹钟", []),
  ])
  func aBulkAlarmChangeKeepsItsLimits(_ said: String, _ ids: [String]) {
    let result = run(
      said,
      agenda: [
        alarm("a1", "Wake up", "06:30", rule: "Weekdays"), alarm("a2", "Gym", "07:00"),
        alarm("a3", "Pills", "20:00", rule: "Every day"),
      ], #"{"actions":[{"do":"off","id":"a1"}]}"#)
    let changed = result.calls.compactMap { JSONValue.parse(arguments($0))?["id"]?.string }
    #expect(changed.sorted() == ids)
  }

  @Test(arguments: [
    ("Delete the gym reminder", "Pay the rent", "delete"), ("取消瑜伽的提醒", "买牛奶", "delete"),
    ("Cancel the 3pm lunch with Sarah", "Dentist", "delete"), ("取消3点的瑜伽", "看牙医", "delete"),
    ("Delete call mom", "Call the bank", "delete"), ("删除给李明打电话", "给王芳打电话", "delete"),
    ("Cancel dinner with Tom", "Dinner with Anna", "delete"),
    ("取消和李明的午餐", "和王芳的午餐", "delete"),
    ("Move the design review to 4pm", "Budget review", "edit"),
    ("Cancel the dentist bill payment", "Dentist", "delete"), ("取消牛奶订阅", "买牛奶", "delete"),
    ("If it rains tomorrow, cancel the picnic", "Picnic", "delete"),
    ("如果明天下雨就取消野餐", "野餐", "delete"), ("我不想取消看牙医了", "看牙医", "delete"),
    ("没必要取消看牙医", "看牙医", "delete"), ("不需要取消看牙医", "看牙医", "delete"),
    ("No need to cancel the dentist", "Dentist", "delete"),
    ("I don't want to cancel the dentist", "Dentist", "delete"),
    ("I can't cancel the dentist", "Dentist", "delete"),
    ("Remind me to cancel the gym membership", "Gym membership", "delete"),
    ("Remind me to move the dentist to 4pm", "Dentist", "edit"),
  ])
  func aDifferentItemOrSentenceNeverChangesThisOne(_ said: String, title: String, verb: String) {
    let result = run(
      said, agenda: [reminder("t1", title, "Wed 2026-12-16 15:00")],
      #"{"actions":[{"do":"\#(verb)","id":"t1","when":"4pm"}]}"#)
    #expect(
      !result.calls.contains { ["propose_edit", "propose_delete"].contains($0["name"]?.string) })
  }

  @Test(arguments: ["Cancel PT", "Delete OT", "取消药"])
  func aShortNameIsStillAName(_ said: String) {
    let cards =
      "\n\n[Context from the app]\nCurrent capture cards in this chat (data):\n"
      + #"[{"item_id":"t1","status":"added","title":"买牛奶","kind":"reminder"}]"#
    let result = run(
      said + cards, history: [AgentItem.userMessage("提醒我买牛奶")],
      agenda: [reminder("t1", "买牛奶", "Wed 2026-12-16 18:00")],
      #"{"actions":[{"do":"delete","id":"t1"}]}"#)
    #expect(result.calls.isEmpty)
  }

  @Test(arguments: [
    ("Remind me 30 minutes before the dentist", "Dentist"), ("看牙医提前30分钟提醒我", "看牙医"),
  ])
  func aReminderBeforeAnExistingItemUsesItsTime(_ said: String, title: String) {
    for verb in ["add", "edit"] {
      let result = run(
        said, agenda: [reminder("t1", title, "Fri 2026-12-18 15:00")],
        #"{"actions":[{"do":"\#(verb)","id":"t1","title":"\#(title)","when":"30 minutes before"}]}"#
      )
      #expect(result.calls.map { $0["name"]?.string } == ["propose_create"])
      #expect(arguments(result.calls.first).contains("2026-12-18 14:30"))
    }
  }

  @Test(arguments: [
    ("把看牙医和买牛奶都推到明天", "edit", 2), ("买牛奶和看牙医都做完了", "done", 2),
    ("取消看牙医和买牛奶", "delete", 0),
  ])
  func twoNamedItemsAreBothHandledOrAskedAbout(_ said: String, verb: String, count: Int) {
    let result = run(
      said,
      agenda: [
        reminder("t1", "买牛奶", "Wed 2026-12-16 18:00"),
        reminder("t2", "看牙医", "Wed 2026-12-16 15:00"),
      ], #"{"actions":[{"do":"\#(verb)","id":"t1","when":"明天"}]}"#)
    #expect(result.calls.count == count)
    #expect(count > 0 || result.reply?.contains("一项") == true)
  }

  @Test(arguments: [
    ("取消明天和王芳的午餐，改成后天", "和王芳的午餐"), ("Cancel lunch with Anna, move it to Friday", "Lunch with Anna"),
    ("Cancel lunch with Anna and move it to Friday", "Lunch with Anna"),
  ])
  func cancelledThenMovedIsNeverDeleted(_ said: String, title: String) {
    for verb in ["delete", "edit"] {
      let result = run(
        said, agenda: [reminder("t1", title, "Thu 2026-12-17 12:00")],
        #"{"actions":[{"do":"\#(verb)","id":"t1","when":"后天"}]}"#)
      #expect(!result.calls.contains { $0["name"]?.string == "propose_delete" })
    }
  }

  @Test(arguments: [
    ("Mark Gym as incomplete", "undone", 0), ("Mark all reminders in Work done", "done", 1),
    ("Mark all my reminders for tomorrow as done", "done", 1),
  ])
  func completingIsNeverReadAsAMove(_ said: String, verb: String, count: Int) {
    var gym = reminder("t1", "Gym", "Thu 2026-12-17 15:00")
    if case .object(var fields) = gym {
      fields["list"] = "Work"
      gym = .object(fields)
    }
    let result = run(
      said, agenda: [gym, reminder("t2", "Pay rent", "Wed 2026-12-16 15:00")],
      #"{"actions":[{"do":"\#(verb)","id":"t1"}]}"#)
    #expect(result.calls.count == count)
    for call in result.calls {
      #expect(arguments(call).contains("t1") && arguments(call).contains(#""done":true"#))
    }
  }

  @Test func aCardThatWaitsSaysSo() {
    let call = LocalPlanner.call("propose_delete", ["id": "t1", "scope": "this"])
    let step = LocalPlanner.next(
      input: [
        AgentItem.userMessage("删除买牛奶"), call,
        AgentItem.functionCallOutput(
          callID: call["call_id"]?.string ?? "",
          output: JSONValue.object([
            "proposal_id": "p1", "status": "shown_to_user", "applied_after_reply": false,
          ]).text),
      ], generations: [], now: now, calendar: calendar)
    guard case .items(let items) = step else {
      Issue.record("expected a closing message")
      return
    }
    #expect(items.compactMap(text(of:)).first == AgentReply.cardsReady(1, chinese: true))
  }

  @Test func deletingOneAndMovingAnotherStillWorks() {
    let result = run(
      "取消看牙医，把买牛奶改到明天下午4点",
      agenda: [
        reminder("t1", "看牙医", "Wed 2026-12-16 15:00"),
        reminder("t2", "买牛奶", "Wed 2026-12-16 18:00"),
      ], #"{"actions":[{"do":"delete","id":"t1"},{"do":"edit","id":"t2","when":"明天下午4点"}]}"#)
    #expect(result.calls.map { $0["name"]?.string } == ["propose_delete", "propose_edit"])
  }

  @Test(arguments: [
    "Mark all my reminders done except OT session", "Mark all done except the bank",
  ])
  func anExceptionThatFitsNothingChangesNothing(_ said: String) {
    let result = run(
      said,
      agenda: [
        reminder("t1", "PT session", "Wed 2026-12-16 18:00"),
        reminder("t2", "Pay rent", "Wed 2026-12-16 19:00"),
      ], #"{"actions":[{"do":"done","id":"t1"}]}"#)
    #expect(result.calls.isEmpty)
  }

  @Test(arguments: [
    ("取消明天的会", "delete", "e1"), ("把明天的会都推迟一小时", "edit", "推迟一小时"),
    ("把买牛奶改成买豆浆", "edit", "买豆浆"),
    ("Change Pay rent to Pay landlord", "edit", "Pay landlord"),
    ("Mark all my reminders done except pay the rent", "done", "t1"),
  ])
  func ordinaryRequestsAreNotRefused(_ said: String, verb: String, expected: String) {
    let result = run(
      said,
      agenda: [
        [
          "id": "e1", "kind": "event", "title": "项目同步", "start": "Thu 2026-12-17 10:00",
          "end": "Thu 2026-12-17 11:00",
        ],
        reminder("t1", "买牛奶", "Wed 2026-12-16 18:00"),
        reminder("t2", "Pay rent", "Wed 2026-12-16 19:00"),
      ], #"{"actions":[{"do":"\#(verb)","id":"t1"}]}"#)
    #expect(result.calls.count == 1)
    #expect(arguments(result.calls.first).contains(expected))
  }

  @Test func aListNamedAsTheSourceIsNotTheDestination() {
    let result = run(
      "Move Gym from my Personal list to Work",
      agenda: [reminder("t1", "Gym", "Wed 2026-12-16 19:00", list: "Personal")],
      #"{"actions":[{"do":"edit","id":"t1","list":"Work"}]}"#)
    #expect(arguments(result.calls.first).contains("Work"))
  }

  @Test func aCorrectionAfterANegationIsApplied() {
    let result = run(
      "Don't cancel Dentist, move it to 4pm",
      agenda: [reminder("t1", "Dentist", "Wed 2026-12-16 18:00")],
      #"{"actions":[{"do":"edit","id":"t1","when":"4pm"}]}"#)
    #expect(result.calls.map { $0["name"]?.string } == ["propose_edit"])
    #expect(arguments(result.calls.first).contains("4pm"))
  }

  @Test(arguments: [
    "Turn off all alarms except 7am", "Turn off all alarms except Gym", "关掉所有闹钟，除了7点的",
    "关掉除了Gym以外的所有闹钟", "关掉所有闹钟，保留7点的",
  ])
  func anExceptionIsKept(_ said: String) {
    let alarms: [JSONValue] = [
      ("a1", "Gym", "07:00"), ("a2", "Pills", "08:30"), ("a3", "Nap", "13:00"),
    ]
    .map {
      [
        "id": .string($0.0), "kind": "alarm", "title": .string($0.1), "time": .string($0.2),
        "on": true,
      ]
    }
    let result = run(
      said, agenda: alarms, #"{"actions":[{"do":"edit","id":"a1"},{"do":"edit","id":"a2"}]}"#)
    let edited = result.calls.map(arguments).joined()
    #expect(result.calls.count == 2)
    #expect(!edited.contains("a1"))
    #expect(edited.contains(#""enabled":false"#))
  }

  @Test func aNamedItemThatIsMissingNeverFallsBackToTheLastCard() {
    let cards =
      "\n\n[Context from the app]\nCurrent capture cards in this chat (data):\n"
      + #"[{"item_id":"t1","status":"added","title":"买牛奶","kind":"reminder"}]"#
    for (said, deletes) in [
      ("取消瑜伽", false), ("Cancel yoga", false), ("取消那个瑜伽", false), ("取消它", true),
      ("never mind, delete it", true),
    ] {
      let result = run(
        said + cards, history: [AgentItem.userMessage("提醒我买牛奶")],
        agenda: [reminder("t1", "买牛奶", "Wed 2026-12-16 18:00")],
        #"{"actions":[{"do":"delete","id":"t1"}]}"#)
      #expect(result.calls.count == (deletes ? 1 : 0))
    }
  }

  @Test(arguments: [
    ("周五下午3点开会，提前30分钟提醒我", "开会", "2026-12-18 14:30"),
    ("Meeting Friday at 3pm, remind me 30 minutes before", "Meeting", "2026-12-18 14:30"),
    ("Add flight tomorrow at 1am and remind me 2 hours before", "flight", "2026-12-16 23:00"),
  ])
  func anEarlyReminderKeepsTheEventTime(_ said: String, title: String, lead: String) {
    let result = run(
      said, #"{"actions":[{"do":"add","kind":"event","title":"\#(title)","when":"x"}]}"#)
    let items = arguments(result.calls.first)
    let parsed = JSONValue.parse(items)?["items"]?.array ?? []
    #expect(parsed.map { $0["kind"]?.string } == ["event", "reminder"])
    #expect(parsed.first?["when_text"]?.string != lead)
    #expect(parsed.last?["when_text"]?.string == lead)
  }

  @Test func aBareHourMovesAnItem() {
    let result = run(
      "Move Dentist to 4", agenda: [reminder("t1", "Dentist", "Wed 2026-12-16 15:00")],
      #"{"actions":[{"do":"edit","id":"t1","when":"4"}]}"#)
    #expect(arguments(result.calls.first).contains("4:00"))
  }

  @Test func aLaterClockKeepsTheEvening() {
    let result = run(
      "周五晚上8点吃饭，10点提醒我吃药",
      #"{"actions":[{"do":"add","kind":"reminder","title":"吃药","when":"10点"}]}"#)
    #expect(arguments(result.calls.first).contains("晚上"))
  }

  @Test(arguments: ["Move all Work reminders to tomorrow", "把所有Work提醒改到明天"])
  func aBulkChangeStaysInsideItsList(_ said: String) {
    let result = run(
      said,
      agenda: [
        reminder("t1", "Send report", "Wed 2026-12-16 18:00", list: "Work"),
        reminder("t2", "Pay rent", "Wed 2026-12-16 19:00", list: "Personal"),
      ], #"{"actions":[{"do":"edit","id":"t1","when":"tomorrow"}]}"#)
    #expect(result.calls.count == 1)
    #expect(arguments(result.calls.first).contains("t1"))
    let unknown = run(
      "Move all school reminders to tomorrow",
      agenda: [
        reminder("t1", "Send report", "Wed 2026-12-16 18:00", list: "Work"),
        reminder("t2", "Pay rent", "Wed 2026-12-16 19:00", list: "Personal"),
      ], #"{"actions":[{"do":"edit","id":"t1","when":"tomorrow"}]}"#)
    #expect(unknown.calls.isEmpty)
  }

  @Test func theModelCannotSwapTheDay() {
    let result = run(
      "Move Dentist tomorrow", agenda: [reminder("t1", "Dentist", "Wed 2026-12-16 18:00")],
      #"{"actions":[{"do":"edit","id":"t1","when":"Friday"}]}"#)
    #expect(!result.calls.map(arguments).joined().contains("Friday"))
  }

  @Test func aCutAgendaNeverClaimsToBeFree() {
    let result = run(
      "Am I free tomorrow at 3pm?", agenda: [reminder("t1", "Dentist", "Wed 2026-12-16 18:00")],
      total: 60, "Maybe.")
    let prompt = result.prompts.first?.messages.last?.content ?? ""
    #expect(!prompt.contains("no conflict"))
    #expect(!prompt.contains("nothing"))
  }

  @Test func localReadsNeverEnterTheReplayedHistory() {
    let items = [
      AgentItem.userMessage("hi"), LocalPlanner.call("list_lists", [:]),
      AgentItem.functionCallOutput(callID: "local_1", output: "{}"),
      AgentItem.assistantMessage("hello"),
    ]
    #expect(LocalPlanner.replayable(items) == [items[0], items[3]])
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
    #expect(names.count == 7)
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
