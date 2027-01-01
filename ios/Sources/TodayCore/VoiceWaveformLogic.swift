import Foundation

public enum VoiceMeterMath {
  public static let waveformDotHeight: Double = 3
  public static let waveformBarHeight: Double = 26

  public static func pcmDecibels(_ samples: [Float]) -> Double {
    guard !samples.isEmpty else { return -.infinity }
    var sum = 0.0
    var squares = 0.0
    for sample in samples {
      let value = sample.isFinite ? Double(min(max(sample, -1), 1)) : 0
      sum += value
      squares += value * value
    }
    let count = Double(samples.count)
    let mean = sum / count
    let variance = max(0, squares / count - mean * mean)
    let rms = sqrt(variance)
    guard rms > 0 else { return -.infinity }
    return 20 * log10(rms)
  }

  public static func decibelLevel(_ decibels: Double) -> Double {
    guard decibels.isFinite else { return 0 }
    return min(max((decibels + 48) / 34, 0), 1)
  }

  public static func waveformHeight(
    level: Double,
    age: Int,
    columns: Int,
    barHeight: Double = waveformBarHeight,
    dotHeight: Double = waveformDotHeight
  ) -> Double {
    guard columns > 0 else { return dotHeight }
    let fade = min(max(Double(columns - age) / (Double(columns) * 0.4), 0), 1)
    let strength = min(max(level, 0), 1)
    return dotHeight + sqrt(strength) * fade * (barHeight - dotHeight)
  }

  public static func sanitizePCM(_ samples: [Float]) -> [Float] {
    samples.map { sample in
      guard sample.isFinite else { return 0 }
      return min(max(sample, -1), 1)
    }
  }
}

public struct VoiceSpeechGate: Equatable, Sendable {
  public static let noiseFloorWindowMs: Double = 500
  public static let speechMarginDb: Double = 12
  public static let minThresholdDb: Double = -45
  public static let maxThresholdDb: Double = -28
  public static let fallbackThresholdDb: Double = -43
  public static let quietNoticeSeconds: Double = 4
  public static let minSpeechDurationMs: Double = 150

  public private(set) var elapsedMs: Double = 0
  public private(set) var floorDb: Double = .infinity
  public private(set) var peakDb: Double = -.infinity
  public private(set) var speechMs: Double = 0

  public init() {}

  public mutating func ingest(decibels: Double, durationMs: Double) {
    let safeDuration = durationMs.isFinite ? max(0, durationMs) : 0
    let inWindow = elapsedMs < Self.noiseFloorWindowMs
    elapsedMs += safeDuration
    guard decibels.isFinite else { return }

    if inWindow {
      floorDb = min(floorDb, decibels)
    }
    peakDb = max(peakDb, decibels)
    if decibels >= thresholdDb {
      speechMs += safeDuration
    }
  }

  public var thresholdDb: Double {
    guard elapsedMs >= Self.noiseFloorWindowMs, floorDb.isFinite else {
      return Self.fallbackThresholdDb
    }
    return min(max(floorDb + Self.speechMarginDb, Self.minThresholdDb), Self.maxThresholdDb)
  }

  public var heardSpeech: Bool {
    speechMs >= Self.minSpeechDurationMs
  }

  public func shouldShowQuietNotice(hasTranscript: Bool) -> Bool {
    !hasTranscript && !heardSpeech && (elapsedMs / 1_000) >= Self.quietNoticeSeconds
  }
}

/// Pure decision logic for streaming language detection: trims leading silence to a short pre-roll,
/// triggers detection once enough speech has accumulated, and throttles `.noSpeech` retries.
public struct VoiceLanguageDetectionGate: Equatable, Sendable {
  public static let preRollSamples = 6_400
  public static let minSpeechSamples = 12_800
  public static let retryStrideSamples = 3_200
  public static let maxSpeechBeforeFallbackSamples = 32_000

  public enum Action: Equatable, Sendable {
    case wait
    case detect
    case fallback
  }

  public private(set) var speechStarted = false
  public private(set) var speechSamples = 0
  public private(set) var lastAttemptSpeechSamples = 0

  public init() {}

