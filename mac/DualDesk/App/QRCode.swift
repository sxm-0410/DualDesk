import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins

/// QR code for the viewer link (F2), rendered with Core Image.
enum QRCode {
    /// A black-on-white QR code of `payload`, each module `scale` pixels, or nil if it cannot be encoded.
    static func image(for payload: String, scale: CGFloat = 8) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) else {
            return nil
        }
        return CIContext(options: [.useSoftwareRenderer: false]).createCGImage(output, from: output.extent)
    }
}
