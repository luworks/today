import Foundation
import Testing
import TodayCore

@Suite
struct VoiceWaveformLogicTests {
  @Test
  func pcmDecibelsAndNormalizedLevelRespondToSignalAmplitude() {
    #expect(VoiceMeterMath.pcmDecibels([]).isInfinite)
    #expect(VoiceMeterMath.decibelLevel(-.infinity) == 0)
    #expect(VoiceMeterMath.decibelLevel(.nan) == 0)

    let silence = [Float](repeating: 0, count: 160)
    #expect(VoiceMeterMath.pcmDecibels(silence).isInfinite)

    let loud = (0..<160).map { $0.isMultiple(of: 2) ? Float(0.5) : Float(-0.5) }
    let loudDb = VoiceMeterMath.pcmDecibels(loud)
    #expect(loudDb > -7 && loudDb < -5)
    #expect(VoiceMeterMath.decibelLevel(loudDb) == 1)

    let mid = (0..<160).map { $0.isMultiple(of: 2) ? Float(0.02) : Float(-0.02) }
    let midLevel = VoiceMeterMath.decibelLevel(VoiceMeterMath.pcmDecibels(mid))
    #expect(midLevel > 0.35 && midLevel < 0.5)

    let dirty: [Float] = [.nan, .infinity, -.infinity, 2.5, -2.5, 0.25]
    #expect(VoiceMeterMath.sanitizePCM(dirty) == [0, 0, 0, 1, -1, 0.25])
  }

  @Test
  func waveformHeightFadesWithAgeAndRespectsBounds() {
    let fresh = VoiceMeterMath.waveformHeight(level: 1, age: 0, columns: 20)
    let older = VoiceMeterMath.waveformHeight(level: 1, age: 18, columns: 20)
    let silent = VoiceMeterMath.waveformHeight(level: 0, age: 0, columns: 20)
    #expect(fresh == VoiceMeterMath.waveformBarHeight)
    #expect(older > VoiceMeterMath.waveformDotHeight && older < fresh)
    #expect(silent == VoiceMeterMath.waveformDotHeight)
  }

  @Test
  func speechGateIgnoresZeroBuffersAndSingleBumpsBeforeHearingSpeech() {
    var gate = VoiceSpeechGate()
    // All-zero first buffer must not drag floorDb to -infinity.
    gate.ingest(decibels: -.infinity, durationMs: 100)
    for _ in 0..<5 {
      gate.ingest(decibels: -52, durationMs: 100)
    }
    #expect(gate.thresholdDb == -40)
    #expect(!gate.heardSpeech)

    // A single 50 ms tap bump is not sustained speech.
    gate.ingest(decibels: -24, durationMs: 50)
    #expect(!gate.heardSpeech)

    gate.ingest(decibels: -50, durationMs: 3_600)
    #expect(gate.shouldShowQuietNotice(hasTranscript: false))
    #expect(!gate.shouldShowQuietNotice(hasTranscript: true))

    // Sustained speech clears the quiet notice.
    gate.ingest(decibels: -24, durationMs: 120)
    #expect(gate.heardSpeech)
    #expect(!gate.shouldShowQuietNotice(hasTranscript: false))
  }

