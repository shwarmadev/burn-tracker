// The request queue: one claim and one answer per request, whatever file someone leaves in it.
import Foundation
import Testing
@testable import BurnControl

func scratch() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "burn-control-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Suite struct QueueTests {
    @Test func submitClaimAnswerTake() throws {
        let queue = ControlQueue(directory: try scratch())
        // Whole seconds: the files store ISO 8601 dates, which drop fractions.
        let request = ControlRequest(action: .switchCodex, account: "a@b.c", createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        try queue.submit(request)
        let claimed = queue.claim()
        #expect(claimed == [request])
        #expect(queue.claim().isEmpty, "a request is handed out once")
        #expect(queue.orphans() == [request], "claimed and unanswered")
        #expect(queue.takeResponse(id: request.id) == nil)
        try queue.answer(ControlResponse(id: request.id, ok: true, message: "done"))
        #expect(queue.orphans().isEmpty)
        #expect(queue.takeResponse(id: request.id) == ControlResponse(id: request.id, ok: true, message: "done"))
        #expect(queue.takeResponse(id: request.id) == nil, "reading the answer removes it")
    }

    /// The answer's path is built from the request's `id`, so only a UUID equal to the file's name
    /// is taken. Anything else is dropped unrun, like a malformed request, and answers nowhere.
    @Test func anIdThatIsNotItsFilesUUIDIsDropped() throws {
        let directory = try scratch()
        let queue = ControlQueue(directory: directory)
        try queue.prepare()
        let good = ControlRequest(action: .refresh, createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        try queue.submit(good)
        let other = UUID().uuidString
        let planted: [(file: String, id: String)] = [
            ("\(UUID().uuidString).json", "../../escape"),
            ("\(UUID().uuidString).json", other),
            ("not-a-uuid.json", "not-a-uuid"),
        ]
        for (file, id) in planted {
            let request = ControlRequest(id: id, action: .refresh)
            try JSONEncoder.control.encode(request).write(to: queue.requests.appending(path: file))
        }
        #expect(queue.claim() == [good])
        #expect(try FileManager.default.contentsOfDirectory(atPath: queue.claimed.path) == ["\(good.id).json"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: queue.requests.path).isEmpty)

        // A claimed file left by a crash is held to the same rule before its orphan answer.
        try JSONEncoder.control.encode(ControlRequest(id: "../../escape", action: .refresh))
            .write(to: queue.claimed.appending(path: "\(UUID().uuidString).json"))
        #expect(queue.orphans() == [good])
        #expect(!FileManager.default.fileExists(atPath: directory.deletingLastPathComponent().appending(path: "escape.json").path))
    }

    @Test func withdrawBeforeClaimStopsItRunning() throws {
        let queue = ControlQueue(directory: try scratch())
        let request = ControlRequest(action: .refresh)
        try queue.submit(request)
        #expect(queue.withdraw(id: request.id))
        #expect(queue.claim().isEmpty)
    }

    @Test func withdrawAfterClaimSaysItWasTaken() throws {
        let queue = ControlQueue(directory: try scratch())
        let request = ControlRequest(action: .refresh)
        try queue.submit(request)
        _ = queue.claim()
        #expect(!queue.withdraw(id: request.id))
    }

    @Test func claimsOldestFirst() throws {
        let queue = ControlQueue(directory: try scratch())
        let now = Date()
        let later = ControlRequest(action: .refresh, createdAt: now)
        let earlier = ControlRequest(action: .recheckCodexSessions, createdAt: now.addingTimeInterval(-10))
        try queue.submit(later)
        try queue.submit(earlier)
        #expect(queue.claim().map(\.id) == [earlier.id, later.id])
    }

    @Test func foldersArePrivate() throws {
        let directory = try scratch().appending(path: "control")
        try ControlQueue(directory: directory).prepare()
        for folder in ["", "requests", "claimed", "responses", "signin"] {
            let attributes = try FileManager.default.attributesOfItem(atPath: directory.appending(path: folder).path)
            #expect((attributes[.posixPermissions] as? Int) == 0o700, "\(folder)")
        }
    }

    @Test func expiry() {
        let now = Date()
        #expect(!ControlQueue.isExpired(ControlRequest(action: .refresh, createdAt: now.addingTimeInterval(-34)), now: now))
        #expect(ControlQueue.isExpired(ControlRequest(action: .refresh, createdAt: now.addingTimeInterval(-36)), now: now))
    }

    @Test func pasteCodeIsOnTheWireOnlyWhenAsked() throws {
        let createdAt = Date(timeIntervalSince1970: 1_800_000_000)
        let plain = String(decoding: try JSONEncoder.control.encode(ControlRequest(action: .reauthClaude, account: "a@example.com", createdAt: createdAt)), as: UTF8.self)
        #expect(!plain.contains("pasteCode"), "an older service reads a plain request unchanged")
        let asked = ControlRequest(action: .reauthClaude, account: "a@example.com", createdAt: createdAt, pasteCode: true)
        let data = try JSONEncoder.control.encode(asked)
        #expect(String(decoding: data, as: UTF8.self).contains(#""pasteCode" : true"#))
        #expect(try JSONDecoder.control.decode(ControlRequest.self, from: data) == asked)
    }
}

@Suite struct LeftoverTests {
    @Test func orphanAnsweredThenCleared() throws {
        let directory = try scratch()
        let queue = ControlQueue(directory: directory)
        let request = ControlRequest(action: .addCodex, createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        try queue.submit(request)
        _ = queue.claim()
        try Data("junk".utf8).write(to: directory.appending(path: "claimed/junk.json"))
        #expect(queue.orphans() == [request], "the unreadable file is not an orphan")
        try queue.answer(ControlResponse(id: request.id, ok: false, message: "stopped"))
        queue.removeLeftovers(now: Date())
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.appending(path: "claimed").path).isEmpty)
        #expect(queue.takeResponse(id: request.id)?.message == "stopped", "a fresh answer is kept")
    }

    @Test func oldAnswersRemoved() throws {
        let queue = ControlQueue(directory: try scratch())
        try queue.prepare()
        try queue.answer(ControlResponse(id: "old", ok: true, message: "x"))
        queue.removeLeftovers(now: Date().addingTimeInterval(2 * 24 * 60 * 60))
        #expect(queue.takeResponse(id: "old") == nil)
    }

    @Test func signInLeftoversRemoved() throws {
        let directory = try scratch()
        let queue = ControlQueue(directory: directory)
        try queue.prepare()
        let leftover = directory.appending(path: "signin/\(UUID().uuidString).url")
        try Data("https://claude.example/x".utf8).write(to: leftover)
        #expect(mkfifo(directory.appending(path: "signin/\(UUID().uuidString).code").path, 0o600) == 0)
        queue.removeLeftovers(now: Date())
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.appending(path: "signin").path).isEmpty)
    }
}
