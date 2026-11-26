import AudioToolbox
import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

@main
enum Integration {
    static func require(_ correct: Bool, _ message: String) throws {
        if !correct { throw AppError(message) }
    }

    static func main() {
        do { try run() }
        catch {
            FileHandle.standardError.write(Data("FAIL: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    private static func run() throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 2 || (arguments.count == 3 && arguments[2] == "--photos-only") else {
            throw AppError("Usage: integration /path/to/test-directory [--photos-only]")
        }
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let manager = Foundation.FileManager.default
        let camera = root.appendingPathComponent("Card/DCIM/101PHOTO", isDirectory: true)
        let exports = root.appendingPathComponent("Exports", isDirectory: true)
        for path in [camera, exports] {
            try manager.createDirectory(at: path, withIntermediateDirectories: true)
        }
        let library = try Library(root: root.appendingPathComponent("Library"))
        let photoURL = camera.appendingPathComponent("360_0001.JPG")
        let fixture = try circles(width: 5792, height: 2896)
        guard let jpeg = CGImageDestinationCreateWithURL(photoURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw AppError("Could not make photo fixture.") }
        CGImageDestinationAddImage(jpeg, fixture, nil)
        try require(CGImageDestinationFinalize(jpeg), "Photo fixture was not saved.")

        let token = Cancellation()
        if let device = MTLCreateSystemDefaultDevice() {
            _ = try device.makeLibrary(source: metalSource, options: nil)
            guard let gpu = MetalStitcher() else { throw AppError("Could not initialize the Metal stitcher.") }
            let input = try PixelFrames.from(fixture)
            let gpuFrame = try PixelFrames.make(FrameSize(width: 640, height: 320))
            let cpuFrame = try PixelFrames.make(FrameSize(width: 640, height: 320))
            let profile = LensProfile.match(.photo, 5792, 2896)
            try gpu.render(input, into: gpuFrame, profile: profile)
            try CPUStitcher().render(input, into: cpuFrame, profile: profile, cancellation: token)
            let difference = try abs(centerColor(PixelFrames.image(gpuFrame)).z - centerColor(PixelFrames.image(cpuFrame)).z)
            try require(difference < 3, "The GPU and CPU reprojected the center differently.")
            print("PASS Metal shader compilation and render on \(device.name)")
        }
        let card = root.appendingPathComponent("Card")
        try require(tryCandidates(card, token).contains(photoURL), "Recursive card scan missed the original.")
        guard let photo = try library.ingest(photoURL, known: [], cancellation: token) else {
            throw AppError("Photo was not imported.")
        }
        try require(photo.layout == .dual && photo.width == 5792, "The source JPEG was classified incorrectly.")
        let singlePhotoURL = camera.appendingPathComponent("SAM_0001.JPG")
        try manager.copyItem(at: photoURL, to: singlePhotoURL)
        guard let singlePhoto = try library.ingest(singlePhotoURL, known: [], cancellation: token) else {
            throw AppError("The single-lens photo was not imported.")
        }
        try require(singlePhoto.layout == .single, "The single-lens photo was classified incorrectly.")
        let singlePhotoPreview = try Processing.preview(singlePhoto, library: library, cancellation: token) { _ in }
        try require(singlePhotoPreview == library.url(singlePhoto), "The flat photo preview should use the original.")
        let singlePhotoExport = try Processing.export(singlePhoto, library: library, folder: exports,
                                                      panorama: .original, cancellation: token) { _ in }
        try require(singlePhotoExport.lastPathComponent == singlePhotoURL.lastPathComponent &&
                    Library.digest(singlePhotoExport, cancellation: token) == singlePhoto.id,
                    "Original photo export changed the filename or file bytes.")
        try library.save([photo])
        let reloaded = try library.load()
        try require(reloaded.first?.id == photo.id, "The library index did not reload.")
        let duplicate = try library.ingest(photoURL, known: [photo.id], cancellation: token)
        try require(duplicate == nil, "The library accepted a duplicate.")
        let corrupt = camera.appendingPathComponent("360_corrupt.JPG")
        try Data("damaged file".utf8).write(to: corrupt)
        do {
            _ = try library.ingest(corrupt, known: [photo.id], cancellation: token)
            throw AppError("Broken fixture should fail.")
        } catch let error as AppError { try require(error.message != "Broken fixture should fail.", error.message) }

        let detached = root.appendingPathComponent("Detached Card")
        try manager.moveItem(at: card, to: detached)
        let photoPreview = try Processing.preview(photo, library: library, cancellation: token) { _ in }
        let panorama = try PixelFrames.from(Inspector.image(photoPreview))
        let forward = try CPUStitcher.viewport(panorama, width: 320, height: 180, yaw: 0, pitch: 0, zoom: 0.5)
        let back = try CPUStitcher.viewport(panorama, width: 320, height: 180, yaw: .pi, pitch: 0, zoom: 0.5)
        let frontPixel = try centerColor(forward)
        let backPixel = try centerColor(back)
        try require(frontPixel.z > frontPixel.x * 2, "The forward viewport did not show the first lens.")
        try require(backPixel.x > backPixel.z * 2, "Turning the viewport did not show the second lens.")
        let output = try Processing.export(photo, library: library, folder: exports, cancellation: token) { _ in }
        let jpegBytes = try Data(contentsOf: output)
        try require(jpegBytes.range(of: Data("GPano:ProjectionType".utf8)) != nil, "The export has no GPano XMP.")
        let second = try Processing.export(photo, library: library, folder: exports, cancellation: token) { _ in }
        try require(second.lastPathComponent == "360_0001-360-2.jpg", "A matching output name was not handled.")
        let tagged = try Inspector.read(output, id: "jpeg", originalName: output.lastPathComponent, kind: .photo)
        try require(tagged.layout == .sphere && tagged.height == 2896, "JPEG export dimensions or projection were wrong.")
        guard let spherePhoto = try library.ingest(output, known: [], cancellation: token) else {
            throw AppError("The tagged panorama was not imported.")
        }
        let spherePhotoExport = try Processing.export(spherePhoto, library: library, folder: exports,
                                                      cancellation: token) { _ in }
        try require(try Library.digest(spherePhotoExport, cancellation: token) == spherePhoto.id,
                    "The matching spherical JPEG format should copy the original bytes.")
        for format in [PanoramaExport.png, .tiff] {
            let image = try Processing.export(photo, library: library, folder: exports, panorama: format,
                                              cancellation: token) { _ in }
            guard let restored = try library.ingest(image, known: [photo.id], cancellation: token) else {
                throw AppError("The lossless export could not be reimported.")
            }
            try require(restored.layout == .sphere && restored.width == photo.width,
                        "A lossless export lost panorama metadata or size.")
        }
        let wide = try Processing.export(photo, library: library, folder: exports, panorama: .wide(yaw: .pi),
                                         cancellation: token) { _ in }
        let wideImage = try Inspector.image(wide)
        try require(wideImage.width == 2896 && wideImage.height == 965, "The wide panorama has the wrong size.")
        let view = try Processing.export(photo, library: library, folder: exports,
                                         panorama: .currentView(ViewPose(yaw: .pi, aspect: 2)),
                                         cancellation: token) { _ in }
        let viewImage = try Inspector.image(view)
        let viewColor = try centerColor(viewImage)
        try require(viewImage.width == 4096 && viewImage.height == 2048 && viewColor.x > viewColor.z * 2,
                    "The current-view export did not use its framing.")
        let deleted = try library.setDeleted([photo.id], in: [photo], at: Date())
        let storedDeleted = try library.load()
        try require(deleted.first?.deletedAt != nil && storedDeleted.first?.deletedAt != nil &&
                    manager.fileExists(atPath: library.url(photo).path), "Recently Deleted did not retain the original.")
        let restored = try library.setDeleted([photo.id], in: deleted, at: nil)
        try require(restored.first?.deletedAt == nil, "The photo could not be restored.")
        print("PASS PNG/TIFF panorama round-trip, 180° and framed exports, and recoverable library removal")
        let stop = Cancellation()
        stop.cancel()
        do {
            _ = try Processing.export(photo, library: library, folder: exports, cancellation: stop) { _ in }
            throw AppError("A cancelled operation returned a file.")
        } catch is CancellationError {}
        try manager.moveItem(at: detached, to: card)
        print("PASS JPEG import, offline copy, deduplication, interactive projection, GPano export, collision, cancellation")
        if arguments.count == 3 { return }

        let videoURL = camera.appendingPathComponent("360_0002.MP4")
        try makeClip(videoURL)
        guard let clip = try library.ingest(videoURL, known: [photo.id], cancellation: token) else {
            throw AppError("Video was not imported.")
        }
        try require(clip.layout == .dual && clip.width == 4096, "The source MP4 was classified incorrectly.")
        let singleVideoURL = camera.appendingPathComponent("SAM_0002.MP4")
        try manager.copyItem(at: videoURL, to: singleVideoURL)
        guard let singleVideo = try library.ingest(singleVideoURL, known: [], cancellation: token) else {
            throw AppError("The single-lens video was not imported.")
        }
        try require(singleVideo.layout == .single, "The single-lens video was classified incorrectly.")
        let singleVideoPreview = try Processing.preview(singleVideo, library: library, cancellation: token) { _ in }
        try require(singleVideoPreview == library.url(singleVideo), "Flat video preview should play the original.")
        let singleVideoExport = try Processing.export(singleVideo, library: library, folder: exports,
                                                      panorama: .original, cancellation: token) { _ in }
        try require(singleVideoExport.lastPathComponent == singleVideoURL.lastPathComponent &&
                    Library.digest(singleVideoExport, cancellation: token) == singleVideo.id,
                    "Original 4K video export changed the filename or file bytes.")
        let start = Date()
        let videoPreview = try Processing.preview(clip, library: library, cancellation: token) { _ in }
        let proxy = AVURLAsset(url: videoPreview)
        try require(proxy.tracks(withMediaType: .video).first?.naturalSize.width == 1280, "The video proxy has the wrong resolution.")
        let videoOutput = try Processing.export(clip, library: library, folder: exports, cancellation: token) { _ in }
        guard let sphereVideo = try library.ingest(videoOutput, known: [], cancellation: token) else {
            throw AppError("The tagged video panorama was not imported.")
        }
        let sphereVideoExport = try Processing.export(sphereVideo, library: library, folder: exports,
                                                      cancellation: token) { _ in }
        try require(try Library.digest(sphereVideoExport, cancellation: token) == sphereVideo.id,
                    "The matching spherical MP4 format should copy the original bytes.")
        let asset = AVURLAsset(url: videoOutput)
        let spherical = try SphericalMP4.isEquirectangular(videoOutput)
        let bytes = try Data(contentsOf: videoOutput)
        try require(spherical && bytes.range(of: Data("sv3d".utf8)) != nil &&
                    bytes.range(of: Data("equi".utf8)) != nil, "The exported video is missing spherical metadata.")
        guard let videoTrack = asset.tracks(withMediaType: .video).first,
              let audio = asset.tracks(withMediaType: .audio).first,
              let inputAudio = AVURLAsset(url: videoURL).tracks(withMediaType: .audio).first else {
            throw AppError("The export did not retain both media tracks.")
        }
        let reader = try AVAssetReader(asset: asset)
        let frames = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        reader.add(frames)
        try require(reader.startReading(), "The tagged MP4 did not reopen.")
        var timestamps: [Double] = []
        while let sample = frames.copyNextSampleBuffer() {
            if sample.imageBuffer != nil { timestamps.append(sample.presentationTimeStamp.seconds) }
        }
        timestamps.sort()
        try require(timestamps.count == 24, "Expected 24 decoded frames, got \(timestamps.count). \(reader.error?.localizedDescription ?? "")")
        for (index, time) in timestamps.enumerated() {
            try require(abs(time - Double(index) / 24) < 0.001, "Frame \(index) was displayed at \(time) seconds.")
        }
        try require(abs(audio.timeRange.start.seconds - inputAudio.timeRange.start.seconds) < 0.045 &&
                    abs(audio.timeRange.duration.seconds - inputAudio.timeRange.duration.seconds) < 0.045,
                    "The export changed the AAC timing.")
        _ = try AVAssetImageGenerator(asset: asset).copyCGImage(at: .zero, actualTime: nil)
        try require(videoTrack.naturalSize == CGSize(width: 4096, height: 2048), "Video output is not 4K 2:1.")
        print(String(format: "PASS 4K HEVC + AAC import, H.264 preview/export, timestamps, and Spherical Video V2 (%.2fs total)",
                     Date().timeIntervalSince(start)))

        let highRateURL = camera.appendingPathComponent("360_0003.MP4")
        try makeClip(highRateURL, width: 1440, framesPerSecond: 120)
        guard var highRate = try library.ingest(highRateURL, known: [], cancellation: token) else {
            throw AppError("The 1440 × 720 clip was not imported.")
        }
        try require(highRate.layout == .dual, "The 1440 × 720 clip was not recognized as dual fisheye.")
        highRate.layout = .unknown
        try library.save([photo, clip, highRate])
        let updated = try library.refreshVideoLayouts(library.load(), cancellation: token)
        try require(updated.last?.layout == .dual && updated.last?.id == highRate.id,
                    "The existing 1440 × 720 library entry was not upgraded.")
        let persisted = try library.load()
        try require(persisted.last?.layout == .dual, "The corrected layout was not saved.")
        let highRatePreview = try Processing.preview(persisted[2], library: library, cancellation: token) { _ in }
        let previewTrack = AVURLAsset(url: highRatePreview).tracks(withMediaType: .video).first
        try require(previewTrack?.nominalFrameRate == 120, "The high-frame-rate preview lost frame timing.")
        let highRateExport = try Processing.export(persisted[2], library: library, folder: exports, cancellation: token) { _ in }
        let exported = AVURLAsset(url: highRateExport)
        let exportTrack = exported.tracks(withMediaType: .video).first
        try require(exportTrack?.naturalSize == CGSize(width: 1440, height: 720) &&
                    exportTrack?.nominalFrameRate == 120 && exported.tracks(withMediaType: .audio).count == 1,
                    "The high-frame-rate export lost its dimensions, timing, or audio.")
        print("PASS 1440 × 720 at 120 fps import, existing library upgrade, preview, and export")
    }

    private static func tryCandidates(_ directory: URL, _ token: Cancellation) -> [URL] {
        (try? Library.candidates([directory], cancellation: token)) ?? []
    }

    private static func circles(width: Int, height: Int) throws -> CGImage {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: PixelFrames.colorSpace, bitmapInfo: PixelFrames.bitmap) else {
            throw AppError("Could not make a synthetic dual-lens frame.")
        }
        let h = CGFloat(height)
        let left = CGRect(x: h * 0.005, y: h * 0.005, width: h * 0.99, height: h * 0.99)
        let right = left.offsetBy(dx: h, dy: 0)
        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for (disk, red) in [(left, true), (right, false)] {
            context.saveGState()
            context.addEllipse(in: disk)
            context.clip()
            context.setFillColor(red: red ? 0.86 : 0.14, green: 0.52, blue: red ? 0.14 : 0.86, alpha: 1)
            context.fill(disk)
            context.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 0.5)
            context.setLineWidth(h * 0.006)
            for fraction in [0.23, 0.38, 0.62, 0.77] {
                let x = disk.minX + h * fraction
                let y = h * fraction
                context.move(to: CGPoint(x: x, y: 0))
                context.addLine(to: CGPoint(x: x, y: h))
                context.move(to: CGPoint(x: disk.minX, y: y))
                context.addLine(to: CGPoint(x: disk.maxX, y: y))
            }
            context.strokePath()
            context.restoreGState()
        }
        guard let image = context.makeImage() else { throw AppError("Synthetic frame could not be rendered.") }
        return image
    }

