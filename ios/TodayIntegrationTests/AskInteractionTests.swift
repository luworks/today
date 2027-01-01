#if os(iOS)
  import EventKit
  import SwiftData
  import SwiftUI
  import Testing
  import TodayCore
  import TodayDesignSystem
  import TodayTestSupport
  import UIKit
  import Vision
  @testable import FeatureAsk
  @testable import One

  @MainActor
  @Suite(.serialized)
  struct AskInteractionTests {
    @MainActor
    private final class Dictation: SpeechInputDriving {
      var transcript: (@MainActor (String) -> Void)?
      var streamTranscript: (@MainActor (String, Bool) -> Void)?
      var status: (@MainActor (VoiceInput.State) -> Void)?
      var partial: (@MainActor (String, String, Bool?) -> Void)?
      var level: (@MainActor (Double, TimeInterval, Bool) -> Void)?
      var finishes = 0
      var stops = 0

      func start(
        onTranscript: @escaping @MainActor (String) -> Void,
        onState: @escaping @MainActor (VoiceInput.State) -> Void
      ) async {
        transcript = onTranscript
        status = onState
        onState(.listening)
      }

      func startStreaming(
        contextPhrases: [String],
        onPartial:
          @escaping @MainActor (_ committed: String, _ tail: String, _ tailJoins: Bool?) ->
          Void,
        onLevel:
          @escaping @MainActor (_ level: Double, _ elapsed: TimeInterval, _ quiet: Bool) ->
          Void,
        onTranscript: @escaping @MainActor (_ text: String, _ allowAutoSend: Bool) -> Void,
        onState: @escaping @MainActor (VoiceInput.State) -> Void
      ) async {
        partial = onPartial
        level = onLevel
        streamTranscript = onTranscript
        transcript = { text in onTranscript(text, true) }
        status = onState
        onState(.listening)
      }

      func finish() {
        finishes += 1
        status?(.transcribing)
      }

      func stop() {
        stops += 1
      }
    }

    @Test
    func holdReleaseDuringDownloadCancelsAndQuickVoiceSendParsesTime() async {
      let driver = Dictation()
      let voice = VoiceInput(driver: driver)
      await voice.start(held: true)
      driver.status?(.downloading(0.4))
      #expect(voice.isHeld)
      voice.finish()
      #expect(voice.state == .idle)
      #expect(!voice.isHeld)
      #expect(driver.stops == 1)

      await voice.start(held: true)
      voice.unlockHold()
      #expect(!voice.isHeld)
      driver.partial?("Pay rent", "tomorrow at 3pm", false)
      #expect(voice.liveCommitted == "Pay rent")
      #expect(voice.liveTail == "tomorrow at 3pm")
      voice.finish(andSend: true)
      driver.streamTranscript?("Pay rent tomorrow at 3pm", false)
      driver.status?(.idle)
      #expect(voice.delivery?.sendImmediately == false)

      await voice.start()
      voice.finish(andSend: true)
      driver.streamTranscript?("Pay rent tomorrow at 3pm", true)
      driver.status?(.idle)
      #expect(voice.delivery?.sendImmediately == true)

      let calendar = Calendar(identifier: .gregorian)
      let now = Date(timeIntervalSince1970: 1_792_314_000)
      let initialQuick = AskQuickDraft(kind: .reminder, now: now, calendar: calendar)
      let composer = AskComposerState(quick: initialQuick)
      composer.insertVoiceTranscript("Pay rent tomorrow at 3pm", now: now, calendar: calendar)
      #expect(composer.quick != initialQuick)
      composer.undoVoiceTranscript()
      #expect(composer.draft.isEmpty)
      #expect(composer.quick == initialQuick)

      composer.prepareVoiceSend("Pay rent tomorrow at 3pm", now: now, calendar: calendar)
      #expect(composer.quick != initialQuick)
      #expect(!composer.focused)
    }

    @Test
    func cancelledVoiceTurnsNeverSubmitOrReplaceANewerDraft() async {
      let driver = Dictation()
      let voice = VoiceInput(driver: driver)
      await voice.start()
      voice.stop()
      #expect(driver.finishes == 0)
      await voice.start()
      voice.finish()
      voice.finish()
      #expect(driver.finishes == 1)
      #expect(voice.state == .transcribing)
      let oldText = driver.transcript
      let oldStatus = driver.status
      voice.stop()
      await voice.start()
      oldText?("Set the alarm for 6 am")
      oldStatus?(.idle)
      #expect(voice.state == .listening)
      #expect(voice.transcript.isEmpty)
      voice.finish()
      driver.transcript?("明天早上七点叫我起床")
      driver.status?(.idle)
      let composer = AskComposerState()
      composer.draft = "Please"
      composer.insertTranscript(voice.transcript)
      #expect(composer.draft == "Please 明天早上七点叫我起床")
      #expect(composer.focused)
      composer.draft = "明天早上八点叫我起床"
      voice.stop()
      #expect(composer.draft == "明天早上八点叫我起床")
    }

    @Test
    func questionDraftKeepsExistingTextAndQuickCaptureIntact() {
      let composer = AskComposerState()
      let question = "What fits in the next hour?"
      composer.insertQuestion(question)
      #expect(composer.draft == question)
      #expect(composer.focused)
      composer.draft = "Keep this draft"
      composer.insertQuestion(question)
      #expect(composer.draft == "Keep this draft")
      composer.draft = ""
      composer.quick = AskQuickDraft(
        kind: .alarm, now: Date(timeIntervalSince1970: 1_792_314_000),
        calendar: Calendar(identifier: .gregorian))
      composer.insertQuestion(question)
      #expect(composer.draft.isEmpty)
      #expect(composer.quick?.kind == .alarm)
    }

    @Test
    func pastedNewlinesStayDraftUntilExplicitSubmission() async throws {
      let fixture = try AskFixture()
      defer { fixture.dispose() }
      try fixture.open()
      try await Task.sleep(for: .milliseconds(500))
      let input = try #require(fixture.input)
      UIPasteboard.general.string = "Remind me to call Alex tomorrow at 3pm\n"
      (input as? UIResponder)?.paste(nil)
      #expect(await fixture.waitForInput("Remind me to call Alex tomorrow at 3pm\n"))
      #expect(try fixture.container.mainContext.fetchCount(FetchDescriptor<OneTask>()) == 0)
      #expect(try fixture.container.mainContext.fetchCount(FetchDescriptor<ChatThread>()) == 0)
      #expect(fixture.inputText.contains("call Alex"))
      let editor = try #require(input as? any UITextInput)
      let all = try #require(
        editor.textRange(from: editor.beginningOfDocument, to: editor.endOfDocument))
      do {
        editor.selectedTextRange = all
        UIPasteboard.general.string = "First line\nSecond line\n"
        (input as? UIResponder)?.paste(nil)
        #expect(await fixture.waitForInput("First line\nSecond line\n"))
        #expect(fixture.inputText == "First line\nSecond line\n")
        #expect(try fixture.container.mainContext.fetchCount(FetchDescriptor<ChatThread>()) == 0)
        editor.selectedTextRange = editor.textRange(
          from: editor.endOfDocument, to: editor.endOfDocument)
        UIPasteboard.general.string = "\n"
        (input as? UIResponder)?.paste(nil)
        #expect(await fixture.waitForInput("First line\nSecond line\n\n"))
        #expect(try fixture.container.mainContext.fetchCount(FetchDescriptor<ChatThread>()) == 0)
        editor.selectedTextRange = editor.textRange(
          from: editor.beginningOfDocument, to: editor.endOfDocument)
        editor.setMarkedText("中文候选", selectedRange: NSRange(location: 4, length: 0))
        let native = try #require(input as? UITextView)
        #expect(native.markedTextRange != nil)
        #expect(
          native.delegate?.textView?(
            native,
            shouldChangeTextIn: NSRange(location: 0, length: 0), replacementText: "\n") == true)
        editor.unmarkText()
        try await Task.sleep(for: .milliseconds(100))
        #expect(try fixture.container.mainContext.fetchCount(FetchDescriptor<ChatThread>()) == 0)
      }
      print(
        "ASK_INPUT pasteAndSyntheticMarkedText tasks=\(try fixture.container.mainContext.fetchCount(FetchDescriptor<OneTask>())) draft=\(fixture.inputText.count)"
      )
    }
  }

  @MainActor
  private final class AskFixture {
    let suite = "AskInteraction.\(UUID())"
    let defaults: UserDefaults
    let container: ModelContainer
    let runtime = PlannerRuntime(
      now: { Date(timeIntervalSince1970: 1_792_314_000) }, nextID: { UUID() },
      calendar: Calendar(identifier: .gregorian), locale: Locale(identifier: "en_US"))
    let services: PlannerTestServices
    let presentation: PlannerPresentation
    var window: UIWindow?
    var previous: UIWindow?
    var host: UIViewController?
    init() throws {
      defaults = try #require(UserDefaults(suiteName: suite))
      let schema = Schema([
        OneTask.self, OneEvent.self, OneAlarm.self, OneList.self,
        ChatThread.self, ShareImportReceipt.self,
      ])
      container = try ModelContainer(
        for: schema,
        configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
      services = try PlannerTestServices(
        container: container, defaults: defaults, runtime: runtime, arguments: [])
      presentation = PlannerPresentation(runtime: runtime, defaults: defaults)
    }
    func open(thread: ChatThread? = nil) throws {
      let view = AskView(
        thread: thread, calendar: services.calendar, now: runtime.now,
        actions: services.actions, ledger: services.ledger, activity: services.activity,
        agentModel: .scripted([
          ScriptedModelClient.reply("Delayed fixture reply", delay: .seconds(2))
        ]),
        voice: VoiceInput(driver: LiveSpeechInputDriver()),
        presentation: presentation, greetingDay: { ButlerGreeting.Day() },
        offlineAgenda: { OfflineAgenda() },
        onBack: { _ in }, onAdded: { _ in }, onOpenDay: { _ in },
        onOpenTask: { _, _ in }, onOpenAlarm: { _, _ in }
      )
      .modelContainer(container)
      try show(UIHostingController(rootView: view))
    }
    func show(_ controller: UIViewController) throws {
      let scene = try #require(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      previous = scene.windows.first(where: \.isKeyWindow)
      let w = UIWindow(windowScene: scene)
      w.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
      w.rootViewController = controller
      host = controller
      window = w
      w.makeKeyAndVisible()
    }
    var views: [UIView] {
      func children(_ v: UIView) -> [UIView] { [v] + v.subviews.flatMap(children) }
      return host.map { children($0.view) } ?? []
    }
    var input: (any UIKeyInput)? {
      views.first(where: { $0 is UITextField || $0 is UITextView }) as? any UIKeyInput
    }
    var inputText: String {
      if let field = input as? UITextField { return field.text ?? "" }
      return (input as? UITextView)?.text ?? ""
    }
    func waitForInput(_ text: String) async -> Bool {
      for _ in 0..<100 {
        if inputText == text { return true }
        try? await Task.sleep(for: .milliseconds(50))
      }
      return false
    }
    func waitForLabel(_ text: String, present: Bool = true) async throws -> Bool {
      for _ in 0..<20 {
        let visible = try labels()
        if visible.contains(text) == present { return true }
        try await Task.sleep(for: .milliseconds(100))
      }
      print("ASK_SUGGESTIONS visible=\(try labels()) expected=\(text)")
      return false
    }
    func labels() throws -> String {
      let controller = try #require(host)
      controller.view.layoutIfNeeded()
      let data =
        UIGraphicsImageRenderer(bounds: controller.view.bounds).image { _ in
          controller.view.drawHierarchy(in: controller.view.bounds, afterScreenUpdates: true)
        }.pngData() ?? Data()
      let request = VNRecognizeTextRequest()
      request.recognitionLevel = .accurate
      request.recognitionLanguages = ["en-US"]
      try VNImageRequestHandler(data: data).perform([request])
      return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(
        separator: " ")
    }
    func dispose() {
      window?.endEditing(true)
      window?.isHidden = true
      window?.rootViewController = nil
      host = nil
      previous?.makeKey()
      services.dispose()
      defaults.removePersistentDomain(forName: suite)
    }
  }
#endif
