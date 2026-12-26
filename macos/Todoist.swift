import Foundation

struct TodoistDraft: Codable {
    let title: String?
    let description: String

    var taskContent: String? {
        guard let title else { return nil }
        let content = title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return content.isEmpty ? nil : String(content.prefix(500))
    }
}

struct TodoistDelivery: Codable {
    let content: String
    let description: String
    let commandID: UUID
    let temporaryID: UUID
    var accountID: String?
    var sentAt: Date?
    var taskID: String?
    var attempts = 0

    var link: URL { Self.link(for: taskID) }

    static func link(for taskID: String?) -> URL {
        guard let taskID, !taskID.isEmpty,
              taskID.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }) else {
            return URL(string: "https://app.todoist.com/app/inbox")!
        }
        return URL(string: "https://app.todoist.com/app/task/")!.appendingPathComponent(taskID)
    }
}

enum TodoistError: LocalizedError {
    case authentication, accountChanged, temporary(TimeInterval?), rejected

    var errorDescription: String? {
        switch self {
        case .authentication: return tr("Todoist rejected token. Check Settings.", "Todoist отклонил токен. Проверьте его в настройках.")
        case .accountChanged: return tr("Reconnect the original Todoist account to retry.", "Чтобы повторить отправку, подключите исходный аккаунт Todoist.")
        case .temporary: return tr("Todoist temporarily unavailable.", "Todoist временно недоступен.")
        case .rejected: return tr("Todoist rejected the task.", "Todoist не принял задачу.")
        }
    }
}

struct TodoistClient {
    let token: String
    var session: URLSession = .shared
    private static let endpoint = URL(string: "https://api.todoist.com/api/v1/sync")!

    func accountID() async throws -> String {
        struct Profile: Decodable { let id: String }
        struct Result: Decodable { let user: Profile }
        let response = try await sync([("sync_token", "*"), ("resource_types", "[\"user\"]")])
        guard let account = try? JSONDecoder().decode(Result.self, from: response).user.id,
              !account.isEmpty else { throw TodoistError.rejected }
        return account
    }

    func add(_ delivery: TodoistDelivery) async throws -> String? {
        struct Command: Encodable {
            struct Arguments: Encodable {
                let content: String
                let description: String
            }
            let type = "item_add"
            let uuid: String
            let temp_id: String
            let args: Arguments
        }
        struct Result: Decodable {
            let sync_status: [String: Status]
            let temp_id_mapping: [String: String]?
        }
        let command = Command(uuid: delivery.commandID.uuidString.lowercased(),
                              temp_id: delivery.temporaryID.uuidString.lowercased(),
                              args: .init(content: delivery.content, description: delivery.description))
        let commands = String(decoding: try JSONEncoder().encode([command]), as: UTF8.self)
        let response = try await sync([("commands", commands)])
        guard let result = try? JSONDecoder().decode(Result.self, from: response),
              let status = result.sync_status[command.uuid] else {
            throw TodoistError.temporary(nil)
        }
        switch status {
        case .ok: return result.temp_id_mapping?[command.temp_id]
        case let .failure(code, retry):
            throw Self.error(code, retryAfter: retry)
        }
    }

    private enum Status: Decodable {
        case ok
        case failure(Int, TimeInterval?)

        init(from decoder: Decoder) throws {
            struct ErrorResult: Decodable {
                struct Extra: Decodable { let retry_after: TimeInterval? }
                let http_code: Int?
                let error_extra: Extra?
            }
            let value = try decoder.singleValueContainer()
            if (try? value.decode(String.self)) == "ok" {
                self = .ok
            } else {
                let error = try value.decode(ErrorResult.self)
                self = .failure(error.http_code ?? 400, error.error_extra?.retry_after)
            }
        }
    }

    private static func error(_ status: Int, retryAfter: TimeInterval?) -> TodoistError {
        switch status {
        case 401, 403: return .authentication
        case 408, 429, 500...599: return .temporary(retryAfter)
        default: return .rejected
        }
    }

    private func sync(_ fields: [(String, String)]) async throws -> Data {
        var form = URLComponents()
        form.queryItems = fields.map { URLQueryItem(name: $0.0, value: $0.1) }
        // URLComponents leaves literal plus signs unescaped, but forms decode them as spaces.
        let body = form.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B") ?? ""
        var request = URLRequest(url: Self.endpoint, timeoutInterval: 25)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = Data(body.utf8)
        let result: (Data, URLResponse)
        do { result = try await session.data(for: request) }
        catch {
            if Task.isCancelled { throw error }
            throw TodoistError.temporary(nil)
        }
        guard let http = result.1 as? HTTPURLResponse else { throw TodoistError.temporary(nil) }
        guard (200...299).contains(http.statusCode) else {
            let delay = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
            throw Self.error(http.statusCode, retryAfter: delay)
        }
        return result.0
    }
}
