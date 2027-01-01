#if os(iOS)
  import Foundation
  import SwiftData
  import Testing
  import TodayCore
  import TodayData
  import TodayTestSupport
  @testable import One

  /// The agent's on-phone tools against a real in-memory store (docs/engineering/ai-agent-architecture.md
  /// §1.3, §4.2): reads never write, writes only prepare cards, and Apply re-checks the item and tier.
  @MainActor
  @Suite(.serialized)
  struct AgentPlannerToolsTests {
    @Test
    func onlyAnExactDirectCreationCanFinishTheRun() async throws {
      let fixture = try AgentFixture()
      defer { fixture.dispose() }
      let requested = "帮我加个日程，明天下午三点看牙。"
      let event: JSONValue = ["kind": "event", "title": "看牙", "when_text": "明天下午三点"]
      func propose(_ items: [JSONValue], preview: Bool = false) async -> AgentToolOutcome {
        fixture.tools.turn = AgentTurn(
          text: requested, chinese: true, runID: preview ? "preview" : "create",
          previewFirst: preview)
        let args: JSONValue = ["items": .array(items)]
        return await fixture.tools.run(
          AgentToolCall(callID: UUID().uuidString, name: "propose_create", arguments: args.text))
      }
      let direct = await propose([event])
      #expect(direct.terminate)
      #expect(direct.cards == 1)
      let duplicate = await propose([event])
      #expect(!duplicate.terminate && duplicate.cards == 0)
      let mismatch = await propose([["kind": "event", "title": "看牙", "when_text": "明天下午四点"]])
      #expect(!mismatch.terminate && mismatch.cards == 1)
      let invalid = await propose([[:]])
      #expect(!invalid.terminate && invalid.cards == 0)
      let partial = await propose([["kind": "event", "title": "取票", "when_text": "下午三点"], [:]])
      #expect(!partial.terminate && partial.cards == 1)
      #expect(try fixture.context.fetchCount(FetchDescriptor<OneEvent>()) == 0)

      let preview = await propose([event], preview: true)
      #expect(!preview.terminate && preview.cards == 1)
    }

    @Test
    func freeTimeAndFlexibleCaptureShareTheVisibleCalendarsBusySpans() async throws {
      let a = try AgentFixture()
      defer { a.dispose() }
      let cal = a.runtime.calendar
      let tomorrow = try #require(cal.date(byAdding: .day, value: 1, to: a.now))
      let day = try #require(cal.dateInterval(of: .day, for: tomorrow))
      let six = try #require(cal.date(bySettingHour: 18, minute: 0, second: 0, of: tomorrow))
      let eight = six.addingTimeInterval(7200)
      let local = OneEvent(title: "Optional", start: six, durationMinutes: 60)
      local.busy = false
      let banner = OneEvent(title: "Anniversary", start: day.start, durationMinutes: 1440)
      banner.isAllDay = true
      a.context.insert(local)
      a.context.insert(banner)
      let task = a.task("Due", due: six)
      task.durationMinutes = 90
      try a.context.save()
      let calendar = a.services.calendar
      await calendar.setEnabled(true)
      calendar.queryEvents = [
        ExternalEvent(
          id: "busy", eventIdentifier: "busy", title: "Meeting", start: six, end: eight,
          isAllDay: false, calendarTitle: "Work", color: .blue),
        ExternalEvent(
          id: "free", eventIdentifier: "free", title: "Optional", start: eight,
          end: eight.addingTimeInterval(3600), isAllDay: false, calendarTitle: "Work",
          color: .blue, isFree: true),
        ExternalEvent(
          id: "feed", eventIdentifier: "feed", title: "Feed", start: eight,
          end: eight.addingTimeInterval(3600), isAllDay: false, calendarTitle: "Sports",
          color: .blue, isBackground: true),
      ]
      let imported = await calendar.loadEvents(in: day, excluding: [])
      let entries = CalendarEntries.make(
        in: day, events: [local, banner], tasks: [task], calendarService: calendar, now: a.now,
        calendar: cal, systemEvents: imported)
      #expect(entries.count == 6, "Every item is still visible")
      #expect(entries.filter(\.blocksTime).map(\.title) == ["Meeting"])
      #expect(imported.filter(\.blocksTime).map(\.title) == ["Meeting"])
      let read = await a.call("free_time", ["day": "tomorrow"])
      #expect(read["free"]?.array?.compactMap { $0["minutes"]?.int } == [600, 60])
      var capture = Capture(
        title: "Review", day: day.start, hasDay: true, durationMinutes: 60, kind: .event)
      capture.timeWindow = .evening
      #expect(a.tools.suggestCaptureTime(capture).clockTime(calendar: cal) == eight)
      capture.hour = 19
      #expect(a.tools.suggestCaptureTime(capture) == capture)
      #expect(try a.rows().isEmpty)
      #expect(a.sink.shown.isEmpty)
    }

    @Test
    func loadingCalendarProvidesNoFalseOpenings() async throws {
      let a = try AgentFixture()
      defer { a.dispose() }
      await a.services.calendar.setEnabled(true)
      a.services.calendar.isReady = false
      let read = await a.call("free_time", ["day": "today"])
      #expect(read["error"] == "not_available")
      #expect(read["free"] == nil)
      var capture = Capture(title: "Review", day: a.now, hasDay: true, kind: .event)
      capture.timeWindow = .evening
      #expect(a.tools.suggestCaptureTime(capture).hour == nil)
      #expect(try a.rows().isEmpty)
    }

    @Test
    func flexibleCaptureChecksAgendaAndRetainsEditedTimeAcrossReopen() async throws {
      let a = try AgentFixture()
      defer { a.dispose() }
      let calendar = a.runtime.calendar
      let day = try #require(calendar.date(byAdding: .day, value: 1, to: a.now))
      let six = try #require(calendar.date(bySettingHour: 18, minute: 0, second: 0, of: day))
      let eight = six.addingTimeInterval(7200)
      a.context.insert(OneEvent(title: "Busy", start: six, durationMinutes: 120))
      try a.context.save()
      a.tools.turn = AgentTurn(text: "水一下花明晚", chinese: true, runID: "window")
      let out = await a.call(
        "propose_create",
        ["items": [["kind": "reminder", "title": "Water plants", "when_text": "tomorrow"]]])
      let card = try #require(a.sink.shown.first)
      guard case .create(var capture) = card.body else {
        Issue.record("Expected a create card")
        return
      }
      #expect(out["results"]?.array?.first?["parsed"]?["time"] == "20:00")
      #expect(card.tier == .preview)
      #expect(capture.clockTime(calendar: calendar) == eight)
      #expect(try a.context.fetchCount(FetchDescriptor<OneTask>()) == 0)

      let chosen = eight.addingTimeInterval(1800)
      capture.setTiming(day: chosen, time: chosen, calendar: calendar)
      let stored = StoredCard(
        id: UUID(), anchor: UUID(), batch: UUID(), batchSize: 1, capture: capture, status: .open,
        agentID: card.id)
      let restored = try #require(StoredCard.restore(StoredCard.encode([stored])).first)
      let reopened = AgentPlannerTools(
        history: a.tools.history, context: a.context, calendar: a.services.calendar,
        actions: a.services.actions, ledger: a.services.ledger, runtime: a.runtime)
      _ = reopened.rememberCapture(
        restored.capture, proposalID: restored.agentID, status: restored.status,
        itemRef: restored.itemRef)
      reopened.turn = AgentTurn(text: "Call it Water balcony plants", chinese: false, runID: "edit")
      let revision: JSONValue = ["proposal_id": .string(card.id), "title": "Water balcony plants"]
      let outcome = await reopened.run(
        AgentToolCall(callID: "revise", name: "revise_proposal", arguments: revision.text))
      let result = JSONValue.parse(outcome.output)
      #expect(result?["status"] == "revised")
      #expect(result?["parsed"]?["title"] == "Water balcony plants")
      #expect(result?["parsed"]?["time"] == "20:30")
      #expect(reopened.book.next > 1)
    }

    @Test
    func requestedEveningMoveUsesFullDurationAndPreservesTarget() async throws {
      let a = try AgentFixture()
      defer { a.dispose() }
      let day = a.runtime.calendar.startOfDay(for: a.now.addingTimeInterval(86400))
      let start = day.addingTimeInterval(9 * 3600)
      let event = OneEvent(
        title: "Move Apple benefit to Sunday at 9am", start: start, durationMinutes: 60)
      let busy = OneEvent(
        title: "Busy", start: day.addingTimeInterval(18 * 3600), durationMinutes: 120)
      a.context.insert(event)
      a.context.insert(busy)
      try a.context.save()
      let found = await a.call("find_items", ["query": "Apple benefit"])
      let id = try #require(found["items"]?.array?.first?["id"]?.string)
      a.tools.turn = AgentTurn(text: "改到晚上", chinese: true, runID: "evening")
      let out = await a.call("propose_edit", ["id": .string(id), "when_text": "晚上"])
      let proposal = try #require(out["proposal_id"]?.string)
      let result = await a.tools.apply(proposal)
      #expect(result.kind == .applied)
      #expect(event.start == day.addingTimeInterval(20 * 3600))
      #expect(event.durationMinutes == 60)
      #expect(await result.undo?() == nil)
      #expect(event.start == start)
      a.tools.turn = AgentTurn(text: "8", chinese: true, runID: "evening-answer")
      let answer = await a.call("propose_edit", ["id": .string(id), "when_text": "8"])
      let answerID = try #require(answer["proposal_id"]?.string)
      #expect(a.tools.cards[answerID]?.tier == .direct)
      let answered = await a.tools.apply(answerID)
      #expect(answered.kind == .applied)
      #expect(event.start == day.addingTimeInterval(20 * 3600))
    }

    @Test
    func explicitEveningAnswerWinsWhenTheAgentRepeatsTheWindow() async throws {
      let a = try AgentFixture()
      defer { a.dispose() }
      let event = OneEvent(title: "Planning", start: a.now, durationMinutes: 60)
      a.context.insert(event)
      try a.context.save()
      let found = await a.call("find_items", ["query": "Planning"])
      let id = try #require(found["items"]?.array?.first?["id"]?.string)
      let window: JSONValue = ["id": .string(id), "when_text": "evening"]

      a.tools.turn = AgentTurn(
        text: "Could I move Planning to the evening?", chinese: false, runID: "question")
      _ = await a.call("propose_edit", window)
      a.tools.turn = AgentTurn(text: "8", chinese: false, runID: "number")
      let refused = await a.call("propose_edit", ["id": .string(id), "when_text": "8pm"])
      #expect(refused["reason"] == "meetingsStayFixed")

      a.tools.turn = AgentTurn(text: "Move Planning to the evening", chinese: false, runID: "move")
      _ = await a.call("propose_edit", window)
      a.tools.turn = AgentTurn(text: "8", chinese: false, runID: "answer")
      let answer = await a.call("propose_edit", window)
      let cardID = try #require(answer["proposal_id"]?.string)
      let card = try #require(a.tools.cards[cardID])
      guard case .change(let change) = card.body else {
        Issue.record("Expected a move proposal")
        return
      }
      let eight = try #require(
        a.runtime.calendar.date(bySettingHour: 20, minute: 0, second: 0, of: a.now))
      #expect(change.operation == .move(eight))
      #expect(card.tier == .direct)
      #expect(!a.tools.turn.askedForAction)
      let repeated = await a.call("propose_edit", ["id": .string(id), "when_text": "8pm"])
      #expect(repeated["reason"] == "meetingsStayFixed")
      a.tools.turn = AgentTurn(text: "Move Planning to the evening", chinese: false, runID: "again")
      _ = await a.call("propose_edit", window)
      a.tools.turn = AgentTurn(text: "What else is due?", chinese: false, runID: "other")
      a.tools.turn = AgentTurn(text: "8", chinese: false, runID: "later")
      let stale = await a.call("propose_edit", ["id": .string(id), "when_text": "8pm"])
      #expect(stale["reason"] == "meetingsStayFixed")
      #expect(event.start == a.now)
      #expect(try a.rows().isEmpty)
    }

    @Test
    func aStaleReminderCardIsVoidAtApplyAndWritesNothing() async throws {
      let a = try AgentFixture()
      defer { a.dispose() }
      let due = a.now.addingTimeInterval(26 * 3600)
      let task = a.task("[QA] Dentist", due: due)
      let id = a.tools.id(for: task)
      let out = await a.call("propose_edit", ["id": .string(id), "when_text": "4pm"])
      let p = try #require(out["proposal_id"]?.string)
      #expect(a.sink.shown.count == 1)
      #expect(task.due == due, "preparing a card writes nothing")
      // The reminder changes before the user taps Apply.
      task.flagged = true
      try a.context.save()
      let outcome = await a.tools.apply(p)
      #expect(outcome.kind == .void)
      #expect(task.due == due)
      #expect(a.tools.book.entry(p)?.status == .void)
      #expect(try a.rows().isEmpty)
    }

    @Test
    func theOnDeviceModelOnlyPreparesChangesToExistingItems() async throws {
      let a = try AgentFixture()
      defer { a.dispose() }
      let task = a.task("Dentist", due: a.now.addingTimeInterval(3600))
      try a.context.save()
      for (index, step) in [
        ("move the dentist to 4pm", "propose_edit", ["when_text": "4pm"]),
        ("取消今天的会", "propose_delete", ["scope": "this"]),
      ].enumerated() {
        a.tools.turn = AgentTurn(
          text: step.0, chinese: false, runID: "local\(index)", onDeviceModel: true)
        var arguments: [String: JSONValue] = step.2.mapValues { .string($0) }
        arguments["id"] = .string(a.tools.id(for: task))
        let shown = await a.call(step.1, .object(arguments))
        #expect(shown["status"]?.string == "shown_to_user")
        #expect(shown["applied_after_reply"]?.bool == false)
      }
      #expect(task.title == "Dentist")
      #expect(try a.rows().isEmpty)
    }

    @Test
    func theOnDeviceModelAddsByItselfOnlyWhenAskedToAdd() async throws {
      let a = try AgentFixture()
      defer { a.dispose() }
      for (index, step) in [("Delete Gym", false), ("Remind me about Gym at 5pm", true)]
        .enumerated()
      {
        a.tools.turn = AgentTurn(
          text: step.0, chinese: false, runID: "local\(index)", onDeviceModel: true)
        let shown = await a.call(
          "propose_create",
          ["items": [["kind": "reminder", "title": "Gym", "when_text": "today 5pm"]]])
        let result = try #require(shown["results"]?.array?.first)
        #expect(result["applied_after_reply"]?.bool == step.1)
      }
    }

    @Test
    func twoChangesToOneAlarmInOneMessageBothApply() async throws {
      let a = try AgentFixture()
      defer { a.dispose() }
      let alarm = OneAlarm(hour: 7, minute: 0, label: "[QA] Gym")
      a.context.insert(alarm)
      try a.context.save()
      a.tools.turn = AgentTurn(
        text: "turn my gym alarm off and then delete it", chinese: false, runID: "r1")
      let found = await a.call("find_items", ["query": "Gym", "kinds": ["alarm"]])
      let id = try #require(found["items"]?.array?.first?["id"]?.string)
      let off = await a.call("propose_edit", ["id": .string(id), "enabled": false])
      let gone = await a.call("propose_delete", ["id": .string(id), "scope": "this"])
      let first = try #require(off["proposal_id"]?.string)
      let second = try #require(gone["proposal_id"]?.string)
      #expect(await a.tools.apply(first).kind == .applied)
      #expect(!alarm.isOn)
      #expect(await a.tools.apply(second).kind == .applied)
    }

    @Test
    func aRepeatingAlarmCardShowsItsDaysNotOneDate() async throws {
      let a = try AgentFixture()
      defer { a.dispose() }
      let alarm = OneAlarm(hour: 7, minute: 0, label: "[QA] Gym", weekdays: [2])
      a.context.insert(alarm)
      try a.context.save()
      a.tools.turn = AgentTurn(
        text: "move my gym alarm to tomorrow at 8am", chinese: false, runID: "r1",
        onDeviceModel: true)
      let found = await a.call("find_items", ["query": "Gym", "kinds": ["alarm"]])
      let id = try #require(found["items"]?.array?.first?["id"]?.string)
      let out = await a.call(
        "propose_edit", ["id": .string(id), "when_text": "tomorrow at 8am"])
      #expect(out["before"]?.string == "Every Monday 07:00")
      #expect(out["after"]?.string == "Every Monday 08:00")
    }

    @Test
    func anAlarmCardIsVoidOnceTheAlarmChanged() async throws {
      let a = try AgentFixture()
      defer { a.dispose() }
      let alarm = OneAlarm(hour: 7, minute: 0, label: "[QA] Gym")
      a.context.insert(alarm)
      try a.context.save()
      a.tools.turn = AgentTurn(
        text: "delete my gym alarm", chinese: false, runID: "r1", onDeviceModel: true)
      let found = await a.call("find_items", ["query": "Gym", "kinds": ["alarm"]])
      let id = try #require(found["items"]?.array?.first?["id"]?.string)
      let out = await a.call("propose_delete", ["id": .string(id), "scope": "this"])
      let card = try #require(out["proposal_id"]?.string)
      alarm.label = "[QA] Medication"
      alarm.hour = 8
      try a.context.save()
      #expect(await a.tools.apply(card).kind == .void)
      #expect(!alarm.isDeleted && alarm.modelContext != nil)
    }

    @Test
    func aCurrentReminderCardAppliesRecordsAndUndoes() async throws {
      let a = try AgentFixture()
      defer { a.dispose() }
      let due = a.now.addingTimeInterval(26 * 3600)
      let task = a.task("[QA] Dentist", due: due)
      let out = await a.call(
        "propose_edit", ["id": .string(a.tools.id(for: task)), "when_text": "4pm"])
      let p = try #require(out["proposal_id"]?.string)
      let outcome = await a.tools.apply(p)
      #expect(outcome.kind == .applied)
      #expect(task.due != due)
      #expect(a.runtime.calendar.component(.hour, from: task.due!) == 16)
      #expect(try a.rows().count == 1)
      #expect(a.tools.book.entry(p)?.status == .applied)
      #expect(await outcome.undo?() == nil)
      #expect(task.due == due)
    }

    @Test
    func anEventWithAttendeesNeedsItsOwnConfirmationAndSaysWhoIsNotified() async throws {
      let a = try AgentFixture()
      defer { a.dispose() }
      let event = OneEvent(
        title: "[QA] Weekly sync", start: a.now.addingTimeInterval(20 * 3600), durationMinutes: 60)
      event.externalID = "qa-linked"
      a.context.insert(event)
      try a.context.save()
      a.services.calendar.audiences["qa-linked"] = (3, true)
      a.tools.turn = AgentTurn(text: "把明天的周会删掉", chinese: true, runID: "r1")
      let found = await a.call("find_items", ["query": "Weekly sync", "kinds": ["event"]])
      let id = try #require(found["items"]?.array?.first?["id"]?.string)
      let out = await a.call("propose_delete", ["id": .string(id), "scope": "this"])
      let p = try #require(out["proposal_id"]?.string)
      let card = try #require(a.sink.shown.last)
      #expect(card.tier == .confirmConsequence([.deletesEvent, .notifies(attendees: 3)]))
      #expect(card.consequences.contains("会通知 3 人"))
      #expect(a.tools.book.addAll().isEmpty, "never part of Add all")
      #expect(a.tools.book.entry(p)?.status == .open)
      #expect(!event.isDeleted)
    }

    @Test
    func meetingsStayFixedUnlessTheUserAskedToMoveOne() async throws {
      let a = try AgentFixture()
      defer { a.dispose() }
      let event = OneEvent(
        title: "[QA] Lunch", start: a.now.addingTimeInterval(20 * 3600), durationMinutes: 60)
      a.context.insert(event)
      try a.context.save()
      let found = await a.call("find_items", ["query": "lunch"])
      let id = try #require(found["items"]?.array?.first?["id"]?.string)
      a.tools.turn = AgentTurn(text: "what's on tomorrow", chinese: false, runID: "r1")
      let refused = await a.call("propose_edit", ["id": .string(id), "when_text": "3pm"])
      #expect(refused["reason"] == "meetingsStayFixed")
      #expect(a.sink.shown.isEmpty)
      a.tools.turn = AgentTurn(text: "move lunch to 3pm", chinese: false, runID: "r2")
      let shown = await a.call("propose_edit", ["id": .string(id), "when_text": "3pm"])
      #expect(shown["proposal_id"] != nil)
      // An attendee-free move the user asked for is applied right after the reply, with Undo.
      #expect(a.sink.shown.last?.tier == .direct)
      #expect(shown["applied_after_reply"] == .bool(true))
    }

    @Test
    func readsReturnShortIDsAndCreatesOnlyPrepareCards() async throws {
      let a = try AgentFixture()
      defer { a.dispose() }
      _ = a.task("[QA] 看牙医", due: a.now.addingTimeInterval(26 * 3600))
      // A dentist "appointment" asked for as an event is still found as a reminder.
      let found = await a.call("find_items", ["query": "牙医", "kinds": ["event"]])
      #expect(found["items"]?.array?.first?["id"] == "t1")
      #expect(found["note"] != nil)
      let before = try a.context.fetchCount(FetchDescriptor<OneTask>())
      let created = await a.call(
        "propose_create",
        ["items": [["kind": "reminder", "title": "买牛奶", "when_text": "tomorrow 9am"]]])
      let result = try #require(created["results"]?.array?.first)
      #expect(result["status"] == "shown_to_user")
      #expect(result["parsed"]?["time"] == "09:00")
      #expect(try a.context.fetchCount(FetchDescriptor<OneTask>()) == before)
      // The fixture's turn is a clear request: Ask applies the card after the reply, while this
      // tool call itself still writes nothing.
      #expect(a.sink.shown.last?.tier == .direct)
      #expect(result["applied_after_reply"] == .bool(true))
      #expect(try a.rows().isEmpty)
    }

    @Test
    func reportedSpeechCreatesNoCard() async throws {
      let a = try AgentFixture()
      defer { a.dispose() }
      a.tools.turn = AgentTurn(text: "我朋友说他明天要提醒自己买茶", chinese: true, runID: "r1")
      let out = await a.call(
        "propose_create",
        ["items": [["kind": "reminder", "title": "买茶", "when_text": "明天"]]])
      let result = try #require(out["results"]?.array?.first)
      #expect(result["reason"] == "reportedSpeech")
      #expect(a.sink.shown.isEmpty)
      a.tools.turn = AgentTurn(text: "提醒我明天买茶", chinese: true, runID: "r2")
      let shown = await a.call(
        "propose_create",
        ["items": [["kind": "reminder", "title": "买茶", "when_text": "明天"]]])
      #expect(shown["results"]?.array?.first?["status"] == "shown_to_user")
    }

    @Test
    func reviseWorksOnlyOnUndecidedCards() async throws {
      let a = try AgentFixture()
      defer { a.dispose() }
      let task = a.task("[QA] Dentist", due: a.now.addingTimeInterval(26 * 3600))
      let out = await a.call(
        "propose_edit", ["id": .string(a.tools.id(for: task)), "when_text": "4pm"])
      let p = try #require(out["proposal_id"]?.string)
      let revised = await a.call(
        "revise_proposal", ["proposal_id": .string(p), "when_text": "5pm"])
      #expect(revised["status"] == "revised")
      _ = await a.tools.apply(p)
      #expect(a.runtime.calendar.component(.hour, from: task.due!) == 17)
      let refused = await a.call(
        "revise_proposal", ["proposal_id": .string(p), "when_text": "6pm"])
      #expect(refused["error"] == "proposal_decided")
      #expect(refused["item_id"] == "t1")
    }

    // MARK: when_text (docs/qa/agent-p3-eval-20261101.md, Must fix 4–8). The clock is Tue 2026-10-20 09:00.

    private func createdCapture(_ a: AgentFixture) -> Capture? {
      guard case .create(let c)? = a.sink.shown.last?.body else { return nil }
      return c
    }

    @Test
    func aTimeAloneCannotAcquireAGeneratedReminderSubject() async throws {
      let a = try AgentFixture()
      defer { a.dispose() }
      for input in ["明天晚上九点提醒我", "提醒我明天上午九点", "Remind me tomorrow at 9am"] {
        a.tools.turn = AgentTurn(text: input, chinese: true, runID: "no-subject")
        let result = await a.call(
          "propose_create",
          [
            "items": [["kind": "reminder", "title": "Check email", "when_text": "tomorrow 9am"]]
          ])
        #expect(result["results"]?.array?.first?["error"] == "missing_title", "\(input)")
        #expect(a.sink.shown.isEmpty)
      }
    }

    @Test
    func vagueWakeUpNeedsAnExplicitTime() async throws {
      let a = try AgentFixture()
      defer { a.dispose() }
      a.tools.turn = AgentTurn(text: "明天上午叫我起床", chinese: true, runID: "r1")
      let out = await a.call(
        "propose_create",
        ["items": [["kind": "alarm", "title": "起床", "when_text": "明天上午", "ring": true]]])
      #expect(out["results"]?.array?.first?["error"] == "missing_time")
      #expect(a.sink.shown.isEmpty)
    }

    /// Must fix 4: "6:15 tomorrow" for an alarm is 06:15, as in Apple Clock, and "make it 6:45"
    /// keeps the morning and the card's day; an existing alarm moved to "6:45" rings at 06:45.
    @Test
    func alarmTimesDefaultToTheMorning() async throws {
      let a = try AgentFixture()
      defer { a.dispose() }
      a.tools.turn = AgentTurn(text: "Set an alarm for 6:15 tomorrow", chinese: false, runID: "r1")
      let out = await a.call(
        "propose_create",
        [
          "items": [
            ["kind": "alarm", "title": "Alarm", "when_text": "6:15 tomorrow", "ring": true]
          ]
        ])
      let result = try #require(out["results"]?.array?.first)
      #expect(result["parsed"]?["time"] == "06:15")
      #expect(result["parsed"]?["day"] == "Wed 2026-10-21")
      let p = try #require(result["proposal_id"]?.string)
      a.tools.turn = AgentTurn(text: "make it 6:45", chinese: false, runID: "r2")
      let revised = await a.call(
        "revise_proposal", ["proposal_id": .string(p), "when_text": "6:45"])
      #expect(revised["parsed"]?["time"] == "06:45")
      #expect(revised["parsed"]?["day"] == "Wed 2026-10-21")

      let alarm = OneAlarm(hour: 6, minute: 15, label: "[QA] Gym")
      a.context.insert(alarm)
      try a.context.save()
      let found = await a.call("find_items", ["query": "Gym", "kinds": ["alarm"]])
      let id = try #require(found["items"]?.array?.first?["id"]?.string)
      a.tools.turn = AgentTurn(text: "change my gym alarm to 6:45", chinese: false, runID: "r3")
      let edited = await a.call("propose_edit", ["id": .string(id), "when_text": "6:45"])
      #expect(edited["after"]?.string?.contains("6:45") == true)
      #expect(edited["after"]?.string?.contains("AM") == true)
    }

    /// Must fix 5: "Monday from 9am to 5pm" (and "周一从9点到5点") is an eight-hour event card.
    @Test
    func anEventRangeGivesTheCardItsLength() async throws {
      let a = try AgentFixture()
      defer { a.dispose() }
      for words in ["Monday from 9am to 5pm", "周一从9点到5点"] {
        let out = await a.call(
          "propose_create",
          [
            "items": [
              [
                "kind": "event", "title": .string("[QA] Offsite \(words)"),
                "when_text": .string(words),
              ]
            ]
          ])
        let parsed = try #require(out["results"]?.array?.first?["parsed"])
        #expect(parsed["day"] == "Mon 2026-10-26", "\(words)")
        #expect(parsed["time"] == "09:00", "\(words)")
        #expect(parsed["minutes"] == 480, "\(words)")
        #expect(parsed["end"] == "Mon 2026-10-26 17:00", "\(words)")
        #expect(createdCapture(a)?.durationMinutes == 480, "\(words)")
      }
    }

    /// Must fix 6: "改成11点" on next Monday's card keeps Monday; a new day in the words still moves it.
    @Test
    func aRevisionKeepsTheCardsOwnDay() async throws {
      let a = try AgentFixture()
      defer { a.dispose() }
      a.tools.turn = AgentTurn(text: "下周一上午10点和 Kim 开会", chinese: true, runID: "r1")
      let out = await a.call(
        "propose_create",
        ["items": [["kind": "event", "title": "[QA] 和 Kim 开会", "when_text": "下周一上午10点"]]])
      let p = try #require(out["results"]?.array?.first?["proposal_id"]?.string)
      a.tools.turn = AgentTurn(text: "改成11点", chinese: true, runID: "r2")
      let revised = await a.call(
        "revise_proposal", ["proposal_id": .string(p), "when_text": "11点"])
      #expect(revised["parsed"]?["day"] == "Mon 2026-10-26")
      #expect(revised["parsed"]?["time"] == "11:00")
      // A time that has already passed today is still on the card's day, not rolled to tomorrow.
      let early = await a.call("revise_proposal", ["proposal_id": .string(p), "when_text": "8am"])
      #expect(early["parsed"]?["day"] == "Mon 2026-10-26")
      #expect(early["parsed"]?["time"] == "08:00")
      // A day-only revision keeps the card's time.
      let friday = await a.call("revise_proposal", ["proposal_id": .string(p), "when_text": "周五"])
      #expect(friday["parsed"]?["day"] == "Fri 2026-10-23")
      #expect(friday["parsed"]?["time"] == "08:00")
    }

    /// Must fix 7: moving a 12:00 lunch to "今天12点半" is 12:30 (the time is the destination,
    /// not the item's own time).
    @Test
    func anEditToHalfPastTheItemsOwnHourKeepsTheMinutes() async throws {
      let a = try AgentFixture()
      defer { a.dispose() }
      let event = OneEvent(
        title: "[QA] 午餐", start: a.now.addingTimeInterval(3 * 3600), durationMinutes: 60)
      a.context.insert(event)
      try a.context.save()
      let found = await a.call("find_items", ["query": "午餐", "kinds": ["event"]])
      let id = try #require(found["items"]?.array?.first?["id"]?.string)
      a.tools.turn = AgentTurn(text: "把今天的午餐改到12点半", chinese: true, runID: "r1")
      for words in ["今天12点半", "12点半"] {
        _ = await a.call("propose_edit", ["id": .string(id), "when_text": .string(words)])
        guard case .change(let change)? = a.sink.shown.last?.body,
          case .move(let date) = change.operation
        else {
          Issue.record("no move card for \(words)")
          continue
        }
        let c = a.runtime.calendar.dateComponents([.day, .hour, .minute], from: date)
        #expect(c.day == 20 && c.hour == 12 && c.minute == 30, "\(words)")
      }
    }

    /// Must fix 8: a bare "10" is 10:00 (it was unreadable), and "tomorrow 10" is tomorrow.
    @Test
    func aBareHourIsATime() async throws {
      let a = try AgentFixture()
      defer { a.dispose() }
      a.tools.turn = AgentTurn(
        text: "Also remind me to buy stamps at 10", chinese: false, runID: "r1")
      let bare = await a.call(
        "propose_create",
        ["items": [["kind": "reminder", "title": "[QA] buy stamps", "when_text": "10"]]])
      #expect(bare["results"]?.array?.first?["parsed"]?["time"] == "10:00")
      #expect(bare["results"]?.array?.first?["parsed"]?["day"] == "Tue 2026-10-20")
      let carried = await a.call(
        "propose_create",
        ["items": [["kind": "reminder", "title": "[QA] buy stamps", "when_text": "tomorrow 10"]]])
      #expect(carried["results"]?.array?.first?["parsed"]?["time"] == "10:00")
      #expect(carried["results"]?.array?.first?["parsed"]?["day"] == "Wed 2026-10-21")
      // A month and day stays a date, not a time.
      let date = await a.call(
        "propose_create",
        ["items": [["kind": "reminder", "title": "[QA] buy stamps", "when_text": "Nov 5"]]])
      #expect(date["results"]?.array?.first?["parsed"]?["day"] == "Thu 2026-11-05")
      #expect(date["results"]?.array?.first?["parsed"]?["time"] == .null)
    }
  }

  @MainActor
  private final class CardSink: AgentCardSink {
    var shown: [AgentCard] = []
    func show(_ card: AgentCard) { shown.append(card) }
    func revise(_ card: AgentCard) {}
  }

  @MainActor
  private final class AgentFixture {
    let suite = "AgentPlannerToolsTests.\(UUID().uuidString)"
    let defaults: UserDefaults
    let runtime: PlannerRuntime
    let context: ModelContext
    let services: PlannerTestServices
    let tools: AgentPlannerTools
    let sink = CardSink()
    var now: Date { runtime.now() }

    init() throws {
      defaults = try #require(UserDefaults(suiteName: suite))
      var calendar = Calendar(identifier: .gregorian)
      calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
      let fixed = Date(timeIntervalSince1970: 1_792_486_800)
      runtime = PlannerRuntime(
        now: { fixed }, nextID: { UUID() }, calendar: calendar,
        locale: Locale(identifier: "en_US_POSIX"))
      let schema = Schema([
        OneTask.self, OneEvent.self, OneAlarm.self, OneList.self,
        ChatThread.self, ShareImportReceipt.self,
      ])
      let container = try ModelContainer(
        for: schema,
        configurations: [
          ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        ])
      context = ModelContext(container)
      context.autosaveEnabled = false
      services = try PlannerTestServices(
        container: container, defaults: defaults, runtime: runtime, arguments: [])
      tools = AgentPlannerTools(
        history: AgentHistory(now: fixed), context: context, calendar: services.calendar,
        actions: services.actions, ledger: services.ledger, runtime: runtime)
      tools.turn = AgentTurn(text: "move the dentist to 4pm", chinese: false, runID: "r0")
      tools.sink = sink
    }

    func dispose() {
      services.dispose()
      defaults.removePersistentDomain(forName: suite)
    }

    func task(_ title: String, due: Date) -> OneTask {
      let task = OneTask(title: title, due: due)
      context.insert(task)
      try? context.save()
      return task
    }

    func call(_ name: String, _ args: JSONValue) async -> JSONValue {
      let out = await tools.run(
        AgentToolCall(callID: UUID().uuidString, name: name, arguments: args.text))
      return JSONValue.parse(out.output) ?? .null
    }

    func rows() throws -> [LedgerItem] {
      services.ledger.flush(context)
      return try services.activityStore.page(ActivityQuery(tiers: [.changes]), limit: 150).map {
        LedgerItem(event: $0)
      }
    }
  }
#endif
