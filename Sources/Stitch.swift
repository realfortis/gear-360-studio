import CoreGraphics
import CoreVideo
import Foundation
import Metal
import simd

struct Lens {
    var center: SIMD2<Float>
    var pixelsPerRadian: Float // Measured in units of the input frame height.
    var yaw: Float
    var pitch: Float
    var roll: Float

    init(x: Float, scale: Float, yaw: Float = 0, pitch: Float = 0, roll: Float = 0) {
        center = SIMD2(x, 0.5)
        pixelsPerRadian = scale
        self.yaw = yaw * .pi / 180
        self.pitch = pitch * .pi / 180
        self.roll = roll * .pi / 180
    }
}

struct LensProfile {
    let left: Lens
    let right: Lens

    // Starting geometry from the MIT-licensed gear360pano SM-R210 and
    // 4096-wide Hugin templates. The photo geometry is normalized by height.
    // Use the lower-resolution preset for the same centered camera layout.
    static func match(_ kind: MediaKind, _ width: Int, _ height: Int) -> LensProfile? {
        guard width == height * 2 else { return nil }
        if kind == .photo && [5792, 5472].contains(width) {
            return LensProfile(
                left: Lens(x: 0.2365, scale: 360 / 393.7532 / .pi),
                right: Lens(x: 0.7677, scale: 360 / 373.0446 / .pi,
                            yaw: -167.575, pitch: 0.334, roll: -0.219)
            )
        }
        if kind == .video && width == 4096 {
            return LensProfile(
                left: Lens(x: 0.25, scale: 360 / 353.6599 / .pi),
                right: Lens(x: 0.75, scale: 360 / 418.6162 / .pi,
                            yaw: 179.742, pitch: 0.890, roll: 0.028)
            )
        }
        if kind == .video && [3840, 2560, 1920, 1440].contains(width) {
            return LensProfile(
                left: Lens(x: 0.25, scale: 0.296),
                right: Lens(x: 0.75, scale: 0.296, yaw: 180)
            )
        }
        return nil
    }
}

struct LensParameters {
    let optics: SIMD4<Float>
    let horizontal: SIMD4<Float>
    let vertical: SIMD4<Float>
    let forward: SIMD4<Float>

    init(_ lens: Lens, side: Float) {
        let sy = sin(lens.yaw), cy = cos(lens.yaw)
        let sp = sin(lens.pitch), cp = cos(lens.pitch)
        let sr = sin(lens.roll), cr = cos(lens.roll)
        let right = SIMD3<Float>(cy, 0, -sy)
        let up = SIMD3<Float>(-sy * sp, cp, -cy * sp)
        let view = SIMD3<Float>(sy * cp, sp, cy * cp)
        optics = SIMD4(lens.center.x, lens.center.y, lens.pixelsPerRadian, side)
        horizontal = SIMD4(right * cr + up * sr, 0)
        vertical = SIMD4(up * cr - right * sr, 0)
        forward = SIMD4(view, 0)
    }

    func map(_ direction: SIMD3<Float>) -> SIMD3<Float> {
        let x = simd_dot(horizontal.xyz, direction)
        let y = simd_dot(vertical.xyz, direction)
        let z = simd_dot(forward.xyz, direction)
        let lateral = hypot(x, y)
        let angle = atan2(lateral, z)
        let radius = angle * optics.z / max(0.000_001, lateral)
        let u = optics.x + x * radius * 0.5
        let v = optics.y - y * radius
        let edge = min((u - optics.w) * 2, (optics.w + 0.5 - u) * 2, v, 1 - v)
        let weight = max(0, min(1.79 - angle, edge * 3))
        return SIMD3(u, v, weight)
    }
}

private extension SIMD4 where Scalar == Float {
    var xyz: SIMD3<Float> { SIMD3(x, y, z) }
}

struct ProjectionParameters {
    let left: LensParameters
    let right: LensParameters
    init(_ profile: LensProfile) {
        left = LensParameters(profile.left, side: 0)
        right = LensParameters(profile.right, side: 0.5)
    }
}

struct FrameSize {
    let width: Int
    let height: Int
}

struct ViewPose {
    var yaw: Float = 0
    var pitch: Float = 0
    var zoom: Float = 0.65
    var aspect: Float = 16.0 / 9.0
}

enum PixelFrames {
    static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    static let bitmap = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
    static let compatibility: [String: Any] = [
        kCVPixelBufferMetalCompatibilityKey as String: true,
        kCVPixelBufferIOSurfacePropertiesKey as String: [:]
    ]

