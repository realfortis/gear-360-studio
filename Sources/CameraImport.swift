import Foundation.NSFileHandle
import Foundation.NSFileManager
import Foundation
import GearUSB

struct CameraFile: Identifiable, Hashable {
    let id: UInt32
    let name: String
    let size: UInt64
}

struct CameraData {
    let bytes: Data
    private var offset = 0

    init(_ bytes: Data) { self.bytes = bytes }

    mutating func take(_ count: Int) throws -> Data {
        guard count >= 0, count <= bytes.count - offset else {
            throw AppError("The camera sent an incomplete response.")
        }
        defer { offset += count }
        return bytes.subdata(in: offset..<(offset + count))
    }

    mutating func number<T: FixedWidthInteger>(_ type: T.Type = T.self) throws -> T {
        try take(MemoryLayout<T>.size).withUnsafeBytes { $0.loadUnaligned(as: T.self).littleEndian }
    }

    mutating func string() throws -> String {
        let count = Int(try number(UInt8.self))
        guard count > 0 else { return "" }
        let encoded = try take(count * 2)
        guard encoded.suffix(2).allSatisfy({ $0 == 0 }),
              let value = String(data: encoded.dropLast(2), encoding: .utf16LittleEndian) else {
            throw AppError("The camera sent an invalid filename or device name.")
        }
        return value
    }

    mutating func array<T: FixedWidthInteger>(_ type: T.Type) throws -> [T] {
        let count = Int(try number(UInt32.self))
        guard count <= (bytes.count - offset) / MemoryLayout<T>.size else {
            throw AppError("The camera sent an invalid object list.")
        }
        return try (0..<count).map { _ in try number(T.self) }
    }

    static func encode<T: FixedWidthInteger>(_ number: T) -> Data {
        var value = number.littleEndian
        return withUnsafeBytes(of: &value) { Data($0) }
    }
}

final class CameraConnection {
    private var handle: OpaquePointer?
    private let packetSize: Int
    private let namedCamera: Bool
    private let cancellation: Cancellation
    private var transaction: UInt32 = 0
    private var sessionOpen = false
    private var synchronized = true

    init(cancellation: Cancellation) throws {
        try cancellation.check()
        var status: Int32 = 0
        var namedCamera: Int32 = 0
        guard let handle = GearUSBOpen(&status, &namedCamera) else {
            switch status {
            case Int32(GearUSBSystemInUse):
                throw AppError("macOS’s Image Capture service is holding the Gear 360’s USB connection. If Photos or Image Capture is open, quit it, then reconnect the camera and scan again.")
            case Int32(GearUSBInUse):
                throw AppError("The Gear 360’s USB interface is already claimed. Close any photo or file-transfer app using the camera, then reconnect and scan again.")
            case Int32(GearUSBUnavailable):
                throw AppError("macOS could not open the camera’s USB interface. Disconnect and reconnect the cable.")
            default:
                throw AppError("No Gear 360 detected. Turn it on with the microSD card inside, then reconnect using a USB data cable.")
            }
        }
        self.handle = handle
        self.packetSize = Int(GearUSBPacketSize(handle))
        self.namedCamera = namedCamera != 0
        self.cancellation = cancellation
    }

    deinit { close() }

    func close() {
        guard let handle else { return }
        if sessionOpen && synchronized {
            _ = try? request(0x1003, wantsData: false, checkCancellation: false) // CloseSession
        }
        sessionOpen = false
        self.handle = nil
        GearUSBClose(handle)
    }

    func open() throws {
        var info = CameraData(try request(0x1001, transactionID: 0)) // GetDeviceInfo
        _ = try info.take(8)
        _ = try info.string()
        _ = try info.take(2)
        for _ in 0..<5 { _ = try info.array(UInt16.self) }
        _ = try info.string() // Manufacturer
        let model = try info.string()
        guard namedCamera || model.localizedCaseInsensitiveContains("Gear 360") ||
              model.localizedCaseInsensitiveContains("SM-R210") else {
            throw AppError("The connected USB device did not identify itself as a Gear 360.")
        }
        _ = try request(0x1002, parameters: [1], transactionID: 0, wantsData: false) // OpenSession
        sessionOpen = true
        transaction = 1
    }

