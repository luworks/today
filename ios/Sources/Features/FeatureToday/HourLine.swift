#if os(iOS)
  import One
  import SwiftData
  import SwiftUI
  import TodayCore
  import TodayDesignSystem
  import TodayPlannerUI

  /// The leading number describes continuous time including active work. The second line is a disposable choice.
  struct HourLine: View {
    let items: DayItems
    let now: Date
    let calendar: Calendar
    let connected: Bool
    let open: () -> Void
    @Environment(PlannerPresentation.self) private var presentation
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
      if let range = calendar.dateInterval(of: .day, for: now) {
        let hour = HourOutlook(
          now: now, dayEnd: range.end,
          busy: items.work?.includingWork(in: items.busy) ?? items.busy)
        let detail = direction(hour, range: range)
        Button(action: open) {
          let layout =
            typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 12))
          layout {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
              Text(hour.minutes == 0 ? "<1" : String(hour.minutes))
                .font(.system(.largeTitle, design: .rounded, weight: .bold))
                .monospacedDigit()
              Text("min").font(.caption.weight(.semibold))
            }
            .fixedSize()
            VStack(alignment: .leading, spacing: 3) {
              Text(detail.title).font(.subheadline.weight(.semibold))
              Text(detail.hint).font(.footnote).foregroundStyle(.secondary)
            }
            .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
            .frame(maxWidth: .infinity, alignment: .leading)
            if !typeSize.isAccessibilitySize {
              Image(
                systemName: detail.unplaced > 0
                  ? "exclamationmark.circle" : "arrow.up.right.circle.fill"
              )
              .font(.title2).symbolRenderingMode(.hierarchical).foregroundStyle(.tint)
              .accessibilityHidden(true)
            }
          }
          .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
        .listRowSeparator(.hidden)
        .accessibilityLabel(
          "\(hour.minutes == 0 ? "Less than one" : String(hour.minutes)) minutes. \(detail.title). \(detail.hint)"
            + (detail.unplaced > 0 ? ". \(detail.unplaced) without a slot" : "")
        )
        .accessibilityHint(
          items.earlyTomorrow.isEmpty
            ? "Find time and try a different start without changing deadlines."
            : "An estimate needs time before tomorrow’s 8 AM planning window. Review the next seven days."
        )
        .accessibilityIdentifier("today.hour")
      }
    }

    private func clock(_ date: Date) -> String {
      date.plannerFormatted(date: .omitted, time: .shortened, runtime: presentation.runtime)
    }

    private func meeting(at date: Date) -> String? {
      for item in items.timeline where item.start == date {
        switch item {
        case .event(let event, _) where event.blocksTime: return event.title
        case .external(let event) where event.blocksTime: return event.title
        default: continue
        }
      }
      return nil
    }

    private func direction(_ hour: HourOutlook, range: DateInterval) -> (
      title: String, hint: String, unplaced: Int
    ) {
      let title: String
      let boundary = clock(hour.boundary)
      if let timerEnd = items.work?.occupied?.end, timerEnd == hour.boundary {
        title = "Work timer until " + boundary
      } else if hour.isBusy {
        title = hour.boundary == range.end ? "Busy through midnight" : "Busy until " + boundary
      } else if hour.nextMeeting == hour.boundary {
        title = meeting(at: hour.boundary).map { boundary + " · " + $0 } ?? "Open until " + boundary
      } else {
        title = hour.boundary == range.end ? "Open until midnight" : "Next hour open"
      }

      let timed = items.timeline.compactMap { item -> OneTask? in
        guard case .due(let task) = item, !task.isDone else { return nil }
        return task
      }
      let due = (items.anytime + timed + items.earlyTomorrow).filter {
        $0.repeatRule == nil && items.work?.running.contains($0.persistentModelID) != true
      }
      .sorted { $0.createdAt < $1.createdAt }
      let plan = TimePreview(
        reminders: due.map { $0.timeEstimate(calendar: calendar) }, gaps: items.openings,
        range: range, now: now, calendar: calendar, scope: .openList)
      let hint: String
      if let conflict = items.work?.conflict(in: items.busy) {
        hint =
          conflict <= now
          ? "Work timer overlaps an event" : "Work timer runs past " + clock(conflict)
      } else if let next = plan.pressingStart(at: now), let latest = plan.startBy[next.index] {
        let task = due[next.index]
        let tomorrow = (task.due ?? .distantPast) >= range.end ? " · Due tomorrow" : ""
        let start = latest == next.interval.start ? "Start at " : "Last start "
        hint = start + clock(latest) + " · " + task.title + tomorrow
      } else if let issue = plan.unplaced.first(where: { $0.reason == .competingWork })
        ?? plan.unplaced.first
      {
        let reason = issue.reason == .competingWork ? "Competes for time" : "No slot left"
        if let deadline = due[issue.index].due, deadline >= range.end {
          hint = "Due tomorrow " + clock(deadline) + " · " + due[issue.index].title
        } else {
          hint = reason + " · " + due[issue.index].title
        }
      } else if let slot = plan.slots.first, let deadline = due[slot.index].due,
        deadline >= range.end
      {
        hint = "Start today · " + due[slot.index].title + " due " + clock(deadline) + " tomorrow"
      } else if let slot = plan.slots.first {
        let starts: String
        if slot.interval.start.timeIntervalSince(now) >= 60 || hour.isBusy {
          starts = "Fits at " + clock(slot.interval.start)
        } else {
          starts = "Fits now"
        }
        hint = starts + " · " + due[slot.index].title
      } else if let next = hour.nextMeeting, next != hour.boundary, let name = meeting(at: next) {
        hint = clock(next) + " · " + name
      } else if !plan.unknown.isEmpty {
        hint = "\(plan.unknown.count) due today · Add estimates"
      } else if let gap = items.openings.first, hour.isBusy {
        hint = DurationLabel.text(minutes: Int(gap.duration / 60)) + " open at " + clock(gap.start)
      } else {
        hint = "Find time for your reminders"
      }
      return (connected ? title : "Local · " + title, hint, plan.unplaced.count)
    }
  }
#endif
