import Foundation

/// Coalesces rapid detent haptics during continuous drags so fast gestures never queue a muddy buzz.
///
/// The first detent in a gesture always fires immediately; subsequent detents within `minimumInterval`
/// are merged until the cooldown elapses. Call `reset()` when the gesture settles or cancels.
public struct DetentThrottle: Equatable, Sendable {
  /// Minimum spacing between consecutive detent pulses (spec: 45-60 ms).
  public static let minimumInterval: TimeInterval = 0.05

  public let interval: TimeInterval
  private var lastFired: TimeInterval?

  public init(interval: TimeInterval = Self.minimumInterval) {
    self.interval = max(0, interval)
  }

  /// Returns `true` when a detent pulse should fire at `timestamp` (monotonic seconds, e.g. `CACurrentMediaTime()`).
  public mutating func shouldFire(at timestamp: TimeInterval) -> Bool {
    guard let lastFired else {
      self.lastFired = timestamp
      return true
    }
    if timestamp < lastFired || timestamp - lastFired >= interval - 1e-9 {
      self.lastFired = timestamp
      return true
    }
    return false
  }

  /// Clears cooldown state when a gesture ends or cancels so the next gesture's first tick fires immediately.
  public mutating func reset() {
    lastFired = nil
  }
}
