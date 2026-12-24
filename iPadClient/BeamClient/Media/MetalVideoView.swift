import Foundation
import SwiftUI
import Metal
import MetalKit
import CoreVideo
import BeamCore
import BeamMedia

public enum MetalRendererError: LocalizedError, Equatable, Sendable {
    case noMetalDevice
    case commandQueueUnavailable
    case shaderSourceMissing
    case shaderCompileFailed(String)
    case shaderFunctionMissing(String)
    case pipelineCreationFailed(String)
    case textureCacheCreationFailed(Int32)

    public var errorDescription: String? {
        switch self {
        case .noMetalDevice:
            return "Metal GPU 장치를 초기화할 수 없습니다."
        case .commandQueueUnavailable:
            return "Metal 커맨드 큐를 생성할 수 없습니다."
        case .shaderSourceMissing:
            return "Shaders.metal 파일을 앱 번들에서 찾을 수 없습니다."
        case let .shaderCompileFailed(detail):
            return "Metal 셰이더 컴파일 실패: \(detail)"
        case let .shaderFunctionMissing(name):
            return "Metal 셰이더 함수(\(name))를 찾을 수 없습니다."
        case let .pipelineCreationFailed(detail):
            return "Metal 렌더 파이프라인 생성 실패: \(detail)"
        case let .textureCacheCreationFailed(status):
            return "CVMetalTextureCache 생성 실패 (status: \(status))"
        }
    }
}

/// Shared viewport transform state so touch/pointer input maps accurately onto zoomed/panned Metal video.
public final class ViewportTransformState: @unchecked Sendable {
    private let lock = NSLock()
    private var videoSize: CGSize = CGSize(width: StreamLimits.codingMaxLongEdge, height: 1534)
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

/// Zero-copy NV12 `CVPixelBuffer` -> `MTKView` GPU renderer (60Hz iPad Air 4) with coalescing max-1-pending draw scheduling.
/// Drawing happens on the main queue only. Other threads just reach `drawGate` and `transformState`, which lock themselves.
public final class MetalVideoRenderer: NSObject, MTKViewDelegate, @unchecked Sendable {
    private struct ViewportUniforms {
        var scale: SIMD2<Float>
        var offset: SIMD2<Float>
    }

    private struct RenderPayload {
        let pixelBuffer: CVPixelBuffer
        let metadata: DecodedFrameMetadata
    }

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private var textureCache: CVMetalTextureCache?

    private let drawGate = CoalescingDrawGate<RenderPayload>()
    private weak var mtkView: MTKView?

    public let transformState: ViewportTransformState
    private let onFramePresented: @Sendable (DecodedFrameMetadata, TimeInterval) -> Void
    private let onFrameSuperseded: @Sendable (_ frameID: UInt32, _ hostTimestampUs: UInt64) -> Void

    public init(
        transformState: ViewportTransformState,
        onFramePresented: @escaping @Sendable (DecodedFrameMetadata, TimeInterval) -> Void,
        onFrameSuperseded: @escaping @Sendable (_ frameID: UInt32, _ hostTimestampUs: UInt64) -> Void
    ) throws {
        guard let dev = MTLCreateSystemDefaultDevice() else {
            throw MetalRendererError.noMetalDevice
        }
        guard let queue = dev.makeCommandQueue() else {
            throw MetalRendererError.commandQueueUnavailable
        }

        let library: MTLLibrary
        if let def = dev.makeDefaultLibrary(),
           def.makeFunction(name: "beamVideoVertex") != nil,
           def.makeFunction(name: "beamVideoFragment") != nil {
            library = def
        } else {
            guard let url = Bundle.main.url(forResource: "Shaders", withExtension: "metal") else {
                throw MetalRendererError.shaderSourceMissing
            }
            let source: String
            do {
                source = try String(contentsOf: url, encoding: .utf8)
            } catch {
                throw MetalRendererError.shaderCompileFailed("Shaders.metal 읽기 실패: \(error.localizedDescription)")
            }
            do {
                library = try dev.makeLibrary(source: source, options: nil)
            } catch {
                throw MetalRendererError.shaderCompileFailed(error.localizedDescription)
            }
        }

        guard let vert = library.makeFunction(name: "beamVideoVertex") else {
            throw MetalRendererError.shaderFunctionMissing("beamVideoVertex")
        }
        guard let frag = library.makeFunction(name: "beamVideoFragment") else {
            throw MetalRendererError.shaderFunctionMissing("beamVideoFragment")
        }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vert
        desc.fragmentFunction = frag
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm

        let pipeline: MTLRenderPipelineState
        do {
            pipeline = try dev.makeRenderPipelineState(descriptor: desc)
        } catch {
            throw MetalRendererError.pipelineCreationFailed(error.localizedDescription)
        }

        var cache: CVMetalTextureCache?
        let cacheStatus = CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cache)
        guard cacheStatus == kCVReturnSuccess, let cache else {
            throw MetalRendererError.textureCacheCreationFailed(cacheStatus)
        }

