#if os(iOS)
  import One
  import TodayPlannerUI
  import TodayCore
  import TodayShared
  import TodayData
  import TodayPlatform
  import TodayDesignSystem
  import FeatureHealth
  import SwiftUI

  /// One timer as a line: icon, name and length, and the time left counting down on its own
  /// (the countdown reads the session clock on each timeline tick). Used by the Today tab.
  /// The Timer tab has its own screen (TimerSection.swift). Logic: TimerList.swift.
  struct TimerLine: View {
    @Environment(PlannerPresentation.self) private var presentation
    let timer: RunningTimer
    let isRinging: Bool
    var workTitle: String? = nil
    var resuming: WorkReturn? = nil

    package var body: some View {
      if let resuming, timer.isPaused, !isRinging {
        // Revisit the hint on the actual cutoff even when it falls between minute ticks.
        TimelineView(
          .explicit(
            [
              presentation.now, resuming.latest.addingTimeInterval(-3600),
              resuming.latest.addingTimeInterval(0.01), resuming.boundary,
            ].sorted())
        ) { _ in
          line(hint: returnHint(resuming, now: presentation.now))
        }
      } else {
        line(hint: nil)
      }
    }

    private func returnHint(_ value: WorkReturn, now: Date) -> String? {
      func clock(_ time: Date) -> String {
        time.plannerFormatted(date: .omitted, time: .shortened, runtime: presentation.runtime)
      }
      if value.latest >= now {
        return value.latest.timeIntervalSince(now) <= 3600
          ? "Resume by " + clock(value.latest) : nil
      }
      switch value.limit {
      case .event:
        return value.boundary <= now
          ? "Event in progress" : "Overlaps " + clock(value.boundary) + " event"
      case .deadline:
        return value.boundary <= now
          ? "Deadline passed" : "Past " + clock(value.boundary) + " deadline"
      case .midnight: return "Runs past midnight"
      case .otherWork: return "Work timer running"
      }
    }

    private func line(hint: String?) -> some View {
      HStack(spacing: 10) {
        Image(systemName: isRinging ? "bell.fill" : (timer.isPaused ? "pause.circle" : "timer"))
          .foregroundStyle(Color.orange)
          .frame(width: 20)
        VStack(alignment: .leading, spacing: 0) {
          Text(workTitle ?? TimerList.title(timer)).lineLimit(1)
          Text(hint ?? subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(
            hint == nil ? 1 : 2)
        }
        Spacer(minLength: 8)
        countdown
          .font(.title3.monospacedDigit())
          .foregroundStyle(timer.isPaused ? Color.secondary : Color.orange)
          .multilineTextAlignment(.trailing)
          .frame(maxWidth: 110, alignment: .trailing)
      }
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(
        (workTitle.map { $0 + ". " } ?? "")
          + TimerList.spoken(timer, ringing: isRinging, now: presentation.now)
          + (hint.map { ". " + $0 } ?? ""))
    }

    private var subtitle: String {
      if isRinging { return "Time's up" }
      let total = TimerList.totalText(timer.total)
      return timer.isPaused ? "Paused · \(total)" : total
    }

    @ViewBuilder private var countdown: some View {
      if isRinging {
        Text("0:00")
      } else if timer.isPaused {
        Text(TimerList.clock(timer.remaining(now: presentation.now)))
      } else if timer.endsAt != nil {
        TimelineView(.periodic(from: presentation.now, by: 1)) { _ in
          Text(TimerList.clock(timer.remaining(now: presentation.now)))
        }
      } else {
        Text("0:00")
      }
    }
  }

  /// The running timers at the top of the Today tab: up to two quiet rows with the time left, then "+N more".
  /// Tap opens the Timer tab; swipe right to left (or long-press) for Pause/Resume and Stop. Nothing when no timer runs.
  package struct TodayTimerRows: View {
    @Environment(PlannerPresentation.self) private var presentation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let controller: any TimerService
    var open: () -> Void
    private let work: (RunningTimer) -> (title: String, resuming: WorkReturn?, open: () -> Void)?
    @State private var actionTicks = 0
    @Environment(UndoToast.self) private var toast: UndoToast?

    private func toggle(_ timer: RunningTimer) {
      guard let current = controller.timers.first(where: { $0.id == timer.id }),
        !controller.ringing.contains(timer.id), current.isPaused == timer.isPaused
      else { return }
      if timer.isPaused { controller.resume(timer.id) } else { controller.pause(timer.id) }
      if controller.timers.contains(where: { $0.id == timer.id && $0.isPaused != timer.isPaused }) {
        actionTicks += 1
      } else {
        toast?.showNotice(controller.message ?? "Couldn’t change the timer.")
      }
    }

    package init(
      controller: any TimerService, open: @escaping () -> Void,
      work: @escaping (RunningTimer) -> (title: String, resuming: WorkReturn?, open: () -> Void)? =
        { _ in nil }
    ) {
      self.work = work
      self.controller = controller
      self.open = open
    }

    package var body: some View {
      let split = TimerList.rows(
        controller.timers, ringing: controller.ringing, now: presentation.now)
      ForEach(split.shown) { timer in
        let ringing = controller.ringing.contains(timer.id)
        let reminder = work(timer)
        HStack(spacing: 4) {
          Button(action: open) {
            TimerLine(
              timer: timer, isRinging: ringing, workTitle: reminder?.title,
              resuming: reminder?.resuming
            )
            .frame(minHeight: 44)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityHint("Opens the Timer tab")
          .accessibilityIdentifier("todayTimerRow")
          if reminder != nil && !ringing {
            Button {
              toggle(timer)
            } label: {
              Image(systemName: timer.isPaused ? "play.circle.fill" : "pause.circle.fill")
                .font(.title2)
                .foregroundStyle(.orange)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(timer.isPaused ? "Resume work timer" : "Pause work timer")
            .accessibilityIdentifier("today.workTimer.toggle")
          }
        }
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
          RowAction.timerStop {
            actionTicks += 1
            withAnimation(reduceMotion ? nil : .snappy) { controller.cancel(timer.id) }
          }
          if !ringing {
            RowAction.timerPause(timer.isPaused) { toggle(timer) }
          }
        }
        .contextMenu {
          if let reminder {
            Button("Open Reminder", systemImage: "checklist", action: reminder.open)
          }
          if !ringing {
            Button {
              toggle(timer)
            } label: {
              Label(
                timer.isPaused ? "Resume" : "Pause",
                systemImage: timer.isPaused ? "play.fill" : "pause.fill")
            }
          }
          Button(role: .destructive) {
            actionTicks += 1
            withAnimation(reduceMotion ? nil : .snappy) { controller.cancel(timer.id) }
          } label: {
            Label("Stop", systemImage: "stop.fill")
          }
        }
        .sensoryFeedback(InteractionFeedback.settle, trigger: actionTicks)

      }
      if split.more > 0 {
        Button(action: open) {
          Text(TimerList.moreLabel(split.more))
            .font(.subheadline)
            .foregroundStyle(Color.accentColor)
            .frame(
              maxWidth: .infinity, minHeight: ButtonConfiguration.minimumHitSize,
              alignment: .leading
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
        .accessibilityIdentifier("todayTimerMore")
      }
    }
  }

#endif
