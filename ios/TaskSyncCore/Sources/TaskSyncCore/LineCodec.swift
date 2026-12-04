import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

public enum CipherError: Error {
    case unavailable
    case invalidKey
    case authenticationFailed
}

/// Encrypts / decrypts a single log line.
public protocol LineCipher: Sendable {
    /// Returns nonce || ciphertext || tag.
    func seal(_ plaintext: Data) throws -> Data
    func open(_ sealed: Data) throws -> Data
}

#if canImport(CryptoKit)
/// ChaCha20-Poly1305 (RFC 8439), compatible with the Emacs implementation.
public struct ChaChaPolyCipher: LineCipher {
    let key: SymmetricKey

    public init(base64Key: String) throws {
        guard let data = Data(base64Encoded: base64Key.trimmingCharacters(in: .whitespacesAndNewlines)),
              data.count == 32 else { throw CipherError.invalidKey }
        key = SymmetricKey(data: data)
    }

    public static func generateKey() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }.base64EncodedString()
    }

    public func seal(_ plaintext: Data) throws -> Data {
        try ChaChaPoly.seal(plaintext, using: key).combined
    }

    public func open(_ sealed: Data) throws -> Data {
        do {
            return try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: sealed), using: key)
        } catch {
            throw CipherError.authenticationFailed
        }
    }
}
#endif

public enum LineCodec {
    static let encryptedPrefix = "E1:"

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()

    public static func encode(_ op: Op, cipher: LineCipher?) throws -> String {
        let json = try encoder.encode(op)
        guard let cipher else { return String(decoding: json, as: UTF8.self) }
        return encryptedPrefix + (try cipher.seal(json)).base64EncodedString()
    }

    /// How a line was read (§2).
    public enum Line: Equatable, Sendable {
        case op(Op)
        /// Encrypted, and no key or the wrong key.
        case undecryptable
        /// Not a v2 operation this build understands.
        case unsupported
        /// Not JSON, or written under another writer's name.
        case invalid
    }

    /// Read one line of `writer`'s log.
    public static func decode(_ line: Substring, writer: String, cipher: LineCipher?) -> Line {
        let data: Data
        if line.hasPrefix(encryptedPrefix) {
            guard let cipher,
                  let sealed = Data(base64Encoded: String(line.dropFirst(encryptedPrefix.count))),
                  let plain = try? cipher.open(sealed) else { return .undecryptable }
            data = plain
        } else {
            data = Data(line.utf8)
        }
        guard case .object(let obj)? = try? JSONDecoder().decode(JSONValue.self, from: data) else { return .invalid }
        guard Op.isValid(obj), let op = try? JSONDecoder().decode(Op.self, from: data) else { return .unsupported }
        return op.dev == writer ? .op(op) : .invalid
    }

    public struct Parsed: Sendable, Codable, Equatable {
        public var ops: [Op] = []
        public var undecryptable = 0
        public var unsupported = 0
        public var invalid = 0
        public var skipped: Int { undecryptable + unsupported + invalid }
    }

    /// Parse a whole log file of `writer`. A last line without "\n" is still being written
    /// and is ignored.
    public static func parse(_ text: String, writer: String, cipher: LineCipher?) -> Parsed {
        // "\r\n" is a single Character in Swift: make it "\n" before splitting.
        var parts = text.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
        _ = parts.popLast()
        var result = Parsed()
        for raw in parts {
            var line = raw
            if line.hasSuffix("\r") { line = line.dropLast() }
            if line.isEmpty { continue }
            switch decode(line, writer: writer, cipher: cipher) {
            case .op(let op): result.ops.append(op)
            case .undecryptable: result.undecryptable += 1
            case .unsupported: result.unsupported += 1
            case .invalid: result.invalid += 1
            }
        }
        return result
    }
}
