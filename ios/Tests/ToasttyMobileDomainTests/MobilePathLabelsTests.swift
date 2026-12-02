import XCTest
@testable import ToasttyMobileDomain

/// A path cut at its front drops whole folders, as on the Mac.
final class MobilePathLabelsTests: XCTestCase {
    func testAPathShortensByWholeFoldersFromTheFront() {
        XCTAssertEqual(MobilePathLabels.frontTrimmed("~/GiantThings/repos/toastty-coordinator-chat"), [
            "~/GiantThings/repos/toastty-coordinator-chat",
            ".../GiantThings/repos/toastty-coordinator-chat",
            ".../repos/toastty-coordinator-chat",
            ".../toastty-coordinator-chat",
        ])
        XCTAssertEqual(MobilePathLabels.frontTrimmed("/Users/me/"), ["/Users/me/", ".../me"])
    }

    func testAPathWithOneFolderHasOneForm() {
        XCTAssertEqual(MobilePathLabels.frontTrimmed("/tmp"), ["/tmp"])
        XCTAssertEqual(MobilePathLabels.frontTrimmed("toastty"), ["toastty"])
    }
}
