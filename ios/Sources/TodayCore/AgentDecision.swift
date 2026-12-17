/// A routing suggestion for one submitted message. It never authorizes a planner write.
public struct AgentDecision: Equatable, Sendable {
  public enum Intent: String, Codable, Sendable {
    case reminder, event, alarm, edit, tidy, followup, query, chat, uncertain
  }

  public let intent: Intent
  public let confidence: Double

  public init(intent: Intent, confidence: Double) {
    self.intent = intent
    self.confidence = confidence
  }

  /// The routing study found false positives through 0.85. The device still has to
  /// resolve the full request independently, even for a score of 1.
  public var script: Intent? {
    guard (0.9...1).contains(confidence), intent != .chat, intent != .uncertain else { return nil }
    return intent
  }
}

public protocol DecisionClient: Sendable {
  func decide(_ text: String) async throws -> AgentDecision
}
