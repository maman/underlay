import CoreBluetooth
import XCTest
@testable import Underlay

final class BluetoothTests: XCTestCase {
    private let phone = UUID(uuidString: "A1B2C3D4-E5F6-0718-293A-4B5C6D7E8F90")!
    private let advert = Data((0..<20).map { UInt8($0) })

    func testOnlyHybridServiceDataReachesLinux() {
        var adverts = HybridAdverts()
        let heard: [CBUUID: Data] = [
            CBUUID(string: "FFF9"): advert,
            CBUUID(string: "180F"): Data([0x64]),
            CBUUID(string: "FDE2"): Data(count: 21),
        ]
        XCTAssertEqual(adverts.fields(from: phone, serviceData: heard, rssi: -61, at: 0), [
            ["adv", "a1b2c3d4e5f6", "fff9", "000102030405060708090a0b0c0d0e0f10111213", "-61"],
        ])
    }

    func testRepeatsWaitASecondButNewDataGoesAtOnce() {
        var adverts = HybridAdverts()
        let fff9 = CBUUID(string: "FFF9")
        XCTAssertEqual(adverts.fields(from: phone, serviceData: [fff9: advert], rssi: -60, at: 10).count, 1)
        XCTAssertTrue(adverts.fields(from: phone, serviceData: [fff9: advert], rssi: -60, at: 10.5).isEmpty)
        var rotated = advert
        rotated[0] = 0xff
        XCTAssertEqual(adverts.fields(from: phone, serviceData: [fff9: rotated], rssi: -60, at: 10.6).count, 1)
        XCTAssertEqual(adverts.fields(from: phone, serviceData: [fff9: rotated], rssi: 99, at: 11.7).first?.last, "20")
    }
}
