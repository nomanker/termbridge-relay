import AppKit
import Foundation

enum ClipboardImageReader {
    private static let allowedExtensions: Set<String> = ["png", "jpg", "jpeg", "webp", "gif"]
    private static let jpegType = NSPasteboard.PasteboardType("public.jpeg")

    /// Extracts an image from the macOS pasteboard (screenshot PNG/TIFF, copied
    /// JPEG, or copied Finder image file) and writes it to a temporary file.
    static func extractToTempFile() -> URL? {
        let pb = NSPasteboard.general

        // 1. Direct PNG data
        if let pngData = pb.data(forType: .png), !pngData.isEmpty {
            return writeTemp(data: pngData, ext: "png")
        }

        // 2. Direct JPEG data
        if let jpgData = pb.data(forType: jpegType), !jpgData.isEmpty {
            return writeTemp(data: jpgData, ext: "jpg")
        }

        // 3. Finder copied image file URL (e.g. Cmd+C on an image in Finder)
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true
        ]) as? [URL] {
            for url in urls {
                let ext = url.pathExtension.lowercased()
                if allowedExtensions.contains(ext),
                   let data = try? Data(contentsOf: url),
                   !data.isEmpty {
                    return writeTemp(data: data, ext: ext == "jpeg" ? "jpg" : ext)
                }
            }
        }

        // 4. TIFF data (macOS screenshots / Preview / Safari copy image) -> convert to PNG
        if let tiffData = pb.data(forType: .tiff),
           let rep = NSBitmapImageRep(data: tiffData),
           let pngData = rep.representation(using: .png, properties: [:]),
           !pngData.isEmpty {
            return writeTemp(data: pngData, ext: "png")
        }

        return nil
    }

    private static func writeTemp(data: Data, ext: String) -> URL? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tb-clip-\(UUID().uuidString.prefix(8)).\(ext)")
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }
}
