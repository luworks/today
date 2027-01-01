#if os(iOS)
  import Foundation
  import One
  import SwiftUI
  import TodayCore
  import TodayData
  import TodayPlatform

  extension AskView {
    /// The user has pressed Send. Quick Add already has an explicit kind and never enters here.
    func beginTurn(_ text: String, sentAt: Date, anchor: UUID) {
      let startedAt = ContinuousClock.now
      if let client = agentModel.client as? any DecisionClient, agentModel.isAvailable() {
        classifying = true
        // Start the request before SwiftUI lays out the new message and the keyboard.
        captureTask = Task.immediate { @MainActor in
          defer {
            if !Task.isCancelled { classifying = false }
          }
          let decision: AgentDecision
          do {
            decision = try await client.decide(text)
          } catch {
            guard !Task.isCancelled, messages.last?.id == anchor else { return }
            classifying = false
            if error is CancellationError {
              if composer.draft.isEmpty { composer.draft = text }
              return
            }
            switch error as? ModelClientError {
            case .rejected("decisions_unavailable"):
              // The previous Worker does not expose Decisions. Preserve its local-first behavior.
              if handleLocalTurn(text, sentAt: sentAt) { return }
              await runAgent(text, anchor: anchor, startedAt: startedAt, allowLocalFallback: true)
            case .network:
              // Decisions can time out while Responses is reachable. Keep the
              // existing offline capture path, then try conversation once.
              if handleLocalTurn(text, sentAt: sentAt, offline: true) { return }
              if answerOffline(text, sentAt: sentAt) { return }
              if !agentModel.isAvailable()
                || FastLane.localPreview(
                  text, items: { editItems() }, now: sentAt, calendar: runtime.calendar) != nil
              {
                runLocally(text, typed: text, error: .network)
                return
              }
              await runAgent(
                text, anchor: anchor, startedAt: startedAt,
                allowLocalFallback: OfflineModelController.shared.isReady,
                previewOnly: true)
            case .unavailable, .quota:
              if !handleLocalTurn(text, sentAt: sentAt, offline: true) {
                runLocally(text, typed: text, error: error as? ModelClientError ?? .network)
              }
            default:
              // An invalid verdict cannot enable an offline write, even if Responses then fails.
              await runAgent(text, anchor: anchor, startedAt: startedAt, allowLocalFallback: false)
            }
            return
          }
          guard !Task.isCancelled, messages.last?.id == anchor else { return }
          classifying = false
          #if DEBUG
            AskEvalProbe.current?.classified(decision)
          #endif
          if let intent = decision.script, executeScript(intent, text: text, sentAt: sentAt) {
            #if DEBUG
              AskEvalProbe.current?.scriptFinished()
            #endif
            return
          }
          await runAgent(
            text, anchor: anchor, startedAt: startedAt, allowLocalFallback: false,
            previewOnly: decision.intent == .chat || decision.intent == .query)
        }
        return
      }

      // Signed out, or an injected model that only implements Responses.
      if handleLocalTurn(text, sentAt: sentAt) { return }
      guard agentModel.isAvailable() else {
        runLocally(text, typed: text, error: .unavailable)
        return
      }
      captureTask = Task { @MainActor in
        await runAgent(text, anchor: anchor, startedAt: startedAt, allowLocalFallback: true)
      }
    }

    func answerOffline(_ text: String, sentAt: Date, query: OfflineQuery? = nil) -> Bool {
      guard subject == nil else { return false }
      let calendar = runtime.calendar
      let locale = runtime.locale
      let chinese = AgentReply.isChinese(text)
      var answer: String?
      if let query {
        answer = query.answer(
          agenda: offlineAgenda(), now: sentAt, calendar: calendar, locale: locale,
          chinese: chinese)
      } else {
        answer = DecisionQuery.answer(
          text, day: greetingDay(), now: sentAt, calendar: calendar, locale: locale)
        if answer == nil,
          let parsed = OfflineQuery.parse(text, now: sentAt, calendar: calendar)
        {
          answer = parsed.answer(
            agenda: offlineAgenda(), now: sentAt, calendar: calendar, locale: locale,
            chinese: chinese)
        }
      }
      guard let answer else { return false }
      recordTurn("answer", text, route: query == nil ? "offline" : "offline-model")
      messages.append(reply(answer))
      persist(save: true)
      return true
    }

    /// A classification chooses a parser. It supplies neither an item ID nor permission to write.
    private func executeScript(
      _ intent: AgentDecision.Intent, text: String, sentAt: Date
    ) -> Bool {
      switch intent {
      case .reminder, .alarm, .event:
        guard
          let items = DecisionCapture.resolve(
            text, intent: intent, now: sentAt, calendar: runtime.calendar)
        else { return false }
        captureLocally(items, typed: text)
      case .edit, .followup:
        return handleLocalTurn(text, sentAt: sentAt, followupOnly: true)
      case .tidy:
        guard OverdueTidy.isRequest(text), !FastLane.hasMultipleActions(text),
          !FastLane.isReportedSpeech(text), !FastLane.hasMaterialCorrection(text)
        else { return false }
        recordTurn("tidy", text)
        clearPreviews()
        tidyOverdue()
        persist()
      case .query:
        guard subject == nil,
          let answer = DecisionQuery.answer(
            text, day: greetingDay(), now: sentAt, calendar: runtime.calendar,
            locale: runtime.locale)
        else { return false }
        recordTurn("answer", text)
        messages.append(reply(answer))
        persist()
      case .chat, .uncertain: return false
      }
      return true
    }
  }
#endif
