import Foundation
import CoreGraphics
import CoreText
import CoreVideo

/// A made-up editor window full of code and Korean comments, taller than the visible part so that it can be scrolled.
final class SyntheticCodeCanvas: @unchecked Sendable {
    let width: Int
    let visibleHeight: Int
    let totalHeight: Int
    private let yPlane: [UInt8]
    private let uvPlane: [UInt8]

    /// `mirrored` writes every line backwards: a different file, as far as the video encoder can tell.
    init?(width: Int, visibleHeight: Int, scrollSpan: Int, mirrored: Bool = false) {
        self.width = (width / 2) * 2
        self.visibleHeight = (visibleHeight / 2) * 2
        self.totalHeight = self.visibleHeight + ((scrollSpan / 2) * 2)

        let bytesPerRow = self.width * 4
        var rgba = [UInt8](repeating: 0, count: bytesPerRow * self.totalHeight)
        guard let ctx = CGContext(
            data: &rgba,
            width: self.width,
            height: self.totalHeight,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.setFillColor(red: 0.118, green: 0.118, blue: 0.118, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: self.width, height: self.totalHeight))
        ctx.setFillColor(red: 0.145, green: 0.145, blue: 0.149, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: 280, height: self.totalHeight))

        let font = CTFontCreateWithName("Menlo-Regular" as CFString, 18.0, nil)
        let sampleLines: [(String, CGColor)] = [
            ("// BeamDesk 저지연 코딩 스트리밍 — 한글 주석 선명도 검증", CGColor(red: 0.42, green: 0.60, blue: 0.33, alpha: 1)),
            ("public final class OrderedVideoSendQueue: @unchecked Sendable {", CGColor(red: 0.34, green: 0.61, blue: 0.84, alpha: 1)),
            ("    private let lock = NSLock() // 키프레임 앞지르기 방지 단일 전송 대기열", CGColor(red: 0.61, green: 0.86, blue: 0.99, alpha: 1)),
            ("    func enqueueFrame(frameID: UInt32, bandwidthBps: Double) -> TimeInterval? {", CGColor(red: 0.86, green: 0.86, blue: 0.67, alpha: 1)),
            ("        let baseStart = max(now, tailSendTime) // 앞 프레임 마지막 조각 이후 시작", CGColor(red: 0.81, green: 0.57, blue: 0.47, alpha: 1)),
            ("        return queue[headIndex].sendAt // p95 지연 및 멈춤 없음 확인", CGColor(red: 0.77, green: 0.53, blue: 0.75, alpha: 1)),
            ("    }", CGColor(red: 0.83, green: 0.83, blue: 0.83, alpha: 1)),
            ("}", CGColor(red: 0.83, green: 0.83, blue: 0.83, alpha: 1))
        ]

        let lineHeight = 28
        let numLines = self.totalHeight / lineHeight
        for row in 0..<numLines {
            let y = CGFloat(row * lineHeight + 6)
            let entry = sampleLines[row % sampleLines.count]
            let lineStr = String(format: "%4d  %@", row + 1, mirrored ? String(entry.0.reversed()) : entry.0)
            let attrs: [CFString: Any] = [
                kCTFontAttributeName: font,
                kCTForegroundColorAttributeName: entry.1
            ]
            let attrStr = CFAttributedStringCreate(nil, lineStr as CFString, attrs as CFDictionary)!
            let ctLine = CTLineCreateWithAttributedString(attrStr)
            ctx.textPosition = CGPoint(x: 310, y: y)
            CTLineDraw(ctLine, ctx)

            if row % 2 == 0 {
                let sideStr = "  ▸ SourceFile_\(row % 32).swift"
                let sideAttrs: [CFString: Any] = [
                    kCTFontAttributeName: font,
                    kCTForegroundColorAttributeName: CGColor(red: 0.75, green: 0.75, blue: 0.78, alpha: 1)
                ]
                let sideLine = CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, sideStr as CFString, sideAttrs as CFDictionary)!)
                ctx.textPosition = CGPoint(x: 16, y: y)
                CTLineDraw(sideLine, ctx)
            }
        }

        var yBuf = [UInt8](repeating: 16, count: self.width * self.totalHeight)
        var uvBuf = [UInt8](repeating: 128, count: self.width * (self.totalHeight / 2))

        for y in 0..<self.totalHeight {
            let rowOff = y * bytesPerRow
            let yRowOff = y * self.width
            for x in 0..<self.width {
                let p = rowOff + x * 4
                let r = Double(rgba[p])
                let g = Double(rgba[p + 1])
                let b = Double(rgba[p + 2])
                let luma = 16.0 + (0.182586 * r + 0.614231 * g + 0.062007 * b)
                yBuf[yRowOff + x] = UInt8(max(16, min(235, Int(luma.rounded()))))
            }
            if y % 2 == 0 {
                let uvRowOff = (y / 2) * self.width
                for x in stride(from: 0, to: self.width, by: 2) {
                    let p = rowOff + x * 4
                    let r = Double(rgba[p])
                    let g = Double(rgba[p + 1])
                    let b = Double(rgba[p + 2])
                    let cb = 128.0 + (-0.100644 * r - 0.338572 * g + 0.439216 * b)
                    let cr = 128.0 + (0.439216 * r - 0.398942 * g - 0.040274 * b)
                    uvBuf[uvRowOff + x] = UInt8(max(16, min(240, Int(cb.rounded()))))
                    uvBuf[uvRowOff + x + 1] = UInt8(max(16, min(240, Int(cr.rounded()))))
                }
            }
        }

        self.yPlane = yBuf
        self.uvPlane = uvBuf
    }

    func makePixelBuffer() -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        let st = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            visibleHeight,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            attrs as CFDictionary,
            &pb
        )
        return st == kCVReturnSuccess ? pb : nil
    }

    func fillFrame(into pb: CVPixelBuffer, scrollY: Int) {
        let evenY = ((scrollY % (totalHeight - visibleHeight)) / 2) * 2
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        if let dstY = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self) {
            let dstStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            yPlane.withUnsafeBufferPointer { src in
                guard let base = src.baseAddress else { return }
                for row in 0..<visibleHeight {
                    memcpy(dstY.advanced(by: row * dstStride), base.advanced(by: (evenY + row) * width), width)
                }
            }
        }
        if let dstUV = CVPixelBufferGetBaseAddressOfPlane(pb, 1)?.assumingMemoryBound(to: UInt8.self) {
            let dstStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
            let halfH = visibleHeight / 2
            let uvStartRow = evenY / 2
            uvPlane.withUnsafeBufferPointer { src in
                guard let base = src.baseAddress else { return }
                for row in 0..<halfH {
                    memcpy(dstUV.advanced(by: row * dstStride), base.advanced(by: (uvStartRow + row) * width), width)
                }
            }
        }
    }
}
