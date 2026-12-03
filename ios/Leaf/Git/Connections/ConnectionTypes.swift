import Foundation

// git 서비스 연결(Connection) 타입. core/src/auth/mod.rs 와 같은 모양·같은 JSON 키(snake_case)를 쓴다.
// 나중에 core 를 UniFFI 로 노출하면 이 파일의 타입을 core 타입으로 바꿀 수 있게 일부러 단순하게 둔다.

/// 연결할 수 있는 git 서비스 종류
enum GitService: String, Codable, Sendable, CaseIterable, Identifiable {
    case github
    case gitlab
    /// 지금은 토큰 연결만 (OAuth 는 client secret 이 필요해서 보류 — core/README 참고)
    case bitbucket
    /// 사내 git 등 API 를 모르는 호스트. 토큰 연결만, 저장소 목록 없음.
    case other

    var id: String { rawValue }

    var title: String {
        switch self {
        case .github: "GitHub"
        case .gitlab: "GitLab"
        case .bitbucket: "Bitbucket"
        case .other: "기타 git 서버"
        }
    }

    var systemImage: String {
        switch self {
        case .github: "chevron.left.forwardslash.chevron.right"
        case .gitlab: "square.stack.3d.up"
        case .bitbucket: "shippingbox"
        case .other: "server.rack"
        }
    }

    /// 서비스의 기본 호스트 (other 는 없음)
    var defaultHost: String? {
        switch self {
        case .github: "github.com"
        case .gitlab: "gitlab.com"
        case .bitbucket: "bitbucket.org"
        case .other: nil
        }
    }

    /// 잘 알려진 호스트면 서비스 종류 (self-managed GitLab 은 알 수 없어 nil)
    static func forHost(_ host: String) -> GitService? {
        switch host.lowercased() {
        case "github.com", "www.github.com": .github
        case "gitlab.com": .gitlab
        case "bitbucket.org": .bitbucket
        default: nil
        }
    }
}

/// 연결 방식
enum GitAuthMethod: String, Codable, Sendable {
    /// 브라우저에서 승인 (OAuth Device Flow)
    case oauth
    /// 사용자가 붙여 넣은 토큰 (PAT 등) — "토큰으로 연결"
    case token
}

/// 연결 정보 (비밀 아님). id = `<소문자 host>/<소문자 login>`.
struct GitConnection: Codable, Sendable, Equatable, Hashable, Identifiable {
    var id: String
    var service: GitService
    /// 소문자 호스트
    var host: String
    /// 계정 이름 (GitHub login, GitLab username). Bitbucket/기타 토큰 연결은 사용자가 준 이름.
    var login: String
    var displayName: String?
    var avatarURL: String?
    var method: GitAuthMethod
    /// git HTTPS 인증에 쓸 사용자명 (비밀번호 자리에는 토큰)
    var gitUsername: String
    /// OAuth 연결에 쓴 client_id (토큰 갱신에 필요). 토큰 연결은 nil.
    var clientID: String?

    enum CodingKeys: String, CodingKey {
        case id, service, host, login, method
        case displayName = "display_name"
        case avatarURL = "avatar_url"
        case gitUsername = "git_username"
        case clientID = "client_id"
    }

    /// 화면 표시용 한 줄: "GitHub · octocat" (기본 호스트가 아니면 호스트도)
    var title: String {
        let name = service.defaultHost == host ? service.title : "\(service.title) (\(host))"
        return "\(name) · \(login)"
    }
}

/// 비밀 값. Keychain 에 JSON 으로 통째로 저장한다.
struct GitTokenSet: Codable, Sendable, Equatable {
    var accessToken: String
    var refreshToken: String?
    /// access token 만료 시각 (unix 초). nil 이면 만료 없음.
    var expiresAt: Int64?
    var refreshTokenExpiresAt: Int64?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresAt = "expires_at"
        case refreshTokenExpiresAt = "refresh_token_expires_at"
    }

    init(accessToken: String, refreshToken: String? = nil, expiresAt: Int64? = nil, refreshTokenExpiresAt: Int64? = nil) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.refreshTokenExpiresAt = refreshTokenExpiresAt
    }
}

/// Device Flow 시작 결과. `userCode` 를 보여 주고 `verificationURI`(있으면 complete)를 브라우저로 연다.
struct DeviceCode: Sendable, Equatable {
    var service: GitService
    var host: String
    var clientID: String
    /// 폴링용 비밀 코드 (사용자에게 보이지 않는다)
    var deviceCode: String
    /// 사용자가 입력할 코드 (예: `WDJB-MJHT`)
    var userCode: String
    var verificationURI: String
    /// 코드가 미리 채워진 주소 (GitLab). 없으면 `verificationURI`.
    var verificationURIComplete: String?
    /// 코드 만료 시각 (unix 초)
    var expiresAt: Int64
    /// 폴링 간격 (초)
    var interval: UInt64

    var browserURL: URL? { URL(string: verificationURIComplete ?? verificationURI) }
}

/// 폴링 한 번의 결과. 실패(만료·거부·설정 오류)는 throw.
enum DevicePoll: Sendable, Equatable {
    case pending
    case slowDown(interval: UInt64)
    case authorized(GitTokenSet)
}

/// 연결한 계정이 접근할 수 있는 원격 저장소
struct RemoteRepo: Sendable, Equatable, Hashable, Identifiable {
    /// `owner/name` (GitLab 은 `group/subgroup/name`)
    var fullName: String
    var owner: String
    var name: String
    var description: String?
    var isPrivate: Bool
    /// https clone 주소 (토큰 없음)
    var cloneURL: String
    var defaultBranch: String?
    /// ISO 8601
    var updatedAt: String?

    var id: String { fullName.lowercased() }
}

/// 연결 + 토큰
struct ConnectResult: Sendable, Equatable {
    var connection: GitConnection
    var tokens: GitTokenSet
}

/// 연결 관련 오류. 분류는 core `ErrorKind` 의 연결 관련 값과 같다.
struct ConnectError: Error, LocalizedError, Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        /// client_id 없음, Device Flow 꺼짐, client_id 틀림 → "토큰으로 연결" 제안
        case notConfigured
        /// 그 서비스에서 안 되는 기능
        case unsupported
        /// 승인 코드 만료 (보통 15분)
        case expired
        /// 사용자가 거부 또는 취소
        case denied
        /// 저장된 OAuth 토큰이 만료·취소되어 갱신 불가, OAuth 연결의 API 401 → "다시 연결"
        case reconnectRequired
        /// 토큰이 틀림 (토큰 연결의 401), 권한 없음
        case auth
        /// 연결 실패, 5xx
        case network
        /// 그 밖의 API 오류, 응답 해석 실패
        case api
        /// 입력 오류 (호스트 없음 등)
        case invalidInput
    }

    let kind: Kind
    let message: String

    init(_ kind: Kind, _ message: String) {
        self.kind = kind
        self.message = message
    }

    var errorDescription: String? { message }
}
