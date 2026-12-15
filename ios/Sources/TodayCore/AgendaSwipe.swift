import CoreGraphics

package enum AgendaSwipe {
  package static func opensDrawer(dx: CGFloat, dy: CGFloat) -> Bool {
    dx > abs(dy)
  }

  /// A short flick can open the drawer, but reversing before release cancels it.
  package static func shouldOpen(distance: CGFloat, projected: CGFloat) -> Bool {
    distance >= 16 && projected >= 60
  }
}
