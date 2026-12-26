import XCTest

/// Parsing and saved-data compatibility for profiles.
final class ProfileTests: XCTestCase {
    func testServerAddresses() {
        XCTAssertEqual(VPNProfile.address("vpn.example.com"), "https://vpn.example.com")
        XCTAssertEqual(VPNProfile.address("  https://vpn.example.com:8443/staff \n"), "https://vpn.example.com:8443/staff")
        XCTAssertEqual(VPNProfile.address("2001:db8::1"), "https://[2001:db8::1]")
    }

    /// Anything that could send the login somewhere unintended, or in the clear.
    func testRejectedServerAddresses() {
        for address in ["", "http://vpn.example.com", "ftp://vpn.example.com", "https://user@vpn.example.com",
                        "https://user:secret@vpn.example.com", "https://vpn.example.com/?a=1",
                        "https://vpn.example.com/#x", "vpn example.com", "vpn.example.com:0",
                        "vpn.example.com:65536"] {
            XCTAssertNil(VPNProfile.address(address), address)
        }
    }

    func testSubnets() {
        XCTAssertEqual(VPNSubnet("10.1.2.3/16")?.address, "10.1.0.0")
        XCTAssertEqual(VPNSubnet("10.1.2.3")?.prefix, 32)
        XCTAssertEqual(VPNSubnet("2001:db8:1:2::5/48")?.address, "2001:db8:1::")
        XCTAssertEqual(VPNSubnet("2001:db8::5")?.prefix, 128)
        XCTAssertEqual(VPNSubnet("192.0.2.1/0")?.address, "0.0.0.0")
        for text in ["", "/24", "10.0.0.0/33", "2001:db8::/129", "10.0.0/8", "example.com", "10.0.0.0/8/8", "10.0.0.0/-1"] {
            XCTAssertNil(VPNSubnet(text), text)
        }
    }

    func testChosenNetworksMustAllBeValid() {
        var routing = VPNProfile.Routing(custom: true, networks: "10.0.0.0/8, 192.168.0.0/16")
        XCTAssertEqual(routing.routes?.count, 2)
        XCTAssertTrue(routing.isValid)
        routing.networks = "10.0.0.0/8 nonsense"
        XCTAssertNil(routing.routes)
        XCTAssertFalse(routing.isValid)
        routing.networks = ""
        XCTAssertFalse(routing.isValid)
        routing.mode = .automatic
        XCTAssertTrue(routing.isValid)
    }

    /// Profiles saved before mainland China mode have no key for it and must still load.
    func testRoutingSavedByEarlierVersionsStillLoads() throws {
        let saved = Data(#"{"custom":true,"networks":"10.0.0.0/8","vpnDNS":false}"#.utf8)
        let routing = try JSONDecoder().decode(VPNProfile.Routing.self, from: saved)
        XCTAssertEqual(routing.mode, .selectedNetworks)
        XCTAssertEqual(routing.networks, "10.0.0.0/8")
        XCTAssertFalse(routing.vpnDNS)
    }

    func testRoutingModeSurvivesSaving() throws {
        for mode in VPNProfile.Routing.Mode.allCases {
            var routing = VPNProfile.Routing()
            routing.mode = mode
            let loaded = try JSONDecoder().decode(VPNProfile.Routing.self, from: JSONEncoder().encode(routing))
            XCTAssertEqual(loaded.mode, mode)
        }
    }

    func testProfileSurvivesSaving() throws {
        var profile = VPNProfile(name: "Work", server: "https://vpn.example.com")
        profile.routing.mode = .mainlandChinaDirect
        profile.advanced.sni = "front.example.com"
        profile.batch = .silent
        let loaded = try JSONDecoder().decode(VPNProfile.self, from: JSONEncoder().encode(profile))
        XCTAssertEqual(loaded, profile)
    }
}
