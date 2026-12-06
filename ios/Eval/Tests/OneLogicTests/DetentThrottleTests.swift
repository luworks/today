import Foundation
import Testing
import TodayCore

@Suite struct DetentThrottleTests {
  @Test func firstDetentFiresImmediately() {
    var throttle = DetentThrottle()
    let fired = throttle.shouldFire(at: 10.0)
    #expect(fired)
  }

  @Test func rapidDetentsWithinCooldownAreCoalesced() {
    var throttle = DetentThrottle(interval: 0.05)
    let results = [1.000, 1.016, 1.032, 1.049, 1.050, 1.080, 1.110].map {
      throttle.shouldFire(at: $0)
    }
    #expect(results == [true, false, false, false, true, false, true])
  }

  @Test func resetAllowsNextGestureToFireImmediately() {
    var throttle = DetentThrottle(interval: 0.05)
    let first = throttle.shouldFire(at: 5.000)
    let blocked = throttle.shouldFire(at: 5.010)
    throttle.reset()
    let afterReset = throttle.shouldFire(at: 5.015)
    #expect(first)
    #expect(!blocked)
    #expect(afterReset)
  }

  @Test func backwardTimestampStillFiresSafely() {
    var throttle = DetentThrottle(interval: 0.05)
    let results = [10.0, 2.0, 2.02, 2.05].map { throttle.shouldFire(at: $0) }
    #expect(results == [true, true, false, true])
  }
}
