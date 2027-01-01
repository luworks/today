import Foundation
import Testing

@testable import TodayCore

@Suite struct OfflineQueryTests {
  private let calendar: Calendar = {
    var value = Calendar(identifier: .gregorian)
    value.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    return value
  }()
  private let locale = Locale(identifier: "en_GB")

  private func at(_ hour: Int, _ minute: Int = 0, day: Int = 20) -> Date {
    calendar.date(
      from: DateComponents(year: 2026, month: 11, day: day, hour: hour, minute: minute))!
  }

  private var agenda: OfflineAgenda {
    OfflineAgenda(
      items: [
        .init(title: "周会", start: at(15), kind: .event),
        .init(title: "买菜", start: at(18), kind: .reminder),
        .init(title: "交电费", start: at(0), kind: .reminder, hasTime: false),
        .init(title: "吃药", start: at(21), kind: .alarm),
        .init(title: "牙医", start: at(10, day: 21), kind: .event),
        .init(title: "吃药", start: at(21, day: 21), kind: .alarm),
      ],
      overdue: [.init(title: "寄快递", start: at(9, day: 18), kind: .reminder)])
  }

  private func parse(_ text: String) -> OfflineQuery? {
    OfflineQuery.parse(text, now: at(9), calendar: calendar)
  }

  private func answer(_ query: OfflineQuery?, _ agenda: OfflineAgenda, chinese: Bool = true)
    -> String?
  {
    query?.answer(
      agenda: agenda, now: at(9), calendar: calendar, locale: locale, chinese: chinese)
  }

  @Test func spokenCountQuestionIsAnsweredOffline() {
    let text = "看一下，我们现在还有多少个那个在办事项啊？今天，嗯。"
    #expect(
      answer(parse(text), agenda)
        == """
        今天还有 4 项：2 条提醒、1 个日程、1 个闹钟。
        不限时间 · 提醒 · 交电费
        15:00 · 日程 · 周会
        18:00 · 提醒 · 买菜
        21:00 · 闹钟 · 吃药
        另有 1 条提醒已逾期。
        """)
  }

  @Test(arguments: [
    ("今天还有几个待办？", 0, 1), ("明天有什么安排", 1, 1), ("后天有哪些日程？", 2, 1),
    ("这周还有多少事情", 0, 3), ("这周一共有几个会", 0, 3), ("下周有什么安排？", 3, 7),
    ("周六有什么安排", 1, 1), ("下周一有几个会议", 3, 1), ("周末有什么安排", 1, 2),
    ("今天还有什么要做的", 0, 1), ("还有多少待办事项", 0, 1), ("未来几天有什么安排", 0, 7),
    ("How many reminders do I have left today?", 0, 1), ("What's on my calendar tomorrow?", 1, 1),
    ("What meetings do I have next week?", 3, 7), ("What do I have on Monday?", 3, 1),
  ])
  func daysAreReadFromTheMessage(_ text: String, _ from: Int, _ count: Int) {
    #expect(parse(text)?.span == .days(from: from, count: count), "\(text)")
  }

  @Test func kindsPartsAndOverdue() {
    #expect(parse("今天还有几个闹钟？")?.kind == .alarm)
    #expect(parse("今天下午有几个会？")?.part == .afternoon)
    #expect(parse("今晚有什么安排")?.part == .evening)
    #expect(parse("有多少逾期的提醒？")?.span == .overdue)
    #expect(
      answer(parse("有多少逾期的提醒？"), agenda)?.hasPrefix("有 1 条提醒已逾期：\n") == true)
    #expect(answer(parse("明天有几个会"), agenda) == "明天有 1 个日程：\n10:00 · 日程 · 牙医")
    #expect(answer(parse("后天有什么安排"), agenda) == "后天没有事项。")
  }

  @Test(arguments: [
    "今天提醒我买几个苹果", "今天有什么新闻？", "今天天气怎么样？", "昨天有几个会？",
    "今天完成了多少任务？", "我今天几点有空？", "今天和明天有什么安排？", "把今天的会议改到明天可以吗？",
    "删除今天的提醒好吗？", "老板说今天有什么安排？", "周一到周五有什么安排？", "3月5日有什么安排？",
    "今天有什么安排？提醒我买菜", "和李雷的会是几点？", "有多少人？", "What is the capital of France?",
    "Why do I have so many meetings today?", "你好", "",
  ])
  func anythingElseIsNotGuessed(_ text: String) {
    #expect(parse(text) == nil, "\(text)")
  }

  @Test func anIncompleteCalendarGivesNoAnswer() {
    #expect(answer(parse("今天还有几个待办？"), OfflineAgenda(isComplete: false)) == nil)
  }

  @Test func rangesCountARepeatingAlarmOnceAndLongListsAreCut() {
    let text = answer(parse("这周有几个闹钟？"), agenda)
    #expect(text?.hasPrefix("本周还有 1 个闹钟：") == true)
    let many = OfflineAgenda(
      items: (0..<20).map {
        .init(title: "事 \($0)", start: at(10, $0), kind: .reminder)
      })
    let lines = answer(parse("今天还有几条提醒？"), many)?.split(separator: "\n") ?? []
    #expect(lines.first == "今天还有 20 条提醒：")
    #expect(lines.count == OfflineQuery.listLimit + 2)
    #expect(lines.last == "另外还有 8 项没有列出。")
  }

  @Test func modelRouteIsGroundedInTheMessage() {
    func resolve(_ raw: String, _ text: String) -> OfflineQuery? {
      OfflineQueryParser.resolve(raw, sourceText: text, now: at(9), calendar: calendar)
    }
    let dentist = resolve(
      #"{"lookup":true,"when":"any","kind":"all","search":"牙医"}"#, "我牙医约的几点？")
    #expect(dentist?.search == "牙医")
    #expect(
      answer(dentist, agenda)?.hasSuffix("10:00 · 日程 · 牙医") == true)
    #expect(
      resolve(#"{"lookup":true,"when":"today","search":null}"#, "明天忙不忙？")?.span
        == .days(from: 1, count: 1))
    #expect(
      resolve(#"{"lookup":true,"when":"any","search":"体检"}"#, "我牙医约的几点？") == nil)
    #expect(resolve(#"{"lookup":true,"when":"tomorrow"}"#, "忙不忙？") == nil)
    #expect(resolve(#"{"lookup":true,"when":"any","search":null}"#, "忙不忙？") == nil)
    #expect(resolve(#"{"lookup":false}"#, "今天忙不忙？") == nil)
    #expect(resolve("今天很忙", "今天忙不忙？") == nil)
    #expect(resolve(#"{"lookup":true,"when":"today"}"#, "删除今天的会可以吗？") == nil)
  }

  @Test func theUnavailableReplySaysWhatCanBeAskedOffline() {
    #expect(AgentReply.unavailable(.network, chinese: true).contains("也可以问"))
    #expect(AgentReply.unavailable(.network, chinese: false).contains("You can also ask"))
  }
}
