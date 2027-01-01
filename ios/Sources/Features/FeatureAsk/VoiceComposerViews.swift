#if os(iOS)
  import SwiftUI
  import TodayCore
  import TodayDesignSystem

  /// Real-time scrolling transcript shown above the Ask composer while speaking.
  struct VoiceLiveTranscriptPanel: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let committed: String
    let tail: String
    let tailJoinsPrevious: Bool?
    let isQuiet: Bool
    let isHeld: Bool
    let canEditTap: Bool
    let onTapToEdit: () -> Void

    @State private var expanded = false

    private static let bottomAnchorID = "voice-live-bottom"

    var body: some View {
      let joined = VoiceContextPhrases.joinSegments(
        committed: committed, tail: tail, tailJoinsPrevious: tailJoinsPrevious)
      let hasText = !joined.committed.isEmpty || !joined.tail.isEmpty
      let totalChars = joined.committed.count + joined.tail.count

      HStack(alignment: .top, spacing: 4) {
        ScrollViewReader { proxy in
          ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
              if hasText {
                (Text(joined.committed).foregroundStyle(.primary)
                  + Text(joined.tail).foregroundStyle(Color.accentColor))
                  .font(.body)
                  .lineSpacing(3)
                  .frame(maxWidth: .infinity, alignment: .leading)
                  .contentShape(Rectangle())
                  .onTapGesture {
                    if canEditTap { onTapToEdit() }
                  }
                  .accessibilityAddTraits(canEditTap ? .isButton : [])
                  .accessibilityHint(canEditTap ? "Stops recording and edits this text." : "")
              } else if isQuiet {
                Text("Listening… speak now")
                  .font(.subheadline)
                  .foregroundStyle(.secondary)
                  .frame(maxWidth: .infinity, alignment: .leading)
              }
              Color.clear
                .frame(height: 1)
                .id(Self.bottomAnchorID)
            }
          }
          .frame(maxHeight: expanded ? 180 : 88)
          .onChange(of: totalChars) { _, _ in
            if reduceMotion {
              proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
            } else {
              withAnimation(.easeOut(duration: 0.14)) {
                proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
              }
            }
          }
        }

        if !isHeld, totalChars > 48 {
          Button {
            withAnimation(reduceMotion ? nil : .snappy) {
              expanded.toggle()
            }
          } label: {
            Image(
              systemName: expanded
                ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
            )
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel(expanded ? "Collapse live transcript" : "Expand live transcript")
        }
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 10)
      .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
      .overlay {
        RoundedRectangle(cornerRadius: 18)
          .strokeBorder(Color(.separator).opacity(0.35), lineWidth: 0.5)
          .allowsHitTesting(false)
      }
      .accessibilityIdentifier("ask-voice-live-transcript")
    }
  }

  /// Smooth scrolling audio level waveform drawn via Canvas (static bar fallback under Reduce Motion).
  struct VoiceWaveformView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let samples: [Double]
    let active: Bool
    let accent: Color

    var body: some View {
      if reduceMotion {
        let current = active ? (samples.last ?? 0) : 0
        let weights: [Double] = [0.55, 0.85, 1, 0.7, 0.45]
        HStack(spacing: 4) {
          ForEach(Array(weights.enumerated()), id: \.offset) { _, weight in
            let height = max(
              VoiceMeterMath.waveformDotHeight,
              current * weight * VoiceMeterMath.waveformBarHeight)
            Capsule()
              .fill(accent.opacity(active ? 0.75 : 0.35))
              .frame(width: 3, height: height)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: VoiceMeterMath.waveformBarHeight)
        .accessibilityHidden(true)
      } else {
        Canvas { context, size in
          let barWidth: CGFloat = 3
          let columnStep: CGFloat = 5
          let columns = max(1, min(samples.count, Int(size.width / columnStep)))
          let slice = samples.suffix(columns)
          let startX = size.width - CGFloat(columns) * columnStep + (columnStep - barWidth) * 0.5
          let midY = size.height * 0.5

          for (index, level) in slice.enumerated() {
            let age = columns - 1 - index
            let height =
              active
              ? VoiceMeterMath.waveformHeight(
                level: level, age: age, columns: columns,
                barHeight: Double(size.height), dotHeight: VoiceMeterMath.waveformDotHeight)
              : VoiceMeterMath.waveformDotHeight
            let x = startX + CGFloat(index) * columnStep
            let rect = CGRect(
              x: x, y: midY - CGFloat(height) * 0.5, width: barWidth, height: CGFloat(height))
            let opacity =
              active
              ? (height > VoiceMeterMath.waveformDotHeight ? 0.45 + level * 0.55 : 0.25)
              : 0.25
            context.fill(
              Path(roundedRect: rect, cornerRadius: barWidth * 0.5),
              with: .color(accent.opacity(opacity))
            )
          }
        }
        .frame(height: VoiceMeterMath.waveformBarHeight)
        .accessibilityHidden(true)
      }
    }
  }

  /// Active voice recording / downloading / transcribing bar inside the composer capsule.
  struct VoiceRecordingBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let voice: VoiceInput
    let onCancel: () -> Void
    let onFinishEdit: () -> Void
    let onFinishSend: () -> Void

    var body: some View {
      switch voice.state {
      case .downloading(let progress):
        HStack(spacing: 10) {
          cancelButton
          VStack(alignment: .leading, spacing: 4) {
            Text(downloadText(progress))
              .font(.footnote.weight(.medium))
              .foregroundStyle(.secondary)
            if let progress {
              ProgressView(value: progress)
                .tint(.accentColor)
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          if progress == nil {
            ProgressView().frame(width: 44, height: 44)
          }
        }
      case .requesting:
        HStack(spacing: 8) {
          cancelButton
          Text("Preparing microphone…")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
          ProgressView().frame(width: 44, height: 44)
        }
      default:
        activeListeningRow
      }
    }

    private var activeListeningRow: some View {
      let clock = VoiceClockFormat.format(elapsedSeconds: voice.elapsed)
      let isTranscribing = voice.state == .transcribing
      let accent: Color = voice.holdIntent == .cancel ? .red : .accentColor

      return HStack(spacing: 8) {
        if !voice.isHeld {
          cancelButton
        }

        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 6) {
            statusIndicator(isTranscribing: isTranscribing)
            Text(statusLabel(isTranscribing: isTranscribing))
              .font(.caption.weight(.medium))
              .foregroundStyle(statusColor(isTranscribing: isTranscribing))
              .lineLimit(1)
              .minimumScaleFactor(0.85)
            Spacer(minLength: 4)
            if !isTranscribing {
              Text(clock.elapsed)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
              if let remaining = clock.remainingWarning {
                Text("\(remaining)s")
                  .font(.caption.monospacedDigit().weight(.semibold))
                  .foregroundStyle(.red)
              }
            }
          }
          VoiceWaveformView(
            samples: voice.waveform,
            active: !isTranscribing,
            accent: accent
          )
        }
        .frame(maxWidth: .infinity)
        .padding(.leading, voice.isHeld ? 8 : 0)

        if isTranscribing {
          ProgressView()
            .frame(width: 44, height: 44)
        } else if voice.isHeld {
          Image(systemName: voice.holdIntent == .lock ? "lock.fill" : "lock.open")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(voice.holdIntent == .lock ? Color.accentColor : Color.secondary)
            .frame(width: 44, height: 44)
            .accessibilityHidden(true)
        } else {
          HStack(spacing: 4) {
            Button(action: onFinishEdit) {
              Image(systemName: "stop.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 34, height: 34)
                .background(Color(.secondarySystemFill), in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop and edit")
            .accessibilityIdentifier("ask-voice-stop-edit")

            Button(action: onFinishSend) {
              Image(systemName: "arrow.up.circle.fill")
                .font(.system(size: 30, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop and send")
            .accessibilityIdentifier("ask-voice-stop-send")
          }
        }
      }
    }

    private var cancelButton: some View {
      Button(action: onCancel) {
        Image(systemName: "xmark")
          .font(.system(size: 15, weight: .semibold))
          .foregroundStyle(.primary)
          .frame(width: 34, height: 34)
          .background(Color(.secondarySystemFill), in: Circle())
          .frame(width: 44, height: 44)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Cancel recording")
      .accessibilityIdentifier("ask-voice-cancel")
    }

    @ViewBuilder
    private func statusIndicator(isTranscribing: Bool) -> some View {
      if voice.isHeld, voice.holdIntent == .cancel {
        Image(systemName: "trash.fill")
          .font(.caption2)
          .foregroundStyle(.red)
      } else if voice.isHeld, voice.holdIntent == .lock {
        Image(systemName: "lock.fill")
          .font(.caption2)
          .foregroundStyle(Color.accentColor)
      } else {
        Circle()
          .fill(isTranscribing ? Color.secondary : Color.red)
          .frame(width: 7, height: 7)
          .opacity(isTranscribing || reduceMotion ? 1 : 0.9)
      }
    }

    private func statusLabel(isTranscribing: Bool) -> String {
      if isTranscribing { return "Finishing…" }
      if voice.isHeld {
        switch voice.holdIntent {
        case .cancel: return "Release to cancel"
        case .lock: return "Release to lock"
        case .keep: return "Slide left to cancel · up to lock"
        }
      }
      return voice.isQuiet ? "Listening… speak now" : "Listening"
    }

    private func statusColor(isTranscribing: Bool) -> Color {
      if isTranscribing { return .secondary }
      if voice.isHeld {
        switch voice.holdIntent {
        case .cancel: return .red
        case .lock: return .accentColor
        case .keep: return .secondary
        }
      }
      return .secondary
    }

    private func downloadText(_ progress: Double?) -> String {
      if let progress {
        return "Downloading voice model… \(Int((progress * 100).rounded()))%"
      }
      return "Downloading voice model…"
    }
  }

  /// Microphone control supporting tap-to-dictate (hands-free) and press-and-hold (slide left to cancel, up to lock).
  struct VoiceMicButton: View {
    let voice: VoiceInput
    let onTapStart: () -> Void
    let onHoldStart: () -> Void
    let onHoldIntentChange: (VoiceHoldIntent) -> Void
    let onHoldRelease: (VoiceHoldIntent) -> Void

    @GestureState private var isTouching = false
    @State private var isPressed = false
    @State private var didStartHold = false
    @State private var latestTranslation: CGSize = .zero
    @State private var holdTask: Task<Void, Never>?

    private static let holdActivationDelay: Duration = .milliseconds(220)
    private static let maxTapDriftPt: CGFloat = 36

    var body: some View {
      Image(systemName: "mic.fill")
        .foregroundStyle(isPressed ? Color.accentColor : Color.secondary)
        .scaleEffect(isPressed ? 1.12 : 1)
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
        .gesture(
          DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .updating($isTouching) { _, state, _ in
              state = true
            }
            .onChanged { value in
              latestTranslation = value.translation
              if !isPressed {
                isPressed = true
                didStartHold = false
                holdTask?.cancel()
                holdTask = Task { @MainActor in
                  try? await Task.sleep(for: Self.holdActivationDelay)
                  guard !Task.isCancelled, isPressed, !voice.state.busy else { return }
                  didStartHold = true
                  onHoldStart()
                  updateIntent(from: latestTranslation)
                }
              }
              guard didStartHold else { return }
              updateIntent(from: value.translation)
            }
            .onEnded { value in
              holdTask?.cancel()
              holdTask = nil
              let wasHold = didStartHold
              isPressed = false
              didStartHold = false
              latestTranslation = .zero

              if wasHold {
                let finalIntent = VoiceHoldGestureMath.nextIntent(
                  left: max(0, Double(-value.translation.width)),
                  up: max(0, Double(-value.translation.height)),
                  current: voice.holdIntent,
                  lockEnabled: true
                )
                onHoldRelease(finalIntent)
              } else if !voice.state.busy {
                let drift = hypot(value.translation.width, value.translation.height)
                if drift <= Self.maxTapDriftPt {
                  onTapStart()
                }
              }
            }
        )
        .onChange(of: isTouching) { _, touching in
          guard !touching, isPressed else { return }
          holdTask?.cancel()
          holdTask = nil
          let wasHold = didStartHold
          isPressed = false
          didStartHold = false
          latestTranslation = .zero
          if wasHold, voice.isHeld {
            onHoldRelease(.cancel)
          }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("Dictate")
        .accessibilityHint(
          "Tap for hands-free dictation, or press and hold to speak on this iPhone."
        )
        .accessibilityAction {
          if !voice.state.busy { onTapStart() }
        }
        .accessibilityIdentifier("ask-mic")
    }

    private func updateIntent(from translation: CGSize) {
      let next = VoiceHoldGestureMath.nextIntent(
        left: max(0, Double(-translation.width)),
        up: max(0, Double(-translation.height)),
        current: voice.holdIntent,
        lockEnabled: true
      )
      if next != voice.holdIntent {
        onHoldIntentChange(next)
      }
    }
  }
#endif
