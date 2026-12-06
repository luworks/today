#if os(iOS)
  import Charts
  import SwiftUI
  import TodayCore
  import TodayDesignSystem
  import TodayPlatform

  /// One metric in detail: the latest value, a 7 / 30 / 90 day switch, a chart and plain range facts.
  /// Reading metrics also show a trailing average and its range change. No generated summary, goal or advice.
  public struct HealthMetricDetail: View {
    let metric: HealthMetric
    let series: HealthSeries
    let now: Date
    let units: HealthUnits
    let calendar: Calendar
    let locale: Locale

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var days = 30

    public init(
      metric: HealthMetric, series: HealthSeries, now: Date, units: HealthUnits, calendar: Calendar,
      locale: Locale
    ) {
      self.metric = metric
      self.series = series
      self.now = now
      self.units = units
      self.calendar = calendar
      self.locale = locale
    }

    private struct DetailSnapshot {
      let averageDays: Int
      let window: HealthWindow
      let points: [HealthPoint]
      let stats: HealthRangeStats?
      let averages: [HealthPoint]
      let segments: [[HealthPoint]]
      let yDomain: ClosedRange<Double>
      let axisTicks: [Date]

      init(
        metric: HealthMetric, series: HealthSeries, days: Int, now: Date, units: HealthUnits,
        calendar: Calendar
      ) {
        let window = HealthWindow(days: days, now: now, calendar: calendar)
        let averageDays = MovingAverage.window(for: days)
        let points = HealthStats.points(series, days: days, now: now, calendar: calendar)
        let stats = HealthStats.range(series, days: days, now: now, calendar: calendar)
        let averages: [HealthPoint] =
          metric.isCumulative
          ? []
          : MovingAverage.series(
            points: series.points, window: averageDays, days: window, calendar: calendar)
        let segments =
          averages.isEmpty ? [] : MovingAverage.segments(averages, calendar: calendar)
        let axisTicks = HealthStats.axisTicks(days: days, now: now, calendar: calendar)

        var lo = Double.infinity
        var hi = -Double.infinity
        for p in points {
          let v = HealthFormat.displayValue(metric, p.value, units: units)
          if v < lo { lo = v }
          if v > hi { hi = v }
        }
        for p in averages {
          let v = HealthFormat.displayValue(metric, p.value, units: units)
          if v < lo { lo = v }
          if v > hi { hi = v }
        }
        let domain: ClosedRange<Double>
        if lo == .infinity {
          domain = 0...1
        } else if metric.shape == .bars {
          domain = 0...max(hi * 1.1, 0.001)
        } else {
          let pad = max((hi - lo) * 0.25, abs(hi) * 0.01, 0.001)
          domain = (lo - pad)...(hi + pad)
        }

        self.averageDays = averageDays
        self.window = window
        self.points = points
        self.stats = stats
        self.averages = averages
        self.segments = segments
        self.yDomain = domain
        self.axisTicks = axisTicks
      }
    }

    private var latest: HealthPoint? { series.latest }

    public var body: some View {
      let snapshot = DetailSnapshot(
        metric: metric, series: series, days: days, now: now, units: units, calendar: calendar)
      NavigationStack {
        ScrollView {
          VStack(alignment: .leading, spacing: 20) {
            header
            if HealthCatalog.quantities[metric]?.aggregation == .dailyAverage {
              Text("Daily averages · Missing days are not counted as zero.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            PillSwitcher(
              items: [7, 30, 90], selection: $days,
              title: { "\($0) Days" }, identifier: { "health.range.\($0)" })
            if !metric.isCumulative { legend(averageDays: snapshot.averageDays) }
            chart(snapshot)
            facts(snapshot)
            OpenHealthButton()
          }
          .padding(.horizontal, 20)
          .padding(.top, 8)
          .padding(.bottom, 24)
        }
        .performanceDestination("health.detail")
        .navigationTitle(metric.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .confirmationAction) {
            Button("Done") { dismiss() }.accessibilityIdentifier("health.detail.done")
          }
        }
      }
      .environment(\.calendar, calendar)
      .environment(\.locale, locale)
      .environment(\.timeZone, calendar.timeZone)
      .presentationDetents([.fraction(0.72), .large])
      .presentationDragIndicator(.visible)
    }

    // MARK: Header

    private var header: some View {
      let formatted = latest.map { point in
        (
          value: HealthFormat.value(metric, point.value, units: units, locale: locale),
          dateLabel: HealthFormat.dateLabel(
            point.date, now: now, calendar: calendar, locale: locale)
        )
      }
      return HStack(alignment: .firstTextBaseline, spacing: 6) {
        if let formatted {
          ForEach(Array(formatted.value.parts.enumerated()), id: \.offset) { index, part in
            Text(part.number)
              .font(.system(size: 44, weight: .semibold, design: .rounded))
              .monospacedDigit()
              .padding(.leading, index > 0 ? 4 : 0)
            Text(part.unit).font(.title3).foregroundStyle(.secondary)
          }
          Text(formatted.dateLabel)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(.leading, 4)
        } else {
          Text("—").font(.system(size: 44, weight: .semibold, design: .rounded)).foregroundStyle(
            .secondary)
          Text("No data").font(.subheadline).foregroundStyle(.secondary)
        }
      }
      .lineLimit(1)
      .minimumScaleFactor(0.6)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(
        formatted.map { "\($0.value.text), \($0.dateLabel)" } ?? "No data"
      )
      .accessibilityIdentifier("health.detail.value")
    }

    // MARK: Chart

    private func shown(_ p: HealthPoint) -> Double {
      HealthFormat.displayValue(metric, p.value, units: units)
    }

    /// Sleep and daylight are drawn in hours, so their axis says so.
    private var axisUnit: String { metric == .sleep || metric == .daylight ? " h" : "" }

    private func chart(_ snapshot: DetailSnapshot) -> some View {
      let dotted = StrokeStyle(lineWidth: 0.5, dash: [1, 3])
      return Group {
        if snapshot.points.isEmpty && snapshot.averages.isEmpty {
          Text("No data in the last \(days) days.")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 200)
            .accessibilityIdentifier("health.detail.empty")
        } else {
          Chart {
            ForEach(snapshot.points, id: \.date) { p in
              if metric.shape == .bars {
                BarMark(
                  x: .value("Day", p.date, unit: .day), y: .value(metric.title, shown(p)),
                  width: .ratio(0.7)
                )
                .foregroundStyle(HealthStyle.accent)
                .cornerRadius(2)
              } else {
                PointMark(x: .value("Date", p.date), y: .value(metric.title, shown(p)))
                  .symbolSize(days == 7 ? 18 : 10)
                  .foregroundStyle(HealthStyle.accent.opacity(0.35))
              }
            }
            ForEach(Array(snapshot.segments.enumerated()), id: \.offset) { index, segment in
              ForEach(segment, id: \.date) { p in
                LineMark(
                  x: .value("Date", p.date), y: .value("Average", shown(p)),
                  series: .value("Segment", index)
                )
                .interpolationMethod(.monotone)
                .lineStyle(StrokeStyle(lineWidth: 3, lineCap: .round))
                .foregroundStyle(HealthStyle.accent)
                if segment.count == 1 {
                  PointMark(x: .value("Date", p.date), y: .value("Average", shown(p)))
                    .symbolSize(24)
                    .foregroundStyle(HealthStyle.accent)
                }
              }
            }
          }
          .chartXScale(
            domain: snapshot.window.start...snapshot.window.end,
            range: .plotDimension(startPadding: 4, endPadding: 28)
          )
          .chartYScale(domain: snapshot.yDomain)
          .chartXAxis {
            AxisMarks(values: snapshot.axisTicks) { _ in
              AxisGridLine(stroke: dotted)
              AxisValueLabel(
                format: Date.FormatStyle(
                  locale: locale, calendar: calendar, timeZone: calendar.timeZone
                ).month(.abbreviated).day(), anchor: .top)
            }
          }
          .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 4)) { value in
              AxisGridLine(stroke: dotted)
              AxisValueLabel {
                if let v = value.as(Double.self) {
                  Text(HealthFormat.axisLabel(v, locale: locale) + axisUnit)
                }
              }
            }
          }
          .frame(height: 220)
          .accessibilityIdentifier("health.detail.chart")
        }
      }
    }

    private func legend(averageDays: Int) -> some View {
      HStack(spacing: 16) {
        Label {
          Text("Readings")
        } icon: {
          Circle().fill(HealthStyle.accent.opacity(0.35)).frame(width: 5, height: 5)
        }
        Label {
          Text("\(averageDays)-day average")
        } icon: {
          Capsule().fill(HealthStyle.accent).frame(width: 18, height: 3)
        }
      }
      .font(.footnote)
      .foregroundStyle(.secondary)
      .accessibilityElement(children: .combine)
      .accessibilityIdentifier("health.detail.legend")
    }

    // MARK: Facts

    private var factsLayout: AnyLayout {
      dynamicTypeSize.isAccessibilitySize
        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
        : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
    }

    private func facts(_ snapshot: DetailSnapshot) -> some View {
      VStack(alignment: .leading, spacing: 14) {
        factsLayout {
          fact("Average", snapshot.stats?.average)
          fact("Low", snapshot.stats?.low)
          fact("High", snapshot.stats?.high)
        }
        if !metric.isCumulative { trend(snapshot) }
        if let change = snapshot.stats?.change {
          Text(
            "Average \(HealthFormat.change(metric, change, units: units, locale: locale)) vs previous \(days) days"
          )
          .font(.footnote)
          .foregroundStyle(.secondary)
          .accessibilityIdentifier("health.detail.change")
        }
      }
    }

    private func trend(_ snapshot: DetailSnapshot) -> some View {
      VStack(alignment: .leading, spacing: 2) {
        Text("Trend").font(.footnote).foregroundStyle(.secondary)
        if let latest = snapshot.averages.last {
          Text(HealthFormat.value(metric, latest.value, units: units, locale: locale).text)
            .font(.headline).monospacedDigit()
          Text(
            "\(snapshot.averageDays)-day average · \(HealthFormat.dateLabel(latest.date, now: now, calendar: calendar, locale: locale))"
          )
          .font(.footnote).foregroundStyle(.secondary)
          if let first = snapshot.averages.first, first.date != latest.date {
            Text(
              "\(HealthFormat.change(metric, latest.value - first.value, units: units, locale: locale)) over \(days) days"
            )
            .font(.footnote).foregroundStyle(.secondary)
          } else {
            Text("Not enough averages to compare this range.")
              .font(.footnote).foregroundStyle(.secondary)
          }
        } else {
          Text("At least two readings in a \(snapshot.averageDays)-day window are needed.")
            .font(.footnote).foregroundStyle(.secondary)
        }
      }
      .accessibilityElement(children: .combine)
      .accessibilityIdentifier("health.fact.trend")
    }

    private func fact(_ title: String, _ value: Double?) -> some View {
      VStack(alignment: .leading, spacing: 2) {
        Text(title).font(.footnote).foregroundStyle(.secondary)
        Text(value.map { HealthFormat.value(metric, $0, units: units, locale: locale).text } ?? "—")
          .font(.headline)
          .monospacedDigit()
          .lineLimit(1)
          .minimumScaleFactor(0.7)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .accessibilityElement(children: .combine)
      .accessibilityIdentifier("health.fact.\(title.lowercased())")
    }
  }
#endif