    static func make(_ size: FrameSize) throws -> CVPixelBuffer {
        var frame: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, size.width, size.height, kCVPixelFormatType_32BGRA,
                                         compatibility as CFDictionary, &frame)
        if status != kCVReturnSuccess {
            CVPixelBufferCreate(nil, size.width, size.height, kCVPixelFormatType_32BGRA, nil, &frame)
        }
        guard let frame else { throw AppError("A frame buffer could not be allocated.") }
        return frame
    }

    static func from(_ image: CGImage) throws -> CVPixelBuffer {
        let frame = try make(FrameSize(width: image.width, height: image.height))
        CVPixelBufferLockBaseAddress(frame, [])
        defer { CVPixelBufferUnlockBaseAddress(frame, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(frame), width: image.width, height: image.height,
                                      bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(frame),
                                      space: colorSpace, bitmapInfo: bitmap) else {
            throw AppError("The image could not be converted to a frame.")
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return frame
    }

    static func image(_ frame: CVPixelBuffer) throws -> CGImage {
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        let width = CVPixelBufferGetWidth(frame), height = CVPixelBufferGetHeight(frame)
        let row = CVPixelBufferGetBytesPerRow(frame)
        guard let base = CVPixelBufferGetBaseAddress(frame),
              let provider = CGDataProvider(data: Data(bytes: base, count: row * height) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: row, space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: bitmap),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else {
            throw AppError("The rendered frame could not be converted to an image.")
        }
        return image
    }
}

final class Stitcher {
    private let gpu = MetalStitcher()
    private let cpu = CPUStitcher()
    private var useGPU = true

    func render(_ source: CVPixelBuffer, into output: CVPixelBuffer, profile: LensProfile?,
                cancellation: Cancellation) throws {
        try cancellation.check()
        if useGPU, let gpu {
            do {
                try gpu.render(source, into: output, profile: profile)
                try cancellation.check()
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                useGPU = false
            }
        }
        try cpu.render(source, into: output, profile: profile, cancellation: cancellation)
    }
}

final class MetalStitcher {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let mapPipeline: MTLComputePipelineState
    private let stitchPipeline: MTLComputePipelineState
    private var textures: CVMetalTextureCache?
    private var map: MTLTexture?

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: metalSource, options: nil),
              let makeMap = library.makeFunction(name: "makeMap"),
              let render = library.makeFunction(name: "stitch"),
              let mapPipeline = try? device.makeComputePipelineState(function: makeMap),
              let stitchPipeline = try? device.makeComputePipelineState(function: render) else { return nil }
        self.device = device
        self.queue = queue
        self.mapPipeline = mapPipeline
        self.stitchPipeline = stitchPipeline
        let usage = [kCVMetalTextureUsage as String: MTLTextureUsage([.shaderRead, .shaderWrite]).rawValue]
        guard CVMetalTextureCacheCreate(nil, nil, device, usage as CFDictionary, &textures) == kCVReturnSuccess else { return nil }
    }

    private func texture(_ frame: CVPixelBuffer) throws -> (MTLTexture, CVMetalTexture) {
        var reference: CVMetalTexture?
        guard let textures,
              CVMetalTextureCacheCreateTextureFromImage(nil, textures, frame, nil, .bgra8Unorm,
                CVPixelBufferGetWidth(frame), CVPixelBufferGetHeight(frame), 0, &reference) == kCVReturnSuccess,
              let reference, let texture = CVMetalTextureGetTexture(reference) else {
            throw AppError("Metal could not access a frame buffer.")
        }
        return (texture, reference)
    }

    // Each instance processes one job, with fixed dimensions and calibration.
    func render(_ source: CVPixelBuffer, into output: CVPixelBuffer, profile: LensProfile?) throws {
        let input = try texture(source)
        let target = try texture(output)
        let width = target.0.width, height = target.0.height
        guard let command = queue.makeCommandBuffer() else { throw AppError("Metal could not start rendering.") }
        if map == nil {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: width,
                                                                      height: height, mipmapped: false)
            descriptor.storageMode = .private
            descriptor.usage = [.shaderRead, .shaderWrite]
            guard let newMap = device.makeTexture(descriptor: descriptor),
                  let encoder = command.makeComputeCommandEncoder() else { throw AppError("Metal could not create the stitch map.") }
            var enabled: UInt32 = profile == nil ? 0 : 1
            var lenses = ProjectionParameters(profile ?? LensProfile(left: Lens(x: 0.25, scale: 0.3),
                                                                       right: Lens(x: 0.75, scale: 0.3, yaw: 180)))
            encoder.setComputePipelineState(mapPipeline)
            encoder.setTexture(newMap, index: 0)
            encoder.setBytes(&lenses, length: MemoryLayout<ProjectionParameters>.stride, index: 0)
            encoder.setBytes(&enabled, length: MemoryLayout<UInt32>.size, index: 1)
            dispatch(encoder, width, height)
            encoder.endEncoding()
            map = newMap
        }
        guard let encoder = command.makeComputeCommandEncoder() else { throw AppError("Metal could not render the frame.") }
        encoder.setComputePipelineState(stitchPipeline)
        encoder.setTexture(input.0, index: 0)
        encoder.setTexture(target.0, index: 1)
        encoder.setTexture(map, index: 2)
        dispatch(encoder, width, height)
        encoder.endEncoding()
        command.commit()
        withExtendedLifetime((input.1, target.1)) { command.waitUntilCompleted() }
        guard command.status == .completed else { throw command.error ?? AppError("Metal rendering failed.") }
    }

    private func dispatch(_ encoder: MTLComputeCommandEncoder, _ width: Int, _ height: Int) {
        encoder.dispatchThreadgroups(MTLSize(width: (width + 15) / 16, height: (height + 7) / 8, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
    }
}

final class CPUStitcher {
    struct Mapping {
        let left: SIMD2<Float>
        let right: SIMD2<Float>
        let blend: Float
    }

    private var map: [Mapping] = []

    func render(_ input: CVPixelBuffer, into output: CVPixelBuffer, profile: LensProfile?,
                cancellation: Cancellation) throws {
        let width = CVPixelBufferGetWidth(output), height = CVPixelBufferGetHeight(output)
        let srcWidth = CVPixelBufferGetWidth(input), srcHeight = CVPixelBufferGetHeight(input)
        try cancellation.check()
        CVPixelBufferLockBaseAddress(input, .readOnly)
        CVPixelBufferLockBaseAddress(output, [])
        defer {
            CVPixelBufferUnlockBaseAddress(output, [])
            CVPixelBufferUnlockBaseAddress(input, .readOnly)
        }
        guard let src = CVPixelBufferGetBaseAddress(input)?.assumingMemoryBound(to: SIMD4<UInt8>.self),
              let dst = CVPixelBufferGetBaseAddress(output)?.assumingMemoryBound(to: SIMD4<UInt8>.self) else {
            throw AppError("The frame could not be read.")
        }
        let srcRow = CVPixelBufferGetBytesPerRow(input) / 4, dstRow = CVPixelBufferGetBytesPerRow(output) / 4
        let lenses = profile.map(ProjectionParameters.init)
        if map.isEmpty {
            map = [Mapping](repeating: Mapping(left: .zero, right: .zero, blend: 0), count: width * height)
            map.withUnsafeMutableBufferPointer { buffer in
                let mappings = buffer.baseAddress!
                parallelRows(height, cancellation: cancellation) { y in
                    let v = (Float(y) + 0.5) / Float(height)
                    for x in 0..<width {
                        let u = (Float(x) + 0.5) / Float(width)
                        mappings[y * width + x] = Self.mapping(u, v, lenses)
                    }
                }
            }
            try cancellation.check()
        }
        map.withUnsafeBufferPointer { buffer in
            let mappings = buffer.baseAddress!
            parallelRows(height, cancellation: cancellation) { y in
                for x in 0..<width {
                    let point = mappings[y * width + x]
                    let color: SIMD4<Float>
                    if point.blend <= 0 {
                        color = Self.sample(src, srcRow, srcWidth, srcHeight, point.left)
                    } else {
                        let right = Self.sample(src, srcRow, srcWidth, srcHeight, point.right)
                        if point.blend >= 1 { color = right }
                        else {
                            let left = Self.sample(src, srcRow, srcWidth, srcHeight, point.left)
                            color = left + (right - left) * point.blend
                        }
                    }
                    dst[y * dstRow + x] = SIMD4<UInt8>(color.rounded(.toNearestOrAwayFromZero))
                }
            }
        }
        try cancellation.check()
    }

    private func parallelRows(_ count: Int, cancellation: Cancellation, body: @escaping (Int) -> Void) {
        DispatchQueue.concurrentPerform(iterations: (count + 7) / 8) { group in
            guard (try? cancellation.check()) != nil else { return }
            for row in (group * 8)..<min(count, group * 8 + 8) { body(row) }
        }
    }

    private static func mapping(_ u: Float, _ v: Float, _ lenses: ProjectionParameters?) -> Mapping {
        guard let lenses else { return Mapping(left: SIMD2(u, v), right: .zero, blend: 0) }
        let lon = (u - 0.5) * 2 * Float.pi, lat = (0.5 - v) * Float.pi
        let direction = SIMD3(sin(lon) * cos(lat), sin(lat), cos(lon) * cos(lat))
        let left = lenses.left.map(direction), right = lenses.right.map(direction)
        let amount = blend(left, right)
        return Mapping(left: SIMD2(left.x, left.y), right: SIMD2(right.x, right.y), blend: amount)
    }

    private static func blend(_ left: SIMD3<Float>, _ right: SIMD3<Float>) -> Float {
        let sum = left.z + right.z
        if sum <= 0.000_001 { return 0 }
        let t = right.z / sum
        return t * t * (3 - 2 * t)
    }


    static func viewport(_ source: CVPixelBuffer, width: Int, height: Int,
                         yaw: Float, pitch: Float, zoom: Float, cylindrical: Bool = false,
                         cancellation: Cancellation? = nil) throws -> CGImage {
        let sourceWidth = CVPixelBufferGetWidth(source), sourceHeight = CVPixelBufferGetHeight(source)
        let target = try PixelFrames.make(FrameSize(width: width, height: height))
        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(target, [])
        guard let input = CVPixelBufferGetBaseAddress(source)?.assumingMemoryBound(to: SIMD4<UInt8>.self),
              let output = CVPixelBufferGetBaseAddress(target)?.assumingMemoryBound(to: SIMD4<UInt8>.self) else {
            CVPixelBufferUnlockBaseAddress(target, [])
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
            throw AppError("The preview frame could not be read.")
        }
        let fromRow = CVPixelBufferGetBytesPerRow(source) / 4, toRow = CVPixelBufferGetBytesPerRow(target) / 4
        let camera = LensParameters(Lens(x: 0, scale: 0, yaw: yaw * 180 / .pi, pitch: pitch * 180 / .pi), side: 0)
        let aspect = Float(width) / Float(height)
        DispatchQueue.concurrentPerform(iterations: (height + 7) / 8) { block in
            do { try cancellation?.check() } catch { return }
            for y in (block * 8)..<min(height, block * 8 + 8) {
                let vertical = 1 - (Float(y) + 0.5) * 2 / Float(height)
                for x in 0..<width {
                    let horizontal = (Float(x) + 0.5) * 2 / Float(width) - 1
                    let uv: SIMD2<Float>
                    if cylindrical {
                        let u = (yaw / (2 * .pi)) + horizontal / 4 + 0.5
                        let v = 0.5 - atan(vertical * .pi / (2 * aspect)) / .pi
                        uv = SIMD2(u, v)
                    } else {
                        let dx = horizontal * aspect * zoom
                        let dy = vertical * zoom
                        let ray = simd_normalize(camera.horizontal.xyz * dx + camera.vertical.xyz * dy + camera.forward.xyz)
                        let u = atan2(ray.x, ray.z) / (2 * Float.pi) + 0.5
                        let v = 0.5 - asin(min(1, max(-1, ray.y))) / Float.pi
                        uv = SIMD2(u, v)
                    }
                    let color = sample(input, fromRow, sourceWidth, sourceHeight, uv, wrap: true)
                    output[y * toRow + x] = SIMD4<UInt8>(color.rounded(.toNearestOrAwayFromZero))
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(target, [])
        CVPixelBufferUnlockBaseAddress(source, .readOnly)
        try cancellation?.check()
        return try PixelFrames.image(target)
    }

    private static func sample(_ pixels: UnsafePointer<SIMD4<UInt8>>, _ row: Int, _ w: Int, _ h: Int,
                               _ uv: SIMD2<Float>, wrap: Bool = false) -> SIMD4<Float> {
        let x = wrap ? (uv.x - floor(uv.x)) * Float(w) - 0.5 : min(Float(w - 1), max(0, uv.x * Float(w) - 0.5))
        let y = min(Float(h - 1), max(0, uv.y * Float(h) - 0.5))
        let base = Int(floor(x)), y0 = Int(y)
        let x0 = wrap ? (base + w) % w : base
        let x1 = wrap ? (x0 + 1) % w : min(x0 + 1, w - 1)
        let y1 = min(y0 + 1, h - 1)
        let a = SIMD4<Float>(pixels[y0 * row + x0]), b = SIMD4<Float>(pixels[y0 * row + x1])
        let c = SIMD4<Float>(pixels[y1 * row + x0]), d = SIMD4<Float>(pixels[y1 * row + x1])
        let top = a + (b - a) * (x - Float(base)), bottom = c + (d - c) * (x - Float(base))
        return top + (bottom - top) * (y - Float(y0))
    }
}

let metalSource = """
#include <metal_stdlib>
using namespace metal;
struct LensInfo { float4 optics, horizontal, vertical, forward; };
struct Lenses { LensInfo left, right; };

float3 lensUV(float3 direction, LensInfo lens) {
    float x = dot(lens.horizontal.xyz, direction), y = dot(lens.vertical.xyz, direction);
    float z = dot(lens.forward.xyz, direction);
    float lateral = length(float2(x,y));
    float angle = atan2(lateral,z);
    float radius = angle * lens.optics.z / max(0.000001f, lateral);
    float u = lens.optics.x + x * radius * 0.5f, v = lens.optics.y - y * radius;
    float edge = min(min((u - lens.optics.w) * 2, (lens.optics.w + 0.5f - u) * 2), min(v, 1-v));
    return float3(u, v, max(0.0f, min(1.79f-angle, edge * 3)));
}

kernel void makeMap(texture2d<float, access::write> map [[texture(0)]],
                    constant Lenses &lenses [[buffer(0)]], constant uint &enabled [[buffer(1)]],
                    uint2 pixel [[thread_position_in_grid]]) {
    if (pixel.x >= map.get_width() || pixel.y >= map.get_height()) return;
    float2 uv = (float2(pixel) + 0.5f) / float2(map.get_width(), map.get_height());
    if (!enabled) { map.write(float4(uv, 0, 0), pixel); return; }
    float lon = (uv.x - 0.5f) * 2 * M_PI_F, lat = (0.5f - uv.y) * M_PI_F;
    float3 direction = float3(sin(lon) * cos(lat), sin(lat), cos(lon) * cos(lat));
    float3 left = lensUV(direction, lenses.left), right = lensUV(direction, lenses.right);
    float t = right.z / max(0.000001f, left.z + right.z);
    // Integer component stores quantized blend and fractional component stores the right lens X.
    float packed = floor(t*t*(3-2*t)*255 + 0.5f) + clamp(right.x, 0.0f, 0.9999f);
    map.write(float4(left.xy, packed, right.y), pixel);
}

kernel void stitch(texture2d<float, access::sample> source [[texture(0)]],
                   texture2d<float, access::write> output [[texture(1)]],
                   texture2d<float, access::read> map [[texture(2)]],
                   uint2 pixel [[thread_position_in_grid]]) {
    if (pixel.x >= output.get_width() || pixel.y >= output.get_height()) return;
    constexpr sampler sample(coord::normalized, filter::linear, address::clamp_to_edge);
    float4 point = map.read(pixel);
    float amount = floor(point.z) / 255;
    float4 color;
    if (amount <= 0) color = source.sample(sample, point.xy);
    else {
        float4 right = source.sample(sample, float2(fract(point.z), point.w));
        color = amount >= 1 ? right : mix(source.sample(sample, point.xy), right, amount);
    }
    output.write(color, pixel);
}

struct Vertex { float4 position [[position]]; float2 uv; };
vertex Vertex viewportVertex(uint id [[vertex_id]]) {
    float2 uv = float2((id << 1) & 2, id & 2);
    return {float4(uv.x * 2 - 1, 1 - uv.y * 2, 0, 1), uv};
}
fragment float4 viewportFragment(Vertex in [[stage_in]], texture2d<float> panorama [[texture(0)]],
                                 constant float4 &camera [[buffer(0)]]) {
    constexpr sampler sample(coord::normalized, s_address::repeat, t_address::clamp_to_edge, filter::linear);
    float2 xy = (in.uv * 2 - 1) * float2(camera.w, -1) * camera.z;
    float3 ray = normalize(float3(xy, 1));
    float sy = sin(camera.x), cy = cos(camera.x), sp = sin(camera.y), cp = cos(camera.y);
    float3 direction = ray.x * float3(cy, 0, -sy)
        + ray.y * float3(-sy*sp, cp, -cy*sp) + ray.z * float3(sy*cp, sp, cy*cp);
    float2 uv = float2(atan2(direction.x, direction.z) / (2*M_PI_F) + 0.5f,
                       0.5f - asin(clamp(direction.y, -1.0f, 1.0f)) / M_PI_F);
    return panorama.sample(sample, uv);
}
"""
