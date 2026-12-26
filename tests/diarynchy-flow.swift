import Foundation

private final class WebhookFixture: URLProtocol {
    static let url = URL(string: "https://example.org/upload")!
    static let audio = Data("OggS\u{0}fixture".utf8)
    static let token = "fixture_token"

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        precondition(request.url == Self.url && request.httpMethod == "POST")
        let auth = request.value(forHTTPHeaderField: "Authorization")
        precondition(auth == "Bearer fixture_token" || auth == "Bearer rejected")
        let contentType = request.value(forHTTPHeaderField: "Content-Type")!
        let prefix = "multipart/form-data; boundary="
        precondition(contentType.hasPrefix(prefix))
        let boundary = contentType.dropFirst(prefix.count)
        var expected = Data(("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"voice.ogg\"\r\n" +
                             "Content-Type: audio/ogg\r\n\r\n").utf8)
        expected.append(Self.audio)
        expected.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 256)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                precondition(count >= 0)
                if count == 0 { break }
                body.append(contentsOf: buffer.prefix(count))
            }
        }
        precondition(body == expected)
        let status = auth == "Bearer rejected" ? 503 : 204
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@main struct DiarynchyFlow {
    static func main() async throws {
        for domain in ["app.diarynchy.com", "api.diarynchy.com"] {
            let address = "https://\(domain)/fixture/voice"
            let client = DiarynchyClient.stored(address + "\n" + WebhookFixture.token)
            precondition(client?.endpoint.absoluteString == address)
        }
        for invalid in ["http://example.org", "https://user@example.org", "https://example.org/#secret", ""] {
            precondition(DiarynchyClient.validated(invalid, token: WebhookFixture.token) == nil)
        }
        precondition(DiarynchyClient.stored("legacyToken") == nil)
        precondition(DiarynchyClient.stored("https://example.org/upload\nfixture_token")?.endpoint == WebhookFixture.url)
        precondition(DiarynchyClient.validToken(WebhookFixture.token))
        precondition(!DiarynchyClient.validToken("invalid\r\ntoken"))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WebhookFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try NoteStore(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let audio = WebhookFixture.audio
        let digest = NoteStore.digest(audio)
        let item = USBResponse.Item(id: String(repeating: "a", count: 32), bytes: audio.count, time: 0, kind: .diarynchy)
        var note = try store.importAudio(audio, item: item, digest: digest)
        precondition(note.diarynchyUSBPending == true && note.diarynchySentAt == nil)
        precondition(store.existing(item, digest: digest)?.isDiarynchy == true)

        note.diarynchyUSBPending = nil
        do {
            try await DiarynchyClient(endpoint: WebhookFixture.url, token: "rejected", session: session).send(audio)
            preconditionFailure("HTTP 503 must remain retryable")
        } catch DiarynchyError.status(503) {}
        note.diarynchyRetryAt = Date().addingTimeInterval(15)
        note.diarynchyAttempts = 1
        try store.save(note)
        let reopened = try NoteStore(root: root)
        let waiting = try reopened.restore().first
        precondition(waiting?.diarynchyAttempts == 1 && waiting?.diarynchySentAt == nil)

        try await DiarynchyClient(endpoint: WebhookFixture.url, token: WebhookFixture.token, session: session).send(audio)
        note.diarynchySentAt = Date()
        note.diarynchyRetryAt = nil
        note.diarynchyAttempts = nil
        try store.save(note)
        let delivered = try reopened.restore().first
        precondition(delivered?.diarynchySentAt != nil && delivered?.diarynchyRetryAt == nil)
        print("Diarynchy multipart, HTTP status, and queue persistence verified.")
    }
}
