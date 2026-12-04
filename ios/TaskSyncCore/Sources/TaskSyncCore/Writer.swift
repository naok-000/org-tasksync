import Foundation

/// Writer ids and log file names (§1).
public enum Writer {
    /// Device names: 1 to 64 of A-Z a-z 0-9 _ -.
    public static func isValidDeviceName(_ s: String) -> Bool {
        (1...64).contains(s.count) && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }

    static func isValidInstall(_ s: Substring) -> Bool {
        (6...16).contains(s.count) && s.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber) }
    }

    /// Whether `s` is a writer id "<device name>@<install id>".
    public static func isValid(_ s: String) -> Bool {
        let parts = s.split(separator: "@", omittingEmptySubsequences: false)
        return parts.count == 2 && isValidDeviceName(String(parts[0])) && isValidInstall(parts[1])
    }

    /// A new writer id for `device`, with a random install id.
    public static func make(device: String) -> String {
        let chars = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        var rng = SystemRandomNumberGenerator()
        return device + "@" + String((0..<8).map { _ in chars[Int(rng.next() % UInt64(chars.count))] })
    }

    public static func deviceName(of writer: String) -> String {
        writer.split(separator: "@", maxSplits: 1).first.map(String.init) ?? writer
    }

    /// The log file an operation of `writer` with timestamp `ts` belongs to.
    public static func fileName(writer: String, ts: String) -> String {
        "\(writer).\(ts.prefix(7)).jsonl"
    }

    /// The writer of a log file name, or nil if the name is not a log file.
    public static func writer(ofFile name: String) -> String? {
        guard name.hasSuffix(".jsonl") else { return nil }
        let parts = name.dropLast(6).split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let w = parts[0].split(separator: "@", omittingEmptySubsequences: false)
        let month = Array(parts[1].utf8)
        guard w.count == 2, isValidDeviceName(String(w[0])), isValidInstall(w[1]),
              month.count == 7, month[4] == UInt8(ascii: "-"),
              month.enumerated().allSatisfy({ $0.offset == 4 || (48...57).contains($0.element) })
        else { return nil }
        return String(parts[0])
    }
}
