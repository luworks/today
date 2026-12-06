#if os(iOS)
  import One
  import TodayCore
  import TodayData
  import TodayDesignSystem
  import SwiftUI

  struct AskQuickPanel: View {
    @Binding var draft: AskQuickDraft
    let runtime: PlannerRuntime
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
            displayedComponents: draft.kind == .alarm
              ? [.hourAndMinute]
              : (draft.kind == .event && draft.isAllDay ? [.date] : [.date, .hourAndMinute])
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
      let currentNow = now
      let titleText = title(now: currentNow)
      let detailText = detail(now: currentNow)
      return Button {
        withAnimation(reduceMotion ? nil : .snappy) { picking.toggle() }
      } label: {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          Text(titleText).font(.headline.monospacedDigit())
          Text(detailText).font(.subheadline).opacity(0.8)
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
      .accessibilityLabel("\(titleText), \(detailText)")
      .accessibilityHint("Shows a date and time picker.")
      .accessibilityIdentifier("ask-quick-when")
    }

    private var grid: some View {
      QuickTimeGrid(
        date: draft.when, now: now, calendar: calendar,
        selectedDayPresets: draft.kind != .alarm,
        presets: draft.kind == .alarm ? AskQuickDraft.alarmPresets : nil,
        nudges: draft.kind == .alarm ? AskQuickDraft.alarmNudges : QuickTime.nudges
      ) { date in
        withAnimation(reduceMotion ? nil : .snappy) {
          draft.set(date, now: now, calendar: calendar, clearAllDay: true)
        }
      }
    }

    private var lengths: some View {
      Picker("Length", selection: lengthSelection) {
        ForEach(AskQuickDraft.lengthChoices(including: draft.durationMinutes), id: \.self) {
          minutes in
          Text(AskQuickDraft.lengthLabel(minutes)).tag(minutes)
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

    private func clock(_ date: Date) -> String {
      AskQuickFormatCache.clock(date, locale: runtime.locale, calendar: calendar)
    }

    private func day(_ date: Date) -> String {
      AskQuickFormatCache.day(date, locale: runtime.locale, calendar: calendar)
    }

    private func title(now: Date) -> String {
      switch draft.kind {
      case .reminder:
        return "\(day(draft.when)) at \(clock(draft.when))"
      case .event:
        guard !draft.isAllDay else { return "\(day(draft.when)) · All-day" }
        let end = draft.when.addingTimeInterval(TimeInterval(draft.durationMinutes * 60))
        return "\(day(draft.when)) · \(clock(draft.when))–\(clock(end))"
      case .alarm:
        let today = calendar.isDate(draft.when, inSameDayAs: now)
        return "\(clock(draft.when)) \(today ? "today" : "tomorrow")"
      }
    }

    private func detail(now: Date) -> String {
      switch draft.kind {
      case .event:
        draft.isAllDay ? "" : AskQuickDraft.lengthLabel(draft.durationMinutes)
      case .reminder, .alarm:
        QuickTime.relative(draft.when, now: now)
      }
    }
  }

  @MainActor
  private enum AskQuickFormatCache {
    private struct Key: Hashable {
      let localeID: String
      let calendarID: Calendar.Identifier
      let timeZoneID: String
    }

    private static var cachedKey: Key?
    private static var cachedClockStyle: Date.FormatStyle?
    private static var cachedDayStyle: Date.FormatStyle?

    private static func styles(locale: Locale, calendar: Calendar) -> (
      clock: Date.FormatStyle, day: Date.FormatStyle
    ) {
      let key = Key(
        localeID: locale.identifier, calendarID: calendar.identifier,
        timeZoneID: calendar.timeZone.identifier)
      if key == cachedKey, let clock = cachedClockStyle, let day = cachedDayStyle {
        return (clock, day)
      }
      var clock = Date.FormatStyle(date: .omitted, time: .shortened)
      clock.locale = locale
      clock.calendar = calendar
      clock.timeZone = calendar.timeZone
      var day = Date.FormatStyle.dateTime.weekday(.abbreviated).month(.abbreviated).day()
      day.locale = locale
      day.calendar = calendar
      day.timeZone = calendar.timeZone
      cachedKey = key
      cachedClockStyle = clock
      cachedDayStyle = day
      return (clock, day)
    }

    static func clock(_ date: Date, locale: Locale, calendar: Calendar) -> String {
      date.formatted(styles(locale: locale, calendar: calendar).clock)
    }

    static func day(_ date: Date, locale: Locale, calendar: Calendar) -> String {
      date.formatted(styles(locale: locale, calendar: calendar).day)
    }
  }

  extension AskView {
    func sendQuick(_ quick: AskQuickDraft, typed: String) {
      let sentAt = now()
      var capture = quick.capture(typed, now: sentAt, calendar: runtime.calendar)
      if let quickList, capture.kind == .task, !capture.ringsAsAlarm, capture.listName == nil {
        capture.listName = quickList
      }
      composer.quick = nil
      followsTail = true
      composer.draft = ""
      captureTask?.cancel()
      thinking = false
      let shown = typed.isEmpty ? quick.kind.request(alarmLabel(capture)) : typed
      messages.append(ChatMessage(role: .user, text: shown, timestamp: sentAt))
      turnStart = sentAt
      openSystemEvent = false
      recordTurn("capture", quick.kind.request(typed))
      clearPreviews()
      show([capture], chinese: AgentReply.isChinese(typed), save: false)
      recordFastLaneReceipt(typed: shown, save: true)
    }

    private func alarmLabel(_ capture: Capture) -> String {
      guard let hour = capture.hour else { return "" }
      return String(format: "%02d:%02d", hour, capture.minute)
    }
  }
#endif
