import Foundation

private final class OpenAIStub: URLProtocol, @unchecked Sendable {
    struct Reply {
        let status: Int
        let body: String
        var path = "/v1/audio/transcriptions"
        var model = "gpt-transcribe"
    }

    private static let lock = NSLock()
    private static var replies: [Reply] = []
    static func arrange(_ next: [Reply]) {
        lock.lock()
        replies = next
        lock.unlock()
    }
    static func verifyEmpty() {
        lock.lock()
        defer { lock.unlock() }
        precondition(replies.isEmpty, "Expected requests were missing")
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        precondition(!Self.replies.isEmpty, "Unexpected API request")
        let reply = Self.replies.removeFirst()
        Self.lock.unlock()

        precondition(request.httpMethod == "POST")
        precondition(request.url?.host == "api.openai.com" && request.url?.path == reply.path)
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream, body.isEmpty {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(contentsOf: buffer.prefix(count))
            }
        }
        let content = String(decoding: body, as: UTF8.self)
        precondition(content.contains(reply.model))
        if reply.path.hasSuffix("transcriptions") {
            precondition(content.contains("response_format") && content.contains("audio/wav"))
        }
        if reply.status == 0 {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil,
                                       headerFields: ["x-request-id": "req_sticks3_test"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main
struct RunProbeTests {
    static func main() async throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [OpenAIStub.self]
        let api = OpenAIClient(key: "test-only", session: URLSession(configuration: cfg))
        let before = Date(timeIntervalSince1970: 1_800_000_000)
        let retirement = Date(timeIntervalSince1970: 1_803_600_000)

        func transcribe(at date: Date = Date(timeIntervalSince1970: 1_800_000_000)) async throws -> String {
            try await api.transcribe(Data("RIFF-test".utf8), filename: "probe.wav", mediaType: "audio/wav", date: date).model
        }

        let success = OpenAIStub.Reply(status: 200, body: #"{"text":"StickS3 test"}"#)
        let missing = OpenAIStub.Reply(status: 404, body: #"{"error":{"code":"model_not_found","message":"private text"}}"#)
        let alternate = OpenAIStub.Reply(status: 200, body: success.body, model: "gpt-4o-mini-transcribe")

        OpenAIStub.arrange([success])
        let primary = try await transcribe(at: before)
        precondition(primary == "gpt-transcribe")
        OpenAIStub.verifyEmpty()

        OpenAIStub.arrange([missing, alternate])
        let fallback = try await transcribe(at: before)
        precondition(fallback == "gpt-4o-mini-transcribe")
        OpenAIStub.verifyEmpty()

        for (status, code) in [(401, "invalid_api_key"), (403, "forbidden"), (404, "not_found"),
                               (429, "insufficient_quota"), (429, "rate_limit_exceeded"), (0, "network")] {
            OpenAIStub.arrange([.init(status: status, body: "{\"error\":{\"code\":\"\(code)\"}}")])
            do { _ = try await transcribe(); preconditionFailure("Unexpected success") }
            catch let error as APIDiagnostic {
                precondition(error.stage == "transcription" && error.code == code)
                precondition(error.status == (status == 0 ? nil : status))
                if status != 0 { precondition(error.requestID == "req_sticks3_test") }
            }
            OpenAIStub.verifyEmpty()
        }

        OpenAIStub.arrange([missing])
        do { _ = try await transcribe(at: retirement); preconditionFailure("Fallback ran after retirement") }
        catch let error as APIDiagnostic {
            precondition(error.code == "model_not_found" && !error.details.contains("private text"))
        }
        OpenAIStub.verifyEmpty()

        OpenAIStub.arrange([.init(status: 200, body: #"{"status":"completed","output":[{"content":[{"type":"output_text","text":"{\"title\":\"StickS3\",\"points\":[\"Test\"]}"}]}]}"#,
                                 path: "/v1/responses", model: "gpt-5.4-mini")])
        let summary = try await api.summarize("StickS3 test")
        precondition(summary.title == "StickS3" && summary.points == ["Test"])
        OpenAIStub.verifyEmpty()
        print("OpenAI request tests passed")
    }
}
