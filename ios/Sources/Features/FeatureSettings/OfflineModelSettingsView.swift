#if os(iOS)
  import SwiftUI
  import TodayCore
  import TodayPlatform

  struct OfflineModelSettingsView: View {
    private let controller = OfflineModelController.shared

    var body: some View {
      Form {
        Section {
          LabeledContent("Model", value: OfflineModelCatalog.displayName)
          LabeledContent("Download Size", value: "1.6 GB")
          LabeledContent("Status", value: controller.state.statusLabel)
        } footer: {
          Text(
            "Runs locally on your iPhone with Apple MLX when you are offline or not signed in to Luna AI. It can add, change, complete and delete items; each one waits on a card until you tap Add or Apply. Answers questions about your plans, and chats. It has no internet, and it can be wrong more often than Luna AI."
          )
        }

        Section {
          switch controller.state {
          case .unsupported:
            Text("On-device offline AI requires an Apple Silicon iPhone.")
              .foregroundStyle(.secondary)
          case .notDownloaded:
            Button("Download Offline Model") {
              controller.downloadModel()
            }
          case .downloading(let progress):
            VStack(alignment: .leading, spacing: 8) {
              ProgressView(value: progress)
              Text("Downloading \(Int((progress * 100).rounded()))%…")
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            Button("Cancel Download", role: .destructive) {
              controller.cancelDownload()
            }
          case .ready:
            Button("Delete Offline Model", role: .destructive) {
              controller.deleteModel()
            }
          case .failed(let message):
            Text(message)
              .font(.footnote)
              .foregroundStyle(.secondary)
            Button("Retry Download") {
              controller.downloadModel()
            }
          }
        }
      }
      .navigationTitle("Offline AI Model")
      .onAppear {
        controller.refreshStatus()
      }
    }
  }
#endif
