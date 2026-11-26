import Foundation.NSFileManager
import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum PanoramaExport {
    case original, jpeg, png, tiff
    case wide(yaw: Float)
    case currentView(ViewPose)

    var type: UTType {
        switch self {
        case .png: return .png
        case .tiff: return .tiff
        default: return .jpeg
        }
    }

    var isSpherical: Bool {
        switch self {
        case .original, .wide, .currentView: return false
        default: return true
        }
    }

    var nameSuffix: String {
        switch self {
        case .wide: return "180"
        case .currentView: return "view"
        default: return "360"
        }
    }

    var fileExtension: String {
        switch self {
        case .png: return "png"
        case .tiff: return "tiff"
        default: return "jpg"
        }
    }
}

enum Processing {
    static func preview(_ media: Media, library: Library, cancellation: Cancellation,
                        progress: (Double) -> Void) throws -> URL {
        let original = library.url(media)
        if media.layout != .dual { return original }
        let result = library.previews.appendingPathComponent(media.previewName)
        if Foundation.FileManager.default.fileExists(atPath: result.path) { return result }
        let preview = FrameSize(width: min(1280, media.width), height: min(1280, media.width) / 2)
        try process(media, from: original, to: result, size: preview, isPreview: true,
                    cancellation: cancellation, progress: progress)
        return result
    }

    static func export(_ media: Media, library: Library, folder: URL, panorama: PanoramaExport = .jpeg,
                       cancellation: Cancellation,
                       progress: (Double) -> Void) throws -> URL {
        let name = URL(fileURLWithPath: media.name)
        let stem = name.deletingPathExtension().lastPathComponent
        let source = library.url(media)
        let format = media.kind == .photo ? panorama : .jpeg
        let preserve = if case .original = panorama {
            true
        } else {
            media.layout == .sphere && panorama.isSpherical &&
                (media.kind == .video || UTType(filenameExtension: name.pathExtension)?.conforms(to: format.type) == true)
        }
        let suffix = preserve ? name.pathExtension : media.kind == .photo ? format.fileExtension : "mp4"
        let outputName = preserve ? stem : "\(stem)-\(format.nameSuffix)"
        var result = folder.appendingPathComponent("\(outputName).\(suffix)")
        var iteration = 2
        while Foundation.FileManager.default.fileExists(atPath: result.path) {
            result = folder.appendingPathComponent("\(outputName)-\(iteration).\(suffix)")
            iteration += 1
        }
        if preserve {
            let manager = Foundation.FileManager.default
            let partial = folder.appendingPathComponent(".partial-\(UUID().uuidString)")
            defer { try? manager.removeItem(at: partial) }
            try cancellation.check()
            try manager.copyItem(at: source, to: partial)
            guard try Library.digest(partial, cancellation: cancellation) == media.id else {
                throw AppError("The original copy could not be verified.")
            }
            try cancellation.check()
            try manager.moveItem(at: partial, to: result)
            progress(1)
            return result
        }
        let size = FrameSize(width: media.width, height: media.width / 2)
        try process(media, from: source, to: result, size: size, isPreview: false, panorama: format,
                    cancellation: cancellation, progress: progress)
        return result
    }

