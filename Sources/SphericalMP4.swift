import Foundation.NSFileHandle
import Foundation

// The writer emits a regular, unfragmented MP4. Updating the index at EOF keeps
// existing stco/co64 references to the media bytes valid, even for large files.
enum SphericalMP4 {
    private struct Box {
        let offset: Int
        let end: Int
        let payload: Int
        let type: String
        var body: Range<Int> { payload..<end }
    }

    private static let uuidV1 = Data([0xff, 0xcc, 0x82, 0x63, 0xf8, 0x55, 0x4a, 0x93,
                                      0x88, 0x14, 0x58, 0x7a, 0x02, 0x52, 0x1f, 0xdd])

    static func isEquirectangular(_ url: URL) throws -> Bool {
        let file = try Foundation.FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let (movie, _, _) = try readMovie(file)
        let tracks = try children(movie, in: 0..<movie.count).filter { $0.type == "trak" }
        for track in tracks {
            let elements = try children(movie, in: track.body)
            let legacy = elements.filter { $0.type == "uuid" } +
                (try elements.filter { $0.type == "udta" }.flatMap { try children(movie, in: $0.body) })
            for entry in legacy where entry.type == "uuid" && entry.body.count > 16 {
                if movie[entry.payload..<entry.payload + 16].elementsEqual(uuidV1),
                   let xml = String(data: movie[(entry.payload + 16)..<entry.end], encoding: .utf8)?.lowercased(),
                   xml.contains("equirectangular"), xml.contains("spherical") { return true }
            }
            guard let table = try videoDescription(movie, track) else { continue }
            let entries = try children(movie, in: (table.payload + 8)..<table.end)
            for entry in entries where ["avc1", "avc3", "hvc1", "hev1", "mp4v"].contains(entry.type) {
                guard entry.body.count >= 78 else { continue }
                let extras = try children(movie, in: (entry.payload + 78)..<entry.end)
                guard let spherical = extras.first(where: { $0.type == "sv3d" }),
                      let projection = try children(movie, in: spherical.body).first(where: { $0.type == "proj" }),
                      let equi = try children(movie, in: projection.body).first(where: { $0.type == "equi" }),
                      equi.body.count == 20,
                      movie[(equi.payload + 4)..<equi.end].allSatisfy({ $0 == 0 }) else { continue }
                if let stereo = extras.first(where: { $0.type == "st3d" }),
                   stereo.body.count != 5 || movie[stereo.payload + 4] != 0 { continue }
                return true
            }
        }
        return false
    }

    static func tag(_ url: URL) throws {
        let file = try Foundation.FileHandle(forUpdating: url)
        defer { try? file.close() }
        let (movie, box, size) = try readMovie(file)
        let tracks = try children(movie, in: 0..<movie.count)
        var body = Data()
        var tagged = false
        for track in tracks {
            if !tagged, track.type == "trak", let description = try videoDescription(movie, track),
               let entry = try children(movie, in: (description.payload + 8)..<description.end)
                .first(where: { ["avc1", "avc3"].contains($0.type) }) {
                guard entry.body.count >= 78 else { throw AppError("The video sample description is incomplete.") }
                let extensions = try children(movie, in: (entry.payload + 78)..<entry.end)
                var header = Data(movie[entry.payload..<(entry.payload + 78)])
                var remaining = Data()
                for item in extensions where !["st3d", "sv3d"].contains(item.type) {
                    remaining.append(movie[item.offset..<item.end])
                }
                let stereo = atom("st3d", Data(repeating: 0, count: 5))
                let name = atom("svhd", Data(repeating: 0, count: 4) + Data("Gear 360 Studio\0".utf8))
                let pose = atom("prhd", Data(repeating: 0, count: 16))
                let equi = atom("equi", Data(repeating: 0, count: 20))
                header.append(stereo + atom("sv3d", name + atom("proj", pose + equi)) + remaining)
                body.append(try replacing(movie, in: track, entry: entry, with: atom(entry.type, header)))
                tagged = true
            } else {
                body.append(movie[track.offset..<track.end])
            }
        }
        guard tagged else { throw AppError("The MP4 has no compatible H.264 sample entry for 360° metadata.") }
        let updated = atom("moov", body)
        if box.end == size {
            try file.seek(toOffset: UInt64(box.offset))
        } else {
            try file.seek(toOffset: UInt64(box.offset + 4))
            try file.write(contentsOf: Data("free".utf8))
            try file.seekToEnd()
        }
        try file.write(contentsOf: updated)
        try file.truncate(atOffset: try file.offset())
        try file.synchronize()
    }

