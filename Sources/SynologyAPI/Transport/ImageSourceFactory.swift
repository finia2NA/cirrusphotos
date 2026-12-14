import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Creates ImageIO sources with the file type named by the filename extension.
/// Without the hint, TIFF-based camera RAW files (ARW, NEF, CR2) are sniffed as
/// plain TIFF and report no image.
public enum ImageSourceFactory {
    public static func source(_ data: Data, filename: String?, options: [CFString: Any] = [:]) -> CGImageSource? {
        var options = options
        if let type = typeIdentifier(filename: filename) { options[kCGImageSourceTypeIdentifierHint] = type }
        return CGImageSourceCreateWithData(data as CFData, options.isEmpty ? nil : options as CFDictionary)
    }

    static func typeIdentifier(filename: String?) -> String? {
        guard let filename else { return nil }
        let pathExtension = URL(fileURLWithPath: filename).pathExtension
        guard !pathExtension.isEmpty, let type = UTType(filenameExtension: pathExtension),
              type.conforms(to: .image) else { return nil }
        return type.identifier
    }
}
