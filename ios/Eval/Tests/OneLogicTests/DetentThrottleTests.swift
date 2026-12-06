import Foundation
import Testing
import TodayCore

@Suite struct DetentThrottleTests {
  @Test func firstDetentFiresImmediately() {
    var throttle = DetentThrottle()
    #expect(throttle.shouldFire(at: 10.0))
  }

  @Test func rapidDetentsWithinCooldownAreCoalesced() {
    var throttle = DetentThrottle(interval: 0.05)
    #expect(throttle.shouldFire(at: 1.000))
    #expect(!throttle.shouldFire(at: 1.016))
    #expect(!throttle.shouldFire(at: 1.032))
    #expect(!throttle.shouldFire(at: 1.049))
    #expect(throttle.shouldFire(at: 1.050))
    #expect(!throttle.shouldFire(at: 1.080))
    #expect(throttle.shouldFire(at: 1.110))
  }

  @Test func resetAllowsNextGestureToFireImmediately() {
    var throttle = DetentThrottle(interval: 0.05)
    #expect(throttle.shouldFire(at: 5.000))
    #expect(!throttle.shouldFire(at: 5.010))
    throttle.reset()
    #expect(throttle.shouldFire(at: 5.015))
  }

  @Test func backwardTimestampStillFiresSafely() {
    var throttle = DetentThrottle(interval: 0.05)
    #expect(throttle.shouldFire(at: 10.0))
    #expect(throttle.shouldFire(at: 2.0))
    #expect(!throttle.shouldFire(at: 2.02))
    #expect(throttle.shouldFire(at: 2.05))
  }
}
