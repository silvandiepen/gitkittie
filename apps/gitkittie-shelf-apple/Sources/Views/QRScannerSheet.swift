#if os(iOS)
import SwiftUI
import VisionKit

/// Scans one QR code with the camera and hands back its text.
struct QRScannerSheet: View {
    let onCode: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Group {
                if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
                    Scanner(onCode: onCode, onFailure: { failure = $0 })
                        .ignoresSafeArea()
                        .overlay(alignment: .bottom) { InlineError(message: failure).padding().background(.bar) }
                } else {
                    ContentUnavailableView(
                        "The camera is not available",
                        systemImage: "camera.fill",
                        description: Text("Allow camera access for Shelf in Settings, or paste the link instead.")
                    )
                }
            }
            .navigationTitle("Scan login code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }

    private struct Scanner: UIViewControllerRepresentable {
        let onCode: (String) -> Void
        let onFailure: (String) -> Void

        func makeUIViewController(context: Context) -> DataScannerViewController {
            let controller = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], qualityLevel: .balanced, isHighlightingEnabled: true)
            controller.delegate = context.coordinator
            return controller
        }

        func updateUIViewController(_ controller: DataScannerViewController, context: Context) {
            guard !controller.isScanning else { return }
            do { try controller.startScanning() } catch { onFailure("The camera could not start: \(error.localizedDescription)") }
        }

        func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }

        @MainActor
        final class Coordinator: NSObject, DataScannerViewControllerDelegate {
            let onCode: (String) -> Void
            private var done = false
            init(onCode: @escaping (String) -> Void) { self.onCode = onCode }

            func dataScanner(_ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
                guard !done else { return }
                for case .barcode(let code) in addedItems {
                    if let text = code.payloadStringValue {
                        done = true
                        scanner.stopScanning()
                        onCode(text)
                        return
                    }
                }
            }
        }
    }
}
#endif
