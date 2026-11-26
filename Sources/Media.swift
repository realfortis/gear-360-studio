import Foundation.NSFileManager
import Foundation.NSFileHandle
import AVFoundation
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum MediaKind: String, Codable { case photo, video }
enum Layout: String, Codable {
    case dual = "Dual fisheye"
    case sphere = "360° panorama"
    case unknown = "Unknown layout"
    case single = "Single lens"
}

struct Media: Identifiable, Codable {
    let id: String
    let name: String
    let kind: MediaKind
    var layout: Layout
    let width: Int
    let height: Int
    let duration: Double?
    let captured: Date?
    var deletedAt: Date? = nil
    var canProcess: Bool { layout == .sphere || layout == .dual }
    var profile: LensProfile? { LensProfile.match(kind, width, height) }
    var needsVideoLayoutCheck: Bool {
        kind == .video && layout == .unknown && width == 1440 && height == 720
    }
    var storedName: String {
        if kind == .video { return id + ".mp4" }
        let ext = URL(fileURLWithPath: name).pathExtension.lowercased()
        return id + (ext == "png" ? ".png" : ["tif", "tiff"].contains(ext) ? ".tif" : ".jpg")
    }
    var previewName: String { id + (kind == .photo ? ".jpg" : ".mp4") }
}

struct AppError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

final class Cancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    func cancel() { lock.withLock { stopped = true } }
    func check() throws {
        if lock.withLock({ stopped }) { throw CancellationError() }
    }
}

struct Library {
    let root: URL
    var originals: URL { root.appendingPathComponent("Originals", isDirectory: true) }
    var previews: URL { root.appendingPathComponent("Previews-v1", isDirectory: true) }
    private var index: URL { root.appendingPathComponent("Library.json") }

    init(root: URL) throws {
        self.root = root
        for directory in [originals, previews] {
            try Foundation.FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let children = try Foundation.FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            for child in children where child.lastPathComponent.hasPrefix(".partial-") {
                try? Foundation.FileManager.default.removeItem(at: child)
            }
        }
    }

    func load() throws -> [Media] {
        guard Foundation.FileManager.default.fileExists(atPath: index.path) else { return [] }
        return try JSONDecoder().decode([Media].self, from: Data(contentsOf: index))
    }

    func save(_ media: [Media]) throws {
        try JSONEncoder().encode(media).write(to: index, options: .atomic)
    }

    func url(_ media: Media) -> URL { originals.appendingPathComponent(media.storedName) }

    func setDeleted(_ ids: Set<String>, in items: [Media], at date: Date?) throws -> [Media] {
        var updated = items
        for index in items.indices where ids.contains(items[index].id) {
            if date == nil && !Foundation.FileManager.default.fileExists(atPath: url(items[index]).path) {
                throw AppError("A library copy is missing. Reimport the original file to restore it.")
            }
            updated[index].deletedAt = date
        }
        try save(updated)
        return updated
    }

    func moveToFinderTrash(_ item: Media) throws {
        guard item.deletedAt != nil else { throw AppError("Move the item to Recently Deleted first.") }
        let manager = Foundation.FileManager.default
        let preview = previews.appendingPathComponent(item.previewName)
        if manager.fileExists(atPath: preview.path) {
            try manager.removeItem(at: preview)
        }
        let original = url(item)
        if manager.fileExists(atPath: original.path) {
            try manager.trashItem(at: original, resultingItemURL: nil)
        }
    }

    func refreshVideoLayouts(_ items: [Media], cancellation: Cancellation) throws -> [Media] {
        var updated = items
        var changed = false
        for index in items.indices where items[index].deletedAt == nil && items[index].needsVideoLayoutCheck {
            try cancellation.check()
            let item = items[index]
            if let inspected = try? Inspector.read(url(item), id: item.id, originalName: item.name, kind: .video),
               inspected.layout != item.layout {
                updated[index] = inspected
                changed = true
            }
        }
        try cancellation.check()
        if changed { try save(updated) }
        return updated
    }

