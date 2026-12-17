import Foundation

/// The device owns the turn. The model may request tools, but only the completed batch can
/// prepare cards and only Today can commit them. See docs/engineering/ai-agent-architecture.md.
@MainActor
public final class PiAgent {
  private let client: any ModelClient
  private let toolbox: any AgentToolbox
  private let maxSteps: Int
  private let deadline: Duration

  public init(
    client: any ModelClient, toolbox: any AgentToolbox, maxSteps: Int = AgentContract.maxSteps,
    deadline: TimeInterval = AgentContract.runDeadline
  ) {
    self.client = client
    self.toolbox = toolbox
    self.maxSteps = min(AgentContract.maxSteps, max(0, maxSteps))
    self.deadline = .seconds(max(0, deadline))
  }

  /// Retry a rejected replay once, before any tool runs. The retry consumes the same step
  /// budget, deadline and run ID. A cancelled turn cannot re-enter the conversation.
  public func run(
    history: [JSONValue], message: String, runID: String, chinese: Bool,
    startedAt: ContinuousClock.Instant = .now,
    compactHistory: (@MainActor () -> [JSONValue])? = nil
  ) async -> AgentRunResult {
    let start = startedAt
    let deadline = start.advanced(by: self.deadline)
    let work = Task { @MainActor in
      await loop(
        history: history, message: message, runID: runID, start: start,
        deadline: deadline, compactHistory: compactHistory)
    }
    let timer = Task {
      try await Task.sleep(until: deadline, clock: .continuous)
      work.cancel()
    }
    var result = await withTaskCancellationHandler {
      await work.value
    } onCancel: {
      work.cancel()
    }
    timer.cancel()
    if Task.isCancelled {
      result.stop = .cancelled
    } else if ContinuousClock.now >= deadline {
      result.stop = .deadline
    }
    result.duration = elapsed(since: start)
    switch result.stop {
    case .finished:
      result.reply = AgentReply.finalize(result.modelText, cards: result.cards, chinese: chinese)
    case .failed(let error) where result.cards == 0:
      result.reply = AgentReply.unavailable(error, chinese: chinese)
    default:
      result.reply = AgentReply.unfinished(cards: result.cards, chinese: chinese)
    }
    return result
  }

  private func elapsed(since start: ContinuousClock.Instant) -> TimeInterval {
    let elapsed = start.duration(to: .now).components
    return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
  }

  // A main-actor tool may finish after the deadline before the timer can run.
  private func checkActive(until deadline: ContinuousClock.Instant) throws {
    try Task.checkCancellation()
    guard ContinuousClock.now < deadline else { throw CancellationError() }
  }

  private func loop(
    history: [JSONValue], message: String, runID: String, start: ContinuousClock.Instant,
    deadline: ContinuousClock.Instant, compactHistory: (@MainActor () -> [JSONValue])?
  ) async -> AgentRunResult {
    var result = AgentRunResult()
    var history = history
    var items = [AgentItem.userMessage(message)]
    var seen = Set(history.compactMap { $0["call_id"]?.string })
    result.stop = .stepCap
    while result.steps < maxSteps {
      do {
        try checkActive(until: deadline)
        result.steps += 1
        let step = try await response(to: AgentRequest(input: history + items, runID: runID))
        try checkActive(until: deadline)
        result.usage.append(step.usage ?? AgentUsage(input: 0, output: 0))
        let calls = try step.calls(seen: &seen)
        if calls.isEmpty {
          result.items = items + step.output
          result.modelText = step.reply
          result.stop = .finished
          break
        }

        items += step.output
        var terminal = true
        try await execute(calls, until: deadline) { call, outcome in
          result.calls.append(call.name)
          result.cards += outcome.cards
          if outcome.cards > 0 && result.firstCard == nil {
            result.firstCard = elapsed(since: start)
          }
          terminal = terminal && outcome.terminate
          items.append(AgentItem.functionCallOutput(callID: call.callID, output: outcome.output))
        }
        // Only complete call/output pairs can ever enter replay.
        result.items = items
        if result.calls.count == 1, terminal {
          result.stop = .finished
          break
        }
      } catch let error as ModelClientError
        where
        (error == .replayRejected || error == .rejected("invalid_item")) && result.steps == 1
        && !history.isEmpty && result.steps < maxSteps
        && compactHistory != nil && !Task.isCancelled
      {
        history = compactHistory?() ?? []
        seen = Set(history.compactMap { $0["call_id"]?.string })
      } catch {
        result.stop =
          Task.isCancelled || error is CancellationError
          ? .cancelled : .failed(error as? ModelClientError ?? .network)
        break
      }
    }
    return result
  }

  private func response(to request: AgentRequest) async throws -> AgentStep {
    var step = AgentStep()
    var started = false
    do {
      for try await event in client.respond(request) {
        try Task.checkCancellation()
        started = true
        try step.receive(event)
      }
    } catch  where started && !Task.isCancelled {
      // A broken stream must not turn into a second attempt through local auto-save.
      throw ModelClientError.incomplete
    }
    guard step.complete else { throw ModelClientError.incomplete }
    return step
  }

  private func read(_ call: AgentToolCall, until deadline: ContinuousClock.Instant) async throws
    -> AgentToolOutcome
  {
    try checkActive(until: deadline)
    return await toolbox.run(call)
  }

  /// Reads in a contiguous group can overlap. A proposal is a barrier in both directions.
  /// Structured children finish or cancel before their turn exits. Replay follows call order.
  private func execute(
    _ calls: [AgentToolCall], until deadline: ContinuousClock.Instant,
    record: (AgentToolCall, AgentToolOutcome) -> Void
  ) async throws {
    var pending = calls[...]
    while let first = pending.first {
      try checkActive(until: deadline)
      let reads = pending.prefix { $0.tool?.isWrite == false }
      if reads.count > 1 {
        let groupResults = try await withThrowingTaskGroup(of: (Int, AgentToolOutcome).self) {
          group in
          for (index, call) in reads.enumerated() {
            group.addTask {
              (index, try await self.read(call, until: deadline))
            }
          }
          var ordered: [(Int, AgentToolOutcome)] = []
          for try await pair in group { ordered.append(pair) }
          return ordered.sorted { $0.0 < $1.0 }.map(\.1)
        }
        for (call, outcome) in zip(reads, groupResults) { record(call, outcome) }
        pending = pending.dropFirst(reads.count)
      } else {
        if first.tool == nil {
          record(first, .error("unknown_tool", "No tool named \(first.name)."))
        } else {
          record(first, await toolbox.run(first))
        }
        pending.removeFirst()
      }
    }
  }
}
