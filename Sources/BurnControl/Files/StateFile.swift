// The small files the service, the command and the menu app pass each other.
import BurnCore
import Foundation

enum StateFile {
    /// Nil when the file is missing or holds something else.
    static func read<Value: Decodable>(_ file: URL, as type: Value.Type = Value.self) -> Value? {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder.control.decode(type, from: $0) }
    }

    static func write(_ value: some Encodable, to file: URL) throws {
        try PrivateAtomicFile.replace(file, with: JSONEncoder.control.encode(value))
    }
}

extension JSONEncoder {
    static var control: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}

extension JSONDecoder {
    static var control: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
