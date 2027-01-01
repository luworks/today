#if os(iOS) && !TODAY_MOCK
  import AVFoundation
  import CTinyASR
  import FeatureAsk
  import Foundation
  import TinyASR
  import TodayCore
  import UIKit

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

  private struct RawAudioPacket: Sendable {
    let samples: [Float]
    let sampleRate: Double
  }

  /// Installs the CoreAudio tap from a nonisolated context so Swift 6 never emits a MainActor check on the audio thread.
  private enum AudioTapInstaller {
    nonisolated static func install(
      on node: AVAudioInputNode,
      format: AVAudioFormat,
      continuation: AsyncStream<RawAudioPacket>.Continuation
    ) {
      let sampleRate = format.sampleRate
      node.installTap(onBus: 0, bufferSize: 1_024, format: format) { buffer, _ in
        let count = Int(buffer.frameLength)
        guard count > 0, let channel = buffer.floatChannelData?[0] else { return }
        let samples = Array(UnsafeBufferPointer(start: channel, count: count))
        _ = continuation.yield(RawAudioPacket(samples: samples, sampleRate: sampleRate))
      }
    }
  }

  /// Stateful 16 kHz mono Float32 resampler run on the background consumer task, with end-of-stream draining.
  private final class PCMResampler {
    private let sourceFormat: AVAudioFormat
    private let targetFormat: AVAudioFormat
    private let converter: AVAudioConverter

    init?(sourceSampleRate: Double) {
      guard
        sourceSampleRate > 0,
        let source = AVAudioFormat(
          commonFormat: .pcmFormatFloat32, sampleRate: sourceSampleRate,
          channels: 1, interleaved: false),
        let target = AVAudioFormat(
          commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
        let converter = AVAudioConverter(from: source, to: target)
      else {
        return nil
      }
      self.sourceFormat = source
      self.targetFormat = target
      self.converter = converter
    }

    func process(_ samples: [Float]) -> [Float] {
      guard !samples.isEmpty else { return [] }
      if sourceFormat.sampleRate == 16_000 {
        return VoiceMeterMath.sanitizePCM(samples)
      }
      let frameCount = AVAudioFrameCount(samples.count)
      guard let input = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: frameCount),
        let inPtr = input.floatChannelData?[0]
      else { return [] }
      input.frameLength = frameCount
      samples.withUnsafeBufferPointer { src in
        if let base = src.baseAddress {
          inPtr.update(from: base, count: samples.count)
        }
      }
      let ratio = 16_000.0 / sourceFormat.sampleRate
      let outCapacity = AVAudioFrameCount(Double(samples.count) * ratio + 256)
      guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity)
      else { return [] }

      var conversionError: NSError?
      var consumed = false
      let status = converter.convert(to: output, error: &conversionError) { _, outStatus in
        if consumed {
          outStatus.pointee = .noDataNow
          return nil
        }
        consumed = true
        outStatus.pointee = .haveData
        return input
      }
      guard conversionError == nil, status != .error, output.frameLength > 0,
        let outPtr = output.floatChannelData?[0]
      else { return [] }
      let raw = Array(UnsafeBufferPointer(start: outPtr, count: Int(output.frameLength)))
      return VoiceMeterMath.sanitizePCM(raw)
    }

    func drain() -> [Float] {
      if sourceFormat.sampleRate == 16_000 { return [] }
      guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 1_024) else {
        return []
      }
      var conversionError: NSError?
      let status = converter.convert(to: output, error: &conversionError) { _, outStatus in
        outStatus.pointee = .endOfStream
        return nil
      }
      guard conversionError == nil, status != .error, output.frameLength > 0,
        let outPtr = output.floatChannelData?[0]
      else { return [] }
      let raw = Array(UnsafeBufferPointer(start: outPtr, count: Int(output.frameLength)))
      return VoiceMeterMath.sanitizePCM(raw)
    }
  }

  actor TinyASREngine {
    struct StreamSnapshot: Sendable {
      let committed: String
      let tail: String
      let tailJoinsPrevious: Bool?
    }

    private enum StreamPhase {
      case detecting(
        paths: TinyASRModelStore.LocalModelPaths,
        fallbackLocales: [String],
        contextPhrases: [String],
        gate: VoiceLanguageDetectionGate,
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

    private static let streamPushChunkSamples = 3_200
    private static let initialReplayChunkSamples = 16_000

    private var lidModel: TinylidHandle?
    private var cachedASR: (packID: String, model: TinyASR.Model)?
    private var highestSessionID = 0
    private var activeSessionID: Int?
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

    func releaseCachedModelsIfIdle() {
      guard activeStream == nil else { return }
      cachedASR = nil
      lidModel = nil
    }

    func beginStreaming(
      sessionID: Int,
      paths: TinyASRModelStore.LocalModelPaths,
      fallbackLocales: [String],
      contextPhrases: [String]
    ) {
      guard sessionID >= highestSessionID else { return }
      highestSessionID = sessionID
      activeSessionID = sessionID
      activeStream = .detecting(
        paths: paths,
        fallbackLocales: fallbackLocales,
        contextPhrases: contextPhrases,
        gate: VoiceLanguageDetectionGate(),
        bufferedPCM: []
      )
    }

    func ingest(
      sessionID: Int,
      samples: [Float]
    ) throws -> StreamSnapshot? {
      guard activeSessionID == sessionID, !samples.isEmpty, let phase = activeStream else {
        return nil
      }
      switch phase {
      case .detecting(
        let paths, let fallbackLocales, let contextPhrases, var gate, var bufferedPCM):
        bufferedPCM.append(contentsOf: samples)
        guard gate.shouldDetect(newSamples: samples.count, bufferCount: bufferedPCM.count) else {
          activeStream = .detecting(
            paths: paths, fallbackLocales: fallbackLocales,
            contextPhrases: contextPhrases, gate: gate, bufferedPCM: bufferedPCM)
          return nil
        }

        let resolvedLanguage: String
        switch try detectLanguage(pcm: bufferedPCM, paths: paths) {
        case .language(let code):
          resolvedLanguage = TinyASRModelCatalog.normalizedLanguage(
            detected: code, fallbackLocales: fallbackLocales)
        case .fallback:
          resolvedLanguage = TinyASRModelCatalog.normalizedLanguage(
            detected: nil, fallbackLocales: fallbackLocales)
        case .noSpeech:
          let trim = gate.trimCountAfterNoSpeech(bufferCount: bufferedPCM.count)
          if trim > 0 { bufferedPCM.removeFirst(trim) }
          activeStream = .detecting(
            paths: paths, fallbackLocales: fallbackLocales,
            contextPhrases: contextPhrases, gate: gate, bufferedPCM: bufferedPCM)
          return nil
        }

        let recognizer = try makeRecognizer(
          language: resolvedLanguage, paths: paths, contextPhrases: contextPhrases)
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

    func finishStreaming(sessionID: Int, heardSpeech: Bool) throws -> String {
      guard activeSessionID == sessionID, let phase = activeStream else { return "" }
      activeStream = nil
      activeSessionID = nil

      switch phase {
      case .detecting(let paths, let fallbackLocales, let contextPhrases, _, let bufferedPCM):
        guard !bufferedPCM.isEmpty else { return "" }
        let detected = try detectLanguage(pcm: bufferedPCM, paths: paths)
        let language: String
        switch detected {
        case .language(let code):
          language = TinyASRModelCatalog.normalizedLanguage(
            detected: code, fallbackLocales: fallbackLocales)
        case .fallback:
          language = TinyASRModelCatalog.normalizedLanguage(
            detected: nil, fallbackLocales: fallbackLocales)
        case .noSpeech:
          // Allow very short utterances that crossed the speech gate to still attempt recognition.
          guard heardSpeech else { return "" }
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

    func cancelStreaming(sessionID: Int) {
      guard activeSessionID == sessionID else { return }
      activeStream = nil
      activeSessionID = nil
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
        let bounded = Array(contextPhrases.prefix(VoiceContextPhrases.maxPhrases))
        try? recognizer.setContextPhrases(bounded)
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
      let activeWords = partialOpen + partialTail
      let tailText = Word.render(activeWords).trimmingCharacters(in: .whitespacesAndNewlines)
      return StreamSnapshot(
        committed: committedText,
        tail: tailText,
        tailJoinsPrevious: activeWords.first?.join
      )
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
    private var packetContinuation: AsyncStream<RawAudioPacket>.Continuation?
    private var audioNotifications: [Task<Void, Never>] = []
    private var memoryWarningTask: Task<Void, Never>?
    private var maxDurationTask: Task<Void, Never>?
    private var downloadTask: Task<TinyASRModelStore.LocalModelPaths, any Error>?
    private var streamTask: Task<Void, Never>?
    private var tailPadTask: Task<Void, Never>?
    private var prewarmTask: Task<Void, Never>?
    private var onPartial:
      (@MainActor (_ committed: String, _ tail: String, _ tailJoins: Bool?) -> Void)?
    private var onLevel:
      (@MainActor (_ level: Double, _ elapsed: TimeInterval, _ quiet: Bool) -> Void)?
    private var onTranscript: (@MainActor (_ text: String, _ allowAutoSend: Bool) -> Void)?
    private var onState: (@MainActor (VoiceInput.State) -> Void)?
    private var sessionActive = false
    private var finishing = false
    private var disrupted = false
    private var generation = 0
    private var lastLiveText = ""

    init() {
      memoryWarningTask = Task { [weak self] in
        for await _ in NotificationCenter.default.notifications(
          named: UIApplication.didReceiveMemoryWarningNotification)
        {
          guard let self else { return }
          await self.engine.releaseCachedModelsIfIdle()
        }
      }
    }

    deinit {
      memoryWarningTask?.cancel()
    }

    func prewarm() {
      guard prewarmTask == nil else { return }
      let locales = Locale.preferredLanguages
      prewarmTask = Task.detached(priority: .utility) { [weak self, modelStore, engine] in
        guard let paths = await modelStore.localPathsIfReady() else {
          await MainActor.run { [weak self] in
            self?.prewarmTask = nil
          }
          return
        }
        await engine.prewarm(paths: paths, fallbackLocales: locales)
      }
    }

    func start(
      onTranscript: @escaping @MainActor (String) -> Void,
      onState: @escaping @MainActor (VoiceInput.State) -> Void
    ) async {
      await startStreaming(
        contextPhrases: [],
        onPartial: { _, _, _ in },
        onLevel: { _, _, _ in },
        onTranscript: { text, _ in onTranscript(text) },
        onState: onState
      )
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
      stop()
      #if targetEnvironment(simulator)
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
          sessionID: token,
          paths: paths,
          fallbackLocales: locales,
          contextPhrases: contextPhrases
        )
        guard generation == token, !Task.isCancelled else { return }

        do {
          let session = AVAudioSession.sharedInstance()
          try session.setCategory(.record, mode: .measurement)
          try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
          try session.setActive(true)
          sessionActive = true

          let audio = AVAudioEngine()
          let inputNode = audio.inputNode
          let inputFormat = inputNode.outputFormat(forBus: 0)
          guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            end(.unavailable)
            return
          }

          let (packetStream, continuation) = AsyncStream<RawAudioPacket>.makeStream(
            bufferingPolicy: .unbounded)
          AudioTapInstaller.install(on: inputNode, format: inputFormat, continuation: continuation)

          audio.prepare()
          try audio.start()
          audioEngine = audio
          packetContinuation = continuation
          lastLiveText = ""

          installAudioObservers(audio: audio, token: token)
          maxDurationTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.maxRecordingSeconds))
            guard let self, self.generation == token, !Task.isCancelled, !self.finishing else {
              return
            }
            self.finish()
          }

          onState(.listening)

          let startedAt = Date.now
          streamTask = Task.detached(priority: .userInitiated) { [weak self, engine] in
            var gate = VoiceSpeechGate()
            var hasTranscript = false
            var lastMeterAt = Date.distantPast
            var peakLevelSinceMeter = 0.0
            var resampler: PCMResampler?
            var currentRate = 0.0

            do {
              for await packet in packetStream {
                if Task.isCancelled { return }
                if resampler == nil || currentRate != packet.sampleRate {
                  resampler = PCMResampler(sourceSampleRate: packet.sampleRate)
                  currentRate = packet.sampleRate
                }
                guard let resampler else { continue }
                let samples = resampler.process(packet.samples)
                guard !samples.isEmpty else { continue }

                let decibels = VoiceMeterMath.pcmDecibels(samples)
                let durationMs = Double(samples.count) / 16.0
                gate.ingest(decibels: decibels, durationMs: durationMs)
                let level = VoiceMeterMath.decibelLevel(decibels)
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
                  }
                }

                if let snapshot = try await engine.ingest(sessionID: token, samples: samples) {
                  if !snapshot.committed.isEmpty || !snapshot.tail.isEmpty {
                    hasTranscript = true
                  }
                  await MainActor.run { [weak self] in
                    guard let self, self.generation == token else { return }
                    let joined = VoiceContextPhrases.joinSegments(
                      committed: snapshot.committed,
                      tail: snapshot.tail,
                      tailJoinsPrevious: snapshot.tailJoinsPrevious
                    )
                    self.lastLiveText = joined.committed + joined.tail
                    self.onPartial?(snapshot.committed, snapshot.tail, snapshot.tailJoinsPrevious)
                  }
                }
              }

              if Task.isCancelled { return }
              if let tail = resampler?.drain(), !tail.isEmpty {
                _ = try? await engine.ingest(sessionID: token, samples: tail)
              }
              let finalText = try await engine.finishStreaming(
                sessionID: token, heardSpeech: gate.heardSpeech)
              await MainActor.run { [weak self] in
                guard let self, self.generation == token else { return }
                if !finalText.isEmpty {
                  self.onTranscript?(finalText, !self.disrupted)
                  self.end(.idle)
                } else if !self.lastLiveText.isEmpty {
                  self.onTranscript?(self.lastLiveText, false)
                  self.end(.idle)
                } else {
                  self.end(.serviceError("No speech detected. Try again."))
                }
              }
            } catch {
              await MainActor.run { [weak self] in
                guard let self, self.generation == token else { return }
                if !self.lastLiveText.isEmpty {
                  self.onTranscript?(self.lastLiveText, false)
                  self.end(.idle)
                } else {
                  self.end(.failed)
                }
              }
            }
          }
        } catch {
          end(.unavailable)
        }
      #endif
    }

    private func installAudioObservers(audio: AVAudioEngine, token: Int) {
      let interruptionTask = Task { [weak self] in
        for await _ in NotificationCenter.default.notifications(
          named: AVAudioSession.interruptionNotification)
        {
          guard let self, self.generation == token, !Task.isCancelled else { return }
          self.handleAudioDisruption()
          return
        }
      }
      let resetTask = Task { [weak self] in
        for await _ in NotificationCenter.default.notifications(
          named: AVAudioSession.mediaServicesWereResetNotification)
        {
          guard let self, self.generation == token, !Task.isCancelled else { return }
          self.handleAudioDisruption()
          return
        }
      }
      let configTask = Task { [weak self] in
        for await _ in NotificationCenter.default.notifications(
          named: .AVAudioEngineConfigurationChange, object: audio)
        {
          guard let self, self.generation == token, !Task.isCancelled else { return }
          self.handleAudioDisruption()
          return
        }
      }
      audioNotifications = [interruptionTask, resetTask, configTask]
    }

    private func handleAudioDisruption() {
      guard !finishing else { return }
      disrupted = true
      if !lastLiveText.isEmpty {
        finishImmediate()
      } else {
        end(.unavailable)
      }
    }

    func finish() {
      guard audioEngine != nil, !finishing else { return }
      finishing = true
      maxDurationTask?.cancel()
      maxDurationTask = nil
      onState?(.transcribing)
      let token = generation
      tailPadTask?.cancel()
      tailPadTask = Task { [weak self] in
        try? await Task.sleep(for: Self.stopTailPadDuration)
        guard let self, self.generation == token, !Task.isCancelled else { return }
        self.releaseMicrophone(finishStream: true)
      }
    }

    private func finishImmediate() {
      guard audioEngine != nil, !finishing else { return }
      finishing = true
      maxDurationTask?.cancel()
      maxDurationTask = nil
      onState?(.transcribing)
      releaseMicrophone(finishStream: true)
    }

    private func releaseMicrophone(finishStream: Bool) {
      for task in audioNotifications { task.cancel() }
      audioNotifications = []
      if let audioEngine {
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
      }
      audioEngine = nil
      if finishStream {
        packetContinuation?.finish()
      }
      packetContinuation = nil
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
      let cancellingID = generation
      generation += 1
      finishing = false
      disrupted = false
      lastLiveText = ""
      maxDurationTask?.cancel()
      maxDurationTask = nil
      tailPadTask?.cancel()
      tailPadTask = nil
      downloadTask?.cancel()
      downloadTask = nil
      streamTask?.cancel()
      streamTask = nil
      releaseMicrophone(finishStream: true)
      Task { [engine] in
        await engine.cancelStreaming(sessionID: cancellingID)
      }
      onPartial = nil
      onLevel = nil
      onTranscript = nil
      onState = nil
    }
  }
#endif
