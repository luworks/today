import Foundation

public struct OfflineModelFile: Equatable, Sendable {
  public let filename: String
  public let expectedByteCount: Int64
  public let sha256: String

  public init(filename: String, expectedByteCount: Int64, sha256: String) {
    self.filename = filename
    self.expectedByteCount = expectedByteCount
    self.sha256 = sha256
  }

  public var downloadURL: URL {
    let base = "https://huggingface.co/\(OfflineModelCatalog.repoID)/resolve/"
    return URL(string: "\(base)\(OfflineModelCatalog.revision)/\(filename)")!
  }
}

public enum OfflineModelCatalog {
  public static let displayName = "Qwen 3.5 2B (4-bit)"
  public static let repoID = "mlx-community/Qwen3.5-2B-4bit"
  public static let revision = "674aaa7240b91e8012fcad5d791b7dfe5ba90207"
  public static let minimumFreeDiskBytes: Int64 = 2_200_000_000
  public static let minimumAvailableMemoryBytes: UInt64 = 2_200 * 1024 * 1024

  public static let requiredFiles: [OfflineModelFile] = [
    OfflineModelFile(
      filename: "config.json",
      expectedByteCount: 3_113,
      sha256: "beb7fc5a6e0405fe332821cf1a8ef7b69bb390a8c8933171647de5579debf949"
    ),
    OfflineModelFile(
      filename: "chat_template.jinja",
      expectedByteCount: 7_755,
      sha256: "273d8e0e683b885071fb17e08d71e5f2a5ddfb5309756181681de4f5a1822d80"
    ),
    OfflineModelFile(
      filename: "tokenizer_config.json",
      expectedByteCount: 1_139,
      sha256: "e98f1901ac6f0adff67b1d540bfa0c36ac1a0cf59eb72ed78146ef89aafa1182"
    ),
    OfflineModelFile(
      filename: "model.safetensors.index.json",
      expectedByteCount: 81_722,
      sha256: "8294c05cca7d53a6c33e3db2b379539bd296d054e0b689711b16b6ac93c7e49d"
    ),
    OfflineModelFile(
      filename: "vocab.json",
      expectedByteCount: 6_722_759,
      sha256: "ce99b4cb2983d118806ce0a8b777a35b093e2000a503ebde25853284c9dfa003"
    ),
    OfflineModelFile(
      filename: "tokenizer.json",
      expectedByteCount: 19_989_343,
      sha256: "87a7830d63fcf43bf241c3c5242e96e62dd3fdc29224ca26fed8ea333db72de4"
    ),
    OfflineModelFile(
      filename: "model.safetensors",
      expectedByteCount: 1_722_271_785,
      sha256: "713fe7e5d3c3965f7106b0d0ee17615f7869c23c8d327996df8c1196fbcf07d5"
    ),
  ]

  public static var totalExpectedBytes: Int64 {
    requiredFiles.reduce(0) { $0 + $1.expectedByteCount }
  }

  public static func progressFraction(completedBytes: Int64, totalBytes: Int64) -> Double {
    guard totalBytes > 0 else { return 0 }
    return min(max(Double(completedBytes) / Double(totalBytes), 0), 1)
  }
}