    private static func centerColor(_ image: CGImage) throws -> SIMD4<Float> {
        let frame = try PixelFrames.from(image)
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        guard let pixels = CVPixelBufferGetBaseAddress(frame)?.assumingMemoryBound(to: SIMD4<UInt8>.self) else {
            throw AppError("Unable to inspect rendered pixels.")
        }
        return SIMD4<Float>(pixels[image.height / 2 * CVPixelBufferGetBytesPerRow(frame) / 4 + image.width / 2])
    }

    private static func makeClip(_ url: URL, width: Int = 4096, framesPerSecond: Int = 24) throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: width / 2,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 8_000_000]
        ])
        let bridge = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 96_000
        ])
        try require(writer.canAdd(video) && writer.canAdd(audio), "The fixture writer could not configure video and audio.")
        writer.add(video)
        writer.add(audio)
        guard writer.startWriting() else { throw writer.error ?? AppError("The fixture writer did not start.") }
        writer.startSession(atSourceTime: .zero)
        let source = try PixelFrames.from(circles(width: width, height: width / 2))
        for index in 0..<framesPerSecond {
            let deadline = Date().addingTimeInterval(10)
            while !video.isReadyForMoreMediaData || !audio.isReadyForMoreMediaData {
                if Date() > deadline || writer.status == .failed { throw writer.error ?? AppError("Fixture encoder stalled.") }
                Thread.sleep(forTimeInterval: 0.01)
            }
            guard bridge.append(source, withPresentationTime: CMTime(value: Int64(index), timescale: Int32(framesPerSecond))),
                  try audio.append(makeAudioSample(index: index, framesPerSecond: framesPerSecond)) else {
                throw writer.error ?? AppError("The fixture frame could not be written.")
            }
        }
        writer.endSession(atSourceTime: CMTime(value: 1, timescale: 1))
        video.markAsFinished()
        audio.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        guard done.wait(timeout: .now() + 20) == .success, writer.status == .completed else {
            throw writer.error ?? AppError("The fixture MP4 could not be finalized.")
        }
    }

    private static func makeAudioSample(index: Int, framesPerSecond: Int) throws -> CMSampleBuffer {
        let count = 48_000 / framesPerSecond
        let samples = (0..<count).map { n -> Int16 in
            let t = Double(index * count + n) / 48_000
            return Int16(sin(t * 440 * 2 * .pi) * 1700)
        }
        var format = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, mBytesPerPacket: 2,
            mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var description: CMAudioFormatDescription?
        let created = CMAudioFormatDescriptionCreate(allocator: nil, asbd: &format, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &description)
        guard created == noErr, let description else { throw AppError("Audio fixture format is invalid.") }
        var storage: CMBlockBuffer?
        let bytes = count * 2
        try require(CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: bytes,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &storage) == noErr, "Audio buffer allocation failed.")
        guard let storage else { throw AppError("Audio fixture buffer is missing.") }
        try require(samples.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: storage,
            offsetIntoDestination: 0, dataLength: bytes) } == noErr, "Audio fixture copy failed.")
        var sample: CMSampleBuffer?
        let result = CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: storage,
            formatDescription: description, sampleCount: count, presentationTimeStamp: CMTime(value: Int64(index * count), timescale: 48_000),
            packetDescriptions: nil, sampleBufferOut: &sample)
        guard result == noErr, let sample else { throw AppError("Audio fixture could not be created.") }
        return sample
    }
}
