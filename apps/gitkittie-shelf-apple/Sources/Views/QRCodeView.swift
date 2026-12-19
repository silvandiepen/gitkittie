import CoreImage.CIFilterBuiltins
import SwiftUI

/// A QR code drawn from text, with the quiet zone the scanners need. White modules on black would
/// scan badly, so it is always black on white, in both appearances.
struct QRCodeView: View {
    let text: String
    var size: CGFloat = 200

    var body: some View {
        if let image = Self.render(text) {
            Image(decorative: image, scale: 1)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .padding(8)
                .background(.white, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityLabel("QR code")
        } else {
            Text("The QR code could not be drawn.").font(.footnote).foregroundStyle(.secondary)
        }
    }

    static func render(_ text: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        return CIContext().createCGImage(scaled, from: scaled.extent)
    }
}
