// The HTTP side: one POST per action, JSON in and out, typed errors (CLIENT-API.md §5).
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// An answer from the server that wasn't ok, or no answer at all (status 0).
public struct SmApiError: Error, CustomStringConvertible {
    public let status: Int
    public let code: String
    public let message: String
    public let retryable: Bool
    /// Seconds, from `Retry-After` on 429 / 503.
    public let retryAfter: Double?

    /// The token expired or was revoked: renew it, or enrol again.
    public var unauthorized: Bool { status == 401 }
    /// The app was switched off, or the action isn't allowed: stop.
    public var forbidden: Bool { status == 403 }
    public var description: String { "SmApiError(\(status) \(code): \(message))" }
}

/// What the API needs from HTTP; replaceable in tests. Called on the SDK's queue; may block.
public protocol SmHttp {
    /// Returns status, body and the Retry-After header, or throws when there is no answer.
    func send(method: String, url: URL, headers: [String: String], body: Data?, timeout: TimeInterval) throws -> (Int, Data, String?)
}

public struct SmNoAnswer: Error {
    public let reason: String
    public let timedOut: Bool
}

public final class URLSessionHttp: SmHttp {
    private let session: URLSession

    public init(session: URLSession = URLSession(configuration: .ephemeral)) { self.session = session }

    public func send(method: String, url: URL, headers: [String: String], body: Data?, timeout: TimeInterval) throws -> (Int, Data, String?) {
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        headers.forEach { req.setValue($1, forHTTPHeaderField: $0) }
        req.httpBody = body
        let done = DispatchSemaphore(value: 0)
        var result: (Int, Data, String?)?
        var failure: Error?
        session.dataTask(with: req) { data, response, error in
            if let r = response as? HTTPURLResponse {
                result = (r.statusCode, data ?? Data(), r.value(forHTTPHeaderField: "Retry-After"))
            } else {
                failure = error ?? SmNoAnswer(reason: "no response", timedOut: false)
            }
            done.signal()
        }.resume()
        if done.wait(timeout: .now() + timeout + 5) == .timedOut { throw SmNoAnswer(reason: "timed out", timedOut: true) }
        if let r = result { return r }
        let e = failure as? URLError
        throw SmNoAnswer(reason: failure.map { "\($0)" } ?? "no response", timedOut: e?.code == .timedOut)
    }
}

final class SmApi {
    let base: String
    private let http: SmHttp
    private let timeout: TimeInterval

    init(_ baseUrl: String, http: SmHttp, timeout: TimeInterval = 20) {
        var b = baseUrl
        while b.hasSuffix("/") { b.removeLast() }
        base = b
        self.http = http
        self.timeout = timeout
    }

    func post(_ action: String, _ body: [String: Any?], token: String? = nil, headers: [String: String] = [:]) throws -> JSON {
        var h = headers
        h["Content-Type"] = "application/json"
        if let t = token { h["Authorization"] = "Bearer \(t)" }
        return try send("POST", action, h, Data(JSON(body).stringify().utf8))
    }

    func get(_ action: String) throws -> JSON { try send("GET", action, [:], nil) }

    private func send(_ method: String, _ action: String, _ headers: [String: String], _ body: Data?) throws -> JSON {
        guard let url = URL(string: "\(base)/\(action)") else { throw SmApiError(status: 0, code: "BAD_URL", message: "Bad server address.", retryable: false, retryAfter: nil) }
        let status: Int, data: Data, retryAfter: String?
        do {
            (status, data, retryAfter) = try http.send(method: method, url: url, headers: headers, body: body, timeout: timeout)
        } catch let e as SmNoAnswer where e.timedOut {
            throw SmApiError(status: 0, code: "TIMEOUT", message: "No answer within \(Int(timeout)) s.", retryable: true, retryAfter: nil)
        } catch {
            throw SmApiError(status: 0, code: "OFFLINE", message: "Could not reach the server: \(error)", retryable: true, retryAfter: nil)
        }
        let j = (try? JSON.parse(data)) ?? .object([:])
        let obj: JSON = j.object != nil ? j : .object([:])
        if (200..<300).contains(status) { return obj }
        throw SmApiError(
            status: status,
            code: obj["code"]?.string ?? "HTTP_\(status)",
            message: obj["error"]?.string ?? "The server answered \(status).",
            retryable: obj["retryable"]?.bool ?? (status == 429 || status >= 500),
            retryAfter: retryAfter.flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        )
    }
}
