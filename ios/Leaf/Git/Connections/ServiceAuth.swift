import Foundation

/// git 서비스 연결 규칙. core/src/auth (mod.rs, github.rs, gitlab.rs) 를 Swift 로 옮긴 것이다.
/// 엔드포인트·폴링 오류 처리·연결 id·`connectionForURL` 순서는 core/README.md "git 서비스 연결" 절이 기준이다.
/// 규칙을 바꿀 때는 core 와 함께 바꾸고 LeafTests/ConnectionTests 의 케이스도 맞춘다.
///
/// 저장은 하지 않는다 (ConnectionStore 몫). 토큰이 갱신되면 새 `GitTokenSet` 을 돌려준다.
enum ServiceAuth {
    /// GitHub App(leaf-wiki) client_id. 공개 값이라 소스에 둬도 된다 (secret 은 쓰지 않는다).
    static let githubClientID = "Iv23lixdBWwkT4eQKOYM"
    /// GitHub App slug (`https://github.com/apps/<slug>`)
    static let githubAppSlug = "leaf-wiki"
    /// gitlab.com 에 등록한 공개 클라이언트(confidential 해제) Application ID. 빈 값 = 아직 미등록.
    static let gitlabClientID = ""
    /// GitLab 이 요구하는 scope: 계정·프로젝트 목록 읽기 + git clone/push
    static let gitlabScopes = "read_api read_repository write_repository"
    /// 페이지 넘김 상한 (100개씩 → 최대 5000개)
    static let maxPages = 50

    private static let deviceGrant = "urn:ietf:params:oauth:grant-type:device_code"

    static func nowUnix() -> Int64 { Int64(Date().timeIntervalSince1970) }

    // MARK: - 안내용

    /// 연결 id 규칙: `<소문자 host>/<소문자 login>`
    static func connectionID(host: String, login: String) -> String {
        "\(host.trimmingCharacters(in: .whitespaces).lowercased())/\(login.trimmingCharacters(in: .whitespaces).lowercased())"
    }

    /// 서비스·호스트에 쓸 기본 client_id. self-managed 는 서버마다 앱 등록이 따로 필요해 상수를 쓰지 않는다.
    static func defaultClientID(_ service: GitService, host: String) -> String? {
        let value: String
        switch service {
        case .github: value = host == "github.com" ? githubClientID : ""
        case .gitlab: value = host == "gitlab.com" ? gitlabClientID : ""
        default: value = ""
        }
        return value.isEmpty ? nil : value
    }

    /// 서비스 기본 호스트(github.com·gitlab.com)가 아닌가 — self-managed GitLab, GitHub Enterprise 등.
    /// 이런 호스트는 사용자가 그 서버에 등록한 OAuth 앱의 ID(client_id)를 넣어야 브라우저 승인이 된다.
    static func isCustomHost(_ service: GitService, host: String) -> Bool {
        !host.isEmpty && host != service.defaultHost
    }

    /// 브라우저 승인(Device Flow)에 쓸 client_id. 순서: 입력값 → 같은 호스트의 기존 OAuth 연결에 저장된 값 → 기본값.
    /// nil 이면 브라우저 승인을 할 수 없다 (토큰 연결로 안내).
    static func resolveClientID(_ service: GitService, host: String, typed: String?, connections: [GitConnection] = []) -> String? {
        guard supportsOAuth(service) else { return nil }
        if let typed = typed?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty { return typed }
        return knownClientID(service, host: host, connections: connections) ?? defaultClientID(service, host: host)
    }

    /// 같은 서비스·호스트로 이미 브라우저 승인한 연결의 client_id (두 번째 계정을 연결할 때 다시 입력하지 않게)
    static func knownClientID(_ service: GitService, host: String, connections: [GitConnection]) -> String? {
        let host = host.lowercased()
        return connections.first { $0.service == service && $0.host == host && $0.method == .oauth && $0.clientID?.isEmpty == false }?.clientID
    }

