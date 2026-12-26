import Foundation

private final class TodoistStub: URLProtocol {
    static let account = "account-1"
    static var commandID = ""
    static var posts = 0
    static var errorStatus: Int?
    static var noTask = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if request.url?.host == "api.openai.com" {
            precondition(request.url?.path == "/v1/responses")
            let title: Any = Self.noTask ? NSNull() : "Позвонить врачу"
            let inner = try! JSONSerialization.data(withJSONObject: ["title": title, "description": "C++ & справка"])
            respond(200, ["status": "completed", "output": [["content": [[
                "type": "output_text", "text": String(decoding: inner, as: UTF8.self),
            ]]]]])
            return
        }
        precondition(request.url?.absoluteString == "https://api.todoist.com/api/v1/sync")
        precondition(request.httpMethod == "POST")
        precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
        if let status = Self.errorStatus {
            respond(status, [:])
            return
        }
        var parts = URLComponents()
        parts.percentEncodedQuery = String(decoding: body(), as: UTF8.self)
        let form = Dictionary(uniqueKeysWithValues: (parts.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        if form["resource_types"] == "[\"user\"]" {
            precondition(form["sync_token"] == "*" && form["commands"] == nil)
            respond(200, ["user": ["id": Self.account]])
            return
        }
        let commands = try! JSONSerialization.jsonObject(with: Data(form["commands"]!.utf8)) as! [[String: Any]]
        let command = commands[0]
        let id = command["uuid"] as! String
        let temporary = command["temp_id"] as! String
        let args = command["args"] as! [String: String]
        precondition(commands.count == 1 && command["type"] as? String == "item_add")
        precondition(args == ["content": "Позвонить врачу", "description": "C++ & справка"])
        Self.posts += 1
        if Self.posts == 1 {
            Self.commandID = id
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        } else {
            precondition(id == Self.commandID)
            respond(200, ["sync_status": [id: "ok"], "temp_id_mapping": [temporary: "6X7rM99"]])
        }
    }

    override func stopLoading() {}

    private func body() -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while case let size = stream.read(&buffer, maxLength: buffer.count), size > 0 {
            data.append(contentsOf: buffer.prefix(size))
        }
        return data
    }

    private func respond(_ status: Int, _ object: [String: Any]) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status,
                                       httpVersion: nil, headerFields: ["Retry-After": "7"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: object))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@main
struct TodoistTests {
    static func main() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TodoistStub.self]
        let session = URLSession(configuration: config)
        let todoist = TodoistClient(token: "test-token", session: session)
        let account = try await todoist.accountID()
        precondition(account == TodoistStub.account)

        let openAI = OpenAIClient(key: "test-openai", session: session)
        TodoistStub.noTask = true
        let empty = try await openAI.todoistDraft("Просто тишина.")
        precondition(empty.taskContent == nil)
        TodoistStub.noTask = false
        let draft = try await openAI.todoistDraft("Позвонить врачу. Спросить про C++ и справку.")

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try NoteStore(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let audio = Data("OggSfixture".utf8)
        let digest = NoteStore.digest(audio)
        let diaryID = String(repeating: "a", count: 32)
        let taskID = String(repeating: "b", count: 32)
        let legacyList = Data("""
        {"seq":1,"ok":true,"notes":[{"id":"\(diaryID)","bytes":\(audio.count),"time":0}]}
        """.utf8)
        let legacy = try JSONDecoder().decode(USBResponse.self, from: legacyList).notes![0]
        let diary = try store.importAudio(audio, item: legacy, digest: digest)
        precondition(!diary.isTodoist)
        var task = try store.importAudio(audio, item: .init(id: taskID, bytes: audio.count, time: 0, kind: .todoist),
                                         digest: digest)
        task.todoist = TodoistDelivery(content: draft.taskContent!, description: draft.description,
                                       commandID: UUID(), temporaryID: UUID(), accountID: account)
        try store.save(task)
        do {
            _ = try await todoist.add(task.todoist!)
            preconditionFailure("Expected lost response")
        } catch TodoistError.temporary { }

        let restarted = try NoteStore(root: root).restore()
        precondition(restarted.count == 2)
        let restored = restarted.first(where: { $0.isTodoist })!
        let created = try await todoist.add(restored.todoist!)
        precondition(created == "6X7rM99" && TodoistStub.posts == 2)

        TodoistStub.errorStatus = 401
        do {
            _ = try await todoist.accountID()
            preconditionFailure("Expected token rejection")
        } catch TodoistError.authentication { }
        TodoistStub.errorStatus = 429
        do {
            _ = try await todoist.add(restored.todoist!)
            preconditionFailure("Expected retry")
        } catch TodoistError.temporary(let delay) {
            precondition(delay == 7)
        }
        print("Todoist account, draft, storage and idempotent retry checks passed")
    }
}
