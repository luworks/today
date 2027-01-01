#if os(iOS) && !TODAY_MOCK
  import AVFoundation
  import CTinyASR
  import FeatureAsk
  import Foundation
  import TinyASR
  import TodayCore

  actor TinyASRModelStore {
    struct LocalModelPaths: Sendable {
      let vad: URL
      let lid: URL
      let chinese: URL
      let english: URL

      func asrURL(forLanguage code: String) -> URL {
        TinyASRModelCatalog.modelFile(forLanguage: code) == TinyASRModelCatalog.chinese
          ? chinese : english
      }
    }

    enum StoreError: Error, Sendable {
      case storageUnavailable
      case downloadFailed
      case checksumMismatch
    }

    private func storageDirectory() throws -> URL {
      guard
        let appSupport = FileManager.default.urls(
          for: .applicationSupportDirectory, in: .userDomainMask
        ).first
      else {
        throw StoreError.storageUnavailable
      }
      var dir = appSupport.appending(
        path: "Today/TinyASR/\(TinyASRModelCatalog.revision)", directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try? dir.setResourceValues(values)
      return dir
    }

    private func existingFileURL(for file: TinyASRModelFile, in dir: URL) -> URL? {
      let url = dir.appending(path: file.localFilename)
      guard
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
        let size = attrs[.size] as? NSNumber,
        size.int64Value > 0
      else {
        return nil
      }
      return url
    }

    func localPathsIfReady() -> LocalModelPaths? {
      guard let dir = try? storageDirectory() else { return nil }
      guard
        let vad = existingFileURL(for: TinyASRModelCatalog.vad, in: dir),
        let lid = existingFileURL(for: TinyASRModelCatalog.lid, in: dir),
        let chinese = existingFileURL(for: TinyASRModelCatalog.chinese, in: dir),
        let english = existingFileURL(for: TinyASRModelCatalog.english, in: dir)
      else {
        return nil
      }
      return LocalModelPaths(vad: vad, lid: lid, chinese: chinese, english: english)
    }

    func ensureModels(
      onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> LocalModelPaths {
      if let ready = localPathsIfReady() {
        onProgress(1)
        return ready
      }

      let dir = try storageDirectory()
      let missing = TinyASRModelCatalog.requiredFiles.filter {
        existingFileURL(for: $0, in: dir) == nil
      }
      let totalBytes = missing.reduce(Int64(0)) { $0 + $1.compressedByteCount }
      var completedBeforeFile: Int64 = 0

      for file in missing {
        try Task.checkCancellation()
        let baseCompleted = completedBeforeFile
        let tempGz = FileManager.default.temporaryDirectory
          .appending(path: "tinyasr-\(file.id)-\(UUID().uuidString).gz")
        let tempOut = dir.appending(path: ".\(file.localFilename).\(UUID().uuidString).tmp")
        defer {
          try? FileManager.default.removeItem(at: tempGz)
          try? FileManager.default.removeItem(at: tempOut)
        }

        try await FileDownloader.download(
          from: file.downloadURL,
          to: tempGz
        ) { written in
          let fraction = TinyASRModelCatalog.progressFraction(
            completedBytes: baseCompleted + written,
            totalBytes: totalBytes
          )
          onProgress(fraction)
        }

        try Task.checkCancellation()
        let actualHash = try GzipDecompressor.sha256Hex(of: tempGz)
        guard actualHash == file.compressedSHA256 else {
          throw StoreError.checksumMismatch
        }

        try GzipDecompressor.decompress(source: tempGz, destination: tempOut)
        let destination = dir.appending(path: file.localFilename)
        if FileManager.default.fileExists(atPath: destination.path) {
          try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.moveItem(at: tempOut, to: destination)
        completedBeforeFile += file.compressedByteCount
        onProgress(
          TinyASRModelCatalog.progressFraction(
            completedBytes: completedBeforeFile, totalBytes: totalBytes))
      }

      guard let ready = localPathsIfReady() else {
        throw StoreError.downloadFailed
      }
      return ready
    }
  }

  private final class FileDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let onBytesWritten: @Sendable (Int64) -> Void
    private var continuation: CheckedContinuation<Void, any Error>?
    private let lock = NSLock()
    private var finished = false

    private init(destination: URL, onBytesWritten: @escaping @Sendable (Int64) -> Void) {
      self.destination = destination
      self.onBytesWritten = onBytesWritten
    }

    static func download(
      from url: URL,
      to destination: URL,
      onBytesWritten: @escaping @Sendable (Int64) -> Void
    ) async throws {
      let delegate = FileDownloader(destination: destination, onBytesWritten: onBytesWritten)
      let config = URLSessionConfiguration.ephemeral
      config.timeoutIntervalForRequest = 30
      config.timeoutIntervalForResource = 300
      let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
      let task = session.downloadTask(with: url)

      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
          delegate.start(task: task, continuation: continuation)
        }
      } onCancel: {
        task.cancel()
        session.invalidateAndCancel()
      }
      session.finishTasksAndInvalidate()
    }

    private func start(
      task: URLSessionDownloadTask,
      continuation: CheckedContinuation<Void, any Error>
    ) {
      lock.withLock {
        self.continuation = continuation
      }
      task.resume()
    }

    private func complete(with result: Result<Void, any Error>) {
      let cont: CheckedContinuation<Void, any Error>? = lock.withLock {
        guard !finished else { return nil }
        finished = true
        let c = continuation
        continuation = nil
        return c
      }
      cont?.resume(with: result)
    }

    func urlSession(
      _ session: URLSession,
      downloadTask: URLSessionDownloadTask,
      didWriteData bytesWritten: Int64,
      totalBytesWritten: Int64,
      totalBytesExpectedToWrite: Int64
    ) {
      onBytesWritten(totalBytesWritten)
    }

    func urlSession(
      _ session: URLSession,
      downloadTask: URLSessionDownloadTask,
      didFinishDownloadingTo location: URL
    ) {
      if let http = downloadTask.response as? HTTPURLResponse,
        !(200..<300).contains(http.statusCode)
      {
        complete(with: .failure(TinyASRModelStore.StoreError.downloadFailed))
        return
      }
      do {
        if FileManager.default.fileExists(atPath: destination.path) {
          try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.moveItem(at: location, to: destination)
        complete(with: .success(()))
      } catch {
        complete(with: .failure(error))
      }
    }

    func urlSession(
      _ session: URLSession,
      task: URLSessionTask,
      didCompleteWithError error: (any Error)?
    ) {
      if let error {
        complete(with: .failure(error))
      }
    }
  }

  private final class TinylidHandle: @unchecked Sendable {
    let pointer: OpaquePointer
    init(_ pointer: OpaquePointer) { self.pointer = pointer }
    deinit { tinylid_free(pointer) }
  }

  private struct AudioChunk: Sendable {
    let samples: [Float]
    let decibels: Double
    let durationMs: Double
  }

  /// Runs on CoreAudio's tap thread to resample input buffers into 16 kHz mono Float32 chunks.
  private final class AudioTapBridge: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let targetFormat: AVAudioFormat
    private let continuation: AsyncStream<AudioChunk>.Continuation

    init?(
      inputFormat: AVAudioFormat,
      continuation: AsyncStream<AudioChunk>.Continuation
    ) {
      guard
        let target = AVAudioFormat(
          commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
        let converter = AVAudioConverter(from: inputFormat, to: target)
      else {
        return nil
      }
      self.converter = converter
      self.targetFormat = target
      self.continuation = continuation
    }

    func handle(_ buffer: AVAudioPCMBuffer) {
      guard buffer.frameLength > 0 else { return }
      let ratio = 16_000.0 / buffer.format.sampleRate
      let outCapacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 256)
      guard
        let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity)
      else { return }

      var conversionError: NSError?
      var consumed = false
      converter.convert(to: output, error: &conversionError) { _, outStatus in
        if consumed {
          outStatus.pointee = .noDataNow
          return nil
        }
        consumed = true
        outStatus.pointee = .haveData
        return buffer
      }
      guard conversionError == nil, output.frameLength > 0,
        let channel = output.floatChannelData?[0]
      else { return }

      let raw = Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
      let sanitized = VoiceMeterMath.sanitizePCM(raw)
      let decibels = VoiceMeterMath.pcmDecibels(sanitized)
      let durationMs = Double(sanitized.count) / 16.0
      continuation.yield(AudioChunk(samples: sanitized, decibels: decibels, durationMs: durationMs))
    }

    func finish() {
      continuation.finish()
    }
  }

  actor TinyASREngine {
    struct StreamSnapshot: Sendable {
      let committed: String
      let tail: String
    }

    private enum StreamPhase {
      case detecting(
        paths: TinyASRModelStore.LocalModelPaths,
        fallbackLocales: [String],
        contextPhrases: [String],
        bufferedPCM: [Float]
      )
      case streaming(
        recognizer: TinyASR.StreamingRecognizer,
        pendingPCM: [Float],
        committed: [Word],
        partialOpen: [Word],
        partialTail: [Word]
      )
    }

    /// 0.8 s of speech before running tinylid; 1.5 s upper bound if speech starts quietly.
    private static let lidMinSpeechSamples = 12_800
    private static let lidMaxWaitSamples = 24_000
    /// 200 ms chunks balance responsive live partials against low CPU usage.
    private static let streamPushChunkSamples = 3_200
    private static let initialReplayChunkSamples = 16_000

    private var lidModel: TinylidHandle?
    private var cachedASR: (packID: String, model: TinyASR.Model)?
    private var activeStream: StreamPhase?

    func prewarm(
      paths: TinyASRModelStore.LocalModelPaths,
      fallbackLocales: [String]
    ) {
      _ = try? ensureLIDModel(paths: paths)
      let primary = TinyASRModelCatalog.normalizedLanguage(
        detected: nil, fallbackLocales: fallbackLocales)
      _ = try? loadModel(forLanguage: primary, paths: paths)
    }

    func beginStreaming(
      paths: TinyASRModelStore.LocalModelPaths,
      fallbackLocales: [String],
      contextPhrases: [String]
    ) {
      activeStream = .detecting(
        paths: paths,
        fallbackLocales: fallbackLocales,
        contextPhrases: contextPhrases,
        bufferedPCM: []
      )
    }

    func ingest(_ samples: [Float], heardSpeech: Bool) throws -> StreamSnapshot? {
      guard !samples.isEmpty, let phase = activeStream else { return nil }
      switch phase {
      case .detecting(let paths, let fallbackLocales, let contextPhrases, var bufferedPCM):
        bufferedPCM.append(contentsOf: samples)
        let readyForLID =
          (heardSpeech && bufferedPCM.count >= Self.lidMinSpeechSamples)
          || bufferedPCM.count >= Self.lidMaxWaitSamples
        guard readyForLID else {
          activeStream = .detecting(
            paths: paths, fallbackLocales: fallbackLocales,
            contextPhrases: contextPhrases, bufferedPCM: bufferedPCM)
          return nil
        }

        let detected = try detectLanguage(pcm: bufferedPCM, paths: paths)
        if case .noSpeech = detected, bufferedPCM.count < Self.lidMaxWaitSamples {
          activeStream = .detecting(
            paths: paths, fallbackLocales: fallbackLocales,
            contextPhrases: contextPhrases, bufferedPCM: bufferedPCM)
          return nil
        }

        let language: String
        switch detected {
        case .language(let code):
          language = TinyASRModelCatalog.normalizedLanguage(
            detected: code, fallbackLocales: fallbackLocales)
        case .fallback, .noSpeech:
          language = TinyASRModelCatalog.normalizedLanguage(
            detected: nil, fallbackLocales: fallbackLocales)
        }

        let recognizer = try makeRecognizer(
          language: language, paths: paths, contextPhrases: contextPhrases)
        var committed: [Word] = []
        var partialOpen: [Word] = []
        var partialTail: [Word] = []
        var offset = 0
        while offset < bufferedPCM.count {
          let end = min(offset + Self.initialReplayChunkSamples, bufferedPCM.count)
          let events = try recognizer.push(Array(bufferedPCM[offset..<end]))
          apply(
            events: events, committed: &committed,
            partialOpen: &partialOpen, partialTail: &partialTail)
          offset = end
        }
        activeStream = .streaming(
          recognizer: recognizer,
          pendingPCM: [],
          committed: committed,
          partialOpen: partialOpen,
          partialTail: partialTail
        )
        return snapshot(committed: committed, partialOpen: partialOpen, partialTail: partialTail)

      case .streaming(
        let recognizer, var pendingPCM, var committed, var partialOpen, var partialTail):
        pendingPCM.append(contentsOf: samples)
        guard pendingPCM.count >= Self.streamPushChunkSamples else {
          activeStream = .streaming(
            recognizer: recognizer, pendingPCM: pendingPCM,
            committed: committed, partialOpen: partialOpen, partialTail: partialTail)
          return nil
        }
        let batch = pendingPCM
        pendingPCM = []
        let events = try recognizer.push(batch)
        apply(
          events: events, committed: &committed,
          partialOpen: &partialOpen, partialTail: &partialTail)
        activeStream = .streaming(
          recognizer: recognizer, pendingPCM: pendingPCM,
          committed: committed, partialOpen: partialOpen, partialTail: partialTail)
        guard !events.isEmpty else { return nil }
        return snapshot(committed: committed, partialOpen: partialOpen, partialTail: partialTail)
      }
    }

    func finishStreaming() throws -> String {
      guard let phase = activeStream else { return "" }
      activeStream = nil

      switch phase {
      case .detecting(let paths, let fallbackLocales, let contextPhrases, let bufferedPCM):
        guard !bufferedPCM.isEmpty else { return "" }
        let detected = try detectLanguage(pcm: bufferedPCM, paths: paths)
        if case .noSpeech = detected { return "" }
        let language: String
        switch detected {
        case .language(let code):
          language = TinyASRModelCatalog.normalizedLanguage(
            detected: code, fallbackLocales: fallbackLocales)
        case .fallback:
          language = TinyASRModelCatalog.normalizedLanguage(
            detected: nil, fallbackLocales: fallbackLocales)
        case .noSpeech:
          return ""
        }
        let recognizer = try makeRecognizer(
          language: language, paths: paths, contextPhrases: contextPhrases)
        var committed: [Word] = []
        var partialOpen: [Word] = []
        var partialTail: [Word] = []
        var offset = 0
        while offset < bufferedPCM.count {
          let end = min(offset + Self.initialReplayChunkSamples, bufferedPCM.count)
          let events = try recognizer.push(Array(bufferedPCM[offset..<end]))
          apply(
            events: events, committed: &committed,
            partialOpen: &partialOpen, partialTail: &partialTail)
          offset = end
        }
        let finalEvents = try recognizer.finish()
        apply(
          events: finalEvents, committed: &committed,
          partialOpen: &partialOpen, partialTail: &partialTail)
        let finalWords = committed.isEmpty ? (partialOpen + partialTail) : committed
        return Word.render(finalWords).trimmingCharacters(in: .whitespacesAndNewlines)

      case .streaming(
        let recognizer, let pendingPCM, var committed, var partialOpen, var partialTail):
        if !pendingPCM.isEmpty {
          let events = try recognizer.push(pendingPCM)
          apply(
            events: events, committed: &committed,
            partialOpen: &partialOpen, partialTail: &partialTail)
        }
        let finalEvents = try recognizer.finish()
        apply(
          events: finalEvents, committed: &committed,
          partialOpen: &partialOpen, partialTail: &partialTail)
        let finalWords = committed.isEmpty ? (partialOpen + partialTail) : committed
        return Word.render(finalWords).trimmingCharacters(in: .whitespacesAndNewlines)
      }
    }

    func cancelStreaming() {
      activeStream = nil
    }

    private func makeRecognizer(
      language: String,
      paths: TinyASRModelStore.LocalModelPaths,
      contextPhrases: [String]
    ) throws -> TinyASR.StreamingRecognizer {
      let model = try loadModel(forLanguage: language, paths: paths)
      let recognizer = try model.makeStreamingRecognizer(
        language: language, beamWidth: 4, lowCPU: false)
      if !contextPhrases.isEmpty {
        try? recognizer.setContextPhrases(
          Array(contextPhrases.prefix(VoiceContextPhrases.maxPhrases)))
      }
      return recognizer
    }

    private func apply(
      events: [RecognitionEvent],
      committed: inout [Word],
      partialOpen: inout [Word],
      partialTail: inout [Word]
    ) {
      for event in events {
        switch event.type {
        case "commit":
          if let words = event.words {
            committed.append(contentsOf: words)
          }
          partialOpen = []
          partialTail = []
        case "replace":
          if let words = event.words {
            committed = words
          }
          partialOpen = []
          partialTail = []
        case "partial":
          partialOpen = event.open ?? []
          partialTail = event.tail ?? []
        default:
          break
        }
      }
    }

    private func snapshot(
      committed: [Word],
      partialOpen: [Word],
      partialTail: [Word]
    ) -> StreamSnapshot {
      let committedText = Word.render(committed).trimmingCharacters(in: .whitespacesAndNewlines)
      let tailText = Word.render(partialOpen + partialTail)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      return StreamSnapshot(committed: committedText, tail: tailText)
    }

    private enum LIDOutcome {
      case language(String)
      case noSpeech
      case fallback
    }

    private func detectLanguage(
      pcm: [Float],
      paths: TinyASRModelStore.LocalModelPaths
    ) throws -> LIDOutcome {
      let lid = try ensureLIDModel(paths: paths).pointer
      var langBuf = [CChar](repeating: 0, count: 32)
      var prob: Float = 0
      let rc: Int32 = pcm.withUnsafeBufferPointer { pcmPtr in
        guard let base = pcmPtr.baseAddress else { return 0 }
        return TinyASRModelCatalog.lidCandidates.withCString { candidates in
          tinylid_detect(lid, base, pcmPtr.count, candidates, &langBuf, langBuf.count, &prob)
        }
      }
      if rc == 0 { return .noSpeech }
      if rc == 1 {
        let code = langBuf.withUnsafeBufferPointer { buf -> String in
          let bytes = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
          return String(decoding: bytes, as: UTF8.self)
        }
        if !code.isEmpty { return .language(code) }
      }
      return .fallback
    }

    private func ensureLIDModel(
      paths: TinyASRModelStore.LocalModelPaths
    ) throws -> TinylidHandle {
      if let lidModel { return lidModel }
      let lidData = try Data(contentsOf: paths.lid)
      let loaded: OpaquePointer? = lidData.withUnsafeBytes { raw in
        guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
        return tinylid_load(base, raw.count)
      }
      guard let loaded else {
        throw TinyASRError.native("Failed to load language identification model.")
      }
      if let vadData = try? Data(contentsOf: paths.vad) {
        _ = vadData.withUnsafeBytes { raw in
          guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return Int32(-1) }
          return tinylid_set_vad(loaded, base, raw.count)
        }
      }
      tinylid_set_threads(loaded, 2)
      let handle = TinylidHandle(loaded)
      lidModel = handle
      return handle
    }

    private func loadModel(
      forLanguage language: String,
      paths: TinyASRModelStore.LocalModelPaths
    ) throws -> TinyASR.Model {
      let pack = TinyASRModelCatalog.modelFile(forLanguage: language)
      if let cachedASR, cachedASR.packID == pack.id {
        return cachedASR.model
      }
      // Drop the previous language pack first to keep peak RAM around ~50 MB.
      cachedASR = nil
      let model = try TinyASR.Model(
        asrURL: paths.asrURL(forLanguage: language),
        vadURL: paths.vad,
        threads: 4
      )
      cachedASR = (pack.id, model)
      return model
    }
  }

  /// On-device real-time speech recognition powered by Telegram's TinyASR + tinylid (Chinese & English).
  @MainActor
  final class TinyASRSpeechDriver: SpeechInputDriving {
    private static let stopTailPadDuration: Duration = .milliseconds(120)
    private static let maxRecordingSeconds: TimeInterval = VoiceClockFormat.maxDurationSeconds
    private static let meterIntervalSeconds: TimeInterval = 0.058

    private let modelStore = TinyASRModelStore()
    private let engine = TinyASREngine()
    private var audioEngine: AVAudioEngine?
    private var tapBridge: AudioTapBridge?
    private var interruption: Task<Void, Never>?
    private var downloadTask: Task<TinyASRModelStore.LocalModelPaths, any Error>?
    private var streamTask: Task<Void, Never>?
    private var tailPadTask: Task<Void, Never>?
    private var prewarmTask: Task<Void, Never>?
    private var onPartial: (@MainActor (_ committed: String, _ tail: String) -> Void)?
    private var onLevel:
      (@MainActor (_ level: Double, _ elapsed: TimeInterval, _ quiet: Bool) -> Void)?
    private var onTranscript: (@MainActor (String) -> Void)?
    private var onState: (@MainActor (VoiceInput.State) -> Void)?
    private var sessionActive = false
    private var finishing = false
    private var generation = 0

    init() {}

    func prewarm() {
      guard prewarmTask == nil else { return }
      let locales = Locale.preferredLanguages
      prewarmTask = Task.detached(priority: .utility) { [modelStore, engine] in
        guard let paths = await modelStore.localPathsIfReady() else { return }
        await engine.prewarm(paths: paths, fallbackLocales: locales)
      }
    }

    func start(
      onTranscript: @escaping @MainActor (String) -> Void,
      onState: @escaping @MainActor (VoiceInput.State) -> Void
    ) async {
      await startStreaming(
        contextPhrases: [],
        onPartial: { _, _ in },
        onLevel: { _, _, _ in },
        onTranscript: onTranscript,
        onState: onState
      )
    }

    func startStreaming(
      contextPhrases: [String],
      onPartial: @escaping @MainActor (_ committed: String, _ tail: String) -> Void,
      onLevel:
        @escaping @MainActor (_ level: Double, _ elapsed: TimeInterval, _ quiet: Bool) -> Void,
      onTranscript: @escaping @MainActor (String) -> Void,
      onState: @escaping @MainActor (VoiceInput.State) -> Void
    ) async {
      stop()
      #if targetEnvironment(simulator)
        // CoreAudio input can deadlock in the simulator.
        onState(.unavailable)
      #else
        let token = generation
        let mic = await AVAudioApplication.requestRecordPermission()
        guard generation == token, !Task.isCancelled else { return }
        guard mic else {
          onState(.denied)
          return
        }
        self.onPartial = onPartial
        self.onLevel = onLevel
        self.onTranscript = onTranscript
        self.onState = onState

        let paths: TinyASRModelStore.LocalModelPaths
        if let ready = await modelStore.localPathsIfReady() {
          paths = ready
        } else {
          onState(.downloading(0))
          let task = Task { [modelStore] in
            try await modelStore.ensureModels { [weak self] fraction in
              Task { @MainActor [weak self] in
                guard let self, self.generation == token else { return }
                self.onState?(.downloading(fraction))
              }
            }
          }
          downloadTask = task
          do {
            paths = try await task.value
            downloadTask = nil
          } catch {
            downloadTask = nil
            guard generation == token, !Task.isCancelled else { return }
            end(
              .serviceError(
                "Couldn’t download the voice model. Connect to the internet and try again."))
            return
          }
        }
        guard generation == token, !Task.isCancelled else { return }

        let locales = Locale.preferredLanguages
        await engine.beginStreaming(
          paths: paths,
          fallbackLocales: locales,
          contextPhrases: contextPhrases
        )
        guard generation == token, !Task.isCancelled else { return }

        do {
          let session = AVAudioSession.sharedInstance()
          try session.setCategory(.record, mode: .measurement)
          try session.setActive(true)
          sessionActive = true

          let audio = AVAudioEngine()
          let inputNode = audio.inputNode
          let inputFormat = inputNode.outputFormat(forBus: 0)
          guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            end(.unavailable)
            return
          }

          let (chunkStream, continuation) = AsyncStream<AudioChunk>.makeStream(
            bufferingPolicy: .bufferingNewest(256))
          guard let bridge = AudioTapBridge(inputFormat: inputFormat, continuation: continuation)
          else {
            continuation.finish()
            end(.unavailable)
            return
          }

          inputNode.installTap(onBus: 0, bufferSize: 1_024, format: inputFormat) { buffer, _ in
            bridge.handle(buffer)
          }
          audio.prepare()
          try audio.start()
          audioEngine = audio
          tapBridge = bridge

          interruption = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(
              named: AVAudioSession.interruptionNotification)
            {
              guard let self, self.generation == token, !Task.isCancelled else { return }
              if !self.finishing {
                self.finish()
              }
              return
            }
          }

          onState(.listening)

          let startedAt = Date.now
          streamTask = Task.detached(priority: .userInitiated) { [weak self, engine] in
            var gate = VoiceSpeechGate()
            var hasTranscript = false
            var lastMeterAt = Date.distantPast
            var peakLevelSinceMeter = 0.0

            do {
              for await chunk in chunkStream {
                if Task.isCancelled { return }
                gate.ingest(decibels: chunk.decibels, durationMs: chunk.durationMs)
                let level = VoiceMeterMath.decibelLevel(chunk.decibels)
                peakLevelSinceMeter = max(peakLevelSinceMeter, level)

                let now = Date.now
                let elapsed = now.timeIntervalSince(startedAt)
                if now.timeIntervalSince(lastMeterAt) >= Self.meterIntervalSeconds {
                  let emitLevel = peakLevelSinceMeter
                  let quiet = gate.shouldShowQuietNotice(hasTranscript: hasTranscript)
                  peakLevelSinceMeter = 0
                  lastMeterAt = now
                  await MainActor.run { [weak self] in
                    guard let self, self.generation == token, !self.finishing else { return }
                    self.onLevel?(emitLevel, elapsed, quiet)
                    if elapsed >= Self.maxRecordingSeconds {
                      self.finish()
                    }
                  }
                }

                if let snapshot = try await engine.ingest(
                  chunk.samples, heardSpeech: gate.heardSpeech)
                {
                  if !snapshot.committed.isEmpty || !snapshot.tail.isEmpty {
                    hasTranscript = true
                  }
                  await MainActor.run { [weak self] in
                    guard let self, self.generation == token else { return }
                    self.onPartial?(snapshot.committed, snapshot.tail)
                  }
                }
              }

              if Task.isCancelled { return }
              let finalText = try await engine.finishStreaming()
              await MainActor.run { [weak self] in
                guard let self, self.generation == token else { return }
                if finalText.isEmpty {
                  self.end(.serviceError("No speech detected. Try again."))
                } else {
                  self.onTranscript?(finalText)
                  self.end(.idle)
                }
              }
            } catch {
              await MainActor.run { [weak self] in
                guard let self, self.generation == token else { return }
                self.end(.failed)
              }
            }
          }
        } catch {
          end(.unavailable)
        }
      #endif
    }

    func finish() {
      guard audioEngine != nil, !finishing else { return }
      finishing = true
      onState?(.transcribing)
      let token = generation
      // Capture ~120 ms of trailing audio so the last syllable is not clipped on tap/release.
      tailPadTask?.cancel()
      tailPadTask = Task { [weak self] in
        try? await Task.sleep(for: Self.stopTailPadDuration)
        guard let self, self.generation == token, !Task.isCancelled else { return }
        self.releaseMicrophone(finishStream: true)
      }
    }

    private func releaseMicrophone(finishStream: Bool) {
      interruption?.cancel()
      interruption = nil
      if let audioEngine {
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
      }
      audioEngine = nil
      if finishStream {
        tapBridge?.finish()
      }
      tapBridge = nil
      if sessionActive {
        try? AVAudioSession.sharedInstance().setActive(
          false, options: .notifyOthersOnDeactivation)
        sessionActive = false
      }
    }

    private func end(_ state: VoiceInput.State) {
      let callback = onState
      stop()
      callback?(state)
    }

    func stop() {
      generation += 1
      finishing = false
      tailPadTask?.cancel()
      tailPadTask = nil
      downloadTask?.cancel()
      downloadTask = nil
      streamTask?.cancel()
      streamTask = nil
      releaseMicrophone(finishStream: true)
      Task { [engine] in
        await engine.cancelStreaming()
      }
      onPartial = nil
      onLevel = nil
      onTranscript = nil
      onState = nil
    }
  }
#endif
