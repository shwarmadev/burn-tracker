import Foundation
@testable import BurnAccounts

extension ClaudeSwitchLog {
    /// Every line of the log. Throws on a line that does not read; empty when there is no file.
    func entries() throws -> [ClaudeSwitchLogEntry] {
        guard FileManager.default.fileExists(atPath: path.path) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try Data(contentsOf: path).split(separator: 0x0A)
            .map { try decoder.decode(ClaudeSwitchLogEntry.self, from: Data($0)) }
    }
}
