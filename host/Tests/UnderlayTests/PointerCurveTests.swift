import XCTest
@testable import Underlay

final class PointerCurveTests: XCTestCase {
    /// Voyager's (Mac16,8) built-in trackpad, read from its IORegistry.
    private let voyager: [[String: Any]] = [
        ["HIDAccelGainLinear": 65536, "HIDAccelTangentSpeedLinear": 484966, "HIDAccelTangentSpeedParabolicRoot": 1376256, "HIDAccelIndex": 0],
        ["HIDAccelGainLinear": 64881, "HIDAccelTangentSpeedLinear": 478413, "HIDAccelGainCubic": 5243, "HIDAccelGainParabolic": 32768, "HIDAccelTangentSpeedParabolicRoot": 1310720, "HIDAccelIndex": 8192],
        ["HIDAccelGainLinear": 64225, "HIDAccelTangentSpeedLinear": 471859, "HIDAccelGainCubic": 6554, "HIDAccelGainParabolic": 43254, "HIDAccelTangentSpeedParabolicRoot": 1245184, "HIDAccelIndex": 32768],
        ["HIDAccelGainLinear": 62915, "HIDAccelTangentSpeedLinear": 465306, "HIDAccelGainCubic": 7864, "HIDAccelGainParabolic": 54395, "HIDAccelTangentSpeedParabolicRoot": 1179648, "HIDAccelIndex": 45056],
        ["HIDAccelGainLinear": 61604, "HIDAccelTangentSpeedLinear": 458752, "HIDAccelGainCubic": 9830, "HIDAccelGainParabolic": 65536, "HIDAccelTangentSpeedParabolicRoot": 1114112, "HIDAccelIndex": 57344],
        ["HIDAccelGainLinear": 65536, "HIDAccelTangentSpeedLinear": 458752, "HIDAccelGainCubic": 23593, "HIDAccelGainParabolic": 123208, "HIDAccelTangentSpeedParabolicRoot": 786432, "HIDAccelIndex": 196608],
    ].map { $0.mapValues { NSNumber(value: $0) } }

    func testCurveAtANotchIsThatRowAndTheGuestsBuiltInCurve() {
        let c = PointerCurve.at(45056 / 65536, curves: voyager, resolution: 400, rate: 120)
        XCTAssertEqual(c, PointerCurve(linear: 62915 / 65536, parabolic: 54395 / 65536, cubic: 7864 / 65536,
                                       quartic: 0, tangent: 465306 / 65536, root: 18, resolution: 400, rate: 120))
        XCTAssertEqual(c?.fields.count, 8)
    }

    func testBetweenNotchesInterpolatesEveryParameterAndClampsAboveTheLast() throws {
        // A third of the way from 0.6875 to 0.875.
        let c = try XCTUnwrap(PointerCurve.at(49152 / 65536, curves: voyager, resolution: 400, rate: 120))
        XCTAssertEqual(c.linear, (62915 + (61604 - 62915) / 3.0) / 65536, accuracy: 1e-12)
        XCTAssertEqual(c.parabolic, (54395 + (65536 - 54395) / 3.0) / 65536, accuracy: 1e-12)
        XCTAssertEqual(c.root, (1179648 + (1114112 - 1179648) / 3.0) / 65536, accuracy: 1e-12)
        let fastest = try XCTUnwrap(PointerCurve.at(5, curves: voyager, resolution: 400, rate: 120))
        XCTAssertEqual(fastest.parabolic, 123208 / 65536)
        XCTAssertNil(PointerCurve.at(0.5, curves: [["HIDAccelIndex": NSNumber(value: 0)]], resolution: 400, rate: 120))
    }
}
