import CoreImage
import CoreTransferable
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum ProfileInput {
    enum Failure: LocalizedError {
        case file, text, size, qr, camera

        var errorDescription: String? {
            switch self {
            case .file: String(localized: "Choose a readable TXT, JSON or CONF file.")
            case .text: String(localized: "Paste one text item with a link or a list of profiles.")
            case .size: String(localized: "The profile data exceeds 512 KiB.")
            case .qr: String(localized: "Choose a clear image with one QR code that contains text.")
            case .camera: String(localized: "Camera unavailable. Check camera access in Settings, choose a photo or file, or paste a link.")
            }
        }
    }

    static func text(_ values: [String]) throws -> Data {
        guard values.count == 1, let value = values.first, !value.isEmpty else { throw Failure.text }
        guard value.utf8.count <= SubscriptionFeed.byteLimit else { throw Failure.size }
        return Data(value.utf8)
    }

    static func readFile(_ url: URL) async throws -> Data {
        try Task.checkCancellation()
        guard url.isFileURL, ["", "localhost"].contains(url.host ?? ""),
              ["txt", "json", "conf"].contains(url.pathExtension.lowercased()) else { throw Failure.file }
        do { return try SharedProfileFile.read(url) }
        catch is CancellationError { throw CancellationError() }
        catch SharedProfileFile.Failure.size { throw Failure.size }
        catch { throw Failure.file }
    }

    static func qrCode(in url: URL) throws -> Data {
        guard url.isFileURL, let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetCount(source) == 1 else { throw Failure.qr }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw Failure.qr
        }
        try Task.checkCancellation()
        let context = CIContext(options: [.useSoftwareRenderer: true])
        guard let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: context,
                                        options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]) else { throw Failure.qr }
        let results = detector.features(in: CIImage(cgImage: image))
        guard results.count == 1, let value = (results.first as? CIQRCodeFeature)?.messageString else {
            throw Failure.qr
        }
        try Task.checkCancellation()
        return try text([value])
    }

    struct Photo: Transferable {
        let data: Data

        static var transferRepresentation: some TransferRepresentation {
            FileRepresentation(importedContentType: .image) { file in
                try Task.checkCancellation()
                return Photo(data: try qrCode(in: file.file))
            }
        }
    }
}