    /// 원격 호스트에서 서비스를 짐작한다. 잘 알려진 호스트가 아니면 `gitlab.`·`github.` 으로 시작하는 self-managed 서버로 본다.
    static func guessService(host: String) -> GitService? {
        let h = host.lowercased()
        if let s = GitService.forHost(h) { return s }
        if h.hasPrefix("gitlab.") { return .gitlab }
        if h.hasPrefix("github.") { return .github }
        return nil
    }

    /// OAuth 로 연결할 수 있는 서비스인가 (client_id 유무와 무관)
    static func supportsOAuth(_ service: GitService) -> Bool { service == .github || service == .gitlab }

    /// 저장소 목록을 가져올 수 있는 서비스인가
    static func supportsRepoList(_ service: GitService) -> Bool { service == .github || service == .gitlab }

    /// GitHub App 설치 화면 (저장소 목록이 비었을 때 안내)
    static func appInstallURL(_ service: GitService) -> URL? {
        service == .github ? URL(string: "https://github.com/apps/\(githubAppSlug)/installations/new") : nil
    }

    /// 연결 해제 뒤 서비스 쪽 승인/토큰을 취소할 수 있는 화면
    static func revokeURL(_ c: GitConnection) -> URL? {
        let s: String? = switch (c.service, c.method) {
        case (.github, .oauth): "https://\(c.host)/settings/apps/authorizations"
        case (.github, .token): "https://\(c.host)/settings/tokens"
        case (.gitlab, .oauth): "https://\(c.host)/-/user_settings/applications"
        case (.gitlab, .token): "https://\(c.host)/-/user_settings/personal_access_tokens"
        case (.bitbucket, _): "https://id.atlassian.com/manage-profile/security/api-tokens"
        case (.other, _): nil
        }
        return s.flatMap(URL.init(string:))
    }

    /// 토큰 발급 화면 ("토큰으로 연결" 안내용)
    static func tokenCreateURL(_ service: GitService, host: String) -> URL? {
        let s: String? = switch service {
        case .github: "https://\(host)/settings/personal-access-tokens/new"
        case .gitlab: "https://\(host)/-/user_settings/personal_access_tokens?scopes=read_api,read_repository,write_repository"
        case .bitbucket: "https://id.atlassian.com/manage-profile/security/api-tokens"
        case .other: nil
        }
        return s.flatMap(URL.init(string:))
    }

