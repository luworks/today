import Testing

@testable import TodayCore

struct AgendaSwipeTests {
  @Test func rightwardDragsAllowDriftButLeaveScrollingAndRowActionsAlone() {
    #expect(AgendaSwipe.opensDrawer(dx: 25, dy: -20))
    #expect(!AgendaSwipe.opensDrawer(dx: 20, dy: 25))
    #expect(!AgendaSwipe.opensDrawer(dx: -25, dy: 0))
    #expect(!AgendaSwipe.opensDrawer(dx: 0, dy: 0))
  }

  @Test func deliberateSwipesAndFlicksOpenButJitterAndReversalsDoNot() {
    #expect(AgendaSwipe.shouldOpen(distance: 76, projected: 76))
    #expect(AgendaSwipe.shouldOpen(distance: 32, projected: 128))
    #expect(!AgendaSwipe.shouldOpen(distance: 10, projected: 98))
    #expect(!AgendaSwipe.shouldOpen(distance: 92, projected: 20))
  }
}