    private static func videoDescription(_ data: Data, _ track: Box) throws -> Box? {
        var parent = track
        for type in ["mdia", "minf", "stbl", "stsd"] {
            let nodes = try children(data, in: parent.body)
            if type == "minf" {
                guard let handler = nodes.first(where: { $0.type == "hdlr" }), handler.body.count >= 12,
                      String(decoding: data[(handler.payload + 8)..<(handler.payload + 12)], as: UTF8.self) == "vide"
                else { return nil }
            }
            guard let next = nodes.first(where: { $0.type == type }) else { return nil }
            parent = next
        }
        return parent.body.count >= 8 ? parent : nil
    }

    private static func replacing(_ data: Data, in container: Box, entry: Box, with replacement: Data) throws -> Data {
        if container.offset == entry.offset { return replacement }
        let prefix = container.type == "stsd" ? 8 : 0
        var output = Data(data[container.payload..<(container.payload + prefix)])
        for child in try children(data, in: (container.payload + prefix)..<container.end) {
            if child.offset <= entry.offset && child.end >= entry.end {
                output.append(try replacing(data, in: child, entry: entry, with: replacement))
            } else {
                output.append(data[child.offset..<child.end])
            }
        }
        return atom(container.type, output)
    }

    private static func readMovie(_ handle: Foundation.FileHandle) throws -> (Data, Box, Int) {
        let length = Int(try handle.seekToEnd())
        var offset = 0
        while offset < length {
            try handle.seek(toOffset: UInt64(offset))
            let header = try handle.read(upToCount: 16) ?? Data()
            let item = try box(header, at: 0, limit: length - offset)
            let absolute = Box(offset: offset, end: offset + item.end, payload: offset + item.payload, type: item.type)
            if item.type == "moov" {
                // Bound index allocation. Media payloads are never loaded here.
                guard item.body.count <= 128 * 1024 * 1024 else {
                    throw AppError("The MP4 index is too large to process.")
                }
                try handle.seek(toOffset: UInt64(absolute.payload))
                guard let data = try handle.read(upToCount: item.body.count), data.count == item.body.count else {
                    throw AppError("The MP4 index could not be read.")
                }
                return (data, absolute, length)
            }
            offset = absolute.end
        }
        throw AppError("The MP4 index is missing.")
    }

    private static func children(_ data: Data, in range: Range<Int>) throws -> [Box] {
        var result: [Box] = []
        var offset = range.lowerBound
        while offset < range.upperBound {
            let item = try box(data, at: offset, limit: range.upperBound)
            result.append(item)
            offset = item.end
        }
        return result
    }

    private static func box(_ data: Data, at offset: Int, limit: Int) throws -> Box {
        guard offset >= 0, offset + 8 <= min(data.count, limit) else { throw AppError("The MP4 box header is invalid.") }
        let length = number(data, from: offset, count: 4)
        let header = length == 1 ? 16 : 8
        guard offset + header <= min(data.count, limit) else { throw AppError("The MP4 box header is incomplete.") }
        let count: UInt64
        switch length {
        case 0: count = UInt64(limit - offset)
        case 1: count = number(data, from: offset + 8, count: 8)
        default: count = length
        }
        guard count >= header, count <= UInt64(limit - offset) else { throw AppError("The MP4 box size is invalid.") }
        let type = String(decoding: data[(offset + 4)..<(offset + 8)], as: UTF8.self)
        return Box(offset: offset, end: offset + Int(count), payload: offset + header, type: type)
    }

    private static func number(_ data: Data, from offset: Int, count: Int) -> UInt64 {
        data[offset..<(offset + count)].reduce(0) { ($0 << 8) | UInt64($1) }
    }

    private static func atom(_ type: String, _ contents: Data) -> Data {
        var size = UInt32(contents.count + 8).bigEndian
        var result = withUnsafeBytes(of: &size) { Data($0) }
        result.append(contentsOf: type.utf8)
        result.append(contents)
        return result
    }
}