    /// `https://gitlab.example.com/` → `gitlab.example.com`. 비면 서비스 기본 호스트.
    static func normalizeHost(_ service: GitService, _ host: String?) throws -> String {
        var h = (host ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        while h.hasSuffix("/") { h.removeLast() }
        if let r = h.range(of: "://") { h = String(h[r.upperBound...]) }
        h = String(h.split(separator: "/", omittingEmptySubsequences: false).first ?? "").lowercased()
        if h.isEmpty, let d = service.defaultHost { h = d }
        guard !h.isEmpty else { throw ConnectError(.invalidInput, "호스트를 입력하세요") }
        return h
    }

    // MARK: - Device Flow

    /// 승인 코드 발급. client_id 가 없으면 `notConfigured`, OAuth 미지원 서비스면 `unsupported`.
    static func startDeviceFlow(http: HTTPClient, service: GitService, host: String? = nil, clientID: String? = nil) async throws -> DeviceCode {
        let host = try normalizeHost(service, host)
        guard supportsOAuth(service) else {
            throw ConnectError(.unsupported, "\(service.title)는 브라우저 승인 연결을 지원하지 않습니다. 토큰으로 연결하세요.")
        }
        let given = clientID?.trimmingCharacters(in: .whitespaces) ?? ""
        guard let clientID = given.isEmpty ? defaultClientID(service, host: host) : given else {
            throw ConnectError(.notConfigured, "\(host)의 client_id가 설정되지 않았습니다. 토큰으로 연결하세요.")
        }
        let req: HTTPRequest = service == .github
            ? .postForm("https://\(host)/login/device/code", [("client_id", clientID)])
            : .postForm("https://\(host)/oauth/authorize_device", [("client_id", clientID), ("scope", gitlabScopes)])
        let resp = try await http.send(req.header("Accept", "application/json"))
        let v = try json(resp)
        if let err = v["error"] as? String { throw oauthError(err, v) }
        guard (200..<300).contains(resp.status) else { throw statusError(resp, method: .oauth) }
        guard let deviceCode = v["device_code"] as? String, let userCode = v["user_code"] as? String,
              let uri = v["verification_uri"] as? String else {
            throw ConnectError(.api, "승인 코드 응답을 해석하지 못했습니다: \(truncate(resp.body))")
        }
        return DeviceCode(
            service: service, host: host, clientID: clientID,
            deviceCode: deviceCode, userCode: userCode,
            verificationURI: uri,
            verificationURIComplete: v["verification_uri_complete"] as? String,
            expiresAt: nowUnix() + (int(v["expires_in"]) ?? 900),
            interval: UInt64(max(1, int(v["interval"]) ?? 5))
        )
    }

    /// 토큰 요청 한 번. 승인 전이면 `pending`/`slowDown`, 승인되면 토큰.
    /// 오류: `expired`, `denied`, `notConfigured`(Device Flow 꺼짐·client_id 틀림), 그 밖 `auth`.
    static func pollDeviceFlow(http: HTTPClient, code: DeviceCode) async throws -> DevicePoll {
        let req: HTTPRequest = code.service == .github
            ? .postForm("https://\(code.host)/login/oauth/access_token",
                        [("client_id", code.clientID), ("device_code", code.deviceCode), ("grant_type", deviceGrant)])
            : .postForm("https://\(code.host)/oauth/token",
                        [("grant_type", deviceGrant), ("device_code", code.deviceCode), ("client_id", code.clientID)])
        let resp = try await http.send(req.header("Accept", "application/json"))
        let v = try json(resp)
        if let err = v["error"] as? String {
            switch err {
            case "authorization_pending":
                return .pending
            case "slow_down":
                // GitHub 는 새 interval 을 주고, RFC 8628 은 5초 늘리라고 한다
                let given = int(v["interval"]).map { UInt64(max(0, $0)) } ?? code.interval + 5
                return .slowDown(interval: max(given, code.interval + 1))
            default:
                throw oauthError(err, v)
            }
        }
        guard (200..<300).contains(resp.status) else { throw statusError(resp, method: .oauth) }
        return .authorized(try parseTokenResponse(v, now: nowUnix()))
    }

    /// 승인될 때까지 폴링한다. `sleep(초)` 는 기다린 뒤 계속하려면 true, 취소하려면 false (취소 시 `denied`).
    /// `retryNetworkErrors` 면 네트워크 오류를 "아직 대기"로 보고 계속 묻는다
    /// (앱이 사용자가 브라우저에 다녀오는 동안 잠깐 멈춰 요청이 끊겨도 흐름이 깨지지 않게).
    static func waitDeviceFlow(
        http: HTTPClient,
        code: DeviceCode,
        retryNetworkErrors: Bool = false,
        now: @Sendable () -> Int64 = { ServiceAuth.nowUnix() },
        sleep: @Sendable (UInt64) async -> Bool
    ) async throws -> GitTokenSet {
        var interval = max(1, code.interval)
        while true {
            if now() >= code.expiresAt { throw ConnectError(.expired, "승인 코드가 만료되었습니다. 다시 시작하세요.") }
            guard await sleep(interval) else { throw ConnectError(.denied, "연결을 취소했습니다.") }
            let poll: DevicePoll
            do {
                poll = try await pollDeviceFlow(http: http, code: code)
            } catch let error as ConnectError where retryNetworkErrors && error.kind == .network {
                continue
            }
            switch poll {
            case .pending: break
            case .slowDown(let i): interval = i
            case .authorized(let tokens): return tokens
            }
        }
    }

    /// 승인된 토큰으로 계정 정보를 읽어 연결을 만든다 (Device Flow 마지막 단계).
    static func completeDeviceFlow(http: HTTPClient, code: DeviceCode, tokens: GitTokenSet) async throws -> ConnectResult {
        let c = try await fetchConnection(http: http, service: code.service, host: code.host, method: .oauth,
                                          token: tokens.accessToken, clientID: code.clientID)
        return ConnectResult(connection: c, tokens: tokens)
    }

    /// 토큰으로 계정 정보(`/user`)를 읽어 연결을 만든다. GitHub/GitLab 만.
    static func fetchConnection(http: HTTPClient, service: GitService, host: String, method: GitAuthMethod,
                                token: String, clientID: String?) async throws -> GitConnection {
        let req: HTTPRequest
        switch service {
        case .github: req = githubGet("\(githubAPI(host))/user", token)
        case .gitlab: req = HTTPRequest.get("https://\(host)/api/v4/user").bearer(token)
        default: throw ConnectError(.unsupported, "\(service.title) 계정 정보를 읽을 수 없습니다.")
        }
        let v = try json(try await getOK(http, req, method: method))
        guard let login = v[service == .github ? "login" : "username"] as? String else {
            throw ConnectError(.api, "\(service.title) /user 응답에 계정 이름이 없습니다.")
        }
        let name = (v["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return GitConnection(
            id: connectionID(host: host, login: login),
            service: service,
            host: host.lowercased(),
            login: login,
            displayName: name,
            avatarURL: v["avatar_url"] as? String,
            method: method,
            // GitLab OAuth 토큰은 사용자명 `oauth2`. GitHub 는 무엇이든 되므로 계정 이름.
            gitUsername: service == .gitlab && method == .oauth ? "oauth2" : login,
            clientID: method == .oauth ? clientID : nil
        )
    }

    /// "토큰으로 연결". GitHub/GitLab 은 API 로 토큰을 확인하고 계정 이름을 읽는다(`username` 무시).
    /// Bitbucket/기타는 네트워크 없이 만든다: `username` 이 git 사용자명이자 계정 이름. 기타는 host 필수.
    static func connectWithToken(http: HTTPClient, service: GitService, host: String? = nil, token: String, username: String? = nil) async throws -> ConnectResult {
        let host = try normalizeHost(service, host)
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw ConnectError(.auth, "토큰이 비어 있습니다.") }
        let tokens = GitTokenSet(accessToken: token)
        switch service {
        case .github, .gitlab:
            let c = try await fetchConnection(http: http, service: service, host: host, method: .token, token: token, clientID: nil)
            return ConnectResult(connection: c, tokens: tokens)
        case .bitbucket, .other:
            return ConnectResult(connection: offlineTokenConnection(service: service, host: host, username: username), tokens: tokens)
        }
    }

    /// 네트워크 없이 만드는 토큰 연결 (Bitbucket/기타, 그리고 기존 Keychain 이전·API 확인 실패 시 대체)
    static func offlineTokenConnection(service: GitService, host: String, username: String?) -> GitConnection {
        let user = username?.trimmingCharacters(in: .whitespaces).nilIfEmpty
        // Bitbucket API token 의 git 사용자명 (Atlassian 문서). 계정 이름은 사용자가 준 값.
        let gitUsername = user ?? (service == .bitbucket ? "x-bitbucket-api-token-auth" : "git")
        let login = user ?? "git"
        return GitConnection(id: connectionID(host: host, login: login), service: service, host: host.lowercased(),
                             login: login, displayName: nil, avatarURL: nil, method: .token,
                             gitUsername: gitUsername, clientID: nil)
    }

    // MARK: - 토큰 갱신

    /// 만료 60초 전부터 refresh 한다. 새 토큰이면 값 — 호출자가 즉시 저장해야 한다(GitLab 은 이전 refresh token 이 무효가 된다).
    /// 만료 없음/아직 유효면 nil. 갱신할 수 없거나 거절되면 `reconnectRequired`.
    static func refreshIfNeeded(http: HTTPClient, connection c: GitConnection, tokens: GitTokenSet, now: Int64) async throws -> GitTokenSet? {
        guard let exp = tokens.expiresAt else { return nil }
        if now + 60 < exp { return nil }
        let reconnect = ConnectError(.reconnectRequired, "\(c.title) 연결이 만료되었습니다. 다시 연결하세요.")
        guard let refresh = tokens.refreshToken, let clientID = c.clientID else { throw reconnect }
        if let rexp = tokens.refreshTokenExpiresAt, rexp <= now { throw reconnect }
        let req: HTTPRequest
        switch c.service {
        case .github:
            req = .postForm("https://\(c.host)/login/oauth/access_token",
                            [("client_id", clientID), ("grant_type", "refresh_token"), ("refresh_token", refresh)])
        case .gitlab:
            req = .postForm("https://\(c.host)/oauth/token",
                            [("grant_type", "refresh_token"), ("refresh_token", refresh), ("client_id", clientID)])
        default: throw reconnect
        }
        let resp = try await http.send(req.header("Accept", "application/json"))
        if resp.status >= 500 { throw statusError(resp, method: .oauth) }
        guard let v = try? json(resp), v["error"] == nil, (200..<300).contains(resp.status),
              var new = try? parseTokenResponse(v, now: now) else { throw reconnect }
        // 응답에 새 refresh token 이 없으면 기존 것을 유지
        if new.refreshToken == nil {
            new.refreshToken = tokens.refreshToken
            new.refreshTokenExpiresAt = tokens.refreshTokenExpiresAt
        }
        return new
    }

    // MARK: - 저장소 목록

    /// 연결한 계정이 접근할 수 있는 저장소 목록 (full_name 순, 중복 제거).
    /// GitHub App 사용자 토큰(`ghu_`)은 앱이 설치된 저장소만 보인다 — 비었으면 `appInstallURL` 로 설치를 안내한다.
    static func listRepositories(http: HTTPClient, connection c: GitConnection, tokens: GitTokenSet) async throws -> [RemoteRepo] {
        var repos: [RemoteRepo] = []
        let token = tokens.accessToken
        switch c.service {
        case .github:
            let api = githubAPI(c.host)
            if token.hasPrefix("ghu_") {
                let installs = try await paginate(http, c, githubGet("\(api)/user/installations?per_page=100", token), key: "installations")
                for inst in installs {
                    guard let id = int(inst["id"]) else { continue }
                    let items = try await paginate(http, c, githubGet("\(api)/user/installations/\(id)/repositories?per_page=100", token), key: "repositories")
                    repos += items.compactMap { parseGitHubRepo($0, host: c.host) }
                }
            } else {
                let items = try await paginate(http, c, githubGet("\(api)/user/repos?per_page=100&sort=full_name", token), key: nil)
                repos += items.compactMap { parseGitHubRepo($0, host: c.host) }
            }
        case .gitlab:
            let first = HTTPRequest.get("https://\(c.host)/api/v4/projects?membership=true&archived=false&per_page=100&order_by=path&sort=asc").bearer(token)
            let items = try await paginate(http, c, first, key: nil)
            repos += items.compactMap(parseGitLabRepo)
        default:
            throw ConnectError(.unsupported, "\(c.service.title)는 저장소 목록을 지원하지 않습니다. 주소로 추가하세요.")
        }
        repos.sort { $0.fullName.lowercased() < $1.fullName.lowercased() }
        var seen = Set<String>()
        return repos.filter { seen.insert($0.fullName.lowercased()).inserted }
    }

    /// Link 헤더를 따라 모든 페이지를 모은다. `key` 가 nil 이면 응답이 배열, 아니면 그 키의 배열.
    private static func paginate(_ http: HTTPClient, _ c: GitConnection, _ first: HTTPRequest, key: String?) async throws -> [[String: Any]] {
        var items: [[String: Any]] = []
        var next: HTTPRequest? = first
        for _ in 0..<maxPages {
            guard let req = next else { break }
            let resp = try await getOK(http, req, method: c.method)
            let any = try jsonAny(resp)
            let arr = key.map { ((any as? [String: Any])?[$0] as? [[String: Any]]) ?? [] } ?? (any as? [[String: Any]] ?? [])
            items += arr
            next = resp.nextLink.map { url in
                var r = req
                r.url = url
                return r
            }
        }
        return items
    }

    static func parseGitHubRepo(_ v: [String: Any], host: String = "github.com") -> RemoteRepo? {
        let s = { (k: String) in (v[k] as? String)?.nilIfEmpty }
        guard let full = s("full_name"), let slash = full.firstIndex(of: "/") else { return nil }
        return RemoteRepo(
            fullName: full,
            owner: String(full[..<slash]),
            name: String(full[full.index(after: slash)...]),
            description: s("description"),
            isPrivate: v["private"] as? Bool ?? false,
            cloneURL: s("clone_url") ?? "https://\(host)/\(full).git",
            defaultBranch: s("default_branch"),
            updatedAt: s("pushed_at") ?? s("updated_at")
        )
    }

    static func parseGitLabRepo(_ v: [String: Any]) -> RemoteRepo? {
        let s = { (k: String) in (v[k] as? String)?.nilIfEmpty }
        guard let full = s("path_with_namespace"), let slash = full.lastIndex(of: "/"), let clone = s("http_url_to_repo") else { return nil }
        return RemoteRepo(
            fullName: full,
            owner: String(full[..<slash]),
            name: String(full[full.index(after: slash)...]),
            description: s("description"),
            isPrivate: s("visibility").map { $0 != "public" } ?? true,
            cloneURL: clone,
            defaultBranch: s("default_branch"),
            updatedAt: s("last_activity_at")
        )
    }

    // MARK: - git 작업용

    /// git 작업(clone/pull/push/sync)에 넘길 자격 증명
    static func credentials(_ c: GitConnection, _ tokens: GitTokenSet) -> GitCredentials {
        GitCredentials(username: c.gitUsername, token: tokens.accessToken)
    }

    /// `owner/name` 또는 URL 을 이 연결의 https clone 주소로
    static func cloneURL(_ c: GitConnection, _ repo: String) -> String {
        let repo = repo.trimmingCharacters(in: .whitespacesAndNewlines)
        if repo.contains("://") || repo.contains("@") || repo.hasPrefix(c.host) { return GitRemote.normalize(repo) }
        var path = repo.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if path.hasSuffix(".git") { path.removeLast(4) }
        return "https://\(c.host)/\(path).git"
    }

    /// 원격 URL 에 쓸 연결을 고른다. 없으면 nil (자격 증명 없이 진행 — 공개 저장소는 그대로 된다).
    /// 1. URL 의 host 와 같은 연결만 후보
    /// 2. `preferred`(저장소에 기억한 연결 id)가 후보에 있으면 그것
    /// 3. URL owner(첫 세그먼트)가 계정 이름과 같은 연결 (대소문자 무시)
    /// 4. URL 사용자명(`https://alice@host/...`)이 계정 이름과 같은 연결
    /// 5. 후보 중 첫 번째 (목록 순서 = 연결한 순서)
    static func connectionForURL(_ url: String, connections: [GitConnection], preferred: String?) -> GitConnection? {
        let info = GitRemote.provider(for: url)
        guard !info.host.isEmpty else { return nil }
        let host = info.host == "www.github.com" ? "github.com" : info.host
        let candidates = connections.filter { $0.host == host }
        if let p = preferred, let c = candidates.first(where: { $0.id == p }) { return c }
        let first = info.owner?.split(separator: "/").first.map(String.init) ?? ""
        if let c = candidates.first(where: { $0.login.caseInsensitiveCompare(first) == .orderedSame }) { return c }
        if let user = urlUser(url), let c = candidates.first(where: { $0.login.caseInsensitiveCompare(user) == .orderedSame }) { return c }
        return candidates.first
    }

    private static func urlUser(_ url: String) -> String? {
        let rest = url.range(of: "://").map { String(url[$0.upperBound...]) } ?? url
        let authority = rest.split(separator: "/", omittingEmptySubsequences: false).first.map(String.init) ?? ""
        guard let at = authority.lastIndex(of: "@") else { return nil }
        let user = authority[..<at].split(separator: ":", omittingEmptySubsequences: false).first.map(String.init) ?? ""
        return user.isEmpty || user == "git" ? nil : user
    }

    // MARK: - 공용 도우미

    static func githubAPI(_ host: String) -> String {
        host == "github.com" ? "https://api.github.com" : "https://\(host)/api/v3"
    }

    private static func githubGet(_ url: String, _ token: String) -> HTTPRequest {
        HTTPRequest.get(url).bearer(token)
            .header("Accept", "application/vnd.github+json")
            .header("X-GitHub-Api-Version", "2022-11-28")
    }

    private static func getOK(_ http: HTTPClient, _ req: HTTPRequest, method: GitAuthMethod) async throws -> HTTPResponse {
        let resp = try await http.send(req)
        guard (200..<300).contains(resp.status) else { throw statusError(resp, method: method) }
        return resp
    }

    private static func jsonAny(_ resp: HTTPResponse) throws -> Any {
        guard let data = resp.body.data(using: .utf8), let v = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            throw ConnectError(resp.status >= 500 ? .network : .api, "HTTP \(resp.status) 응답을 해석하지 못했습니다: \(truncate(resp.body))")
        }
        return v
    }