    static func candidates(_ urls: [URL], cancellation: Cancellation) throws -> [URL] {
        let manager = Foundation.FileManager.default
        var candidates: Set<URL> = []
        for url in urls {
            try cancellation.check()
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            if values.isDirectory == true {
                var scanError: Error?
                if let enumerator = manager.enumerator(
                    at: url, includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants],
                    errorHandler: { _, error in scanError = error; return false }
                ) {
                    for case let file as URL in enumerator {
                        try cancellation.check()
                        if kind(file) != nil, try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                            candidates.insert(file.standardizedFileURL)
                        }
                    }
                    if let scanError { throw scanError }
                }
            } else if values.isRegularFile == true, kind(url) != nil {
                candidates.insert(url.standardizedFileURL)
            }
        }
        return candidates.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    static func kind(_ url: URL) -> MediaKind? {
        switch url.pathExtension.lowercased() {
        case "jpg", "jpeg", "png", "tif", "tiff": return .photo
        case "mp4": return .video
        default: return nil
        }
    }

    func ingest(_ source: URL, known: Set<String>, cancellation: Cancellation) throws -> Media? {
        guard let kind = Self.kind(source) else { return nil }
        let manager = Foundation.FileManager.default
        let temp = originals.appendingPathComponent(".partial-\(UUID().uuidString).\(source.pathExtension)")
        defer { try? manager.removeItem(at: temp) }
        let originalSize = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize
        let capacity = try? manager.attributesOfFileSystem(forPath: originals.path)
        if let originalSize, let free = capacity?[.systemFreeSize] as? NSNumber,
           free.int64Value > 0, free.int64Value < Int64(originalSize) {
            throw AppError("The library disk has too little space to copy this file.")
        }
        guard manager.createFile(atPath: temp.path, contents: nil) else {
            throw AppError("The library could not create a file. Check disk space and permissions.")
        }
        let input = try Foundation.FileHandle(forReadingFrom: source)
        let output = try Foundation.FileHandle(forWritingTo: temp)
        defer { try? input.close(); try? output.close() }
        var hasher = SHA256()
        var bytesRead = 0
        while true {
            try cancellation.check()
            guard let chunk = try input.read(upToCount: 1_048_576), !chunk.isEmpty else { break }
            bytesRead += chunk.count
            hasher.update(data: chunk)
            try output.write(contentsOf: chunk)
        }
        try output.synchronize()
        try output.close()
        let id = Self.hex(hasher.finalize())
        let complete = originalSize.map { $0 == bytesRead } ?? true
        guard complete, try Self.digest(temp, cancellation: cancellation) == id else {
            throw AppError("The copy could not be verified. Reconnect the card and retry.")
        }
        if known.contains(id) { return nil }
        let media = try Inspector.read(temp, id: id, originalName: source.lastPathComponent, kind: kind)
        try cancellation.check()
        let destination = url(media)
        if manager.fileExists(atPath: destination.path) {
            if try Self.digest(destination, cancellation: cancellation) == id { return media }
            throw AppError("A damaged copy already exists in the library.")
        }
        try manager.moveItem(at: temp, to: destination)
        return media
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func digest(_ url: URL, cancellation: Cancellation) throws -> String {
        let handle = try Foundation.FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            try cancellation.check()
            guard let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hex(hasher.finalize())
    }
}

enum Inspector {
    static func image(_ url: URL) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw AppError("The image could not be decoded.")
        }
        return image
    }

    static func read(_ url: URL, id: String, originalName: String, kind: MediaKind) throws -> Media {
        let isSingle = originalName.lowercased().hasPrefix("sam_")
        var date: Date?
        let width: Int
        let height: Int
        let duration: Double?
        let tagged: Bool
        let looksDual: Bool
        if kind == .photo {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let w = properties[kCGImagePropertyPixelWidth] as? Int,
                  let h = properties[kCGImagePropertyPixelHeight] as? Int,
                  let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 320
                  ] as CFDictionary) else {
                throw AppError("The image could not be decoded.")
            }
            width = w
            height = h
            duration = nil
            date = (properties[kCGImagePropertyExifDictionary] as? [CFString: Any])
                .flatMap { $0[kCGImagePropertyExifDateTimeOriginal] as? String }
                .flatMap { parseEXIFDate($0) }
            let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil)
            tagged = metadata.flatMap {
                CGImageMetadataCopyStringValueWithPath($0, nil, "GPano:ProjectionType" as CFString) as String?
            }?.lowercased() == "equirectangular"
            looksDual = looksLikeTwoCircles(thumb)
        } else {
            let asset = AVURLAsset(url: url)
            guard let track = asset.tracks(withMediaType: .video).first else {
                throw AppError("The MP4 has no readable video track.")
            }
            width = Int(track.naturalSize.width.rounded())
            height = Int(track.naturalSize.height.rounded())
            let seconds = asset.duration.seconds
            guard seconds.isFinite, seconds > 0, width > 0, height > 0 else {
                throw AppError("The MP4 has an invalid duration or frame size.")
            }
            duration = seconds
            date = asset.creationDate?.dateValue
            tagged = (try? SphericalMP4.isEquirectangular(url)) == true
            if tagged || isSingle || LensProfile.match(kind, width, height) == nil {
                looksDual = false
            } else {
                let generator = AVAssetImageGenerator(asset: asset)
                generator.maximumSize = CGSize(width: 320, height: 160)
                // The first frame can be blank or dark, particularly at a high capture rate.
                looksDual = [0, min(0.5, seconds / 2), seconds / 2].contains { time in
                    let target = CMTime(seconds: time, preferredTimescale: 600)
                    guard let frame = try? generator.copyCGImage(at: target, actualTime: nil) else { return false }
                    return looksLikeTwoCircles(frame)
                }
            }
        }
        let layout: Layout
        if tagged && width == height * 2 { layout = .sphere }
        else if isSingle { layout = .single }
        else if LensProfile.match(kind, width, height) != nil && looksDual { layout = .dual }
        else { layout = .unknown }
        return Media(id: id, name: originalName, kind: kind, layout: layout, width: width, height: height,
                     duration: duration, captured: date)
    }

    private static func parseEXIFDate(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter.date(from: text)
    }

    private static func looksLikeTwoCircles(_ image: CGImage) -> Bool {
        let width = 96
        let height = 48
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return false }
        return [0, 48].allSatisfy { offset in
            let corners = [(3, 3), (44, 3), (3, 44), (44, 44)]
            let dark = corners.filter { pixels[$0.1 * width + $0.0 + offset] < 30 }.count
            var average = 0
            for y in stride(from: 12, to: 37, by: 4) {
                for x in stride(from: 12, to: 37, by: 4) {
                    average += Int(pixels[y * width + x + offset])
                }
            }
            return dark >= 3 && average / 49 > 36
        }
    }
}
