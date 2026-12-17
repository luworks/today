import Foundation

/// Turns the Worker's SSE pass-through of an OpenAI Responses stream into `AgentEvent`s.
/// Pure and incremental: feed it lines as they arrive (`HostedLunaClient`), or a whole body in tests.
public struct LunaStreamDecoder: Sendable {
  /// Function call items announced by `response.output_item.added`, by item id.
  private var pending: [String: (callID: String, name: String)] = [:]
  private var emitted: Set<String> = []
  private var data: [String] = []
  public private(set) var finished = false

  public init() {}

  /// One SSE line (without its newline). Returns the events it completes.
  public mutating func feed(line raw: String) throws -> [AgentEvent] {
    let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
    if line.isEmpty {
      defer { data = [] }
      guard !data.isEmpty else { return [] }
      return try decode(data.joined(separator: "\n"))
    }
    if line.hasPrefix("data:") {
      var value = line.dropFirst(5)
      if value.first == " " { value = value.dropFirst() }
      data.append(String(value))
    }
    // `event:`, `id:`, `retry:` and comments carry nothing the JSON payload doesn't.
    return []
  }

  /// Flushes a final event that had no trailing blank line.
  public mutating func finish() throws -> [AgentEvent] {
    guard !data.isEmpty else { return [] }
    defer { data = [] }
    return try decode(data.joined(separator: "\n"))
  }

  private mutating func decode(_ payload: String) throws -> [AgentEvent] {
    guard payload != "[DONE]",
      let payloadData = payload.data(using: .utf8),
      let dict = (try? JSONSerialization.jsonObject(with: payloadData)) as? [String: Any],
      let type = dict["type"] as? String
    else { return [] }
    switch type {
    case "response.output_item.added":
      if let item = dict["item"] as? [String: Any],
        (item["type"] as? String) == "function_call",
        let id = item["id"] as? String,
        let callID = item["call_id"] as? String,
        let name = item["name"] as? String
      {
        pending[id] = (callID, name)
      }
      return []
    case "response.function_call_arguments.done":
      guard let id = dict["item_id"] as? String,
        let args = dict["arguments"] as? String,
        let call = pending[id], !emitted.contains(call.callID)
      else { return [] }
      emitted.insert(call.callID)
      return [.functionCall(callID: call.callID, name: call.name, arguments: args)]
    case "response.output_item.done":
      // Fallback when the arguments event was not seen.
      guard let item = dict["item"] as? [String: Any],
        (item["type"] as? String) == "function_call",
        let callID = item["call_id"] as? String,
        let name = item["name"] as? String,
        let args = item["arguments"] as? String,
        !emitted.contains(callID)
      else { return [] }
      emitted.insert(callID)
      return [.functionCall(callID: callID, name: name, arguments: args)]
    case "response.output_text.delta":
      return (dict["delta"] as? String).map { [.textDelta($0)] } ?? []
    case "response.completed":
      finished = true
      guard let response = dict["response"] as? [String: Any],
        response["status"] == nil || response["status"] as? String == "completed",
        let rawOutput = response["output"] as? [Any]
      else { throw ModelClientError.incomplete }
      let output = rawOutput.compactMap(JSONValue.fromFoundation)
      guard output.count == rawOutput.count else { throw ModelClientError.incomplete }
      let usage = AgentUsage(response["usage"].flatMap(JSONValue.fromFoundation))
      return [.completed(output: output, usage: usage)]
    case "response.incomplete", "response.failed", "error":
      finished = true
      throw ModelClientError.incomplete
    default:
      return []
    }
  }

  /// Maps a Worker error body and HTTP status to the client error the runner understands.
  public static func failure(status: Int, body: Data) -> ModelClientError {
    let code = JSONValue.parse(body)?["error"]?.string ?? ""
    switch status {
    case 401, 403: return .unavailable
    case 429: return .quota(code.isEmpty ? "rate_limit" : code)
    case 400 where code == "upstream_rejected": return .replayRejected
    case 502, 503, 504: return .network
    default: return .rejected(code.isEmpty ? "http_\(status)" : code)
    }
  }
}
