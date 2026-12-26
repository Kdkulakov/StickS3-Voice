import Foundation
import Security

private final class TestKeychain: @unchecked Sendable {
    private let lock = NSLock()
    private var items = ["usb-host": Data("paired".utf8), "openai-mac": Data("openai".utf8),
                         "server-profile": Data("profile".utf8), "todoist-mac": Data("todoist".utf8)]
    private var reads: [String] = []
    private var failNextWrite = false

    func newSession() -> Secrets {
        lock.withLock { reads = [] }
        return Secrets(read: { try self.read($0, interactive: $1) },
                       write: { try self.write($0, data: $1, create: $2) })
    }

    var interactiveReads: [String] { lock.withLock { reads } }

    func failWrite() { lock.withLock { failNextWrite = true } }

    private func read(_ account: String, interactive: Bool) throws -> Data? {
        try lock.withLock {
            guard let item = items[account] else { return nil }
            if interactive { reads.append(account) }
            if account == "server-profile" && !interactive { throw StickError.keychain(errSecInteractionNotAllowed) }
            return item
        }
    }

    private func write(_ account: String, data: Data, create: Bool) throws {
        try lock.withLock {
            if failNextWrite {
                failNextWrite = false
                throw StickError.keychain(errSecAuthFailed)
            }
            precondition((items[account] == nil) == create)
            items[account] = data
        }
    }
}

@main struct KeychainMigrationTest {
    static func main() async throws {
        let fixture = TestKeychain()
        let migration = fixture.newSession()
        let saved = try await migration.load()
        precondition(saved[.pairing] == "paired" && saved[.openAI] == "openai" && saved[.todoist] == "todoist")
        precondition(saved[.gateway] == nil && saved.pending == [.gateway])
        precondition(fixture.interactiveReads == ["usb-host"])

        let session = fixture.newSession()
        async let first = session.load()
        async let second = session.load()
        _ = try await (first, second)
        precondition(fixture.interactiveReads == [Secrets.account])

        fixture.failWrite()
        do {
            _ = try await session.restore(.gateway)
            preconditionFailure("The failed write must be reported.")
        } catch StickError.keychain(errSecAuthFailed) {}
        let pending = try await session.load()
        precondition(pending[.gateway] == nil && pending.pending == [.gateway])

        let restored = try await session.restore(.gateway)
        precondition(restored == "profile")
        try await session.set(.openAI, "updated")
        try await session.set(.todoist, "updated too")
        let reopened = try await fixture.newSession().load()
        precondition(reopened[.pairing] == "paired" && reopened[.gateway] == "profile")
        precondition(reopened[.openAI] == "updated" && reopened[.todoist] == "updated too")
        precondition(reopened.pending.isEmpty && fixture.interactiveReads == [Secrets.account])
        print("Keychain migration, recovery, and single credential read per session verified.")
    }
}
