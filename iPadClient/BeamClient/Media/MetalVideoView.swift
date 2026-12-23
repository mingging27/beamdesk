import Foundation
import SwiftUI
import Metal
import MetalKit
import CoreVideo

/// Shared viewport transform state so touch/pointer input maps accurately onto zoomed/panned Metal video.
public final class ViewportTransformState: @unchecked Sendable {
    private let lock = NSLock()
    private var videoSize: CGSize = CGSize(width: 2360, height: 1534)
    private var zoomScale: CGFloat = 1.0
    private var panOffsetNDC: CGPoint = .zero

    public init() {}

    public func setVideoSize(width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        lock.withLock {
            videoSize = CGSize(width: width, height: height)
        }
    }

    public func setZoomAndPan(zoom: CGFloat, panNDC: CGPoint) {
        lock.withLock {
            zoomScale = max(1.0, min(4.0, zoom))
            let maxPan = max(0, zoomScale - 1.0)
            panOffsetNDC = CGPoint(
                x: max(-maxPan, min(maxPan, panNDC.x)),
                y: max(-maxPan, min(maxPan, panNDC.y))
            )
        }
    }

    public func resetZoom() {
        lock.withLock {
            zoomScale = 1.0
            panOffsetNDC = .zero
        }
    }

    public func currentZoomAndPan() -> (zoom: CGFloat, panNDC: CGPoint) {
        lock.withLock { (zoomScale, panOffsetNDC) }
    }

    public func metalUniforms(drawableSize: CGSize) -> (scale: SIMD2<Float>, offset: SIMD2<Float>) {
        let (vSize, zoom, pan) = lock.withLock { (videoSize, zoomScale, panOffsetNDC) }
        guard drawableSize.width > 0, drawableSize.height > 0, vSize.width > 0, vSize.height > 0 else {
            return (SIMD2<Float>(1, 1), SIMD2<Float>(0, 0))
        }

        let viewAspect = drawableSize.width / drawableSize.height
        let videoAspect = vSize.width / vSize.height

        var fitX: CGFloat = 1.0
        var fitY: CGFloat = 1.0
        if videoAspect > viewAspect {
            fitY = viewAspect / videoAspect
        } else {
            fitX = videoAspect / viewAspect
        }

        return (
            SIMD2<Float>(Float(fitX * zoom), Float(fitY * zoom)),
            SIMD2<Float>(Float(pan.x), Float(pan.y))
        )
    }

    public func normalizedMacPoint(from viewPoint: CGPoint, in viewBounds: CGRect) -> CGPoint? {
        guard viewBounds.width > 0, viewBounds.height > 0 else { return nil }
        let (scale, offset) = metalUniforms(drawableSize: viewBounds.size)
        guard scale.x > 0, scale.y > 0 else { return nil }

        let ndcX = Float((viewPoint.x / viewBounds.width) * 2.0 - 1.0)
        let ndcY = Float(1.0 - (viewPoint.y / viewBounds.height) * 2.0)

        let quadX = (ndcX - offset.x) / scale.x
        let quadY = (ndcY - offset.y) / scale.y

        let normX = CGFloat((quadX + 1.0) * 0.5)
        let normY = CGFloat((1.0 - quadY) * 0.5)
        return CGPoint(
            x: max(0, min(1, normX)),
            y: max(0, min(1, normY))
        )
    }
}

/// Zero-copy NV12 `CVPixelBuffer` -> `MTKView` GPU renderer (60Hz iPad Air 4) with presentation callback for HUD timing.
public final class MetalVideoRenderer: NSObject, MTKViewDelegate {
    private struct ViewportUniforms {
        var scale: SIMD2<Float>
        var offset: SIMD2<Float>
    }

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private var textureCache: CVMetalTextureCache?

    private let frameLock = NSLock()
    private var latestPixelBuffer: CVPixelBuffer?
    private var latestMeta: DecodedFrameMetadata?
    private var lastReportedFrameID: UInt32 = 0
    private weak var mtkView: MTKView?

    public let transformState: ViewportTransformState
    public var onFramePresented: (@Sendable (DecodedFrameMetadata, TimeInterval) -> Void)?

