import Foundation

/// 서비스 API 요청. core `auth::http::HttpRequest` 와 같은 모양 (테스트에서 URL·본문을 그대로 비교한다).
struct HTTPRequest: Sendable, Equatable {
    var method: String
    var url: String
    var headers: [(name: String, value: String)]
    var body: String?

    static func get(_ url: String) -> HTTPRequest {
        HTTPRequest(method: "GET", url: url, headers: [], body: nil)
    }

    /// `application/x-www-form-urlencoded` POST. 순서를 지켜 인코딩한다.
    static func postForm(_ url: String, _ fields: [(String, String)]) -> HTTPRequest {
        let body = fields.map { "\(formEncode($0.0))=\(formEncode($0.1))" }.joined(separator: "&")
        return HTTPRequest(method: "POST", url: url, headers: [("Content-Type", "application/x-www-form-urlencoded")], body: body)
    }

    func header(_ name: String, _ value: String) -> HTTPRequest {
        var copy = self
        copy.headers.append((name, value))
        return copy
    }

    func bearer(_ token: String) -> HTTPRequest { header("Authorization", "Bearer \(token)") }

    func headerValue(_ name: String) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// RFC 3986 unreserved 문자만 그대로 둔다 (core 와 같은 결과)
    static func formEncode(_ s: String) -> String {
        var allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    static func == (a: HTTPRequest, b: HTTPRequest) -> Bool {
        a.method == b.method && a.url == b.url && a.body == b.body
            && a.headers.map { "\($0.name):\($0.value)" } == b.headers.map { "\($0.name):\($0.value)" }
    }
}

/// 응답. 4xx·5xx 도 오류가 아니라 응답으로 돌려준다.
struct HTTPResponse: Sendable, Equatable {
    var status: Int
    /// 이름은 소문자로 보관
    var headers: [String: String]
    var body: String

    init(status: Int, headers: [String: String] = [:], body: String) {
        self.status = status
        self.headers = Dictionary(headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { a, _ in a })
        self.body = body
    }

    func header(_ name: String) -> String? { headers[name.lowercased()] }

    /// `Link: <...>; rel="next"` 의 다음 페이지 주소
    var nextLink: String? {
        guard let link = header("link") else { return nil }
        for part in link.split(separator: ",") {
            let pieces = part.split(separator: ";")
            guard let first = pieces.first else { continue }
            let url = first.trimmingCharacters(in: .whitespaces)
            guard url.hasPrefix("<"), url.hasSuffix(">") else { continue }
            if pieces.dropFirst().contains(where: { $0.replacingOccurrences(of: " ", with: "") == "rel=\"next\"" }) {
                return String(url.dropFirst().dropLast())
            }
        }
        return nil
    }
}

/// HTTP 를 주입받아 테스트에서 모의 응답을 쓸 수 있게 한다.
protocol HTTPClient: Sendable {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse
}

/// URLSession 기반 기본 구현 (전체 타임아웃 30초). 연결 실패는 `ConnectError.network`.
struct URLSessionHTTPClient: HTTPClient {
    static let shared = URLSessionHTTPClient()

    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 30
        config.httpCookieStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        guard let url = URL(string: request.url) else { throw ConnectError(.invalidInput, "주소가 올바르지 않음: \(request.url)") }
        var r = URLRequest(url: url)
        r.httpMethod = request.method
        r.setValue("Leaf", forHTTPHeaderField: "User-Agent")
        for h in request.headers { r.setValue(h.value, forHTTPHeaderField: h.name) }
        r.httpBody = request.body?.data(using: .utf8)
        do {
            let (data, response) = try await session.data(for: r)
            let http = response as? HTTPURLResponse
            var headers: [String: String] = [:]
            for (k, v) in http?.allHeaderFields ?? [:] {
                if let k = k as? String, let v = v as? String { headers[k] = v }
            }
            return HTTPResponse(status: http?.statusCode ?? 0, headers: headers, body: String(decoding: data, as: UTF8.self))
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw ConnectError(.network, "서비스에 연결하지 못했습니다. 네트워크를 확인하세요. (\(error.localizedDescription))")
        }
    }
}
