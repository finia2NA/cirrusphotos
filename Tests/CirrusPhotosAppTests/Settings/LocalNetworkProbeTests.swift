import XCTest
@testable import CirrusPhotosApp

final class LocalNetworkProbeTests: XCTestCase {
    private func ip(_ a: UInt32, _ b: UInt32, _ c: UInt32, _ d: UInt32) -> UInt32 { a << 24 | b << 16 | c << 8 | d }

    func testProbeTargetsAreFirstTwoHostsOfSubnetOtherThanOwnAddress() {
        let mask24 = ip(255, 255, 255, 0)
        XCTAssertEqual(LocalNetworkProbe.probeTargets(address: ip(192, 168, 1, 23), netmask: mask24),
                       [ip(192, 168, 1, 1), ip(192, 168, 1, 2)])
        XCTAssertEqual(LocalNetworkProbe.probeTargets(address: ip(192, 168, 1, 1), netmask: mask24),
                       [ip(192, 168, 1, 2), ip(192, 168, 1, 3)])
        XCTAssertEqual(LocalNetworkProbe.probeTargets(address: ip(192, 168, 1, 2), netmask: mask24),
                       [ip(192, 168, 1, 1), ip(192, 168, 1, 3)])
        XCTAssertEqual(LocalNetworkProbe.probeTargets(address: ip(10, 4, 7, 9), netmask: ip(255, 0, 0, 0)),
                       [ip(10, 0, 0, 1), ip(10, 0, 0, 2)])
    }

    func testProbeTargetsSkipSelfAssignedAndTinySubnets() {
        XCTAssertNil(LocalNetworkProbe.probeTargets(address: ip(169, 254, 3, 4), netmask: ip(255, 255, 0, 0)))
        XCTAssertNil(LocalNetworkProbe.probeTargets(address: ip(192, 168, 1, 5), netmask: ip(255, 255, 255, 255)))
        XCTAssertNil(LocalNetworkProbe.probeTargets(address: ip(192, 168, 1, 1), netmask: ip(255, 255, 255, 252)))
    }
}
