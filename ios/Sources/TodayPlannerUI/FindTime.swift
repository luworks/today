#if os(iOS)
  import One
  import SwiftUI
  import TodayCore

  private struct FindTimeKey: EnvironmentKey {
    static var defaultValue: (@MainActor (OneTask?) -> Void)? { nil }
  }

  extension EnvironmentValues {
    package var findTime: (@MainActor (OneTask?) -> Void)? {
      get { self[FindTimeKey.self] }
      set { self[FindTimeKey.self] = newValue }
    }
  }

  struct FindTimeButton: View {
    let task: OneTask
    @Environment(\.findTime) private var findTime

    var body: some View {
      if let findTime, !task.isDone, task.repeatRule == nil {
        Button {
          findTime(task)
        } label: {
          Label("Find Time", systemImage: "calendar.badge.clock")
        }
      }
    }
  }

  extension OneTask {
    @MainActor package func timeEstimate(calendar: Calendar) -> GapFit.Reminder {
      GapFit.Reminder(
        minutes: durationMinutes, due: due,
        dueHasTime: plannerDueHasTime(self, calendar: calendar),
        repeats: repeatRule != nil, flagged: flagged)
    }
  }
#endif