    private static func json(_ resp: HTTPResponse) throws -> [String: Any] {
        guard let v = try jsonAny(resp) as? [String: Any] else {
            throw ConnectError(resp.status >= 500 ? .network : .api, "HTTP \(resp.status) 응답을 해석하지 못했습니다: \(truncate(resp.body))")
        }
        return v
    }

    private static func int(_ v: Any?) -> Int64? {
        switch v {
        case let n as NSNumber: n.int64Value
        case let s as String: Int64(s)
        default: nil
        }
    }

    private static func truncate(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.count > 200 ? String(t.prefix(200)) + "…" : t
    }

    /// RFC 8628 / RFC 6749 오류 코드 → 분류
    private static func oauthError(_ code: String, _ v: [String: Any]) -> ConnectError {
        let desc = v["error_description"] as? String ?? ""
        let detail = desc.isEmpty ? code : "\(code): \(desc)"
        switch code {
        case "expired_token", "token_expired": return ConnectError(.expired, "승인 코드가 만료되었습니다. 다시 시작하세요. (\(detail))")
        case "access_denied": return ConnectError(.denied, "승인이 거부되었습니다. (\(detail))")
        case "device_flow_disabled": return ConnectError(.notConfigured, "서비스 앱 설정에서 Device Flow가 꺼져 있습니다. (\(detail))")
        case "incorrect_client_credentials", "invalid_client", "unauthorized_client":
            return ConnectError(.notConfigured, "client_id가 올바르지 않습니다. (\(detail))")
        default: return ConnectError(.auth, "인증 오류 (\(detail))")
        }
    }

