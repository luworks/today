#if os(iOS)
  import Foundation
  import Testing
  import TodayCore
  import os
  @testable import TodayPlatform

  /// Every transport is injected. These requests never leave the test process.
  @Suite
  struct HostedDecisionTests {
    private static let account = HostedLunaClient.Configuration(
      endpoint: URL(string: "https://luna.example.invalid:8443/v1/responses")!,
      bearer: "synthetic")
    private static let valid = #"{"intent":"reminder","confidence":0.96}"#

    private static func response(_ body: String, status: Int = 200) -> (Data, URLResponse) {
      let http = HTTPURLResponse(
        url: account.endpoint, statusCode: status, httpVersion: nil, headerFields: nil)!
      return (Data(body.utf8), http)
    }

    @Test
    func sendsOnlyTheTrimmedMessageToTheSameOrigin() async throws {
      let input = "明天九点提醒我拿护照，然后 check in"
      let client: any DecisionClient = HostedLunaClient(configuration: { Self.account }) {
        request in
        #expect(request.url?.absoluteString == "https://luna.example.invalid:8443/v1/decisions")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(request.timeoutInterval == 1.5)
        let body = try #require(request.httpBody)
        let expected: JSONValue = ["input": .string(input)]
        #expect(JSONValue.parse(body) == expected)
        return Self.response(Self.valid)
      }
      let result = try await client.decide("\n  \(input)\t")
      #expect(result == AgentDecision(intent: .reminder, confidence: 0.96))
    }

    @Test
    func switchingAccountsDiscardsThePreviousResultAndUsesOnlyTheNewCredentials() async throws {
      let active = OSAllocatedUnfairLock(initialState: Self.account)
      let client = HostedLunaClient(configuration: { active.withLock { $0 } }) { request in
        let input = try #require(request.httpBody.flatMap { JSONValue.parse($0)?["input"]?.string })
        let authorization = request.value(forHTTPHeaderField: "Authorization")
        if input == "First" {
          #expect(authorization == "Bearer synthetic")
          active.withLock { $0 = .init(endpoint: Self.account.endpoint, bearer: "second") }
        } else {
          #expect(input == "Second")
          #expect(authorization == "Bearer second")
        }
        return Self.response(Self.valid)
      }
      await #expect(throws: CancellationError.self) { try await client.decide("First") }
      let next = try await client.decide("Second")
      #expect(next == AgentDecision(intent: .reminder, confidence: 0.96))
    }

    @Test
    func validatesCredentialsAndTheUTF16LimitBeforeSending() async throws {
      let full = String(repeating: "📅", count: 2_048)
      let client = HostedLunaClient(configuration: { Self.account }) { request in
        let body = try #require(request.httpBody)
        #expect(JSONValue.parse(body)?["input"]?.string == full)
        return Self.response(Self.valid)
      }
      _ = try await client.decide(" \(full) ")
      for input in [" \n\t", full + "a"] {
        await #expect(throws: ModelClientError.rejected("invalid_input")) {
          try await client.decide(input)
        }
      }
      let signedOut = HostedLunaClient(configuration: { nil }) { _ in
        Issue.record("A signed-out decision must not leave the device.")
        return Self.response(Self.valid)
      }
      await #expect(throws: ModelClientError.unavailable) { try await signedOut.decide("Hello") }
    }

    @Test
    func requiresAnExactDecisionWithANumericConfidence() async throws {
      for intent in [
        "reminder", "event", "alarm", "edit", "tidy", "followup", "query", "chat", "uncertain",
      ] {
        for confidence in [0, 1] {
          let client = HostedLunaClient(configuration: { Self.account }) { _ in
            Self.response(#"{"intent":"\#(intent)","confidence":\#(confidence)}"#)
          }
          let result = try await client.decide("Hello")
          #expect(result.intent.rawValue == intent)
          #expect(result.confidence == Double(confidence))
        }
      }
      for body in [
        "", "null", "{}", "[]", #"{"intent":"event"}"#, #"{"confidence":0.9}"#,
        #"{"intent":"delete","confidence":1}"#, #"{"intent":"chat","confidence":"0.7"}"#,
        #"{"intent":"chat","confidence":true}"#, #"{"intent":"query","confidence":-0.1}"#,
        #"{"intent":"query","confidence":1.001}"#, #"{"intent":"chat","confidence":1e500}"#,
        #"{"intent":"reminder","confidence":1,"tools":[]}"#,
      ] {
        let client = HostedLunaClient(configuration: { Self.account }) { _ in Self.response(body) }
        await #expect(throws: ModelClientError.incomplete) { try await client.decide("Hello") }
      }
    }

    @Test
    func distinguishesAnOlderWorkerFromQuotaAndNetworkFailuresWithoutRetrying() async {
      let failures: [(Int, ModelClientError)] = [
        (403, .unavailable), (404, .rejected("decisions_unavailable")),
        (429, .quota("service_budget_exhausted")), (502, .network), (302, .rejected("http_302")),
      ]
      for (status, expected) in failures {
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let client = HostedLunaClient(configuration: { Self.account }) { _ in
          attempts.withLock { $0 += 1 }
          return Self.response(
            status == 429 ? #"{"error":"service_budget_exhausted"}"# : "", status: status)
        }
        await #expect(throws: expected) { try await client.decide("Hello") }
        #expect(attempts.withLock { $0 } == 1)
      }
      for code in [URLError.notConnectedToInternet, .timedOut] {
        let client = HostedLunaClient(configuration: { Self.account }) { _ in throw URLError(code) }
        await #expect(throws: ModelClientError.network) { try await client.decide("Hello") }
      }
      let invalid = HostedLunaClient(configuration: { Self.account }) { _ in
        Self.response(#"{"error":"invalid_decision"}"#, status: 502)
      }
      await #expect(throws: ModelClientError.incomplete) { try await invalid.decide("Hello") }
    }

    @Test
    func boundsTheWholeExchangeEvenIfTheTransportNeverTimesOut() async {
      let client = HostedLunaClient(configuration: { Self.account }) { _ in
        try await Task.sleep(for: .seconds(10))
        return Self.response(Self.valid)
      }
      await #expect(throws: ModelClientError.network) { try await client.decide("Hello") }
    }

    @Test
    func cancelsAnInFlightDecisionAndDiscardsSignedOutResults() async {
      let (started, signal) = AsyncStream<Void>.makeStream()
      let client = HostedLunaClient(configuration: { Self.account }) { _ in
        signal.yield()
        try await Task.sleep(for: .seconds(10))
        return Self.response(Self.valid)
      }
      let task = Task {
        defer { signal.finish() }
        return try await client.decide("Hello")
      }
      var iterator = started.makeAsyncIterator()
      let didStart = await iterator.next() != nil
      #expect(didStart)
      task.cancel()
      await #expect(throws: CancellationError.self) { try await task.value }

      let cancelled = HostedLunaClient(configuration: { Self.account }) { _ in
        throw URLError(.cancelled)
      }
      await #expect(throws: CancellationError.self) { try await cancelled.decide("Hello") }

      let active = OSAllocatedUnfairLock(initialState: true)
      let expired = HostedLunaClient(configuration: { active.withLock { $0 } ? Self.account : nil })
      { _ in
        active.withLock { $0 = false }
        return Self.response(Self.valid)
      }
      await #expect(throws: CancellationError.self) { try await expired.decide("Hello") }
    }
  }
#endif
