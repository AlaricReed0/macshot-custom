import CoreGraphics
import CoreImage

// App-only entry points. VisionOCR.swift is also compiled into the OCR service,
// which must not know about the client that talks to it.
extension VisionOCR {

    /// All consumers share the same recovery path, including geometry-based tools.
    /// Pass `includeCharacterBoxes` when the caller needs `boundingBox(for:)`
    /// on substrings (PII redaction); it costs one Vision lookup per character.
    nonisolated static func performTextRecognition(
        cgImage: CGImage,
        includeCharacterBoxes: Bool = false,
        completionHandler: @escaping ([OCRTextObservation], Error?) -> Void
    ) {
        OCRServiceClient.shared.recognize(cgImage: cgImage, includeCharacterBoxes: includeCharacterBoxes) { lines, error, _ in
            completionHandler(lines, error)
        }
    }

    nonisolated static func performTextAndQRCodeRecognition(
        cgImage: CGImage,
        completionHandler: @escaping (OCRScanResult) -> Void
    ) {
        let preparedImage = preprocessForTextOCR(cgImage)
        performTextRecognition(cgImage: preparedImage) { observations, _ in
            let text = observations.map(\.text).joined(separator: "\n")
            let qrCodes = detectQRCodes(cgImage: cgImage)
            completionHandler(OCRScanResult(text: text, qrCodes: qrCodes))
        }
    }

    /// Upscale small UI crops (e.g. 1x screenshots or compact menu bars) 2x with
    /// Lanczos + mild sharpen so Vision separates small CJK strokes cleanly.
    nonisolated private static func preprocessForTextOCR(_ cgImage: CGImage) -> CGImage {
        let minSide = min(cgImage.width, cgImage.height)
        let maxSide = max(cgImage.width, cgImage.height)
        guard minSide > 0, maxSide < 2200, (minSide < 700 || cgImage.width * cgImage.height < 900_000) else {
            return cgImage
        }
        let ciImage = CIImage(cgImage: cgImage)
        guard let lanczos = CIFilter(name: "CILanczosScaleTransform") else { return cgImage }
        lanczos.setValue(ciImage, forKey: kCIInputImageKey)
        lanczos.setValue(2.0, forKey: kCIInputScaleKey)
        lanczos.setValue(1.0, forKey: kCIInputAspectRatioKey)
        guard var output = lanczos.outputImage else { return cgImage }

        if let sharpen = CIFilter(name: "CISharpenLuminance") {
            sharpen.setValue(output, forKey: kCIInputImageKey)
            sharpen.setValue(0.35, forKey: kCIInputSharpnessKey)
            if let sharpened = sharpen.outputImage {
                output = sharpened
            }
        }
        let context = CIContext(options: [.useSoftwareRenderer: false])
        return context.createCGImage(output, from: output.extent) ?? cgImage
    }
}
