import Foundation

/// 원격 저장소 주소 해석. core/src/remote.rs(`normalize_remote_url`, `provider_for_url`)와 같은 규칙이다.
/// 규칙을 바꿀 때는 core와 함께 바꾸고 LeafTests/RemoteURLTests의 입출력 케이스도 맞춘다.
enum GitRemote {
    enum ProviderKind: Sendable, Equatable {
        case github
        /// GitLab, Bitbucket, 자체 서버 등 (나중에 전용 종류 추가)
        case generic
    }

    struct ProviderInfo: Sendable, Equatable {
        var kind: ProviderKind
        /// 포트와 사용자 정보를 뺀 소문자 호스트. 해석하지 못하면 빈 문자열.
        var host: String
        var owner: String?
        var repo: String?
        /// 토큰(PAT) 발급 화면 주소 (GitHub만)
        var tokenURL: URL?
        /// HTTPS 인증에 쓸 사용자 이름 후보. 주소에 사용자 정보가 있으면 그 값(`git` 제외), 없으면 owner.
        var usernameHint: String?
        var httpsURL: String
    }

    static let githubTokenURL = URL(string: "https://github.com/settings/personal-access-tokens/new")!

    private struct Parsed {
        var ssh: Bool
        var user: String?
        var host: String
        var segments: [String]
    }

    // MARK: - 파싱

    private static func parse(_ input: String) -> Parsed? {
        let url = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if url.isEmpty || url.hasPrefix("/") || url.hasPrefix(".") || url.hasPrefix("~") || url.hasPrefix("file:") {
            return nil
        }
        let ssh: Bool
        let rest: String
        if let range = url.range(of: "://") {
            let scheme = url[..<range.lowerBound].lowercased()
            switch scheme {
            case "http", "https": ssh = false
            case "ssh", "git", "git+ssh", "ssh+git": ssh = true
            default: return nil
            }
            rest = String(url[range.upperBound...])
        } else if let colon = url.firstIndex(of: ":") {
            // scp 형식 user@host:path. Windows 경로(C:\...)나 host 없는 값은 제외
            let before = String(url[..<colon])
            let after = String(url[url.index(after: colon)...])
            if before.count < 2 || before.contains("/") || after.hasPrefix("//")
                || !(before.contains("@") || before.contains(".")) {
                return nil
            }
            ssh = true
            rest = before + "/" + after.drop(while: { $0 == "/" })
        } else {
            // github.com/owner/repo
            let first = url.split(separator: "/", omittingEmptySubsequences: false).first.map(String.init) ?? ""
            if !first.contains(".") { return nil }
            ssh = false
            rest = url
        }

        let authority: String
        let path: String
        if let slash = rest.firstIndex(of: "/") {
            authority = String(rest[..<slash])
            path = String(rest[rest.index(after: slash)...])
        } else {
            authority = rest
            path = ""
        }
        var user: String?
        var hostport = authority
        if let at = authority.lastIndex(of: "@") {
            let userinfo = authority[..<at]
            user = userinfo.split(separator: ":", omittingEmptySubsequences: false).first.map(String.init).flatMap { $0.isEmpty ? nil : $0 }
            hostport = String(authority[authority.index(after: at)...])
        }
        // ssh://host:2222/... 의 포트는 https 변환에 쓸 수 없으므로 버린다.
        let host = (hostport.split(separator: ":", omittingEmptySubsequences: false).first.map(String.init) ?? "").lowercased()
        if host.isEmpty { return nil }
        let cleanPath = path.split(whereSeparator: { $0 == "?" || $0 == "#" }).first.map(String.init) ?? ""
        let segments = cleanPath.split(separator: "/").map(String.init)
        return Parsed(ssh: ssh, user: user, host: host, segments: segments)
    }

    private static func kind(forHost host: String) -> ProviderKind {
        host == "github.com" || host == "www.github.com" ? .github : .generic
    }

    private static func stripGit(_ s: String) -> String {
        s.hasSuffix(".git") ? String(s.dropLast(4)) : s
    }

    // MARK: - 공개 API

    /// 사용자가 붙여 넣은 주소를 동기화에 쓸 https 주소로 바꾼다.
    /// GitHub는 SSH, scheme 없는 주소, 브라우저 주소(/tree/main 등), 사용자 정보가 든 URL을 모두 `https://github.com/o/r.git`로 만든다.
    /// 그 밖의 호스트는 SSH 형식만 https로 바꾸고, 해석하지 못하는 값은 그대로 둔다.
    static func normalize(_ input: String) -> String {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = parse(trimmed) else { return trimmed }
        switch kind(forHost: parsed.host) {
        case .github:
            guard parsed.segments.count >= 2 else { return trimmed }
            return "https://github.com/\(parsed.segments[0])/\(stripGit(parsed.segments[1])).git"
        case .generic:
            if parsed.ssh, !parsed.segments.isEmpty {
                return "https://\(parsed.host)/\(parsed.segments.joined(separator: "/"))"
            }
            return trimmed
        }
    }

    static func provider(for input: String) -> ProviderInfo {
        let https = normalize(input)
        guard let p = parse(input) else {
            return ProviderInfo(kind: .generic, host: "", owner: nil, repo: nil, tokenURL: nil, usernameHint: nil, httpsURL: https)
        }
        let kind = kind(forHost: p.host)
        var owner: String?
        var repo: String?
        switch kind {
        case .github where p.segments.count >= 2:
            owner = p.segments[0]
            repo = stripGit(p.segments[1])
        case .generic where p.segments.count >= 2:
            owner = p.segments.dropLast().joined(separator: "/")
            repo = stripGit(p.segments[p.segments.count - 1])
        default:
            break
        }
        let user = p.user.flatMap { $0 == "git" ? nil : $0 }
        return ProviderInfo(
            kind: kind,
            host: p.host,
            owner: owner,
            repo: repo,
            tokenURL: kind == .github ? githubTokenURL : nil,
            usernameHint: kind == .github ? (user ?? owner) : user,
            httpsURL: https
        )
    }

    /// 입력이 주소 형태로 읽히는지 (정규화 뒤 http(s)로 시작하는지)
    static func isRecognizable(_ input: String) -> Bool {
        let normalized = normalize(input)
        guard let url = URL(string: normalized), let scheme = url.scheme?.lowercased() else { return false }
        return (scheme == "https" || scheme == "http") && url.host() != nil
    }

    enum Change: Equatable {
        case none
        /// 앞뒤 공백, 끝의 `/`, `.git` 추가 같은 조용한 정리
        case silent
        case fromSSH
        case fromBrowser
    }

    /// 정규화 결과가 입력과 어떻게 다른지 (안내 문구 선택용)
    static func change(from input: String) -> Change {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = normalize(trimmed)
        if normalized == trimmed { return .none }
        guard let p = parse(trimmed) else { return .none }
        if p.ssh { return .fromSSH }
        // 브라우저 주소: 저장소 뒤에 /tree/main 같은 경로가 더 붙은 경우
        if p.segments.count > 2 { return .fromBrowser }
        return .silent
    }
}
