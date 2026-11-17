import Foundation

/// HTTPS to a server on this Mac, and nowhere else. Used for local apps that serve their own usage
/// (Antigravity's language server). Kept apart from `HTTPClient` so its relaxed certificate rule
/// can never apply to an internet host.
///
/// - The host is always `127.0.0.1`; only the port and path vary.
/// - Local servers use self-signed certificates, so trust is accepted for `127.0.0.1` only.
/// - Ephemeral session, no cookies or cache, and redirects are never followed.
public struct LoopbackClient: Sendable {
    public static let host = "127.0.0.1"

    private let session: URLSession

    public init(timeout: TimeInterval = 5) {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = timeout
        config.connectionProxyDictionary = [:] // never send loopback traffic through a system proxy
        session = URLSession(configuration: config, delegate: LoopbackDelegate(), delegateQueue: nil)
    }

    static func url(port: Int, path: String) throws -> URL {
        guard (1...65_535).contains(port), path.hasPrefix("/") else {
            throw ProviderError.hostNotAllowed("\(host):\(port)")
        }
        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = host
        comps.port = port
        comps.path = path
        guard let url = comps.url else { throw ProviderError.hostNotAllowed("\(host):\(port)") }
        return url
    }

    /// POSTs a JSON body and returns the response body on HTTP 200.
    public func postJSON(port: Int, path: String, body: Data, headers: [String: String]) async throws -> Data {
        let url = try Self.url(port: port, path: path)
        guard headers.values.allSatisfy({ !$0.contains(where: \.isNewline) }) else {
            throw ProviderError.badResponse("Invalid header value.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }

        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200: return data
        case 401, 403: throw ProviderError.unauthorized("Local server refused the request (HTTP \(status)).")
        default: throw ProviderError.http(status)
        }
    }
}

private final class LoopbackDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    /// Accepts the local server's self-signed certificate, but only for 127.0.0.1.
    /// Anything else gets the system's default (strict) handling.
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              space.host == LoopbackClient.host,
              let trust = space.serverTrust
        else { return (.performDefaultHandling, nil) }
        return (.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}
