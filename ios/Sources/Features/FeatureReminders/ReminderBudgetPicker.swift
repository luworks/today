#if os(iOS)
  import SwiftUI
  import TodayCore
  import TodayDesignSystem

  /// One tap on the Lists page tries a block across every list. The same controls in a list
  /// use just its open reminders. Choosing a new length starts a fresh preview.
  struct ReminderBudgetPicker: View {
    @Environment(PlannerPresentation.self) private var presentation
    let budget: ReminderBudget?
    let choose: (ReminderBudget?) -> Void

    var body: some View {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 8) {
          title
          Spacer(minLength: 0)
          options
        }
        VStack(alignment: .leading, spacing: 0) {
          title
          ScrollView(.horizontal, showsIndicators: false) { options }
        }
      }
      .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 16))
      .listRowSeparator(.hidden)
    }

    private var title: some View {
      Text("I have")
        .font(.subheadline.weight(.semibold))
        .fixedSize()
    }

    private var options: some View {
      HStack(spacing: PillStyle.spacing) {
        ForEach([15, 30, 60], id: \.self) { minutes in
          let selected = budget?.minutes == minutes
          PillButton(
            title: DurationLabel.text(minutes: minutes), isSelected: selected,
            identifier: "reminders.budget.\(minutes)"
          ) {
            choose(
              ReminderBudget(
                minutes: minutes, now: presentation.now, calendar: presentation.calendar))
          }
          .accessibilityHint(selected ? "Restart this preview" : "Preview what fits in this time")
        }
        if budget != nil {
          Button {
            choose(nil)
          } label: {
            Image(systemName: "xmark.circle.fill")
              .font(.title3)
              .foregroundStyle(.secondary)
              .frame(minWidth: 44, minHeight: 44)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel("Close preview")
        }
      }
    }
  }
#endif
