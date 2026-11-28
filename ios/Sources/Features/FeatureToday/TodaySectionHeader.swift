#if os(iOS)
  import SwiftUI
  import TodayDesignSystem

  struct TodaySectionHeader: View {
    let title: String
    let count: Int
    let isOpen: Bool
    let identifier: String
    let toggle: () -> Void

    var body: some View {
      Button(action: toggle) {
        HStack(spacing: 10) {
          Text("\(title) (\(count))").font(AgendaRowStyle.disclosure)
          Rectangle().fill(.quaternary).frame(height: 1)
          Image(systemName: isOpen ? "chevron.up" : "chevron.down")
            .font(.footnote)
            .frame(width: 20)
        }
        .foregroundStyle(.secondary)
        .frame(minHeight: 30)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel("\(title), \(count)")
      .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
      .accessibilityAddTraits(.isHeader)
      .accessibilityIdentifier(identifier)
      .listRowSeparator(.hidden)
      .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12))
      .listRowBackground(Color.clear)
    }
  }
#endif
