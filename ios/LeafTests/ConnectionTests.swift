import Foundation
import Testing
@testable import Leaf

/// 순서대로 응답을 돌려주고 받은 요청을 기록하는 모의 HTTP (core/tests/auth.rs 의 Mock 과 같은 역할)
final class MockHTTP: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [Result<HTTPResponse, ConnectError>] = []
    private(set) var requests: [HTTPRequest] = []

    @discardableResult
    func push(_ status: Int, _ body: String, headers: [String: String] = [:]) -> MockHTTP {
        lock.withLock { responses.append(.success(HTTPResponse(status: status, headers: headers, body: body))) }
        return self
    }

    @discardableResult
    func pushError(_ error: ConnectError) -> MockHTTP {
        lock.withLock { responses.append(.failure(error)) }
        return self
    }

    var urls: [String] { lock.withLock { requests.map(\.url) } }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let next: Result<HTTPResponse, ConnectError>? = lock.withLock {
            requests.append(request)
            return responses.isEmpty ? nil : responses.removeFirst()
        }
        guard let next else { Issue.record("모의 응답이 모자람: \(request.url)"); throw ConnectError(.network, "no mock") }
        return try next.get()
    }
}

/// `sleep` 호출을 기록한다
final class SleepLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UInt64] = []
    var slept: [UInt64] { lock.withLock { values } }
    func record(_ s: UInt64) { lock.withLock { values.append(s) } }
}

private func device(_ service: GitService, _ host: String, expiresAt: Int64 = ServiceAuth.nowUnix() + 900) -> DeviceCode {
    DeviceCode(service: service, host: host, clientID: "Iv1.test", deviceCode: "dev123", userCode: "WDJB-MJHT",
               verificationURI: "https://\(host)/login/device", verificationURIComplete: nil, expiresAt: expiresAt, interval: 5)
}

private func conn(_ service: GitService, _ host: String, _ login: String, _ method: GitAuthMethod) -> GitConnection {
    GitConnection(id: ServiceAuth.connectionID(host: host, login: login), service: service, host: host, login: login,
                  displayName: nil, avatarURL: nil, method: method, gitUsername: login, clientID: "Iv1.test")
}

private func expectKind(_ kind: ConnectError.Kind, isolation: isolated (any Actor)? = #isolation, _ body: () async throws -> Void) async {
    do {
        try await body()
        Issue.record("오류가 나야 함: \(kind)")
    } catch let e as ConnectError {
        #expect(e.kind == kind, "\(e.message)")
    } catch {
        Issue.record("다른 오류: \(error)")
    }
}

// MARK: - Device Flow