    /// API 응답 상태 → 오류. 401 은 OAuth 연결이면 `reconnectRequired`, 토큰 연결이면 `auth`(토큰 재입력).
    private static func statusError(_ resp: HTTPResponse, method: GitAuthMethod) -> ConnectError {
        let body = truncate(resp.body)
        switch resp.status {
        case 401 where method == .oauth: return ConnectError(.reconnectRequired, "연결이 만료되었거나 취소되었습니다. 다시 연결하세요. (HTTP 401)")
        case 401: return ConnectError(.auth, "토큰이 올바르지 않거나 만료되었습니다. (HTTP 401 \(body))")
        case 403: return ConnectError(.auth, "권한이 없거나 요청 한도를 넘었습니다. (HTTP 403 \(body))")
        case 500...: return ConnectError(.network, "서버 오류 (HTTP \(resp.status))")
        default: return ConnectError(.api, "서비스 API 오류 (HTTP \(resp.status) \(body))")
        }
    }

    private static func parseTokenResponse(_ v: [String: Any], now: Int64) throws -> GitTokenSet {
        guard let access = (v["access_token"] as? String)?.nilIfEmpty else {
            throw ConnectError(.auth, "토큰 응답에 access_token이 없습니다.")
        }
        let secs = { (k: String) -> Int64? in int(v[k]).flatMap { $0 > 0 ? now + $0 : nil } }
        return GitTokenSet(
            accessToken: access,
            refreshToken: (v["refresh_token"] as? String)?.nilIfEmpty,
            expiresAt: secs("expires_in"),
            refreshTokenExpiresAt: secs("refresh_token_expires_in")
        )
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
