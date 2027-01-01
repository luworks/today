#if os(iOS) && !TODAY_MOCK
  import Foundation
  import MLX
  import MLXHuggingFace
  import MLXLLM
  import MLXLMCommon
  import TodayCore
  import TodayPlatform
  import Tokenizers
  import UIKit

  private actor OfflineModelStore {
    enum StoreError: Error, Sendable {
      case storageUnavailable
      case downloadFailed
      case checksumMismatch
    }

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

    func readyDirectoryIfDownloaded() -> URL? {
      guard let dir = try? storageDirectory() else { return nil }
      let fm = FileManager.default
      for file in OfflineModelCatalog.requiredFiles {
        let path = dir.appending(path: file.filename).path
        guard
          let attrs = try? fm.attributesOfItem(atPath: path),
          let size = attrs[.size] as? NSNumber,
          size.int64Value > 0
        else {
          return nil
        }
      }
      return dir
    }

    func download(onProgress: @escaping @Sendable (Double) -> Void) async throws -> URL {
      if let ready = readyDirectoryIfDownloaded() {
        onProgress(1)
        return ready
      }

      let dir = try storageDirectory()
      let fm = FileManager.default
      let missing = OfflineModelCatalog.requiredFiles.filter { file in
        let path = dir.appending(path: file.filename).path
        guard
          let attrs = try? fm.attributesOfItem(atPath: path),
          let size = attrs[.size] as? NSNumber
        else { return true }
        return size.int64Value <= 0
      }

      let totalBytes = missing.reduce(Int64(0)) { $0 + $1.expectedByteCount }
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
        if let expectedSHA = file.sha256 {
          let actualSHA = try GzipDecompressor.sha256Hex(of: tempURL)
          guard actualSHA == expectedSHA else {
            throw StoreError.checksumMismatch
          }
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
      config.timeoutIntervalForResource = 1_800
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
        complete(with: .failure(error))
      }
    }
  }

  #if !targetEnvironment(simulator)
    private actor MLXOfflineEngine {
      private var container: ModelContainer?

      func unload() {
        container = nil
        Memory.clearCache()
      }

      func generateJSON(for text: String, directory: URL) async throws -> String {
        Memory.cacheLimit = 20 * 1024 * 1024
        let loaded: ModelContainer
        if let existing = container {
          loaded = existing
        } else {
          let fresh = try await LLMModelFactory.shared.loadContainer(
            from: directory,
            using: #huggingFaceTokenizerLoader()
          )
          container = fresh
          loaded = fresh
        }

        let session = ChatSession(
          loaded,
          instructions: OfflineCapturePrompt.system,
          generateParameters: GenerateParameters(maxTokens: 256, temperature: 0.0),
          additionalContext: ["enable_thinking": false]
        )
        return try await session.respond(to: text)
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
    private var memoryWarningTask: Task<Void, Never>?
    private(set) var state: OfflineModelState = .unsupported {
      didSet {
        OfflineModelController.shared.syncState(state)
      }
    }

    init() {
      #if !targetEnvironment(simulator)
        memoryWarningTask = Task { [weak self] in
          for await _ in NotificationCenter.default.notifications(
            named: UIApplication.didReceiveMemoryWarningNotification)
          {
            guard let self else { return }
            await self.engine.unload()
          }
        }
      #endif
    }

    func refreshStatus() {
      #if targetEnvironment(simulator)
        state = .unsupported
      #else
        if case .downloading = state { return }
        Task { [weak self, store] in
          let ready = await store.readyDirectoryIfDownloaded() != nil
          await MainActor.run {
            guard let self else { return }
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
        state = .downloading(0)
        downloadTask = Task { [weak self, store] in
          do {
            _ = try await store.download { [weak self] fraction in
              Task { @MainActor [weak self] in
                guard let self, case .downloading = self.state else { return }
                self.state = .downloading(fraction)
              }
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
              self?.downloadTask = nil
              self?.state = .ready
            }
          } catch is CancellationError {
            await MainActor.run {
              self?.downloadTask = nil
              self?.state = .notDownloaded
            }
          } catch {
            await MainActor.run {
              self?.downloadTask = nil
              self?.state = .failed(
                "Couldn’t download the offline model. Check your Wi-Fi connection and storage, then try again."
              )
            }
          }
        }
      #endif
    }

    func cancelDownload() {
      downloadTask?.cancel()
      downloadTask = nil
      refreshStatus()
    }

    func deleteModel() {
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
        guard let dir = await store.readyDirectoryIfDownloaded() else { return [] }
        do {
          let raw = try await engine.generateJSON(for: text, directory: dir)
          guard !Task.isCancelled else { return [] }
          let items = OfflineCaptureParser.extractItems(from: raw)
          return OfflineCaptureParser.resolve(items, sourceText: text, now: now, calendar: calendar)
        } catch {
          return []
        }
      #endif
    }
  }
#endif
