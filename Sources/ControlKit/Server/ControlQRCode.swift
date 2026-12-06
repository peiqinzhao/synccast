import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// QR code for `ControlServer.webRemoteURL`, for the host's remote-control settings UI.
public enum ControlQRCode {
    /// Crisp black-on-white QR image with `pixelsPerModule` pixels per module (no smoothing) and
    /// at least the standard 4-module quiet zone. Error correction "M".
    public static func image(for url: URL, pixelsPerModule: Int = 8) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let ppm = CGFloat(max(1, pixelsPerModule))
        let scaled = output.transformed(by: CGAffineTransform(scaleX: ppm, y: ppm))
        // Pad with white to a full 4-module quiet zone (the generator's own margin is smaller).
        let extent = scaled.extent.insetBy(dx: -3 * ppm, dy: -3 * ppm)
        let padded = scaled.composited(over: CIImage(color: .white).cropped(to: extent))
        let context = CIContext(options: [.useSoftwareRenderer: true])
        return context.createCGImage(padded, from: extent)
    }
}
