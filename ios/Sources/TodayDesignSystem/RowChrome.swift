#if os(iOS)
  import SwiftUI
  import TodayCore

  /// Today typography and geometry; semantic fonts continue to follow Dynamic Type.
  package enum AgendaRowStyle {
    package static let title = Font.callout
    package static let detail = Font.footnote
    package static let disclosure = Font.footnote
    package static let iconWidth: CGFloat = 26
    package static let titleGap: CGFloat = 4
    package static let timeWidth: CGFloat = 50
    package static let minHeight: CGFloat = ButtonConfiguration.minimumHitSize
    package static let verticalPadding: CGFloat = 2
  }

  /// One vertical rhythm for every Today row. Elsewhere rows keep the 44pt floor.
  package struct AgendaRowFrame: ViewModifier {
    package var enabled: Bool
    package init(enabled: Bool) { self.enabled = enabled }
    @ViewBuilder package func body(content: Content) -> some View {
      if enabled {
        content
          .padding(.vertical, AgendaRowStyle.verticalPadding)
          .frame(minHeight: AgendaRowStyle.minHeight)
      } else {
        content.frame(minHeight: ButtonConfiguration.minimumHitSize)
      }
    }
  }

  /// One title line tall, holding `content` on the title's first line. The invisible glyph
  /// supplies the real baseline; a 44pt target overflows the slot without growing the row.
  package struct AgendaLineSlot: ViewModifier {
    package var width: CGFloat
    package init(width: CGFloat) { self.width = width }
    package func body(content: Content) -> some View {
      Text(" ").font(AgendaRowStyle.title).hidden()
        .frame(width: width)
        .overlay { content }
    }
  }

  /// A 44pt checkbox can extend into the time gutter, where it wins over the time label; never into the title.
  package struct AgendaIconSlot: ViewModifier {
    package var enabled: Bool
    package init(enabled: Bool) { self.enabled = enabled }
    @ViewBuilder package func body(content: Content) -> some View {
      if enabled {
        content
          .modifier(AgendaLineSlot(width: AgendaRowStyle.iconWidth))
          .padding(.trailing, AgendaRowStyle.titleGap)
      } else {
        content
      }
    }
  }

  extension EnvironmentValues {
    /// Set on a row whose time can change: tapping its time label calls this.
    @Entry package var agendaTimeEdit: (@MainActor () -> Void)?
    /// Set on the row being dragged: the time it would land at, shown as an accent pill.
    @Entry package var agendaDragTime: Date?
  }

  /// A subordinate line in the existing agenda time column, shared by events, Now and free time.
  package struct AgendaSecondaryTime: DynamicProperty {
    @Environment(PlannerPresentation.self) private var presentation
    @AppStorage(CalendarTimeZone.enabledKey) private var enabled = false
    @AppStorage(CalendarTimeZone.cityKey) private var storedCity = ""

    package init() {}

    package struct Label {
      let visible: String
      package let spoken: String
    }

    @MainActor package func label(at date: Date) -> Label? {
      guard enabled, let city = CalendarTimeZone.city(stored: storedCity), let zone = city.timeZone,
        let time = CalendarTimeZone.workingTimeLabel(
          at: date, zone: zone, local: presentation.calendar)
      else { return nil }
      let prefix = city.name == "Beijing" ? "BJ" : String(city.name.prefix(2)).uppercased()
      return Label(visible: "\(prefix) \(time)", spoken: "\(city.name) \(time)")
    }

    @MainActor package static func line(_ label: Label) -> some View {
      Text(verbatim: label.visible)
        .font(.system(size: 10).monospacedDigit())
        .foregroundStyle(Color(.secondaryLabel))
        .lineLimit(1)
        .minimumScaleFactor(0.65)
        .frame(width: AgendaRowStyle.timeWidth, alignment: .leading)
        .accessibilityLabel(Text(verbatim: label.spoken))
        .accessibilityIdentifier("today.secondZone.time")
    }
  }

  @MainActor
  private enum TimeColumnFormatter {
    private struct Key: Hashable {
      let locale: String
      let calendar: Calendar.Identifier
      let timeZone: String
    }

    struct Entry {
      let formatter: DateFormatter
      let ref11: String
      let ref23: String
    }

    private static var cache: [Key: Entry] = [:]

    static func entry(locale: Locale, calendar: Calendar) -> Entry {
      let key = Key(
        locale: locale.identifier, calendar: calendar.identifier,
        timeZone: calendar.timeZone.identifier)
      if let cached = cache[key] { return cached }
      let formatter = DateFormatter()
      formatter.locale = locale
      formatter.calendar = calendar
      formatter.timeZone = calendar.timeZone
      formatter.dateStyle = .none
      formatter.timeStyle = .short
      let base = Date(timeIntervalSinceReferenceDate: 0)
      let d11 = calendar.date(bySettingHour: 11, minute: 58, second: 0, of: base) ?? base
      let d23 = calendar.date(bySettingHour: 23, minute: 58, second: 0, of: base) ?? base
      let entry = Entry(
        formatter: formatter,
        ref11: formatter.string(from: d11),
        ref23: formatter.string(from: d23))
      if cache.count >= 8 { cache.removeAll(keepingCapacity: true) }
      cache[key] = entry
      return entry
    }
  }

  package struct TimeColumn: View {
    package init(date: Date, compact: Bool = false, tint: Color? = nil) {
      self.date = date
      self.compact = compact
      self.tint = tint
    }
    package var compact = false
    package let date: Date
    package var tint: Color?
    @Environment(PlannerPresentation.self) private var presentation
    @Environment(\.agendaTimeEdit) private var edit
    @Environment(\.agendaDragTime) private var dragTime
    private var secondaryTime = AgendaSecondaryTime()

    package var body: some View {
      // An overlay, so the 44pt target leaves the row's height alone.
      VStack(alignment: .leading, spacing: 0) {
        column
        if compact, let remote = secondaryTime.label(at: dragTime ?? date) {
          AgendaSecondaryTime.line(remote)
        }
      }
      .overlay(alignment: .leading) {
        if compact, let edit {
          Button(action: edit) {
            Color.clear
              .frame(
                width: AgendaRowStyle.timeWidth,
                height: ButtonConfiguration.minimumHitSize
              )
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityHidden(true)
        }
      }
    }

    private var column: some View {
      let entry = TimeColumnFormatter.entry(
        locale: presentation.locale, calendar: presentation.calendar)
      return ZStack(alignment: .leading) {
        if compact {
          // Reserve the same two-digit hour and AM/PM width in every Today row.
          // Hidden references size the localized column without truncating large text.
          Text(verbatim: entry.ref11).hidden()
          Text(verbatim: entry.ref23).hidden()
        }
        if let dragTime {
          Text(verbatim: entry.formatter.string(from: dragTime))
            .foregroundStyle(.white)
            .contentTransition(.numericText())
            .background(
              Capsule().fill(Color.accentColor).padding(.horizontal, -5).padding(.vertical, -2))
        } else {
          Text(verbatim: entry.formatter.string(from: date))
        }
      }
      .font(AgendaRowStyle.detail.monospacedDigit())
      .foregroundStyle(tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.secondary))
      .lineLimit(1)
      .fixedSize()
      .frame(minWidth: compact ? AgendaRowStyle.timeWidth : 58, alignment: .leading)
    }
  }

  /// Places a title and detail side-by-side when both fit on one line, or stacked vertically.
  /// Unlike `ViewThatFits`, this keeps a single child view tree.
  private struct TitleDetailFitLayout: Layout {
    let horizontalSpacing: CGFloat
    let verticalSpacing: CGFloat

    struct Cache {
      var ideal0: ViewDimensions?
      var ideal1: ViewDimensions?
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
      cache.ideal0 = nil
      cache.ideal1 = nil
    }

    private func idealDimensions(subviews: Subviews, cache: inout Cache) -> (
      ViewDimensions, ViewDimensions
    ) {
      let d0 = cache.ideal0 ?? subviews[0].dimensions(in: .unspecified)
      let d1 = cache.ideal1 ?? subviews[1].dimensions(in: .unspecified)
      cache.ideal0 = d0
      cache.ideal1 = d1
      return (d0, d1)
    }

    private func fitsHorizontally(
      proposedWidth: CGFloat?, d0: ViewDimensions, d1: ViewDimensions
    ) -> Bool {
      guard let proposedWidth else { return true }
      return d0.width + horizontalSpacing + d1.width <= proposedWidth
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize
    {
      guard !subviews.isEmpty else { return .zero }
      guard subviews.count >= 2 else { return subviews[0].sizeThatFits(proposal) }
      let (d0, d1) = idealDimensions(subviews: subviews, cache: &cache)
      if fitsHorizontally(proposedWidth: proposal.width, d0: d0, d1: d1) {
        let baseline = max(d0[.firstTextBaseline], d1[.firstTextBaseline])
        let y0 = baseline - d0[.firstTextBaseline]
        let y1 = baseline - d1[.firstTextBaseline]
        return CGSize(
          width: d0.width + horizontalSpacing + d1.width,
          height: max(y0 + d0.height, y1 + d1.height))
      }
      let childProposal = ProposedViewSize(width: proposal.width, height: nil)
      let s0 = subviews[0].sizeThatFits(childProposal)
      let s1 = subviews[1].sizeThatFits(childProposal)
      return CGSize(width: max(s0.width, s1.width), height: s0.height + verticalSpacing + s1.height)
    }

    func placeSubviews(
      in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache
    ) {
      guard !subviews.isEmpty else { return }
      guard subviews.count >= 2 else {
        subviews[0].place(at: bounds.origin, anchor: .topLeading, proposal: proposal)
        return
      }
      let (d0, d1) = idealDimensions(subviews: subviews, cache: &cache)
      if fitsHorizontally(proposedWidth: proposal.width ?? bounds.width, d0: d0, d1: d1) {
        let baseline = max(d0[.firstTextBaseline], d1[.firstTextBaseline])
        let y0 = baseline - d0[.firstTextBaseline]
        let y1 = baseline - d1[.firstTextBaseline]
        subviews[0].place(
          at: CGPoint(x: bounds.minX, y: bounds.minY + y0), anchor: .topLeading,
          proposal: ProposedViewSize(width: d0.width, height: d0.height))
        subviews[1].place(
          at: CGPoint(x: bounds.minX + d0.width + horizontalSpacing, y: bounds.minY + y1),
          anchor: .topLeading,
          proposal: ProposedViewSize(width: d1.width, height: d1.height))
      } else {
        let childProposal = ProposedViewSize(width: bounds.width, height: nil)
        let s0 = subviews[0].sizeThatFits(childProposal)
        subviews[0].place(at: bounds.origin, anchor: .topLeading, proposal: childProposal)
        subviews[1].place(
          at: CGPoint(x: bounds.minX, y: bounds.minY + s0.height + verticalSpacing),
          anchor: .topLeading, proposal: childProposal)
      }
    }

    func explicitAlignment(
      of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
      subviews: Subviews, cache: inout Cache
    ) -> CGFloat? {
      guard guide == .firstTextBaseline || guide == .lastTextBaseline, !subviews.isEmpty else {
        return nil
      }
      guard subviews.count >= 2 else {
        return bounds.minY + subviews[0].dimensions(in: proposal)[guide]
      }
      let (d0, d1) = idealDimensions(subviews: subviews, cache: &cache)
      if fitsHorizontally(proposedWidth: proposal.width ?? bounds.width, d0: d0, d1: d1) {
        let baseline = max(d0[.firstTextBaseline], d1[.firstTextBaseline])
        if guide == .firstTextBaseline { return bounds.minY + baseline }
        let y0 = baseline - d0[.firstTextBaseline]
        let y1 = baseline - d1[.firstTextBaseline]
        return bounds.minY + max(y0 + d0[.lastTextBaseline], y1 + d1[.lastTextBaseline])
      }
      let childProposal = ProposedViewSize(width: bounds.width, height: nil)
      let c0 = subviews[0].dimensions(in: childProposal)
      if guide == .firstTextBaseline { return bounds.minY + c0[.firstTextBaseline] }
      let c1 = subviews[1].dimensions(in: childProposal)
      return bounds.minY + c0.height + verticalSpacing + c1[.lastTextBaseline]
    }
  }

  /// Title and detail share at most two lines, including at accessibility text sizes.
  /// Today's rows prioritize a trailing detail and allow long titles to wrap once.
  package struct TitleDetail<Detail: View>: View {
    package init(
      title: Text, hasDetail: Bool = true, agendaStyle: Bool = false,
      @ViewBuilder detail: () -> Detail
    ) {
      self.title = title
      self.hasDetail = hasDetail
      self.agendaStyle = agendaStyle
      self.detail = detail()
    }
    package let title: Text
    package let hasDetail: Bool
    package let agendaStyle: Bool
    @ViewBuilder package var detail: Detail
    @Environment(\.dynamicTypeSize) private var typeSize

    @ViewBuilder package var body: some View {
      if agendaStyle, !typeSize.isAccessibilitySize {
        if hasDetail {
          HStack(alignment: .firstTextBaseline, spacing: 8) {
            title.lineLimit(2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            detail.lineLimit(1).layoutPriority(1)
          }
        } else {
          title.lineLimit(2).fixedSize(horizontal: false, vertical: true)
        }
      } else if hasDetail {
        TitleDetailFitLayout(horizontalSpacing: 8, verticalSpacing: 1) {
          title.lineLimit(1)
          detail.lineLimit(1)
        }
      } else {
        title.lineLimit(2)
      }
    }
  }

  /// The travel-time line under an event with a location: "Drive 18 min · Leave by 14:20".
  package struct TravelLine: View {
    package init(text: String) { self.text = text }
    @Environment(\.dynamicTypeSize) private var typeSize
    package let text: String
    package var body: some View {
      Label(text, systemImage: "car.fill")
        .font(AgendaRowStyle.detail)
        .foregroundStyle(.secondary)
        .labelStyle(.titleAndIcon)
        // One line normally; at accessibility sizes "Drive 18 min · Leave by 14:20" wraps instead of losing the time.
        .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
    }
  }

  /// The calendar color bar beside an event; it stretches to the height of the row's text.
  package struct CalendarBar: View {
    package init(color: Color) { self.color = color }
    package let color: Color
    package var body: some View {
      RoundedRectangle(cornerRadius: 2)
        .fill(color)
        .frame(width: 4)
        .frame(minHeight: 18, maxHeight: .infinity)
    }
  }

  package struct NowRow: View {
    let date: Date
    @Environment(PlannerPresentation.self) private var presentation

    package init(date: Date) { self.date = date }

    private var time: String {
      TimeColumnFormatter.entry(locale: presentation.locale, calendar: presentation.calendar)
        .formatter.string(from: date)
    }

    package var body: some View {
      Color.clear
        .frame(height: 0)
        .overlay(alignment: .leading) {
          HStack(spacing: 0) {
            Text(verbatim: time)
              .font(.caption2.weight(.semibold).monospacedDigit())
              .foregroundStyle(.white)
              .lineLimit(1)
              .fixedSize()
              .padding(.horizontal, 4)
              .padding(.vertical, 1)
              .background(Color.red, in: Capsule())
              .frame(width: AgendaRowStyle.timeWidth, alignment: .leading)
            Circle().fill(.red).frame(width: 6, height: 6)
            Rectangle().fill(.red).frame(height: 1)
          }
          .allowsHitTesting(false)
        }
        .accessibilityElement()
        .accessibilityLabel(Text("Now, \(time)"))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12))
    }
  }
#endif