struct DeviceFlowTests {
    @Test func githubStart() async throws {
        let http = MockHTTP().push(200, #"{"device_code":"3584d8","user_code":"WDJB-MJHT","verification_uri":"https://github.com/login/device","expires_in":900,"interval":5}"#)
        let code = try await ServiceAuth.startDeviceFlow(http: http, service: .github, clientID: "Iv1.abc")
        #expect(code.userCode == "WDJB-MJHT")
        #expect(code.host == "github.com")
        #expect(code.interval == 5)
        #expect(code.expiresAt > ServiceAuth.nowUnix() + 800)
        let req = http.requests[0]
        #expect(req.url == "https://github.com/login/device/code")
        #expect(req.body == "client_id=Iv1.abc")
        #expect(req.headerValue("Accept") == "application/json")
    }

    @Test func defaultClientIDAndNotConfigured() async throws {
        #expect(ServiceAuth.defaultClientID(.github, host: "github.com") == "Iv23lixdBWwkT4eQKOYM")
        #expect(ServiceAuth.defaultClientID(.github, host: "ghe.corp") == nil)
        // gitlab.com client_id 는 아직 없음 → 토큰으로 연결 안내
        #expect(ServiceAuth.defaultClientID(.gitlab, host: "gitlab.com") == nil)
        let http = MockHTTP()
        await expectKind(.notConfigured) { _ = try await ServiceAuth.startDeviceFlow(http: http, service: .gitlab, host: "https://gitlab.example.com/") }
        #expect(http.requests.isEmpty)
        await expectKind(.unsupported) { _ = try await ServiceAuth.startDeviceFlow(http: http, service: .bitbucket, clientID: "x") }
    }

    @Test func gitlabStartSendsScope() async throws {
        let http = MockHTTP().push(200, #"{"device_code":"d","user_code":"ABCD","verification_uri":"https://gitlab.example.com/oauth/device","verification_uri_complete":"https://gitlab.example.com/oauth/device?user_code=ABCD","expires_in":300,"interval":5}"#)
        let code = try await ServiceAuth.startDeviceFlow(http: http, service: .gitlab, host: "gitlab.example.com", clientID: "app1")
        #expect(http.urls == ["https://gitlab.example.com/oauth/authorize_device"])
        #expect(http.requests[0].body == "client_id=app1&scope=read_api%20read_repository%20write_repository")
        #expect(code.browserURL?.absoluteString == "https://gitlab.example.com/oauth/device?user_code=ABCD")
    }

    /// pending → slow_down(10) → pending → 승인. 간격은 5, 5, 10, 10.
    @Test func pollingPendingSlowDownAuthorized() async throws {
        let http = MockHTTP()
            .push(200, #"{"error":"authorization_pending","error_description":"The authorization request is still pending."}"#)
            .push(200, #"{"error":"slow_down","interval":10}"#)
            .push(200, #"{"error":"authorization_pending"}"#)
            .push(200, #"{"access_token":"ghu_abc","expires_in":28800,"refresh_token":"ghr_def","refresh_token_expires_in":15897600,"token_type":"bearer","scope":""}"#)
        let log = SleepLog()
        let t = try await ServiceAuth.waitDeviceFlow(http: http, code: device(.github, "github.com")) { s in
            log.record(s)
            return true
        }
        #expect(log.slept == [5, 5, 10, 10])
        #expect(t.accessToken == "ghu_abc")
        #expect(t.refreshToken == "ghr_def")
        let now = ServiceAuth.nowUnix()
        #expect(t.expiresAt! > now + 28000)
        #expect(t.refreshTokenExpiresAt! > now + 15_000_000)
        let req = http.requests[0]
        #expect(req.url == "https://github.com/login/oauth/access_token")
        #expect(req.body == "client_id=Iv1.test&device_code=dev123&grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code")
    }

    @Test func slowDownWithoutIntervalAddsFive() async throws {
        // GitLab 은 400 + error 본문으로 온다
        let http = MockHTTP().push(400, #"{"error":"slow_down"}"#)
        let p = try await ServiceAuth.pollDeviceFlow(http: http, code: device(.gitlab, "gitlab.com"))
        #expect(p == .slowDown(interval: 10))
        #expect(http.urls == ["https://gitlab.com/oauth/token"])
    }

    @Test func pollingExpiredAndDenied() async {
        let code = device(.gitlab, "gitlab.com")
        await expectKind(.expired) { _ = try await ServiceAuth.pollDeviceFlow(http: MockHTTP().push(400, #"{"error":"expired_token","error_description":"The device code has expired."}"#), code: code) }
        // GitHub 문서 본문에는 token_expired 로도 적혀 있어 둘 다 받는다
        await expectKind(.expired) { _ = try await ServiceAuth.pollDeviceFlow(http: MockHTTP().push(200, #"{"error":"token_expired"}"#), code: code) }
        await expectKind(.denied) { _ = try await ServiceAuth.pollDeviceFlow(http: MockHTTP().push(400, #"{"error":"access_denied"}"#), code: code) }
        await expectKind(.notConfigured) { _ = try await ServiceAuth.pollDeviceFlow(http: MockHTTP().push(200, #"{"error":"device_flow_disabled"}"#), code: code) }
        await expectKind(.notConfigured) { _ = try await ServiceAuth.pollDeviceFlow(http: MockHTTP().push(200, #"{"error":"incorrect_client_credentials"}"#), code: code) }
    }

    @Test func waitStopsOnDenied() async {
        let http = MockHTTP().push(200, #"{"error":"authorization_pending"}"#).push(200, #"{"error":"access_denied"}"#)
        await expectKind(.denied) { _ = try await ServiceAuth.waitDeviceFlow(http: http, code: device(.github, "github.com")) { _ in true } }
    }

    @Test func waitCancelAndLocalExpiry() async {
        await expectKind(.denied) { _ = try await ServiceAuth.waitDeviceFlow(http: MockHTTP(), code: device(.github, "github.com")) { _ in false } }
        let expired = device(.github, "github.com", expiresAt: ServiceAuth.nowUnix() - 1)
        await expectKind(.expired) { _ = try await ServiceAuth.waitDeviceFlow(http: MockHTTP(), code: expired) { _ in true } }
    }

    /// 앱이 브라우저에 다녀오는 동안 요청이 끊겨도(네트워크 오류) 계속 기다린다
    @Test func waitRetriesNetworkErrorsWhenAsked() async throws {
        let http = MockHTTP()
            .pushError(ConnectError(.network, "connection lost"))
            .push(200, #"{"access_token":"ghu_ok"}"#)
        let t = try await ServiceAuth.waitDeviceFlow(http: http, code: device(.github, "github.com"), retryNetworkErrors: true) { _ in true }
        #expect(t.accessToken == "ghu_ok")
        await expectKind(.network) {
            _ = try await ServiceAuth.waitDeviceFlow(http: MockHTTP().pushError(ConnectError(.network, "x")), code: device(.github, "github.com")) { _ in true }
        }
    }

    @Test func completeGitHub() async throws {
        let http = MockHTTP().push(200, #"{"login":"Octocat","name":"The Octocat","avatar_url":"https://a/1.png","id":1}"#)
        let r = try await ServiceAuth.completeDeviceFlow(http: http, code: device(.github, "github.com"), tokens: GitTokenSet(accessToken: "ghu_x"))
        let c = r.connection
        #expect(c.id == "github.com/octocat")
        #expect(c.login == "Octocat")
        #expect(c.displayName == "The Octocat")
        #expect(c.method == .oauth)
        #expect(c.clientID == "Iv1.test")
        #expect(http.urls == ["https://api.github.com/user"])
        #expect(http.requests[0].headerValue("Authorization") == "Bearer ghu_x")
        #expect(ServiceAuth.credentials(c, r.tokens) == GitCredentials(username: "Octocat", token: "ghu_x"))
    }

    @Test func completeGitLabSelfManaged() async throws {
        let http = MockHTTP().push(200, #"{"id":1,"username":"alice","name":"Alice","avatar_url":null}"#)
        let r = try await ServiceAuth.completeDeviceFlow(http: http, code: device(.gitlab, "gitlab.example.com"), tokens: GitTokenSet(accessToken: "glo"))
        #expect(r.connection.id == "gitlab.example.com/alice")
        #expect(r.connection.gitUsername == "oauth2")
        #expect(http.urls == ["https://gitlab.example.com/api/v4/user"])
    }
}

// MARK: - 토큰 연결, 갱신

struct TokenTests {
    @Test func connectWithToken() async throws {
        let r = try await ServiceAuth.connectWithToken(http: MockHTTP().push(200, #"{"login":"bob"}"#), service: .github, token: " github_pat_1 \n")
        #expect(r.connection.method == .token)
        #expect(r.connection.clientID == nil)
        #expect(r.tokens.accessToken == "github_pat_1")
        await expectKind(.auth) { _ = try await ServiceAuth.connectWithToken(http: MockHTTP().push(401, #"{"message":"Bad credentials"}"#), service: .github, token: "bad") }
        // 사내 git: 네트워크 없이, 호스트 필수
        let o = try await ServiceAuth.connectWithToken(http: MockHTTP(), service: .other, host: "git.corp.example", token: "t", username: "me")
        #expect(o.connection.id == "git.corp.example/me")
        #expect(o.connection.gitUsername == "me")
        await expectKind(.invalidInput) { _ = try await ServiceAuth.connectWithToken(http: MockHTTP(), service: .other, token: "t") }
        // Bitbucket: 사용자명이 없으면 Atlassian 기본값
        let b = try await ServiceAuth.connectWithToken(http: MockHTTP(), service: .bitbucket, token: "t")
        #expect(b.connection.gitUsername == "x-bitbucket-api-token-auth")
        #expect(b.connection.id == "bitbucket.org/git")
    }

    @Test func refreshNotNeededRefreshedAndRejected() async throws {
        let c = conn(.github, "github.com", "octocat", .oauth)
        let now: Int64 = 1_000_000
        #expect(try await ServiceAuth.refreshIfNeeded(http: MockHTTP(), connection: c, tokens: GitTokenSet(accessToken: "a"), now: now) == nil)
        var t = GitTokenSet(accessToken: "a", refreshToken: "ghr_1", expiresAt: now + 3600)
        #expect(try await ServiceAuth.refreshIfNeeded(http: MockHTTP(), connection: c, tokens: t, now: now) == nil)

        // 만료 임박 → 갱신 (secret 없음)
        t.expiresAt = now + 10
        let http = MockHTTP().push(200, #"{"access_token":"ghu_new","expires_in":28800,"refresh_token":"ghr_2","refresh_token_expires_in":15897600}"#)
        let new = try await ServiceAuth.refreshIfNeeded(http: http, connection: c, tokens: t, now: now)
        #expect(new?.accessToken == "ghu_new")
        #expect(new?.expiresAt == now + 28800)
        #expect(http.requests[0].body == "client_id=Iv1.test&grant_type=refresh_token&refresh_token=ghr_1")

        // 거절 → 다시 연결 필요
        await expectKind(.reconnectRequired) { _ = try await ServiceAuth.refreshIfNeeded(http: MockHTTP().push(200, #"{"error":"bad_refresh_token"}"#), connection: c, tokens: t, now: now) }
        t.refreshToken = nil
        await expectKind(.reconnectRequired) { _ = try await ServiceAuth.refreshIfNeeded(http: MockHTTP(), connection: c, tokens: t, now: now) }
    }

    @Test func gitlabRefreshReplacesRefreshToken() async throws {
        let c = conn(.gitlab, "gitlab.com", "alice", .oauth)
        let t = GitTokenSet(accessToken: "old", refreshToken: "r1", expiresAt: 100)
        let http = MockHTTP().push(200, #"{"access_token":"new","token_type":"Bearer","expires_in":7200,"refresh_token":"r2","created_at":1}"#)
        let new = try await ServiceAuth.refreshIfNeeded(http: http, connection: c, tokens: t, now: 200)
        #expect(new?.accessToken == "new" && new?.refreshToken == "r2")
        #expect(http.urls == ["https://gitlab.com/oauth/token"])
        await expectKind(.reconnectRequired) { _ = try await ServiceAuth.refreshIfNeeded(http: MockHTTP().push(400, #"{"error":"invalid_grant"}"#), connection: c, tokens: t, now: 200) }
    }

    /// 저장소: 만료 임박 토큰을 갱신해서 저장하고, 거절되면 "다시 연결 필요"로 표시한다
    @MainActor @Test func storeRefreshesAndMarksReconnect() async throws {
        let secrets = MemoryConnectionSecrets()
        let http = MockHTTP()
        let clock = Clock(1_000_000)
        let store = ConnectionStore(secrets: secrets, http: http, defaults: UserDefaults(suiteName: "leaf-test-\(UUID())")!, now: { clock.value })
        let c = conn(.github, "github.com", "octocat", .oauth)
        store.add(ConnectResult(connection: c, tokens: GitTokenSet(accessToken: "ghu_old", refreshToken: "ghr_1", expiresAt: 1_000_010)))
        #expect(secrets.isSynchronizable(id: c.id) == true) // 기본: iCloud 로 공유

        http.push(200, #"{"access_token":"ghu_new","expires_in":28800,"refresh_token":"ghr_2"}"#)
        let creds = try await store.credentials(forRemote: "https://github.com/octocat/wiki.git", preferred: nil)
        #expect(creds?.1 == GitCredentials(username: "octocat", token: "ghu_new"))
        #expect(secrets.load(id: c.id)?.tokens.accessToken == "ghu_new") // 즉시 저장
        #expect(!store.needsReconnect(c.id))

        // 만료 → 갱신 거절 → 다시 연결 필요
        clock.value = 1_000_000 + 28800
        http.push(400, #"{"error":"bad_refresh_token"}"#)
        await expectKind(.reconnectRequired) { _ = try await store.validTokens(for: c.id) }
        #expect(store.needsReconnect(c.id))
        #expect(store.anyNeedsReconnect)

        // 다시 연결하면 풀린다
        store.add(ConnectResult(connection: c, tokens: GitTokenSet(accessToken: "ghu_again")))
        #expect(!store.needsReconnect(c.id))

        // 공유 끄기 → 이 기기 전용 항목으로 다시 저장
        store.shareViaICloud = false
        #expect(secrets.isSynchronizable(id: c.id) == false)
        // 연결 해제
        store.remove(id: c.id)
        #expect(store.records.isEmpty && secrets.loadAll().isEmpty)
    }
}

final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Int64
    init(_ v: Int64) { _value = v }
    var value: Int64 {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}

// MARK: - 저장소 목록

private let ghRepoA = #"{"id":1,"name":"wiki","full_name":"octocat/wiki","private":true,"description":"내 위키","clone_url":"https://github.com/octocat/wiki.git","default_branch":"main","pushed_at":"2026-11-01T00:00:00Z","owner":{"login":"octocat"}}"#
private let ghRepoB = #"{"id":2,"name":"Notes","full_name":"acme/Notes","private":false,"description":null,"clone_url":"https://github.com/acme/Notes.git","default_branch":"main","owner":{"login":"acme"}}"#

struct RepoListTests {
    @Test func githubAppTokenUsesInstallations() async throws {
        let http = MockHTTP()
            .push(200, #"{"total_count":2,"installations":[{"id":11,"account":{"login":"octocat"}},{"id":22,"account":{"login":"acme"}}]}"#)
            .push(200, #"{"total_count":1,"repository_selection":"selected","repositories":[\#(ghRepoA)]}"#)
            .push(200, #"{"total_count":2,"repositories":[\#(ghRepoB)]}"#,
                  headers: ["Link": #"<https://api.github.com/user/installations/22/repositories?per_page=100&page=2>; rel="next", <https://api.github.com/user/installations/22/repositories?per_page=100&page=2>; rel="last""#])
            // 두 번째 페이지에 같은 저장소가 또 와도 한 번만
            .push(200, #"{"total_count":2,"repositories":[\#(ghRepoA)]}"#)
        let repos = try await ServiceAuth.listRepositories(http: http, connection: conn(.github, "github.com", "octocat", .oauth), tokens: GitTokenSet(accessToken: "ghu_x"))
        #expect(http.urls == [
            "https://api.github.com/user/installations?per_page=100",
            "https://api.github.com/user/installations/11/repositories?per_page=100",
            "https://api.github.com/user/installations/22/repositories?per_page=100",
            "https://api.github.com/user/installations/22/repositories?per_page=100&page=2",
        ])
        #expect(repos.map(\.fullName) == ["acme/Notes", "octocat/wiki"])
        let w = repos[1]
        #expect(w.isPrivate)
        #expect(w.owner == "octocat" && w.name == "wiki")
        #expect(w.description == "내 위키")
        #expect(w.updatedAt == "2026-11-01T00:00:00Z")
        #expect(repos[0].description == nil)
        #expect(http.requests[0].headerValue("X-GitHub-Api-Version") == "2022-11-28")
    }

    @Test func githubAppNotInstalledGivesEmptyList() async throws {
        let http = MockHTTP().push(200, #"{"total_count":0,"installations":[]}"#)
        let repos = try await ServiceAuth.listRepositories(http: http, connection: conn(.github, "github.com", "o", .oauth), tokens: GitTokenSet(accessToken: "ghu_x"))
        #expect(repos.isEmpty)
        #expect(ServiceAuth.appInstallURL(.github)?.absoluteString == "https://github.com/apps/leaf-wiki/installations/new")
    }

    @Test func githubPATUsesUserRepos() async throws {
        let http = MockHTTP().push(200, "[\(ghRepoA),\(ghRepoB)]")
        let repos = try await ServiceAuth.listRepositories(http: http, connection: conn(.github, "github.com", "octocat", .token), tokens: GitTokenSet(accessToken: "github_pat_x"))
        #expect(repos.count == 2)
        #expect(http.urls == ["https://api.github.com/user/repos?per_page=100&sort=full_name"])
    }

    @Test func listErrorsAreClassified() async {
        let oauth = conn(.github, "github.com", "o", .oauth)
        await expectKind(.reconnectRequired) { _ = try await ServiceAuth.listRepositories(http: MockHTTP().push(401, #"{"message":"Bad credentials"}"#), connection: oauth, tokens: GitTokenSet(accessToken: "ghu_x")) }
        let pat = conn(.github, "github.com", "o", .token)
        await expectKind(.auth) { _ = try await ServiceAuth.listRepositories(http: MockHTTP().push(401, "{}"), connection: pat, tokens: GitTokenSet(accessToken: "ghp_x")) }
        await expectKind(.network) { _ = try await ServiceAuth.listRepositories(http: MockHTTP().push(502, "bad gateway"), connection: pat, tokens: GitTokenSet(accessToken: "ghp_x")) }
        await expectKind(.unsupported) { _ = try await ServiceAuth.listRepositories(http: MockHTTP(), connection: conn(.other, "git.corp", "o", .token), tokens: GitTokenSet(accessToken: "t")) }
    }

    @Test func gitlabProjects() async throws {
        let body = #"""
        [
          {"id":1,"path":"wiki","path_with_namespace":"team/docs/wiki","http_url_to_repo":"https://gitlab.example.com/team/docs/wiki.git","visibility":"internal","default_branch":"main","description":"","last_activity_at":"2026-11-30T10:00:00.000Z"},
          {"id":2,"path":"pub","path_with_namespace":"alice/pub","http_url_to_repo":"https://gitlab.example.com/alice/pub.git","visibility":"public"}
        ]
        """#
        let http = MockHTTP().push(200, body)
        let repos = try await ServiceAuth.listRepositories(http: http, connection: conn(.gitlab, "gitlab.example.com", "alice", .oauth), tokens: GitTokenSet(accessToken: "glo"))
        #expect(http.urls[0] == "https://gitlab.example.com/api/v4/projects?membership=true&archived=false&per_page=100&order_by=path&sort=asc")
        #expect(repos[0].fullName == "alice/pub")
        #expect(!repos[0].isPrivate)
        let w = repos[1]
        #expect(w.owner == "team/docs" && w.name == "wiki")
        #expect(w.isPrivate)
        #expect(w.description == nil)
        #expect(w.cloneURL == "https://gitlab.example.com/team/docs/wiki.git")
    }
}

// MARK: - 연결 고르기, 저장, 마이그레이션

struct ConnectionRuleTests {
    @Test func connectionForURL() {
        let conns = [
            conn(.github, "github.com", "work", .oauth),
            conn(.github, "github.com", "me", .oauth),
            conn(.gitlab, "gitlab.example.com", "me", .oauth),
        ]
        let pick = { (url: String, pref: String?) in ServiceAuth.connectionForURL(url, connections: conns, preferred: pref)?.id }
        // owner 가 계정 이름
        #expect(pick("https://github.com/me/wiki.git", nil) == "github.com/me")
        #expect(pick("git@github.com:Me/wiki.git", nil) == "github.com/me")
        // 기억해 둔 연결이 우선
        #expect(pick("https://github.com/me/wiki.git", "github.com/work") == "github.com/work")
        // 다른 호스트의 id 는 무시
        #expect(pick("https://github.com/acme/x", "gitlab.example.com/me") == "github.com/work")
        // URL 사용자명
        #expect(pick("https://me@github.com/acme/x.git", nil) == "github.com/me")
        // 조직 저장소: 첫 번째 후보
        #expect(pick("https://github.com/acme/x", nil) == "github.com/work")
        #expect(pick("https://gitlab.example.com/group/sub/x.git", nil) == "gitlab.example.com/me")
        // 연결 없는 호스트·로컬 경로: nil (자격 증명 없이 진행)
        #expect(pick("https://bitbucket.org/a/b.git", nil) == nil)
        #expect(pick("/tmp/repo", nil) == nil)
    }

    @Test func cloneURL() {
        let c = conn(.gitlab, "gitlab.example.com", "me", .oauth)
        #expect(ServiceAuth.cloneURL(c, "group/sub/wiki") == "https://gitlab.example.com/group/sub/wiki.git")
        #expect(ServiceAuth.cloneURL(c, "/me/wiki.git") == "https://gitlab.example.com/me/wiki.git")
        #expect(ServiceAuth.cloneURL(conn(.github, "github.com", "me", .oauth), "git@github.com:me/wiki.git") == "https://github.com/me/wiki.git")
    }

    /// 저장 형식은 core 와 같은 JSON 키 (나중에 core 로 바꿔도 읽힌다)
    @Test func jsonMatchesCore() throws {
        let c = conn(.gitlab, "gitlab.com", "me", .oauth)
        let s = String(decoding: try JSONEncoder().encode(c), as: UTF8.self)
        #expect(s.contains(#""service":"gitlab""#) && s.contains(#""method":"oauth""#) && s.contains(#""git_username":"me""#))
        #expect(try JSONDecoder().decode(GitConnection.self, from: Data(s.utf8)) == c)
        // 옛 저장값에 refresh 필드가 없어도 읽힌다
        let t = try JSONDecoder().decode(GitTokenSet.self, from: Data(#"{"access_token":"a"}"#.utf8))
        #expect(t == GitTokenSet(accessToken: "a"))
    }

    @Test func formEncodingAndLinkHeader() {
        #expect(HTTPRequest.formEncode("urn:ietf:params:oauth:grant-type:device_code") == "urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code")
        #expect(HTTPRequest.formEncode("a b+c") == "a%20b%2Bc")
        let r = HTTPResponse(status: 200, headers: ["Link": #"<https://x/2>; rel="next", <https://x/9>; rel="last""#], body: "")
        #expect(r.nextLink == "https://x/2")
        #expect(HTTPResponse(status: 200, headers: ["link": #"<https://x/1>; rel="prev""#], body: "").nextLink == nil)
    }

    /// 기존 호스트 단위 PAT(GitKeychain) → 토큰 연결로 옮기고 옛 항목은 지운다
    @MainActor @Test func migratesLegacyKeychain() {
        let secrets = MemoryConnectionSecrets(legacy: [
            "github.com": GitCredentials(username: "Octocat", token: "ghp_1"),
            "bitbucket.org": GitCredentials(username: "", token: "bb"),
            "git.corp.example": GitCredentials(username: "me", token: "corp"),
            "empty.example": GitCredentials(username: "x", token: ""),
        ])
        let store = ConnectionStore(secrets: secrets, http: MockHTTP(), defaults: UserDefaults(suiteName: "leaf-test-\(UUID())")!)
        #expect(secrets.loadLegacy().isEmpty)
        let byID = Dictionary(uniqueKeysWithValues: store.records.map { ($0.id, $0) })
        #expect(Set(byID.keys) == ["github.com/octocat", "bitbucket.org/git", "git.corp.example/me"])
        let gh = byID["github.com/octocat"]!
        #expect(gh.connection.service == .github && gh.connection.method == .token)
        #expect(gh.connection.gitUsername == "Octocat")
        #expect(gh.tokens == GitTokenSet(accessToken: "ghp_1"))
        #expect(byID["bitbucket.org/git"]!.connection.gitUsername == "x-bitbucket-api-token-auth")
        #expect(byID["git.corp.example/me"]!.connection.service == .other)
        // 옮긴 연결이 그 호스트의 기존 자격 증명과 같다
        let picked = store.connection(forRemote: "https://github.com/acme/wiki.git", preferred: nil)
        #expect(picked.map { ServiceAuth.credentials($0, gh.tokens) } == GitCredentials(username: "Octocat", token: "ghp_1"))
    }

    /// 이미 같은 id 의 연결이 있으면 덮어쓰지 않는다 (다른 기기에서 iCloud 로 먼저 옮겨 온 경우 등)
    @MainActor @Test func migrationKeepsExistingConnection() {
        let secrets = MemoryConnectionSecrets(legacy: ["github.com": GitCredentials(username: "me", token: "old")])
        let existing = ConnectionRecord(connection: conn(.github, "github.com", "me", .oauth), tokens: GitTokenSet(accessToken: "ghu_new"), connectedAt: 5)
        secrets.save(existing, synchronizable: true)
        let store = ConnectionStore(secrets: secrets, http: MockHTTP(), defaults: UserDefaults(suiteName: "leaf-test-\(UUID())")!)
        #expect(store.records == [existing])
        #expect(secrets.loadLegacy().isEmpty)
    }
}

/// 실제 Keychain(앱 호스트)에서 동기화 속성을 바꿔 저장·읽기·삭제가 되는지
struct KeychainConnectionTests {
    @Test func saveLoadDelete() {
        let k = KeychainConnectionSecrets()
        let id = "leaf-test.invalid/\(UUID().uuidString.lowercased())"
        let c = GitConnection(id: id, service: .other, host: "leaf-test.invalid", login: "x", displayName: nil, avatarURL: nil, method: .token, gitUsername: "x", clientID: nil)
        let r = ConnectionRecord(connection: c, tokens: GitTokenSet(accessToken: "t1"), connectedAt: 1)
        defer { k.delete(id: id) }
        // Keychain 을 쓸 수 없는 환경(호스트 앱 없음 등)이면 확인할 수 없다
        guard k.save(r, synchronizable: false) else { return }
        #expect(k.load(id: id) == r)
        var r2 = r
        r2.tokens.accessToken = "t2"
        #expect(k.save(r2, synchronizable: true))
        #expect(k.load(id: id) == r2)
        #expect(k.loadAll().filter { $0.id == id } == [r2])
        k.delete(id: id)
        #expect(k.load(id: id) == nil)
    }
}

// MARK: - 다른 서버(self-managed GitLab · GitHub Enterprise)의 애플리케이션 ID

struct CustomHostClientIDTests {
    @Test func resolveClientIDOrder() {
        // 기본 호스트: 입력이 없으면 기본값 (GitHub 는 있음, gitlab.com 은 미등록이면 nil)
        #expect(ServiceAuth.resolveClientID(.github, host: "github.com", typed: nil) == ServiceAuth.githubClientID)
        #expect(ServiceAuth.resolveClientID(.gitlab, host: "gitlab.com", typed: "") == ServiceAuth.defaultClientID(.gitlab, host: "gitlab.com"))
        // 다른 서버: 기본값이 없으므로 비우면 nil → 토큰 연결로 안내
        #expect(ServiceAuth.resolveClientID(.gitlab, host: "gitlab.example.com", typed: nil) == nil)
        #expect(ServiceAuth.resolveClientID(.gitlab, host: "gitlab.example.com", typed: "  \n") == nil)
        #expect(ServiceAuth.resolveClientID(.github, host: "github.example.com", typed: nil) == nil)
        // 입력값이 있으면 그것 (앞뒤 공백 제거)
        #expect(ServiceAuth.resolveClientID(.gitlab, host: "gitlab.example.com", typed: " app-1 ") == "app-1")
        // 같은 호스트에 이미 브라우저 승인한 연결이 있으면 그 ID (토큰 연결·다른 호스트는 무시)
        var oauth = conn(.gitlab, "gitlab.example.com", "alice", .oauth)
        oauth.clientID = "stored-id"
        var token = conn(.gitlab, "gitlab.example.com", "bob", .token)
        token.clientID = nil
        let other = conn(.gitlab, "gitlab.other.com", "carol", .oauth)
        #expect(ServiceAuth.resolveClientID(.gitlab, host: "gitlab.example.com", typed: nil, connections: [token, other, oauth]) == "stored-id")
        #expect(ServiceAuth.resolveClientID(.gitlab, host: "gitlab.example.com", typed: "typed", connections: [oauth]) == "typed")
        #expect(ServiceAuth.resolveClientID(.gitlab, host: "gitlab.example.com", typed: nil, connections: [token]) == nil)
        // OAuth 미지원 서비스는 항상 nil
        #expect(ServiceAuth.resolveClientID(.bitbucket, host: "bitbucket.org", typed: "x") == nil)
    }

    @Test func customHostAndGuessService() {
        #expect(!ServiceAuth.isCustomHost(.gitlab, host: "gitlab.com"))
        #expect(!ServiceAuth.isCustomHost(.gitlab, host: ""))
        #expect(ServiceAuth.isCustomHost(.gitlab, host: "gitlab.example.com"))
        #expect(ServiceAuth.isCustomHost(.github, host: "github.example.com"))

        #expect(ServiceAuth.guessService(host: "GitLab.com") == .gitlab)
        #expect(ServiceAuth.guessService(host: "gitlab.example.com") == .gitlab)
        #expect(ServiceAuth.guessService(host: "github.example.com") == .github)
        #expect(ServiceAuth.guessService(host: "git.example.com") == nil)

        // 동기화 화면 "계정 연결": self-managed 호스트는 서비스 화면으로, 호스트를 넘겨서 ID 칸이 바로 보이게
        #expect(ConnectStart.forHost("gitlab.example.com") == .service(.gitlab, host: "gitlab.example.com"))
        #expect(ConnectStart.forHost("github.com") == .service(.github, host: nil))
        #expect(ConnectStart.forHost("git.example.com") == .chooser)
    }

    /// 입력한 ID 로 승인 → 연결에 저장 → Keychain JSON(iCloud 공유 항목)에 들어감 → 다른 기기에서 그 ID 로 갱신 · 다시 연결
    @MainActor @Test func clientIDIsStoredAndUsedForRefreshAndReconnect() async throws {
        let host = "gitlab.example.com"
        let http = MockHTTP()
            .push(200, #"{"device_code":"d","user_code":"ABCD","verification_uri":"https://gitlab.example.com/oauth/device","expires_in":300,"interval":5}"#)
            .push(200, #"{"id":1,"username":"alice","name":"Alice"}"#)
        let code = try await ServiceAuth.startDeviceFlow(http: http, service: .gitlab, host: host, clientID: "my-app-id")
        #expect(code.clientID == "my-app-id")
        let result = try await ServiceAuth.completeDeviceFlow(http: http, code: code,
            tokens: GitTokenSet(accessToken: "old", refreshToken: "r1", expiresAt: 1_000_010))
        #expect(result.connection.clientID == "my-app-id")

        // 이 기기에 저장: iCloud 공유 항목
        let secrets = MemoryConnectionSecrets()
        let store = ConnectionStore(secrets: secrets, http: http, defaults: UserDefaults(suiteName: "leaf-test-\(UUID())")!, now: { 1_000_000 })
        store.add(result)
        #expect(secrets.isSynchronizable(id: result.connection.id) == true)

        // Keychain 에 들어가는 JSON 에 client_id 가 있다 (다른 기기는 이 데이터를 그대로 받는다)
        let data = try JSONEncoder().encode(try #require(secrets.load(id: result.connection.id)))
        #expect(String(decoding: data, as: UTF8.self).contains(#""client_id":"my-app-id""#))
        let synced = try JSONDecoder().decode(ConnectionRecord.self, from: data)

        // 다른 기기: 받은 항목으로 만료 임박 토큰을 갱신 → 그 서버, 그 ID 로 요청
        let otherSecrets = MemoryConnectionSecrets()
        otherSecrets.save(synced, synchronizable: true)
        let otherHTTP = MockHTTP().push(200, #"{"access_token":"new","expires_in":7200,"refresh_token":"r2"}"#)
        let other = ConnectionStore(secrets: otherSecrets, http: otherHTTP, defaults: UserDefaults(suiteName: "leaf-test-\(UUID())")!, now: { 1_000_000 })
        let tokens = try await other.validTokens(for: synced.id)
        #expect(tokens.accessToken == "new")
        #expect(otherHTTP.urls == ["https://gitlab.example.com/oauth/token"])
        #expect(otherHTTP.requests[0].body == "grant_type=refresh_token&refresh_token=r1&client_id=my-app-id")
        #expect(!other.needsReconnect(synced.id))

        // 다시 연결은 같은 호스트·ID 로 브라우저 승인을 시작한다
        #expect(ConnectStart.reconnect(synced.connection) == .device(.gitlab, host: host, clientID: "my-app-id"))
    }
}
