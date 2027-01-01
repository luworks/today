#if os(iOS)
  import One
  import SwiftUI
  import TodayCore
  import TodayDesignSystem
  import TodayPlatform
  import UIKit

  @MainActor @Observable
  final class AskComposerState {
    struct VoiceUndo: Equatable {
      let before: String
      let after: String
      let beforeQuick: AskQuickDraft?
      let afterQuick: AskQuickDraft?
    }

    var draft = ""
    var quick: AskQuickDraft?
    var focused = false
    var voiceUndo: VoiceUndo?

    init(quick: AskQuickDraft? = nil) {
      self.quick = quick
    }

    func insertTranscript(_ text: String) {
      guard !text.isEmpty else { return }
      if !draft.isEmpty, draft.last?.isWhitespace == false { draft += " " }
      draft += text
      focused = true
    }

    func insertVoiceTranscript(_ text: String, now: Date, calendar: Calendar) {
      guard !text.isEmpty else { return }
      let before = draft
      let beforeQuick = quick
      insertTranscript(text)
      if var nextQuick = quick {
        _ = nextQuick.read(draft, now: now, calendar: calendar)
        quick = nextQuick
      }
      voiceUndo = VoiceUndo(
        before: before, after: draft, beforeQuick: beforeQuick, afterQuick: quick)
    }

    func prepareVoiceSend(_ text: String, now: Date, calendar: Calendar) {
      guard !text.isEmpty else { return }
      insertTranscript(text)
      if var nextQuick = quick {
        _ = nextQuick.read(draft, now: now, calendar: calendar)
        quick = nextQuick
      }
      focused = false
      voiceUndo = nil
    }

    func undoVoiceTranscript() {
      guard let undo = voiceUndo, draft == undo.after, quick == undo.afterQuick else {
        voiceUndo = nil
        return
      }
      draft = undo.before
      quick = undo.beforeQuick
      voiceUndo = nil
      focused = true
    }

    func insertQuestion(_ question: String) {
      guard draft.isEmpty, quick == nil else { return }
      draft = question
      focused = true
    }
  }

  /// Isolated bottom composer, quick-kind selector, quick-time panel and draft matches.
  struct AskInputSection: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var composer: AskComposerState
    let voice: VoiceInput
    let isPresented: Bool
    let revealed: Bool
    let hasSubject: Bool
    let question: String?
    let runtime: PlannerRuntime
    let defaults: UserDefaults
    let now: () -> Date
    let timeLabel: (Date?) -> String
    let onSend: (String) -> Void
    let onOpenTask: (OneTask) -> Void
    let onOpenEvent: (OneEvent) -> Void
    var voiceContextPhrases: () -> [String] = { [] }

    @State private var voiceStartHaptic = 0
    @State private var voiceSelectionHaptic = 0

    private var revealAnimation: Animation {
      reduceMotion ? .easeOut(duration: 0.3) : .spring(duration: 0.4, bounce: 0.15)
    }

    var body: some View {
      let trimmed = composer.draft.trimmingCharacters(in: .whitespacesAndNewlines)
      let isEmpty = trimmed.isEmpty
      let offered =
        isPresented && !hasSubject && composer.draft.isEmpty && composer.quick == nil
          && voice.state == .idle ? question : nil
      VStack(spacing: 8) {
        if isPresented, !voice.state.busy, composer.quick == nil,
          trimmed.count >= DraftMatch.minimumLength
        {
          DraftMatchesHost(
            draft: composer.draft, now: now(), label: timeLabel,
            openTask: onOpenTask, openEvent: onOpenEvent)
        }
        // Gated like the composer: the hidden, pre-built page must not expose duplicate buttons.
        if isPresented, isEmpty || composer.quick != nil, !voice.state.busy, !hasSubject {
          quickKinds
        }
        if isPresented, let shown = composer.quick, !voice.state.busy, !hasSubject {
          AskQuickPanel(
            draft: Binding(
              get: { composer.quick ?? shown },
              set: { if composer.quick != nil { composer.quick = $0 } }),
            runtime: runtime
          )
          .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
        }
        if isPresented, voice.state.busy, voice.hasLiveTranscript || voice.isQuiet {
          VoiceLiveTranscriptPanel(
            committed: voice.liveCommitted,
            tail: voice.liveTail,
            tailJoinsPrevious: voice.liveTailJoins,
            isQuiet: voice.isQuiet,
            isHeld: voice.isHeld,
            canEditTap: voice.state == .listening && !voice.isHeld,
            onTapToEdit: {
              voiceSelectionHaptic += 1
              voice.finish(andSend: false)
            }
          )
          .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
        }
        if isPresented, !voice.state.busy, let undo = composer.voiceUndo,
          undo.after == composer.draft, undo.afterQuick == composer.quick
        {
          HStack(spacing: 8) {
            Button {
              voiceSelectionHaptic += 1
              composer.undoVoiceTranscript()
            } label: {
              Label("Undo dictation", systemImage: "arrow.uturn.backward")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color(.secondarySystemBackground), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("ask-voice-undo")
            Spacer(minLength: 0)
          }
          .padding(.horizontal, 4)
        }
        if isPresented, let error = voiceError {
          Text(error)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        let showMic = !(composer.quick?.canSend(composer.draft) ?? !isEmpty)
        ZStack(alignment: .trailing) {
          HStack(alignment: .bottom, spacing: 8) {
            if isPresented, voice.state.busy {
              VoiceRecordingBar(
                voice: voice,
                onCancel: {
                  voiceSelectionHaptic += 1
                  voice.stop()
                },
                onFinishEdit: {
                  voiceSelectionHaptic += 1
                  voice.finish(andSend: false)
                },
                onFinishSend: {
                  voiceSelectionHaptic += 1
                  voice.finish(andSend: true)
                }
              )
            } else {
              // Keep draft/conversation state mounted, but remove the hidden UIKit editor from AX.
              if isPresented {
                AskComposer(
                  text: $composer.draft,
                  focused: Binding(
                    get: { composer.focused && isPresented },
                    set: { composer.focused = $0 }),
                  isPresented: isPresented,
                  onSubmit: { onSend(composer.draft) }
                )
                .frame(maxWidth: .infinity)
                .overlay(alignment: .topLeading) {
                  if composer.draft.isEmpty {
                    Text(composer.quick?.kind.placeholder ?? offered ?? "Ask AI or add anything")
                      .font(offered == nil ? .body : .callout)
                      .lineLimit(1)
                      .minimumScaleFactor(0.9)
                      .foregroundStyle(.secondary)
                      .allowsHitTesting(false)
                      .accessibilityHidden(true)
                  }
                }
                .padding(.vertical, 8)
              }
              if let offered {
                Button {
                  guard voice.state == .idle else { return }
                  composer.insertQuestion(offered)
                } label: {
                  Image(systemName: "arrow.up.left")
                    .font(.body.weight(.medium))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Draft question. " + offered)
                .accessibilityHint("Adds it to the editor for you to review before sending.")
                .accessibilityIdentifier("ask.draftQuestion")
              }
              if showMic {
                // Reserve trailing slot; the mounted VoiceMicButton overlay handles tap and hold gestures.
                Color.clear.frame(width: 44, height: 44)
              } else {
                Button {
                  onSend(composer.draft)
                } label: {
                  Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 28, weight: .medium))
                    .frame(width: 44, height: 44)
                }
                .accessibilityLabel("Send")
                .accessibilityIdentifier("ask-send")
              }
            }
          }

          if isPresented, (showMic && !voice.state.busy) || voice.isHeld {
            VoiceMicButton(
              voice: voice,
              onTapStart: {
                composer.focused = false
                voiceStartHaptic += 1
                voice.startFromTap(contextPhrases: voiceContextPhrases(), held: false)
              },
              onHoldStart: {
                composer.focused = false
                voiceStartHaptic += 1
                voice.startFromTap(contextPhrases: voiceContextPhrases(), held: true)
              },
              onHoldIntentChange: { intent in
                voiceSelectionHaptic += 1
                voice.updateHoldIntent(intent)
              },
              onHoldRelease: { intent in
                voiceSelectionHaptic += 1
                switch intent {
                case .cancel:
                  voice.stop()
                case .lock:
                  voice.unlockHold()
                case .keep:
                  voice.finish(andSend: false)
                }
              }
            )
            .opacity(voice.isHeld ? 0.01 : 1)
          }
        }
        .padding(.leading, 16)
        .padding(.trailing, 6)
        .padding(.vertical, 4)
        .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 22))
        .overlay {
          RoundedRectangle(cornerRadius: 22)
            .strokeBorder(Color(.separator).opacity(0.45), lineWidth: 0.5)
            .allowsHitTesting(false)
        }
      }
      .sensoryFeedback(InteractionFeedback.lift, trigger: voiceStartHaptic)
      .sensoryFeedback(InteractionFeedback.selection, trigger: voiceSelectionHaptic)
      .onChange(of: composer.draft) { _, text in
        if let undo = composer.voiceUndo, text != undo.after {
          composer.voiceUndo = nil
        }
        if !voice.state.busy, voice.state != .idle { voice.stop() }
        guard let current = composer.quick else { return }
        var next = current
        let changed = next.read(text, now: now(), calendar: runtime.calendar)
        if changed {
          withAnimation(reduceMotion ? nil : .snappy) { composer.quick = next }
        } else if next != current {
          composer.quick = next
        }
      }
      .onChange(of: composer.quick) { _, nextQuick in
        if let undo = composer.voiceUndo, nextQuick != undo.afterQuick {
          composer.voiceUndo = nil
        }
      }
      .onChange(of: voice.delivery) { _, delivery in
        guard isPresented, let delivery else { return }
        voice.consumeDelivery()
        if delivery.sendImmediately {
          composer.prepareVoiceSend(delivery.text, now: now(), calendar: runtime.calendar)
          onSend(composer.draft)
        } else {
          composer.insertVoiceTranscript(delivery.text, now: now(), calendar: runtime.calendar)
        }
      }
    }

    private var voiceError: String? {
      switch voice.state {
      case .denied: "Allow microphone access in Settings to dictate."
      case .unavailable: "The microphone is unavailable. Try again on your iPhone."
      case .signedOut: "Sign in to Luna AI in Settings to dictate."
      case .serviceError(let message): message
      case .failed: "Couldn’t transcribe the recording. Try again or type your message."
      default: nil
      }
    }

    private var quickKinds: some View {
      HStack(spacing: 8) {
        ForEach(Array(AskQuickKind.allCases.enumerated()), id: \.element) { index, kind in
          let selected = composer.quick?.kind == kind
          Button {
            withAnimation(reduceMotion ? nil : .snappy) {
              if selected {
                composer.quick = nil
              } else {
                var next = AskQuickDraft(
                  kind: kind, now: now(), calendar: runtime.calendar,
                  eventMinutes: Preferences.newEventMinutes(defaults))
                next.read(composer.draft, now: now(), calendar: runtime.calendar)
                composer.quick = next
              }
            }
            composer.focused = true
          } label: {
            Label(kind.label, systemImage: kind.symbol)
              .font(.subheadline.weight(.medium))
              .foregroundStyle(selected ? Color.accentColor : Color.primary)
              .padding(.horizontal, 12)
              .padding(.vertical, 7)
              .background(
                selected ? Color.accentColor.opacity(0.18) : Color(.secondarySystemBackground),
                in: Capsule()
              )
              .overlay(
                Capsule().strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 1.5)
              )
              .frame(minHeight: ButtonConfiguration.minimumHitSize)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityAddTraits(selected ? .isSelected : [])
          .accessibilityIdentifier("ask-kind-\(kind.rawValue)")
          .opacity(revealed ? 1 : 0)
          .offset(y: revealed || reduceMotion ? 0 : 6)
          .animation(revealAnimation.delay(0.08 + 0.03 * Double(index)), value: revealed)
        }
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 4)
    }
  }

  /// A native multiline editor whose input events, not text contents, own keyboard submission.
  struct AskComposer: UIViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    var isPresented = true
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> Editor {
      let view = Editor()
      view.delegate = context.coordinator
      view.pasteDelegate = context.coordinator
      view.font = .preferredFont(forTextStyle: .body)
      view.adjustsFontForContentSizeCategory = true
      view.backgroundColor = .clear
      view.textColor = .label
      view.textContainerInset = .zero
      view.textContainer.lineFragmentPadding = 0
      view.returnKeyType = .send
      view.accessibilityLabel = "Ask AI or add anything"
      view.accessibilityIdentifier = "ask-input"
      view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
      return view
    }

    func updateUIView(_ view: Editor, context: Context) {
      context.coordinator.parent = self
      if PerformanceTrace.enabled, view.tracedPresentation != isPresented {
        view.tracedPresentation = isPresented
        PerformanceTrace.shared.mark(isPresented ? "chat.native_shown" : "chat.native_hidden")
      }
      view.isHidden = !isPresented
      view.isUserInteractionEnabled = isPresented
      view.isAccessibilityElement = isPresented
      view.accessibilityElementsHidden = !isPresented
      // SwiftUI redraws must never replace an in-progress IME composition.
      if view.markedTextRange == nil, view.text != text {
        view.text = text
        context.coordinator.invalidateHeightIfNeeded(view)
      }
      // A new editor gets its window after this update and focuses itself then (`didMoveToWindow`).
      view.wantsFocus = focused
      if focused, !view.isFirstResponder, view.window != nil { view.focusAfterNextFrame() }
      if !focused, view.isFirstResponder { view.resignFirstResponder() }
    }

    static func fittedHeight(for uiView: UITextView, width: CGFloat) -> CGFloat {
      let line = uiView.font?.lineHeight ?? UIFont.preferredFont(forTextStyle: .body).lineHeight
      let fit = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
      return min(max(line, fit.height), line * 5)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Editor, context: Context) -> CGSize? {
      guard let width = proposal.width else { return nil }
      let height = Self.fittedHeight(for: uiView, width: width)
      context.coordinator.lastWidth = width
      context.coordinator.lastFittedHeight = height
      return CGSize(width: width, height: height)
    }

    final class Editor: UITextView {
      private var tracedGeneration = -1
      var tracedPresentation: Bool?
      var wantsFocus = false

      private func focus() {
        if PerformanceTrace.enabled { PerformanceTrace.shared.mark("chat.focus_begin") }
        becomeFirstResponder()
        if PerformanceTrace.enabled { PerformanceTrace.shared.mark("chat.focus_end") }
      }

      private var focusLink: CADisplayLink?

      /// Focus at the next display refresh: the frame that reveals the page is on screen first, then the keyboard
      /// comes up (bringing up the keyboard would otherwise hold that frame back).
      override func didMoveToWindow() {
        super.didMoveToWindow()
        if wantsFocus, window != nil { focusAfterNextFrame() }
      }

      func focusAfterNextFrame() {
        guard focusLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(focusAfterFrame))
        link.add(to: .main, forMode: .common)
        focusLink = link
      }

      @objc private func focusAfterFrame() {
        focusLink?.invalidate()
        focusLink = nil
        if PerformanceTrace.enabled { PerformanceTrace.shared.mark("chat.revealed") }
        guard wantsFocus, window != nil, !isFirstResponder else { return }
        focus()
      }

      override func layoutSubviews() {
        super.layoutSubviews()
        guard PerformanceTrace.enabled, window != nil, bounds.width > 0, bounds.height > 0,
          isEditable, isUserInteractionEnabled,
          tracedGeneration != PerformanceTrace.shared.generation
        else { return }
        tracedGeneration = PerformanceTrace.shared.generation
        PerformanceTrace.shared.mark("chat.composer_laid_out")
      }

      var insertingPaste = false
      var insertingLineBreak = false

      override var keyCommands: [UIKeyCommand]? {
        let newline = UIKeyCommand(input: "\r", modifierFlags: .shift, action: #selector(lineBreak))
        newline.wantsPriorityOverSystemBehavior = true
        return (super.keyCommands ?? []) + [newline]
      }

      override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(lineBreak) { return markedTextRange == nil }
        return super.canPerformAction(action, withSender: sender)
      }

      @objc private func lineBreak() {
        guard markedTextRange == nil else { return }
        insertingLineBreak = true
        defer { insertingLineBreak = false }
        insertText("\n")
      }
    }

    final class Coordinator: NSObject, UITextViewDelegate, UITextPasteDelegate {
      var parent: AskComposer
      var lastFittedHeight: CGFloat = 0
      var lastWidth: CGFloat = 0
      init(_ parent: AskComposer) { self.parent = parent }

      func invalidateHeightIfNeeded(_ textView: UITextView) {
        let width = lastWidth > 0 ? lastWidth : textView.bounds.width
        guard width > 0 else {
          textView.invalidateIntrinsicContentSize()
          return
        }
        let height = AskComposer.fittedHeight(for: textView, width: width)
        if abs(height - lastFittedHeight) > 0.5 {
          lastFittedHeight = height
          textView.invalidateIntrinsicContentSize()
        }
      }

      // UIKit calls these synchronously during programmatic updates too; avoid reentrant state writes.
      func textViewDidBeginEditing(_ textView: UITextView) {
        if !parent.focused { parent.focused = true }
      }
      func textViewDidEndEditing(_ textView: UITextView) {
        if parent.focused { parent.focused = false }
      }
      func textViewDidChange(_ textView: UITextView) {
        parent.text = textView.text
        invalidateHeightIfNeeded(textView)
      }

      func textView(
        _ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String
      ) -> Bool {
        guard let editor = textView as? Editor, text == "\n", editor.markedTextRange == nil,
          !editor.insertingPaste, !editor.insertingLineBreak
        else { return true }
        parent.text = editor.text
        editor.text = ""
        invalidateHeightIfNeeded(editor)
        parent.onSubmit()
        return false
      }

      func textPasteConfigurationSupporting(
        _ textPasteConfigurationSupporting: any UITextPasteConfigurationSupporting,
        performPasteOf attributedString: NSAttributedString, to textRange: UITextRange
      ) -> UITextRange {
        guard let editor = textPasteConfigurationSupporting as? Editor else { return textRange }
        // UIKit has finished loading item providers and supplies the current replacement range.
        // This also distinguishes a paste containing only one newline from keyboard Return.
        editor.insertingPaste = true
        defer { editor.insertingPaste = false }
        editor.replace(textRange, withText: attributedString.string)
        textViewDidChange(editor)
        return editor.selectedTextRange ?? textRange
      }
    }
  }
#endif
