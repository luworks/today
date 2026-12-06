#if os(iOS)
  import SwiftUI
  import TodayCore

  package typealias PullToAskAction = @MainActor () -> Void

  private struct PullToAskKey: EnvironmentKey {
    static var defaultValue: PullToAskAction? { nil }
  }

  extension EnvironmentValues {
    package var pullToAsk: PullToAskAction? {
      get { self[PullToAskKey.self] }
      set { self[PullToAskKey.self] = newValue }
    }
  }

  extension View {
    package func pullToAsk() -> some View {
      modifier(PullToAskModifier())
    }
  }

  enum PullToAskPalette {
    static let ember = Color.orange
    static let amber = Color.orange.mix(with: .yellow, by: 0.45)
  }

  /// Isolated state for pull-to-ask so starting/ending normal scrolls triggers zero view invalidations
  /// when outside the top overscroll band, and active pulls only re-render the lightweight overlay.
  @MainActor
  @Observable
  private final class PullToAskSession {
    private(set) var pullDistance: CGFloat = 0
    private(set) var isArmed = false
    private(set) var armHaptics = 0
    @ObservationIgnored var isTracking = false
    @ObservationIgnored private var machine = PullToAsk()

    var progress: CGFloat { min(1, pullDistance / PullToAsk.threshold) }
    var glow: CGFloat {
      let p = progress
      return p * p * (3 - 2 * p)
    }
    var orbScale: CGFloat { 0.55 + 0.45 * progress }

    func update(pullDistance: CGFloat, isTracking: Bool, open: PullToAskAction?) {
      self.isTracking = isTracking
      let events = machine.update(pullDistance: pullDistance, isTracking: isTracking)
      if self.pullDistance != machine.pull { self.pullDistance = machine.pull }
      if self.isArmed != machine.isArmed { self.isArmed = machine.isArmed }
      for event in events {
        switch event {
        case .armed: armHaptics += 1
        case .open: open?()
        }
      }
    }
  }

  private struct PullToAskModifier: ViewModifier {
    @Environment(\.pullToAsk) private var action
    @State private var session = PullToAskSession()

    func body(content: Content) -> some View {
      Group {
        if action == nil {
          content
        } else {
          content
            .onScrollPhaseChange { _, phase in
              let tracking = phase == .tracking || phase == .interacting
              if tracking != session.isTracking {
                session.update(
                  pullDistance: session.pullDistance, isTracking: tracking, open: action)
              }
            }
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
              max(0, -(geometry.contentOffset.y + geometry.contentInsets.top))
            } action: { _, overscroll in
              session.update(
                pullDistance: overscroll, isTracking: session.isTracking, open: action)
            }
            .overlay(alignment: .top) {
              PullToAskOverlay(session: session)
            }
        }
      }
    }
  }

  private struct PullToAskOverlay: View {
    let session: PullToAskSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
      Group {
        if session.pullDistance > 0 { indicator }
      }
      .sensoryFeedback(InteractionFeedback.arm, trigger: session.armHaptics)
    }

    private var indicator: some View {
      ZStack(alignment: .top) {
        EllipticalGradient(
          colors: [
            PullToAskPalette.amber.opacity(0.45), PullToAskPalette.ember.opacity(0.12), .clear,
          ],
          center: .top, startRadiusFraction: 0, endRadiusFraction: 0.55
        )
        .frame(height: 180)
        .opacity(Double(session.glow))

        VStack(spacing: 6) {
          orb
          Text(session.isArmed ? "Release, I'm here" : "Pull to ask AI")
            .font(.footnote.weight(.medium))
            .foregroundStyle(session.isArmed ? Color.primary : Color.secondary)
            .contentTransition(.opacity)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: session.isArmed)
        }
        .padding(.top, 10)
        .offset(y: reduceMotion ? 0 : min(20, session.pullDistance * 0.25))
        .opacity(session.pullDistance >= 8 ? Double(session.progress) : 0)
      }
      .allowsHitTesting(false)
      .accessibilityHidden(true)
      .accessibilityIdentifier("pullToAsk.indicator")
    }

    private var orb: some View {
      ZStack {
        Circle()
          .fill(
            RadialGradient(
              colors: [PullToAskPalette.amber.opacity(0.55), .clear],
              center: .center, startRadius: 0, endRadius: 22)
          )
          .frame(width: 44, height: 44)
        Image(systemName: "sparkles")
          .font(.title3.weight(.semibold))
          .foregroundStyle(
            LinearGradient(
              colors: [PullToAskPalette.amber, PullToAskPalette.ember],
              startPoint: .top, endPoint: .bottom)
          )
          .symbolEffect(.breathe, isActive: session.isArmed && !reduceMotion)
      }
      .scaleEffect(reduceMotion ? 1 : session.orbScale)
    }
  }

  package struct PullToAskWelcomeEdge: View {
    private let trigger: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var run: Int?
    @State private var secondBeat = 0

    package init(trigger: Int) { self.trigger = trigger }

    package var body: some View {
      ZStack {
        if let run {
          EdgeSweepRun(turning: !reduceMotion) {
            if self.run == run { self.run = nil }
          }
          .id(run)
        }
      }
      .ignoresSafeArea()
      .allowsHitTesting(false)
      .accessibilityHidden(true)
      .sensoryFeedback(InteractionFeedback.welcome[0], trigger: trigger)
      .sensoryFeedback(InteractionFeedback.welcome[1], trigger: secondBeat)
      .onChange(of: trigger) { _, new in run = new }
      .task(id: trigger) {
        guard trigger > 0 else { return }
        do { try await Task.sleep(for: PullToAskWelcome.beats[1].delay) } catch { return }
        guard !Task.isCancelled else { return }
        secondBeat += 1
      }
    }
  }

  private struct EdgeSweepRun: View {
    let turning: Bool
    let done: () -> Void
    @State private var phase = 0.0

    var body: some View {
      EdgeSweep(phase: phase, turning: turning)
        .onAppear {
          withAnimation(.easeOut(duration: PullToAskWelcome.sweep)) {
            phase = 1
          } completion: {
            done()
          }
        }
    }
  }

  private struct EdgeSweep: View, Animatable {
    var phase: Double
    let turning: Bool

    nonisolated var animatableData: Double {
      get { phase }
      set { phase = newValue }
    }

    var body: some View {
      RoundedRectangle(cornerRadius: 52, style: .continuous)
        .strokeBorder(
          AngularGradient(
            colors: [.clear, PullToAskPalette.amber, PullToAskPalette.ember, .clear, .clear],
            center: .center, angle: .degrees((turning ? phase * 360 : 0) - 90)),
          lineWidth: 5
        )
        .blur(radius: 6)
        .opacity(PullToAskWelcome.edgeOpacity(at: phase))
    }
  }
#endif