    func files() throws -> [CameraFile] {
        var storage = CameraData(try request(0x1004)) // GetStorageIDs
        let ids = try storage.array(UInt32.self)
        var files: [CameraFile] = []
        for id in ids {
            var objects = CameraData(try request(0x1007, parameters: [id, 0, 0])) // GetObjectHandles
            for handle in try objects.array(UInt32.self) {
                try cancellation.check()
                if let file = try fileInfo(handle) { files.append(file) }
            }
        }
        return files.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func fileInfo(_ id: UInt32) throws -> CameraFile? {
        var info = CameraData(try request(0x1008, parameters: [id])) // GetObjectInfo
        _ = try info.take(4)
        let format = try info.number(UInt16.self)
        _ = try info.take(2)
        let shortSize = try info.number(UInt32.self)
        if format == 0x3001 { return nil } // Folder
        _ = try info.take(40)
        let name = try info.string()
        guard !name.isEmpty, !name.contains("/"), !name.contains("\\"),
              !name.contains("\0"), Library.kind(URL(fileURLWithPath: name)) != nil else { return nil }
        let size: UInt64
        if shortSize == UInt32.max {
            var property = CameraData(try request(0x9803, parameters: [id, 0xDC04])) // ObjectSize
            size = try property.number(UInt64.self)
        } else {
            size = UInt64(shortSize)
        }
        return CameraFile(id: id, name: name, size: size)
    }

    func download(_ file: CameraFile, to url: URL, progress: @escaping (Double) -> Void) throws {
        guard try fileInfo(file.id) == file else { throw AppError("Camera files changed. Scan the camera again.") }
        let manager = Foundation.FileManager.default
        guard manager.createFile(atPath: url.path, contents: nil) else { throw AppError("The download could not be created.") }
        let output = try Foundation.FileHandle(forWritingTo: url)
        defer { try? output.close() }
        var received: UInt64 = 0
        var lastProgress = -1.0
        _ = try request(0x1009, parameters: [file.id], expectedBytes: file.size) { bytes in // GetObject
            try output.write(contentsOf: bytes)
            received += UInt64(bytes.count)
            let fraction = Double(received) / Double(max(1, file.size))
            if fraction - lastProgress >= 0.02 {
                progress(fraction)
                lastProgress = fraction
            }
        }
        guard received == file.size else { throw AppError("The camera download was incomplete.") }
        try output.synchronize()
    }

    private func request(_ operation: UInt16, parameters: [UInt32] = [], transactionID: UInt32? = nil,
                         wantsData: Bool = true, expectedBytes: UInt64? = nil,
                         checkCancellation: Bool = true, sink: ((Data) throws -> Void)? = nil) throws -> Data {
        if checkCancellation { try cancellation.check() }
        guard let handle else { throw transferError() }
        let current = transactionID ?? transaction
        if transactionID == nil { transaction &+= 1 }
        var command = CameraData.encode(UInt32(12 + parameters.count * 4))
        command.append(CameraData.encode(UInt16(1))) // Command container
        command.append(CameraData.encode(operation))
        command.append(CameraData.encode(current))
        for parameter in parameters { command.append(CameraData.encode(parameter)) }

        synchronized = false
        let writeStatus = command.withUnsafeBytes {
            GearUSBWrite(handle, $0.baseAddress, UInt32($0.count))
        }
        guard writeStatus == 0 else { throw transferError(status: writeStatus) }
        var payload = Data()
        var receivedData = false
        while true {
            var packet = try read(packetSize, checkCancellation: checkCancellation)
            if packet.isEmpty { packet = try read(packetSize, checkCancellation: checkCancellation) } // An optional USB zero-length terminator
            var header = CameraData(packet)
            let length = try header.number(UInt32.self)
            let type = try header.number(UInt16.self)
            let code = try header.number(UInt16.self)
            let responseID = try header.number(UInt32.self)
            guard length >= 12, responseID == current else { throw AppError("The camera sent an unexpected USB response.") }

            if type == 3 { // Response container
                guard length <= 32, packet.count == Int(length) else {
                    throw AppError("The camera sent a malformed USB response.")
                }
                synchronized = true
                guard code == 0x2001 else {
                    throw AppError(String(format: "The camera rejected the USB request (0x%04X).", code))
                }
                guard !wantsData || receivedData else { throw AppError("The camera returned no file data.") }
                return payload
            }
            guard type == 2, code == operation, wantsData, !receivedData else {
                throw AppError("The camera sent an unexpected data container.")
            }
            receivedData = true
            let count = length == UInt32.max ? (expectedBytes ?? UInt64(length) - 12) : UInt64(length) - 12
            guard count <= (expectedBytes ?? 8 * 1024 * 1024),
                  expectedBytes == nil || expectedBytes == count else {
                throw AppError("The camera reported a different file size. Scan the camera again.")
            }
            var remaining = count
            var data = Data(packet.dropFirst(12))
            while true {
                guard UInt64(data.count) <= remaining else { throw AppError("The camera sent extra file data.") }
                if let sink { try sink(data) } else { payload.append(data) }
                remaining -= UInt64(data.count)
                if remaining == 0 { break }
                data = try read(Int(min(remaining, 64 * 1024)), checkCancellation: checkCancellation)
                guard !data.isEmpty else { throw AppError("The camera ended a transfer early.") }
            }
        }
    }

    private func read(_ requested: Int, checkCancellation: Bool) throws -> Data {
        if checkCancellation { try cancellation.check() }
        var data = Data(count: requested)
        var length = UInt32(requested)
        let status = data.withUnsafeMutableBytes { GearUSBRead(handle, $0.baseAddress, &length) }
        guard status == 0, length <= requested else { throw transferError(status: status) }
        data.count = Int(length)
        return data
    }

    private func transferError(status: Int32? = nil) -> AppError {
        if let status, [0xe0004051, 0xe00002d6].contains(UInt32(bitPattern: status)) {
            return AppError("The Mac sees the Gear 360, but the camera stopped responding. Unplug it, turn it off and back on, then reconnect and scan again.")
        }
        return AppError("USB transfer stopped. Check that the camera is powered on and reconnect the cable.")
    }
}
