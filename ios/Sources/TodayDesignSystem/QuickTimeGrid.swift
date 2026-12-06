#if os(iOS)
  import SwiftUI
  import TodayCore

  public struct QuickTimeGrid: View {
    let date: Date?
    let now: Date
    let calendar: Calendar
    let selectedDayPresets: Bool
    let fixedPresets: [(hour: Int, minute: Int)]?
    let nudges: [Int]
    let set: (Date) -> Void

    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage(Preferences.quickPresetsKey) private var quickPresets = Preferences.quickPresets
    @State private var selectionTicks = 0

    public init(
      date: Date?, now: Date, calendar: Calendar, selectedDayPresets: Bool = false,
      presets: [(hour: Int, minute: Int)]? = nil, nudges: [Int] = QuickTime.nudges,
      set: @escaping (Date) -> Void
    ) {
      self.date = date
      self.now = now
      self.calendar = calendar
      self.selectedDayPresets = selectedDayPresets
      self.fixedPresets = presets
      self.nudges = nudges
      self.set = set
    }

    public var body: some View {
      LazyVGrid(
        columns: Array(
          repeating: GridItem(.flexible(), spacing: 0),
          count: typeSize.isAccessibilitySize ? 2 : 4), spacing: 0
      ) {
        ForEach(
          Array((fixedPresets ?? QuickTime.presets(stored: quickPresets)).enumerated()),
          id: \.offset
        ) { _, preset in
          cell(String(format: "%02d:%02d", preset.hour, preset.minute)) {
            pick(
              selectedDayPresets
                ? QuickTime.presetOnSelectedDay(
                  hour: preset.hour, minute: preset.minute, on: date ?? now, calendar: calendar)
                : QuickTime.preset(
                  hour: preset.hour, minute: preset.minute, on: date ?? now, now: now,
                  calendar: calendar))
          }
        }
        ForEach(nudges + nudges.map { -$0 }, id: \.self) { minutes in
          cell(QuickTime.nudgeLabel(minutes)) {
            pick(
              QuickTime.nudge(
                date ?? QuickTime.start(now: now, calendar: calendar),
                minutes: minutes, calendar: calendar))
          }
        }
      }
      .sensoryFeedback(InteractionFeedback.selection, trigger: selectionTicks)
    }

    private func pick(_ next: Date) {
      if next != date { selectionTicks += 1 }
      set(next)
    }

    private func cell(_ title: String, action: @escaping () -> Void) -> some View {
      Button(action: action) {
        Text(title)
          .font(.body.monospacedDigit())
          .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
          .minimumScaleFactor(typeSize.isAccessibilitySize ? 1 : 0.7)
          .padding(.horizontal, 3)
          .frame(maxWidth: .infinity, minHeight: 46)
          .background(Color(.secondarySystemGroupedBackground))
          .overlay(alignment: .bottom) { Rectangle().fill(Color(.separator)).frame(height: 0.5) }
          .overlay(alignment: .trailing) { Rectangle().fill(Color(.separator)).frame(width: 0.5) }
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .tint(.primary)
    }
  }
#endif
