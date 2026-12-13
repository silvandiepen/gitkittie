import SwiftUI

#if os(macOS)
import CoreImage.CIFilterBuiltins

struct TerminalPairingQR: View {
    let payload: String

    var body: some View {
        if let image = Self.image(for: payload) {
            Image(decorative: image, scale: 1)
                .resizable()
                .interpolation(.none)
                .frame(width: 188, height: 188)
                .padding(16)
                .background(.white, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityLabel("One-time pairing QR code")
        }
    }

    static func image(for payload: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }
}
#else
import VisionKit

struct TerminalInviteScanner: UIViewControllerRepresentable {
    let didScan: (String) -> Void
    let didFail: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(didScan: didScan, didFail: didFail) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced, recognizesMultipleItems: false, isGuidanceEnabled: true,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        Task { @MainActor in
            do { try scanner.startScanning() }
            catch { context.coordinator.didFail() }
        }
        return scanner
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ controller: DataScannerViewController, coordinator: Coordinator) {
        controller.stopScanning()
    }

    @MainActor final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let didScan: (String) -> Void
        let didFail: () -> Void
        private var finished = false

        init(didScan: @escaping (String) -> Void, didFail: @escaping () -> Void) {
            self.didScan = didScan
            self.didFail = didFail
        }

        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !finished else { return }
            for item in items {
                if case .barcode(let code) = item, let payload = code.payloadStringValue,
                   (try? TerminalPairingInvite(payload)) != nil {
                    finished = true
                    scanner.stopScanning()
                    didScan(payload)
                    return
                }
            }
        }

        func dataScanner(_ scanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            didFail()
        }
    }
}
#endif
