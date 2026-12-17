#if os(iOS)
  import Foundation
  import TodayCore
  import os

  /// `ModelClient` for the Luna Worker's agent mode: `POST /v1/responses` with `tools_version`,
  /// streamed as SSE (backend/luna/README.md "Agent mode"). The Worker fixes the model, prompt and
  /// tools; this client sends only `{input, tools_version, run_id, stream}`. No retries, no fallback.
  public struct HostedLunaClient: ModelClient {
    public struct Configuration: Sendable {
      public let endpoint: URL
      public let bearer: String

      public init(endpoint: URL, bearer: String) {
        self.endpoint = endpoint
        self.bearer = bearer
      }
    }

    private let configuration: @Sendable () -> Configuration?
    private let loadDecision: @Sendable (URLRequest) async throws -> (Data, URLResponse)

    public init(configuration: @escaping @Sendable () -> Configuration? = Self.live) {
      self.init(configuration: configuration) { try await Self.session.data(for: $0) }
    }

    init(
      configuration: @escaping @Sendable () -> Configuration?,
      loadDecision: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)
    ) {
      self.configuration = configuration
      self.loadDecision = loadDecision
    }

    /// The signed-in account; nil means the agent is unavailable.
    @Sendable public static func live() -> Configuration? {
      #if DEBUG && targetEnvironment(simulator)
        // QA only: an unreachable endpoint stands in for airplane mode (the Simulator has none).
        if ProcessInfo.processInfo.arguments.contains("-agentOffline") {
          return Configuration(
            endpoint: URL(string: "https://127.0.0.1:9/v1/responses")!, bearer: "offline")
        }
      #endif
      guard let endpoint = AIService.endpoint, let bearer = AIService.bearer else { return nil }
      return Configuration(endpoint: endpoint, bearer: bearer)
    }

    public var isAvailable: Bool { configuration() != nil }

    private static let log = Logger(subsystem: "com.luworks.today", category: "Agent")
    private static let encoder = OSAllocatedUnfairLock(uncheckedState: JSONEncoder())
    private static let session: URLSession = {
      let config = URLSessionConfiguration.ephemeral
      config.urlCache = nil
      config.httpCookieStorage = nil
      config.waitsForConnectivity = false
      // The Worker's upstream timeout is 30 s per step; the run deadline is enforced by PiAgent.
      config.timeoutIntervalForRequest = 30
      config.timeoutIntervalForResource = 35
      return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()

    private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
      func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
      ) { completionHandler(nil) }
    }

    struct Body: Encodable {
      let input: [JSONValue]
      let tools_version: String
      let run_id: String
      let stream = true
    }

    public func respond(_ request: AgentRequest) -> AsyncThrowingStream<AgentEvent, any Error> {
      let configuration = configuration()
      return AsyncThrowingStream { continuation in
        let task = Task {
          guard let configuration else {
            continuation.finish(throwing: ModelClientError.unavailable)
            return
          }
          var accepted = false
          do {
            var http = URLRequest(url: configuration.endpoint)
            http.httpMethod = "POST"
            http.setValue("application/json", forHTTPHeaderField: "Content-Type")
            http.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            http.setValue("Today-iOS/1.0", forHTTPHeaderField: "User-Agent")
            http.setValue("agent", forHTTPHeaderField: "X-Today-Stage")
            http.setValue("Bearer \(configuration.bearer)", forHTTPHeaderField: "Authorization")
            let body = Body(
              input: request.input, tools_version: request.toolsVersion, run_id: request.runID)
            http.httpBody = try Self.encoder.withLockUnchecked { try $0.encode(body) }
            guard (http.httpBody?.count ?? 0) <= 250_000 else {
              throw ModelClientError.rejected("request_too_large")
            }
            let (bytes, response) = try await Self.session.bytes(for: http)
            guard let status = (response as? HTTPURLResponse)?.statusCode else {
              throw ModelClientError.network
            }
            guard status == 200 else {
              var body = Data()
              for try await byte in bytes {
                body.append(byte)
                if body.count > 65_536 { break }
              }
              if status == 401 {
                await AIAccount.shared.sessionRejected(token: configuration.bearer)
              }
              let failure = LunaStreamDecoder.failure(status: status, body: body)
              Self.log.info(
                "AGENT_STEP run=\(request.runID, privacy: .public) http=\(status) error=\(String(describing: failure), privacy: .public)"
              )
              throw failure
            }
            // A 200 can precede the first decoded event. A subsequent transport error
            // is a truncated turn, even when all we saw was an SSE preamble.
            accepted = true
            var decoder = LunaStreamDecoder()
            for try await line in bytes.lines {
              try Task.checkCancellation()
              // `lines` drops blank separators; every Responses event is one `data:` line.
              guard line.hasPrefix("data:") else { continue }
              _ = try decoder.feed(line: line)
              for event in try decoder.feed(line: "") { continuation.yield(event) }
              if decoder.finished { break }
            }
            for event in try decoder.finish() { continuation.yield(event) }
            guard decoder.finished else { throw ModelClientError.incomplete }
            continuation.finish()
          } catch let error as ModelClientError {
            continuation.finish(throwing: error)
          } catch is CancellationError {
            continuation.finish(throwing: CancellationError())
          } catch let error as URLError where error.code == .cancelled {
            continuation.finish(throwing: CancellationError())
          } catch {
            continuation.finish(
              throwing: accepted ? ModelClientError.incomplete : ModelClientError.network)
          }
        }
        continuation.onTermination = { _ in task.cancel() }
      }
    }
  }

  extension HostedLunaClient: DecisionClient {
    /// No history, tool results, or planner state are needed to classify the submission.
    public func decide(_ text: String) async throws -> AgentDecision {
      try Task.checkCancellation()
      let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !input.isEmpty, input.utf16.count <= 4_096 else {
        throw ModelClientError.rejected("invalid_input")
      }
      guard let account = configuration(),
        !account.bearer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        var origin = URLComponents(url: account.endpoint, resolvingAgainstBaseURL: false),
        origin.scheme == "https", origin.host != nil, origin.user == nil, origin.password == nil
      else { throw ModelClientError.unavailable }
      origin.path = "/v1/decisions"
      origin.query = nil
      origin.fragment = nil
      guard let url = origin.url else { throw ModelClientError.unavailable }
      var request = URLRequest(url: url, timeoutInterval: 1.5)
      request.httpMethod = "POST"
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.setValue("application/json", forHTTPHeaderField: "Accept")
      request.setValue("Today-iOS/1.0", forHTTPHeaderField: "User-Agent")
      request.setValue("Bearer \(account.bearer)", forHTTPHeaderField: "Authorization")
      request.httpBody = try Self.encoder.withLockUnchecked { try $0.encode(["input": input]) }

      let (data, response) = try await decisionResponse(for: request)
      try Task.checkCancellation()
      guard let http = response as? HTTPURLResponse else { throw ModelClientError.network }
      if http.statusCode == 401 {
        await AIAccount.shared.sessionRejected(token: account.bearer)
        throw ModelClientError.unavailable
      }
      if http.statusCode == 404 { throw ModelClientError.rejected("decisions_unavailable") }
      guard http.statusCode == 200 else {
        if http.statusCode == 502, JSONValue.parse(data)?["error"] == "invalid_decision" {
          throw ModelClientError.incomplete
        }
        throw LunaStreamDecoder.failure(status: http.statusCode, body: data)
      }
      guard data.count <= 16_384, case .object(let body)? = JSONValue.parse(data),
        body.count == 2, let name = body["intent"]?.string,
        let intent = AgentDecision.Intent(rawValue: name),
        case .number(let confidence)? = body["confidence"],
        confidence.isFinite, (0...1).contains(confidence)
      else { throw ModelClientError.incomplete }
      guard configuration()?.bearer == account.bearer else { throw CancellationError() }
      return AgentDecision(intent: intent, confidence: confidence)
    }

    /// The URL request timeout measures inactivity. Bound the whole exchange as well.
    private func decisionResponse(for request: URLRequest) async throws -> (Data, URLResponse) {
      do {
        return try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
          group.addTask {
            try Task.checkCancellation()
            return try await self.loadDecision(request)
          }
          group.addTask {
            try await Task.sleep(for: .seconds(request.timeoutInterval))
            throw ModelClientError.network
          }
          defer { group.cancelAll() }
          guard let response = try await group.next() else { throw CancellationError() }
          return response
        }
      } catch is CancellationError {
        throw CancellationError()
      } catch let error as URLError where error.code == .cancelled {
        throw CancellationError()
      } catch {
        try Task.checkCancellation()
        throw ModelClientError.network
      }
    }
  }
#endif