        self.device = dev
        self.commandQueue = queue
        self.pipelineState = pipeline
        self.textureCache = cache
        self.transformState = transformState
        self.onFramePresented = onFramePresented
        self.onFrameSuperseded = onFrameSuperseded
        super.init()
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

    public nonisolated func reset() {
        drawGate.reset()
    }

    /// Keeps the picture that is on screen, so it can still be redrawn while a connection is being reopened.
    public nonisolated func dropPendingFrame() {
        drawGate.dropPending()
    }

    /// Called on the decoder's own queue; only the drawing itself happens on the main one.
    public nonisolated func render(pixelBuffer: CVPixelBuffer, metadata: DecodedFrameMetadata) {
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        transformState.setVideoSize(width: w, height: h)

        let payload = RenderPayload(pixelBuffer: pixelBuffer, metadata: metadata)
        let outcome = drawGate.submit(
            payload: payload,
            frameID: metadata.frameID,
            hostTimestampUs: metadata.hostTimestampUs,
            ackedInputID: metadata.ackedInputID
        )

        if let supersededID = outcome.supersededFrameID {
            onFrameSuperseded(supersededID, outcome.supersededHostTimestampUs)
        }

        if outcome.shouldScheduleDraw {
            DispatchQueue.main.async { [weak self] in
                self?.performScheduledDraw()
            }
        }
    }

    public nonisolated func requestRedraw() {
        if drawGate.requestRedraw() {
            DispatchQueue.main.async { [weak self] in
                self?.performScheduledDraw()
            }
        }
    }

    private func performScheduledDraw() {
        if let view = mtkView {
            view.draw()
        } else {
            let (freshSlot, _) = drawGate.consumeForDraw()
            if let freshSlot {
                onFrameSuperseded(freshSlot.frameID, freshSlot.hostTimestampUs)
            }
        }
    }

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        view.draw()
    }

    public func draw(in view: MTKView) {
        let (freshSlot, fallbackPayload) = drawGate.consumeForDraw()

        guard let drawable = view.currentDrawable,
              let renderPassDesc = view.currentRenderPassDescriptor,
              let cmdBuf = commandQueue.makeCommandBuffer(),
              let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: renderPassDesc) else {
            if let freshSlot {
                onFrameSuperseded(freshSlot.frameID, freshSlot.hostTimestampUs)
            }
            return
        }

        let pixelBuffer = freshSlot?.payload.pixelBuffer ?? fallbackPayload?.pixelBuffer
        let metaToReport: DecodedFrameMetadata? = freshSlot.map { slot in
            let m = slot.payload.metadata
            if slot.ackedInputID == m.ackedInputID {
                return m
            }
            return DecodedFrameMetadata(
                frameID: m.frameID,
                ackedInputID: slot.ackedInputID,
                encodeMs: m.encodeMs,
                reassemblyMs: m.reassemblyMs,
                decodeMs: m.decodeMs,
                hostTimestampUs: m.hostTimestampUs,
                frameCompletedAt: m.frameCompletedAt,
                decodedAt: m.decodedAt,
                width: m.width,
                height: m.height
            )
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

                // Keep CVMetalTexture wrappers and backing CVPixelBuffer alive until the GPU finishes reading them.
                let retainedLuma = cvLuma
                let retainedChroma = cvChroma
                let retainedBuffer = pixelBuffer
                cmdBuf.addCompletedHandler { _ in
                    withExtendedLifetime((retainedLuma, retainedChroma, retainedBuffer)) {}
                }
            }
        }

        encoder.endEncoding()
        if let metaToReport {
            let callback = self.onFramePresented
            drawable.addPresentedHandler { _ in
                let presentedAt = ProcessInfo.processInfo.systemUptime
                callback(metaToReport, presentedAt)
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
