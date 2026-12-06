#if os(iOS)
  import SwiftUI
  import TodayCore
  import TodayDesignSystem
  import TodayPlatform

  /// A presentation facade over the assembly-owned Health model. No separate values or query cache.
  @MainActor
  @Observable
  public final class HealthLineModel {
    private let model: HealthModel

    public init(model: HealthModel) { self.model = model }

    package var line: String? { model.currentSummaryLine() }

    package func load(force: Bool = true) async { await model.loadSummary(force: force) }
  }

  private struct SummaryLoadTrigger: Equatable {
    let enabled: Bool
    let isToday: Bool
    let active: Bool
    let foregroundTick: Int
  }

  package struct TodayHealthSummary: View {
    @Environment(HealthLineModel.self) private var health
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(SettingsKey.healthSummary) private var enabled = true
    @State private var foregroundTick = 0
    @State private var lastHandledForegroundTick = 0
    let isToday: Bool

    package init(isToday: Bool) { self.isToday = isToday }

    package var body: some View {
      Group {
        if enabled, isToday, let line = health.line {
          TodayHealthLine(line: line)
        }
      }
      .onChange(of: scenePhase) { oldPhase, newPhase in
        if oldPhase != .active, newPhase == .active {
          foregroundTick += 1
        }
      }
      .task(
        id: SummaryLoadTrigger(
          enabled: enabled, isToday: isToday, active: scenePhase == .active,
          foregroundTick: foregroundTick)
      ) {
        guard enabled, isToday, scenePhase == .active else { return }
        let isForegroundRefresh = foregroundTick != lastHandledForegroundTick
        lastHandledForegroundTick = foregroundTick
        await health.load(force: isForegroundRefresh)
      }
    }
  }

  /// One quiet line at the top of Today (today only): "6,240 steps · slept 7 hr 12 min". Tap opens the Health sheet (the
  /// compact list of the metrics you chose). Read-only. Off with Settings → Today → Health summary.
  private struct TodayHealthLine: View {
    let line: String
    @State private var showsDetail = false

    var body: some View {
      Button {
        PerformanceTrace.shared.beginPage("health")
        showsDetail = true
      } label: {
        HStack(spacing: 6) {
          Image(systemName: "heart.fill").font(.caption2).foregroundStyle(HealthStyle.accent)
          Text(line).font(.footnote).foregroundStyle(.secondary).monospacedDigit()
          Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(
            .tertiary)
        }
        .frame(minHeight: ButtonConfiguration.minimumHitSize)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(line)
      .accessibilityAddTraits(.isButton)
      .accessibilityHint("Shows your Health metrics")
      .accessibilityIdentifier("health.summary")
      .sheet(isPresented: $showsDetail) { HealthDetailSheet() }
    }
  }

  /// The Health list in a sheet, with Done.
  package struct HealthDetailSheet: View {
    package init() {}
    @Environment(HealthModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    package var body: some View {
      NavigationStack {
        HealthView(model: model)
          .navigationTitle("Health")
          .navigationBarTitleDisplayMode(.inline)
          .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
      }
      .presentationDragIndicator(.visible)
    }
  }

  /// Settings → Today: "Health metrics" opens the same sheet, so the choice is reachable even on days the Today line has
  /// nothing to say (or when every metric is hidden).
  package struct HealthMetricsLink: View {
    package init() {}
    @State private var showsSheet = false

    package var body: some View {
      Button {
        PerformanceTrace.shared.beginPage("health")
        showsSheet = true
      } label: {
        HStack {
          Text("Health metrics").foregroundStyle(.primary)
          Spacer()
          Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(
            .tertiary)
        }
      }
      .accessibilityIdentifier("settings.healthMetrics")
      .sheet(isPresented: $showsSheet) { HealthDetailSheet() }
    }
  }

#endif
