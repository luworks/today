import Foundation

/// One function call from the model.
public struct AgentToolCall: Equatable, Sendable {
  public var callID: String
  public var name: String
  public var arguments: String

  public init(callID: String, name: String, arguments: String) {
    self.callID = callID
    self.name = name
    self.arguments = arguments
  }

  public var tool: AgentTool? { AgentTool(rawValue: name) }
  /// The parsed arguments (strict schemas always send an object).
  public var args: JSONValue { JSONValue.parse(arguments) ?? [:] }
}

/// What a tool returns to the model, and how many cards it put on screen.
public struct AgentToolOutcome: Equatable, Sendable, Error {
  public var output: String
  public var cards: Int
  /// The complete request has a local receipt. Only the owning tool can set this hint.
  public var terminate = false

  public init(output: String, cards: Int = 0) {
    self.output = output
    self.cards = cards
  }

  public init(_ json: JSONValue, cards: Int = 0) {
    self.init(output: json.text, cards: cards)
  }

  public static func error(_ code: String, _ message: String) -> AgentToolOutcome {
    AgentToolOutcome(["error": .string(code), "message": .string(message)])
  }
}

/// Executes the twelve tools on the phone. Reads return data; writes only prepare a card through
/// ActionPolicy and the code-owned write layer, and never write (§1.1, §4.1).
@MainActor
public protocol AgentToolbox: AnyObject {
  func run(_ call: AgentToolCall) async -> AgentToolOutcome
}

public struct AgentRunResult: Equatable, Sendable {
  public enum Stop: Equatable, Sendable {
    case finished, stepCap, deadline, cancelled
    case failed(ModelClientError)
  }

  /// Items to append to the conversation's history: the user message, every output item verbatim
  /// and each tool output. Empty when the run failed before any step completed (the draft is kept).
  public var items: [JSONValue] = []
  /// What to show under the user's message; code-written when the model's words can't be used.
  public var reply = ""
  /// The model's own final text, before `AgentReply` checked it.
  public var modelText = ""
  public var steps = 0
  public var usage: [AgentUsage] = []
  public var stop: Stop = .finished
  /// Seconds until the first tool reports a prepared card. Rendering is measured separately.
  public var firstCard: TimeInterval?
  public var duration: TimeInterval = 0
  public var cards = 0
  /// Tool names in call order (for the run log).
  public var calls: [String] = []

  public var costMicros: Int { usage.reduce(0) { $0 + $1.costMicros } }
  public var failed: ModelClientError? {
    if case .failed(let e) = stop { return e }
    return nil
  }

  /// Offline capture is safe only before any model response or tool result.
  public var canFallBack: Bool {
    guard items.isEmpty, usage.isEmpty, let failed else { return false }
    switch failed {
    case .unavailable, .network, .quota: return true
    case .incomplete, .replayRejected, .rejected: return false
    }
  }
}
