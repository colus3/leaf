import Foundation
import Testing
@testable import Leaf

/// TestFlight 0.2.0 (5)에서 본 문구 문제 회귀 테스트
struct ErrorMessageTests {
    private func conn(_ service: GitService, _ host: String, _ method: GitAuthMethod) -> GitConnection {
        GitConnection(id: ServiceAuth.connectionID(host: host, login: "me"), service: service, host: host, login: "me",
                      displayName: nil, avatarURL: nil, method: method, gitUsername: "me", clientID: nil)
    }

    // MARK: libgit2 잡음

    @Test func configNotFoundNoiseIsRemoved() {
        #expect(LeafGit.cleanErrorDetail("config value 'http.followRedirects' was not found") == "")
        #expect(LeafGit.cleanErrorDetail("unexpected http status code: 404; config value 'http.proxy' was not found")
                == "unexpected http status code: 404")
        #expect(LeafGit.cleanErrorDetail("failed to resolve address for github.com") == "failed to resolve address for github.com")
    }

    @Test func emptyDetailIsNotAppended() {
        #expect(LeafGit.withDetail("원격에 연결하지 못했습니다.", "") == "원격에 연결하지 못했습니다.")
        #expect(LeafGit.withDetail("pull 실패", "timeout") == "pull 실패 (timeout)")
    }

    // MARK: 인증 실패 문구

    @Test func noConnectionNamesHost() {
        let message = SyncModel.authFailureMessage(remote: "https://github.com/someone/wiki.git", connection: nil)
        #expect(message == "이 저장소(github.com)에 연결된 계정이 없습니다. 계정을 연결하세요.")
        #expect(!message.contains("PAT"))
        #expect(SyncModel.authFailureMessage(remote: nil, connection: nil) == "이 저장소에 연결된 계정이 없습니다. 계정을 연결하세요.")
    }

    @Test func connectionFailureNamesConnection() {
        let gitlab = conn(.gitlab, "gitlab.com", .oauth)
        #expect(SyncModel.authFailureMessage(remote: "https://gitlab.com/a/b.git", connection: gitlab)
                == "GitLab · me 인증 실패 — 다시 연결하세요.")
        let token = conn(.other, "git.example.com", .token)
        #expect(SyncModel.authFailureMessage(remote: "https://git.example.com/a/b.git", connection: token)
                .hasSuffix("인증 실패 — 토큰을 바꾸세요."))
        let github = conn(.github, "github.com", .oauth)
        #expect(SyncModel.authFailureMessage(remote: "https://github.com/a/b.git", connection: github)
                .hasPrefix("GitHub · me 인증 실패 — 다시 연결하거나"))
    }

    // MARK: 토큰 만료 표시

    @Test func expiryIsKorean() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func text(_ seconds: TimeInterval) -> String { TokenExpiryText.string(until: now.addingTimeInterval(seconds), now: now) }
        #expect(text(1 * 3600 + 58 * 60) == "1시간 58분 후")
        #expect(text(2 * 3600) == "2시간 후")
        #expect(text(5 * 60 + 30) == "5분 후")
        #expect(text(30) == "1분 이내")
        #expect(text(3 * 86_400 + 2 * 3600 + 59) == "3일 2시간 후")
        #expect(text(-10) == "만료됨")
        #expect(text(-5 * 60) == "만료됨 (5분 전)")
    }
}
