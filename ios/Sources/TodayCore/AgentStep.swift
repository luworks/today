import Foundation

/// Accumulates one Responses stream without letting partial tool arguments reach the planner.
struct AgentStep {
  private var announced: [String: AgentToolCall] = [:]
  private(set) var output: [JSONValue] = []
  private(set) var usage: AgentUsage?
  private(set) var complete = false

  var reply: String { output.compactMap(AgentItem.text).joined(separator: "\n") }

  mutating func receive(_ event: AgentEvent) throws {
    guard !complete else { throw ModelClientError.incomplete }
    switch event {
    case .functionCall(let id, let name, let arguments):
      let call = AgentToolCall(callID: id, name: name, arguments: arguments)
      if let previous = announced[id], previous != call { throw ModelClientError.incomplete }
      announced[id] = call
    case .textDelta:
      // Only text in the completed response can end a turn or enter replay.
      break
    case .completed(let items, let usage):
      output = items
      self.usage = usage
      complete = true
    }
  }

  /// The final output can supply a missing announcement. Every announcement must agree
  /// with the final call and every call ID must be unique across replay and this turn.
  func calls(seen: inout Set<String>) throws -> [AgentToolCall] {
    var pending = announced
    var calls: [AgentToolCall] = []
    for item in output {
      guard item["status"] == nil || item["status"] == "completed" else {
        throw ModelClientError.incomplete
      }
      switch AgentItem.type(item) {
      case "reasoning": continue
      case "message":
        guard AgentItem.role(item) == "assistant",
          let text = AgentItem.text(item),
          !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw ModelClientError.incomplete }
        if let parts = item["content"]?.array {
          guard parts.count <= 64,
            parts.allSatisfy({ $0["type"] == "output_text" && $0["text"]?.string != nil })
          else { throw ModelClientError.incomplete }
        }
        continue
      case "function_call": break
      default: throw ModelClientError.incomplete
      }
      guard let id = item["call_id"]?.string,
        !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        seen.insert(id).inserted, let name = item["name"]?.string, !name.isEmpty,
        let arguments = item["arguments"]?.string, case .object? = JSONValue.parse(arguments)
      else { throw ModelClientError.incomplete }
      let call = AgentToolCall(callID: id, name: name, arguments: arguments)
      if let early = pending.removeValue(forKey: id), early != call {
        throw ModelClientError.incomplete
      }
      calls.append(call)
    }
    guard pending.isEmpty, !calls.isEmpty || !reply.isEmpty else {
      throw ModelClientError.incomplete
    }
    return calls
  }
}