  @Test
  func languageDetectionGateTrimsLeadingSilenceAndThrottlesRetries() {
    var gate = VoiceLanguageDetectionGate()
    // 2.5 seconds of leading silence never locks language and requests pre-roll trimming.
    var trimmed = false
    var bufferCount = 0
    for _ in 0..<12 {
      bufferCount += 3_200
      let decision = gate.ingest(
        sampleCount: 3_200, heardSpeech: false, bufferCount: bufferCount)
      #expect(decision.action == .wait)
      if decision.trimToPreRoll {
        trimmed = true
        bufferCount = VoiceLanguageDetectionGate.preRollSamples
      }
    }
    #expect(trimmed)
    #expect(!gate.speechStarted)

    // Speech begins: waits until 0.8 s (12,800 samples) before first detect.
    for step in 1...4 {
      bufferCount += 3_200
      let decision = gate.ingest(
        sampleCount: 3_200, heardSpeech: true, bufferCount: bufferCount)
      if step < 4 {
        #expect(decision.action == .wait)
      } else {
        #expect(decision.action == .detect)
      }
    }

    // Small chunk right after .noSpeech is throttled; next 200 ms stride retries.
    #expect(
      gate.ingest(sampleCount: 1_000, heardSpeech: true, bufferCount: bufferCount + 1_000).action
        == .wait)
    #expect(
      gate.ingest(sampleCount: 2_200, heardSpeech: true, bufferCount: bufferCount + 3_200).action
        == .detect)

    // After 2.0 s of speech without detection, falls back cleanly.
    #expect(
      gate.ingest(sampleCount: 20_000, heardSpeech: true, bufferCount: 30_000).action == .fallback)
  }

  @Test
  func holdGestureAppliesHysteresisForCancelAndLock() {
    #expect(VoiceHoldGestureMath.nextIntent(left: 59, up: 0, current: .keep) == .keep)
    #expect(VoiceHoldGestureMath.nextIntent(left: 60, up: 0, current: .keep) == .cancel)
    #expect(VoiceHoldGestureMath.nextIntent(left: 42, up: 0, current: .cancel) == .cancel)
    #expect(VoiceHoldGestureMath.nextIntent(left: 37, up: 0, current: .cancel) == .keep)

    #expect(VoiceHoldGestureMath.nextIntent(left: 0, up: 81, current: .keep) == .keep)
    #expect(VoiceHoldGestureMath.nextIntent(left: 0, up: 82, current: .keep) == .lock)
    #expect(VoiceHoldGestureMath.nextIntent(left: 0, up: 60, current: .lock) == .lock)
    #expect(VoiceHoldGestureMath.nextIntent(left: 0, up: 54, current: .lock) == .keep)
    #expect(
      VoiceHoldGestureMath.nextIntent(left: 0, up: 100, current: .keep, lockEnabled: false)
        == .keep)
  }

  @Test
  func clockFormatShowsElapsedAndFinalCountdown() {
    let early = VoiceClockFormat.format(elapsedSeconds: 4.9)
    #expect(early.elapsed == "0:04")
    #expect(early.remainingWarning == nil)

    let warning = VoiceClockFormat.format(elapsedSeconds: 76.2)
    #expect(warning.elapsed == "1:16")
    #expect(warning.remainingWarning == 14)

    let end = VoiceClockFormat.format(elapsedSeconds: 95)
    #expect(end.elapsed == "1:35")
    #expect(end.remainingWarning == 0)
  }

  @Test
  func contextPhrasesDeduplicateCleanAndRespectLimit() {
    let input = [
      "  Alex   Zhang  ",
      "alex zhang",
      "A",
      "PR\0 review",
      "   ",
      "Standup meeting",
    ]
    let phrases = VoiceContextPhrases.extract(from: input, limit: 64)
    #expect(phrases == ["Alex Zhang", "PR review", "Standup meeting"])

    let many = (0..<100).map { "Project \($0)" }
    #expect(VoiceContextPhrases.extract(from: many).count == VoiceContextPhrases.maxPhrases)
  }

  @Test
  func joinSegmentsRespectsExplicitJoinAndAsciiSpacing() {
    let en = VoiceContextPhrases.joinSegments(committed: "Call Alex", tail: "tomorrow")
    #expect(en.committed == "Call Alex")
    #expect(en.tail == " tomorrow")

    let explicitJoin = VoiceContextPhrases.joinSegments(
      committed: "Call Alex", tail: ",", tailJoinsPrevious: true)
    #expect(explicitJoin.tail == ",")

    let explicitSpace = VoiceContextPhrases.joinSegments(
      committed: "Call Alex", tail: "now", tailJoinsPrevious: false)
    #expect(explicitSpace.tail == " now")

    let zh = VoiceContextPhrases.joinSegments(committed: "明天提醒我", tail: "交报告")
    #expect(zh.committed == "明天提醒我")
    #expect(zh.tail == "交报告")
  }
}
