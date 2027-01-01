#if os(iOS)
  import AVFoundation
  import SwiftUI
  import TodayCore
  import TodayPlatform

  /// Finish requests a transcript. Stop always discards the recording or cancels the request.
  @MainActor
  package protocol SpeechInputDriving: AnyObject {
    func start(
      onTranscript: @escaping @MainActor (_ text: String, _ allowAutoSend: Bool) -> Void,
      onState: @escaping @MainActor (VoiceInput.State) -> Void) async
    func startStreaming(
      contextPhrases: [String],
      onPartial:
        @escaping @MainActor (_ committed: String, _ tail: String, _ tailJoins: Bool?) ->
        Void,
      onLevel:
        @escaping @MainActor (_ level: Double, _ elapsed: TimeInterval, _ quiet: Bool) ->
        Void,
      onTranscript: @escaping @MainActor (_ text: String, _ allowAutoSend: Bool) -> Void,
      onState: @escaping @MainActor (VoiceInput.State) -> Void) async
    func prewarm()
    func finish()
    func stop()
  }

  extension SpeechInputDriving {
    package func startStreaming(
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
      await start(onTranscript: { text in onTranscript(text, true) }, onState: onState)
    }

    package func prewarm() {}
  }

  @MainActor
  @Observable
  package final class VoiceInput {
    package enum State: Equatable {
      case idle, requesting, downloading(Double?), listening, transcribing, denied, unavailable,
        signedOut, failed
      case serviceError(String)
      var busy: Bool {
        switch self {
        case .requesting, .downloading, .listening, .transcribing: true
        default: false
        }
      }
    }

    package struct Delivery: Equatable {
      package let id: Int
      package let text: String
      package let sendImmediately: Bool
    }

    private static let waveformCapacity = 32

    package private(set) var state: State = .idle
    package private(set) var transcript = ""
    package private(set) var delivery: Delivery?
    package private(set) var liveCommitted = ""
    package private(set) var liveTail = ""
    package private(set) var liveTailJoins: Bool?
    package private(set) var level: Double = 0
    package private(set) var waveform: [Double] = Array(repeating: 0, count: waveformCapacity)
    package private(set) var elapsed: TimeInterval = 0
    package private(set) var isQuiet = false
    package private(set) var isHeld = false
    package private(set) var holdIntent: VoiceHoldIntent = .keep
    package private(set) var sendAfterFinish = false

    @ObservationIgnored private let driver: any SpeechInputDriving
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var deliveryCounter = 0

    package init(driver: any SpeechInputDriving) { self.driver = driver }

    package var hasLiveTranscript: Bool {
      !liveCommitted.isEmpty || !liveTail.isEmpty
    }

    package func prewarm() {
      driver.prewarm()
    }

    package func finish(andSend: Bool = false) {
      let wasHeld = isHeld
      isHeld = false
      holdIntent = .keep
      switch state {
      case .requesting:
        stop()
      case .downloading:
        if wasHeld { stop() }
      case .listening:
        sendAfterFinish = andSend
        driver.finish()
      default:
        break
      }
    }

    package func unlockHold() {
      isHeld = false
      holdIntent = .keep
    }

    package func updateHoldIntent(_ intent: VoiceHoldIntent) {
      holdIntent = intent
    }

    package func consumeDelivery() {
      delivery = nil
    }

    func startFromTap(contextPhrases: [String] = [], held: Bool = false) {
      guard !state.busy else { return }
      let token = beginSession(held: held)
      Task { [weak self] in
        guard let self, self.generation == token else { return }
        await runDriver(token: token, contextPhrases: contextPhrases)
      }
    }

    package func start(contextPhrases: [String] = [], held: Bool = false) async {
      guard !state.busy else { return }
      let token = beginSession(held: held)
      await runDriver(token: token, contextPhrases: contextPhrases)
    }

    private func beginSession(held: Bool) -> Int {
      generation += 1
      let token = generation
      state = .requesting
      transcript = ""
      delivery = nil
      liveCommitted = ""
      liveTail = ""
      liveTailJoins = nil
      level = 0
      waveform = Array(repeating: 0, count: Self.waveformCapacity)
      elapsed = 0
      isQuiet = false
      isHeld = held
      holdIntent = .keep
      sendAfterFinish = false
      return token
    }

    private func runDriver(token: Int, contextPhrases: [String]) async {
      await driver.startStreaming(
        contextPhrases: contextPhrases,
        onPartial: { [weak self] committed, tail, tailJoins in
          guard let self, self.generation == token else { return }
          self.liveCommitted = committed
          self.liveTail = tail
          self.liveTailJoins = tailJoins
          if !committed.isEmpty || !tail.isEmpty {
            self.isQuiet = false
          }
        },
        onLevel: { [weak self] level, elapsed, quiet in
          guard let self, self.generation == token else { return }
          self.level = level
          self.elapsed = elapsed
          self.isQuiet = quiet && !self.hasLiveTranscript
          var next = self.waveform
          if next.count >= Self.waveformCapacity {
            next.removeFirst(next.count - Self.waveformCapacity + 1)
          }
          next.append(level)
          self.waveform = next
        },
        onTranscript: { [weak self] text, allowAutoSend in
          guard let self, self.generation == token else { return }
          let sendNow = self.sendAfterFinish && allowAutoSend
          self.sendAfterFinish = false
          self.transcript = text
          self.deliveryCounter += 1
          self.delivery = Delivery(id: self.deliveryCounter, text: text, sendImmediately: sendNow)
        },
        onState: { [weak self] state in
          guard let self, self.generation == token else { return }
          self.state = state
          if !state.busy {
            self.isHeld = false
            self.holdIntent = .keep
            self.sendAfterFinish = false
          }
        })
    }

    package func stop() {
      generation += 1
      driver.stop()
      state = .idle
      transcript = ""
      delivery = nil
      liveCommitted = ""
      liveTail = ""
      liveTailJoins = nil
      level = 0
      waveform = Array(repeating: 0, count: Self.waveformCapacity)
      elapsed = 0
      isQuiet = false
      isHeld = false
      holdIntent = .keep
      sendAfterFinish = false
    }
  }

  /// Cloud fallback recorder driver used when remote transcription is explicitly wired.
  @MainActor
  package final class LiveSpeechInputDriver: NSObject, SpeechInputDriving, AVAudioRecorderDelegate {
    private var recorder: AVAudioRecorder?
    private var file: URL?
    private var interruption: Task<Void, Never>?
    private var upload: Task<Void, Never>?
    private var onTranscript: (@MainActor (String) -> Void)?
    private var onState: (@MainActor (VoiceInput.State) -> Void)?
    private var sessionActive = false
    private var generation = 0
    private var accountToken: String?

    package override init() { super.init() }

    package func start(
      onTranscript: @escaping @MainActor (String) -> Void,
      onState: @escaping @MainActor (VoiceInput.State) -> Void
    ) async {
      stop()
      #if targetEnvironment(simulator)
        onState(.unavailable)
      #else
        guard let bearer = AIService.bearer else {
          onState(.signedOut)
          return
        }
        let token = generation
        let mic = await AVAudioApplication.requestRecordPermission()
        guard generation == token, !Task.isCancelled else { return }
        guard mic else {
          onState(.denied)
          return
        }
        accountToken = bearer
        self.onTranscript = onTranscript
        self.onState = onState
        do {
          let session = AVAudioSession.sharedInstance()
          try session.setCategory(.record, mode: .default)
          try session.setActive(true)
          sessionActive = true
          let url = URL.temporaryDirectory.appending(path: "today-voice-\(UUID()).m4a")
          file = url
          let audio = try AVAudioRecorder(
            url: url,
            settings: [
              AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 24_000,
              AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000,
            ])
          recorder = audio
          audio.delegate = self
          guard audio.prepareToRecord() else { return end(.unavailable) }
          try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
          guard audio.record(forDuration: 90) else { return end(.unavailable) }
          interruption = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(
              named: AVAudioSession.interruptionNotification)
            {
              guard let self, self.generation == token, !Task.isCancelled else { return }
              end(.unavailable)
              return
            }
          }
          onState(.listening)
        } catch {
          end(.unavailable)
        }
      #endif
    }

    nonisolated package func audioRecorderDidFinishRecording(
      _ recorder: AVAudioRecorder, successfully flag: Bool
    ) {
      let url = recorder.url
      Task { @MainActor [weak self] in
        guard let self, self.file == url else { return }
        if flag { finish() } else { end(.unavailable) }
      }
    }

    nonisolated package func audioRecorderEncodeErrorDidOccur(
      _ recorder: AVAudioRecorder, error: (any Error)?
    ) {
      let url = recorder.url
      Task { @MainActor [weak self] in
        guard let self, self.file == url else { return }
        end(.unavailable)
      }
    }

    package func finish() {
      guard let file, recorder != nil else { return }
      releaseMicrophone()
      let data = try? Data(contentsOf: file)
      removeRecording()
      guard let data else { return end(.failed) }
      onState?(.transcribing)
      let token = generation
      upload = Task { [weak self] in
        guard let self, self.generation == token, !Task.isCancelled else { return }
        guard let accountToken, AIService.bearer == accountToken else { return end(.signedOut) }
        do {
          let text = try await AIService.transcribe(data)
          guard generation == token, !Task.isCancelled else { return }
          guard AIService.bearer == accountToken else { return end(.signedOut) }
          onTranscript?(text)
          end(.idle)
        } catch {
          guard generation == token, !Task.isCancelled else { return }
          guard AIService.bearer == accountToken else { return end(.signedOut) }
          if let failure = error as? AIService.Failure {
            end(.serviceError(failure.localizedDescription))
          } else {
            end(.failed)
          }
        }
      }
    }

    private func releaseMicrophone() {
      interruption?.cancel()
      interruption = nil
      recorder?.delegate = nil
      recorder?.stop()
      recorder = nil
      if sessionActive {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        sessionActive = false
      }
    }

    private func removeRecording() {
      if let file { try? FileManager.default.removeItem(at: file) }
      file = nil
    }

    private func end(_ state: VoiceInput.State) {
      let callback = onState
      stop()
      callback?(state)
    }

    package func stop() {
      generation += 1
      upload?.cancel()
      upload = nil
      releaseMicrophone()
      removeRecording()
      accountToken = nil
      onTranscript = nil
      onState = nil
    }
  }
#endif
