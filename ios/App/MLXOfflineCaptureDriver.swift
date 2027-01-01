#if os(iOS) && !TODAY_MOCK
  import Darwin
  import Foundation
  import MLX
  import MLXLLM
  import MLXLMCommon
  import TodayCore
  import TodayPlatform
  import Tokenizers
  import UIKit

  private actor OfflineModelStore {
    enum StoreError: Error, Sendable {
      case storageUnavailable
      case insufficientStorage
      case downloadFailed
      case checksumMismatch
    }

    private static let verifiedMarker = ".verified-\(OfflineModelCatalog.revision)"

    func storageDirectory() throws -> URL {
      guard
        let appSupport = FileManager.default.urls(
          for: .applicationSupportDirectory, in: .userDomainMask
        ).first
      else {
        throw StoreError.storageUnavailable
      }
      var dir = appSupport.appending(
        path: "Today/OfflineLLM/Qwen3.5-2B-4bit/\(OfflineModelCatalog.revision)",
        directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try? dir.setResourceValues(values)
      return dir
    }

    private func hasContent(_ file: OfflineModelFile, in dir: URL) -> Bool {
      let path = dir.appending(path: file.filename).path
      guard
        let attrs = try? FileManager.default.attributesOfItem(atPath: path),
        let size = attrs[.size] as? NSNumber
      else {
        return false
      }
      return size.int64Value > 0
    }

    func readyDirectoryIfDownloaded() -> URL? {
      guard let dir = try? storageDirectory() else { return nil }
      let fm = FileManager.default
      let marker = dir.appending(path: Self.verifiedMarker)
      guard fm.fileExists(atPath: marker.path) else { return nil }
      for file in OfflineModelCatalog.requiredFiles {
        guard hasContent(file, in: dir) else { return nil }
      }
      return dir
    }

    private func hasSufficientDiskSpace(at dir: URL, requiredBytes: Int64) -> Bool {
      guard
        let values = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]
        ),
        let available = values.volumeAvailableCapacityForImportantUsage
      else {
        return true
      }
      return available >= requiredBytes
    }

    func download(onProgress: @escaping @Sendable (Double) -> Void) async throws -> URL {
      if let ready = readyDirectoryIfDownloaded() {
        onProgress(1)
        return ready
      }

      let dir = try storageDirectory()
      let fm = FileManager.default
      try? fm.removeItem(at: dir.appending(path: Self.verifiedMarker))

      var missing: [OfflineModelFile] = []
      for file in OfflineModelCatalog.requiredFiles {
        let existingURL = dir.appending(path: file.filename)
        if (try? GzipDecompressor.sha256Hex(of: existingURL)) == file.sha256 {
          continue
        }
        try? fm.removeItem(at: existingURL)
        missing.append(file)
      }

      let remainingBytes = missing.reduce(Int64(0)) { $0 + $1.expectedByteCount }
      let requiredSpace = max(
        remainingBytes + 256_000_000, OfflineModelCatalog.minimumFreeDiskBytes)
      guard missing.isEmpty || hasSufficientDiskSpace(at: dir, requiredBytes: requiredSpace) else {
        throw StoreError.insufficientStorage
      }

      let totalBytes = max(remainingBytes, 1)
      var completedBeforeFile: Int64 = 0

      for file in missing {
        try Task.checkCancellation()
        let baseCompleted = completedBeforeFile
        let tempURL = dir.appending(path: ".\(file.filename).\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: tempURL) }

        try await OfflineFileDownloader.download(
          from: file.downloadURL,
          to: tempURL
        ) { written in
          let fraction = OfflineModelCatalog.progressFraction(
            completedBytes: baseCompleted + written,
            totalBytes: totalBytes
          )
          onProgress(fraction)
        }

        try Task.checkCancellation()
        let actualSHA = try GzipDecompressor.sha256Hex(of: tempURL)
        guard actualSHA == file.sha256 else {
          throw StoreError.checksumMismatch
        }

        let destination = dir.appending(path: file.filename)
        if fm.fileExists(atPath: destination.path) {
          try fm.removeItem(at: destination)
        }
        try fm.moveItem(at: tempURL, to: destination)
        completedBeforeFile += file.expectedByteCount
        onProgress(
          OfflineModelCatalog.progressFraction(
            completedBytes: completedBeforeFile,
            totalBytes: totalBytes
          ))
      }

      try Data("ok".utf8).write(to: dir.appending(path: Self.verifiedMarker), options: .atomic)
      guard let ready = readyDirectoryIfDownloaded() else {
        throw StoreError.downloadFailed
      }
      return ready
    }

    func delete() {
      guard let dir = try? storageDirectory() else { return }
      try? FileManager.default.removeItem(at: dir)
    }
  }

  private final class OfflineFileDownloader: NSObject, URLSessionDownloadDelegate,
    @unchecked Sendable
  {
    private let destination: URL
    private let onBytesWritten: @Sendable (Int64) -> Void
    private var continuation: CheckedContinuation<Void, any Error>?
    private let lock = NSLock()
    private var finished = false
    private var cancelled = false

    private init(destination: URL, onBytesWritten: @escaping @Sendable (Int64) -> Void) {
      self.destination = destination
      self.onBytesWritten = onBytesWritten
    }

    static func download(
      from url: URL,
      to destination: URL,
      onBytesWritten: @escaping @Sendable (Int64) -> Void
    ) async throws {
      let delegate = OfflineFileDownloader(
        destination: destination, onBytesWritten: onBytesWritten)
      let config = URLSessionConfiguration.ephemeral
      config.timeoutIntervalForRequest = 30
      config.timeoutIntervalForResource = 3_600
      let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
      let task = session.downloadTask(with: url)
      defer { session.finishTasksAndInvalidate() }

      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
          delegate.start(task: task, continuation: continuation)
        }
      } onCancel: {
        delegate.cancel(task: task, session: session)
      }
    }

    private func start(
      task: URLSessionDownloadTask,
      continuation: CheckedContinuation<Void, any Error>
    ) {
      let alreadyCancelled: Bool = lock.withLock {
        if cancelled {
          finished = true
          return true
        }
        self.continuation = continuation
        return false
      }
      if alreadyCancelled {
        continuation.resume(throwing: CancellationError())
        return
      }
      task.resume()
    }

    private func cancel(task: URLSessionDownloadTask, session: URLSession) {
      let cont: CheckedContinuation<Void, any Error>? = lock.withLock {
        cancelled = true
        guard !finished else { return nil }
        finished = true
        let c = continuation
        continuation = nil
        return c
      }
      task.cancel()
      session.invalidateAndCancel()
      cont?.resume(throwing: CancellationError())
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
        complete(with: .failure(OfflineModelStore.StoreError.downloadFailed))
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
        if (error as? URLError)?.code == .cancelled {
          complete(with: .failure(CancellationError()))
        } else {
          complete(with: .failure(error))
        }
      }
    }
  }

  #if !targetEnvironment(simulator)
    private struct SwiftTransformersTokenizerBridge: MLXLMCommon.Tokenizer {
      private let upstream: any Tokenizers.Tokenizer

      init(_ upstream: any Tokenizers.Tokenizer) {
        self.upstream = upstream
      }

      func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
      }

      func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
      }

      func convertTokenToId(_ token: String) -> Int? {
        upstream.convertTokenToId(token)
      }

      func convertIdToToken(_ id: Int) -> String? {
        upstream.convertIdToToken(id)
      }

      var bosToken: String? { upstream.bosToken }
      var eosToken: String? { upstream.eosToken }
      var unknownToken: String? { upstream.unknownToken }

      func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
      ) throws -> [Int] {
        do {
          return try upstream.applyChatTemplate(
            messages: messages, tools: tools, additionalContext: additionalContext)
        } catch Tokenizers.TokenizerError.missingChatTemplate {
          throw MLXLMCommon.TokenizerError.missingChatTemplate
        }
      }
    }

    private struct SwiftTransformersTokenizerLoader: MLXLMCommon.TokenizerLoader {
      func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        let upstream = try await Tokenizers.AutoTokenizer.from(modelFolder: directory)
        return SwiftTransformersTokenizerBridge(upstream)
      }
    }

    private actor MLXOfflineEngine {
      enum EngineError: Error, Sendable {
        case insufficientMemory
        case unloaded
        case notForeground
      }

      private var container: ModelContainer?
      private var inFlightLoad: (generation: Int, task: Task<ModelContainer, any Error>)?
      private var activeGeneration: (id: Int, task: Task<String, any Error>)?
      private var idleUnloadTask: Task<Void, Never>?
      private var loadGeneration = 0
      private var generationSequence = 0

      func unload() {
        loadGeneration += 1
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        activeGeneration?.task.cancel()
        activeGeneration = nil
        inFlightLoad?.task.cancel()
        inFlightLoad = nil
        container = nil
        Memory.clearCache()
      }

      private func scheduleIdleUnload() {
        idleUnloadTask?.cancel()
        let gen = loadGeneration
        idleUnloadTask = Task { [weak self] in
          try? await Task.sleep(for: .seconds(120))
          guard !Task.isCancelled, let self else { return }
          await self.unloadIfGenerationMatches(gen)
        }
      }

      private func unloadIfGenerationMatches(_ gen: Int) {
        guard loadGeneration == gen, activeGeneration == nil else { return }
        unload()
      }

      private func loadOrReuseContainer(
        from directory: URL, isAppActive: @Sendable () async -> Bool
      ) async throws -> ModelContainer {
        guard await isAppActive() else { throw EngineError.notForeground }
        if let existing = container { return existing }
        if let existingLoad = inFlightLoad {
          let loaded = try await existingLoad.task.value
          guard loadGeneration == existingLoad.generation, await isAppActive() else {
            throw EngineError.unloaded
          }
          return loaded
        }

        let available = UInt64(os_proc_available_memory())
        guard available >= OfflineModelCatalog.minimumAvailableMemoryBytes else {
          throw EngineError.insufficientMemory
        }

        let gen = loadGeneration
        Memory.cacheLimit = 20 * 1024 * 1024
        let task = Task<ModelContainer, any Error> {
          try await LLMModelFactory.shared.loadContainer(
            from: directory,
            using: SwiftTransformersTokenizerLoader()
          )
        }
        inFlightLoad = (gen, task)
        do {
          let loaded = try await task.value
          if inFlightLoad?.generation == gen {
            inFlightLoad = nil
          }
          guard loadGeneration == gen, await isAppActive() else {
            Memory.clearCache()
            throw EngineError.unloaded
          }
          container = loaded
          return loaded
        } catch {
          if inFlightLoad?.generation == gen {
            inFlightLoad = nil
          }
          throw error
        }
      }

      func generateJSON(
        for text: String, instructions: String, directory: URL,
        isAppActive: @Sendable () async -> Bool
      ) async throws -> String {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        generationSequence += 1
        let genID = generationSequence

        let loaded = try await loadOrReuseContainer(from: directory, isAppActive: isAppActive)
        let loadGen = loadGeneration
        try Task.checkCancellation()
        guard generationSequence == genID else { throw CancellationError() }

        // Strictly serialize GPU inference across arbitrary concurrent callers:
        // cancel and await any running task, then re-verify ownership, load generation, and foreground.
        while let previous = activeGeneration {
          previous.task.cancel()
          _ = try? await previous.task.value
          if activeGeneration?.id == previous.id {
            activeGeneration = nil
          }
          try Task.checkCancellation()
          guard generationSequence == genID else { throw CancellationError() }
          guard loadGeneration == loadGen else { throw EngineError.unloaded }
        }

        guard await isAppActive() else { throw EngineError.notForeground }
        try Task.checkCancellation()
        guard generationSequence == genID, loadGeneration == loadGen, activeGeneration == nil
        else {
          throw CancellationError()
        }

        let task = Task<String, any Error> {
          let session = ChatSession(
            loaded,
            instructions: instructions,
            generateParameters: GenerateParameters(maxTokens: 256, temperature: 0.0),
            additionalContext: ["enable_thinking": false]
          )
          return try await session.respond(to: text)
        }
        activeGeneration = (genID, task)
        defer {
          if activeGeneration?.id == genID {
            activeGeneration = nil
          }
          scheduleIdleUnload()
        }
        let output = try await withTaskCancellationHandler {
          try await task.value
        } onCancel: {
          task.cancel()
        }
        guard loadGeneration == loadGen else { throw EngineError.unloaded }
        return output
      }
    }
  #endif

  @MainActor
  final class MLXOfflineCaptureDriver: OfflineCaptureDriving {
    private let store = OfflineModelStore()
    #if !targetEnvironment(simulator)
      private let engine = MLXOfflineEngine()
    #endif
    private var downloadTask: Task<Void, Never>?
    private var downloadGeneration = 0
    private var memoryFailed = false
    private var lifecycleTasks: [Task<Void, Never>] = []
    private(set) var state: OfflineModelState = .unsupported {
      didSet {
        OfflineModelController.shared.syncState(state)
      }
    }

    init() {
      #if !targetEnvironment(simulator)
        let memoryTask = Task { [weak self] in
          for await _ in NotificationCenter.default.notifications(
            named: UIApplication.didReceiveMemoryWarningNotification)
          {
            guard let self else { return }
            await self.engine.unload()
          }
        }
        let backgroundTask = Task { [weak self] in
          for await _ in NotificationCenter.default.notifications(
            named: UIApplication.didEnterBackgroundNotification)
          {
            guard let self else { return }
            await self.engine.unload()
          }
        }
        lifecycleTasks = [memoryTask, backgroundTask]
      #endif
    }

    func refreshStatus() {
      #if targetEnvironment(simulator)
        state = .unsupported
      #else
        if case .downloading = state { return }
        let gen = downloadGeneration
        Task { [weak self, store] in
          let ready = await store.readyDirectoryIfDownloaded() != nil
          await MainActor.run {
            guard let self, self.downloadGeneration == gen else { return }
            if case .downloading = self.state { return }
            self.state = ready ? .ready : .notDownloaded
          }
        }
      #endif
    }

    func downloadModel() {
      #if targetEnvironment(simulator)
        state = .unsupported
      #else
        if case .downloading = state { return }
        downloadGeneration += 1
        let gen = downloadGeneration
        state = .downloading(0)
        downloadTask = Task { [weak self, store] in
          do {
            _ = try await store.download { [weak self] fraction in
              Task { @MainActor [weak self] in
                guard let self, self.downloadGeneration == gen, case .downloading = self.state
                else { return }
                self.state = .downloading(fraction)
              }
            }
            await MainActor.run {
              guard let self, self.downloadGeneration == gen else { return }
              self.downloadTask = nil
              self.state = .ready
            }
          } catch is CancellationError {
            await MainActor.run {
              guard let self, self.downloadGeneration == gen else { return }
              self.downloadTask = nil
              self.state = .notDownloaded
            }
          } catch let error as URLError where error.code == .cancelled {
            await MainActor.run {
              guard let self, self.downloadGeneration == gen else { return }
              self.downloadTask = nil
              self.state = .notDownloaded
            }
          } catch OfflineModelStore.StoreError.insufficientStorage {
            await MainActor.run {
              guard let self, self.downloadGeneration == gen else { return }
              self.downloadTask = nil
              self.state = .failed("At least 2.2 GB of free storage is required to download.")
            }
          } catch OfflineModelStore.StoreError.checksumMismatch {
            await MainActor.run {
              guard let self, self.downloadGeneration == gen else { return }
              self.downloadTask = nil
              self.state = .failed(
                "The download finished, but the model file didn’t pass its integrity check. Try again."
              )
            }
          } catch {
            await MainActor.run {
              guard let self, self.downloadGeneration == gen else { return }
              self.downloadTask = nil
              self.state = .failed(
                "Couldn’t download the offline model. Check your Wi-Fi connection and storage, then try again."
              )
            }
          }
        }
      #endif
    }

    func cancelDownload() {
      downloadGeneration += 1
      downloadTask?.cancel()
      downloadTask = nil
      state = .notDownloaded
      refreshStatus()
    }

    func deleteModel() {
      downloadGeneration += 1
      downloadTask?.cancel()
      downloadTask = nil
      #if !targetEnvironment(simulator)
        Task { [weak self, store, engine] in
          await engine.unload()
          await store.delete()
          await MainActor.run {
            self?.state = .notDownloaded
          }
        }
      #endif
    }

    func extractCaptures(for text: String, now: Date, calendar: Calendar) async -> [Capture] {
      #if targetEnvironment(simulator)
        return []
      #else
        guard let raw = await generate(text, instructions: OfflineCapturePrompt.system) else {
          return []
        }
        let items = OfflineCaptureParser.extractItems(from: raw)
        return OfflineCaptureParser.resolve(items, sourceText: text, now: now, calendar: calendar)
      #endif
    }

    func extractQuery(for text: String, now: Date, calendar: Calendar) async -> OfflineQuery? {
      #if targetEnvironment(simulator)
        return nil
      #else
        guard let raw = await generate(text, instructions: OfflineQueryPrompt.system) else {
          return nil
        }
        return OfflineQueryParser.resolve(raw, sourceText: text, now: now, calendar: calendar)
      #endif
    }

    func takeMemoryFailure() -> Bool {
      defer { memoryFailed = false }
      return memoryFailed
    }

    #if !targetEnvironment(simulator)
      private func generate(_ text: String, instructions: String) async -> String? {
        memoryFailed = false
        guard UIApplication.shared.applicationState == .active,
          let dir = await store.readyDirectoryIfDownloaded()
        else { return nil }
        do {
          let raw = try await engine.generateJSON(
            for: text, instructions: instructions, directory: dir
          ) {
            await MainActor.run { UIApplication.shared.applicationState == .active }
          }
          return Task.isCancelled ? nil : raw
        } catch MLXOfflineEngine.EngineError.insufficientMemory {
          memoryFailed = true
          return nil
        } catch {
          return nil
        }
      }
    #endif
  }
#endif
