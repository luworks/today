#if os(iOS)
  import One
  import TodayCore
  import TodayDesignSystem
  import SwiftUI

  struct AskQuickPanel: View {
    @Binding var draft: AskQuickDraft
    let runtime: PlannerRuntime
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.verticalSizeClass) private var sizeClass
    @State private var picking = false

    private var now: Date { runtime.now() }
    private var calendar: Calendar { runtime.calendar }

    var body: some View {
      VStack(spacing: 0) {
        bar
        if picking {
          DatePicker(
            "When",
            selection: Binding(
              get: { draft.when }, set: { draft.set($0, now: now, calendar: calendar) }),
            displayedComponents: draft.kind == .alarm ? [.hourAndMinute] : [.date, .hourAndMinute]
          )
          .datePickerStyle(.compact)
          .padding(.horizontal, 12)
          .padding(.vertical, 4)
          .background(Color(.secondarySystemGroupedBackground))
          .accessibilityIdentifier("ask-quick-picker")
        }
        grid
        if draft.kind == .event { lengths }
        if draft.kind == .alarm { repeats }
      }
      .background(Color(.secondarySystemGroupedBackground))
      .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
      .overlay {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
          .strokeBorder(Color(.separator).opacity(0.45), lineWidth: 0.5)
          .allowsHitTesting(false)
      }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("ask-quick-panel")
    }

    private var bar: some View {
      Button {
        withAnimation(.snappy) { picking.toggle() }
      } label: {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          Text(title).font(.headline.monospacedDigit())
          Text(detail).font(.subheadline).opacity(0.8)
          Spacer(minLength: 0)
        }
        .foregroundStyle(Color.white)
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .background(
          colorScheme == .dark
            ? Color(red: 0.58, green: 0.16, blue: 0.16) : Color(red: 0.53, green: 0.09, blue: 0.09))
      }
      .buttonStyle(.plain)
      .accessibilityLabel("\(title), \(detail)")
      .accessibilityHint("Shows a date and time picker.")
      .accessibilityIdentifier("ask-quick-when")
    }

    private var grid: some View {
      QuickTimeGrid(
        date: draft.when, now: now, calendar: calendar,
        selectedDayPresets: draft.kind != .alarm,
        presets: draft.kind == .alarm ? AskQuickDraft.alarmPresets : nil,
        nudges: draft.kind == .alarm ? AskQuickDraft.alarmNudges : QuickTime.nudges,
        rowHeight: sizeClass == .compact ? 32 : 40
      ) { date in
        withAnimation(.snappy) { draft.set(date, now: now, calendar: calendar) }
      }
    }

    private var lengths: some View {
      Picker("Length", selection: lengthSelection) {
        ForEach(AskQuickDraft.eventLengths, id: \.self) { minutes in
          Text(minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h").tag(minutes)
        }
        Text("All-day").tag(0)
      }
      .pickerStyle(.segmented)
      .padding(8)
      .accessibilityIdentifier("ask-quick-length")
    }

    private var lengthSelection: Binding<Int> {
      Binding(
        get: { draft.isAllDay ? 0 : draft.durationMinutes },
        set: { value in
          draft.isAllDay = value == 0
          if value > 0 { draft.durationMinutes = value }
        })
    }

    private var repeats: some View {
      Picker("Repeat", selection: $draft.alarmRepeat) {
        Text("Once").tag(RepeatRule?.none)
        Text("Weekdays").tag(RepeatRule?.some(.weekdays))
        Text("Daily").tag(RepeatRule?.some(.daily))
      }
      .pickerStyle(.segmented)
      .padding(8)
      .accessibilityIdentifier("ask-quick-repeat")
    }

    private func format(_ date: Date, _ style: Date.FormatStyle) -> String {
      var f = style
      f.locale = runtime.locale
      f.calendar = calendar
      f.timeZone = calendar.timeZone
      return date.formatted(f)
    }

    private var time: Date.FormatStyle { .dateTime.hour(.twoDigits(amPM: .omitted)).minute() }
    private var day: Date.FormatStyle { .dateTime.weekday(.abbreviated).month(.abbreviated).day() }

    private var title: String {
      switch draft.kind {
      case .reminder:
        return "\(format(draft.when, day)) at \(format(draft.when, time))"
      case .event:
        guard !draft.isAllDay else { return "\(format(draft.when, day)) · All-day" }
        let end = draft.when.addingTimeInterval(TimeInterval(draft.durationMinutes * 60))
        return "\(format(draft.when, day)) · \(format(draft.when, time))–\(format(end, time))"
      case .alarm:
        let today = calendar.isDate(draft.when, inSameDayAs: now)
        return "\(format(draft.when, time)) \(today ? "today" : "tomorrow")"
      }
    }

    private var detail: String {
      switch draft.kind {
      case .event:
        if draft.isAllDay { return "" }
        let m = draft.durationMinutes
        return m < 60 ? "\(m) min" : (m % 60 == 0 ? "\(m / 60) h" : "\(m / 60) h \(m % 60) min")
      case .reminder, .alarm:
        return QuickTime.relative(draft.when, now: now)
      }
    }
  }
#endif

#if os(iOS)
  extension AskView {
    func sendQuick(_ quick: AskQuickDraft, typed: String) {
      let sentAt = now()
      var capture = quick.capture(typed, now: sentAt, calendar: runtime.calendar)
      if let quickList, capture.kind == .task, !capture.ringsAsAlarm, capture.listName == nil {
        capture.listName = quickList
      }
      self.quick = nil
      followsTail = true
      draft = ""
      captureTask?.cancel()
      thinking = false
      let shown = typed.isEmpty ? quick.kind.request(alarmLabel(capture)) : typed
      messages.append(ChatMessage(role: .user, text: shown, timestamp: sentAt))
      turnStart = sentAt
      openSystemEvent = false
      recordTurn("capture", quick.kind.request(typed))
      clearPreviews()
      show([capture], chinese: AgentReply.isChinese(typed))
      recordFastLaneReceipt(typed: shown)
    }

    private func alarmLabel(_ capture: Capture) -> String {
      guard let when = capture.clockTime(calendar: runtime.calendar) else { return "" }
      var style = Date.FormatStyle.dateTime.hour().minute()
      style.locale = runtime.locale
      style.calendar = runtime.calendar
      style.timeZone = runtime.calendar.timeZone
      return when.formatted(style)
    }
  }
#endif
