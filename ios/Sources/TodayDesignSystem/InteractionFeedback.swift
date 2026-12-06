#if os(iOS)
  import SwiftUI
  import TodayCore

  /// Shared haptic vocabulary (`docs/design/interaction-motion-haptics.md`).
  /// One control owns feedback per user action; browsing, scrolling and programmatic syncs stay silent.
  package enum InteractionFeedback {
    package static let selection = SensoryFeedback.selection
    package static let detent = SensoryFeedback.selection
    package static let lift = SensoryFeedback.impact(weight: .light)
    package static let settle = SensoryFeedback.impact(weight: .light)
    package static let arm = SensoryFeedback.impact(
      flexibility: .soft, intensity: PullToAskWelcome.armIntensity)
    package static let welcome = PullToAskWelcome.beats.map {
      SensoryFeedback.impact(flexibility: .soft, intensity: $0.intensity)
    }
    package static let commitSucceeded = SensoryFeedback.success
    package static let commitFailed = SensoryFeedback.error
  }
#endif
