import XCTest

@testable import TaskSyncCore

final class StoreSettingsTests: XCTestCase {
    static let allTests = [
        ("testAnotherUrlOrDeviceIsAnotherClone", testAnotherUrlOrDeviceIsAnotherClone),
        ("testADeviceNameIsAFileNameEveryStoreAccepts", testADeviceNameIsAFileNameEveryStoreAccepts),
        ("testOnlyFileAndHttpsUrlsWithoutAUserAreSaved", testOnlyFileAndHttpsUrlsWithoutAUserAreSaved),
    ]

    func testAnotherUrlOrDeviceIsAnotherClone() {
        let base = StoreSettings(url: "https://example.com/a.git", device: "iphone")
        var other = base
        other.url = "https://example.com/b.git"
        XCTAssertNotEqual(base.cloneFolder, other.cloneFolder)
        other = base
        other.device = "ipad"
        XCTAssertNotEqual(base.cloneFolder, other.cloneFolder)
        other = base
        other.user = "someone"
        XCTAssertEqual(base.cloneFolder, other.cloneFolder, "the user name does not pick the clone")
    }

    /// The error `validate` throws for these settings, or nil.
    func invalid(url: String = "", device: String = "iphone") -> StoreSettings.Invalid? {
        do {
            try StoreSettings(url: url, device: device).validate()
            return nil
        } catch {
            return error as? StoreSettings.Invalid
        }
    }

    func testADeviceNameIsAFileNameEveryStoreAccepts() {
        for good in ["iphone", "a", "nao-phone_2.old", String(repeating: "x", count: 64)] {
            XCTAssertNil(invalid(device: good), good)
        }
        for bad in ["", ".hidden", "nao/phone", "nao phone", "端末", "a:b", String(repeating: "x", count: 65)] {
            XCTAssertEqual(invalid(device: bad), .device, bad)
        }
    }

    func testOnlyFileAndHttpsUrlsWithoutAUserAreSaved() {
        for good in ["", "file:///var/tasks.git", "https://example.com/tasks.git", "HTTPS://example.com/t.git"] {
            XCTAssertNil(invalid(url: good), good)
        }
        for bad in [
            "http://example.com/t.git", "ssh://example.com/t.git", "git@example.com:t.git", "/var/t.git",
            "https://", "https:///t.git", "https://example.com?@evil.example/t.git",
            "https://example.com#@evil.example/t.git", "https://example.com\\@evil.example/t.git",
            "https://example.com/t.git?x",
        ] {
            XCTAssertEqual(invalid(url: bad), .url, bad)
        }
        for bad in ["https://TOKEN@example.com/t.git", "https://me:TOKEN@example.com/t.git", "file://me@host/t.git", "https://example.com/@evil.example/t.git"] {
            XCTAssertEqual(invalid(url: bad), .userInURL, bad)
        }
    }
}
