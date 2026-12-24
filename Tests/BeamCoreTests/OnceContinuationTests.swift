import XCTest
@testable import BeamCore

final class OnceContinuationTests: XCTestCase {
    func testOnlyTheFirstAnswerCounts() async {
        let answer = await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
            let once = OnceContinuation(continuation)
            once.resume(returning: "first")
            once.resume(returning: "second")
        }
        XCTAssertEqual(answer, "first")
    }

    func testAnswersThatRaceEachOtherResumeOnce() async {
        for _ in 0..<200 {
            let answer = await withCheckedContinuation { (continuation: CheckedContinuation<Int, Never>) in
                let once = OnceContinuation(continuation)
                DispatchQueue.global().async { once.resume(returning: 1) }
                DispatchQueue.global().async { once.resume(returning: 2) }
            }
            XCTAssertTrue([1, 2].contains(answer))
        }
    }
}
