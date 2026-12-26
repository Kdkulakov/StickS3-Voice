import Foundation
import Security

struct GatewayProfile: Codable, Equatable, Sendable {
    let host: String
    let ca: String
    let token: String
    var deviceToken: String? = nil

    var certificate: SecCertificate? {
        let lines = ca.split(whereSeparator: \.isNewline)
        guard lines.first == "-----BEGIN CERTIFICATE-----", lines.last == "-----END CERTIFICATE-----",
              let der = Data(base64Encoded: lines.dropFirst().dropLast().joined()) else { return nil }
        return SecCertificateCreateWithData(nil, der as CFData)
    }

    static func validToken(_ token: String) -> Bool {
        token.utf8.count == 64 && token.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    var valid: Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        return host.utf8.count <= 253 && labels.count >= 2 && labels.allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
            label.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
            }
        } && ca.utf8.count <= 2000 && certificate != nil && Self.validToken(token)
    }
}

struct GatewaySettings: Codable, Sendable {
    var active: GatewayProfile?
    var draft: GatewayProfile?

    var visible: GatewayProfile? { draft ?? active }

    static func decode(_ data: Data) throws -> Self {
        let decoder = JSONDecoder()
        if let saved = try? decoder.decode(Self.self, from: data), saved.visible != nil {
            return saved
        }
        return try Self(active: decoder.decode(GatewayProfile.self, from: data))
    }

    func candidate(hostname: String, ca: String, macToken: String, deviceToken: String) throws -> GatewayProfile {
        let host = hostname.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let saved = visible?.host == host ? visible : nil
        let mac = macToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let device = deviceToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = GatewayProfile(
            host: host, ca: ca.trimmingCharacters(in: .whitespacesAndNewlines) + "\n",
            token: mac.isEmpty ? saved?.token ?? "" : mac,
            deviceToken: device.isEmpty ? saved?.deviceToken : device
        )
        guard profile.valid,
              profile.deviceToken.map({ GatewayProfile.validToken($0) && $0 != profile.token }) ?? true else {
            throw GatewayError.settings
        }
        return profile
    }
}

enum GatewayError: LocalizedError {
    case settings, credentials, locked, unavailable, uploadConflict, expired, failed, response

    var errorDescription: String? {
        switch self {
        case .settings: tr("Check the host, CA certificate and server tokens.", "Проверьте адрес, сертификат центра и токены сервера.")
        case .credentials: tr("Server rejected token. Update it in Settings.", "Сервер отклонил токен. Обновите его в настройках.")
        case .locked: tr("Server needs OpenAI and Todoist credentials.", "Сервер ждёт ключи OpenAI и Todoist.")
        case .unavailable: tr("Server temporarily unavailable.", "Сервер временно недоступен.")
        case .uploadConflict: tr("A different recording with this ID already exists.", "На сервере уже есть запись с этим ID и другой контрольной суммой.")
        case .expired: tr("Server result expired.", "Срок хранения результата на сервере истёк.")
        case .failed: tr("Server could not process the recording.", "Сервер не смог обработать запись.")
        case .response: tr("Unexpected server response.", "Сервер вернул неожиданный ответ.")
        }
    }

    var retryable: Bool { self == .unavailable }
}

final class GatewayTrust: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let host: String
    let anchor: SecCertificate

    init(host: String, anchor: SecCertificate) {
        self.host = host
        self.anchor = anchor
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              space.host.caseInsensitiveCompare(host) == .orderedSame,
              let trust = space.serverTrust,
              SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString)) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct GatewayRecording: Decodable {
    let state: String
    let sha256: String
    let transcript: String?
    let title: String?
    let points: [String]?
    let description: String?
    let noTask: Bool?
    let taskID: String?
    let sent: Bool?
}

final class GatewayClient {
    private let profile: GatewayProfile
    private let session: URLSession

    init(_ profile: GatewayProfile) throws {
        guard profile.valid, let anchor = profile.certificate else { throw GatewayError.settings }
        self.profile = profile
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 35
        config.timeoutIntervalForResource = 45
        session = URLSession(configuration: config, delegate: GatewayTrust(host: profile.host, anchor: anchor),
                             delegateQueue: nil)
    }

    deinit { session.finishTasksAndInvalidate() }

    func check(role: String, token: String? = nil) async throws {
        let data = try await request("/v1/status", token: token)
        struct Status: Decodable {
            let ready: Bool
            let role: String
        }
        guard let data, let status = try? JSONDecoder().decode(Status.self, from: data) else {
            throw GatewayError.response
        }
        guard status.role == role else { throw GatewayError.credentials }
        guard status.ready else { throw GatewayError.locked }
    }

    func recording(id: String, kind: RecordingKind, digest: String, audioURL: URL) async throws -> GatewayRecording {
        let route = "/v1/recordings/\(kind.rawValue)/\(id)"
        let data: Data?
        if let existing = try await request(route) {
            data = existing
        } else {
            data = try await request(route, upload: Data(contentsOf: audioURL), digest: digest)
        }
        guard let data, let receipt = try? JSONDecoder().decode(GatewayRecording.self, from: data) else {
            throw GatewayError.response
        }
        guard receipt.sha256 == digest else { throw GatewayError.uploadConflict }
        return receipt
    }

    private func request(_ path: String, token: String? = nil, upload: Data? = nil,
                         digest: String? = nil) async throws -> Data? {
        guard let url = URL(string: "https://" + profile.host + path) else { throw GatewayError.settings }
        var request = URLRequest(url: url)
        request.setValue("Bearer " + (token ?? profile.token), forHTTPHeaderField: "Authorization")
        if let upload, let digest {
            request.httpMethod = "PUT"
            request.httpBody = upload
            request.setValue("audio/ogg", forHTTPHeaderField: "Content-Type")
            request.setValue(digest, forHTTPHeaderField: "X-Content-SHA256")
        }
        let (body, response): (Data, URLResponse)
        do {
            (body, response) = try await session.data(for: request)
        } catch let error as URLError {
            if error.code == .cancelled && Task.isCancelled { throw CancellationError() }
            if [.cancelled, .serverCertificateHasBadDate, .serverCertificateUntrusted,
                .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .secureConnectionFailed].contains(error.code) {
                throw GatewayError.settings
            }
            throw GatewayError.unavailable
        }
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw GatewayError.response }
        switch status {
        case 200: return body
        case 404 where upload == nil: return nil
        case 401, 403: throw GatewayError.credentials
        case 409: throw GatewayError.uploadConflict
        case 408, 429, 500...599: throw GatewayError.unavailable
        default: throw GatewayError.response
        }
    }
}