    private static func process(_ media: Media, from source: URL, to result: URL, size: FrameSize, isPreview: Bool,
                                panorama: PanoramaExport = .jpeg, cancellation: Cancellation, progress: (Double) -> Void) throws {
        guard media.canProcess else { throw AppError("This media does not have a supported 360° layout.") }
        let profile = media.layout == .dual ? media.profile : nil
        if media.layout == .dual && profile == nil { throw AppError("This frame size has no stitch profile.") }
        let manager = Foundation.FileManager.default
        let folder = result.deletingLastPathComponent()
        let path = folder.appendingPathComponent(".partial-\(UUID().uuidString).\(result.pathExtension)")
        defer { try? manager.removeItem(at: path) }
        try cancellation.check()
        var expectedSize = size
        switch media.kind {
        case .photo:
            let input = try PixelFrames.from(Inspector.image(source))
            let output = try PixelFrames.make(size)
            try Stitcher().render(input, into: output, profile: profile, cancellation: cancellation)
            let image: CGImage
            switch panorama {
            case .wide(let yaw):
                let width = size.width / 2
                expectedSize = FrameSize(width: width, height: max(1, width / 3))
                image = try CPUStitcher.viewport(output, width: width, height: expectedSize.height,
                                                yaw: yaw, pitch: 0, zoom: 1, cylindrical: true,
                                                cancellation: cancellation)
            case .currentView(let pose):
                let aspect = max(0.25, min(8, pose.aspect))
                let longEdge = min(size.width, 4096)
                let width = aspect >= 1 ? longEdge : max(1, Int(Float(longEdge) * aspect))
                let height = aspect >= 1 ? max(1, Int(Float(longEdge) / aspect)) : longEdge
                expectedSize = FrameSize(width: width, height: height)
                image = try CPUStitcher.viewport(output, width: width, height: height,
                                                yaw: pose.yaw, pitch: pose.pitch, zoom: pose.zoom,
                                                cancellation: cancellation)
            default:
                image = try PixelFrames.image(output)
            }
            progress(0.8)
            try writeImage(image, to: path, captured: media.captured, panorama: panorama)
        case .video:
            try writeVideo(from: source, to: path, size: size, profile: profile, bitRate: isPreview ? 2_500_000 : nil,
                           captured: media.captured, cancellation: cancellation, progress: progress)
            if !isPreview {
                try cancellation.check()
                try SphericalMP4.tag(path)
            }
        }
        try cancellation.check()
        if !isPreview {
            let check = try Inspector.read(path, id: media.id, originalName: result.lastPathComponent, kind: media.kind)
            guard (check.layout == .sphere) == panorama.isSpherical,
                  check.width == expectedSize.width, check.height == expectedSize.height else {
                throw AppError("The export did not pass the 360° metadata or dimensions check.")
            }
            if let expected = media.duration, let actual = check.duration, abs(actual - expected) > 0.15 {
                throw AppError("The exported video duration differs from the original.")
            }
        }
        try cancellation.check()
        try manager.moveItem(at: path, to: result)
        progress(1)
    }

    static func writeImage(_ image: CGImage, to url: URL, captured: Date?, panorama: PanoramaExport) throws {
        guard let output = CGImageDestinationCreateWithURL(url as CFURL, panorama.type.identifier as CFString, 1, nil) else {
            throw AppError("The image export could not be created.")
        }
        let metadata = CGImageMetadataCreateMutable()
        if panorama.isSpherical { try addSphereMetadata(metadata, width: image.width, height: image.height) }
        if let captured {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
            CGImageMetadataSetValueMatchingImageProperty(metadata, kCGImagePropertyExifDictionary,
                                                        kCGImagePropertyExifDateTimeOriginal,
                                                        formatter.string(from: captured) as CFString)
        }
        let options = panorama.type == .jpeg ? [kCGImageDestinationLossyCompressionQuality: 1.0] as CFDictionary : nil
        CGImageDestinationAddImageAndMetadata(output, image, metadata, options)
        guard CGImageDestinationFinalize(output) else { throw AppError("The image export could not be saved.") }
    }

    private static func addSphereMetadata(_ metadata: CGMutableImageMetadata, width: Int, height: Int) throws {
        let namespace = "http://ns.google.com/photos/1.0/panorama/" as CFString
        guard CGImageMetadataRegisterNamespaceForPrefix(metadata, namespace, "GPano" as CFString, nil) else {
            throw AppError("The panorama metadata namespace could not be registered.")
        }
        let values = [
            "ProjectionType": "equirectangular",
            "UsePanoramaViewer": "True",
            "FullPanoWidthPixels": String(width),
            "FullPanoHeightPixels": String(height),
            "CroppedAreaImageWidthPixels": String(width),
            "CroppedAreaImageHeightPixels": String(height),
            "CroppedAreaLeftPixels": "0",
            "CroppedAreaTopPixels": "0"
        ]
        for (key, value) in values {
            guard CGImageMetadataSetValueWithPath(metadata, nil, "GPano:\(key)" as CFString, value as CFString) else {
                throw AppError("The JPEG panorama metadata could not be written.")
            }
        }
    }

