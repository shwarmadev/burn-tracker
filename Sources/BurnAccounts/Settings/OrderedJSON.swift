// A JSON tree that keeps key order and the exact text of every string and number, so a file
// can be edited and written back with only the edited part and the whitespace changed. Used
// to add or remove Burn's hook in Claude Code's settings.json (ClaudeHookInstallation).
import Foundation

indirect enum OrderedJSON {
    /// One key and its value. A struct, not a tuple: a labeled tuple payload in this indirect
    /// enum trips "circular reference" in Swift 6.3's per-file builds.
    struct Member {
        /// The raw JSON text, quotes included.
        var key: String
        var value: OrderedJSON
    }

    case object([Member])
    case array([OrderedJSON])
    /// A string, number, `true`, `false` or `null`, as its exact text in the file.
    case raw(String)

    /// A string value, encoded as JSON text.
    static func string(_ value: String) -> OrderedJSON {
        let data = (try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])) ?? Data("\"\"".utf8)
        return .raw(String(decoding: data, as: UTF8.self))
    }

    /// The decoded value of a raw string, or nil for anything else.
    var stringValue: String? {
        guard case .raw(let text) = self, text.hasPrefix("\"") else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed) as? String
    }

    /// The value under `key` (a plain key, decoded).
    subscript(key: String) -> OrderedJSON? {
        guard case .object(let pairs) = self else { return nil }
        return pairs.last { Self.decodedKey($0.key) == key }?.value
    }

    /// Sets or removes (nil) `key`. A new key goes last; an existing one keeps its place.
    mutating func set(_ key: String, _ value: OrderedJSON?) {
        guard case .object(var pairs) = self else { return }
        if let index = pairs.lastIndex(where: { Self.decodedKey($0.key) == key }) {
            if let value { pairs[index].value = value } else { pairs.remove(at: index) }
        } else if let value {
            pairs.append(Member(key: Self.string(key).rawText, value: value))
        }
        self = .object(pairs)
    }

    private var rawText: String {
        if case .raw(let text) = self { text } else { "" }
    }

    private static func decodedKey(_ raw: String) -> String? {
        OrderedJSON.raw(raw).stringValue
    }

    // MARK: Writing

    /// Two-space indent, `": "` after keys, empty containers as `{}` and `[]`: the layout
    /// Claude Code itself writes (JSON.stringify with an indent of 2).
    func text(indent: Int = 0) -> String {
        let inner = String(repeating: "  ", count: indent + 1)
        let outer = String(repeating: "  ", count: indent)
        switch self {
        case .raw(let text):
            return text
        case .array(let items):
            guard !items.isEmpty else { return "[]" }
            return "[\n" + items.map { inner + $0.text(indent: indent + 1) }.joined(separator: ",\n") + "\n\(outer)]"
        case .object(let pairs):
            guard !pairs.isEmpty else { return "{}" }
            return "{\n" + pairs.map { inner + $0.key + ": " + $0.value.text(indent: indent + 1) }.joined(separator: ",\n") + "\n\(outer)}"
        }
    }

    // MARK: Reading

    struct ParseError: Error {}

    /// Strict JSON (RFC 8259) only. The caller also checks the text with JSONSerialization.
    static func parse(_ text: String) throws(ParseError) -> OrderedJSON {
        var parser = Parser(bytes: Array(text.utf8))
        let value = try parser.value(depth: 0)
        parser.skipSpace()
        guard parser.index == parser.bytes.count else { throw ParseError() }
        return value
    }

    private struct Parser {
        let bytes: [UInt8]
        var index = 0

        mutating func skipSpace() {
            while index < bytes.count, [0x20, 0x0A, 0x0D, 0x09].contains(bytes[index]) { index += 1 }
        }

        mutating func value(depth: Int) throws(ParseError) -> OrderedJSON {
            guard depth < 512 else { throw ParseError() }
            skipSpace()
            guard index < bytes.count else { throw ParseError() }
            switch bytes[index] {
            case UInt8(ascii: "{"):
                index += 1
                var pairs: [Member] = []
                skipSpace()
                if index < bytes.count, bytes[index] == UInt8(ascii: "}") { index += 1; return .object(pairs) }
                while true {
                    skipSpace()
                    let key = try string()
                    skipSpace()
                    try expect(":")
                    pairs.append(Member(key: key, value: try value(depth: depth + 1)))
                    skipSpace()
                    if try endOrComma("}") { return .object(pairs) }
                }
            case UInt8(ascii: "["):
                index += 1
                var items: [OrderedJSON] = []
                skipSpace()
                if index < bytes.count, bytes[index] == UInt8(ascii: "]") { index += 1; return .array(items) }
                while true {
                    items.append(try value(depth: depth + 1))
                    skipSpace()
                    if try endOrComma("]") { return .array(items) }
                }
            case UInt8(ascii: "\""):
                return .raw(try string())
            default:
                // A number or literal: everything up to the next delimiter. JSONSerialization
                // has already checked the whole text is valid.
                let start = index
                while index < bytes.count, !Self.delimiters.contains(bytes[index]) { index += 1 }
                guard index > start else { throw ParseError() }
                return .raw(String(decoding: bytes[start..<index], as: UTF8.self))
            }
        }

        static let delimiters: Set<UInt8> = [0x20, 0x0A, 0x0D, 0x09, UInt8(ascii: ","), UInt8(ascii: "]"), UInt8(ascii: "}"), UInt8(ascii: ":")]

        /// A string token, returned as its raw text with quotes and escapes as written.
        mutating func string() throws(ParseError) -> String {
            guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else { throw ParseError() }
            let start = index
            index += 1
            while index < bytes.count {
                switch bytes[index] {
                case UInt8(ascii: "\\"): index += 2
                case UInt8(ascii: "\""):
                    index += 1
                    return String(decoding: bytes[start..<index], as: UTF8.self)
                default: index += 1
                }
            }
            throw ParseError()
        }

        mutating func expect(_ character: Unicode.Scalar) throws(ParseError) {
            guard index < bytes.count, bytes[index] == UInt8(ascii: character) else { throw ParseError() }
            index += 1
        }

        /// True at the closing bracket, false after a comma.
        mutating func endOrComma(_ close: Unicode.Scalar) throws(ParseError) -> Bool {
            guard index < bytes.count else { throw ParseError() }
            if bytes[index] == UInt8(ascii: close) { index += 1; return true }
            try expect(",")
            return false
        }
    }
}
