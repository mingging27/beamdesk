import Foundation
import XCTest
@testable import BeamHostKit

final class CaptureStopErrorTests: XCTestCase {
    private struct Sample: Error, Equatable {}

    /// Some macOS versions hand over a null pointer where Swift expects an error; using it would crash the Mac app.
    func testAMissingErrorIsReplacedInsteadOfUsed() {
        let missing = unsafeBitCast(UInt(0), to: (any Error).self)
        let error = CaptureStopError.checked(missing)
        XCTAssertTrue(error is CaptureStopError)
        XCTAssertFalse(error.localizedDescription.isEmpty)
    }

    func testARealErrorStaysAsItIs() {
        XCTAssertEqual(CaptureStopError.checked(Sample()) as? Sample, Sample())
    }
}
