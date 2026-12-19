import Foundation
import Testing

@Suite struct AvailabilityTests {
    @Test func sameplatformIsPrimary() {
        #expect(Availability.of(build: .ios, viewer: .ios) == .primary)
        #expect(Availability.of(build: .macos, viewer: .macos) == .primary)
    }

    @Test func iosBuildOnAMacIsSecondary() {
        #expect(Availability.of(build: .ios, viewer: .macos) == .secondary)
    }

    @Test func macBuildOnAPhoneIsUnavailable() {
        #expect(Availability.of(build: .macos, viewer: .ios) == .unavailable)
    }

    @Test func unknownPlatformKeepsItsNormalAction() {
        #expect(Availability.of(build: nil, viewer: .ios) == .primary)
    }
}

@Suite struct LoginLinkTests {
    @Test func parsesAFullLink() throws {
        let link = try #require(LoginLink("  https://shelf.hakobs.com/login/shelf_link_abc123 \n"))
        #expect(link.origin.absoluteString == "https://shelf.hakobs.com")
        #expect(link.secret == "shelf_link_abc123")
    }

    @Test func keepsAPort() throws {
        let link = try #require(LoginLink("http://localhost:8787/login/shelf_link_x"))
        #expect(link.origin.absoluteString == "http://localhost:8787")
    }

    @Test func refusesOtherText() {
        #expect(LoginLink("shelf_link_abc") == nil)
        #expect(LoginLink("https://shelf.hakobs.com/apps/x") == nil)
        #expect(LoginLink("https://shelf.hakobs.com/login/notalink") == nil)
        #expect(LoginLink("ftp://shelf.hakobs.com/login/shelf_link_a") == nil)
        #expect(LoginLink("") == nil)
    }
}

@Suite struct DecodingTests {
    @Test func decodesABuildAsTheServerSendsIt() throws {
        let json = """
        {"id":"01A","app":"x","channel":"dev","platform":"ios","version":"1.0","build":"7","bundle_id":"a.b","branch":null,"commit":"abc1234",
         "notes":null,"size":2048,"sha256":"00","filename":"App.ipa","created_at":1700000000,
         "download_url":"https://shelf.test/dl/1/App.ipa","install_url":"itms-services://?action=download-manifest&url=https%3A%2F%2Fshelf.test%2Fm"}
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let build = try decoder.decode(ShelfBuild.self, from: Data(json.utf8))
        #expect(build.build == "7")
        #expect(build.buildPlatform == .ios)
        #expect(build.installUrl?.scheme == "itms-services")
        #expect(build.branch == nil)
    }
}