  public mutating func ingest(
    sampleCount: Int,
    heardSpeech: Bool,
    bufferCount: Int
  ) -> (trimToPreRoll: Bool, action: Action) {
    guard sampleCount > 0 else { return (false, .wait) }
    if heardSpeech {
      speechStarted = true
    }
    if !speechStarted {
      return (bufferCount > Self.preRollSamples, .wait)
    }
    speechSamples += sampleCount
    if speechSamples >= Self.maxSpeechBeforeFallbackSamples {
      return (false, .fallback)
    }
    guard speechSamples >= Self.minSpeechSamples else {
      return (false, .wait)
    }
    if lastAttemptSpeechSamples == 0
      || speechSamples - lastAttemptSpeechSamples >= Self.retryStrideSamples
    {
      lastAttemptSpeechSamples = speechSamples
      return (false, .detect)
    }
    return (false, .wait)
  }
}

public enum VoiceHoldIntent: Equatable, Sendable {
  case keep
  case cancel
  case lock
}

public enum VoiceHoldGestureMath {
  public static let cancelEnterPt: Double = 60
  public static let cancelExitPt: Double = 38
  public static let lockEnterPt: Double = 82
  public static let lockExitPt: Double = 55

  public static func nextIntent(
    left: Double,
    up: Double,
    current: VoiceHoldIntent,
    lockEnabled: Bool = true
  ) -> VoiceHoldIntent {
    let cancelThreshold = current == .cancel ? cancelExitPt : cancelEnterPt
    if left >= cancelThreshold {
      return .cancel
    }
    if lockEnabled {
      let lockThreshold = current == .lock ? lockExitPt : lockEnterPt
      if up >= lockThreshold {
        return .lock
      }
    }
    return .keep
  }
}

public enum VoiceClockFormat {
  public static let maxDurationSeconds: Double = 90
  public static let warningRemainingSeconds: Int = 15

  public struct Display: Equatable, Sendable {
    public let elapsed: String
    public let remainingWarning: Int?
  }

  public static func format(
    elapsedSeconds: Double,
    maxSeconds: Double = maxDurationSeconds
  ) -> Display {
    let clamped = max(0, elapsedSeconds.isFinite ? elapsedSeconds : 0)
    let seconds = Int(floor(clamped))
    let minutes = seconds / 60
    let remainder = seconds % 60
    let clock = String(format: "%d:%02d", minutes, remainder)
    let remaining = max(0, Int(ceil(maxSeconds - clamped)))
    let warning = remaining <= warningRemainingSeconds ? remaining : nil
    return Display(elapsed: clock, remainingWarning: warning)
  }
}

public enum VoiceContextPhrases {
  public static let maxPhrases = 64
  public static let minLength = 2
  public static let maxLength = 48

  public static func extract(from rawTitles: [String], limit: Int = maxPhrases) -> [String] {
    guard limit > 0 else { return [] }
    let cap = min(limit, maxPhrases)
    var seen = Set<String>()
    var result: [String] = []
    result.reserveCapacity(min(rawTitles.count, cap))

    for raw in rawTitles {
      let cleaned =
        raw
        .replacingOccurrences(of: "\0", with: "")
        .components(separatedBy: .whitespacesAndNewlines)
        .filter { !$0.isEmpty }
        .joined(separator: " ")
      guard cleaned.count >= minLength else { continue }
      let clipped =
        cleaned.count > maxLength
        ? String(cleaned.prefix(maxLength)).trimmingCharacters(in: .whitespaces)
        : cleaned
      guard clipped.count >= minLength else { continue }
      let key = clipped.lowercased()
      if seen.insert(key).inserted {
        result.append(clipped)
        if result.count >= cap { break }
      }
    }
    return result
  }

  public static func joinSegments(
    committed: String,
    tail: String,
    tailJoinsPrevious: Bool? = nil
  ) -> (committed: String, tail: String) {
    let trimmedCommitted = committed.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedTail = tail.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedCommitted.isEmpty, !trimmedTail.isEmpty else {
      return (trimmedCommitted, trimmedTail)
    }
    if let tailJoinsPrevious {
      return (trimmedCommitted, tailJoinsPrevious ? trimmedTail : " " + trimmedTail)
    }
    let needsSpace =
      trimmedCommitted.last?.isASCII == true && trimmedTail.first?.isASCII == true
      && trimmedTail.first?.isPunctuation == false
    return (trimmedCommitted, needsSpace ? " " + trimmedTail : trimmedTail)
  }
}
