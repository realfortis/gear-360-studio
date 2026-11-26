import QuartzCore.CALayer
import AVFoundation
import AppKit
import MetalKit
import QuartzCore
import SwiftUI

final class PreviewContent {
    let photo: CVPixelBuffer?
    let player: AVPlayer?
    let videoOutput: AVPlayerItemVideoOutput?
    var pose = ViewPose()

    init(photo: CVPixelBuffer) {
        self.photo = photo
        player = nil
        videoOutput = nil
    }

    init(video url: URL) {
        photo = nil
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ])
        let item = AVPlayerItem(url: url)
        item.add(output)
        videoOutput = output
        player = AVPlayer(playerItem: item)
    }

    func nextFrame() -> CVPixelBuffer? {
        guard let videoOutput else { return nil }
        let time = videoOutput.itemTime(forHostTime: CACurrentMediaTime())
        if time.isValid, videoOutput.hasNewPixelBuffer(forItemTime: time) {
            return videoOutput.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil)
        }
        if let player, player.rate == 0 {
            let current = player.currentTime()
            if videoOutput.hasNewPixelBuffer(forItemTime: current) {
                return videoOutput.copyPixelBuffer(forItemTime: current, itemTimeForDisplay: nil)
            }
        }
        return nil
    }
}

struct FlatVideoViewport: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.layer = AVPlayerLayer(player: player)
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        (view.layer as? AVPlayerLayer)?.player = player
    }
}

struct PanoramaViewport: NSViewRepresentable {
    let content: PreviewContent
    let resetID: Int

    func makeNSView(context: Context) -> PanoramaSurface { PanoramaSurface(content) }
    func updateNSView(_ view: PanoramaSurface, context: Context) { view.reset(id: resetID) }
}

final class PanoramaSurface: NSView, MTKViewDelegate {
    private let content: PreviewContent
    private var metalView: MTKView?
    private var pipeline: MTLRenderPipelineState?
    private var queue: MTLCommandQueue?
    private var cache: CVMetalTextureCache?
    private var displayedFrame: CVPixelBuffer?
    private var heldTexture: CVMetalTexture?
    private var texture: MTLTexture?
    private var softwareTimer: Timer?
    private var softwareBusy = false
    private var dirty = true
    private var resetID = 0
    private var yaw: Float = 0
    private var pitch: Float = 0
    private var zoom: Float = 0.65

