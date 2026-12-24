import XCTest
@testable import BeamCore

final class VideoPayloadTests: XCTestCase {
    private let parameterSets = [Data([1, 2, 3]), Data(repeating: 7, count: 300)]
    private let picture = Data("picture".utf8)

    func testAKeyframeComesBackAsItWasSent() {
        let payload = VideoPayload.header(parameterSets: parameterSets) + picture
        let slice = (Data([9, 9]) + payload).dropFirst(2)
        for arrived in [payload, slice] {
            let split = VideoPayload.split(arrived)
            XCTAssertEqual(split?.parameterSets, parameterSets)
            XCTAssertEqual(split?.picture, picture)
        }
    }

    func testAnOrdinaryFrameCarriesNoParameterSets() {
        let split = VideoPayload.split(VideoPayload.header(parameterSets: []) + picture)
        XCTAssertEqual(split?.parameterSets, [])
        XCTAssertEqual(split?.picture, picture)
    }

    func testAPayloadThatEndsBeforeThePictureIsRefused() {
        let header = VideoPayload.header(parameterSets: parameterSets)
        for length in 0...header.count {
            XCTAssertNil(VideoPayload.split(header.prefix(length)), "\(length)바이트")
        }
    }

    func testAnEmptyParameterSetIsRefused() {
        XCTAssertNil(VideoPayload.split(VideoPayload.header(parameterSets: [Data()]) + picture))
    }
}