    static func writeVideo(from source: URL, to target: URL, size: FrameSize, profile: LensProfile?, bitRate: Int?,
                           captured: Date?, cancellation: Cancellation, progress: (Double) -> Void) throws {
        let asset = AVURLAsset(url: source)
        let duration = asset.duration
        guard let track = asset.tracks(withMediaType: .video).first else {
            throw AppError("The original MP4 has no video track.")
        }
        let reader = try AVAssetReader(asset: asset)
        var inputAttributes = PixelFrames.compatibility
        inputAttributes[kCVPixelBufferPixelFormatTypeKey as String] = kCVPixelFormatType_32BGRA
        let video = AVAssetReaderTrackOutput(track: track, outputSettings: inputAttributes)
        video.alwaysCopiesSampleData = false
        guard reader.canAdd(video) else { throw AppError("The original video codec could not be decoded.") }
        reader.add(video)

        let writer = try AVAssetWriter(outputURL: target, fileType: .mp4)
        writer.movieTimeScale = duration.timescale
        let frameRate = max(24, Double(track.nominalFrameRate))
        let sourceRate = Double(track.estimatedDataRate)
        let targetRate = bitRate ?? Int(max(8_000_000, sourceRate, Double(size.width * size.height) * frameRate * 0.24))
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: targetRate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ],
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        ]
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else {
            throw AppError("This Mac cannot encode H.264 at \(size.width) × \(size.height).")
        }
        let targetVideo = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        targetVideo.mediaTimeScale = track.naturalTimeScale
        var targetAttributes = inputAttributes
        targetAttributes[kCVPixelBufferWidthKey as String] = size.width
        targetAttributes[kCVPixelBufferHeightKey as String] = size.height
        let adapter = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: targetVideo,
                                                           sourcePixelBufferAttributes: targetAttributes)
        guard writer.canAdd(targetVideo) else { throw AppError("The MP4 video writer could not be configured.") }
        writer.add(targetVideo)

        var audio: AVAssetReaderTrackOutput?
        var targetAudio: AVAssetWriterInput?
        let sourceAudio = asset.tracks(withMediaType: .audio).first
        if let track = sourceAudio {
            guard let format = track.formatDescriptions.first else { throw AppError("The clip's audio format is missing.") }
            let hint = format as! CMFormatDescription
            guard CMFormatDescriptionGetMediaSubType(hint) == kAudioFormatMPEG4AAC else {
                throw AppError("This video has an unsupported audio codec. Gear 360 video uses AAC.")
            }

            let input: AVAssetReaderTrackOutput
            let output: AVAssetWriterInput
            if track.timeRange.end > duration,
               let audioFormat = CMAudioFormatDescriptionGetStreamBasicDescription(hint)?.pointee {
                // Some originals include implicit AAC priming in the declared track duration.
                // Use the reader's decoded timeline so the writer does not trim those samples twice.
                input = AVAssetReaderTrackOutput(track: track, outputSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false
                ])
                output = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: audioFormat.mSampleRate,
                    AVNumberOfChannelsKey: Int(audioFormat.mChannelsPerFrame)
                ])
            } else {
                input = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
                output = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: hint)
            }
            input.alwaysCopiesSampleData = false
            guard reader.canAdd(input), writer.canAdd(output) else {
                throw AppError("The original AAC audio track could not be copied.")
            }
            reader.add(input)
            writer.add(output)
            audio = input
            targetAudio = output
        }
        if let captured {
            let date = AVMutableMetadataItem()
            date.identifier = .commonIdentifierCreationDate
            date.value = ISO8601DateFormatter().string(from: captured) as NSString
            writer.metadata = [date]
        }
        defer {
            if reader.status == .reading { reader.cancelReading() }
            if writer.status == .writing { writer.cancelWriting() }
        }
        guard writer.startWriting(), reader.startReading() else {
            throw writer.error ?? reader.error ?? AppError("Video processing could not start.")
        }

        var videoSample = video.copyNextSampleBuffer()
        var audioSample = audio?.copyNextSampleBuffer()
        guard let firstFrame = videoSample else { throw reader.error ?? AppError("The clip contains no decodable video frames.") }
        let firstAudio = audioSample?.presentationTimeStamp ?? .zero
        let origin = min(.zero, firstFrame.presentationTimeStamp, firstAudio)
        writer.startSession(atSourceTime: origin)
        let stitcher = Stitcher()
        var lastProgress = -1.0
        var videoFinished = false
        var audioFinished = targetAudio == nil
        var lastAdvance = Date()
        while !videoFinished || !audioFinished {
            try cancellation.check()
            if writer.status != .writing || reader.status == .failed {
                throw writer.error ?? reader.error ?? AppError("The video stream ended unexpectedly.")
            }
            if !videoFinished, videoSample == nil {
                targetVideo.markAsFinished()
                videoFinished = true
            }
            if !audioFinished, audioSample == nil {
                targetAudio?.markAsFinished()
                audioFinished = true
            }
            let canWriteVideo = videoSample != nil && targetVideo.isReadyForMoreMediaData
            let canWriteAudio = audioSample != nil && targetAudio?.isReadyForMoreMediaData == true
            let videoIsEarlier = (videoSample?.presentationTimeStamp ?? .positiveInfinity) <=
                (audioSample?.presentationTimeStamp ?? .positiveInfinity)
            if canWriteVideo && (!canWriteAudio || videoIsEarlier), let sample = videoSample {
                let time = sample.presentationTimeStamp
                try autoreleasepool {
                    guard let input = sample.imageBuffer, let pool = adapter.pixelBufferPool else {
                        throw AppError("A video frame could not be allocated.")
                    }
                    var buffer: CVPixelBuffer?
                    let result = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
                    guard result == kCVReturnSuccess, let buffer else { throw AppError("The video encoder ran out of frame buffers.") }
                    try stitcher.render(input, into: buffer, profile: profile, cancellation: cancellation)
                    guard adapter.append(buffer, withPresentationTime: time) else {
                        throw writer.error ?? AppError("The video encoder rejected a frame.")
                    }
                }
                videoSample = autoreleasepool { video.copyNextSampleBuffer() }
                let fraction = min(0.96, max(0, time.seconds / duration.seconds) * 0.96)
                if fraction - lastProgress > 0.01 {
                    progress(fraction)
                    lastProgress = fraction
                }
                lastAdvance = Date()
            } else if canWriteAudio, let sample = audioSample, let targetAudio {
                guard targetAudio.append(sample) else { throw writer.error ?? AppError("The AAC audio could not be written.") }
                audioSample = autoreleasepool { audio?.copyNextSampleBuffer() }
                lastAdvance = Date()
            } else if !audioFinished || !videoFinished {
                if Date().timeIntervalSince(lastAdvance) > 30 {
                    throw AppError("The video encoder stopped accepting data.")
                }
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
        if reader.status == .failed { throw reader.error ?? AppError("The original MP4 ended unexpectedly.") }
        writer.endSession(atSourceTime: duration)
        let complete = DispatchSemaphore(value: 0)
        writer.finishWriting { complete.signal() }
        while complete.wait(timeout: .now() + 0.1) == .timedOut { try cancellation.check() }
        try cancellation.check()
        guard writer.status == .completed else {
            throw writer.error ?? AppError("The MP4 could not be completed.")
        }
    }
}
