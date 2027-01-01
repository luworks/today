import CryptoKit
import Foundation
import zlib

public struct TinyASRModelFile: Equatable, Sendable {
  public let id: String
  public let localFilename: String
  public let remotePath: String
  public let compressedByteCount: Int64
  public let compressedSHA256: String

  public init(
    id: String,
    localFilename: String,
    remotePath: String,
    compressedByteCount: Int64,
    compressedSHA256: String
  ) {
    self.id = id
    self.localFilename = localFilename
    self.remotePath = remotePath
    self.compressedByteCount = compressedByteCount
    self.compressedSHA256 = compressedSHA256
  }

  public var downloadURL: URL {
    let base = "https://huggingface.co/TelegramMessenger/TinyASR/resolve/"
    return URL(string: "\(base)\(TinyASRModelCatalog.revision)/\(remotePath)")!
  }
}

public enum TinyASRModelCatalog {
  public static let revision = "0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239"
  public static let lidCandidates = "zh,en"

  public static let vad = TinyASRModelFile(
    id: "vad",
    localFilename: "silero_vad.onnx",
    remotePath: "models/silero_vad.onnx.gz",
    compressedByteCount: 1_936_861,
    compressedSHA256: "4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13"
  )

  public static let lid = TinyASRModelFile(
    id: "lid",
    localFilename: "tinylid.bin",
    remotePath: "models/tinylid.bin.gz",
    compressedByteCount: 3_877_996,
    compressedSHA256: "40237963d6012b31ac8a62a3efe887f0a1a1a07ed6dd99bf0b3e48b739029876"
  )

  public static let chinese = TinyASRModelFile(
    id: "zh",
    localFilename: "zh.tzf",
    remotePath: "models/zh.tzf.gz",
    compressedByteCount: 37_248_428,
    compressedSHA256: "533cd1ccf30fc6f4e0308dfa81f80f0323bacc51a927c1850a24e7a8e176bb59"
  )

  public static let english = TinyASRModelFile(
    id: "en",
    localFilename: "en-es-it-pt.tzf",
    remotePath: "models/en-es-it-pt.tzf.gz",
    compressedByteCount: 32_201_841,
    compressedSHA256: "7f2dcfcf16abd076769291aff538afa48ae08697c1ec69b90c7b9896f28b2e20"
  )

  public static let requiredFiles: [TinyASRModelFile] = [vad, lid, chinese, english]

  public static var totalCompressedBytes: Int64 {
    requiredFiles.reduce(0) { $0 + $1.compressedByteCount }
  }

  public static func modelFile(forLanguage code: String) -> TinyASRModelFile {
    let lower = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if lower == "zh" || lower.hasPrefix("zh-") || lower.hasPrefix("zh_") {
      return chinese
    }
    return english
  }

  public static func normalizedLanguage(
    detected: String?,
    fallbackLocales: [String]
  ) -> String {
    if let detected {
      let lower = detected.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if lower == "zh" || lower.hasPrefix("zh-") || lower.hasPrefix("zh_") { return "zh" }
      if lower == "en" || lower.hasPrefix("en-") || lower.hasPrefix("en_") { return "en" }
    }
    for locale in fallbackLocales {
      let lower = locale.lowercased()
      if lower == "zh" || lower.hasPrefix("zh-") || lower.hasPrefix("zh_") { return "zh" }
      if lower == "en" || lower.hasPrefix("en-") || lower.hasPrefix("en_") { return "en" }
    }
    return "en"
  }

  public static func progressFraction(completedBytes: Int64, totalBytes: Int64) -> Double {
    guard totalBytes > 0 else { return 0 }
    let ratio = Double(completedBytes) / Double(totalBytes)
    return min(max(ratio, 0), 1)
  }
}

public enum GzipDecompressor {
  public enum Error: Swift.Error, Equatable, Sendable {
    case corruptedData
    case ioError
  }

  private static let chunkSize = 65_536

  public static func sha256Hex(of url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hasher = SHA256()
    while true {
      guard let data = try handle.read(upToCount: chunkSize), !data.isEmpty else { break }
      hasher.update(data: data)
    }
    let digest = hasher.finalize()
    return digest.map { String(format: "%02x", $0) }.joined()
  }

  public static func decompress(source: URL, destination: URL) throws {
    let input = try FileHandle(forReadingFrom: source)
    defer { try? input.close() }

    let fm = FileManager.default
    if fm.fileExists(atPath: destination.path) {
      try fm.removeItem(at: destination)
    }
    guard fm.createFile(atPath: destination.path, contents: nil) else {
      throw Error.ioError
    }
    let output = try FileHandle(forWritingTo: destination)
    defer { try? output.close() }

    var stream = z_stream()
    let initStatus = inflateInit2_(
      &stream,
      16 + MAX_WBITS,
      ZLIB_VERSION,
      Int32(MemoryLayout<z_stream>.size)
    )
    guard initStatus == Z_OK else { throw Error.corruptedData }
    defer { inflateEnd(&stream) }

    var outBuffer = [UInt8](repeating: 0, count: chunkSize)
    var reachedEnd = false

    while !reachedEnd {
      guard let chunk = try input.read(upToCount: chunkSize), !chunk.isEmpty else {
        throw Error.corruptedData
      }
      let status: Int32 = try chunk.withUnsafeBytes { rawIn in
        guard let inPtr = rawIn.bindMemory(to: Bytef.self).baseAddress else {
          return Z_DATA_ERROR
        }
        stream.next_in = UnsafeMutablePointer(mutating: inPtr)
        stream.avail_in = uInt(rawIn.count)

        while stream.avail_in > 0 {
          let produced: Int = outBuffer.withUnsafeMutableBytes { rawOut in
            let outPtr = rawOut.bindMemory(to: Bytef.self).baseAddress!
            stream.next_out = outPtr
            stream.avail_out = uInt(rawOut.count)
            let ret = inflate(&stream, Z_NO_FLUSH)
            if ret == Z_STREAM_END {
              reachedEnd = true
            } else if ret != Z_OK {
              return -1
            }
            return rawOut.count - Int(stream.avail_out)
          }
          if produced < 0 { return Z_DATA_ERROR }
          if produced > 0 {
            try output.write(contentsOf: outBuffer.prefix(produced))
          }
          if reachedEnd { return Z_STREAM_END }
        }
        return Z_OK
      }
      if status == Z_DATA_ERROR {
        throw Error.corruptedData
      }
    }
  }
}
