import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

/// Draws `text` as a QR code. The caller owns the text and decides how long it stays on screen.
struct QRCodeImage: View {
    let text: String

    var body: some View {
        if let image = Self.render(text) {
            Image(decorative: image, scale: 1)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .padding(8)
                .background(Color.white)
                .accessibilityElement()
                .accessibilityLabel("Crew invite QR code")
        } else {
            Text("The invite is too long for a QR code. Use the text below.")
                .font(.footnote)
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
