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

/// Draws the decoded frames without copying them. At most one draw is waiting at any time, and it takes the newest frame.
///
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
    private let textureCache: CVMetalTextureCache

    private let drawGate = CoalescingDrawGate<RenderPayload>()
    private weak var mtkView: MTKView?
    /// What the draw that is going on has to show, and whom to tell about it if the frame is new.
    private var picture: CVPixelBuffer?
    private var freshFrame: CoalescingDrawGate<RenderPayload>.Slot?

    public let transformState: ViewportTransformState
    private let onFramePresented: @Sendable (DecodedFrameMetadata, TimeInterval) -> Void
    private let onFrameSuperseded: @Sendable (_ frameID: UInt32) -> Void

    public init(
        transformState: ViewportTransformState,
        onFramePresented: @escaping @Sendable (DecodedFrameMetadata, TimeInterval) -> Void,
        onFrameSuperseded: @escaping @Sendable (_ frameID: UInt32) -> Void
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
            ackedInputID: metadata.ackedInputID
        )

        if let supersededID = outcome.supersededFrameID {
            onFrameSuperseded(supersededID)
        }

        if outcome.shouldScheduleDraw { drawSoon() }
    }

    public nonisolated func requestRedraw() {
        if drawGate.requestRedraw() { drawSoon() }
    }

    private nonisolated func drawSoon() {
        DispatchQueue.main.async { [weak self] in self?.drawNow() }
    }

    /// Draws the newest frame, or the last one again.
    private func drawNow() {
        // Taken before drawing: when iPadOS then does not draw, the gate must not go on waiting for this draw.
        let (fresh, last) = drawGate.consumeForDraw()
        freshFrame = fresh
        picture = last?.pixelBuffer
        mtkView?.draw()
        picture = nil
        if let notShown = freshFrame {
            freshFrame = nil
            onFrameSuperseded(notShown.frameID)
        }
    }

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        drawNow()
    }

    public func draw(in view: MTKView) {
        guard let drawable = view.currentDrawable,
              let pass = view.currentRenderPassDescriptor,
              let commands = commandQueue.makeCommandBuffer(),
              let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }

        if let picture, let luma = texture(of: picture, plane: 0, format: .r8Unorm),
           let chroma = texture(of: picture, plane: 1, format: .rg8Unorm) {
            let (scale, offset) = transformState.metalUniforms(drawableSize: view.drawableSize)
            var uniforms = ViewportUniforms(scale: scale, offset: offset)
            encoder.setRenderPipelineState(pipelineState)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<ViewportUniforms>.stride, index: 0)
            encoder.setFragmentTexture(CVMetalTextureGetTexture(luma), index: 0)
            encoder.setFragmentTexture(CVMetalTextureGetTexture(chroma), index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            // The GPU reads them after this function has returned.
            commands.addCompletedHandler { _ in withExtendedLifetime((picture, luma, chroma)) {} }
        }
        encoder.endEncoding()

        if let shown = freshFrame {
            freshFrame = nil
            var metadata = shown.payload.metadata
            metadata.ackedInputID = shown.ackedInputID
            drawable.addPresentedHandler { [onFramePresented, metadata] drawable in
                // The handler runs a little later than the picture appears. 0 means that iPadOS skipped this drawable.
                let presentedAt = drawable.presentedTime > 0 ? drawable.presentedTime : ProcessInfo.processInfo.systemUptime
                onFramePresented(metadata, presentedAt)
            }
        }
        commands.present(drawable)
        commands.commit()
    }

    private func texture(of pixelBuffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat) -> CVMetalTexture? {
        var texture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, pixelBuffer, nil, format,
            CVPixelBufferGetWidthOfPlane(pixelBuffer, plane), CVPixelBufferGetHeightOfPlane(pixelBuffer, plane), plane, &texture
        )
        return status == kCVReturnSuccess ? texture : nil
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

    public func updateUIView(_ uiView: MTKView, context: Context) {}
}
