import Foundation

@main
struct NoteDeletion {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try NoteStore(root: root)
        defer { try? FileManager.default.removeItem(at: root) }

        let firstID = String(repeating: "a", count: 32)
        let secondID = String(repeating: "b", count: 32)
        let audio = Data("OggSfixture".utf8)
        let digest = NoteStore.digest(audio)
        let first = try store.importAudio(audio, item: .init(id: firstID, bytes: audio.count, time: 0), digest: digest)
        let second = try store.importAudio(audio, item: .init(id: secondID, bytes: audio.count, time: 0), digest: digest)

        try store.markDeleted(first)
        try store.removeDeletedFiles(firstID)
        try store.removeDeletedFiles(firstID)
        let afterDeletion = try store.restore()
        precondition(afterDeletion.map(\.id) == [secondID])
        precondition(!FileManager.default.fileExists(atPath: store.audioURL(firstID).path))
        precondition(store.wasDeleted(firstID, digest: digest))
        precondition(!store.wasDeleted(firstID, digest: String(repeating: "0", count: 64)))

        // A restart after writing the marker finishes removing both files.
        try store.markDeleted(second)
        let reopened = try NoteStore(root: root)
        let afterRestart = try reopened.restore()
        precondition(afterRestart.isEmpty)
        precondition(!FileManager.default.fileExists(atPath: reopened.audioURL(secondID).path))
        precondition(!FileManager.default.fileExists(atPath: root.appendingPathComponent(secondID + ".json").path))
        print("Deletion and recovery checks passed")
    }
}