    public init?(transformState: ViewportTransformState) {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue() else {
            return nil
        }

        let library: MTLLibrary? = {
            if let def = dev.makeDefaultLibrary(),
               def.makeFunction(name: "beamVideoVertex") != nil {
                return def
            }
            if let url = Bundle.main.url(forResource: "Shaders", withExtension: "metal"),
               let source = try? String(contentsOf: url, encoding: .utf8),
               let compiled = try? dev.makeLibrary(source: source, options: nil) {
                return compiled
            }
            return nil
        }()

        guard let library,
              let vert = library.makeFunction(name: "beamVideoVertex"),
              let frag = library.makeFunction(name: "beamVideoFragment") else {
            return nil
        }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vert
        desc.fragmentFunction = frag
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm

        guard let pipeline = try? dev.makeRenderPipelineState(descriptor: desc) else {
            return nil
        }

        self.device = dev
        self.commandQueue = queue
        self.pipelineState = pipeline
        self.transformState = transformState
        super.init()

        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cache)
        self.textureCache = cache
    }

    public func attach(to view: MTKView) {
        view.device = device
        view.delegate = self
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = true
        view.clearColor = MTLClearColor(red: 0.04, green: 0.04, blue: 0.06, alpha: 1.0)
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        view.preferredFramesPerSecond = 60
        self.mtkView = view
    }

    public func render(pixelBuffer: CVPixelBuffer, metadata: DecodedFrameMetadata) {
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        transformState.setVideoSize(width: w, height: h)

        frameLock.withLock {
            latestPixelBuffer = pixelBuffer
            latestMeta = metadata
        }

        DispatchQueue.main.async { [weak self] in
            self?.mtkView?.draw()
        }
    }

    public func requestRedraw() {
        DispatchQueue.main.async { [weak self] in
            self?.mtkView?.draw()
        }
    }

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        view.draw()
    }

    public func draw(in view: MTKView) {
        guard let drawable = view.currentDrawable,
              let renderPassDesc = view.currentRenderPassDescriptor,
              let cmdBuf = commandQueue.makeCommandBuffer(),
              let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: renderPassDesc) else {
            return
        }

        let (pixelBuffer, metaToReport): (CVPixelBuffer?, DecodedFrameMetadata?) = frameLock.withLock {
            let pb = latestPixelBuffer
            var meta: DecodedFrameMetadata? = nil
            if let m = latestMeta, m.frameID != lastReportedFrameID {
                lastReportedFrameID = m.frameID
                meta = m
            }
            return (pb, meta)
        }

        if let pixelBuffer, let cache = textureCache {
            let yWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
            let yHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
            let uvWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
            let uvHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)

            var cvLuma: CVMetalTexture?
            var cvChroma: CVMetalTexture?

            let r1 = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, cache, pixelBuffer, nil,
                .r8Unorm, yWidth, yHeight, 0, &cvLuma
            )
            let r2 = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, cache, pixelBuffer, nil,
                .rg8Unorm, uvWidth, uvHeight, 1, &cvChroma
            )

            if r1 == kCVReturnSuccess, r2 == kCVReturnSuccess,
               let cvLuma, let cvChroma,
               let lumaTex = CVMetalTextureGetTexture(cvLuma),
               let chromaTex = CVMetalTextureGetTexture(cvChroma) {
                let (scale, offset) = transformState.metalUniforms(drawableSize: view.drawableSize)
                var uniforms = ViewportUniforms(scale: scale, offset: offset)

                encoder.setRenderPipelineState(pipelineState)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<ViewportUniforms>.stride, index: 0)
                encoder.setFragmentTexture(lumaTex, index: 0)
                encoder.setFragmentTexture(chromaTex, index: 1)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
        }

        encoder.endEncoding()
        if let metaToReport {
            let callback = self.onFramePresented
            drawable.addPresentedHandler { _ in
                let presentedAt = ProcessInfo.processInfo.systemUptime
                callback?(metaToReport, presentedAt)
            }
        }
        cmdBuf.present(drawable)
        cmdBuf.commit()
    }
}

public struct MetalVideoRepresentable: UIViewRepresentable {
    public let renderer: MetalVideoRenderer?

    public func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        view.backgroundColor = .black
        renderer?.attach(to: view)
        return view
    }

    public func updateUIView(_ uiView: MTKView, context: Context) {
        uiView.preferredFramesPerSecond = 60
    }
}
