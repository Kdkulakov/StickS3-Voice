import Foundation

struct DiarynchyClient {
    let endpoint: URL
    let token: String
    var session: URLSession = .shared

    static func validated(_ url: String, token: String) -> DiarynchyClient? {
        guard validToken(token), url.utf8.count <= 1024,
              url.utf8.allSatisfy({ 33...126 ~= $0 }), !url.contains("\\"),
              let target = URL(string: url, encodingInvalidCharacters: false),
              target.scheme == "https", let host = target.host, !host.isEmpty,
              host.allSatisfy({ $0.isLetter || $0.isNumber || ".-".contains($0) }),
              target.user == nil, target.password == nil, target.fragment == nil,
              (1...65535).contains(target.port ?? 443) else { return nil }
        return DiarynchyClient(endpoint: target, token: token)
    }

    static func stored(_ value: String?) -> DiarynchyClient? {
        guard let value, let split = value.firstIndex(of: "\n") else { return nil }
        return validated(String(value[..<split]), token: String(value[value.index(after: split)...]))
    }

    static func validToken(_ token: String) -> Bool {
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~+/=".utf8)
        return !token.isEmpty && token.utf8.count <= 256 && token.utf8.allSatisfy(allowed.contains)
    }

    func send(_ audio: Data) async throws {
        let boundary = "StickS3-" + UUID().uuidString
        var body = Data(("--\(boundary)\r\n" +
                         "Content-Disposition: form-data; name=\"file\"; filename=\"voice.ogg\"\r\n" +
                         "Content-Type: audio/ogg\r\n\r\n").utf8)
        body.append(audio)
        body.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)
        var request = URLRequest(url: endpoint, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let response: URLResponse
        do { (_, response) = try await session.data(for: request, delegate: DiarynchyRedirectPolicy()) }
        catch { throw DiarynchyError.response }
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw DiarynchyError.response }
        guard (200..<300).contains(status) else { throw DiarynchyError.status(status) }
    }
}

enum DiarynchyError: LocalizedError {
    case response
    case status(Int)

    var errorDescription: String? {
        switch self {
        case .response: return tr("No response from Diarynchy.", "Не удалось получить ответ Diarynchy.")
        case .status(401), .status(403): return tr("Check your Diarynchy token in Settings.", "Проверьте токен Diarynchy в настройках.")
        case .status(let status): return tr("Diarynchy returned HTTP \(status).", "Diarynchy вернул ошибку HTTP \(status).")
        }
    }
}

private final class DiarynchyRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
