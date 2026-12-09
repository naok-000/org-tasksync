import Foundation

/// Where the phone syncs (IOS.md, Store). An empty `url` means "not set up".
public struct StoreSettings: Equatable, Sendable {
    /// `file://` or `https://`.
    public var url: String
    /// Events are written as `<device>.jsonl`.
    public var device: String
    /// The HTTPS user name; empty for file URLs.
    public var user: String

    public static let defaultDevice = "iphone"

    public init(url: String = "", device: String = StoreSettings.defaultDevice, user: String = "") {
        self.url = url
        self.device = device
        self.user = user
    }

    public var isConfigured: Bool { !url.trimmingCharacters(in: .whitespaces).isEmpty }

    public var isHTTPS: Bool { url.lowercased().hasPrefix("https://") }

    /// The host an HTTPS token goes to, lowercased; nil for any other URL.
    public var httpsHost: String? {
        guard isHTTPS, let host = URLComponents(string: url)?.host?.lowercased(), !host.isEmpty else { return nil }
        return host
    }

    /// The folder of this store's clone in the cache: `<device>-<64-bit
    /// FNV-1a of the URL in hex>`, so a different URL or device is a
    /// different clone. Only the phone reads it; Swift's `hashValue` changes
    /// from launch to launch, so it cannot name a folder.
    public var cloneFolder: String {
        let safe = String(
            device.unicodeScalars.map { s -> Character in
                let c = Character(s)
                return (s.isASCII && (c.isLetter || c.isNumber)) || c == "." || c == "_" || c == "-" ? c : "_"
            })
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in url.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        return "\(safe)-" + String(format: "%016llx", hash)
    }

    /// Why Settings refuses to save a value.
    public enum Invalid: Error, Equatable {
        /// Not 1 to 64 of `A-Z a-z 0-9 . _ -`, or starting with `.`.
        case device
        /// Neither `file://` nor `https://`, not a URL, or `https://` without
        /// a host.
        case url
        /// The URL carries a user or password (`https://TOKEN@host/...`);
        /// the token belongs in the Keychain, never in the URL.
        case userInURL
    }

    /// Throws the first thing Settings must refuse. An empty URL is allowed:
    /// it means "not set up".
    public func validate() throws {
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-".unicodeScalars)
        guard (1...64).contains(device.unicodeScalars.count), !device.hasPrefix("."),
            device.unicodeScalars.allSatisfy(allowed.contains)
        else { throw Invalid.device }
        if url.isEmpty { return }
        let lower = url.lowercased()
        guard lower.hasPrefix("file://") || lower.hasPrefix("https://"), let parts = URLComponents(string: url)
        else { throw Invalid.url }
        // libgit2 reads the host after the last `@` even past a `?` or `#`,
        // where URLComponents stops, so the two could disagree on the host a
        // token is for. A git remote needs none of these characters.
        if isHTTPS, url.contains(where: { "?#\\".contains($0) }) { throw Invalid.url }
        if isHTTPS, url.contains("@") { throw Invalid.userInURL }
        if parts.user != nil || parts.password != nil { throw Invalid.userInURL }
        if isHTTPS, httpsHost == nil { throw Invalid.url }
    }
}

/// Where the sync stands, for every screen that shows it.
public enum SyncStatus: Equatable {
    case notConfigured
    case syncing
    case synced
    /// Why this attempt failed.
    case failed(String)
}
