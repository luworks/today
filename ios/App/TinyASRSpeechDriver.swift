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

  actor TinyASREngine {
    private var lidModel: TinylidHandle?
    private var cachedASR: (packID: String, model: TinyASR.Model)?

    func transcribe(
      audioURL: URL,
      paths: TinyASRModelStore.LocalModelPaths,
      fallbackLocales: [String]
    ) throws -> String {
      let pcm = try Self.loadMono16kPCM(from: audioURL)
      guard !pcm.isEmpty else { return "" }

      let detected = try detectLanguage(pcm: pcm, paths: paths)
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

      let model = try loadModel(forLanguage: language, paths: paths)
      let recognizer = try model.makeFileRecognizer(language: language)
      var words: [Word] = []
      let chunkSize = 160_000
      var offset = 0
      while offset < pcm.count {
        let end = min(offset + chunkSize, pcm.count)
        words.append(contentsOf: try recognizer.push(Array(pcm[offset..<end])))
        offset = end
      }
      words.append(contentsOf: try recognizer.finish())
      return Word.render(words).trimmingCharacters(in: .whitespacesAndNewlines)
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

    private static func loadMono16kPCM(from url: URL) throws -> [Float] {
      let file = try AVAudioFile(forReading: url)
      let frameCount = AVAudioFrameCount(file.length)
      guard frameCount > 0 else { return [] }
      let sourceFormat = file.processingFormat
      guard
        let targetFormat = AVAudioFormat(
          commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
      else {
        throw TinyASRError.invalidPCM
      }

      if sourceFormat.sampleRate == 16_000, sourceFormat.channelCount == 1,
        sourceFormat.commonFormat == .pcmFormatFloat32
      {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: frameCount)
        else {
          throw TinyASRError.invalidPCM
        }
        try file.read(into: buffer)
        guard let channel = buffer.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
      }

      guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
        throw TinyASRError.invalidPCM
      }
      guard
        let inputBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: frameCount)
      else {
        throw TinyASRError.invalidPCM
      }
      try file.read(into: inputBuffer)
      let ratio = 16_000.0 / sourceFormat.sampleRate
      let outCapacity = AVAudioFrameCount(Double(inputBuffer.frameLength) * ratio + 1_024)
      guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity)
      else {
        throw TinyASRError.invalidPCM
      }
      var conversionError: NSError?
      var consumed = false
      converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
        if consumed {
          outStatus.pointee = .endOfStream
          return nil
        }
        consumed = true
        outStatus.pointee = .haveData
        return inputBuffer
      }
      if let conversionError { throw conversionError }
      guard let channel = outputBuffer.floatChannelData?[0] else { return [] }
      return Array(UnsafeBufferPointer(start: channel, count: Int(outputBuffer.frameLength)))
    }
  }

  /// On-device speech recognition powered by Telegram's TinyASR + tinylid (Chinese & English).
  @MainActor
  final class TinyASRSpeechDriver: NSObject, SpeechInputDriving, AVAudioRecorderDelegate {
    private let modelStore = TinyASRModelStore()
    private let engine = TinyASREngine()
    private var recorder: AVAudioRecorder?
    private var file: URL?
    private var modelPaths: TinyASRModelStore.LocalModelPaths?
    private var interruption: Task<Void, Never>?
    private var downloadTask: Task<TinyASRModelStore.LocalModelPaths, any Error>?
    private var workTask: Task<Void, Never>?
    private var onTranscript: (@MainActor (String) -> Void)?
    private var onState: (@MainActor (VoiceInput.State) -> Void)?
    private var sessionActive = false
    private var generation = 0

    override init() { super.init() }

    func start(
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
        modelPaths = paths

        do {
          let session = AVAudioSession.sharedInstance()
          try session.setCategory(.record, mode: .default)
          try session.setActive(true)
          sessionActive = true
          let url = URL.temporaryDirectory.appending(path: "today-voice-\(UUID()).wav")
          file = url
          let audio = try AVAudioRecorder(
            url: url,
            settings: [
              AVFormatIDKey: kAudioFormatLinearPCM,
              AVSampleRateKey: 16_000,
              AVNumberOfChannelsKey: 1,
              AVLinearPCMBitDepthKey: 32,
              AVLinearPCMIsFloatKey: true,
              AVLinearPCMIsBigEndianKey: false,
              AVLinearPCMIsNonInterleaved: false,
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

    nonisolated func audioRecorderDidFinishRecording(
      _ recorder: AVAudioRecorder, successfully flag: Bool
    ) {
      let url = recorder.url
      Task { @MainActor [weak self] in
        guard let self, self.file == url else { return }
        if flag { finish() } else { end(.unavailable) }
      }
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(
      _ recorder: AVAudioRecorder, error: (any Error)?
    ) {
      let url = recorder.url
      Task { @MainActor [weak self] in
        guard let self, self.file == url else { return }
        end(.unavailable)
      }
    }

    func finish() {
      guard let url = file, let paths = modelPaths, recorder != nil else { return }
      releaseMicrophone()
      file = nil
      onState?(.transcribing)
      let token = generation
      let locales = Locale.preferredLanguages
      workTask = Task { [weak self, engine] in
        defer { try? FileManager.default.removeItem(at: url) }
        guard let self, self.generation == token, !Task.isCancelled else { return }
        do {
          let text = try await engine.transcribe(
            audioURL: url, paths: paths, fallbackLocales: locales)
          guard self.generation == token, !Task.isCancelled else { return }
          if text.isEmpty {
            self.end(.serviceError("No speech detected. Try again."))
          } else {
            self.onTranscript?(text)
            self.end(.idle)
          }
        } catch {
          guard self.generation == token, !Task.isCancelled else { return }
          self.end(.failed)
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
        try? AVAudioSession.sharedInstance().setActive(
          false, options: .notifyOthersOnDeactivation)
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

    func stop() {
      generation += 1
      downloadTask?.cancel()
      downloadTask = nil
      workTask?.cancel()
      workTask = nil
      releaseMicrophone()
      removeRecording()
      modelPaths = nil
      onTranscript = nil
      onState = nil
    }
  }
#endif