    init(_ content: PreviewContent) {
        self.content = content
        displayedFrame = content.photo
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.contentsGravity = .resize
        layer?.masksToBounds = true
        setAccessibilityRole(.image)
        setAccessibilityLabel("Interactive 360 degree panorama")
        if !setupMetal(), content.player != nil {
            softwareTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 15, repeats: true) { [weak self] _ in
                self?.drawSoftware()
            }
        }
    }

    required init?(coder: NSCoder) { nil }
    deinit { softwareTimer?.invalidate() }
    override var acceptsFirstResponder: Bool { true }

    override func layout() {
        super.layout()
        recordPose()
        if let metalView {
            metalView.frame = bounds
            if metalView.isPaused { metalView.setNeedsDisplay(metalView.bounds) }
        } else {
            dirty = true
            drawSoftware()
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self) }
    override func mouseDragged(with event: NSEvent) {
        look(dx: -Float(event.deltaX) * 0.004, dy: Float(event.deltaY) * 0.004)
    }
    override func scrollWheel(with event: NSEvent) { changeZoom(Float(event.scrollingDeltaY) * 0.016) }
    override func magnify(with event: NSEvent) { changeZoom(Float(event.magnification)) }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123: look(dx: -0.12, dy: 0)
        case 124: look(dx: 0.12, dy: 0)
        case 125: look(dx: 0, dy: -0.12)
        case 126: look(dx: 0, dy: 0.12)
        default: super.keyDown(with: event)
        }
    }

    func reset(id: Int) {
        guard id != resetID else { return }
        resetID = id
        yaw = 0
        pitch = 0
        zoom = 0.65
        invalidateView()
    }

    private func look(dx: Float, dy: Float) {
        yaw = (yaw + dx).truncatingRemainder(dividingBy: 2 * .pi)
        pitch = min(1.55, max(-1.55, pitch + dy))
        invalidateView()
    }

    private func changeZoom(_ amount: Float) {
        zoom = min(1.6, max(0.23, zoom * exp(-amount)))
        invalidateView()
    }

    private func recordPose() {
        content.pose = ViewPose(yaw: yaw, pitch: pitch, zoom: zoom,
                                aspect: bounds.width > 0 && bounds.height > 0 ? Float(bounds.width / bounds.height) : 16.0 / 9.0)
    }

    private func invalidateView() {
        recordPose()
        dirty = true
        if let metalView { metalView.setNeedsDisplay(metalView.bounds) }
        else { drawSoftware() }
    }

    private func setupMetal() -> Bool {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: metalSource, options: nil) else { return false }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "viewportVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "viewportFragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor),
              CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess else { return false }
        self.pipeline = pipeline
        self.queue = queue
        let view = MTKView(frame: bounds, device: device)
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColorMake(0, 0, 0, 1)
        view.preferredFramesPerSecond = 30
        view.isPaused = content.player == nil
        view.enableSetNeedsDisplay = content.player == nil
        view.delegate = self
        addSubview(view)
        metalView = view
        return true
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        if let next = content.nextFrame() {
            displayedFrame = next
            texture = nil
        }
        if texture == nil, let frame = displayedFrame, let cache {
            var reference: CVMetalTexture?
            if CVMetalTextureCacheCreateTextureFromImage(nil, cache, frame, nil, .bgra8Unorm,
                CVPixelBufferGetWidth(frame), CVPixelBufferGetHeight(frame), 0, &reference) == kCVReturnSuccess,
                let reference {
                heldTexture = reference
                texture = CVMetalTextureGetTexture(reference)
            }
        }
        guard let drawable = view.currentDrawable, let pass = view.currentRenderPassDescriptor,
              let command = queue?.makeCommandBuffer(), let pipeline, let texture,
              let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return }
        var camera = SIMD4(yaw, pitch, zoom, Float(view.drawableSize.width / max(view.drawableSize.height, 1)))
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.setFragmentBytes(&camera, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        command.present(drawable)
        let textureReference = heldTexture
        command.addCompletedHandler { _ in withExtendedLifetime(textureReference) {} }
        command.commit()
    }

    private func drawSoftware() {
        guard !softwareBusy, bounds.width > 3, bounds.height > 3 else { return }
        if let next = content.nextFrame() {
            displayedFrame = next
            dirty = true
        }
        guard dirty, let frame = displayedFrame else { return }
        dirty = false
        softwareBusy = true
        let scale = min(1, 640 / bounds.width, 480 / bounds.height)
        let width = Int(bounds.width * scale), height = Int(bounds.height * scale)
        let yaw = yaw, pitch = pitch, zoom = zoom
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            let image = try? CPUStitcher.viewport(frame, width: width, height: height, yaw: yaw, pitch: pitch, zoom: zoom)
            DispatchQueue.main.async {
                guard let self else { return }
                if let image { self.layer?.contents = image }
                self.softwareBusy = false
                if self.dirty { self.drawSoftware() }
            }
        }
    }
}

struct PlaybackControls: View {
    let player: AVPlayer
    let duration: Double
    @State private var playing = false
    @State private var position = 0.0
    @State private var seeking = false
    @State private var muted = false
    @State private var timeObserver: Any?
    @State private var endObserver: NSObjectProtocol?

    var body: some View {
        HStack(spacing: 12) {
            Button {
                if playing { player.pause() }
                else {
                    if position >= duration - 0.05 { player.seek(to: .zero) }
                    player.play()
                }
                playing.toggle()
            } label: {
                Image(systemName: playing ? "pause.fill" : "play.fill")
            }
            .accessibilityLabel(playing ? "Pause" : "Play")
            Text(time(position)).monospacedDigit()
            Slider(value: $position, in: 0...max(duration, 0.01), onEditingChanged: { active in
                seeking = active
                if !active { player.seek(to: CMTime(seconds: position, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) }
            }).accessibilityLabel("Video position")
            Text(time(duration)).monospacedDigit()
            Button {
                muted.toggle()
                player.isMuted = muted
            } label: {
                Image(systemName: muted ? "speaker.slash" : "speaker.wave.2")
            }
            .accessibilityLabel(muted ? "Unmute" : "Mute")
        }
        .buttonStyle(.borderless)
        .onAppear {
            timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { time in
                if !seeking && time.seconds.isFinite { position = min(duration, max(0, time.seconds)) }
            }
            endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime,
                                                                  object: player.currentItem, queue: nil) { _ in
                DispatchQueue.main.async { playing = false }
            }
        }
        .onDisappear {
            player.pause()
            if let timeObserver { player.removeTimeObserver(timeObserver) }
            if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
            timeObserver = nil
            endObserver = nil
        }
    }

    private func time(_ seconds: Double) -> String {
        let total = Int(seconds.rounded(.down))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
