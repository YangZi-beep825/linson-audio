import CryptoKit
import Foundation
import Security

struct NASBackupEndpoint: Codable, Equatable, Sendable {
    let url: URL

    init(_ text: String) throws {
        let address = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard address.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              !address.contains("\\"),
              var parts = URLComponents(string: address),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true else {
            throw NASBackupFailure.invalidAddress
        }
        let canonicalHost = Self.canonicalHost(host)
        guard !canonicalHost.isEmpty, !canonicalHost.hasSuffix(".") else { throw NASBackupFailure.invalidAddress }
        parts.scheme = "https"
        parts.host = canonicalHost
        if parts.port == 443 { parts.port = nil }
        if parts.path.isEmpty { parts.path = "/" }
        guard let url = parts.url, url.host() != nil else { throw NASBackupFailure.invalidAddress }
        self.url = url
    }

    var id: String { NASBackupReceipt.sha256(Data(url.absoluteString.utf8)) }

    static func canonicalHost(_ host: String) -> String {
        (host.hasSuffix(".") ? String(host.dropLast()) : host).lowercased()
    }
}

struct NASBackupSegmentID: Codable, Equatable, Sendable {
    let recording: String
    let segment: String

    init?(recording: String, index: Int) {
        guard let uuid = UUID(uuidString: recording), index >= 0, index <= Int32.max else { return nil }
        self.recording = uuid.uuidString.lowercased()
        self.segment = String(format: "%03d", index)
    }

    var filename: String { "\(segment).m4a" }
    var storageID: String { "\(recording)-\(segment)" }
}

struct NASBackupReceipt: Codable, Equatable, Sendable {
    let recordingID: String
    let segmentID: String
    let sha256: String

    enum CodingKeys: String, CodingKey {
        case recordingID = "recording_id"
        case segmentID = "segment_id"
        case sha256
    }

    init(segment: NASBackupSegmentID, audio: Data) {
        recordingID = segment.recording
        segmentID = segment.segment
        sha256 = Self.sha256(audio)
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

enum NASBackupFailure: Codable, Equatable, Error, Sendable {
    case invalidAddress, invalidKey, missingKey, keychainLocked, keychain, storage
    case offline, network, tls, redirected, http(Int), awaitingReadback, invalidReceipt, unreadableSegment, localAudioMismatch

    var needsManualRetry: Bool {
        switch self {
        case .http(400), .http(409), .http(413), .http(415), .http(422), .unreadableSegment:
            true
        default:
            false
        }
    }

    var isConnectionFailure: Bool {
        switch self {
        case .awaitingReadback, .invalidReceipt, .unreadableSegment:
            false
        case .http(let status):
            !needsManualRetry && status != 408
        default:
            true
        }
    }

    static func networkError(_ error: Error) -> Self {
        switch (error as? URLError)?.code {
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
            .offline
        case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .appTransportSecurityRequiresSecureConnection,
             .clientCertificateRejected, .clientCertificateRequired, .userCancelledAuthentication, .cancelled:
            .tls
        default:
            .network
        }
    }
}

struct NASBackupClient: Sendable {
    private static let maxReceiptSize = 16_384
    private let pinnedHosts: [String: String]

    init(pinnedHosts: [String: String] = [:]) {
        self.pinnedHosts = pinnedHosts
    }

    struct VerifiedReceipt: Sendable {
        let endpoint: NASBackupEndpoint
        let receipt: NASBackupReceipt
        let transport: String

        fileprivate init(endpoint: NASBackupEndpoint, receipt: NASBackupReceipt, transport: String = "https") {
            self.endpoint = endpoint
            self.receipt = receipt
            self.transport = transport
        }
    }

    func upload(to endpoint: NASBackupEndpoint, key: String, segment: NASBackupSegmentID,
                audio: Data, expected: NASBackupReceipt) async throws -> VerifiedReceipt {
        guard try NASBackupEndpoint(endpoint.url.absoluteString) == endpoint else {
            throw NASBackupFailure.invalidAddress
        }
        guard !audio.isEmpty, NASBackupReceipt(segment: segment, audio: audio) == expected else {
            throw NASBackupFailure.unreadableSegment
        }
        let boundary = "Jotto-\(UUID().uuidString)"
        var request = URLRequest(url: endpoint.url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var body = Data()
        for (name, value) in [("recording_id", expected.recordingID), ("segment_id", expected.segmentID),
                              ("sha256", expected.sha256)] {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(segment.filename)\"\r\nContent-Type: audio/mp4\r\n\r\n".utf8))
        body.append(audio)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 45
        configuration.allowsCellularAccess = true
        let host = endpoint.url.host()!
        let pin = pinnedHosts[host]
        let delegate = Delegate(host: host, pin: pin)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        for _ in 0..<2 {
            try Task.checkCancellation()
            let (data, response) = try await session.upload(for: request, from: body)
            guard let http = response as? HTTPURLResponse else { throw NASBackupFailure.invalidReceipt }
            if let verified = try Self.verifyReceipt(data, response: http, endpoint: endpoint, expected: expected) {
                return verified
            }
        }
        throw NASBackupFailure.awaitingReadback
    }

    static func verifyReceipt(_ data: Data, response: HTTPURLResponse,
                              endpoint: NASBackupEndpoint, expected: NASBackupReceipt) throws -> VerifiedReceipt? {
        guard response.url == endpoint.url else { throw NASBackupFailure.redirected }
        return try verifyReceipt(data, status: response.statusCode, endpoint: endpoint, expected: expected)
    }

    private static func verifyReceipt(_ data: Data, status: Int,
                                      endpoint: NASBackupEndpoint, expected: NASBackupReceipt) throws -> VerifiedReceipt? {
        guard !(300..<400).contains(status) else {
            throw NASBackupFailure.redirected
        }
        guard status == 200 || status == 201 else {
            throw NASBackupFailure.http(status)
        }
        guard data.count <= maxReceiptSize, (try? JSONDecoder().decode(NASBackupReceipt.self, from: data)) == expected else {
            throw NASBackupFailure.invalidReceipt
        }
        return status == 200 ? VerifiedReceipt(endpoint: endpoint, receipt: expected) : nil
    }

    private static func matchesServerTrust(_ trust: SecTrust, pin: String) -> Bool {
        guard SecTrustEvaluateWithError(trust, nil), let key = SecTrustCopyKey(trust),
              let bytes = SecKeyCopyExternalRepresentation(key, nil) else { return false }
        return NASBackupReceipt.sha256(bytes as Data) == pin
    }

    private final class Delegate: NSObject, URLSessionTaskDelegate {
        let host: String
        let pin: String?

        init(host: String, pin: String?) {
            self.host = host
            self.pin = pin
        }

        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            let space = challenge.protectionSpace
            guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust, let pin else {
                completionHandler(.performDefaultHandling, nil)
                return
            }
            guard NASBackupEndpoint.canonicalHost(space.host) == host,
                  let trust = space.serverTrust, NASBackupClient.matchesServerTrust(trust, pin: pin) else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            completionHandler(.useCredential, URLCredential(trust: trust))
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
