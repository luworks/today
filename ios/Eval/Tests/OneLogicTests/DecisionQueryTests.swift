import Foundation
import Testing
import TodayCore

@Suite struct DecisionQueryTests {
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

  private func answer(_ text: String, _ day: ButlerGreeting.Day, now: Date? = nil) -> String? {
    DecisionQuery.answer(
      text, day: day, now: now ?? at(9), calendar: calendar, locale: locale)
  }

  @Test func nextItemAndNextEventHaveDifferentScopes() {
    let day = ButlerGreeting.Day(today: [
      .init(title: "Review", start: at(15, 30)),
      .init(title: "Away", start: at(0), isAllDay: true),
      .init(title: "Shift", start: at(8), end: at(11)),
      .init(title: "Call", start: at(9), kind: .reminder),
      .init(title: "Tea", start: at(10), kind: .alarm),
      .init(title: "Invoice", start: at(10), kind: .reminder),
    ])
    #expect(
      answer("今天下一件事是什么？", day)
        == "今天接下来的安排\n10:00 · 闹钟 · Tea\n10:00 · 提醒 · Invoice")
    #expect(answer("我今天下一个日程是什么", day) == "今天接下来的安排\n15:30 · 日程 · Review")
    #expect(
      answer(" What's   my next EVENT today? ", day) == "Up next today\n15:30 · Event · Review")
    let us = DecisionQuery.answer(
      "What’s my next event?", day: day, now: at(9), calendar: calendar,
      locale: Locale(identifier: "en_US"))
    #expect(us?.contains("3:30") == true)
    #expect(us?.contains("PM") == true)
  }

  @Test func meetingTimesRequireExplicitCalendarLabels() {
    var day = ButlerGreeting.Day(today: [
      .init(title: "Team meeting", start: at(16)),
      .init(title: "会议", start: at(10)),
      .init(title: "Meeting", start: at(11), kind: .reminder),
    ])
    #expect(
      answer("今天几点有会议？", day)
        == "今天接下来的会议\n10:00 · 日程 · 会议\n16:00 · 日程 · Team meeting")
    #expect(
      answer("When are my meetings today?", day)
        == "Upcoming meetings today\n10:00 · Event · 会议\n16:00 · Event · Team meeting")
    day.today.append(.init(title: "Planning", start: at(12)))
    #expect(answer("今天几点开会", day) == nil)
  }

  @Test func dueTodayIncludesOpenPastDeadlinesButCannotNameUntimedReminders() throws {
    var day = ButlerGreeting.Day(today: [
      .init(title: "Buy milk", start: at(15), kind: .reminder),
      .init(title: "Leave", start: at(10), kind: .alarm),
      .init(title: "Rent", start: at(8), kind: .reminder),
    ])
    let prompt = try #require(ButlerGreeting.question(day, now: at(9), calendar: calendar))
    #expect(
      answer(prompt, day)
        == "Still due today\n08:00 · Reminder · Rent\n15:00 · Reminder · Buy milk")
    #expect(
      answer("今天还有哪些提醒到期？", day)
        == "今天到期的提醒\n08:00 · 提醒 · Rent\n15:00 · 提醒 · Buy milk")
    day.anytime = 1
    #expect(answer(prompt, day) == nil)
  }

  @Test func nextHourIncludesTheBoundaryAndLabelsTomorrow() {
    let day = ButlerGreeting.Day(
      today: [
        .init(title: "Earlier", start: at(23, 29), kind: .reminder),
        .init(title: "Now", start: at(23, 30), kind: .reminder),
        .init(title: "Call", start: at(23, 45), kind: .reminder),
      ],
      tomorrow: [
        .init(title: "Alarm", start: at(0, 15, day: 21), kind: .alarm),
        .init(title: "Pay", start: at(0, 30, day: 21), kind: .reminder),
        .init(title: "Later", start: at(0, 31, day: 21), kind: .reminder),
      ])
    let expected = "Due in the next hour\n23:45 · Reminder · Call\nTomorrow 00:30 · Reminder · Pay"
    let expectedZH = "接下来一小时到期\n23:45 · 提醒 · Call\n明天 00:30 · 提醒 · Pay"
    #expect(answer("What’s due in the next hour?", day, now: at(23, 30)) == expected)
    #expect(answer("接下来一小时有什么到期？", day, now: at(23, 30)) == expectedZH)
  }

  @Test func tomorrowSkipsAllDayContinuationsAndRejectsStaleRows() throws {
    var day = ButlerGreeting.Day(tomorrow: [
      .init(title: "Overnight", start: at(0, day: 21), isAllDay: true),
      .init(title: "Late", start: at(13, day: 21)),
      .init(title: "Train", start: at(7, 20, day: 21)),
    ])
    let prompt = try #require(ButlerGreeting.question(day, now: at(9), calendar: calendar))
    #expect(answer(prompt, day) == "First tomorrow\n07:20 · Event · Train")
    #expect(answer("明天第一件事是什么？", day) == "明天最早的安排\n07:20 · 日程 · Train")
    day.tomorrow = [.init(title: "Wrong day", start: at(7, day: 22))]
    #expect(answer(prompt, day) == nil)
    #expect(answer("What's next today?", day) == nil)
  }

  @Test func unsupportedOrMixedQuestionsNeverReadThePlanner() {
    var reads = 0
    func load() -> ButlerGreeting.Day {
      reads += 1
      return .init(today: [.init(title: "Standup", start: at(10))], isComplete: false)
    }
    for input in [
      "今天下一个日程是什么，然后取消它", "What's next today? Move it to Friday.",
      "What's first tomorrow and what should I bring?", "What’s still overdue?",
      "When am I next free?", "What fits before my next event?", "What fits in the next hour?",
      "今天下午几点有会议", "明天下一个日程是什么", "她说“今天下一件事是什么？”",
    ] {
      let result = DecisionQuery.answer(
        input, day: load(), now: at(9), calendar: calendar, locale: locale)
      #expect(result == nil)
    }
    #expect(reads == 0)
    let result = DecisionQuery.answer(
      "What’s next today?", day: load(), now: at(9), calendar: calendar, locale: locale)
    #expect(result == nil)
    #expect(reads == 1)
  }
}
