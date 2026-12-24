import CoreGraphics
import Foundation
import BeamCore

/// Where the picture lies on the iPad's screen. The renderer draws it there, and touches are translated back with it.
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
