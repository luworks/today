import Foundation
import XCTest
import zlib

@testable import TodayCore

final class TinyASRModelCatalogTests: XCTestCase {
  func testLanguageRoutingSelectsChineseOrEnglishPack() {
    XCTAssertEqual(TinyASRModelCatalog.modelFile(forLanguage: "zh"), TinyASRModelCatalog.chinese)
    XCTAssertEqual(
      TinyASRModelCatalog.modelFile(forLanguage: "zh-Hans"), TinyASRModelCatalog.chinese)
    XCTAssertEqual(TinyASRModelCatalog.modelFile(forLanguage: "en"), TinyASRModelCatalog.english)
    XCTAssertEqual(
      TinyASRModelCatalog.modelFile(forLanguage: "en-US"), TinyASRModelCatalog.english)

    XCTAssertEqual(
      TinyASRModelCatalog.normalizedLanguage(detected: "zh", fallbackLocales: ["en-US"]), "zh")
    XCTAssertEqual(
      TinyASRModelCatalog.normalizedLanguage(detected: "en", fallbackLocales: ["zh-Hans-CN"]), "en")
    XCTAssertEqual(
      TinyASRModelCatalog.normalizedLanguage(detected: nil, fallbackLocales: ["zh-Hans-CN"]), "zh")
    XCTAssertEqual(
      TinyASRModelCatalog.normalizedLanguage(detected: "", fallbackLocales: ["fr-FR", "en-US"]),
      "en")
  }

  func testCatalogChecksumsAndDownloadURLsArePinned() {
    XCTAssertEqual(TinyASRModelCatalog.requiredFiles.count, 4)
    XCTAssertGreaterThan(TinyASRModelCatalog.totalCompressedBytes, 70_000_000)
    for file in TinyASRModelCatalog.requiredFiles {
      XCTAssertEqual(file.compressedSHA256.count, 64)
      XCTAssertTrue(file.downloadURL.absoluteString.contains(TinyASRModelCatalog.revision))
      XCTAssertTrue(file.downloadURL.absoluteString.hasSuffix(".gz"))
    }
    XCTAssertEqual(TinyASRModelCatalog.progressFraction(completedBytes: 0, totalBytes: 0), 0)
    XCTAssertEqual(TinyASRModelCatalog.progressFraction(completedBytes: 50, totalBytes: 100), 0.5)
    XCTAssertEqual(TinyASRModelCatalog.progressFraction(completedBytes: 150, totalBytes: 100), 1)
  }

  func testGzipDecompressorRoundTripsAndVerifiesSHA256() throws {
    let dir = FileManager.default.temporaryDirectory
      .appending(path: "tinyasr-gzip-test-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let payload = Data(String(repeating: "明天早上七点叫我起床 / Wake me up at 7am.\n", count: 2_000).utf8)
    let gzURL = dir.appending(path: "sample.txt.gz")
    let outURL = dir.appending(path: "sample.txt")

    let compressed = try gzipCompress(payload)
    try compressed.write(to: gzURL)

    let hash = try GzipDecompressor.sha256Hex(of: gzURL)
    XCTAssertEqual(hash.count, 64)

    try GzipDecompressor.decompress(source: gzURL, destination: outURL)
    let restored = try Data(contentsOf: outURL)
    XCTAssertEqual(restored, payload)
  }

  func testGzipDecompressorRejectsCorruptInput() throws {
    let dir = FileManager.default.temporaryDirectory
      .appending(path: "tinyasr-gzip-corrupt-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let badURL = dir.appending(path: "bad.gz")
    let outURL = dir.appending(path: "out.bin")
    try Data([0x00, 0x01, 0x02, 0x03]).write(to: badURL)

    XCTAssertThrowsError(try GzipDecompressor.decompress(source: badURL, destination: outURL)) {
      error in
      XCTAssertEqual(error as? GzipDecompressor.Error, .corruptedData)
    }
  }

  private func gzipCompress(_ data: Data) throws -> Data {
    var stream = z_stream()
    guard
      deflateInit2_(
        &stream,
        Z_DEFAULT_COMPRESSION,
        Z_DEFLATED,
        16 + MAX_WBITS,
        8,
        Z_DEFAULT_STRATEGY,
        ZLIB_VERSION,
        Int32(MemoryLayout<z_stream>.size)
      ) == Z_OK
    else {
      throw GzipDecompressor.Error.corruptedData
    }
    defer { deflateEnd(&stream) }

    var output = Data()
    var buffer = [UInt8](repeating: 0, count: 16_384)
    data.withUnsafeBytes { rawIn in
      stream.next_in = UnsafeMutablePointer(mutating: rawIn.bindMemory(to: Bytef.self).baseAddress!)
      stream.avail_in = uInt(rawIn.count)
      repeat {
        let produced: Int = buffer.withUnsafeMutableBytes { rawOut in
          stream.next_out = rawOut.bindMemory(to: Bytef.self).baseAddress!
          stream.avail_out = uInt(rawOut.count)
          deflate(&stream, Z_FINISH)
          return rawOut.count - Int(stream.avail_out)
        }
        output.append(contentsOf: buffer.prefix(produced))
      } while stream.avail_out == 0
    }
    return output
  }
}
